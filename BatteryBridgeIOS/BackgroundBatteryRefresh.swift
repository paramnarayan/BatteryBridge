import BackgroundTasks
import Foundation

/// iOS schedules these refreshes opportunistically.
enum BackgroundBatteryRefresh {
    static let taskIdentifier = "com.paramnarayan.batterybridge.ios.battery-refresh"
    private static var didRegister = false
    private static var activeRun: OneShotBatterySync?

    static func register() {
        guard !didRegister else { return }
        didRegister = BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: .main) { task in
            guard let refreshTask = task as? BGAppRefreshTask else { task.setTaskCompleted(success: false); return }
            handle(refreshTask)
        }
    }

    static func scheduleNext() {
        guard (try? PairingStore.load(PairingStore.phoneAccount)) != nil else { return }
        let request = BGAppRefreshTaskRequest(identifier: taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 5 * 60)
        do { try BGTaskScheduler.shared.submit(request) }
        catch { NSLog("BatteryBridge background scheduling failed: %@", error.localizedDescription) }
    }

    private static func handle(_ task: BGAppRefreshTask) {
        scheduleNext()
        guard activeRun == nil else { task.setTaskCompleted(success: false); return }
        let run = OneShotBatterySync()
        activeRun = run
        task.expirationHandler = { [weak run] in DispatchQueue.main.async { run?.cancel() } }
        run.start(source: .background) { result in
            task.expirationHandler = nil
            activeRun = nil
            if case .success = result { task.setTaskCompleted(success: true) }
            else { task.setTaskCompleted(success: false) }
        }
    }
}
