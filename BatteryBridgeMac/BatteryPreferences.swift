import Foundation
import UserNotifications

struct BatteryPreferences: Codable, Equatable {
    var lowEnabled = true
    var lowThreshold = 20
    var chargeEnabled = true
    var chargeThreshold = 100
    var staleEnabled = true
    var liveFreshnessMinutes = 2
    var backgroundFreshnessMinutes = 15

    static let storageKey = "BatteryBridge.preferences.v1"

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return decoded
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.storageKey) }
    }

    func freshness(source: String, live: Bool) -> TimeInterval {
        TimeInterval((source == "iPhone app · TCP" && live ? max(1, liveFreshnessMinutes) : max(1, backgroundFreshnessMinutes)) * 60)
    }
}

enum BatteryAlert: String {
    case low, charged

    static func transitions(previous: Int?, current: Int, preferences: BatteryPreferences) -> [Self] {
        guard let previous else { return [] }
        var alerts: [Self] = []
        if preferences.lowEnabled, previous > preferences.lowThreshold, current <= preferences.lowThreshold { alerts.append(.low) }
        if preferences.chargeEnabled, previous < preferences.chargeThreshold, current >= preferences.chargeThreshold { alerts.append(.charged) }
        return alerts
    }
}

final class BatteryNotificationManager {
    private let center = UNUserNotificationCenter.current()

    func post(_ alert: BatteryAlert, status: BatteryStatus) {
        let title = alert == .low ? "iPhone battery low" : "iPhone charge target reached"
        post(identifier: "BatteryBridge.\(alert.rawValue)", title: title, body: "\(status.deviceName) is at \(status.batteryPercent)%.")
    }

    func post(identifier: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil)) { error in
            if let error { NSLog("BatteryBridge notification failed: %@", error.localizedDescription) }
        }
    }
}
