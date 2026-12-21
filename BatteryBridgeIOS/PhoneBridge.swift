import Foundation
import Network
import UIKit
import Combine

/// Owns the iPhone's current battery reading and the connection to the Mac.
/// While the app is in the foreground, it refreshes the local reading every
/// 15 seconds as a fallback to UIKit's battery-change notifications.
final class PhoneBridge: ObservableObject {
    @Published private(set) var connectionMessage = "Not connected"
    @Published private(set) var batterySummary = "Reading battery…"
    @Published private(set) var lastReadAt: Date?

    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var batteryObservers: [NSObjectProtocol] = []
    private var foregroundTimer: Timer?
    private var hasStarted = false
    private var connectionIsReady = false

    
    func start() {
        guard !hasStarted else { return }

        hasStarted = true

        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true

        let center = NotificationCenter.default

        batteryObservers.append(
            center.addObserver(
                forName: UIDevice.batteryLevelDidChangeNotification,
                object: device,
                queue: .main
            ) { [weak self] _ in
                self?.refreshAndSendBatteryStatus()
            }
        )

        batteryObservers.append(
            center.addObserver(
                forName: UIDevice.batteryStateDidChangeNotification,
                object: device,
                queue: .main
            ) { [weak self] _ in
                self?.refreshAndSendBatteryStatus()
            }
        )

        // IMPORTANT: Start the timer immediately.
        startForegroundPolling()

        // Read the battery immediately.
        refreshAndSendBatteryStatus()

        // Discover the Mac.
        startBrowsing()
    }


    /// Call with true when the app becomes active and false when it enters
    /// the background. The polling timer is intentionally foreground-only.
    func setAppActive(_ active: Bool) {
        if active {
            UIDevice.current.isBatteryMonitoringEnabled = true
            startForegroundPolling()
            refreshAndSendBatteryStatus()
            if browser == nil && connection == nil {
                startBrowsing()
            }
        } else {
            foregroundTimer?.invalidate()
            foregroundTimer = nil
        }
    }

    func reconnect() {
        connectionIsReady = false
        connection?.cancel()
        connection = nil
        browser?.cancel()
        browser = nil
        connectionMessage = "Searching for your Mac…"
        refreshAndSendBatteryStatus()
        startBrowsing()
    }

    /// Refreshes the iPhone screen and sends the latest reading to the Mac
    /// whenever the foreground TCP connection is ready.
    func sendBatteryStatus() {
        refreshAndSendBatteryStatus()
    }

    private func startForegroundPolling() {
        foregroundTimer?.invalidate()
        foregroundTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.refreshAndSendBatteryStatus()
        }
    }

    private func refreshAndSendBatteryStatus() {
        let status = makeCurrentStatus()
        batterySummary = status.batteryPercent >= 0
            ? "\(status.batteryPercent)% · \(status.batteryState)"
            : "Battery level unavailable"
        lastReadAt = Date()

        guard connectionIsReady, let connection else { return }

        do {
            var data = try JSONEncoder().encode(status)
            data.append(0x0A) // MacReceiver expects newline-delimited JSON.

            connection.send(content: data, completion: .contentProcessed { [weak self] error in
                guard let error else { return }
                DispatchQueue.main.async {
                    self?.connectionMessage = "Send failed: \(error.localizedDescription)"
                }
            })
        } catch {
            connectionMessage = "Could not encode battery status: \(error.localizedDescription)"
        }
    }

    private func makeCurrentStatus() -> BatteryStatus {

        let device = UIDevice.current
        let rawLevel = device.batteryLevel

        let percent = rawLevel < 0
            ? -1
            : min(100, max(0, Int(
                (Double(rawLevel) * 100.0).rounded()
            )))

        print("========== BATTERYBRIDGE DEBUG ==========")
        print("Raw battery: \(String(format: "%.8f", Double(rawLevel)))")
        print("Calculated: \(percent)%")
        print("Battery state: \(device.batteryState.rawValue)")
        print("=========================================")

        let result = BatteryStatus(
            deviceName: device.name,
            batteryPercent: percent,
            batteryState: batteryStateName(device.batteryState),
            updatedAt: Date()
        )

        print("Final BatteryStatus: \(result.batteryPercent)%")

        return result
    }

    private func startBrowsing() {
        guard browser == nil, connection == nil else { return }

        let descriptor = NWBrowser.Descriptor.bonjour(
            type: "_batterybridge._tcp",
            domain: nil
        )
        let newBrowser = NWBrowser(for: descriptor, using: .tcp)

        newBrowser.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                DispatchQueue.main.async {
                    self?.connectionMessage = "Searching for BatteryBridge on your Wi-Fi…"
                }
            case .failed(let error):
                DispatchQueue.main.async {
                    self?.connectionMessage = "Discovery failed: \(error.localizedDescription)"
                    self?.browser = nil
                }
            default:
                break
            }
        }

        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.connection == nil else { return }
            guard let endpoint = results.first?.endpoint else {
                DispatchQueue.main.async {
                    self.connectionMessage = "No Mac found yet — keep BatteryBridge open on your Mac"
                }
                return
            }
            self.connect(to: endpoint)
        }

        browser = newBrowser
        newBrowser.start(queue: .main)
    }

    private func connect(to endpoint: NWEndpoint) {
        guard connection == nil else { return }

        let newConnection = NWConnection(to: endpoint, using: .tcp)
        connection = newConnection
        connectionIsReady = false
        connectionMessage = "Found Mac — connecting…"

        newConnection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }

            switch state {
            case .ready:
                self.connectionIsReady = true
                self.connectionMessage = "Connected to Mac"
                self.refreshAndSendBatteryStatus()

            case .waiting(let error):
                self.connectionMessage = "Waiting for network: \(error.localizedDescription)"

            case .failed(let error):
                self.connectionIsReady = false
                self.connectionMessage = "Connection failed: \(error.localizedDescription)"
                self.connection = nil
                self.browser?.cancel()
                self.browser = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    self?.startBrowsing()
                }

            case .cancelled:
                self.connectionIsReady = false
                self.connection = nil

            default:
                break
            }
        }

        newConnection.start(queue: .main)
    }

    private func batteryStateName(_ state: UIDevice.BatteryState) -> String {
        switch state {
        case .charging: return "charging"
        case .unplugged: return "unplugged"
        case .full: return "full"
        case .unknown: return "unknown"
        @unknown default: return "unknown"
        }
    }

    deinit {
        foregroundTimer?.invalidate()
        batteryObservers.forEach(NotificationCenter.default.removeObserver)
        browser?.cancel()
        connection?.cancel()
    }
}
