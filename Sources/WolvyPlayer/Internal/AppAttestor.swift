import DeviceCheck
import Foundation
import Security

/// An app key from Wolvy: the app proved itself, and its device key signs its requests. It holds
/// no secret: the key id (`4.{expires_at}.{device_key}.{mac}`) is public, and the signing key
/// never leaves the phone's secure hardware.
struct AppKey: Sendable {
    let accountId: Int64
    let keyId: String
    /// When the key ends, by Wolvy's clock.
    let expiresAt: Int64
    let device: DeviceIdentity
    /// Wolvy's clock minus the phone's when the key came. Wolvy takes a signature only within a few
    /// minutes of its own time, so a phone whose clock is off signs with Wolvy's time, and the key's
    /// end is read by it too.
    var clockOffset: Int64 = 0

    /// Wolvy's time when the phone's clock says `deviceNow`.
    func serverTime(_ deviceNow: Int64) -> Int64 { deviceNow + clockOffset }

    /// Signs requests with this key, timed by Wolvy's clock.
    func signer(clock: @escaping @Sendable () -> Int64) -> RequestSigner {
        let offset = clockOffset
        return RequestSigner(keyId: keyId, device: device, clock: { clock() + offset })
    }

    /// The most the offset may be: a clock reset to its earliest date is off by decades, and no
    /// sum with it can overflow.
    static let maxClockOffset: Int64 = 100 * 365 * 86_400

    /// Wolvy's clock minus the phone's (`now`) from an answer that says when the key ends and how
    /// long it lasts: Wolvy issued it at `expiresAt - ttl`.
    static func clockOffset(expiresAt: Int64, ttl: Int64, now: Int64) -> Int64 {
        let (issued, o1) = expiresAt.subtractingReportingOverflow(ttl)
        let (offset, o2) = issued.subtractingReportingOverflow(now)
        guard !o1, !o2 else { return 0 }
        return min(max(offset, -maxClockOffset), maxClockOffset)
    }
}

extension AppKey: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "AppKey(account: \(accountId), expiresAt: \(expiresAt))" }
    var debugDescription: String { description }
    var customMirror: Mirror {
        Mirror(self, children: ["accountId": accountId, "expiresAt": expiresAt, "clockOffset": clockOffset], displayStyle: .struct)
    }
}

/// Apple's App Attest, behind a protocol so the tests can stand in for it.
protocol AppAttestService: Sendable {
    var isSupported: Bool { get }
    func generateKey() async throws -> String
    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data
    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data
}

/// Where the attested key ids are kept between launches: one per account on this install. Wolvy
/// knows a key for the account it was attested for, and Apple attests a key once, so an app that
/// plays two accounts' videos keeps a key for each.
protocol AttestKeyStore: Sendable {
    func load(_ accountId: Int64) -> String?
    func save(_ keyId: String, for accountId: Int64)
    func delete(_ accountId: Int64)
    /// The one key id earlier versions kept for the whole app, attested for one of its accounts.
    func loadShared() -> String?
    func deleteShared()
}

