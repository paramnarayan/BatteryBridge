import Foundation
import Network
import Combine
import UserNotifications

final class MacReceiver: ObservableObject {

    @Published private(set) var status: BatteryStatus?
    @Published private(set) var connectionMessage = "Starting local listener…"
    @Published private(set) var shortcutMessage = "Starting Shortcut receiver…"
    @Published private(set) var lastUpdateSource = "No update received"
    @Published private(set) var lastUpdateText = "Waiting for first update"
    @Published private(set) var isStale = false

    /// Background refresh on iOS is opportunistic, so allow two missed 5-minute windows.
    /// Change this to 5 * 60 if you prefer earlier alerts and can tolerate false alarms.
    private let staleAfterSeconds: TimeInterval = 60
    private let freshnessCheckInterval: TimeInterval = 15

    private let snapshotKey = "BatteryBridge.lastSnapshot.v1"
    private let staleNotificationSentKey = "BatteryBridge.staleNotificationSent.v1"
    private let staleNotificationID = "BatteryBridge.StaleBattery"

    private var listener: NWListener?
    private var shortcutReceiver: BatteryHTTPReceiver?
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

    init() {
        restoreLastSnapshot()
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        requestNotificationPermission()
        startFreshnessMonitor()
        refreshFreshness()
        startTCPListener()
        startShortcutReceiver()
    }

    private func startTCPListener() {
        guard listener == nil else { return }

        do {
            let newListener = try NWListener(using: .tcp)
            newListener.service = NWListener.Service(
                name: "BatteryBridge Mac",
                type: "_batterybridge._tcp",
                domain: nil,
                txtRecord: nil
            )

            newListener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    DispatchQueue.main.async {
                        self?.connectionMessage = "Ready — waiting for your iPhone"
                    }
                case .failed(let error):
                    DispatchQueue.main.async {
                        self?.connectionMessage = "Listener error: \(error.localizedDescription)"
                    }
                case .cancelled:
                    DispatchQueue.main.async {
                        self?.connectionMessage = "Listener stopped"
                    }
                default:
                    break
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }

            listener = newListener
            newListener.start(queue: .main)
        } catch {
            connectionMessage = "Could not start listener: \(error.localizedDescription)"
        }
    }

    private func startShortcutReceiver() {
        guard shortcutReceiver == nil else { return }

        let receiver = BatteryHTTPReceiver(
            onStatus: { [weak self] received in
                self?.recordUpdate(received, source: "Shortcuts · HTTP")
            },
            onMessage: { [weak self] message in
                DispatchQueue.main.async {
                    self?.shortcutMessage = message
                }
            }
        )

        shortcutReceiver = receiver
        receiver.start()
    }

    private func accept(_ connection: NWConnection) {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                DispatchQueue.main.async {
                    self?.connectionMessage = "iPhone connected — receiving live updates"
                }
            case .waiting(let error):
                DispatchQueue.main.async {
                    self?.connectionMessage = "Waiting for network: \(error.localizedDescription)"
                }
            case .failed(let error):
                DispatchQueue.main.async {
                    self?.connectionMessage = "Connection ended: \(error.localizedDescription)"
                }
            case .cancelled:
                DispatchQueue.main.async {
                    self?.connectionMessage = "Waiting for your iPhone"
                }
            default:
                break
            }
        }

        connection.start(queue: .main)
        receiveNextMessage(from: connection, bufferedData: Data())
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

            self?.processCompleteLines(in: &buffer)

            if let error {
                connection.cancel()
                DispatchQueue.main.async {
                    self?.connectionMessage = "Connection ended: \(error.localizedDescription)"
                }
                return
            }

            if isComplete {
                connection.cancel()
                return
            }

            self?.receiveNextMessage(from: connection, bufferedData: buffer)
        }
    }

    private func processCompleteLines(in buffer: inout Data) {
        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[..<newlineIndex])
            buffer.removeSubrange(buffer.startIndex...newlineIndex)

            guard let received = try? JSONDecoder().decode(BatteryStatus.self, from: line) else {
                continue
            }

            recordUpdate(received, source: "iPhone app · TCP")
        }

        if buffer.count > 64 * 1024 {
            buffer.removeAll(keepingCapacity: false)
        }
    }

    private func recordUpdate(_ received: BatteryStatus, source: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }

            let receivedAt = Date()
            self.status = received
            self.lastReceivedAt = receivedAt
            self.lastUpdateSource = source
            self.lastUpdateText = "Just now"
            self.isStale = false
            self.staleNotificationPending = false
            self.hasPostedStaleNotification = false
            UserDefaults.standard.set(false, forKey: self.staleNotificationSentKey)

            let center = UNUserNotificationCenter.current()
            center.removePendingNotificationRequests(withIdentifiers: [self.staleNotificationID])
            center.removeDeliveredNotifications(withIdentifiers: [self.staleNotificationID])

            let snapshot = StoredSnapshot(
                status: received,
                source: source,
                receivedAt: receivedAt
            )
            if let data = try? JSONEncoder().encode(snapshot) {
                UserDefaults.standard.set(data, forKey: self.snapshotKey)
            }

            self.refreshFreshness()
        }
    }

    private func restoreLastSnapshot() {
        guard
            let data = UserDefaults.standard.data(forKey: snapshotKey),
            let snapshot = try? JSONDecoder().decode(StoredSnapshot.self, from: data)
        else {
            return
        }

        status = snapshot.status
        lastUpdateSource = snapshot.source
        lastReceivedAt = snapshot.receivedAt
        hasPostedStaleNotification = UserDefaults.standard.bool(forKey: staleNotificationSentKey)
    }

    private func startFreshnessMonitor() {
        guard freshnessTimer == nil else { return }

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + freshnessCheckInterval, repeating: freshnessCheckInterval)
        timer.setEventHandler { [weak self] in
            self?.refreshFreshness()
        }
        freshnessTimer = timer
        timer.resume()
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

        if shouldBeStale && !hasPostedStaleNotification {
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
        guard notificationsAllowed,
              staleNotificationPending,
              !hasPostedStaleNotification else { return }

        hasPostedStaleNotification = true
        staleNotificationPending = false
        UserDefaults.standard.set(true, forKey: staleNotificationSentKey)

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
        freshnessTimer?.cancel()
        listener?.cancel()
        shortcutReceiver?.stop()
    }
}
