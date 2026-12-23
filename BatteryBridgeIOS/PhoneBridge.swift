import Foundation
import Network
import UIKit
import Combine

/// Reads battery information and maintains the foreground connection to the Mac.
final class PhoneBridge: ObservableObject {
    @Published private(set) var connectionMessage = "Not connected"
    @Published private(set) var batterySummary = "Reading battery…"
    @Published private(set) var batteryStatus: BatteryStatus?
    @Published private(set) var lastReadAt: Date?
    @Published private(set) var lastSyncAt: Date?
    @Published private(set) var pairing: PairingCredential?
    @Published private(set) var pairingMessage = ""
    private var secureSession: SecureBatterySession?

    init() {
        if ProcessInfo.processInfo.arguments.contains("--ui-testing") { return }
        do { pairing = try PairingStore.load(PairingStore.phoneAccount); lastSyncAt = SyncReceipt.date(for: pairing) }
        catch { pairingMessage = "Could not read pairing from Keychain." }
    }

    func pair(using code: String) {
        guard let credential = PairingCredential.fromCode(code, deviceID: pairing?.deviceID ?? UUID()) else {
            pairingMessage = "Paste the full pairing code from your Mac."
            return
        }
        do {
            try PairingStore.save(credential, account: PairingStore.phoneAccount)
            SyncReceipt.clear(for: pairing)
            ShortcutSyncAttempt.clear()
            pairing = credential
            BackgroundBatteryRefresh.scheduleNext()
            pairingMessage = "Waiting for Mac to confirm pairing."
            lastSyncAt = nil
            reconnect()
        } catch {
            pairingMessage = "Could not save pairing to Keychain."
        }
    }

