import Foundation
import Network
import UIKit

struct ShortcutBatteryReading: Codable {
    let percentage: Int
    let measuredAt: Date
    let uiKitPercentage: Int

    func isCurrent(uiKitPercentage: Int, at now: Date) -> Bool {
        let age = now.timeIntervalSince(measuredAt)
        return (0...100).contains(percentage) && self.uiKitPercentage == uiKitPercentage && age >= 0 && age < 60
    }
}

/// Centralizes the device reading and secure wire operations used by every sync path.
enum BatteryReader {
    private static let shortcutReadingKey = "BatteryBridge.shortcutBatteryReading.v1"
    static let shortcutReadingDidChange = Notification.Name("BatteryBridge.shortcutBatteryReadingDidChange")
    static func percentage(from level: Float) -> Int {
        guard level.isFinite, level >= 0 else { return -1 }
        let scaled = Double(min(level, 1)) * 100
        // Correct Float representation error at whole percentages, then truncate
        // fractional charge so a reading such as 39.9% is displayed as 39%.
        return min(100, Int((scaled + 0.00001).rounded(.down)))
    }

    static func shortcutReading(override: Int?, uiKitPercentage: Int, cached: ShortcutBatteryReading?, at now: Date) -> ShortcutBatteryReading? {
        if let override, (0...100).contains(override) {
            return ShortcutBatteryReading(percentage: override, measuredAt: now, uiKitPercentage: uiKitPercentage)
        }
        guard let cached, cached.isCurrent(uiKitPercentage: uiKitPercentage, at: now) else { return nil }
        return cached
    }

    static func read(percentageOverride: Int? = nil) -> BatteryStatus {
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        let level = device.batteryLevel
        let uiKitPercentage = percentage(from: level)
        let now = Date()
        let cached = UserDefaults.standard.data(forKey: shortcutReadingKey).flatMap {
            try? JSONDecoder().decode(ShortcutBatteryReading.self, from: $0)
        }
        let shortcut = shortcutReading(override: percentageOverride, uiKitPercentage: uiKitPercentage, cached: cached, at: now)
        if percentageOverride != nil, let shortcut, let data = try? JSONEncoder().encode(shortcut) {
            UserDefaults.standard.set(data, forKey: shortcutReadingKey)
            NotificationCenter.default.post(name: shortcutReadingDidChange, object: nil)
        } else if shortcut == nil, cached != nil {
            UserDefaults.standard.removeObject(forKey: shortcutReadingKey)
        }
        let percent = shortcut?.percentage ?? uiKitPercentage
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--battery-diagnostics") {
            NSLog("BatteryBridge battery reading: level=%@ displayed=%d", String(level), percent)
        }
        #endif
        let state: String
        switch device.batteryState {
        case .charging: state = "charging"
        case .full: state = "full"
        case .unplugged: state = "unplugged"
        default: state = "unknown"
        }
        return BatteryStatus(deviceName: device.name, batteryPercent: percent, batteryState: state,
                             updatedAt: now, reportedByShortcut: shortcut != nil,
                             percentageMeasuredAt: shortcut?.measuredAt)
    }
}

enum BatterySyncError: LocalizedError {
    case unpaired, unavailable, invalidPercentage, connection, authentication
    case network(String)
    case timeout(String)

    var errorDescription: String? {
        switch self {
        case .unpaired: return "Pair your iPhone with BatteryBridge on your Mac first."
        case .unavailable: return "The iPhone battery reading is unavailable."
        case .invalidPercentage: return "Battery Percentage must be between 0 and 100."
        case .timeout(let stage): return "Timed out while \(stage). Check Wi-Fi and whether BatteryBridge is running on your awake Mac."
        case .network(let detail): return "\(detail). Check Wi-Fi and BatteryBridge Local Network permission in Settings."
        case .connection: return "Could not connect to your Mac. Check Local Network permission in Settings."
        case .authentication: return "The Mac could not confirm the secure battery update. Check pairing."
        }
    }
}

enum SyncReceipt {
    private static let prefix = "BatteryBridge.lastSync."
    static func record(for pairing: PairingCredential, at date: Date = Date()) {
        UserDefaults.standard.set(date, forKey: prefix + pairing.serviceName)
    }
    static func date(for pairing: PairingCredential?) -> Date? {
        guard let pairing else { return nil }
        return UserDefaults.standard.object(forKey: prefix + pairing.serviceName) as? Date
    }
    static func clear(for pairing: PairingCredential?) {
        guard let pairing else { return }
        UserDefaults.standard.removeObject(forKey: prefix + pairing.serviceName)
    }
}

