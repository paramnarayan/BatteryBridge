import AppIntents

struct SyncBatteryIntent: AppIntent {
    static let title: LocalizedStringResource = "Sync Battery to Mac"
    static let description = IntentDescription("Send your current iPhone battery level to your paired BatteryBridge Mac. Pass the result of Get Battery Level for a Shortcuts-sourced reading.")
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Battery Percentage")
    var batteryPercentage: Int?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let attempt = ShortcutSyncAttempt.begin()
        let run = OneShotBatterySync()
        do {
            let percentage = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await withCheckedThrowingContinuation { continuation in
                    run.start(source: .shortcut, percentageOverride: batteryPercentage) { continuation.resume(with: $0) }
                }
            } onCancel: {
                Task { @MainActor in run.cancel() }
            }
            attempt.complete(error: nil)
            return .result(dialog: "Synced \(percentage)% battery to your Mac.")
        } catch {
            attempt.complete(error: error)
            throw error
        }
    }
}

struct BatteryBridgeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SyncBatteryIntent(), phrases: ["Sync battery with \(.applicationName)"], shortTitle: "Sync Battery to Mac", systemImageName: "battery.100percent")
    }
}
