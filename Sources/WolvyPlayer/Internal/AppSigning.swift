import CryptoKit
import Foundation
import Security

/// The strings and signatures of app protection, exactly as Wolvy's server makes them.
/// The tests check them against values the server gave.
enum AppSigning {
    /// What the device proves (version 2): ties the proof to the server's challenge, the account,
    /// the app and the install's device key (`pointHash`: lowercase hex SHA-256 of its 65-byte point).
    static func bound(challenge: String, accountId: Int64, platform: String, appId: String, pointHash: String) -> String {
        "wolvy-attest|2|\(challenge)|\(accountId)|\(platform)|\(appId)|\(pointHash)"
    }

    /// App Attest's clientDataHash: SHA-256 of the bound string.
    static func clientDataHash(_ bound: String) -> Data {
        Data(SHA256.hash(data: Data(bound.utf8)))
    }

    /// The text a request signature covers: eight lines joined by `\n`, no trailing newline.
    static func message(purpose: String, keyId: String, timestamp: String, nonce: String, device: String,
                        bodyHash: String, tokenHash: String) -> String {
        ["wolvy-sig-4", purpose, keyId, timestamp, nonce, device, bodyHash, tokenHash].joined(separator: "\n")
    }

    /// 16 random bytes as 32 lowercase hex: a request's nonce, new for every request.
    static func newNonce() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw WolvyError(.failed, "No random bytes for a request nonce.", reason: "random_failed")
        }
        return hex(Data(bytes))
    }

    static func hmacHex(key: String, message: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: Data(key.utf8)))
        return hex(Data(mac))
    }

    static func sha256Hex(_ data: Data) -> String { hex(Data(SHA256.hash(data: data))) }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    /// Base64url without padding.
    static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// Signs a proven app's requests with the install's device key: the four `X-Wolvy-App-*` headers
/// over the purpose, the key id, the time, a new nonce, the `X-Wolvy-Device` value sent, and
/// SHA-256 of the exact body (and of the licence token, for a licence).
struct RequestSigner: Sendable {
    enum Purpose: String, Sendable {
        /// `app_render_video`: the body is the exact form bytes sent.
        case render
        /// The FairPlay licence: the body is the exact SPC sent.
        case licence
        /// `app_offline_sync`: the body is the exact JSON sent.
        case sync
    }

    /// The app key's id (`4.…`), public.
    let keyId: String
    let device: DeviceIdentity
    var clock: @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970) }
    var nonce: @Sendable () throws -> String = { try AppSigning.newNonce() }

    /// The headers of one request. `deviceHeader` is the `X-Wolvy-Device` value this request
    /// sends (it is signed), or nil; `licenceToken` the licence token of a licence request.
    func headers(_ purpose: Purpose, body: Data, deviceHeader: String? = nil, licenceToken: String? = nil) throws -> [String: String] {
        let timestamp = String(clock())
        let nonce = try nonce()
        let message = AppSigning.message(purpose: purpose.rawValue, keyId: keyId, timestamp: timestamp, nonce: nonce,
                                         device: deviceHeader ?? "", bodyHash: AppSigning.sha256Hex(body),
                                         tokenHash: licenceToken.map { AppSigning.sha256Hex(Data($0.utf8)) } ?? "")
        let signature = try device.signer.sign(Data(message.utf8))
        var headers = [
            "X-Wolvy-App-Key-Id": keyId,
            "X-Wolvy-App-Timestamp": timestamp,
            "X-Wolvy-App-Nonce": nonce,
            "X-Wolvy-App-Signature": AppSigning.base64url(signature),
        ]
        if let deviceHeader { headers["X-Wolvy-Device"] = deviceHeader }
        return headers
    }
}

extension RequestSigner: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "RequestSigner(\(device.deviceId))" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["device": device.deviceId], displayStyle: .struct) }
}
