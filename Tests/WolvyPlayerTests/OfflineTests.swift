import XCTest
@testable import WolvyPlayer

/// A token whose payload is `json` (the signature is never checked by the SDK).
private func token(payload json: String) -> String {
    let payload = Data(json.utf8).base64EncodedString()
        .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    return "\(payload).c2ln"
}

final class OfflineRulesTests: XCTestCase {
    func testTiersFollowThePackager() {
        XCTAssertEqual(OfflineRules.tier(360), "SD")
        XCTAssertEqual(OfflineRules.tier(480), "SD")
        XCTAssertEqual(OfflineRules.tier(481), "HD")
        XCTAssertEqual(OfflineRules.tier(720), "HD")
        XCTAssertEqual(OfflineRules.tier(1080), "HD")
        XCTAssertEqual(OfflineRules.tier(2160), "UHD")
        XCTAssertNil(OfflineRules.tier(0))
        XCTAssertNil(OfflineRules.tier(5000))
        XCTAssertEqual(WolvyDownloads.defaultMaxHeight, 720)
    }

    private let master = """
    #EXTM3U
    #EXT-X-VERSION:6
    #EXT-X-SESSION-KEY:METHOD=SAMPLE-AES,URI="skd://457d8021e1d871389d84",KEYFORMAT="com.apple.streamingkeydelivery",KEYFORMATVERSIONS="1"
    #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="und",DEFAULT=YES,URI="audio/index.m3u8"
    #EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2",AUDIO="audio"
    360p/index.m3u8
    #EXT-X-STREAM-INF:BANDWIDTH=2400000,RESOLUTION=1280x720,CODECS="avc1.4d401f,mp4a.40.2",AUDIO="audio"
    720p/index.m3u8
    #EXT-X-STREAM-INF:BANDWIDTH=2600000,RESOLUTION=1280x720,CODECS="hvc1.1.6.L93.90,mp4a.40.2",AUDIO="audio"

    720p-hevc/index.m3u8
    #EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080,CODECS="avc1.640028,mp4a.40.2",AUDIO="audio"
    1080p/index.m3u8
    #EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=90000,RESOLUTION=1280x720,URI="720p/iframes.m3u8"
    """

