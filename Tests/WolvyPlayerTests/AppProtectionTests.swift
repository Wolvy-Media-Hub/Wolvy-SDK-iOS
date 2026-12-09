import CryptoKit
import CryptoTokenKit
import DeviceCheck
import XCTest
@testable import WolvyPlayer

/// The shared test vector (a throwaway key; the server's tests check the same values).
enum Vector {
    static let scalar = "25ad3a88420e32b797452092e815cf594a52773b486d58609345b0af7d19bcb2"
    static let point = "04b99f8f3a60decb997f0c20f2c8b43d649b7dade29d315809cb775c7584770fc395ef7b27052588449f0cb454bd739878ef990544c5a2bec4d56d839e5ca4325e"
    static let deviceKey = "BLmfjzpg3suZfwwg8si0PWSbfa3inTFYCct3XHWEdw_Dle97JwUliESfDLRUvXOYeO-ZBUTFor7E1W2DnlykMl4"
    static let deviceId = "014b468e67755a73519182ef8754aeb7"
    static let keyId = "4.1794000000.BLmfjzpg3suZfwwg8si0PWSbfa3inTFYCct3XHWEdw_Dle97JwUliESfDLRUvXOYeO-ZBUTFor7E1W2DnlykMl4.07625750195b68379c34ab42976d2386"
    static let body = "user_id=33&video_id=abc123&vt=x.y"
    static let bodyHash = "fab30a43ad1053872002c9f60cc2d1a8dc6bf8e4b4ffeea3e75d607c310b06fe"
    static let message = "wolvy-sig-4\nrender\n" + keyId + "\n1793990000\n00112233445566778899aabbccddeeff\n\n" + bodyHash + "\n"
    static let serverSignature = "MEUCIFr-5ssvbmu3U-OD0kd9lLRDWKER3ZcYMrsbJiyemP_eAiEAm8xGSi-Rtyyk0x3OvcmH_NmDrU-qFdIt9pkQq-ri0HQ"

    static var key: P256.Signing.PrivateKey { try! P256.Signing.PrivateKey(rawRepresentation: Data(hex: scalar)) }
    static var device: DeviceIdentity { DeviceIdentity(signer: SoftwareSigner(key: key)) }
}

extension Data {
    init(hex: String) {
        var bytes: [UInt8] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            bytes.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        self.init(bytes)
    }

    init?(base64url: String) {
        guard let d = Base64Lenient.decode(base64url) else { return nil }
        self = d
    }
}

/// Whether `signature` (base64url DER) verifies over `message` with the vector's public key.
func verifies(_ signature: String?, _ message: String, point: Data = Data(hex: Vector.point)) -> Bool {
    guard let signature, let der = Data(base64url: signature),
          let sig = try? P256.Signing.ECDSASignature(derRepresentation: der),
          let key = try? P256.Signing.PublicKey(x963Representation: point) else { return false }
    return key.isValidSignature(sig, for: Data(message.utf8))
}

/// App protection v4: the device key, the bound string, the signed message (against the
/// server's values), and the attestor's flow.
final class AppSigningTests: XCTestCase {
    func testTheDeviceKeyMatchesTheServer() {
        let device = Vector.device
        XCTAssertEqual(AppSigning.hex(device.point), Vector.point)
        XCTAssertEqual(device.point.count, 65)
        XCTAssertEqual(device.deviceKey, Vector.deviceKey)
        XCTAssertEqual(device.deviceKey.count, 87)
        XCTAssertEqual(device.deviceId, Vector.deviceId)
        XCTAssertEqual(device.pointHash, "014b468e67755a73519182ef8754aeb7219c66d09542235d92c216d0ad95d264")
    }

