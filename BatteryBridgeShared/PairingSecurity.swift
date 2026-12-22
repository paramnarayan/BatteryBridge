import Foundation
import CryptoKit
import Security
import Network

struct PairingCredential: Codable {
    let secret: Data
    var deviceID: UUID?
    var deviceName: String?
    var macName: String?

    private struct PairingCode: Codable {
        let secret: Data
        let macName: String?
    }

    var pairingCode: String {
        let payload = PairingCode(secret: secret, macName: macName)
        guard let data = try? JSONEncoder().encode(payload) else { return code }
        return "BB1." + data.base64EncodedString()
    }

    var code: String { secret.base64EncodedString() }
    var serviceName: String {
        let fingerprint = SHA256.hash(data: secret).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "BatteryBridge-\(fingerprint)"
    }

    static func generate() -> Self {
        Self(secret: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
    }

    static func fromCode(_ code: String, deviceID: UUID) -> Self? {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("BB1.") {
            guard let data = Data(base64Encoded: String(trimmed.dropFirst(4))),
                  let payload = try? JSONDecoder().decode(PairingCode.self, from: data), payload.secret.count == 32 else { return nil }
            return Self(secret: payload.secret, deviceID: deviceID, macName: payload.macName)
        }
        guard let secret = Data(base64Encoded: trimmed), secret.count == 32 else { return nil }
        return Self(secret: secret, deviceID: deviceID)
    }

    func matches(_ endpoint: NWEndpoint) -> Bool {
        guard case let .service(name, _, _, _) = endpoint else { return false }
        return name == serviceName
    }

    func permits(_ deviceID: UUID) -> Bool {
        self.deviceID == nil || self.deviceID == deviceID
    }
}

/// A per-connection challenge and sequence number prevent replay across connections
/// and within the same connection. Acknowledgements authenticate the exact frame.
struct SecureBatterySession {
    static let challengeSize = 32
    static let acknowledgementSize = 32
    let credential: PairingCredential
    let challenge: Data
    private(set) var sequence: UInt64 = 0

    static func newChallenge() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    private func derivedKey(_ purpose: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: credential.secret),
                              salt: challenge, info: Data(purpose.utf8), outputByteCount: 32)
    }
    private var encryptionKey: SymmetricKey { derivedKey("BatteryBridge/v0.5/encryption") }
    private var acknowledgementKey: SymmetricKey { derivedKey("BatteryBridge/v0.5/acknowledgement") }
    private var context: Data {
        Data("BatteryBridge/v0.5/update/\(sequence)/".utf8) + challenge
    }

    func seal(_ payload: Data) throws -> Data {
        let encrypted = try ChaChaPoly.seal(payload, using: encryptionKey, authenticating: context)
        return encrypted.combined.base64EncodedData()
    }

    func open(_ frame: Data) throws -> Data {
        guard let encrypted = Data(base64Encoded: frame) else { throw PairingError.invalidFrame }
        return try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: encrypted), using: encryptionKey, authenticating: context)
    }

    private func acknowledgementData(for frame: Data) -> Data {
        Data("BatteryBridge/v0.5/ack/".utf8) + context + frame
    }

    func acknowledgement(for frame: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: acknowledgementData(for: frame), using: acknowledgementKey))
    }

    func verifies(_ acknowledgement: Data, for frame: Data) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(acknowledgement, authenticating: acknowledgementData(for: frame), using: acknowledgementKey)
    }

    mutating func advance() { sequence += 1 }
}

enum PairingError: Error {
    case invalidFrame
    case keychain(OSStatus)
}

/// Credentials stay in the platform Keychain. iOS background refresh can access them after first unlock.
enum PairingStore {
    static let phoneAccount = "phone-pairing-v1"
    static let macAccount = "mac-pairing-v1"
    static let shortcutAccount = "shortcut-token-v1"

    private static func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.batterybridge.pairing",
            kSecAttrAccount as String: account
        ]
    }

    static func load(_ account: String) throws -> PairingCredential? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw PairingError.keychain(status) }
        let credential = try JSONDecoder().decode(PairingCredential.self, from: data)
        guard credential.secret.count == 32 else { throw PairingError.invalidFrame }
        return credential
    }

    static func save(_ credential: PairingCredential, account: String) throws {
        let data = try JSONEncoder().encode(credential)
        let request = query(account)
        let attributes = [kSecValueData as String: data]
        var status = SecItemUpdate(request as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addition = request
            addition[kSecValueData as String] = data
            #if os(iOS)
            addition[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            #endif
            status = SecItemAdd(addition as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw PairingError.keychain(status) }
    }

    static func delete(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw PairingError.keychain(status) }
    }
}
