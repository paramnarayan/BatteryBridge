import Foundation

/// The small, versionable payload sent from the iPhone to the Mac.
struct BatteryStatus: Codable {
    let deviceName: String
    /// -1 means iOS hasn't provided a valid battery level yet.
    let batteryPercent: Int
    /// One of: charging, unplugged, full, unknown.
    let batteryState: String
    let updatedAt: Date
}