    func forgetPairing() {
        do {
            try PairingStore.delete(PairingStore.phoneAccount)
            SyncReceipt.clear(for: pairing)
            ShortcutSyncAttempt.clear()
            pairing = nil
            lastSyncAt = nil
            resetConnection()
            pairingMessage = ""
            connectionMessage = "Pair with your Mac"
        } catch {
            pairingMessage = "Could not remove pairing from Keychain."
        }
    }

    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var batteryObservers: [NSObjectProtocol] = []
    private var foregroundTimer: Timer?
    private var retry: DispatchWorkItem?
    private var connectionTimeout: DispatchWorkItem?
    private var acknowledgementTimeout: DispatchWorkItem?
    private var retryDelay: TimeInterval = 2
    private var hasStarted = false
    private var isActive = false
    private var connectionIsReady = false
    private var awaitingAcknowledgement = false
    private var pendingStatus: BatteryStatus?

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        for name in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification] {
            batteryObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: device, queue: .main
            ) { [weak self] _ in
                guard let self, self.isActive else { return }
                self.refreshAndSendBatteryStatus()
            })
        }
        batteryObservers.append(NotificationCenter.default.addObserver(
            forName: BatteryReader.shortcutReadingDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.isActive else { return }
            self.refreshAndSendBatteryStatus()
        })
    }

    func setAppActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        if active {
            lastSyncAt = SyncReceipt.date(for: pairing)
            UIDevice.current.isBatteryMonitoringEnabled = true
            foregroundTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
                self?.refreshAndSendBatteryStatus()
            }
            foregroundTimer?.tolerance = 2
            refreshAndSendBatteryStatus()
            startBrowsing()
        } else {
            foregroundTimer?.invalidate()
            foregroundTimer = nil
            resetConnection()
            connectionMessage = "Paused in background"
        }
    }

    func reconnect() {
        resetConnection()
        retryDelay = 2
        refreshAndSendBatteryStatus()
        startBrowsing()
    }

    func sendBatteryStatus() {
        refreshAndSendBatteryStatus()
        startBrowsing()
    }

    private func refreshAndSendBatteryStatus() {
        let status = BatteryReader.read()
        batteryStatus = status
        batterySummary = status.batteryPercent >= 0
            ? "\(status.batteryPercent)% · \(status.batteryState)"
            : "Battery level unavailable"
        lastReadAt = status.percentageMeasuredAt ?? status.updatedAt
        guard status.batteryPercent >= 0 else { return }
        pendingStatus = status
        sendPendingStatus()
    }

    private func sendPendingStatus() {
        guard isActive, connectionIsReady, let connection, !awaitingAcknowledgement,
              var status = pendingStatus, let session = secureSession,
              let deviceID = pairing?.deviceID else { return }
        pendingStatus = nil
        status.requestsAcknowledgement = true
        status.deviceID = deviceID
        awaitingAcknowledgement = true
        let timeout = DispatchWorkItem { [weak self, weak connection] in
            guard let self, let connection, self.connection === connection else { return }
            self.scheduleRetry(message: "Mac did not confirm the battery update")
        }
        acknowledgementTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: timeout)
        SecureSyncTransport.send(status, on: connection, session: session) { [weak self, weak connection] result in
            guard let self, let connection, self.connection === connection else { return }
            switch result {
            case .success(let nextSession):
                self.secureSession = nextSession
                self.acknowledgementTimeout?.cancel()
                self.acknowledgementTimeout = nil
                self.awaitingAcknowledgement = false
                self.retryDelay = 2
                let date = Date()
                self.lastSyncAt = date
                SyncReceipt.record(for: nextSession.credential, at: date)
                self.connectionMessage = "Securely connected to Mac"
                self.pairingMessage = "Paired"
                self.sendPendingStatus()
            case .failure(let error): self.scheduleRetry(message: error.localizedDescription)
            }
        }
    }

    private func startBrowsing() {
        guard isActive, browser == nil, connection == nil else { return }
        guard let pairing else { connectionMessage = "Pair with your Mac"; return }
        retry?.cancel()
        retry = nil
        let descriptor = NWBrowser.Descriptor.bonjour(type: "_batterybridge._tcp", domain: nil)
        let newBrowser = NWBrowser(for: descriptor, using: .tcp)
        browser = newBrowser
        connectionMessage = "Searching for your Mac…"
        newBrowser.stateUpdateHandler = { [weak self, weak newBrowser] state in
            guard let self, let newBrowser, self.browser === newBrowser else { return }
            switch state {
            case .waiting(let error):
                self.connectionMessage = "Discovery waiting: \(error.localizedDescription)"
            case .failed(let error):
                self.scheduleRetry(message: "Discovery failed: \(error.localizedDescription)")
            case .cancelled:
                self.scheduleRetry(message: "Discovery stopped")
            default: break
            }
        }
        newBrowser.browseResultsChangedHandler = { [weak self, weak newBrowser] results, _ in
            guard let self, let newBrowser, self.browser === newBrowser,
                  let endpoint = results.first(where: { pairing.matches($0.endpoint) })?.endpoint else { return }
            self.connect(to: endpoint)
        }
        newBrowser.start(queue: .main)
    }

    private func connect(to endpoint: NWEndpoint) {
        guard isActive, connection == nil, let pairing else { return }
        let previousBrowser = browser
        browser = nil
        previousBrowser?.cancel()
        let newConnection = NWConnection(to: endpoint, using: .tcp)
        connection = newConnection
        connectionMessage = "Found Mac — connecting…"
        let timeout = DispatchWorkItem { [weak self, weak newConnection] in
            guard let self, let newConnection, self.connection === newConnection else { return }
            self.scheduleRetry(message: "Connection timed out")
        }
        connectionTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: timeout)
        newConnection.stateUpdateHandler = { [weak self, weak newConnection] state in
            guard let self, let newConnection, self.connection === newConnection else { return }
            switch state {
            case .ready:
                SecureSyncTransport.handshake(on: newConnection, pairing: pairing) { [weak self, weak newConnection] result in
                    guard let self, let newConnection, self.connection === newConnection else { return }
                    switch result {
                    case .failure(let error): self.scheduleRetry(message: error.localizedDescription)
                    case .success(let session):
                        self.secureSession = session
                        self.connectionTimeout?.cancel()
                        self.connectionTimeout = nil
                        self.connectionIsReady = true
                        self.connectionMessage = "Authenticating Mac…"
                        self.refreshAndSendBatteryStatus()
                    }
                }
            case .waiting(let error):
                self.scheduleRetry(message: "Waiting for network: \(error.localizedDescription)")
            case .failed(let error):
                self.scheduleRetry(message: "Connection failed: \(error.localizedDescription)")
            case .cancelled:
                self.scheduleRetry(message: "Connection ended")
            default: break
            }
        }
        newConnection.start(queue: .main)
    }

    private func scheduleRetry(message: String) {
        resetConnection()
        guard isActive else { return }
        connectionMessage = "\(message) — retrying…"
        let work = DispatchWorkItem { [weak self] in self?.startBrowsing() }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay, execute: work)
        retryDelay = min(retryDelay * 2, 60)
    }

    private func resetConnection() {
        retry?.cancel()
        retry = nil
        connectionTimeout?.cancel()
        connectionTimeout = nil
        acknowledgementTimeout?.cancel()
        acknowledgementTimeout = nil
        connectionIsReady = false
        secureSession = nil
        awaitingAcknowledgement = false
        pendingStatus = nil
        let previousConnection = connection
        let previousBrowser = browser
        connection = nil
        browser = nil
        previousConnection?.cancel()
        previousBrowser?.cancel()
    }

    deinit {
        foregroundTimer?.invalidate()
        batteryObservers.forEach(NotificationCenter.default.removeObserver)
        retry?.cancel()
        connectionTimeout?.cancel()
        acknowledgementTimeout?.cancel()
        browser?.cancel()
        connection?.cancel()
    }
}
