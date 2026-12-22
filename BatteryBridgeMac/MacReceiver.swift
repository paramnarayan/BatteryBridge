import Foundation
import Network
import Combine
import UserNotifications

final class MacReceiver: ObservableObject {

    @Published private(set) var status: BatteryStatus?
    @Published private(set) var connectionMessage = "Starting local listener…"
    @Published private(set) var lastUpdateSource = "No update received"
    @Published private(set) var lastUpdateText = "Waiting for first update"
    @Published private(set) var isStale = false
    @Published private(set) var pairing: PairingCredential?
    @Published private(set) var pairingMessage = ""
    @Published var preferences: BatteryPreferences {
        didSet { preferences.save(to: defaults); refreshFreshness() }
    }
    private let notifications = BatteryNotificationManager()
    private let account: String
    private let defaults: UserDefaults
    var listenerPort: NWEndpoint.Port? {
        guard let listener, case .ready = listener.state, let port = listener.port, port.rawValue != 0 else { return nil }
        return port
    }
    @Published private(set) var hasLiveConnection = false
    private var secureSessions: [ObjectIdentifier: SecureBatterySession] = [:]
    private var handshakesStarted: Set<ObjectIdentifier> = []

    // Background refresh and Shortcut automations can arrive much less frequently.
    static func staleInterval(source: String, liveConnection: Bool) -> TimeInterval {
        BatteryPreferences().freshness(source: source, live: liveConnection)
    }

    private var staleAfterSeconds: TimeInterval {
        preferences.freshness(source: lastUpdateSource, live: !liveConnections.isEmpty)
    }
    private let freshnessCheckInterval: TimeInterval = 15

    private let snapshotKey = "BatteryBridge.lastSnapshot.v2"
    private let staleNotificationSentKey = "BatteryBridge.staleNotificationSent.v2"
    private let staleNotificationID = "BatteryBridge.StaleBattery"

    private var listener: NWListener?
    private var listenerRetry: DispatchWorkItem?
    private var retryDelay: TimeInterval = 2
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var connectionActivity: [ObjectIdentifier: Date] = [:]
    private var liveConnections: Set<ObjectIdentifier> = []
    private var freshnessTimer: DispatchSourceTimer?
    private var hasStarted = false
    private var lastReceivedAt: Date?
    private var hasPostedStaleNotification = false
    private var notificationsAllowed = false
    private var staleNotificationPending = false

    private struct StoredSnapshot: Codable {
        let status: BatteryStatus
        let source: String
        let receivedAt: Date
    }

    init(account: String = PairingStore.macAccount, defaults: UserDefaults = .standard) {
        self.account = account
        self.defaults = defaults
        self.preferences = BatteryPreferences.load(from: defaults)
        do {
            pairing = try PairingStore.load(account)
            if account == PairingStore.macAccount {
                // Retire the old HTTP credential once the native Shortcut is installed.
                try PairingStore.delete(PairingStore.shortcutAccount)
            }
        } catch {
            pairingMessage = "Could not read Keychain credentials."
        }
        // Pre-pairing snapshots cannot establish the identity of a trusted device.
        if pairing?.deviceID != nil { restoreLastSnapshot() }
    }

    func createPairing() {
        guard pairing == nil else { return }
        var credential = PairingCredential.generate()
        credential.macName = Host.current().localizedName ?? "Mac"
        do {
            try PairingStore.save(credential, account: account)
            pairing = credential
            pairingMessage = "Copy the code into BatteryBridge on your iPhone."
            startTCPListener()
        } catch {
            pairingMessage = "Could not save pairing to Keychain."
        }
    }

    func revokePairing() {
        do {
            try PairingStore.delete(account)
            pairing = nil
            listenerRetry?.cancel()
            listener?.cancel()
            listener = nil
            connections.values.forEach { $0.cancel() }
            connections.removeAll()
            connectionActivity.removeAll()
            liveConnections.removeAll()
            secureSessions.removeAll()
            handshakesStarted.removeAll()
            clearSnapshot()
            pairingMessage = "iPhone access revoked."
            updateConnectionMessage()
        } catch {
            pairingMessage = "Could not revoke Keychain credential."
        }
    }