    func testBoundV2MatchesTheServer() {
        let challenge = String(repeating: "ab", count: 32)
        let bound = AppSigning.bound(challenge: challenge, accountId: 33, platform: "android", appId: "com.example.app",
                                     pointHash: Vector.device.pointHash)
        XCTAssertEqual(bound, "wolvy-attest|2|\(challenge)|33|android|com.example.app|014b468e67755a73519182ef8754aeb7219c66d09542235d92c216d0ad95d264")
        // php: wolvy_aa_client_data_hash(...) is SHA-256 of the bound string
        XCTAssertEqual(AppSigning.hex(AppSigning.clientDataHash("abc")),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testTheMessageMatchesTheServer() {
        XCTAssertEqual(AppSigning.sha256Hex(Data(Vector.body.utf8)), Vector.bodyHash)
        XCTAssertEqual(AppSigning.message(purpose: "render", keyId: Vector.keyId, timestamp: "1793990000",
                                          nonce: "00112233445566778899aabbccddeeff", device: "", bodyHash: Vector.bodyHash, tokenHash: ""),
                       Vector.message)
    }

    func testTheServersSignatureVerifiesWithCryptoKit() throws {
        XCTAssertTrue(verifies(Vector.serverSignature, Vector.message))
        XCTAssertFalse(verifies(Vector.serverSignature, Vector.message + "x"))
    }

    func testOurSignatureVerifies() throws {
        let der = try SoftwareSigner(key: Vector.key).sign(Data(Vector.message.utf8))
        let signature = AppSigning.base64url(der)
        XCTAssertTrue(verifies(signature, Vector.message))
        XCTAssertFalse(signature.contains("=") || signature.contains("+") || signature.contains("/"))
        print("WOLVY_V4_SIGNATURE \(signature)")
    }

    func testTheSignerSignsTheVectorRequest() throws {
        let signer = RequestSigner(keyId: Vector.keyId, device: Vector.device, clock: { 1_793_990_000 },
                                   nonce: { "00112233445566778899aabbccddeeff" })
        let headers = try signer.headers(.render, body: Data(Vector.body.utf8))
        XCTAssertEqual(headers["X-Wolvy-App-Key-Id"], Vector.keyId)
        XCTAssertEqual(headers["X-Wolvy-App-Timestamp"], "1793990000")
        XCTAssertEqual(headers["X-Wolvy-App-Nonce"], "00112233445566778899aabbccddeeff")
        XCTAssertNil(headers["X-Wolvy-Device"])
        XCTAssertTrue(verifies(headers["X-Wolvy-App-Signature"], Vector.message))
    }

    func testEveryRequestGetsANewNonce() throws {
        let signer = RequestSigner(keyId: Vector.keyId, device: Vector.device, clock: { 1_793_990_000 })
        let nonces = try (0 ..< 20).map { _ in try signer.headers(.render, body: Data())["X-Wolvy-App-Nonce"] ?? "" }
        XCTAssertEqual(Set(nonces).count, 20)
        for nonce in nonces { XCTAssertNotNil(nonce.range(of: "^[0-9a-f]{32}$", options: .regularExpression), nonce) }
    }

    func testOnlyAV4KeyIdForThisDeviceIsAccepted() {
        XCTAssertTrue(AppAttestor.isV4(Vector.keyId, deviceKey: Vector.deviceKey))
        XCTAssertFalse(AppAttestor.isV4("3.1794000000.07625750195b68379c34ab42976d2386", deviceKey: Vector.deviceKey))
        XCTAssertFalse(AppAttestor.isV4(Vector.keyId, deviceKey: String(repeating: "A", count: 87)))
        XCTAssertFalse(AppAttestor.isV4(Vector.keyId + "0", deviceKey: Vector.deviceKey))
        XCTAssertFalse(AppAttestor.isV4("4.179400000." + Vector.deviceKey + ".07625750195b68379c34ab42976d2386", deviceKey: Vector.deviceKey))
    }
}

/// Stand-ins for Apple's service, the Keychain and Wolvy.
final class FakeAttest: AppAttestService, @unchecked Sendable {
    var isSupported = true
    var keys = 0
    var attested: [(String, Data)] = []
    var asserted: [(String, Data)] = []
    var attestError: Error?
    var assertError: Error?
    func generateKey() async throws -> String { keys += 1; return Data(repeating: UInt8(keys), count: 32).base64EncodedString() }
    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data {
        if let attestError { self.attestError = nil; throw attestError }
        attested.append((keyId, clientDataHash)); return Data("attestation".utf8)
    }
    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data {
        if let assertError { throw assertError }
        asserted.append((keyId, clientDataHash)); return Data("assertion".utf8)
    }
}

final class MemoryStore: AttestKeyStore, @unchecked Sendable {
    var keys: [Int64: String] = [:]
    /// The one key earlier versions kept for the app.
    var shared: String?
    /// Account 33's key, the tests' usual account.
    var keyId: String? {
        get { keys[33] }
        set { keys[33] = newValue }
    }
    func load(_ accountId: Int64) -> String? { keys[accountId] }
    func save(_ keyId: String, for accountId: Int64) { keys[accountId] = keyId }
    func delete(_ accountId: Int64) { keys[accountId] = nil }
    func loadShared() -> String? { shared }
    func deleteShared() { shared = nil }
}

final class FakeWolvy: @unchecked Sendable {
    var answers: [(Int, [String: Any])] = []
    var calls: [(String, [String: String])] = []
    var now: Int64 = 1_795_288_000
    /// How long each answer takes: lets two callers meet while a proof runs.
    var delay: UInt64 = 0
    var device: DeviceIdentity? = Vector.device
    static let challenge = String(repeating: "a", count: 64)
    static let expiresAt: Int64 = 1_795_309_600
    static let setUp: (Int, [String: Any]) = (200, ["status": "success", "method": "app_attest", "challenge": challenge])
    static let keyId = "4.\(expiresAt).\(Vector.deviceKey).\(String(repeating: "b", count: 32))"
    /// A v4 answer: key id, expiry, ttl, no secret.
    static let key: (Int, [String: Any]) = (200, ["status": "success", "key_id": keyId, "expires_at": expiresAt, "ttl": 21_600, "device_level": "app"])

    func attestor(_ service: FakeAttest, _ store: MemoryStore) -> AppAttestor {
        AppAttestor(appId: "net.wolvy.test", sdk: "wolvy-ios/0.2.0", apiBase: URL(string: "https://wolvy.net/api")!,
                    service: service, store: store, device: { self.device },
                    post: { url, headers, form in
                        XCTAssertEqual(headers["X-Wolvy-Platform"], "ios")
                        self.calls.append((url.lastPathComponent, Dictionary(form, uniquingKeysWith: { a, _ in a })))
                        if self.delay > 0 { try await Task.sleep(nanoseconds: self.delay) }
                        guard !self.answers.isEmpty else { throw URLError(.notConnectedToInternet) }
                        return self.answers.removeFirst()
                    },
                    clock: { self.now })
    }
}

final class AppAttestorTests: XCTestCase {
    private func bound(_ challenge: String = FakeWolvy.challenge) -> Data {
        AppSigning.clientDataHash(AppSigning.bound(challenge: challenge, accountId: 33, platform: "ios", appId: "net.wolvy.test",
                                                   pointHash: Vector.device.pointHash))
    }

    func testFirstTimeAttestsANewKeyForTheDeviceKeyAndKeepsIt() async {
        let wolvy = FakeWolvy(), service = FakeAttest(), store = MemoryStore()
        wolvy.answers = [FakeWolvy.setUp, FakeWolvy.key]
        let a = wolvy.attestor(service, store)
        let k = await a.keyFor(33)
        XCTAssertEqual(k?.keyId, FakeWolvy.keyId)
        XCTAssertEqual(k?.expiresAt, FakeWolvy.expiresAt)
        XCTAssertEqual(k?.device.deviceId, Vector.deviceId)
        XCTAssertEqual(wolvy.calls.map(\.0), ["app_challenge", "app_attest"])
        XCTAssertEqual(wolvy.calls[1].1["attestation"], Data("attestation".utf8).base64EncodedString())
        XCTAssertEqual(wolvy.calls[1].1["device_key"], Vector.deviceKey)
        XCTAssertEqual(store.keyId, service.attested.first?.0)
        // The proof is over SHA-256 of the v2 bound string: this challenge, account, app and device key.
        XCTAssertEqual(service.attested.first?.1, bound())
        wolvy.now += 21_000
        let again = await a.keyFor(33)
        XCTAssertEqual(again?.keyId, FakeWolvy.keyId)
        XCTAssertEqual(wolvy.calls.count, 2) // kept until a minute before it ends
    }

    func testLaterTimesSendAnAssertionWithTheStoredKey() async {
        let wolvy = FakeWolvy(), service = FakeAttest(), store = MemoryStore()
        store.keyId = "stored-key"
        wolvy.answers = [FakeWolvy.setUp, FakeWolvy.key]
        let k = await wolvy.attestor(service, store).keyFor(33)
        XCTAssertEqual(k?.keyId, FakeWolvy.keyId)
        XCTAssertEqual(service.asserted.first?.0, "stored-key")
        XCTAssertEqual(service.asserted.first?.1, bound())
        XCTAssertEqual(wolvy.calls[1].1["key_id"], "stored-key")
        XCTAssertEqual(wolvy.calls[1].1["device_key"], Vector.deviceKey)
        XCTAssertNotNil(wolvy.calls[1].1["assertion"])
        XCTAssertTrue(service.attested.isEmpty)
    }

    func testAnUnknownKeyStartsOverWithANewOne() async {
        let wolvy = FakeWolvy(), service = FakeAttest(), store = MemoryStore()
        store.keyId = "old-key"
        wolvy.answers = [FakeWolvy.setUp, (409, ["status": "error", "code": "attest_again"]), FakeWolvy.setUp, FakeWolvy.key]
        let k = await wolvy.attestor(service, store).keyFor(33)
        XCTAssertEqual(k?.keyId, FakeWolvy.keyId)
        XCTAssertEqual(wolvy.calls.map(\.0), ["app_challenge", "app_attest", "app_challenge", "app_attest"])
        XCTAssertNotEqual(store.keyId, "old-key")
        XCTAssertEqual(store.keyId, service.attested.first?.0)
    }

    func testAKeyAppleNoLongerHasIsReplacedInTheSameProof() async {
        // A reinstall: the key id is still in the Keychain, but Apple's key is gone.
        for shared in [false, true] {
            let wolvy = FakeWolvy(), service = FakeAttest(), store = MemoryStore()
            if shared { store.shared = "old-key" } else { store.keyId = "old-key" }
            service.assertError = DCError(.invalidKey)
            wolvy.answers = [FakeWolvy.setUp, FakeWolvy.key]
            let k = await wolvy.attestor(service, store).keyFor(33)
            XCTAssertEqual(k?.keyId, FakeWolvy.keyId)
            // One challenge, used for the new key's attestation; no assertion was sent.
            XCTAssertEqual(wolvy.calls.map(\.0), ["app_challenge", "app_attest"])
            XCTAssertNotNil(wolvy.calls[1].1["attestation"])
            XCTAssertNil(wolvy.calls[1].1["assertion"])
            XCTAssertEqual(service.attested.first?.1, bound())
            XCTAssertEqual(store.keyId, service.attested.first?.0)
            XCTAssertNotEqual(store.keyId, "old-key")
            XCTAssertNil(store.shared)
        }
    }

    func testAnythingButAV4AnswerIsUnproven() async {
        let v3: (Int, [String: Any]) = (200, ["status": "success", "key_id": "3.1795309600.\(String(repeating: "b", count: 32))",
                                             "key": "secret", "expires_at": 1_795_309_600, "ttl": 21_600])
        var withKey = FakeWolvy.key
        withKey.1["key"] = "secret"
        var otherDevice = FakeWolvy.key
        otherDevice.1["key_id"] = "4.1795309600.\(String(repeating: "A", count: 87)).\(String(repeating: "b", count: 32))"
        var noTtl = FakeWolvy.key
        noTtl.1["ttl"] = nil
        var badExpiry = FakeWolvy.key
        badExpiry.1["expires_at"] = "nan"
        for answer in [v3, withKey, otherDevice, noTtl, badExpiry] {
            let wolvy = FakeWolvy(), store = MemoryStore()
            wolvy.answers = [FakeWolvy.setUp, answer]
            let k = await wolvy.attestor(FakeAttest(), store).keyFor(33)
            XCTAssertNil(k, "\(answer.1)")
            XCTAssertNil(store.keyId)
        }
    }

    func testNoDeviceKeyPlaysUnprovenWithoutAsking() async {
        let wolvy = FakeWolvy(), service = FakeAttest(), store = MemoryStore()
        wolvy.device = nil
        let k = await wolvy.attestor(service, store).keyFor(33)
        XCTAssertNil(k)
        XCTAssertTrue(wolvy.calls.isEmpty)
        XCTAssertEqual(service.keys, 0)
    }

    func testCallersDuringAProofWaitForIt() async {
        let wolvy = FakeWolvy(), service = FakeAttest(), store = MemoryStore()
        wolvy.delay = 30_000_000
        wolvy.answers = [FakeWolvy.setUp, FakeWolvy.key, FakeWolvy.setUp, FakeWolvy.key]
        let a = wolvy.attestor(service, store)
        async let first = a.keyFor(33)
        async let second = a.keyFor(33)
        async let third = a.keyFor(33)
        let keys = await [first, second, third]
        XCTAssertEqual(keys.map { $0?.keyId }, Array(repeating: FakeWolvy.keyId, count: 3))
        XCTAssertEqual(wolvy.calls.map(\.0), ["app_challenge", "app_attest"]) // one proof
        XCTAssertEqual(service.keys, 1)
        XCTAssertEqual(service.attested.count, 1)
    }

    func testAFailureWhileWaitingDoesNotStartAnotherProof() async {
        let wolvy = FakeWolvy(), service = FakeAttest(), store = MemoryStore()
        store.keyId = "stored-key"
        wolvy.delay = 30_000_000
        wolvy.answers = [FakeWolvy.setUp, (403, ["status": "error", "code": "app_not_genuine"])]
        let a = wolvy.attestor(service, store)
        async let first = a.keyFor(33)
        async let second = a.keyFor(33)
        let results = await [first, second]
        XCTAssertEqual(results.map { $0 == nil }, [true, true])
        XCTAssertEqual(service.asserted.count, 1) // one assertion: its counter cannot arrive out of order
        XCTAssertEqual(wolvy.calls.count, 2)
    }

    func testNotSetUpPlaysUnprovenAndWaits() async {
        let wolvy = FakeWolvy(), service = FakeAttest(), store = MemoryStore()
        wolvy.answers = [(200, ["status": "success", "method": NSNull()])]
        let a = wolvy.attestor(service, store)
        let first = await a.keyFor(33)
        let second = await a.keyFor(33)
        XCTAssertNil(first)
        XCTAssertNil(second)
        XCTAssertEqual(wolvy.calls.count, 1)
        XCTAssertEqual(service.keys, 0)
    }

    func testARefusalIsKeptForTheError() async {
        let wolvy = FakeWolvy(), service = FakeAttest(), store = MemoryStore()
        wolvy.answers = [FakeWolvy.setUp, (403, ["status": "error", "code": "app_not_genuine", "message": "This copy of the app can't be verified."])]
        let a = wolvy.attestor(service, store)
        let k = await a.keyFor(33)
        XCTAssertNil(k)
        let refusal = await a.refusal()
        XCTAssertEqual(refusal?.reason, "app_not_genuine")
        XCTAssertNil(store.keyId) // a refused key is not kept
    }

    func testACompromisedDeviceIsNotSupported() async {
        let wolvy = FakeWolvy()
        wolvy.answers = [FakeWolvy.setUp, (403, ["status": "error", "code": "device_compromised"])]
        let a = wolvy.attestor(FakeAttest(), MemoryStore())
        _ = await a.keyFor(33)
        let refusal = await a.refusal()
        XCTAssertEqual(refusal?.code, .deviceNotSupported)
        XCTAssertEqual(refusal?.reason, "device_compromised")
    }

    func testABusyOrRateLimitedWolvyIsTriedAgainSoon() async {
        for (status, code) in [(429, "rate_limited"), (503, "not_available"), (500, "server_error")] {
            let wolvy = FakeWolvy(), store = MemoryStore()
            wolvy.answers = [FakeWolvy.setUp, (status, ["status": "error", "code": code])]
            let a = wolvy.attestor(FakeAttest(), store)
            let first = await a.keyFor(33)
            XCTAssertNil(first, code)
            wolvy.now += 31
            wolvy.answers = [FakeWolvy.setUp, FakeWolvy.key]
            let second = await a.keyFor(33)
            XCTAssertEqual(second?.keyId, FakeWolvy.keyId, code)
        }
        // A refusal still waits the long time.
        let wolvy = FakeWolvy()
        wolvy.answers = [FakeWolvy.setUp, (403, ["status": "error", "code": "app_not_genuine"])]
        let a = wolvy.attestor(FakeAttest(), MemoryStore())
        _ = await a.keyFor(33)
        wolvy.now += 31
        let later = await a.keyFor(33)
        XCTAssertNil(later)
        XCTAssertEqual(wolvy.calls.count, 2)
    }

    func testAppleUnavailableKeepsTheKeyForTheNextTry() async {
        let wolvy = FakeWolvy(), service = FakeAttest(), store = MemoryStore()
        service.attestError = DCError(.serverUnavailable)
        wolvy.answers = [FakeWolvy.setUp]
        let a = wolvy.attestor(service, store)
        let first = await a.keyFor(33)
        XCTAssertNil(first)
        wolvy.now += 31
        wolvy.answers = [FakeWolvy.setUp, FakeWolvy.key]
        let second = await a.keyFor(33)
        XCTAssertEqual(second?.keyId, FakeWolvy.keyId)
        XCTAssertEqual(service.keys, 1) // the same key, attested on the second try
    }

    func testNoAppAttestOnThisDevice() async {
        let wolvy = FakeWolvy(), service = FakeAttest(), store = MemoryStore()
        service.isSupported = false
        let k = await wolvy.attestor(service, store).keyFor(33)
        XCTAssertNil(k)
        XCTAssertTrue(wolvy.calls.isEmpty)
    }

    // MARK: Two accounts

    func testEachAccountKeepsItsOwnKey() async {
        let wolvy = FakeWolvy(), service = FakeAttest(), store = MemoryStore()
        wolvy.answers = [FakeWolvy.setUp, FakeWolvy.key, FakeWolvy.setUp, FakeWolvy.key]
        let a = wolvy.attestor(service, store)
        _ = await a.keyFor(33)
        let other = await a.keyFor(44)
        XCTAssertEqual(other?.accountId, 44)
        // Account 44 got a key of its own: no assertion with 33's key, which Wolvy would not know for it.
        XCTAssertTrue(service.asserted.isEmpty)
        XCTAssertEqual(service.attested.count, 2)
        XCTAssertEqual(store.keys[33], service.attested[0].0)
        XCTAssertEqual(store.keys[44], service.attested[1].0)
        XCTAssertNotEqual(store.keys[33], store.keys[44])

        // Later, each account asserts with its own key: no attestation again.
        await a.invalidate()
        wolvy.answers = [FakeWolvy.setUp, FakeWolvy.key, FakeWolvy.setUp, FakeWolvy.key]
        _ = await a.keyFor(44)
        _ = await a.keyFor(33)
        XCTAssertEqual(service.asserted.map(\.0), [store.keys[44], store.keys[33]])
        XCTAssertEqual(service.attested.count, 2)
        XCTAssertEqual(service.keys, 2)
    }

    func testTheSharedKeyOfEarlierVersionsMovesToItsAccount() async {
        let wolvy = FakeWolvy(), service = FakeAttest(), store = MemoryStore()
        store.shared = "old-key"
        wolvy.answers = [FakeWolvy.setUp, FakeWolvy.key]
        let k = await wolvy.attestor(service, store).keyFor(33)
        XCTAssertEqual(k?.keyId, FakeWolvy.keyId)
        XCTAssertEqual(service.asserted.first?.0, "old-key")
        XCTAssertEqual(wolvy.calls[1].1["key_id"], "old-key")
        XCTAssertEqual(store.keys[33], "old-key")
        XCTAssertNil(store.shared)
        XCTAssertEqual(service.keys, 0)
    }

    func testTheSharedKeyOfAnotherAccountStaysForIt() async {
        let wolvy = FakeWolvy(), service = FakeAttest(), store = MemoryStore()
        store.shared = "old-key"
        wolvy.answers = [FakeWolvy.setUp, (409, ["status": "error", "code": "attest_again"]), FakeWolvy.setUp, FakeWolvy.key]
        let k = await wolvy.attestor(service, store).keyFor(44)
        XCTAssertEqual(k?.keyId, FakeWolvy.keyId)
        XCTAssertEqual(store.keys[44], service.attested.first?.0)
        XCTAssertEqual(store.shared, "old-key") // still the key of the account it was attested for
    }

    func testAKeyAppleCouldNotAttestYetStaysWithItsAccount() async {
        let wolvy = FakeWolvy(), service = FakeAttest(), store = MemoryStore()
        service.attestError = DCError(.serverUnavailable)
        wolvy.answers = [FakeWolvy.setUp]
        let a = wolvy.attestor(service, store)
        let first = await a.keyFor(33)
        XCTAssertNil(first)
        wolvy.answers = [FakeWolvy.setUp, FakeWolvy.key]
        _ = await a.keyFor(44)
        XCTAssertEqual(service.keys, 2) // 44 made its own key
        wolvy.now += 31
        wolvy.answers = [FakeWolvy.setUp, FakeWolvy.key]
        _ = await a.keyFor(33)
        XCTAssertEqual(service.keys, 2) // 33 attested the key it kept
        XCTAssertEqual(service.attested.map(\.0), [store.keys[44], store.keys[33]])
        XCTAssertNotEqual(store.keys[33], store.keys[44])
    }

    // MARK: A phone whose clock is wrong

    func testTheClockOffsetIsWolvysTimeAtIssueMinusThePhones() {
        XCTAssertEqual(AppKey.clockOffset(expiresAt: 1_795_309_600, ttl: 21_600, now: 1_795_287_100), 900)
        XCTAssertEqual(AppKey.clockOffset(expiresAt: 1_795_309_600, ttl: 21_600, now: 1_795_291_600), -3_600)
        XCTAssertEqual(AppKey.clockOffset(expiresAt: 1_795_309_600, ttl: 21_600, now: 1_795_288_000), 0)
        // Answers that would overflow are held to the bound.
        XCTAssertEqual(AppKey.clockOffset(expiresAt: .max, ttl: 1, now: 1), AppKey.maxClockOffset)
        XCTAssertEqual(AppKey.clockOffset(expiresAt: 1, ttl: 1, now: .max), -AppKey.maxClockOffset)
    }

    func testAPhoneBehindSignsWithWolvysTimeAndRenewsByIt() async throws {
        let wolvy = FakeWolvy(), service = FakeAttest(), store = MemoryStore()
        wolvy.now = 1_795_288_000 - 900 // 15 minutes behind Wolvy
        wolvy.answers = [FakeWolvy.setUp, FakeWolvy.key]
        let a = wolvy.attestor(service, store)
        let proven = await a.keyFor(33)
        let k = try XCTUnwrap(proven)
        XCTAssertEqual(k.clockOffset, 900)
        let phone = wolvy.now
        let headers = try k.signer(clock: { phone }).headers(.render, body: Data(Vector.body.utf8))
        XCTAssertEqual(headers["X-Wolvy-App-Timestamp"], "1795288000")

        // By the phone's clock the key has 15 minutes left; by Wolvy's it has ended: a new proof.
        wolvy.now = FakeWolvy.expiresAt - 900
        wolvy.answers = [FakeWolvy.setUp, FakeWolvy.key]
        _ = await a.keyFor(33)
        XCTAssertEqual(wolvy.calls.count, 4)
    }

    func testAPhoneAheadKeepsItsKeyForTheKeysLife() async throws {
        let wolvy = FakeWolvy(), service = FakeAttest(), store = MemoryStore()
        wolvy.now = 1_795_288_000 + 8 * 3_600 // 8 hours ahead: by its clock every key has already ended
        wolvy.answers = [FakeWolvy.setUp, FakeWolvy.key]
        let a = wolvy.attestor(service, store)
        let proven = await a.keyFor(33)
        let k = try XCTUnwrap(proven)
        XCTAssertEqual(k.clockOffset, -8 * 3_600)
        wolvy.now += 21_000
        let again = await a.keyFor(33)
        XCTAssertEqual(again?.keyId, FakeWolvy.keyId)
        XCTAssertEqual(wolvy.calls.count, 2) // kept, not proven again at every request
    }
}

/// The device key is replaced only when its stored blob is definitely bad.
final class DeviceKeyTests: XCTestCase {
    private func opened(_ error: Error?) -> String {
        switch DeviceKeychain.open(Data("blob".utf8), { _ in
            if let error { throw error }
            return Vector.device
        }) {
        case .opened: return "opened"
        case .invalid: return "invalid"
        case .unavailable: return "unavailable"
        }
    }

    func testOnlyABadBlobReplacesTheDeviceKey() {
        XCTAssertEqual(opened(nil), "opened")
        XCTAssertEqual(opened(TKError(.corruptedData)), "invalid")
        XCTAssertEqual(opened(NSError(domain: TKErrorDomain, code: TKError.Code.objectNotFound.rawValue)), "invalid")
        XCTAssertEqual(opened(TKError(.badParameter)), "invalid")
        XCTAssertEqual(opened(CryptoKitError.incorrectParameterSize), "invalid")
        if #available(iOS 16.0, *) {
            XCTAssertEqual(opened(CryptoKitError.invalidParameter), "invalid")
        }
        // A failure that may pass: the key is kept, and the app plays unproven this time.
        XCTAssertEqual(opened(TKError(.communicationError)), "unavailable")
        XCTAssertEqual(opened(TKError(.tokenNotFound)), "unavailable")
        XCTAssertEqual(opened(TKError(.authenticationNeeded)), "unavailable")
        XCTAssertEqual(opened(CryptoKitError.underlyingCoreCryptoError(error: 1)), "unavailable")
        XCTAssertEqual(opened(NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed))), "unavailable")
        XCTAssertEqual(opened(URLError(.timedOut)), "unavailable")
    }
}

