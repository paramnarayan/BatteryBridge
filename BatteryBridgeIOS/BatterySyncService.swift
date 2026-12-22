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
                             updatedAt: shortcut?.measuredAt ?? now, reportedByShortcut: shortcut != nil)
    }
}

enum BatterySyncError: LocalizedError {
    case unpaired, unavailable, invalidPercentage, timeout, connection, authentication

    var errorDescription: String? {
        switch self {
        case .unpaired: return "Pair your iPhone with BatteryBridge on your Mac first."
        case .unavailable: return "The iPhone battery reading is unavailable."
        case .invalidPercentage: return "Battery Percentage must be between 0 and 100."
        case .timeout: return "The Mac did not respond. Check Wi-Fi and whether BatteryBridge is running."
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

    func start(source: Source, percentageOverride: Int? = nil, completion: @escaping (Result<Int, Error>) -> Void) {
        guard !finished, self.completion == nil else { completion(.failure(CancellationError())); return }
        self.completion = completion
        do {
            guard let pairing = try PairingStore.load(PairingStore.phoneAccount), let deviceID = pairing.deviceID else { throw BatterySyncError.unpaired }
            if let percentageOverride, !(0...100).contains(percentageOverride) { throw BatterySyncError.invalidPercentage }
            var status = BatteryReader.read(percentageOverride: percentageOverride)
            guard status.isValid else { throw BatterySyncError.unavailable }
            status.deviceID = deviceID
            status.backgroundRefresh = source == .background
            status.shortcutRefresh = source == .shortcut
            status.requestsAcknowledgement = true
            discover(pairing: pairing, status: status)
        } catch { finish(.failure(error)) }
    }

    private func discover(pairing: PairingCredential, status: BatteryStatus) {
        let work = DispatchWorkItem { [weak self] in self?.finish(.failure(BatterySyncError.timeout)) }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: work)
        let browser = NWBrowser(for: .bonjour(type: "_batterybridge._tcp", domain: nil), using: .tcp)
        self.browser = browser
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self, let browser, self.browser === browser else { return }
            if case .failed = state { self.finish(.failure(BatterySyncError.connection)) }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let self, let browser, self.browser === browser,
                  let endpoint = results.first(where: { pairing.matches($0.endpoint) })?.endpoint else { return }
            self.browser = nil
            browser.cancel()
            self.connect(endpoint: endpoint, pairing: pairing, status: status)
        }
        browser.start(queue: .main)
    }

    private func connect(endpoint: NWEndpoint, pairing: PairingCredential, status: BatteryStatus) {
        let connection = NWConnection(to: endpoint, using: .tcp)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.connection === connection else { return }
            switch state {
            case .ready:
                SecureSyncTransport.handshake(on: connection, pairing: pairing) { [weak self, weak connection] result in
                    guard let self, let connection, self.connection === connection else { return }
                    switch result {
                    case .failure(let error): self.finish(.failure(error))
                    case .success(let session):
                        SecureSyncTransport.send(status, on: connection, session: session) { [weak self, weak connection] result in
                            guard let self, let connection, self.connection === connection else { return }
                            switch result {
                            case .success:
                                SyncReceipt.record(for: pairing)
                                self.finish(.success(status.batteryPercent))
                            case .failure(let error): self.finish(.failure(error))
                            }
                        }
                    }
                }
            case .failed, .cancelled: self.finish(.failure(BatterySyncError.connection))
            default: break
            }
        }
        connection.start(queue: .main)
    }

    func cancel() { finish(.failure(CancellationError())) }

    private func finish(_ result: Result<Int, Error>) {
        guard !finished else { return }
        finished = true
        timeout?.cancel()
        let oldBrowser = browser
        browser = nil
        oldBrowser?.cancel()
        let oldConnection = connection
        connection = nil
        oldConnection?.cancel()
        let callback = completion
        completion = nil
        callback?(result)
    }
}
