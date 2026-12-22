import SwiftUI
import AppKit
import ServiceManagement

@main
struct BatteryBridgeMacApp: App {
    @StateObject private var receiver: MacReceiver

    init() {
        let receiver: MacReceiver
        if ProcessInfo.processInfo.arguments.contains("--ui-testing") || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            let suite = "BatteryBridge.ui-tests"
            let defaults = UserDefaults(suiteName: suite) ?? .standard
            defaults.removePersistentDomain(forName: suite)
            receiver = MacReceiver(account: "ui-test-\(UUID().uuidString)", defaults: defaults)
        } else {
            receiver = MacReceiver()
        }
        _receiver = StateObject(wrappedValue: receiver)
        receiver.start()
    }

    var body: some Scene {
        MenuBarExtra {
            BatteryMenuView(receiver: receiver)
        } label: {
            Label(receiver.status.map { "\($0.batteryPercent)%" + (receiver.isStale ? " ·" : "") } ?? "BatteryBridge",
                  systemImage: receiver.status?.symbol ?? "battery.0percent")
                .accessibilityLabel(receiver.isStale ? "Last known iPhone battery" : "iPhone battery")
                .accessibilityIdentifier("batteryBridgeMenu")
        }
        .menuBarExtraStyle(.window)
        Window("BatteryBridge Settings", id: "battery-settings") { BatterySettingsView(receiver: receiver) }
            .windowResizability(.contentSize)
            .defaultLaunchBehavior(.suppressed)
    }
}

private struct BatteryMenuView: View {
    @ObservedObject var receiver: MacReceiver
    @Environment(\.openWindow) private var openWindow
    @State private var confirmingRevocation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("BatteryBridge", systemImage: "iphone")
                    .font(.headline)
                Spacer()
                Image(systemName: receiver.hasLiveConnection ? "checkmark.circle.fill" : "wifi.slash")
                    .foregroundStyle(receiver.hasLiveConnection ? Color.green : Color.secondary)
                    .accessibilityLabel(receiver.hasLiveConnection ? "Live connection" : "No live connection")
            }
            if let status = receiver.status {
                Text(status.deviceName).font(.subheadline).foregroundStyle(.secondary)
                HStack(alignment: .firstTextBaseline) {
                    Text("\(status.batteryPercent)%").font(.system(size: 42, weight: .semibold, design: .rounded)).monospacedDigit()
                    Spacer()
                    Label(status.batteryState.capitalized, systemImage: status.symbol).font(.caption)
                }
                ProgressView(value: Double(status.batteryPercent), total: 100)
                    .tint(status.batteryPercent <= receiver.preferences.lowThreshold ? .orange : .green)
                Label(receiver.isStale ? "Last known reading" : receiver.hasLiveConnection ? "Live connection" : "Last confirmed reading", systemImage: receiver.isStale ? "clock.badge.exclamationmark" : "checkmark.circle")
                    .font(.caption).foregroundStyle(receiver.isStale ? Color.orange : Color.secondary)
                Text("Updated \(receiver.lastUpdateText) · \(receiver.lastUpdateSource)")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Waiting for battery information").font(.title3)
            }
            Text(receiver.connectionMessage).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            if let pairing = receiver.pairing {
                if let device = pairing.deviceName {
                    Label("Paired with \(device)", systemImage: "lock.shield.fill").font(.caption)
                } else {
                    Text("Open the iPhone app and paste your pairing code.").font(.caption)
                    Button("Copy pairing code") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(pairing.pairingCode, forType: .string)
                    }
                }
                Button("Revoke iPhone access", role: .destructive) { confirmingRevocation = true }
            } else {
                Button("Pair iPhone") { receiver.createPairing() }.buttonStyle(.borderedProminent)
            }
            if !receiver.pairingMessage.isEmpty {
                Text(receiver.pairingMessage).font(.caption).foregroundStyle(.secondary)
            }
            Text("For charging automations, use Sync Battery to Mac in Shortcuts on your iPhone.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Button {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "battery-settings")
                } label: { Label("Settings", systemImage: "gear") }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
        }
        .padding(16)
        .frame(width: 330)
        .confirmationDialog("Revoke paired iPhone?", isPresented: $confirmingRevocation) {
            Button("Revoke access", role: .destructive) { receiver.revokePairing() }
        } message: { Text("The phone will need a new pairing code to reconnect.") }
    }
}

private struct BatterySettingsView: View {
    @ObservedObject var receiver: MacReceiver
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError = ""

    var body: some View {
        Form {
            Section("Notifications") {
                Toggle("Low battery alert", isOn: $receiver.preferences.lowEnabled)
                    .accessibilityIdentifier("lowBatteryAlert")
                Stepper("Low battery threshold: \(receiver.preferences.lowThreshold)%", value: $receiver.preferences.lowThreshold, in: 5...50, step: 5)
                    .disabled(!receiver.preferences.lowEnabled)
                Toggle("Charge target alert", isOn: $receiver.preferences.chargeEnabled)
                Stepper("Charge target: \(receiver.preferences.chargeThreshold)%", value: $receiver.preferences.chargeThreshold, in: 55...100, step: 5)
                    .disabled(!receiver.preferences.chargeEnabled)
                Toggle("Stale reading alert", isOn: $receiver.preferences.staleEnabled)
            }
            Section("Freshness") {
                Stepper("Live connection: \(receiver.preferences.liveFreshnessMinutes) min", value: $receiver.preferences.liveFreshnessMinutes, in: 1...15)
                Stepper("Background updates: \(receiver.preferences.backgroundFreshnessMinutes) min", value: $receiver.preferences.backgroundFreshnessMinutes, in: 5...120, step: 5)
            }
            Section("General") {
                Toggle("Launch at login", isOn: Binding(get: { loginStatus == .enabled || loginStatus == .requiresApproval }, set: setLaunchAtLogin))
                if loginStatus == .requiresApproval {
                    Button("Open Login Items settings") { SMAppService.openSystemSettingsLoginItems() }
                }
                if !loginError.isEmpty { Text(loginError).foregroundStyle(.red).font(.caption) }
                LabeledContent("Paired iPhone", value: receiver.pairing?.deviceName ?? "Waiting for pairing")
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 460)
        .onAppear { loginStatus = SMAppService.mainApp.status }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            loginError = ""
        } catch { loginError = error.localizedDescription }
        loginStatus = SMAppService.mainApp.status
    }
}