final class ProvenSourceTests: XCTestCase {
    private func json(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    private func provenSource(_ wolvy: FakeWolvy = FakeWolvy()) -> WolvyAppRenderVideoSource {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        wolvy.answers = [FakeWolvy.setUp, FakeWolvy.key]
        return WolvyAppRenderVideoSource(appId: "net.wolvy.test", sdk: "wolvy-ios/1.0.0", apiBase: URL(string: "https://wolvy.net/api")!,
                                         session: URLSession(configuration: config), attestor: wolvy.attestor(FakeAttest(), MemoryStore()),
                                         clock: { 1_795_288_000 })
    }

    /// The message a request's headers sign, rebuilt from what was sent.
    private func signed(_ request: URLRequest, purpose: String, body: Data, tokenHash: String = "") -> String {
        AppSigning.message(purpose: purpose, keyId: request.value(forHTTPHeaderField: "X-Wolvy-App-Key-Id") ?? "",
                           timestamp: request.value(forHTTPHeaderField: "X-Wolvy-App-Timestamp") ?? "",
                           nonce: request.value(forHTTPHeaderField: "X-Wolvy-App-Nonce") ?? "",
                           device: request.value(forHTTPHeaderField: "X-Wolvy-Device") ?? "",
                           bodyHash: AppSigning.sha256Hex(body), tokenHash: tokenHash)
    }

    func testAProvenAppSignsTheRenderRequestWithItsDeviceKey() async throws {
        var answer = sampleAnswer
        answer["attested"] = true
        StubProtocol.handler = { _ in (200, self.json(answer)) }
        let video = try WolvyVideo(videoId: "vid_1", accountId: 33, viewerToken: "vt")
        let data = try await provenSource().fetch(video: video, sessionId: nil)
        let request = try XCTUnwrap(StubProtocol.lastRequest)
        let body = Data(try XCTUnwrap(StubProtocol.lastBody).utf8)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "user_id=33&video_id=vid_1&vt=vt")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Wolvy-App-Key-Id"), FakeWolvy.keyId)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Wolvy-App-Timestamp"), "1795288000")
        XCTAssertNotNil(request.value(forHTTPHeaderField: "X-Wolvy-App-Nonce")?.range(of: "^[0-9a-f]{32}$", options: .regularExpression))
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Wolvy-Device")) // streaming names no device
        XCTAssertTrue(verifies(request.value(forHTTPHeaderField: "X-Wolvy-App-Signature"), signed(request, purpose: "render", body: body)))
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Wolvy-Licence-Signature"))
        XCTAssertTrue(data.attested)

        // The licence: signed over the exact SPC and the licence token, a new nonce each time, no device.
        let spc = Data("spc-bytes".utf8)
        let first = data.licenceHeaders(body: spc)
        let second = data.licenceHeaders(body: spc)
        XCTAssertEqual(first["X-Wolvy-App-Key-Id"], FakeWolvy.keyId)
        XCTAssertNil(first["X-Wolvy-Device"])
        XCTAssertNil(first["X-Wolvy-Licence-Timestamp"])
        XCTAssertNotEqual(first["X-Wolvy-App-Nonce"], second["X-Wolvy-App-Nonce"])
        let tokenHash = AppSigning.sha256Hex(Data(data.licenceToken.utf8))
        for headers in [first, second] {
            let message = AppSigning.message(purpose: "licence", keyId: FakeWolvy.keyId, timestamp: headers["X-Wolvy-App-Timestamp"] ?? "",
                                             nonce: headers["X-Wolvy-App-Nonce"] ?? "", device: "", bodyHash: AppSigning.sha256Hex(spc),
                                             tokenHash: tokenHash)
            XCTAssertTrue(verifies(headers["X-Wolvy-App-Signature"], message))
            XCTAssertFalse(verifies(headers["X-Wolvy-App-Signature"], message.replacingOccurrences(of: "\nlicence\n", with: "\nrender\n")))
        }
    }

    func testADownloadNamesAndSignsTheDevice() async throws {
        var answer = sampleAnswer
        answer["attested"] = true
        StubProtocol.handler = { _ in (200, self.json(answer)) }
        let video = try WolvyVideo(videoId: "vid_1", accountId: 33, viewerToken: "vt")
        _ = try await provenSource().fetchOffline(video: video, ask: .init(purpose: "renew", height: nil, downloadId: 812))
        let request = try XCTUnwrap(StubProtocol.lastRequest)
        let body = Data(try XCTUnwrap(StubProtocol.lastBody).utf8)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "user_id=33&video_id=vid_1&vt=vt&purpose=renew&download_id=812")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Wolvy-Device"), Vector.deviceId)
        let message = signed(request, purpose: "render", body: body)
        XCTAssertTrue(message.contains("\n\(Vector.deviceId)\n"))
        XCTAssertTrue(verifies(request.value(forHTTPHeaderField: "X-Wolvy-App-Signature"), message))
    }

    func testAnUnprovenAppCannotDownload() async throws {
        StubProtocol.lastRequest = nil
        StubProtocol.handler = { _ in XCTFail("no request"); return (500, Data()) }
        let wolvy = FakeWolvy()
        wolvy.device = nil
        let video = try WolvyVideo(videoId: "vid_1", accountId: 33, viewerToken: "vt")
        do {
            _ = try await provenSource(wolvy).fetchOffline(video: video, ask: .init(purpose: "download", height: nil, downloadId: nil))
            XCTFail()
        } catch let e as WolvyError {
            XCTAssertEqual(e.reason, "attestation_required")
        }
        XCTAssertNil(StubProtocol.lastRequest)
    }

    func testTheReportIsSignedWithTheDevice() async throws {
        let body = Data(#"{"user_id":33,"downloads":[]}"#.utf8)
        let made = await provenSource().syncRequest(accountId: 33, body: body, userAgent: "ua")
        let request = try XCTUnwrap(made)
        XCTAssertEqual(request.url?.absoluteString, "https://wolvy.net/api/app_offline_sync")
        XCTAssertEqual(request.httpBody, body)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Wolvy-Device"), Vector.deviceId)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Wolvy-App-Key-Id"), FakeWolvy.keyId)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Wolvy-Platform"), "ios")
        XCTAssertTrue(verifies(request.value(forHTTPHeaderField: "X-Wolvy-App-Signature"), signed(request, purpose: "sync", body: body)))

        let wolvy = FakeWolvy()
        wolvy.device = nil
        let unproven = await provenSource(wolvy).syncRequest(accountId: 33, body: body, userAgent: "ua")
        XCTAssertNil(unproven)
    }

    func testAPhoneBehindSignsItsRequestsWithWolvysTime() async throws {
        var answer = sampleAnswer
        answer["attested"] = true
        StubProtocol.handler = { _ in (200, self.json(answer)) }
        let wolvy = FakeWolvy()
        wolvy.now = 1_795_288_000 - 900
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        wolvy.answers = [FakeWolvy.setUp, FakeWolvy.key]
        let source = WolvyAppRenderVideoSource(appId: "net.wolvy.test", sdk: "wolvy-ios/1.0.0", apiBase: URL(string: "https://wolvy.net/api")!,
                                               session: URLSession(configuration: config), attestor: wolvy.attestor(FakeAttest(), MemoryStore()),
                                               clock: { 1_795_288_000 - 900 })
        let video = try WolvyVideo(videoId: "vid_1", accountId: 33, viewerToken: "vt")
        let data = try await source.fetch(video: video, sessionId: nil)
        let request = try XCTUnwrap(StubProtocol.lastRequest)
        let body = Data(try XCTUnwrap(StubProtocol.lastBody).utf8)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Wolvy-App-Timestamp"), "1795288000")
        XCTAssertTrue(verifies(request.value(forHTTPHeaderField: "X-Wolvy-App-Signature"), signed(request, purpose: "render", body: body)))
        // The licence and the reports too.
        XCTAssertEqual(data.licenceHeaders(body: Data("spc".utf8))["X-Wolvy-App-Timestamp"], "1795288000")
        let report = await source.syncRequest(accountId: 33, body: Data("{}".utf8), userAgent: "ua")
        XCTAssertEqual(report?.value(forHTTPHeaderField: "X-Wolvy-App-Timestamp"), "1795288000")
    }

    func testAnUnprovenAnswerGetsNoLicenceSignature() async throws {
        StubProtocol.handler = { _ in (200, self.json(sampleAnswer)) }
        let video = try WolvyVideo(videoId: "vid_1", accountId: 33, viewerToken: "vt")
        let data = try await provenSource().fetch(video: video, sessionId: nil)
        XCTAssertFalse(data.attested)
        XCTAssertEqual(data.licenceHeaders(body: Data("spc".utf8)), [:])
    }
}
