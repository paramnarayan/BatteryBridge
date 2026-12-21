import SwiftUI

@main
struct BatteryBridgeIOSApp: App {
    init() {
        // Register before iOS attempts to launch the app for a background refresh.
        BackgroundBatteryRefresh.register()
    }

    var body: some Scene {
        WindowGroup {
            PhoneContentView()
        }
    }
}

private struct PhoneContentView: View {
    @StateObject private var bridge = PhoneBridge()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 22) {
            Image(systemName: batteryIcon)
                .font(.system(size: 55))
                .foregroundColor(.green)

            Text("BatteryBridge")
                .font(.largeTitle)
                .fontWeight(.bold)

            Text(bridge.batterySummary)
                .font(.title2)
                .fontWeight(.semibold)

            if let lastReadAt = bridge.lastReadAt {
                Text("Last checked: \(lastReadAt.formatted(date: .omitted, time: .standard))")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Divider()

            HStack {
                Text("Connection")
                Spacer()
                Text(bridge.connectionMessage)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.trailing)
            }
            .font(.subheadline)

            Button {
                bridge.reconnect()
            } label: {
                Label("Reconnect to Mac", systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            Spacer()

            Text("Battery details refresh while this app is active. iOS may suspend the app while it is locked, so background updates are best-effort.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(28)
        .onAppear {
            bridge.start()
            bridge.setAppActive(true)
            BackgroundBatteryRefresh.scheduleNext()
        }
        .onChange(of: scenePhase) { newPhase in
            switch newPhase {
            case .active:
                bridge.setAppActive(true)
                bridge.setAppActive(newPhase == .active)
                BackgroundBatteryRefresh.scheduleNext()
            case .background:
                bridge.setAppActive(false)
                BackgroundBatteryRefresh.scheduleNext()
            case .inactive:
                break
            @unknown default:
                break
            }
        }
    }

    private var batteryIcon: String {
        "battery.100percent"
    }
}