/// App protection: proves this app to Wolvy with Apple's App Attest, for the install's device key
/// (a P-256 key in the Secure Enclave), and keeps the app key Wolvy gives back. With it,
/// app_render_video, the FairPlay licence requests and the download reports are signed by the
/// device key, and Wolvy treats the app like Wolvy Player.
///
/// 1. `POST {api}/app_challenge` says how the app proves itself. `method: null` means the account
///    has not set up protection for this app (its team id): the app plays unproven.
/// 2. The first time for an account on this install, a new App Attest key is attested over
///    SHA-256 of ``AppSigning/bound(challenge:accountId:platform:appId:pointHash:)``, which covers
///    the device key; every later time, an assertion with that account's stored key.
///    `POST {api}/app_attest` (with `device_key`) checks it and answers a v4 key id (6 hours) and
///    no secret. Wolvy answering `attest_again` (it does not know the key) starts over with a new key;
///    a stored key Apple no longer has (a reinstall) is replaced by a new one in the same proof.
/// 3. The key's clock offset (Wolvy's time minus the phone's) times every signature and the key's
///    renewal, so a phone whose clock is wrong still signs within the server's window.
///
/// Every failure falls back to unproven and is not tried again for a while. A refusal from Wolvy
/// (a copy signed by another team, a test build) is kept in ``lastRefusal`` so the error shown
/// when the account requires proven apps says why. One proof at a time per account: callers that
/// come while one runs wait for it.
actor AppAttestor {
    typealias Post = @Sendable (_ url: URL, _ headers: [String: String], _ form: [(String, String)]) async throws -> (Int, [String: Any])

    private let appId: String
    private let sdk: String
    private let apiBase: URL
    private let service: AppAttestService
    private let store: AttestKeyStore
    private let device: @Sendable () -> DeviceIdentity?
    private let post: Post
    private let clock: @Sendable () -> Int64

    private var keys: [Int64: AppKey] = [:]
    private var waits: [Int64: Int64] = [:]
    private var proving: [Int64: Task<AppKey?, Never>] = [:]
    /// Keys Apple could not attest yet (serverUnavailable), by account: Apple says to try the same
    /// key again later.
    private var pendingKeyIds: [Int64: String] = [:]
    private(set) var lastRefusal: WolvyError?

    /// Renew the key this long before it ends; how long to play unproven before trying again.
    private static let renewMargin: Int64 = 60
    private static let againNotSetUp: Int64 = 600
    private static let againRefused: Int64 = 600
    private static let againFailed: Int64 = 300
    private static let againNetwork: Int64 = 30

    init(appId: String, sdk: String, apiBase: URL, service: AppAttestService, store: AttestKeyStore,
         device: @escaping @Sendable () -> DeviceIdentity? = { DeviceKeychain.identity() },
         post: @escaping Post, clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970) }) {
        self.appId = appId
        self.sdk = sdk
        self.apiBase = apiBase
        self.service = service
        self.store = store
        self.device = device
        self.post = post
        self.clock = clock
    }

    /// A valid app key for `accountId`, or nil to play unproven. While a proof for the account
    /// runs, every caller waits for that one (the actor would otherwise start a second proof at
    /// each suspension: two attestations, or assertions whose counters reach Wolvy out of order).
    func keyFor(_ accountId: Int64) async -> AppKey? {
        let now = clock()
        if let key = keys[accountId], key.expiresAt - key.serverTime(now) > Self.renewMargin { return key }
        if let running = proving[accountId] { return await running.value }
        if let until = waits[accountId], now < until { return nil }
        let task = Task { await self.proveAndKeep(accountId, startedAt: now) }
        proving[accountId] = task
        return await task.value
    }

    /// Runs on the actor; the only writer of the account's key and wait.
    private func proveAndKeep(_ accountId: Int64, startedAt now: Int64) async -> AppKey? {
        defer { proving[accountId] = nil }
        do {
            let k = try await prove(accountId)
            keys[accountId] = k
            waits[accountId] = nil
            lastRefusal = nil
            return k
        } catch let unproven as Unproven {
            keys[accountId] = nil
            waits[accountId] = now + unproven.againAfter
            return nil
        } catch {
            keys[accountId] = nil
            waits[accountId] = now + Self.againFailed
            return nil
        }
    }

    /// Wolvy refused the key (expired or unknown): prove the app again on the next request.
    func invalidate() {
        keys.removeAll()
        waits.removeAll()
    }

    func refusal() -> WolvyError? { lastRefusal }

    // MARK: The flow

    private struct Unproven: Error {
        let reason: String
        let againAfter: Int64
    }

    private func prove(_ accountId: Int64) async throws -> AppKey {
        guard service.isSupported else { throw Unproven(reason: "App Attest not supported", againAfter: Self.againNotSetUp) }
        // No device key (no Secure Enclave, or the Keychain can't be read yet): nothing to sign with.
        guard let device = device() else { throw Unproven(reason: "no device key", againAfter: Self.againFailed) }
        let challenge = try await challenge(accountId)
        // A stored key Apple no longer has (the app was deleted and installed again, or the phone
        // restored): a new key is attested in the same proof, with the challenge not yet used.
        if let stored = store.load(accountId) {
            guard let signed = try await assertion(stored, challenge: challenge, accountId: accountId, device: device,
                                                   forget: { self.store.delete(accountId) }) else {
                return try await attestNewKey(accountId, challenge: challenge, device: device)
            }
            let (status, json) = try await send(accountId, challenge: challenge, device: device, fields: [
                ("key_id", stored), ("assertion", signed.base64EncodedString()),
            ])
            if status == 409, AppSigning.string(json["code"]) == "attest_again" {
                store.delete(accountId)
                return try await attestNewKey(accountId, challenge: try await self.challenge(accountId), device: device)
            }
            return try appKey(accountId, device: device, status: status, json: json)
        }
        if let shared = store.loadShared() {
            // The key earlier versions kept for the whole app: it is this account's if Wolvy knows
            // it, and is then kept as this account's.
            guard let signed = try await assertion(shared, challenge: challenge, accountId: accountId, device: device,
                                                   forget: { self.store.deleteShared() }) else {
                return try await attestNewKey(accountId, challenge: challenge, device: device)
            }
            let (status, json) = try await send(accountId, challenge: challenge, device: device, fields: [
                ("key_id", shared), ("assertion", signed.base64EncodedString()),
            ])
            if status == 409, AppSigning.string(json["code"]) == "attest_again" {
                // Another account's (it stays for that one): a key of this account's own.
                return try await attestNewKey(accountId, challenge: try await self.challenge(accountId), device: device)
            }
            let k = try appKey(accountId, device: device, status: status, json: json)
            store.save(shared, for: accountId)
            store.deleteShared()
            return k
        }
        return try await attestNewKey(accountId, challenge: challenge, device: device)
    }

    private func bound(_ challenge: String, _ accountId: Int64, _ device: DeviceIdentity) -> Data {
        AppSigning.clientDataHash(AppSigning.bound(challenge: challenge, accountId: accountId, platform: "ios", appId: appId,
                                                   pointHash: device.pointHash))
    }

    private func attestNewKey(_ accountId: Int64, challenge: String, device: DeviceIdentity) async throws -> AppKey {
        let keyId: String
        if let pending = pendingKeyIds[accountId] { keyId = pending } else {
            do { keyId = try await service.generateKey() } catch {
                throw Unproven(reason: "generateKey failed", againAfter: Self.againFailed)
            }
        }
        let attestation: Data
        do {
            attestation = try await service.attestKey(keyId, clientDataHash: bound(challenge, accountId, device))
            pendingKeyIds[accountId] = nil
        } catch let error as DCError where error.code == .serverUnavailable {
            pendingKeyIds[accountId] = keyId // Apple: try again later with the same key
            throw Unproven(reason: "Apple unavailable", againAfter: Self.againNetwork)
        } catch {
            pendingKeyIds[accountId] = nil // Apple: any other error, discard the key
            throw Unproven(reason: "attestKey failed", againAfter: Self.againFailed)
        }
        let (status, json) = try await send(accountId, challenge: challenge, device: device, fields: [
            ("key_id", keyId), ("attestation", attestation.base64EncodedString()),
        ])
        let k = try appKey(accountId, device: device, status: status, json: json)
        store.save(keyId, for: accountId)
        return k
    }

    /// An assertion with `keyId`, or nil when Apple no longer has the key: `forget` then drops it.
    private func assertion(_ keyId: String, challenge: String, accountId: Int64, device: DeviceIdentity,
                           forget: () -> Void) async throws -> Data? {
        do {
            return try await service.generateAssertion(keyId, clientDataHash: bound(challenge, accountId, device))
        } catch let error as DCError where error.code == .invalidKey {
            forget() // the key is gone (reinstall, restore, new device)
            return nil
        } catch {
            throw Unproven(reason: "generateAssertion failed", againAfter: Self.againFailed)
        }
    }

    private func challenge(_ accountId: Int64) async throws -> String {
        let (status, json) = try await call("app_challenge", [("user_id", String(accountId))])
        guard AppSigning.string(json["status"]) == "success" else {
            throw Unproven(reason: "app_challenge \(status)", againAfter: status == 429 || status >= 500 ? Self.againNetwork : Self.againNotSetUp)
        }
        guard AppSigning.string(json["method"]) == "app_attest" else {
            throw Unproven(reason: "not set up", againAfter: Self.againNotSetUp)
        }
        guard let challenge = AppSigning.string(json["challenge"]),
              challenge.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
            throw Unproven(reason: "bad challenge", againAfter: Self.againFailed)
        }
        return challenge
    }

    private func send(_ accountId: Int64, challenge: String, device: DeviceIdentity, fields: [(String, String)]) async throws -> (Int, [String: Any]) {
        try await call("app_attest", [("user_id", String(accountId)), ("challenge", challenge), ("device_key", device.deviceKey)] + fields)
    }

    private func call(_ endpoint: String, _ form: [(String, String)]) async throws -> (Int, [String: Any]) {
        do {
            return try await post(apiBase.appendingPathComponent(endpoint),
                                  ["X-Wolvy-Platform": "ios", "X-Wolvy-App-Id": appId, "X-Wolvy-SDK": sdk], form)
        } catch {
            throw Unproven(reason: "\(endpoint): network", againAfter: Self.againNetwork)
        }
    }

    /// The answer must be a v4 key for this device: `key_id` `4.{expires_at}.{device_key}.{32 hex}`,
    /// `expires_at` and `ttl`, and no `key` (no secret). Anything else: unproven.
    /// Wolvy's time at issue (`expires_at - ttl`) gives the key its clock offset.
    private func appKey(_ accountId: Int64, device: DeviceIdentity, status: Int, json: [String: Any]) throws -> AppKey {
        if AppSigning.string(json["status"]) == "success" {
            guard let keyId = AppSigning.string(json["key_id"]), Self.isV4(keyId, deviceKey: device.deviceKey),
                  let exp = WolvyPlaybackData.int64(json["expires_at"]), exp > 0,
                  let ttl = WolvyPlaybackData.int64(json["ttl"]), ttl > 0,
                  json["key"] == nil || json["key"] is NSNull else {
                throw Unproven(reason: "app_attest: not a v4 key", againAfter: Self.againRefused)
            }
            return AppKey(accountId: accountId, keyId: keyId, expiresAt: exp, device: device,
                          clockOffset: AppKey.clockOffset(expiresAt: exp, ttl: ttl, now: clock()))
        }
        let code = AppSigning.string(json["code"]) ?? "http_\(status)"
        if ["device_compromised", "app_not_genuine", "attestation_failed"].contains(code) {
            // A device that fails Wolvy's security checks is not supported, as on Android.
            lastRefusal = WolvyError(code == "device_compromised" ? .deviceNotSupported : .playbackError,
                                     AppSigning.string(json["message"]) ?? "This app couldn't verify itself.", reason: code)
        }
        throw Unproven(reason: "app_attest: \(code)", againAfter: Self.wait(afterAttestStatus: status, code: code))
    }

    /// How long to play unproven after `app_attest` refused: a short wait for what may pass soon
    /// (Wolvy busy or rate-limited: 429 or 5xx, as for the challenge; a proof that failed), the
    /// long one for a refusal.
    static func wait(afterAttestStatus status: Int, code: String) -> Int64 {
        status == 429 || status >= 500 || code == "attestation_failed" ? againNetwork : againRefused
    }

    /// `4.{10 digits}.{this device_key}.{32 lowercase hex}`.
    static func isV4(_ keyId: String, deviceKey: String) -> Bool {
        let parts = keyId.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "4", parts[2] == deviceKey,
              parts[1].count == 10, parts[1].allSatisfy({ ("0"..."9").contains($0) }),
              parts[3].count == 32, parts[3].allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else { return false }
        return true
    }
}