    func testVariantsAreReadFromTheMasterPlaylist() {
        let v = OfflineRules.variants(master)
        XCTAssertEqual(v.count, 4)
        XCTAssertEqual(v[0], OfflineRules.Variant(bandwidth: 800_000, height: 360, uri: "360p/index.m3u8"))
        XCTAssertEqual(v[2].uri, "720p-hevc/index.m3u8")
        XCTAssertEqual(v[3].height, 1080)
        XCTAssertEqual(OfflineRules.attribute("CODECS", in: #"BANDWIDTH=1,CODECS="a,b",X=2"#), "a,b")
        XCTAssertEqual(OfflineRules.attribute("X", in: #"BANDWIDTH=1,CODECS="a,b",X=2"#), "2")
        XCTAssertNil(OfflineRules.attribute("WIDTH", in: "BANDWIDTH=1"))
        XCTAssertTrue(OfflineRules.variants("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1").isEmpty)
    }

    func testPickTakesTheTallestUnderTheCapThenTheBitrate() {
        let v = OfflineRules.variants(master)
        XCTAssertEqual(OfflineRules.pick(v, cap: 720)?.uri, "720p-hevc/index.m3u8")
        XCTAssertEqual(OfflineRules.pick(v, cap: 1080)?.height, 1080)
        XCTAssertEqual(OfflineRules.pick(v, cap: 4320)?.height, 1080)
        XCTAssertEqual(OfflineRules.pick(v, cap: 480)?.height, 360)
        XCTAssertNil(OfflineRules.pick(v, cap: 240))
        XCTAssertNil(OfflineRules.pick([OfflineRules.Variant(bandwidth: 1, height: 0, uri: "x")], cap: 720))
    }

    func testTheKeyAddressIsFound() {
        XCTAssertEqual(OfflineRules.keyIdentifier(in: master), "skd://457d8021e1d871389d84")
        XCTAssertEqual(OfflineRules.keyIdentifier(in: #"#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://abc?x=1",KEYFORMAT="com.apple.streamingkeydelivery""#),
                       "skd://abc?x=1")
        XCTAssertNil(OfflineRules.keyIdentifier(in: #"#EXT-X-KEY:METHOD=AES-128,URI="https://k/1""#))
    }

    func testRenewalIsDueAfterHalfTheLicence() {
        XCTAssertFalse(OfflineRules.renewDue(licensedAt: 1000, seconds: 86_400, now: 1000 + 43_199))
        XCTAssertTrue(OfflineRules.renewDue(licensedAt: 1000, seconds: 86_400, now: 1000 + 43_200))
        XCTAssertTrue(OfflineRules.renewDue(licensedAt: 1000, seconds: 86_400, now: 1000 + 90_000))
        XCTAssertFalse(OfflineRules.renewDue(licensedAt: 1000, seconds: 0, now: 99_999))
    }

    /// The same vectors as the server's and the Android SDK's tests.
    func testReportSignaturesMatchTheServer() {
        let key = "eb711934de8e1e829a6557222019b07c5a53f4738aab7b607d664ed991a865ca"
        let plays = [
            OfflinePlay(id: "3f1c2a9e-0000-4000-8000-000000000001", startedAt: 1_765_180_800, seconds: 95, position: 120, open: false),
            OfflinePlay(id: "3f1c2a9e-0000-4000-8000-000000000002", startedAt: 1_765_184_400, seconds: 30, position: 31, open: false),
        ]
        let message = OfflineRules.syncMessage(downloadId: 12, deleted: false, plays: plays)
        XCTAssertEqual(message, "12|0|3f1c2a9e-0000-4000-8000-000000000001,1765180800,95,120;3f1c2a9e-0000-4000-8000-000000000002,1765184400,30,31")
        XCTAssertEqual(OfflineRules.signature(reportKey: key, message: message),
                       "6f50154297703d758c9a48d72aef54ee8b0a6cf8a19318947cb678931a59fced")
        let deleted = OfflineRules.syncMessage(downloadId: 12, deleted: true, plays: [])
        XCTAssertEqual(deleted, "12|1|")
        XCTAssertEqual(OfflineRules.signature(reportKey: key, message: deleted),
                       "fa89fcc6c1a1b0a1510f0edd78e7d648ce61d906bcd4e86c24a7424041591f7a")
    }

    func testTokenClaimsTellWhetherDownloadsAreAllowed() {
        XCTAssertTrue(TokenClaims.allowsDownload(token(payload: #"{"vid":"a","dl":true}"#)))
        XCTAssertTrue(TokenClaims.allowsDownload(token(payload: #"{"vid":"a","dl":3}"#)))
        XCTAssertTrue(TokenClaims.allowsDownload(token(payload: #"{"vid":"a","dl":30.0}"#)))
        XCTAssertFalse(TokenClaims.allowsDownload(token(payload: #"{"vid":"a","dl":false}"#)))
        XCTAssertFalse(TokenClaims.allowsDownload(token(payload: #"{"vid":"a","dl":0}"#)))
        XCTAssertFalse(TokenClaims.allowsDownload(token(payload: #"{"vid":"a"}"#)))
        XCTAssertFalse(TokenClaims.allowsDownload("not a token"))
        XCTAssertFalse(TokenClaims.allowsDownload(""))
        XCTAssertEqual(TokenClaims.expiresAt(token(payload: #"{"exp":1800000000}"#)), 1_800_000_000)
        XCTAssertNil(TokenClaims.expiresAt(token(payload: #"{"exp":0}"#)))
        // A JWT: the payload is the middle part.
        let jwt = "eyJhbGciOiJIUzI1NiJ9." + token(payload: #"{"dl":1}"#)
        XCTAssertTrue(TokenClaims.allowsDownload(jwt))
    }

    func testAnEndedKeyIsRecognisedInTheErrorChain() {
        let ended = NSError(domain: "CoreMediaErrorDomain", code: -42800)
        XCTAssertTrue(OfflineRules.isExpiredKey(ended))
        XCTAssertTrue(OfflineRules.isExpiredKey(NSError(domain: AVFoundationErrorDomainName, code: -11800,
                                                        userInfo: [NSUnderlyingErrorKey: ended])))
        XCTAssertFalse(OfflineRules.isExpiredKey(NSError(domain: "CoreMediaErrorDomain", code: -12660)))
        XCTAssertFalse(OfflineRules.isExpiredKey(nil))
        XCTAssertTrue(OfflineRules.isStorageFull(NSError(domain: NSURLErrorDomain, code: -3000,
                                                         userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])))
        XCTAssertFalse(OfflineRules.isStorageFull(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)))
    }
}

private let AVFoundationErrorDomainName = "AVFoundationErrorDomain"

final class OfflineAnswerTests: XCTestCase {
    private func downloadAnswer() -> [String: Any] {
        var a = sampleAnswer
        a["title"] = "Lesson 1"
        a["offline"] = [
            "download_id": 812, "seconds": 86_400, "expires_at": 1_765_267_200, "tier": "HD",
            "report_key": "eb711934de8e1e829a6557222019b07c5a53f4738aab7b607d664ed991a865ca",
            "devices": ["limit": 2, "used": 1],
        ]
        return a
    }

    func testTheDownloadGrantIsRead() throws {
        let d = try WolvyPlaybackData.fromJSON(downloadAnswer())
        XCTAssertEqual(d.title, "Lesson 1")
        XCTAssertEqual(d.offline, WolvyPlaybackData.OfflineGrant(
            downloadId: 812, seconds: 86_400, expiresAt: 1_765_267_200, tier: "HD",
            reportKey: "eb711934de8e1e829a6557222019b07c5a53f4738aab7b607d664ed991a865ca", devicesLimit: 2, devicesUsed: 1))
    }

    func testTheKeptMetaHasNoTokens() throws {
        let d = try WolvyPlaybackData.fromJSON(downloadAnswer())
        let meta = try XCTUnwrap(d.meta)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: meta) as? [String: Any])
        XCTAssertEqual(json["title"] as? String, "Lesson 1")
        XCTAssertEqual(json["viewer_id"] as? String, "spike-test")
        for secret in ["token", "cdn_token", "cdn_exp", "session_id", "offline", "expires_in"] {
            XCTAssertNil(json[secret], secret)
        }
        let text = String(decoding: meta, as: UTF8.self)
        XCTAssertFalse(text.contains("eb711934"))
        XCTAssertFalse(text.contains("AbC-123_x"))
    }

    func testADownloadedCopyPlaysFromTheKeptMeta() throws {
        let d = try WolvyPlaybackData.fromJSON(downloadAnswer())
        let local = try XCTUnwrap(WolvyPlaybackData.local(meta: try XCTUnwrap(d.meta)))
        XCTAssertEqual(local.licenceToken, "")
        XCTAssertNil(local.sessionId)
        XCTAssertNil(local.offline)
        XCTAssertEqual(local.serverId, "25001")
        XCTAssertEqual(local.title, "Lesson 1")
        XCTAssertEqual(local.duration, 81.5)
        XCTAssertEqual(local.captions.map(\.language), ["en", "ar"])
        XCTAssertEqual(local.chapters.map(\.title), ["One", "Two"])
        XCTAssertEqual(local.playerColor, "#FF0055")
        XCTAssertTrue(local.watermark.enabled)
        XCTAssertNil(WolvyPlaybackData.local(meta: Data("{}".utf8)))
        XCTAssertNil(WolvyPlaybackData.local(meta: Data("not json".utf8)))
    }

    func testStreamingHasNoGrant() throws {
        let d = try WolvyPlaybackData.fromJSON(sampleAnswer)
        XCTAssertNil(d.offline)
        XCTAssertNil(d.title)
    }

    func testAGrantWithoutAReportKeyIsABadAnswer() {
        var a = downloadAnswer()
        a["offline"] = ["download_id": 812, "seconds": 86_400]
        XCTAssertThrowsError(try WolvyPlaybackData.fromJSON(a)) { error in
            XCTAssertEqual((error as? WolvyError)?.reason, "bad_answer")
        }
        a["offline"] = ["download_id": 0, "report_key": "k"]
        XCTAssertThrowsError(try WolvyPlaybackData.fromJSON(a))
    }
}

final class OfflineStoreTests: XCTestCase {
    private func record(_ id: String, downloadId: Int64, status: String = OfflineRecord.active) -> OfflineRecord {
        OfflineRecord(videoId: id, accountId: 33, viewerToken: "t", downloadId: downloadId, reportKey: "k", seconds: 86_400,
                      licensedAt: 1000, expiresAt: 87_400, tier: "HD", height: 720, bandwidth: 2_400_000, title: "T",
                      keyIdentifier: "skd://\(id)", serverId: "25001", location: "Library/x.movpkg", done: true, bytes: 10,
                      paused: false, failure: nil, meta: Data("{}".utf8), status: status, reason: nil,
                      plays: [OfflinePlay(id: "p1", startedAt: 1, seconds: 2, position: 3, open: true)],
                      captionLanguages: ["en"], createdAt: 1000)
    }

    func testRecordsSurviveEncoding() throws {
        let records = [record("a", downloadId: 1), record("b", downloadId: 2, status: OfflineRecord.deleted)]
        let data = OfflineStore.encode(records)
        XCTAssertEqual(OfflineStore.decode(data), records)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 1)
        let plays = ((json["downloads"] as? [[String: Any]])?.first?["plays"] as? [[String: Any]])?.first
        XCTAssertEqual(plays?["started_at"] as? Int, 1)
        XCTAssertTrue(OfflineStore.decode(Data("garbage".utf8)).isEmpty)
    }

    @MainActor
    func testADeletedRecordIsKeptApartUntilReported() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = OfflineStore(dir: dir)
        store.put(record("a", downloadId: 1))
        let deleted = try XCTUnwrap(store.markDeleted("a"))
        XCTAssertEqual(deleted.storeKey, "deleted:1")
        XCTAssertFalse(deleted.plays[0].open)
        XCTAssertNil(store.get("a"))
        XCTAssertTrue(store.downloads().isEmpty)

        // The same video again, before the report went.
        store.put(record("a", downloadId: 2))
        XCTAssertEqual(store.all().count, 2)
        XCTAssertEqual(store.get("a")?.downloadId, 2)

        // A change to an old copy of a replaced record finds nothing.
        XCTAssertNil(store.update(record("a", downloadId: 9)) { $0.bytes = 99 })
        XCTAssertEqual(store.update(record("a", downloadId: 2)) { $0.bytes = 99 }?.bytes, 99)

        // Written to disk and read back.
        let again = OfflineStore(dir: dir)
        XCTAssertEqual(again.all().count, 2)
        again.drop(deleted)
        XCTAssertEqual(OfflineStore(dir: dir).all().map(\.downloadId), [2])
    }
}
