import CryptoKit
import CryptoTokenKit
import Foundation
import Security

/// The install's signing key: a P-256 key that signs the requests of a proven app. Behind a
/// protocol so the tests can use a software key (the simulator has no Secure Enclave).
protocol DeviceSigner: Sendable {
    /// The public point, 65 bytes: `0x04 || X || Y` (X9.63).
    var publicPoint: Data { get }
    /// An ECDSA P-256 signature over SHA-256 of `message`, DER-encoded.
    func sign(_ message: Data) throws -> Data
}

/// The key in this phone's Secure Enclave: it never leaves the hardware.
struct SecureEnclaveSigner: DeviceSigner, @unchecked Sendable {
    let key: SecureEnclave.P256.Signing.PrivateKey

    var publicPoint: Data { key.publicKey.x963Representation }
    func sign(_ message: Data) throws -> Data { try key.signature(for: message).derRepresentation }
}

/// A software key, for the tests.
struct SoftwareSigner: DeviceSigner, @unchecked Sendable {
    let key: P256.Signing.PrivateKey

    var publicPoint: Data { key.publicKey.x963Representation }
    func sign(_ message: Data) throws -> Data { try key.signature(for: message).derRepresentation }
}

/// The install's key and what Wolvy knows it by.
struct DeviceIdentity: Sendable {
    let signer: DeviceSigner
    /// The 65-byte public point.
    let point: Data

    init(signer: DeviceSigner) {
        self.signer = signer
        point = signer.publicPoint
    }

    /// `device_key`: base64url, no padding, of the point (87 characters).
    var deviceKey: String { AppSigning.base64url(point) }
    /// Lowercase hex SHA-256 of the point: what the proof covers.
    var pointHash: String { AppSigning.sha256Hex(point) }
    /// `X-Wolvy-Device`: the first 32 characters of ``pointHash``. Derived, never stored.
    var deviceId: String { String(pointHash.prefix(32)) }
}

extension DeviceIdentity: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "DeviceIdentity(\(deviceId))" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["deviceId": deviceId], displayStyle: .struct) }
}

/// The install's device key in the Secure Enclave. Its `dataRepresentation` (an opaque blob only
/// this phone's Secure Enclave can use) is kept in the Keychain: this device only, never synced,
/// readable after the first unlock. One key per install, made on first need and kept.
///
/// No Secure Enclave (the simulator) or a Keychain that can't be read now: nil, and the app plays
/// unproven, as when App Attest is missing. The key is replaced only when it is definitely unusable:
/// a new key is a new device id, and Wolvy then no longer knows this phone's downloads.
enum DeviceKeychain {
    static let service = "net.wolvy.player.device"
    static let account = "v1"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: DeviceIdentity?

    static func identity() -> DeviceIdentity? {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        guard SecureEnclave.isAvailable else { return nil }
        switch load() {
        case let .found(blob):
            switch open(blob, { DeviceIdentity(signer: SecureEnclaveSigner(key: try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: $0))) }) {
            case let .opened(identity):
                cached = identity
                return identity
            case .invalid:
                // The blob itself is bad (the Secure Enclave was reset): a new key.
                delete()
            case .unavailable:
                return nil // maybe only now: play unproven this time, never replace the key
            }
        case .missing:
            break
        case .unavailable:
            return nil // locked before the first unlock, or another Keychain error: never replace the key then
        }
        guard let key = try? SecureEnclave.P256.Signing.PrivateKey(), save(key.dataRepresentation) else { return nil }
        cached = DeviceIdentity(signer: SecureEnclaveSigner(key: key))
        return cached
    }

    enum Opened {
        case opened(DeviceIdentity)
        /// The blob can never open again.
        case invalid
        /// It did not open now, for a reason that may pass.
        case unavailable
    }

    /// Opens the stored blob with `make`, telling a blob that is bad from a failure that may pass.
    static func open(_ blob: Data, _ make: (Data) throws -> DeviceIdentity) -> Opened {
        do {
            return .opened(try make(blob))
        } catch {
            return blobIsInvalid(error) ? .invalid : .unavailable
        }
    }

    /// Whether an error from opening the blob says the blob itself is bad: CryptoKit's bad size or
    /// parameter, or CryptoTokenKit's corrupted data, object not found or bad parameter. Anything
    /// else (the Secure Enclave busy, unreachable, or an error not known here) may pass.
    static func blobIsInvalid(_ error: Error) -> Bool {
        if let e = error as? CryptoKitError {
            switch e {
            case .incorrectKeySize, .incorrectParameterSize: return true
            default:
                // .invalidParameter exists from iOS 16; the package supports iOS 15.
                if #available(iOS 16.0, *), case .invalidParameter = e { return true }
                return false
            }
        }
        let ns = error as NSError
        guard ns.domain == TKErrorDomain else { return false }
        return [TKError.Code.corruptedData, .objectNotFound, .badParameter].map(\.rawValue).contains(ns.code)
    }

    private enum Loaded {
        case found(Data)
        case missing
        case unavailable
    }

    private static var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
         kSecAttrSynchronizable: kCFBooleanFalse as Any]
    }

    private static func load() -> Loaded {
        var q = query
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, !data.isEmpty else { return .missing }
            return .found(data)
        case errSecItemNotFound:
            return .missing
        default:
            return .unavailable
        }
    }

    private static func save(_ blob: Data) -> Bool {
        var q = query
        q[kSecValueData] = blob
        q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    private static func delete() { SecItemDelete(query as CFDictionary) }
}