extension AppSigning {
    static func string(_ value: Any?) -> String? { WolvyPlaybackData.string(value) }
}

// MARK: The real services

/// Apple's DCAppAttestService.
struct AppleAppAttest: AppAttestService {
    var isSupported: Bool { DCAppAttestService.shared.isSupported }
    func generateKey() async throws -> String { try await DCAppAttestService.shared.generateKey() }
    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data {
        try await DCAppAttestService.shared.attestKey(keyId, clientDataHash: clientDataHash)
    }
    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data {
        try await DCAppAttestService.shared.generateAssertion(keyId, clientDataHash: clientDataHash)
    }
}

/// The key ids in the Keychain, one item per account (`{app id}#{account}`): this device only, not
/// in backups (App Attest keys do not survive a restore or a move to another device anyway).
/// Earlier versions kept one item for the app (`{app id}`), read as the shared key.
struct KeychainAttestKeyStore: AttestKeyStore {
    let appId: String

    private func query(_ name: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "net.wolvy.player.app-attest", kSecAttrAccount: name]
    }

    private func name(_ accountId: Int64) -> String { "\(appId)#\(accountId)" }

    func load(_ accountId: Int64) -> String? { read(name(accountId)) }
    func save(_ keyId: String, for accountId: Int64) { write(keyId, name(accountId)) }
    func delete(_ accountId: Int64) { SecItemDelete(query(name(accountId)) as CFDictionary) }
    func loadShared() -> String? { read(appId) }
    func deleteShared() { SecItemDelete(query(appId) as CFDictionary) }

    private func read(_ name: String) -> String? {
        var result: CFTypeRef?
        var q = query(name)
        q[kSecReturnData] = true
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func write(_ keyId: String, _ name: String) {
        SecItemDelete(query(name) as CFDictionary)
        var q = query(name)
        q[kSecValueData] = Data(keyId.utf8)
        q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
}

/// One form POST to Wolvy, answering the status and the JSON object.
func wolvyPostForm(session: URLSession = WolvyNetwork.session) -> AppAttestor.Post {
    { url, headers, form in
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        request.httpBody = form.map { "\($0.0)=\(WolvyPlaybackData.encode($0.1))" }.joined(separator: "&").data(using: .utf8)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (status, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
    }
}
