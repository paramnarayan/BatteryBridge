import XCTest
import Network
@testable import BatteryBridgeMac

final class BatteryBridgeMacTests: XCTestCase {
    @MainActor
    func testValidBatteryStatus() {
        for percent in [0, 50, 100] {
            XCTAssertTrue(BatteryStatus(deviceName: "iPhone", batteryPercent: percent, batteryState: "charging", updatedAt: Date()).isValid)
        }
        for percent in [-1, 101] {
            XCTAssertFalse(BatteryStatus(deviceName: "iPhone", batteryPercent: percent, batteryState: "charging", updatedAt: Date()).isValid)
        }
        XCTAssertFalse(BatteryStatus(deviceName: "iPhone", batteryPercent: 50, batteryState: "invalid", updatedAt: Date()).isValid)
    }

    @MainActor
    func testFreshnessDependsOnUpdateSourceAndConnection() {
        XCTAssertEqual(MacReceiver.staleInterval(source: "iPhone app · TCP", liveConnection: true), 120)
        XCTAssertEqual(MacReceiver.staleInterval(source: "iPhone app · TCP", liveConnection: false), 900)
        XCTAssertEqual(MacReceiver.staleInterval(source: "iPhone background · TCP", liveConnection: true), 900)
        XCTAssertEqual(MacReceiver.staleInterval(source: "Shortcuts · secure", liveConnection: false), 900)
    }

    @MainActor
    func testLegacyPayloadDecodesWithoutNewFields() throws {
        let data = Data(#"{"deviceName":"iPhone","batteryPercent":50,"batteryState":"unplugged","updatedAt":0}"#.utf8)
        let status = try JSONDecoder().decode(BatteryStatus.self, from: data)
        XCTAssertTrue(status.isValid)
        XCTAssertNil(status.backgroundRefresh)
        XCTAssertNil(status.requestsAcknowledgement)
    }
}

extension BatteryBridgeMacTests {
    @MainActor
    func testEncryptedSessionRejectsTamperingAndReplay() throws {
        let credential = PairingCredential.generate()
        let challenge = SecureBatterySession.newChallenge()
        let client = SecureBatterySession(credential: credential, challenge: challenge)
        var server = SecureBatterySession(credential: credential, challenge: challenge)
        let payload = Data("battery update".utf8)
        let frame = try client.seal(payload)
        XCTAssertEqual(try server.open(frame), payload)
        let ack = server.acknowledgement(for: frame)
        XCTAssertTrue(client.verifies(ack, for: frame))
        XCTAssertFalse(client.verifies(Data(repeating: 0, count: 32), for: frame))
        let wrongKey = SecureBatterySession(credential: .generate(), challenge: challenge)
        XCTAssertThrowsError(try wrongKey.open(frame))
        let otherConnection = SecureBatterySession(credential: credential, challenge: SecureBatterySession.newChallenge())
        XCTAssertThrowsError(try otherConnection.open(frame))
        var changed = try XCTUnwrap(Data(base64Encoded: frame))
        changed[changed.startIndex + 12] ^= 1
        XCTAssertThrowsError(try server.open(changed.base64EncodedData()))
        server.advance()
        XCTAssertThrowsError(try server.open(frame))
        XCTAssertFalse(server.verifies(ack, for: frame))
    }

    @MainActor
    func testPairingCodeAndDeviceBinding() throws {
        var credential = PairingCredential.generate()
        let device = UUID()
        let imported = try XCTUnwrap(PairingCredential.fromCode(credential.code, deviceID: device))
        XCTAssertEqual(credential.serviceName, imported.serviceName)
        XCTAssertNil(PairingCredential.fromCode("123456", deviceID: device))
        XCTAssertTrue(credential.permits(device))
        credential.deviceID = device
        XCTAssertTrue(credential.permits(device))
        XCTAssertFalse(credential.permits(UUID()))
    }


}

extension BatteryBridgeMacTests {
    @MainActor
    func testKeychainCredentialLifecycle() throws {
        let account = "test-\(UUID().uuidString)"
        defer { try? PairingStore.delete(account) }
        XCTAssertNil(try PairingStore.load(account))
        var credential = PairingCredential.generate()
        try PairingStore.save(credential, account: account)
        XCTAssertEqual(try PairingStore.load(account)?.secret, credential.secret)
        credential.deviceID = UUID()
        try PairingStore.save(credential, account: account)
        XCTAssertEqual(try PairingStore.load(account)?.deviceID, credential.deviceID)
        try PairingStore.delete(account)
        XCTAssertNil(try PairingStore.load(account))
    }
}

extension BatteryBridgeMacTests {
    @MainActor
    func testRejectDelayedUpdateAndInvalidTimestamp() {
        let date = Date(timeIntervalSinceReferenceDate: 100)
        let current = BatteryStatus(deviceName: "Phone", batteryPercent: 40, batteryState: "unplugged", updatedAt: date)
        let older = BatteryStatus(deviceName: "Phone", batteryPercent: 90, batteryState: "full", updatedAt: date.addingTimeInterval(-1))
        XCTAssertFalse(older.supersedes(current))
        XCTAssertTrue(current.supersedes(nil))
        XCTAssertFalse(current.supersedes(current))
    }