/// Stores the latest Shortcuts invocation, including a run interrupted by iOS.
struct ShortcutSyncAttempt: Codable {
    static let storageKey = "BatteryBridge.lastShortcutAttempt.v1"
    let id: UUID
    let startedAt: Date
    var completedAt: Date?
    var failure: String?
    var lastSuccessfulAt: Date?

    static func load() -> Self? {
        UserDefaults.standard.data(forKey: storageKey).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }

    static func begin() -> Self {
        let attempt = Self(id: UUID(), startedAt: Date(), lastSuccessfulAt: load()?.lastSuccessfulAt)
        attempt.save()
        return attempt
    }

    func complete(error: Error?) {
        // An older overlapping automation must not overwrite the latest attempt.
        guard Self.load()?.id == id else { return }
        var attempt = self
        attempt.completedAt = Date()
        attempt.failure = error?.localizedDescription
        if error == nil { attempt.lastSuccessfulAt = attempt.completedAt }
        attempt.save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: storageKey)
    }
}

enum SecureSyncTransport {
    static func handshake(on connection: NWConnection, pairing: PairingCredential, completion: @escaping (Result<SecureBatterySession, Error>) -> Void) {
        let size = SecureBatterySession.challengeSize
        connection.receive(minimumIncompleteLength: size, maximumLength: size) { data, _, _, error in
            guard error == nil, let data, data.count == size else { completion(.failure(BatterySyncError.authentication)); return }
            completion(.success(SecureBatterySession(credential: pairing, challenge: data)))
        }
    }

    static func send(_ status: BatteryStatus, on connection: NWConnection, session: SecureBatterySession, completion: @escaping (Result<SecureBatterySession, Error>) -> Void) {
        do {
            let frame = try session.seal(JSONEncoder().encode(status))
            var data = frame
            data.append(0x0A)
            connection.send(content: data, completion: .contentProcessed { error in
                guard error == nil else { completion(.failure(BatterySyncError.connection)); return }
                let size = SecureBatterySession.acknowledgementSize
                connection.receive(minimumIncompleteLength: size, maximumLength: size) { acknowledgement, _, _, error in
                    guard error == nil, let acknowledgement, session.verifies(acknowledgement, for: frame) else {
                        completion(.failure(BatterySyncError.authentication)); return
                    }
                    var nextSession = session
                    nextSession.advance()
                    completion(.success(nextSession))
                }
            })
        } catch { completion(.failure(error)) }
    }
}

/// Bounded, single-reading sync used by App Intents and BGAppRefreshTask.
final class OneShotBatterySync {
    enum Source { case background, shortcut }
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var timeout: DispatchWorkItem?
    private var completion: ((Result<Int, Error>) -> Void)?
    private var finished = false
    private var retry: DispatchWorkItem?
    private var attemptCount = 0
    private var stage = "finding the paired Mac"
    private var waitingError: String?

    func start(source: Source, percentageOverride: Int? = nil, completion: @escaping (Result<Int, Error>) -> Void) {
        guard !finished, self.completion == nil else { completion(.failure(CancellationError())); return }
        self.completion = completion
        do {
            guard let pairing = try PairingStore.load(PairingStore.phoneAccount), let deviceID = pairing.deviceID else { throw BatterySyncError.unpaired }
            if let percentageOverride, !(0...100).contains(percentageOverride) { throw BatterySyncError.invalidPercentage }
            let device = UIDevice.current
            device.isBatteryMonitoringEnabled = true
            if device.batteryState == .unknown || (percentageOverride == nil && device.batteryLevel < 0) {
                // A cold background launch may need a moment for UIKit to publish battery data.
                let work = DispatchWorkItem { [weak self] in
                    self?.captureAndDiscover(source: source, percentageOverride: percentageOverride, pairing: pairing, deviceID: deviceID)
                }
                retry = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
            } else {
                captureAndDiscover(source: source, percentageOverride: percentageOverride, pairing: pairing, deviceID: deviceID)
            }
        } catch { finish(.failure(error)) }
    }

    private func captureAndDiscover(source: Source, percentageOverride: Int?, pairing: PairingCredential, deviceID: UUID) {
        guard !finished else { return }
        var status = BatteryReader.read(percentageOverride: percentageOverride)
        guard status.isValid else { finish(.failure(BatterySyncError.unavailable)); return }
        status.deviceID = deviceID
        status.backgroundRefresh = source == .background
        status.shortcutRefresh = source == .shortcut
        status.requestsAcknowledgement = true
        discover(pairing: pairing, status: status)
    }

