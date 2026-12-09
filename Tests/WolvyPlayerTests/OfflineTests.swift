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
        // Wolvy's rule: true, or a whole number of days from 1 to 30. Anything else is no right.
        XCTAssertTrue(TokenClaims.allowsDownload(token(payload: #"{"vid":"a","dl":1}"#)))
        XCTAssertTrue(TokenClaims.allowsDownload(token(payload: #"{"vid":"a","dl":30}"#)))
        for refused in ["31", "45", "1.5", "-1", "1e300", "\"5\"", "null", "[1]"] {
            XCTAssertFalse(TokenClaims.allowsDownload(token(payload: #"{"vid":"a","dl":"# + refused + "}")), refused)
        }
        XCTAssertFalse(TokenClaims.allowsDownload("not a token"))
        XCTAssertFalse(TokenClaims.allowsDownload(""))
        XCTAssertEqual(TokenClaims.expiresAt(token(payload: #"{"exp":1800000000}"#)), 1_800_000_000)
        XCTAssertNil(TokenClaims.expiresAt(token(payload: #"{"exp":0}"#)))
        // A JWT: the payload is the middle part.
        let jwt = "eyJhbGciOiJIUzI1NiJ9." + token(payload: #"{"dl":1}"#)
        XCTAssertTrue(TokenClaims.allowsDownload(jwt))
    }

    func testTheTokensViewerIsRead() {
        XCTAssertEqual(TokenClaims.viewerId(token(payload: #"{"vid":"student-1","exp":1}"#)), "student-1")
        XCTAssertEqual(TokenClaims.viewerId(token(payload: #"{"vid":42}"#)), "42")
        XCTAssertNil(TokenClaims.viewerId(token(payload: #"{"vid":""}"#)))
        XCTAssertNil(TokenClaims.viewerId(token(payload: #"{"exp":1}"#)))
        XCTAssertNil(TokenClaims.viewerId("garbage"))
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

func offlineRecord(_ id: String, downloadId: Int64, status: String = OfflineRecord.active, meta: String = "{}",
                   done: Bool = true, taskId: Int? = nil, accountId: Int64 = 33, createdAt: Int64 = 1000) -> OfflineRecord {
    var r = OfflineRecord(videoId: id, accountId: accountId, viewerToken: "t", downloadId: downloadId, reportKey: "k", seconds: 86_400,
                          licensedAt: 1000, expiresAt: 87_400, tier: "HD", height: 720, bandwidth: 2_400_000, title: "T",
                          keyIdentifier: "skd://\(id)", serverId: "25001", location: "Library/x.movpkg", done: done, bytes: 10,
                          paused: false, failure: nil, meta: Data(meta.utf8), status: status, reason: nil,
                          plays: [OfflinePlay(id: "p1", startedAt: 1, seconds: 2, position: 3, open: true)],
                          captionLanguages: ["en"], createdAt: createdAt)
    r.taskId = taskId
    return r
}

final class OfflineStoreTests: XCTestCase {
    private func record(_ id: String, downloadId: Int64, status: String = OfflineRecord.active) -> OfflineRecord {
        offlineRecord(id, downloadId: downloadId, status: status)
    }

    func testTheTaskIdIsKeptAndOldRecordsStillRead() throws {
        let r = offlineRecord("a", downloadId: 1, taskId: 7)
        XCTAssertEqual(OfflineStore.decode(OfflineStore.encode([r])).first?.taskId, 7)
        // A list written before the task id existed.
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: OfflineStore.encode([offlineRecord("b", downloadId: 2)])) as? [String: Any])
        var downloads = try XCTUnwrap(json["downloads"] as? [[String: Any]])
        downloads[0]["taskId"] = nil
        json["downloads"] = downloads
        let old = OfflineStore.decode(try JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(old.count, 1)
        XCTAssertNil(old.first?.taskId)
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

    @MainActor
    func testPlaysLeftOpenByAnEndedRunAreClosedAtStart() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // The app was closed while a downloaded video played: its play is still open.
        let store = OfflineStore(dir: dir)
        var r = record("a", downloadId: 1)
        r.plays.append(OfflinePlay(id: "p2", startedAt: 5, seconds: 40, position: 41, open: false))
        store.put(r)
        store.put(record("b", downloadId: 2))
        XCTAssertEqual(store.all().flatMap(\.plays).filter(\.open).count, 2)

        let next = OfflineStore(dir: dir)
        next.closeOpenPlays()
        XCTAssertTrue(OfflineStore(dir: dir).all().flatMap(\.plays).allSatisfy { !$0.open })
        XCTAssertEqual(next.get("a")?.plays.map(\.seconds), [2, 40])
    }
}

/// Each play of a downloaded copy counts its own seconds, and is saved as it goes.
final class OfflinePlayRecorderTests: XCTestCase {
    @MainActor
    func testEachPlayCountsItsOwnSecondsFromItsStart() {
        let started = Box<[String]>([])
        let saved = Box<[(id: String, seconds: Int, position: Int, ended: Bool)]>([])
        let recorder = OfflinePlayRecorder(start: { video in started.value.append(video); return "p\(started.value.count)" },
                                           save: { _, id, seconds, position, ended in saved.value.append((id, seconds, position, ended)) })
        var now = 100.0
        func play(from: Double, to: Double) {
            var t = from
            while t < to {
                recorder.tick(videoId: "v", playing: true, position: t, duration: 600, now: now)
                t += 0.25
                now += 0.25
            }
        }
        // Nothing starts while the copy is loaded but not playing.
        recorder.tick(videoId: "v", playing: false, position: 0, duration: 600, now: now)
        XCTAssertTrue(started.value.isEmpty)

        // 600 s watched to the end, then a replay of the first 20 s: a new play of 20 s, not 600.
        play(from: 0, to: 600)
        recorder.close(position: 600)
        play(from: 0, to: 20)
        recorder.close(position: 20)
        recorder.close(position: 20) // nothing open any more
        XCTAssertEqual(started.value, ["v", "v"])
        let closed = saved.value.filter(\.ended)
        XCTAssertEqual(closed.map(\.id), ["p1", "p2"])
        XCTAssertEqual(closed.map(\.seconds), [600, 20])

        // Saved every 15 s while it plays, and when the app goes to the background (left open).
        let first = saved.value.filter { $0.id == "p1" && !$0.ended }
        XCTAssertEqual(first.first?.seconds, 16) // seconds 0 to 15
        XCTAssertEqual(first.count, 39)
        play(from: 100, to: 105)
        recorder.saveNow(position: 105)
        XCTAssertEqual(saved.value.last?.id, "p3")
        XCTAssertEqual(saved.value.last?.ended, false)
        XCTAssertEqual(saved.value.last?.seconds, 5)
        play(from: 105, to: 106)
        XCTAssertEqual(started.value.count, 3) // the same play goes on
    }
}

/// The downloaded copy, the background session and the token providers.
final class DownloadsTests: XCTestCase {
    private let meta = #"{"server_id":"25001","viewer_id":"student-1"}"#

    func testADownloadedCopyPlaysOnlyForItsViewer() throws {
        let r = offlineRecord("v", downloadId: 1, meta: meta)
        func video(_ payload: String) throws -> WolvyVideo { try WolvyVideo(videoId: "v", accountId: 33, viewerToken: token(payload: payload)) }
        XCTAssertTrue(WolvyDownloads.sameViewer(r, try video(#"{"vid":"student-1","exp":1800000000}"#)))
        XCTAssertFalse(WolvyDownloads.sameViewer(r, try video(#"{"vid":"student-2","exp":1800000000}"#)))
        XCTAssertFalse(WolvyDownloads.sameViewer(r, try video(#"{"vid":"Student-1"}"#)))
        XCTAssertFalse(WolvyDownloads.sameViewer(r, try video(#"{"exp":1800000000}"#)))
        XCTAssertFalse(WolvyDownloads.sameViewer(r, try WolvyVideo(videoId: "v", accountId: 33, viewerToken: "any-token")))
        // No viewer kept with the download: nobody's copy.
        let noViewer = offlineRecord("v", downloadId: 1, meta: #"{"server_id":"25001"}"#)
        XCTAssertFalse(WolvyDownloads.sameViewer(noViewer, try video(#"{"vid":"student-1"}"#)))
    }

    func testTaskEventsFindTheirRecordBeforeAdoption() {
        let r = offlineRecord("v", downloadId: 1, done: false, taskId: 7)
        // The task this run knows.
        XCTAssertTrue(WolvyDownloads.taskEventBelongs(record: r, knownTaskId: 7, taskId: 7))
        XCTAssertFalse(WolvyDownloads.taskEventBelongs(record: r, knownTaskId: 9, taskId: 7))
        // A background relaunch: the session reports before getAllTasks adopted the task.
        XCTAssertTrue(WolvyDownloads.taskEventBelongs(record: r, knownTaskId: nil, taskId: 7))
        XCTAssertFalse(WolvyDownloads.taskEventBelongs(record: r, knownTaskId: nil, taskId: 8))
        XCTAssertTrue(WolvyDownloads.taskEventBelongs(record: offlineRecord("v", downloadId: 1, done: false), knownTaskId: nil, taskId: 8))
        // Removed, revoked or already complete: the files are not kept.
        XCTAssertFalse(WolvyDownloads.taskEventBelongs(record: nil, knownTaskId: nil, taskId: 7))
        XCTAssertFalse(WolvyDownloads.taskEventBelongs(record: offlineRecord("v", downloadId: 1, status: OfflineRecord.revoked, done: false, taskId: 7),
                                                       knownTaskId: nil, taskId: 7))
        XCTAssertFalse(WolvyDownloads.taskEventBelongs(record: offlineRecord("v", downloadId: 1, done: true, taskId: 7), knownTaskId: nil, taskId: 7))
    }

    @MainActor
    func testTokenProvidersAreClearedAndRemovedWithTheirDownload() throws {
        let downloads = WolvyDownloads.shared
        defer { downloads.clearTokenProviders() }
        let provider: WolvyViewerTokenProvider = { _ in "fresh" }
        downloads.tokenProvider = provider
        downloads.keepProvider(try WolvyVideo(videoId: "va", accountId: 33, viewerToken: "t", tokenProvider: provider))
        downloads.keepProvider(try WolvyVideo(videoId: "vb", accountId: 33, viewerToken: "t", tokenProvider: provider))
        downloads.keepProvider(try WolvyVideo(videoId: "vc", accountId: 33, viewerToken: "t"))
        XCTAssertEqual(Set(downloads.providers.keys), ["va", "vb"])

        downloads.remove("va")
        XCTAssertEqual(Set(downloads.providers.keys), ["vb"])
        XCTAssertNotNil(downloads.tokenProvider)

        downloads.clearTokenProviders()
        XCTAssertTrue(downloads.providers.isEmpty)
        XCTAssertNil(downloads.tokenProvider)

        downloads.tokenProvider = provider
        downloads.keepProvider(try WolvyVideo(videoId: "vd", accountId: 33, viewerToken: "t", tokenProvider: provider))
        downloads.removeAll()
        XCTAssertTrue(downloads.providers.isEmpty)
        XCTAssertNotNil(downloads.tokenProvider) // removeAll leaves the app's own provider
    }

    func testThePrivacyManifestShipsWithThePackage() throws {
        let url = try XCTUnwrap(WolvyResources.privacyManifest)
        let plist = try XCTUnwrap(try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false)
        XCTAssertEqual((plist["NSPrivacyTrackingDomains"] as? [String])?.isEmpty, true)
        let apis = try XCTUnwrap(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        var reasons: [String: [String]] = [:]
        for api in apis { reasons[api["NSPrivacyAccessedAPIType"] as? String ?? ""] = api["NSPrivacyAccessedAPITypeReasons"] as? [String] }
        XCTAssertEqual(reasons, ["NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1"],
                                 "NSPrivacyAccessedAPICategorySystemBootTime": ["35F9.1"]])
        let collected = try XCTUnwrap(plist["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        var types: [String: [String]] = [:]
        for entry in collected {
            XCTAssertEqual(entry["NSPrivacyCollectedDataTypeLinked"] as? Bool, true)
            XCTAssertEqual(entry["NSPrivacyCollectedDataTypeTracking"] as? Bool, false)
            types[entry["NSPrivacyCollectedDataType"] as? String ?? ""] = entry["NSPrivacyCollectedDataTypePurposes"] as? [String]
        }
        // The install's device id (X-Wolvy-Device, downloads), the viewer id from the token, the
        // country Wolvy derives from the IP address, and playback analytics.
        let both = ["NSPrivacyCollectedDataTypePurposeAppFunctionality", "NSPrivacyCollectedDataTypePurposeAnalytics"]
        XCTAssertEqual(types, [
            "NSPrivacyCollectedDataTypeDeviceID": ["NSPrivacyCollectedDataTypePurposeAppFunctionality"],
            "NSPrivacyCollectedDataTypeUserID": both,
            "NSPrivacyCollectedDataTypeCoarseLocation": both,
            "NSPrivacyCollectedDataTypeProductInteraction": both,
        ])
        XCTAssertEqual(collected.count, 4)
    }
}

/// An existing download is renewed or continued only with its own viewer's token; anything about
/// an older download of a video leaves the newer one alone; and each prepare finishes only its own.
final class DownloadViewerTests: XCTestCase {
    private let meta = #"{"server_id":"25001","viewer_id":"student-1"}"#
    private let far: Int64 = 4_102_444_800
    private var mine: String { token(payload: #"{"vid":"student-1","dl":true,"exp":4102444800}"#) }
    private var theirs: String { token(payload: #"{"vid":"student-2","dl":true,"exp":4102444800}"#) }

    private func record(_ id: String, downloadId: Int64 = 1, done: Bool = true, kept: String = "t") -> OfflineRecord {
        var r = offlineRecord(id, downloadId: downloadId, meta: meta, done: done)
        r.viewerToken = kept
        r.plays = []
        return r
    }

    func testOnlyTheDownloadsViewerRenewsOrContinuesIt() throws {
        XCTAssertEqual(WolvyDownloads.viewerId(of: record("v")), "student-1")
        XCTAssertNil(WolvyDownloads.viewerId(of: offlineRecord("v", downloadId: 1)))
        XCTAssertTrue(WolvyDownloads.tokenFits(mine, viewerId: "student-1"))
        XCTAssertFalse(WolvyDownloads.tokenFits(theirs, viewerId: "student-1"))
        XCTAssertFalse(WolvyDownloads.tokenFits(token(payload: #"{"vid":"student-1"}"#), viewerId: "student-1")) // no dl
        XCTAssertTrue(WolvyDownloads.tokenFits(theirs, viewerId: nil)) // a new download: any viewer
        XCTAssertTrue(WolvyDownloads.tokenUsable(mine, viewerId: "student-1", now: 1_800_000_000))
        XCTAssertFalse(WolvyDownloads.tokenUsable(mine, viewerId: "student-1", now: far - 30)) // ends within the minute
        XCTAssertFalse(WolvyDownloads.tokenUsable(theirs, viewerId: "student-1", now: 1_800_000_000))

        // download(): the same viewer and account continue; another viewer or account, or a revoked one, start over.
        let r = record("v")
        XCTAssertTrue(WolvyDownloads.continues(r, with: try WolvyVideo(videoId: "v", accountId: 33, viewerToken: mine)))
        XCTAssertFalse(WolvyDownloads.continues(r, with: try WolvyVideo(videoId: "v", accountId: 33, viewerToken: theirs)))
        XCTAssertFalse(WolvyDownloads.continues(r, with: try WolvyVideo(videoId: "v", accountId: 44, viewerToken: mine)))
        var revoked = r
        revoked.status = OfflineRecord.revoked
        XCTAssertFalse(WolvyDownloads.continues(revoked, with: try WolvyVideo(videoId: "v", accountId: 33, viewerToken: mine)))
    }

    @MainActor
    func testATokenForAnotherViewerIsNeverPicked() async throws {
        let downloads = WolvyDownloads.shared
        defer { downloads.clearTokenProviders() }
        let given = Box<String?>(nil)
        downloads.tokenProvider = { _ in given.value }

        // Their token as the hint, as the kept one, and from the provider: none is used.
        given.value = theirs
        let none = await downloads.pickToken(record("v", kept: theirs), hint: theirs)
        XCTAssertNil(none)
        // The viewer's own, from any of the three.
        let hinted = await downloads.pickToken(record("v", kept: theirs), hint: mine)
        XCTAssertEqual(hinted, mine)
        let kept = await downloads.pickToken(record("v", kept: mine), hint: theirs)
        XCTAssertEqual(kept, mine)
        given.value = mine
        let provided = await downloads.pickToken(record("v", kept: theirs), hint: theirs)
        XCTAssertEqual(provided, mine)
        // No viewer kept with the download: no token at all.
        let unknown = await downloads.pickToken(offlineRecord("v", downloadId: 1), hint: mine)
        XCTAssertNil(unknown)
    }

    @MainActor
    func testARefreshedTokenMustBeTheViewersAndNoProviderIsCalledAfterAClear() async throws {
        let downloads = WolvyDownloads.shared
        defer { downloads.clearTokenProviders() }
        let calls = Box(0)
        let given = Box<String?>(nil)
        downloads.tokenProvider = { _ in calls.value += 1; return given.value }
        let video = try WolvyVideo(videoId: "v", accountId: 33, viewerToken: mine)

        let provider = try XCTUnwrap(downloads.downloadProvider(for: video, viewerId: "student-1"))
        given.value = theirs
        let refused = try await provider(video)
        XCTAssertNil(refused)
        given.value = mine
        let taken = try await provider(video)
        XCTAssertEqual(taken, mine)
        XCTAssertEqual(calls.value, 2)

        // A request under way when the app clears its providers calls none after.
        downloads.clearTokenProviders()
        let afterClear = try await provider(video)
        XCTAssertNil(afterClear)
        XCTAssertEqual(calls.value, 2)
        // One set again serves new requests only.
        downloads.tokenProvider = { _ in calls.value += 1; return given.value }
        let stale = try await provider(video)
        XCTAssertNil(stale)
        let fresh = try await XCTUnwrap(downloads.downloadProvider(for: video, viewerId: "student-1"))(video)
        XCTAssertEqual(fresh, mine)
        XCTAssertEqual(calls.value, 3)
    }

    func testEachPrepareFinishesOnlyItsOwnEntry() {
        var p = Preparations()
        func queued(_ id: String) -> WolvyDownload {
            WolvyDownload(videoId: id, accountId: 33, title: nil, state: .queued, percent: 0, bytes: 0, height: nil, expiresAt: nil, error: nil)
        }
        // download, remove, download: the first prepare's mark no longer holds the video.
        let first = p.begin(queued("v"))
        XCTAssertTrue(p.owns("v", first))
        XCTAssertNotNil(p.cancel("v"))
        let second = p.begin(queued("v"))
        XCTAssertFalse(p.owns("v", first))
        XCTAssertNil(p.end("v", first)) // the first neither finishes nor clears the second's entry
        XCTAssertNotNil(p["v"])
        XCTAssertEqual(p.videoIds, ["v"])
        XCTAssertEqual(p.end("v", second)?.videoId, "v")
        XCTAssertNil(p["v"])
        XCTAssertTrue(p.downloads.isEmpty)
        XCTAssertNil(p.cancel("v"))
    }

    /// Runs `body` with the shared downloads, then takes the video's records and files away. The
    /// network tests use downloads that are not done, so the SDK's own maintenance never renews them.
    @MainActor
    private func withStore(_ id: String, _ body: (WolvyDownloads) async throws -> Void) async rethrows {
        let downloads = WolvyDownloads.shared
        defer {
            for r in downloads.store.all() where r.videoId == id { downloads.store.drop(r) }
            try? FileManager.default.removeItem(at: WolvyDownloads.keyFile(id))
            try? FileManager.default.removeItem(at: WolvyDownloads.captionDir(id))
        }
        try await body(downloads)
    }

    private func touch(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
    }

    @MainActor
    func testAnAnswerAboutAnOlderDownloadLeavesTheNewerOneAlone() async throws {
        let id = "test-stale-answer"
        try await withStore(id) { downloads in
            let old = record(id, downloadId: 1)
            downloads.store.put(old)
            // The video removed and downloaded again while the report was on its way.
            downloads.store.put(record(id, downloadId: 2))
            let key = WolvyDownloads.keyFile(id), caption = WolvyDownloads.captionFile(id, language: "en")
            try touch(key)
            try touch(caption)

            downloads.settle(old, plays: [], result: ["result": "not_found"])
            downloads.settle(old, plays: [], result: ["result": "ok", "state": "revoked"])
            downloads.revokeLocal(old, WolvyError(.playbackError, "gone", reason: "download_not_found"))
            XCTAssertEqual(downloads.store.get(id)?.downloadId, 2)
            XCTAssertEqual(downloads.store.get(id)?.isActive, true)
            XCTAssertTrue(FileManager.default.fileExists(atPath: key.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: caption.path))

            // An answer about the current one still revokes it.
            downloads.settle(try XCTUnwrap(downloads.store.get(id)), plays: [], result: ["result": "not_found"])
            XCTAssertEqual(downloads.store.get(id)?.status, OfflineRecord.revoked)
            XCTAssertEqual(downloads.store.get(id)?.reason, "download_not_found")
            XCTAssertFalse(FileManager.default.fileExists(atPath: key.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: caption.path))
        }
    }

    @MainActor
    func testAnAnswerForARemovedDownloadKeepsItsDeletionToReport() async throws {
        let id = "test-removed-answer"
        try await withStore(id) { downloads in
            let sent = record(id, downloadId: 3)
            downloads.store.put(sent)
            let deleted = try XCTUnwrap(downloads.store.markDeleted(id))
            downloads.settle(sent, plays: [], result: ["result": "not_found"])
            // Still a deletion to report, not dropped or revoked from an old copy.
            XCTAssertEqual(downloads.store.all().filter { $0.videoId == id }.map(\.status), [OfflineRecord.deleted])
            downloads.settle(deleted, plays: [], result: ["result": "ok"])
            XCTAssertTrue(downloads.store.all().filter { $0.videoId == id }.isEmpty)
        }
    }

    // MARK: Restarts and renewals against a stubbed Wolvy

    private func stubbedSource() -> WolvyAppRenderVideoSource {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let wolvy = FakeWolvy()
        wolvy.answers = [FakeWolvy.setUp, FakeWolvy.key]
        // `.invalid` never resolves: the FairPlay certificate can't load, so no key is fetched here.
        return WolvyAppRenderVideoSource(appId: "net.wolvy.test", sdk: "wolvy-ios/1.0.0", apiBase: URL(string: "https://wolvy.invalid/api")!,
                                         session: URLSession(configuration: config), attestor: wolvy.attestor(FakeAttest(), MemoryStore()),
                                         clock: { 1_795_288_000 })
    }

    /// Answers `app_render_video` with `status` and `json`, keeping the bodies sent, and the report with nothing.
    private func stub(_ status: Int, _ json: [String: Any]) -> Box<[String]> {
        let bodies = Box<[String]>([])
        let answer = try! JSONSerialization.data(withJSONObject: json)
        let report = try! JSONSerialization.data(withJSONObject: ["status": "success", "downloads": []])
        StubProtocol.handler = { request in
            guard request.url?.lastPathComponent == "app_render_video" else { return (200, report) }
            bodies.value.append(StubProtocol.lastBody ?? "")
            return (status, answer)
        }
        return bodies
    }

    private func grant(_ downloadId: Int64) -> [String: Any] {
        var a = sampleAnswer
        a["viewer_id"] = "student-1"
        a["offline"] = ["download_id": downloadId, "seconds": 3_600, "expires_at": 1_795_291_600, "tier": "HD",
                        "report_key": String(repeating: "e", count: 64)]
        return a
    }

    @MainActor
    func testARestartFetchesAMissingKeyBeforeTheMedia() async throws {
        let id = "test-restart-key"
        try await withStore(id) { downloads in
            let before = downloads.source
            defer { downloads.source = before }
            downloads.source = stubbedSource()
            let sent = stub(200, grant(5))
            var r = record(id, downloadId: 5, done: false, kept: mine)
            r.location = nil
            r.failure = "download_missing"
            downloads.store.put(r)
            try? FileManager.default.removeItem(at: WolvyDownloads.keyFile(id))

            await downloads.restartNow(r, hint: nil)
            XCTAssertEqual(sent.value.count, 1)
            XCTAssertTrue(sent.value.first?.hasSuffix("purpose=download&download_id=5") == true)
            // The key was asked for first; with no key, no media task started.
            let after = try XCTUnwrap(downloads.store.get(id))
            XCTAssertEqual(after.failure, "network")
            XCTAssertNil(after.taskId)
        }
    }

    @MainActor
    func testAnEndedDownloadThatIsNotRenewedStreamsWhileOnline() async throws {
        let id = "test-ended-stream"
        try await withStore(id) { downloads in
            let before = downloads.source
            let media = WolvyDownloads.mediaUrl("Library/\(id).movpkg")
            defer {
                downloads.source = before
                downloads.networkOverride = nil
                try? FileManager.default.removeItem(at: media)
            }
            downloads.source = stubbedSource()
            let sent = stub(403, ["status": "error", "code": "download_not_allowed"])
            var r = record(id, downloadId: 30) // complete, its kept token allows nothing
            r.location = "Library/\(id).movpkg"
            r.expiresAt = 1000                 // the licence has ended
            downloads.store.put(r)
            try touch(media)
            try touch(WolvyDownloads.keyFile(id))
            let streaming = try WolvyVideo(videoId: id, accountId: 33, viewerToken: token(payload: #"{"vid":"student-1","exp":4102444800}"#))

            // Online with a streaming token only: no renewal can be asked for, so it streams.
            downloads.networkOverride = true
            let noToken = await downloads.openLocal(streaming)
            guard case .stream? = noToken else { return XCTFail("\(String(describing: noToken))") }
            XCTAssertTrue(sent.value.isEmpty)
            // Online, and Wolvy refuses the renewal: it streams.
            let refused = await downloads.openLocal(try WolvyVideo(videoId: id, accountId: 33, viewerToken: mine))
            guard case .stream? = refused else { return XCTFail("\(String(describing: refused))") }
            XCTAssertEqual(sent.value.count, 1)
            // The same when FairPlay refuses the stored key while it plays.
            let whilePlaying = await downloads.afterLocalLicenceError(streaming)
            guard case .stream = whilePlaying else { return XCTFail("\(String(describing: whilePlaying))") }
            XCTAssertEqual(downloads.store.get(id)?.isActive, true) // kept for when it can be renewed

            // Offline: the stored key is tried, then "connect to the internet".
            downloads.networkOverride = false
            let offline = await downloads.openLocal(streaming)
            guard case .play? = offline else { return XCTFail("\(String(describing: offline))") }
            let ended = await downloads.afterLocalLicenceError(streaming)
            guard case let .failed(error) = ended else { return XCTFail("\(String(describing: ended))") }
            XCTAssertEqual(error.reason, "download_expired")

            // Online, and Wolvy answers that the download was revoked: it streams too.
            downloads.networkOverride = true
            _ = stub(403, ["status": "error", "code": "download_revoked"])
            let revoked = await downloads.openLocal(try WolvyVideo(videoId: id, accountId: 33, viewerToken: mine))
            guard case .stream? = revoked else { return XCTFail("\(String(describing: revoked))") }
        }
    }

    @MainActor
    func testARestartUnderWayIsNotStartedTwice() async throws {
        let id = "test-restart-twice"
        try await withStore(id) { downloads in
            let before = downloads.source
            defer { downloads.source = before }
            downloads.source = stubbedSource()
            let sent = stub(200, grant(9))
            var r = record(id, downloadId: 9, done: false, kept: mine)
            r.location = nil
            r.failure = "network"
            downloads.store.put(r)
            try? FileManager.default.removeItem(at: WolvyDownloads.keyFile(id))

            // Retry tapped twice within the round trip: one request, so at most one task.
            async let first: Void = downloads.restartNow(r, hint: nil)
            async let second: Void = downloads.restartNow(r, hint: nil)
            _ = await (first, second)
            XCTAssertEqual(sent.value.count, 1)
            // Once it is over, the download can be restarted again.
            await downloads.restartNow(try XCTUnwrap(downloads.store.get(id)), hint: nil)
            XCTAssertEqual(sent.value.count, 2)
        }
    }

    /// A download with `count` ended plays.
    private func played(_ id: String, downloadId: Int64, plays count: Int, accountId: Int64 = 33) -> OfflineRecord {
        var r = offlineRecord(id, downloadId: downloadId, meta: meta, accountId: accountId)
        r.plays = (0 ..< count).map { i in
            OfflinePlay(id: UUID().uuidString.lowercased(), startedAt: 1_795_000_000 + Int64(i), seconds: 600, position: 601, open: false)
        }
        return r
    }

    func testAReportIsCutIntoRequestsWolvyTakes() throws {
        // Many downloads with the most plays each: cut by size, every body under the limit.
        let big = (0 ..< 60).map { played("v\($0)", downloadId: Int64($0 + 1), plays: 250) }
        let chunks = WolvyDownloads.reportChunks(account: 33, big.map { WolvyDownloads.reportItem($0, clockOffset: 0) })
        XCTAssertGreaterThan(chunks.count, 2)
        XCTAssertEqual(chunks.flatMap { $0.map(\.record.downloadId) }, Array(Int64(1) ... 60))
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.count, OfflineRules.syncMaxDownloads)
            XCTAssertTrue(chunk.allSatisfy { $0.plays.count == OfflineRules.syncMaxPlays })
            let body = try JSONSerialization.data(withJSONObject: WolvyDownloads.reportBody(33, chunk))
            XCTAssertLessThan(body.count, OfflineRules.syncMaxBytes)
        }
        // A request filled to the limit: the next download goes in the next one.
        let first = try JSONSerialization.data(withJSONObject: WolvyDownloads.reportBody(33, chunks[0] + [chunks[1][0]]))
        XCTAssertGreaterThanOrEqual(first.count, OfflineRules.syncMaxBytes)
        // Small entries: 50 a request.
        let small = (0 ..< 120).map { played("s\($0)", downloadId: Int64($0 + 1), plays: 0) }
        XCTAssertEqual(WolvyDownloads.reportChunks(account: 33, small.map { WolvyDownloads.reportItem($0, clockOffset: 0) }).map(\.count), [50, 50, 20])
    }

    func testPlaysAreReportedOnWolvysClock() throws {
        // A phone 15 minutes behind Wolvy recorded the play by its own clock.
        var r = played("v", downloadId: 12, plays: 0)
        r.plays = [OfflinePlay(id: "3f1c2a9e-0000-4000-8000-000000000001", startedAt: 1_765_180_800, seconds: 95, position: 120, open: false)]
        let item = WolvyDownloads.reportItem(r, clockOffset: 900)
        let sent = try XCTUnwrap((item.entry["plays"] as? [[String: Any]])?.first)
        XCTAssertEqual((sent["started_at"] as? NSNumber)?.int64Value, 1_765_181_700)
        let moved = OfflinePlay(id: r.plays[0].id, startedAt: 1_765_181_700, seconds: 95, position: 120, open: false)
        XCTAssertEqual(item.entry["sig"] as? String,
                       OfflineRules.signature(reportKey: r.reportKey, message: OfflineRules.syncMessage(downloadId: 12, deleted: false, plays: [moved])))
        // The answer settles the plays as they are kept on the phone.
        XCTAssertEqual(item.plays, r.plays)
        XCTAssertEqual(OfflineRules.onServerClock(r.plays, offset: -3_600).first?.startedAt, 1_765_177_200)
        XCTAssertEqual(OfflineRules.onServerClock(r.plays, offset: 0), r.plays)
        XCTAssertEqual(OfflineRules.onServerClock([OfflinePlay(id: "x", startedAt: .max, seconds: 1, position: 1, open: false)], offset: 5).first?.startedAt, .max)
    }

    @MainActor
    func testOneAccountsFailedReportLeavesTheOthersToGoOn() async throws {
        let downloads = WolvyDownloads.shared
        let before = downloads.source
        let a = played("test-report-a", downloadId: 21, plays: 1, accountId: 33)
        let b = played("test-report-b", downloadId: 22, plays: 1, accountId: 44)
        defer {
            downloads.source = before
            for r in downloads.store.all() where [a.videoId, b.videoId].contains(r.videoId) { downloads.store.drop(r) }
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let wolvy = FakeWolvy()
        wolvy.now = 1_795_288_000 - 900 // the phone is 15 minutes behind Wolvy
        wolvy.answers = [FakeWolvy.setUp, FakeWolvy.key, FakeWolvy.setUp, FakeWolvy.key]
        downloads.source = WolvyAppRenderVideoSource(appId: "net.wolvy.test", sdk: "wolvy-ios/1.0.1", apiBase: URL(string: "https://wolvy.invalid/api")!,
                                                     session: URLSession(configuration: config), attestor: wolvy.attestor(FakeAttest(), MemoryStore()),
                                                     clock: { 1_795_288_000 })
        downloads.store.put(a)
        downloads.store.put(b)
        // Account 33's report is refused; account 44's is taken.
        let accounts = Box<[Int64]>([])
        let starts = Box<[Int64]>([])
        StubProtocol.handler = { _ in
            let body = (try? JSONSerialization.jsonObject(with: Data((StubProtocol.lastBody ?? "").utf8))) as? [String: Any]
            let account = (body?["user_id"] as? NSNumber)?.int64Value ?? 0
            accounts.value.append(account)
            let downloads = body?["downloads"] as? [[String: Any]] ?? []
            starts.value += downloads.flatMap { ($0["plays"] as? [[String: Any]] ?? []).compactMap { ($0["started_at"] as? NSNumber)?.int64Value } }
            if account == 33 { return (503, try JSONSerialization.data(withJSONObject: ["status": "error", "code": "not_available"])) }
            return (200, try JSONSerialization.data(withJSONObject: ["status": "success", "downloads": [["result": "ok", "state": "active"]]]))
        }
        await downloads.report([a, b])
        XCTAssertEqual(accounts.value, [33, 44])
        XCTAssertEqual(starts.value, [1_795_000_900, 1_795_000_900]) // on Wolvy's clock
        XCTAssertEqual(downloads.store.get(a.videoId)?.plays.count, 1) // kept for the next report
        XCTAssertEqual(downloads.store.get(b.videoId)?.plays.count, 0) // reported
    }

    @MainActor
    func testTheListIsNewestFirst() {
        let downloads = WolvyDownloads.shared
        let ids = ["test-list-old", "test-list-new", "test-list-mid"]
        defer { for r in downloads.store.all() where ids.contains(r.videoId) { downloads.store.drop(r) } }
        for (i, created) in [1_000, 3_000, 2_000].enumerated() {
            downloads.store.put(offlineRecord(ids[i], downloadId: Int64(40 + i), meta: meta, createdAt: Int64(created)))
        }
        XCTAssertEqual(downloads.list().map(\.videoId).filter { ids.contains($0) }, ["test-list-new", "test-list-mid", "test-list-old"])
    }

    func testManyRemovesMakeOneReport() {
        var upkeep = Upkeep()
        // removeAll() of five downloads: the first remove starts a maintenance, the others join it.
        XCTAssertTrue(upkeep.request())
        for _ in 0 ..< 4 { XCTAssertFalse(upkeep.request()) }
        upkeep.begin()
        XCTAssertFalse(upkeep.end())
        XCTAssertEqual(upkeep.state, .idle)
        // Calls while one runs: one more after it, then none.
        XCTAssertTrue(upkeep.request())
        upkeep.begin()
        XCTAssertFalse(upkeep.request())
        XCTAssertFalse(upkeep.request())
        XCTAssertTrue(upkeep.end())
        upkeep.begin()
        XCTAssertFalse(upkeep.end())
        XCTAssertTrue(upkeep.request())
    }

    @MainActor
    func testCallsThatContinueADownloadWaitForTheSessionsTasks() {
        let gate = StartGate()
        var ran: [Int] = []
        gate.run { ran.append(1) }
        gate.run { ran.append(2) }
        XCTAssertTrue(ran.isEmpty)
        XCTAssertFalse(gate.isOpen)
        gate.open()
        XCTAssertEqual(ran, [1, 2])
        gate.run { ran.append(3) }
        gate.open()
        XCTAssertEqual(ran, [1, 2, 3])
    }

    @MainActor
    func testAnotherViewersTokenNeitherRestartsNorRenewsNorRevokes() async throws {
        let id = "test-other-viewer"
        try await withStore(id) { downloads in
            let before = downloads.source
            defer { downloads.source = before; downloads.clearTokenProviders() }
            downloads.source = stubbedSource()
            let sent = stub(404, ["status": "error", "code": "download_not_found"])
            let other = theirs
            downloads.tokenProvider = { _ in other }

            // A stopped download, continued with their token: nothing is sent.
            let stopped = record(id, downloadId: 6, done: false, kept: theirs)
            downloads.store.put(stopped)
            await downloads.restartNow(stopped, hint: theirs)
            XCTAssertTrue(sent.value.isEmpty)
            XCTAssertEqual(downloads.store.get(id)?.failure, "viewer_token_required")
            XCTAssertEqual(downloads.store.get(id)?.isActive, true)

            // Its licence renewed with their token: nothing is sent, nothing is deleted.
            downloads.store.put(record(id, downloadId: 7, done: false, kept: theirs))
            try touch(WolvyDownloads.keyFile(id))
            let renewal = await downloads.renew(id, hint: theirs, force: true)
            XCTAssertEqual(renewal, .noToken)
            XCTAssertTrue(sent.value.isEmpty)
            XCTAssertEqual(downloads.store.get(id)?.isActive, true)
            XCTAssertTrue(FileManager.default.fileExists(atPath: WolvyDownloads.keyFile(id).path))

            // With the viewer's own token, Wolvy's "not found" means gone: revoked.
            let gone = await downloads.renew(id, hint: mine, force: true)
            XCTAssertEqual(gone, .revoked)
            XCTAssertEqual(sent.value.count, 1)
            XCTAssertEqual(downloads.store.get(id)?.status, OfflineRecord.revoked)
            XCTAssertFalse(FileManager.default.fileExists(atPath: WolvyDownloads.keyFile(id).path))
        }
    }

    @MainActor
    func testARenewalNeverRefreshesToAnotherViewersToken() async {
        let id = "test-refresh-viewer"
        await withStore(id) { downloads in
            let before = downloads.source
            defer { downloads.source = before; downloads.clearTokenProviders() }
            downloads.source = stubbedSource()
            // Wolvy refuses the token: the fetcher asks the provider once for a fresh one.
            let sent = stub(200, ["status": "error", "code": "viewer_token_required"])
            let asked = Box(0)
            let other = theirs
            downloads.tokenProvider = { _ in asked.value += 1; return other }
            downloads.store.put(record(id, downloadId: 8, done: false, kept: mine))
            let renewal = await downloads.renew(id, hint: nil, force: true)
            XCTAssertEqual(renewal, .refused)
            XCTAssertEqual(asked.value, 1)
            XCTAssertEqual(sent.value.count, 1) // their token was not sent
            XCTAssertTrue(sent.value.first?.contains("purpose=renew&download_id=8") == true)
            XCTAssertEqual(downloads.store.get(id)?.isActive, true)
        }
    }
}

/// A value the tests' closures can change.
final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
