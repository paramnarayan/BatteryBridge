import AppIntents

struct SyncBatteryIntent: AppIntent {
    static let title: LocalizedStringResource = "Sync Battery to Mac"
    static let description = IntentDescription("Send your current iPhone battery level to your paired BatteryBridge Mac. Pass the result of Get Battery Level for a Shortcuts-sourced reading.")
    static let openAppWhenRun = false

    @Parameter(title: "Battery Percentage")
    var batteryPercentage: Int?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let run = OneShotBatterySync()
        let percentage = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                run.start(source: .shortcut, percentageOverride: batteryPercentage) { continuation.resume(with: $0) }
            }
        } onCancel: {
            Task { @MainActor in run.cancel() }
        }
        return .result(dialog: "Synced \(percentage)% battery to your Mac.")
    }
}

struct BatteryBridgeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SyncBatteryIntent(), phrases: ["Sync battery with \(.applicationName)"], shortTitle: "Sync Battery to Mac", systemImageName: "battery.100percent")
    }
}
