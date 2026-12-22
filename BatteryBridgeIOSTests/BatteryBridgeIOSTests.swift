import XCTest
@testable import BatteryBridgeIOS

final class BatteryBridgeIOSTests: XCTestCase {
    @MainActor
    func testBackgroundPayloadRequestsAcknowledgement() throws {
        var status = BatteryStatus(deviceName: "iPhone", batteryPercent: 50, batteryState: "charging", updatedAt: Date())
        status.backgroundRefresh = true
        status.requestsAcknowledgement = true
        let data = try JSONEncoder().encode(status)
        let decoded = try JSONDecoder().decode(BatteryStatus.self, from: data)
        XCTAssertEqual(decoded.backgroundRefresh, true)
        XCTAssertEqual(decoded.requestsAcknowledgement, true)
        XCTAssertEqual(decoded.batteryPercent, 50)
    }
}

extension BatteryBridgeIOSTests {
    @MainActor
    func testPairedBackgroundPayloadAndAuthenticatedAcknowledgement() throws {
        let credential = PairingCredential.generate()
        let deviceID = UUID()
        let paired = try XCTUnwrap(PairingCredential.fromCode(credential.code, deviceID: deviceID))
        let status = BatteryStatus(deviceName: "iPhone", batteryPercent: 50, batteryState: "charging", updatedAt: Date(), backgroundRefresh: true, requestsAcknowledgement: true, deviceID: deviceID)
        let challenge = SecureBatterySession.newChallenge()
        let phone = SecureBatterySession(credential: paired, challenge: challenge)
        let mac = SecureBatterySession(credential: credential, challenge: challenge)
        let frame = try phone.seal(JSONEncoder().encode(status))
        let decoded = try JSONDecoder().decode(BatteryStatus.self, from: mac.open(frame))
        XCTAssertEqual(decoded.deviceID, deviceID)
        XCTAssertEqual(decoded.backgroundRefresh, true)
        XCTAssertTrue(phone.verifies(mac.acknowledgement(for: frame), for: frame))
    }
}

extension BatteryBridgeIOSTests {
    @MainActor
    func testShortcutsPayloadUsesSecureOneShotSource() throws {
        let credential = PairingCredential.generate()
        let deviceID = UUID()
        let status = BatteryStatus(deviceName: "iPhone", batteryPercent: 21, batteryState: "unplugged", updatedAt: Date(), deviceID: deviceID, shortcutRefresh: true)
        let session = SecureBatterySession(credential: credential, challenge: SecureBatterySession.newChallenge())
        let frame = try session.seal(JSONEncoder().encode(status))
        let decoded = try JSONDecoder().decode(BatteryStatus.self, from: session.open(frame))
        XCTAssertTrue(decoded.isOneShot)
        XCTAssertEqual(decoded.source, "Shortcuts · secure")
        XCTAssertEqual(decoded.protocolVersion, 1)
        XCTAssertTrue(session.verifies(session.acknowledgement(for: frame), for: frame))
    }

    @MainActor
    func testSyncReceiptIsScopedToPairing() {
        let first = PairingCredential.generate()
        let second = PairingCredential.generate()
        defer { SyncReceipt.clear(for: first); SyncReceipt.clear(for: second) }
        let date = Date(timeIntervalSinceReferenceDate: 42)
        SyncReceipt.record(for: first, at: date)
        XCTAssertEqual(SyncReceipt.date(for: first), date)
        XCTAssertNil(SyncReceipt.date(for: second))
        SyncReceipt.clear(for: first)
        XCTAssertNil(SyncReceipt.date(for: first))
    }
}

extension BatteryBridgeIOSTests {
    @MainActor
    func testBatteryPercentageDoesNotRoundUpFractionalCharge() {
        XCTAssertEqual(BatteryReader.percentage(from: 0.399), 39)
        XCTAssertEqual(BatteryReader.percentage(from: 0.395), 39)
        XCTAssertEqual(BatteryReader.percentage(from: 0.405), 40)
        for percent in 0...100 {
            XCTAssertEqual(BatteryReader.percentage(from: Float(percent) / 100), percent)
        }
        XCTAssertEqual(BatteryReader.percentage(from: -1), -1)
        XCTAssertEqual(BatteryReader.percentage(from: .nan), -1)
        XCTAssertEqual(BatteryReader.percentage(from: .infinity), -1)
        XCTAssertEqual(BatteryReader.percentage(from: Float.greatestFiniteMagnitude), 100)
    }

    @MainActor
    func testShortcutReadingPreserves39WhenUIKitReports40() throws {
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        let reading = try XCTUnwrap(BatteryReader.shortcutReading(override: 39, uiKitPercentage: 40, cached: nil, at: now))
        XCTAssertEqual(reading.percentage, 39)
        XCTAssertEqual(reading.measuredAt, now)
        XCTAssertEqual(BatteryReader.shortcutReading(override: nil, uiKitPercentage: 40, cached: reading, at: now.addingTimeInterval(15))?.percentage, 39)
        XCTAssertNil(BatteryReader.shortcutReading(override: nil, uiKitPercentage: 45, cached: reading, at: now.addingTimeInterval(15)))
        XCTAssertNil(BatteryReader.shortcutReading(override: nil, uiKitPercentage: 40, cached: reading, at: now.addingTimeInterval(60)))
        XCTAssertNil(BatteryReader.shortcutReading(override: 101, uiKitPercentage: 40, cached: nil, at: now))
    }
}