    private func discover(pairing: PairingCredential, status: BatteryStatus) {
        guard !finished else { return }
        attemptCount += 1
        stage = "finding the paired Mac"
        waitingError = nil
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let error = self.waitingError.map { BatterySyncError.network($0) } ?? .timeout(self.stage)
            self.retryOrFinish(error, pairing: pairing, status: status)
        }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 9, execute: work)
        // The pairing already determines the exact Bonjour service name. If browsing
        // stalls, resolve that service directly on the second attempt.
        if attemptCount == 2 {
            let endpoint = NWEndpoint.service(name: pairing.serviceName, type: "_batterybridge._tcp", domain: "local.", interface: nil)
            connect(endpoint: endpoint, pairing: pairing, status: status)
            return
        }
        let browser = NWBrowser(for: .bonjour(type: "_batterybridge._tcp", domain: nil), using: .tcp)
        self.browser = browser
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self, let browser, self.browser === browser else { return }
            switch state {
            case .waiting(let error): self.waitingError = "Mac discovery waiting: \(error.localizedDescription)"
            case .ready:
                if self.connection == nil { self.waitingError = nil }
            case .failed(let error):
                self.retryOrFinish(.network("Mac discovery failed: \(error.localizedDescription)"), pairing: pairing, status: status)
            default: break
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let self, let browser, self.browser === browser, self.connection == nil,
                  let endpoint = results.first(where: { pairing.matches($0.endpoint) })?.endpoint else { return }
            self.connect(endpoint: endpoint, pairing: pairing, status: status)
        }
        browser.start(queue: .main)
    }

    private func connect(endpoint: NWEndpoint, pairing: PairingCredential, status: BatteryStatus) {
        stage = "connecting to the paired Mac"
        waitingError = nil
        let connection = NWConnection(to: endpoint, using: .tcp)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.connection === connection else { return }
            switch state {
            case .ready:
                let oldBrowser = self.browser
                self.browser = nil
                oldBrowser?.cancel()
                self.stage = "authenticating the Mac"
                self.waitingError = nil
                SecureSyncTransport.handshake(on: connection, pairing: pairing) { [weak self, weak connection] result in
                    guard let self, let connection, self.connection === connection else { return }
                    switch result {
                    case .failure(let error): self.finish(.failure(error))
                    case .success(let session):
                        self.stage = "waiting for the Mac to confirm the update"
                        SecureSyncTransport.send(status, on: connection, session: session) { [weak self, weak connection] result in
                            guard let self, let connection, self.connection === connection else { return }
                            switch result {
                            case .success:
                                SyncReceipt.record(for: pairing)
                                self.finish(.success(status.batteryPercent))
                            case .failure(let error):
                                if let syncError = error as? BatterySyncError, case .connection = syncError {
                                    self.retryOrFinish(.connection, pairing: pairing, status: status)
                                } else {
                                    self.finish(.failure(error))
                                }
                            }
                        }
                    }
                }
            case .waiting(let error): self.waitingError = "Connection waiting: \(error.localizedDescription)"
            case .failed(let error):
                self.retryOrFinish(.network("Connection failed: \(error.localizedDescription)"), pairing: pairing, status: status)
            case .cancelled: self.retryOrFinish(.connection, pairing: pairing, status: status)
            default: break
            }
        }
        connection.start(queue: .main)
    }

    private func retryOrFinish(_ error: BatterySyncError, pairing: PairingCredential, status: BatteryStatus) {
        guard attemptCount < 2 else { finish(.failure(error)); return }
        resetNetwork()
        let work = DispatchWorkItem { [weak self] in
            self?.discover(pairing: pairing, status: status)
        }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    func cancel() { finish(.failure(CancellationError())) }

    private func resetNetwork() {
        timeout?.cancel()
        timeout = nil
        retry?.cancel()
        retry = nil
        let oldBrowser = browser
        browser = nil
        oldBrowser?.cancel()
        let oldConnection = connection
        connection = nil
        oldConnection?.cancel()
    }

    private func finish(_ result: Result<Int, Error>) {
        guard !finished else { return }
        finished = true
        resetNetwork()
        let callback = completion
        completion = nil
        callback?(result)
    }
}
