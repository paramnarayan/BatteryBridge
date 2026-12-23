import Foundation

/// The small, versionable payload sent from the iPhone to the Mac.
struct BatteryStatus: Codable {
    let deviceName: String
    /// -1 means iOS hasn't provided a valid battery level yet.
    let batteryPercent: Int
    /// One of: charging, unplugged, full, unknown.
    let batteryState: String
    let updatedAt: Date
    var backgroundRefresh: Bool? = nil
    var requestsAcknowledgement: Bool? = nil
    var deviceID: UUID? = nil
    var protocolVersion: Int? = 1
    var shortcutRefresh: Bool? = nil
    var reportedByShortcut: Bool? = nil
    /// Time of the percentage measurement when reusing a recent Shortcuts reading.
    var percentageMeasuredAt: Date? = nil

    var source: String {
        if shortcutRefresh == true { return "Shortcuts · secure" }
        if backgroundRefresh == true { return "iPhone background · TCP" }
        return "iPhone app · TCP"
    }

    var isOneShot: Bool { backgroundRefresh == true || shortcutRefresh == true }

    var symbol: String {
        if batteryPercent < 0 { return "battery.0percent" }
        if batteryState == "charging" { return "battery.100percent.bolt" }
        switch batteryPercent {
        case 0...12: return "battery.0percent"
        case 13...37: return "battery.25percent"
        case 38...62: return "battery.50percent"
        case 63...87: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    func isAcceptable(at receivedAt: Date) -> Bool {
        isValid && updatedAt <= receivedAt.addingTimeInterval(300)
    }

    func supersedes(_ previous: BatteryStatus?, receivedAt: Date = Date()) -> Bool {
        isAcceptable(at: receivedAt) && (previous.map {
            !$0.isAcceptable(at: receivedAt) || updatedAt > $0.updatedAt
        } ?? true)
    }

    var isValid: Bool {
        (protocolVersion == nil || protocolVersion == 1) &&
            updatedAt.timeIntervalSinceReferenceDate.isFinite &&
            (0...100).contains(batteryPercent) &&
            ["charging", "unplugged", "full", "unknown"].contains(batteryState) &&
            !deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