    @MainActor
    func testChargingChangeSupersedesCachedPercentage() {
        let measuredAt = Date(timeIntervalSinceReferenceDate: 100)
        let unplugged = BatteryStatus(deviceName: "Phone", batteryPercent: 39, batteryState: "unplugged", updatedAt: measuredAt, percentageMeasuredAt: measuredAt)
        let charging = BatteryStatus(deviceName: "Phone", batteryPercent: 39, batteryState: "charging", updatedAt: measuredAt.addingTimeInterval(10), percentageMeasuredAt: measuredAt)
        XCTAssertTrue(charging.supersedes(unplugged))
        XCTAssertFalse(unplugged.supersedes(charging))
    }

    @MainActor
    func testFutureClockReadingCannotPoisonSnapshot() {
        let now = Date(timeIntervalSinceReferenceDate: 10_000)
        let future = BatteryStatus(deviceName: "Phone", batteryPercent: 80, batteryState: "charging", updatedAt: now.addingTimeInterval(3600))
        let normal = BatteryStatus(deviceName: "Phone", batteryPercent: 30, batteryState: "unplugged", updatedAt: now)
        XCTAssertFalse(future.isAcceptable(at: now))
        XCTAssertTrue(normal.isAcceptable(at: now))
        XCTAssertTrue(normal.supersedes(future, receivedAt: now))
    }

    @MainActor
    func testBatteryAlertsOnlyCrossThresholds() {
        let preferences = BatteryPreferences()
        XCTAssertEqual(BatteryAlert.transitions(previous: 21, current: 20, preferences: preferences), [.low])
        XCTAssertEqual(BatteryAlert.transitions(previous: 20, current: 19, preferences: preferences), [])
        XCTAssertEqual(BatteryAlert.transitions(previous: 99, current: 100, preferences: preferences), [.charged])
        XCTAssertEqual(BatteryAlert.transitions(previous: 100, current: 100, preferences: preferences), [])
    }

    @MainActor
    func testVersionedPairingCodeIncludesMacName() throws {
        var credential = PairingCredential.generate()
        credential.macName = "My Mac"
        let imported = try XCTUnwrap(PairingCredential.fromCode(credential.pairingCode, deviceID: UUID()))
        XCTAssertEqual(imported.macName, "My Mac")
        XCTAssertEqual(imported.secret, credential.secret)
    }
}

extension BatteryBridgeMacTests {
    @MainActor
    func testLoopbackSecureSyncFragmentationReplayAndPersistence() async throws {
        let account = "loopback-\(UUID().uuidString)"
        let suite = "BatteryBridge.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let credential = PairingCredential.generate()
        try PairingStore.save(credential, account: account)
        let receiver = MacReceiver(account: account, defaults: defaults)
        defer {
            receiver.revokePairing()
            defaults.removePersistentDomain(forName: suite)
            try? PairingStore.delete(account)
        }
        receiver.start()
        for _ in 0..<100 where receiver.listenerPort == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        let port = try XCTUnwrap(receiver.listenerPort)
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        connection.start(queue: .main)
        defer { connection.cancel() }
        let challengeBytes = await receiveBytes(connection, count: 32)
        let challenge = try XCTUnwrap(challengeBytes)
        var session = SecureBatterySession(credential: credential, challenge: challenge)
        let deviceID = UUID()
        let status = BatteryStatus(deviceName: "Integration iPhone", batteryPercent: 60, batteryState: "charging", updatedAt: Date(), deviceID: deviceID, shortcutRefresh: true)
        let frame = try session.seal(JSONEncoder().encode(status))
        try await sendBytes(Data(frame.prefix(7)), to: connection)
        try await sendBytes(Data(frame.dropFirst(7)) + Data([0x0A]), to: connection)
        let ackBytes = await receiveBytes(connection, count: 32)
        let ack = try XCTUnwrap(ackBytes)
        XCTAssertTrue(session.verifies(ack, for: frame))
        XCTAssertEqual(receiver.status?.batteryPercent, 60)
        XCTAssertEqual(receiver.lastUpdateSource, "Shortcuts · secure")
        XCTAssertEqual(receiver.pairing?.deviceID, deviceID)
        session.advance()
        let older = BatteryStatus(deviceName: status.deviceName, batteryPercent: 80, batteryState: "charging", updatedAt: status.updatedAt.addingTimeInterval(-1), deviceID: deviceID)
        let olderFrame = try session.seal(JSONEncoder().encode(older))
        try await sendBytes(olderFrame + Data([0x0A]), to: connection)
        let olderAckBytes = await receiveBytes(connection, count: 32)
        let olderAck = try XCTUnwrap(olderAckBytes)
        XCTAssertTrue(session.verifies(olderAck, for: olderFrame))
        XCTAssertEqual(receiver.status?.batteryPercent, 60)
        let restored = MacReceiver(account: account, defaults: defaults)
        XCTAssertEqual(restored.status?.batteryPercent, 60)
        try await sendBytes(frame + Data([0x0A]), to: connection)
        let replayAck = await receiveBytes(connection, count: 32)
        XCTAssertNil(replayAck)
        XCTAssertEqual(receiver.status?.batteryPercent, 60)
    }

    @MainActor
    private func receiveBytes(_ connection: NWConnection, count: Int) async -> Data? {
        let timeout = Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { connection.cancel() }
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                continuation.resume(returning: error == nil && data?.count == count ? data : nil)
            }
        }
    }

    @MainActor
    private func sendBytes(_ data: Data, to connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }
}
