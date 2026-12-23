import SwiftUI

@main
struct BatteryBridgeIOSApp: App {
    init() { BackgroundBatteryRefresh.register() }

    var body: some Scene {
        WindowGroup { PhoneContentView() }
    }
}

private struct PhoneContentView: View {
    @StateObject private var bridge = PhoneBridge()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @AppStorage(ShortcutSyncAttempt.storageKey) private var shortcutAttemptData = Data()
    @State private var pairingCode = ""
    @State private var showingPairing = false
    @State private var confirmingForget = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    batteryCard
                    connectionCard
                    if bridge.pairing != nil { automationCard }
                    troubleshooting
                }
                .padding(20)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("BatteryBridge")
        }
        .sheet(isPresented: $showingPairing, onDismiss: { pairingCode = "" }) {
            NavigationStack {
                Form {
                    Section {
                        Text("On your Mac, open BatteryBridge, select Pair iPhone and copy the code.")
                        SecureField("Pairing code", text: $pairingCode)
                            .accessibilityIdentifier("pairingCode")
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if !bridge.pairingMessage.isEmpty { Text(bridge.pairingMessage).font(.caption).accessibilityIdentifier("pairingFeedback") }
                        Button("Pair") {
                            bridge.pair(using: pairingCode)
                            if bridge.pairing != nil { showingPairing = false }
                        }
                        .disabled(pairingCode.isEmpty)
                    }
                }
                .navigationTitle("Pair Mac")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showingPairing = false } } }
            }
        }
        .confirmationDialog("Forget paired Mac?", isPresented: $confirmingForget) {
            Button("Forget Mac", role: .destructive) { bridge.forgetPairing() }
        } message: {
            Text("Revoke access on the Mac and generate a new code to pair again.")
        }
        .onAppear {
            bridge.start()
            bridge.setAppActive(scenePhase == .active)
            BackgroundBatteryRefresh.scheduleNext()
        }
        .onChange(of: scenePhase) { _, phase in
            bridge.setAppActive(phase == .active)
            if phase == .background { BackgroundBatteryRefresh.scheduleNext() }
        }
    }

    private var batteryCard: some View {
        VStack(spacing: 14) {
            let status = bridge.batteryStatus
            Image(systemName: status?.symbol ?? "battery.0percent")
                .font(.system(size: 76, weight: .light))
                .foregroundStyle((status?.batteryPercent ?? -1) <= 20 ? Color.orange : Color.green)
                .accessibilityHidden(true)
            Text(status.map { $0.batteryPercent >= 0 ? "\($0.batteryPercent)%" : "—" } ?? "—")
                .font(.system(size: 56, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .accessibilityLabel("Battery percentage")
            Text((status?.batteryPercent ?? -1) >= 0 ? (status?.batteryState.capitalized ?? "Unknown") : "Battery level unavailable")
                .font(.subheadline).foregroundStyle(.secondary)
            if let status, status.batteryPercent >= 0 {
                ProgressView(value: Double(status.batteryPercent), total: 100).tint(.green)
            }
            if let date = bridge.lastReadAt {
                Text("\(status?.reportedByShortcut == true ? "Shortcuts reading" : "iOS estimate") · \(date.formatted(date: .omitted, time: .standard))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
    }

    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(bridge.pairing?.macName ?? (bridge.pairing == nil ? "Connect your Mac" : "Paired Mac"), systemImage: "laptopcomputer")
                .font(.headline)
            Text(bridge.connectionMessage).font(.subheadline).foregroundStyle(.secondary)
            if let date = bridge.lastSyncAt {
                LabeledContent("Last confirmed sync", value: date.formatted(date: .abbreviated, time: .shortened)).font(.caption)
            }
            if !bridge.pairingMessage.isEmpty { Text(bridge.pairingMessage).font(.caption).foregroundStyle(.secondary) }
            if bridge.pairing == nil {
                Button { showingPairing = true } label: { Label("Pair with Mac", systemImage: "lock.shield").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
            } else {
                Button { bridge.sendBatteryStatus() } label: { Label("Sync Now", systemImage: "arrow.trianglehead.clockwise").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                Button("Reconnect") { bridge.reconnect() }.buttonStyle(.bordered)
                Button("Forget Mac", role: .destructive) { confirmingForget = true }.font(.subheadline)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
    }

    private var automationCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Automatic updates", systemImage: "bolt.badge.clock").font(.headline)
            Text("In Shortcuts, add Get Battery Level, then Sync Battery to Mac. Set Battery Percentage to the Battery Level result. Use this in an app-opened, charger or battery-level automation and choose Run Immediately when available.")
                .font(.subheadline).foregroundStyle(.secondary)
            if let attempt = try? JSONDecoder().decode(ShortcutSyncAttempt.self, from: shortcutAttemptData) {
                LabeledContent("Last Shortcut attempt", value: attempt.startedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                if let failure = attempt.failure {
                    Text(failure).font(.caption).foregroundStyle(.red)
                } else if attempt.completedAt == nil {
                    Text("The last Shortcut has not reported completion.").font(.caption).foregroundStyle(.secondary)
                }
                if let lastSuccess = attempt.lastSuccessfulAt {
                    LabeledContent("Last Shortcut success", value: lastSuccess.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("No Shortcut attempts recorded yet.").font(.caption).foregroundStyle(.secondary)
            }
            Text("iOS schedules background refresh when resources permit.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
    }

    private var troubleshooting: some View {
        DisclosureGroup("Troubleshoot connection") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Keep both devices on the same Wi-Fi and BatteryBridge running on your Mac. Allow Local Network access for BatteryBridge in Settings.")
                Button("Open app settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.top, 6)
        }
    }
}
