import SwiftUI

@main
struct BatteryBridgeMacApp: App {

    @StateObject private var receiver: MacReceiver

    init() {
        let receiver = MacReceiver()
        _receiver = StateObject(wrappedValue: receiver)
        receiver.start()
    }

    var body: some Scene {
        MenuBarExtra {
            BatteryMenuView(receiver: receiver)
        } label: {
            if let status = receiver.status, status.batteryPercent >= 0 {
                Label("\(status.batteryPercent)%", systemImage: "battery.100percent")
            } else {
                Label("BatteryBridge", systemImage: "battery.0")
            }
        }
        .menuBarExtraStyle(.window)
    }
}

private struct BatteryMenuView: View {

    @ObservedObject var receiver: MacReceiver

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "iphone")
                Text("BatteryBridge")
                    .font(.headline)
                Spacer()
                Circle()
                    .fill(receiver.isStale ? Color.orange : Color.green)
                    .frame(width: 8, height: 8)
            }

            if let status = receiver.status {
                Text(status.deviceName)
                    .foregroundStyle(.secondary)

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(status.batteryPercent >= 0 ? "\(status.batteryPercent)%" : "--%")
                        .font(.system(size: 30, weight: .semibold, design: .rounded))

                    Label(
                        status.batteryState.capitalized,
                        systemImage: batterySymbol(for: status.batteryState)
                    )
                    .font(.subheadline)
                }

                if status.batteryPercent >= 0 {
                    ProgressView(value: Double(status.batteryPercent), total: 100)
                }

                HStack(spacing: 5) {
                    Image(systemName: receiver.isStale ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    Text(receiver.isStale ? "No recent update" : "Recently updated")
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(receiver.isStale ? Color.orange : Color.green)

                Text("Last seen: \(receiver.lastUpdateText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text("Source: \(receiver.lastUpdateSource)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text("Waiting for iPhone…")
                    .font(.title3)
                Text("Open BatteryBridge on your iPhone, or run its Shortcuts automation.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            Text(receiver.connectionMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text(receiver.shortcutMessage)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if receiver.isStale {
                Text("The displayed percentage is the last known value, not a live reading.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(width: 310)
    }

    private func batterySymbol(for state: String) -> String {
        switch state {
        case "charging": return "bolt.fill"
        case "full": return "battery.100percent"
        case "unplugged": return "battery.50percent"
        default: return "battery.0"
        }
    }
}
