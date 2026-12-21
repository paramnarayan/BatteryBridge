import BackgroundTasks
import Foundation
import Network
import UIKit

/// Requests an opportunistic iOS background refresh. The 5-minute date is an
/// earliest-allowed time, not a guaranteed execution interval.
enum BackgroundBatteryRefresh {

    static let taskIdentifier = "com.param.BatteryBridgeIOS.battery-refresh"
    private static var didRegister = false
    private static var activeRun: BackgroundBatteryRefreshRun?

    static func register() {
        guard !didRegister else { return }
        didRegister = true

        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: taskIdentifier,
            using: DispatchQueue.main
        ) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }

            handle(refreshTask)
        }
    }

    static func scheduleNext() {
        let request = BGAppRefreshTaskRequest(identifier: taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 5 * 60)

        do {
            try BGTaskScheduler.shared.submit(request)
            NSLog("BatteryBridge: requested next background refresh (earliest in 5 minutes).")
        } catch {
            NSLog("BatteryBridge: could not schedule background refresh: %@", error.localizedDescription)
        }
    }

    private static func handle(_ task: BGAppRefreshTask) {
        // Resubmit early so another refresh is pending if iOS grants this one.
        scheduleNext()

        let run = BackgroundBatteryRefreshRun(task: task) {
            activeRun = nil
        }
        activeRun = run
        run.start()
    }
}

private final class BackgroundBatteryRefreshRun {

    private let task: BGAppRefreshTask
    private let onFinish: () -> Void
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var timeoutWorkItem: DispatchWorkItem?
    private var hasFinished = false

    init(task: BGAppRefreshTask, onFinish: @escaping () -> Void) {
        self.task = task
        self.onFinish = onFinish
    }

    func start() {
        task.expirationHandler = { [weak self] in
            self?.finish(success: false)
        }

        UIDevice.current.isBatteryMonitoringEnabled = true
        let device = UIDevice.current
        let rawLevel = device.batteryLevel
        guard rawLevel >= 0 else {
            finish(success: false)
            return
        }

        let status = BatteryStatus(
            deviceName: device.name,
            batteryPercent: Int((rawLevel * 100).rounded()),
            batteryState: batteryStateName(device.batteryState),
            updatedAt: Date()
        )

        let timeout = DispatchWorkItem { [weak self] in
            self?.finish(success: false)
        }
        timeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: timeout)

        let descriptor = NWBrowser.Descriptor.bonjour(
            type: "_batterybridge._tcp",
            domain: nil
        )
        let newBrowser = NWBrowser(for: descriptor, using: .tcp)

        newBrowser.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed:
                self?.finish(success: false)
            default:
                break
            }
        }

        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self,
                  self.connection == nil,
                  let endpoint = results.first?.endpoint else { return }
            self.connect(to: endpoint, status: status)
        }

        browser = newBrowser
        newBrowser.start(queue: .main)
    }

    private func connect(to endpoint: NWEndpoint, status: BatteryStatus) {
        browser?.cancel()
        browser = nil

        let newConnection = NWConnection(to: endpoint, using: .tcp)
        connection = newConnection

        newConnection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.send(status, over: newConnection)
            case .failed, .cancelled:
                self?.finish(success: false)
            default:
                break
            }
        }

        newConnection.start(queue: .main)
    }

    private func send(_ status: BatteryStatus, over connection: NWConnection) {
        do {
            var data = try JSONEncoder().encode(status)
            data.append(0x0A) // Existing Mac TCP receiver expects newline-delimited JSON.

            connection.send(content: data, completion: .contentProcessed { [weak self] error in
                self?.finish(success: error == nil)
            })
        } catch {
            finish(success: false)
        }
    }

    private func batteryStateName(_ state: UIDevice.BatteryState) -> String {
        switch state {
        case .charging: return "charging"
        case .full: return "full"
        case .unplugged: return "unplugged"
        case .unknown: return "unknown"
        @unknown default: return "unknown"
        }
    }

    private func finish(success: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.hasFinished else { return }
            self.hasFinished = true
            self.timeoutWorkItem?.cancel()
            self.browser?.cancel()
            self.connection?.cancel()
            self.task.expirationHandler = nil
            self.task.setTaskCompleted(success: success)
            self.onFinish()
            NSLog("BatteryBridge: background refresh completed, success=%@", success ? "true" : "false")
        }
    }
}