    private func clearSnapshot() {
        status = nil
        lastReceivedAt = nil
        lastUpdateSource = "No update received"
        lastUpdateText = "Waiting for first update"
        isStale = false
        staleNotificationPending = false
        hasPostedStaleNotification = false
        defaults.removeObject(forKey: snapshotKey)
        defaults.removeObject(forKey: staleNotificationSentKey)
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [staleNotificationID])
        center.removeDeliveredNotifications(withIdentifiers: [staleNotificationID])
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        requestNotificationPermission()
        startFreshnessMonitor()
        refreshFreshness()
        startTCPListener()
    }

    private func startTCPListener() {
        guard listener == nil, let pairing else { updateConnectionMessage(); return }

        do {
            let newListener = try NWListener(using: .tcp)
            newListener.service = NWListener.Service(
                name: pairing.serviceName,
                type: "_batterybridge._tcp",
                domain: nil,
                txtRecord: nil
            )

            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                guard let self, let newListener, self.listener === newListener else { return }
                switch state {
                case .ready:
                    self.retryDelay = 2
                    self.updateConnectionMessage()
                case .waiting(let error):
                    self.connectionMessage = "Listener waiting: \(error.localizedDescription)"
                case .failed(let error):
                    self.connectionMessage = "Listener error: \(error.localizedDescription)"
                    self.restartTCPListener()
                default: break
                }
            }

            newListener.newConnectionHandler = { [weak self, weak newListener] connection in
                guard let self, let newListener, self.listener === newListener else { connection.cancel(); return }
                self.accept(connection)
            }

            listener = newListener
            newListener.start(queue: .main)
        } catch {
            connectionMessage = "Could not start listener: \(error.localizedDescription)"
            restartTCPListener()
        }
    }

    private func restartTCPListener() {
        listener?.cancel()
        listener = nil
        listenerRetry?.cancel()
        let retry = DispatchWorkItem { [weak self] in self?.startTCPListener() }
        listenerRetry = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay, execute: retry)
        retryDelay = min(retryDelay * 2, 60)
    }

    private func updateConnectionMessage() {
        hasLiveConnection = !liveConnections.isEmpty
        guard pairing != nil else { connectionMessage = "Pair your iPhone to receive updates"; return }
        connectionMessage = liveConnections.isEmpty
            ? "Ready — waiting for your iPhone"
            : "iPhone connected — receiving live updates"
    }

    private func accept(_ connection: NWConnection) {
        guard connections.count < 32, let pairing else { connection.cancel(); return }
        let identifier = ObjectIdentifier(connection)
        let session = SecureBatterySession(credential: pairing, challenge: SecureBatterySession.newChallenge())
        secureSessions[identifier] = session
        connections[identifier] = connection
        connectionActivity[identifier] = Date()
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.connections[identifier] === connection else { return }
            switch state {
            case .ready:
                guard self.handshakesStarted.insert(identifier).inserted else { return }
                connection.send(content: session.challenge, completion: .contentProcessed { error in
                    if error != nil { connection.cancel() }
                })
                self.receiveNextMessage(from: connection, bufferedData: Data())
            case .failed, .cancelled:
                self.secureSessions.removeValue(forKey: identifier)
                self.handshakesStarted.remove(identifier)
                self.connections.removeValue(forKey: identifier)
                self.liveConnections.remove(identifier)
                self.connectionActivity.removeValue(forKey: identifier)
                self.updateConnectionMessage()
                self.refreshFreshness()
            default: break
            }
        }
        connection.start(queue: .main)
    }

    private func receiveNextMessage(from connection: NWConnection, bufferedData: Data) {
        connection.receive(
            minimumIncompleteLength: 1,
            maximumLength: 64 * 1024
        ) { [weak self] data, _, isComplete, error in
            var buffer = bufferedData
            if let data {
                buffer.append(data)
            }

            guard let self, self.connections[ObjectIdentifier(connection)] === connection else {
                connection.cancel()
                return
            }
            guard self.processCompleteLines(in: &buffer, from: connection) else {
                connection.cancel()
                return
            }

            if error != nil {
                connection.cancel()
                return
            }

            if isComplete {
                connection.cancel()
                return
            }

            self.receiveNextMessage(from: connection, bufferedData: buffer)
        }
    }

    private func processCompleteLines(in buffer: inout Data, from connection: NWConnection) -> Bool {
        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
            guard buffer.distance(from: buffer.startIndex, to: newlineIndex) <= 64 * 1024 else { return false }
            let line = Data(buffer[..<newlineIndex])
            buffer.removeSubrange(buffer.startIndex...newlineIndex)
            let identifier = ObjectIdentifier(connection)
            guard var session = secureSessions[identifier],
                  let plaintext = try? session.open(line),
                  let received = try? JSONDecoder().decode(BatteryStatus.self, from: plaintext),
                  received.isAcceptable(at: Date()), let deviceID = received.deviceID,
                  var pairing, pairing.permits(deviceID) else { return false }
            if pairing.deviceID == nil {
                pairing.deviceID = deviceID
                pairing.deviceName = received.deviceName
                do {
                    try PairingStore.save(pairing, account: account)
                    self.pairing = pairing
                    pairingMessage = "Paired with \(received.deviceName)"
                } catch {
                    pairingMessage = "Could not save paired device."
                    return false
                }
            }
            connectionActivity[identifier] = Date()
            if !received.isOneShot {
                liveConnections.insert(identifier)
                updateConnectionMessage()
            }
            recordUpdate(received, source: received.source)
            let acknowledgement = session.acknowledgement(for: line)
            session.advance()
            secureSessions[identifier] = session
            connection.send(content: acknowledgement, completion: .contentProcessed { error in
                if error != nil { connection.cancel() }
            })
        }
        return buffer.count <= 64 * 1024
    }

    private func recordUpdate(_ received: BatteryStatus, source: String) {
        guard received.supersedes(status) else { return }
        let receivedAt = Date()
        for alert in BatteryAlert.transitions(previous: status?.batteryPercent, current: received.batteryPercent, preferences: preferences) {
            notifications.post(alert, status: received)
        }
        self.status = received
        self.lastReceivedAt = receivedAt
        self.lastUpdateSource = source
        self.lastUpdateText = "Just now"
        self.isStale = false
        self.staleNotificationPending = false
        self.hasPostedStaleNotification = false
        defaults.set(false, forKey: self.staleNotificationSentKey)

        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [self.staleNotificationID])
        center.removeDeliveredNotifications(withIdentifiers: [self.staleNotificationID])

        let snapshot = StoredSnapshot(
            status: received,
            source: source,
            receivedAt: receivedAt
        )
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: self.snapshotKey)
        }

        self.refreshFreshness()
    }

    private func restoreLastSnapshot() {
        guard
            let data = defaults.data(forKey: snapshotKey),
            let snapshot = try? JSONDecoder().decode(StoredSnapshot.self, from: data)
        else {
            return
        }

        guard snapshot.status.isAcceptable(at: Date()) else { return }
        guard let deviceID = pairing?.deviceID, snapshot.status.deviceID == deviceID, snapshot.source != "Shortcuts · HTTP" else { return }
        status = snapshot.status
        lastUpdateSource = snapshot.source
        lastReceivedAt = snapshot.receivedAt
        hasPostedStaleNotification = defaults.bool(forKey: staleNotificationSentKey)
    }

    private func startFreshnessMonitor() {
        guard freshnessTimer == nil else { return }

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + freshnessCheckInterval, repeating: freshnessCheckInterval)
        timer.setEventHandler { [weak self] in
            self?.expireIdleConnections()
            self?.refreshFreshness()
        }
        freshnessTimer = timer
        timer.resume()
    }

    private func expireIdleConnections() {
        let now = Date()
        for (identifier, lastActivity) in connectionActivity {
            let idleLimit: TimeInterval = liveConnections.contains(identifier) ? 180 : 30
            if now.timeIntervalSince(lastActivity) >= idleLimit {
                connections[identifier]?.cancel()
            }
        }
    }

    private func refreshFreshness() {
        guard let lastReceivedAt else {
            isStale = false
            lastUpdateText = "Waiting for first update"
            return
        }

        let age = max(0, Date().timeIntervalSince(lastReceivedAt))
        lastUpdateText = Self.ageDescription(age)
        let shouldBeStale = age >= staleAfterSeconds
        isStale = shouldBeStale
        if !shouldBeStale {
            staleNotificationPending = false
            if hasPostedStaleNotification {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [staleNotificationID])
            }
        }

        if shouldBeStale && preferences.staleEnabled && !hasPostedStaleNotification {
            staleNotificationPending = true
            postStaleNotificationIfAllowed()
        }
    }

    private static func ageDescription(_ age: TimeInterval) -> String {
        if age < 60 { return "Just now" }
        if age < 3600 { return "\(Int(age / 60)) min ago" }
        return "\(Int(age / 3600)) hr ago"
    }

    private func requestNotificationPermission() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                DispatchQueue.main.async {
                    self?.notificationsAllowed = true
                    self?.postStaleNotificationIfAllowed()
                }
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    DispatchQueue.main.async {
                        self?.notificationsAllowed = granted
                        self?.postStaleNotificationIfAllowed()
                    }
                }
            default:
                DispatchQueue.main.async {
                    self?.notificationsAllowed = false
                }
            }
        }
    }

    private func postStaleNotificationIfAllowed() {
        guard preferences.staleEnabled, notificationsAllowed,
              staleNotificationPending,
              !hasPostedStaleNotification else { return }

        hasPostedStaleNotification = true
        staleNotificationPending = false
        defaults.set(true, forKey: staleNotificationSentKey)

        let name = status?.deviceName ?? "Your iPhone"
        let percent = status.map { "Last known battery: \($0.batteryPercent)%" } ?? "No battery reading is available."

        let content = UNMutableNotificationContent()
        content.title = "BatteryBridge hasn’t received an update"
        let staleMinutes = max(1, Int(staleAfterSeconds / 60))
        content.body = "\(name) has not reported for \(staleMinutes) minutes. \(percent) The phone may be locked, disconnected, or out of range."
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: staleNotificationID,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                NSLog("BatteryBridge notification error: %@", error.localizedDescription)
            }
        }
    }

    deinit {
        listenerRetry?.cancel()
        connections.values.forEach { $0.cancel() }
        freshnessTimer?.cancel()
        listener?.cancel()
    }
}
