import Foundation

/// Everything the player needs to play one video, as the playback endpoint answers it.
/// A custom ``WolvyPlaybackSource`` builds it with ``fromJSON(_:apiBase:)`` from an answer of the same shape.
public struct WolvyPlaybackData: Sendable {
    public static let cdnDomain = "wolvy-cdn.net"
    public static let defaultApiBase = URL(string: "https://wolvy.net/api")!

    /// The playback session. In every media address (the path form) and sent back when asking again.
    public let sessionId: String?
    /// The licence token. Internal, and left out of `description`, `debugDescription` and the
    /// mirror (`print`, `dump`, `po`), like every token below. A debugger that reads memory
    /// directly still sees it.
    var licenceToken: String
    public let licenceTokenTtlSeconds: Int
    /// The media server, e.g. "25001".
    public let serverId: String
    let cdnToken: String?
    let cdnExpires: Int64?
    public let poster: URL?
    public let duration: Double?
    public internal(set) var captions: [WolvyCaptionTrack]
    public let chapters: [WolvyChapter]
    public let moments: [WolvyMoment]
    /// The account's player colour, "#RRGGBB", or nil.
    public let playerColor: String?
    /// The verified viewer id from the token, for the watermark.
    public let viewerId: String?
    public let watermark: WolvyWatermark
    /// App-Only is on for the account (iPhones always have hardware DRM, so it does not block them).
    public let appOnly: Bool
    let apiBase: URL
    /// The app proved itself to Wolvy (app protection): it is treated like Wolvy Player, and its
    /// licence requests are signed.
    public internal(set) var attested: Bool = false
    /// A proven app's request signer (its device key and app key id), for the licence requests.
    var signer: RequestSigner?
    /// The video's title (a download's answer has it).
    public internal(set) var title: String?
    /// A download or a renewal that Wolvy granted (`purpose` download or renew).
    var offline: OfflineGrant?
    /// What a download keeps to play offline (title, look, captions…; no tokens), as JSON.
    var meta: Data?

    /// What Wolvy granted for one download.
    struct OfflineGrant: Sendable, Equatable {
        let downloadId: Int64
        /// The licence's life, and its end (Unix seconds).
        let seconds: Int64
        let expiresAt: Int64
        let tier: String?
        /// Signs this download's reports (`app_offline_sync`).
        let reportKey: String
        let devicesLimit: Int
        let devicesUsed: Int
    }

    /// The fields a download keeps to play offline: the look and the content, never a token.
    static let metaFields = ["title", "poster", "server_id", "duration", "captions", "chapters", "moments",
                             "player_color", "viewer_id", "watermark", "app_only_l3", "attested"]

    /// The data a downloaded copy plays with: the kept look and content, no tokens, no session.
    static func local(meta: Data) -> WolvyPlaybackData? {
        guard var json = (try? JSONSerialization.jsonObject(with: meta)) as? [String: Any],
              let server = string(json["server_id"]), !server.isEmpty else { return nil }
        json["token"] = "-"
        guard var data = try? fromJSON(json) else { return nil }
        data.licenceToken = ""
        return data
    }

    /// The headers of one licence request whose body is `spc`: a proven app signs it with its
    /// device key, with a new nonce each time (FairPlay asks again for a retry or a renewal).
    /// No signature can be made: no headers, and Wolvy refuses the licence of a proven app.
    func licenceHeaders(body spc: Data) -> [String: String] {
        guard let signer else { return [:] }
        do {
            return try signer.headers(.licence, body: spc, licenceToken: licenceToken)
        } catch {
            NSLog("[WolvyPlayer] the licence request could not be signed (%@)", Scrub.summary(error))
            return [:]
        }
    }

    /// The FairPlay licence address, with the licence token.
    var licenceUrl: URL {
        get throws {
            guard var c = URLComponents(url: apiBase.appendingPathComponent("process_videos/fairplay"), resolvingAgainstBaseURL: false) else {
                throw Self.badAddress
            }
            c.percentEncodedQuery = "token=" + Self.encode(licenceToken)
            guard let url = c.url else { throw Self.badAddress }
            return url
        }
    }

    static let badAddress = WolvyError(.playbackError, "The playback answer gives no usable address.", reason: "bad_answer")

    /// The FairPlay application certificate.
    var certificateUrl: URL { apiBase.appendingPathComponent("process_videos/fairplay.cer") }

    /// The HLS playlist of `video` on this media server, in the CDN's path form (as the Worker
    /// builds it for Safari): `/p/{cdn_token}/{exp}/{session}/{account}/{video}/hls/playlist.m3u8`.
    /// Every segment address inherits the token and the session id from it.
    func playlistUrl(_ video: WolvyVideo) throws -> URL {
        var prefix = ""
        if let cdnToken, !cdnToken.isEmpty {
            prefix = "/p/\(Self.encode(cdnToken))/\(cdnExpires.map(String.init) ?? "0")"
            if let sessionId, !sessionId.isEmpty { prefix += "/\(Self.encode(sessionId))" }
        }
        guard Self.validServerId(serverId),
              let url = URL(string: "https://\(serverId).\(Self.cdnDomain)\(prefix)/\(video.accountId)/\(Self.encode(video.videoId))/hls/playlist.m3u8") else {
            throw Self.badAddress
        }
        return url
    }

    /// The WebVTT file of one caption language, or nil when no address can be made.
    public func captionUrl(_ video: WolvyVideo, language: String) -> URL? {
        guard Self.validServerId(serverId) else { return nil }
        return URL(string: "https://\(serverId).\(Self.cdnDomain)/\(video.accountId)/\(Self.encode(video.videoId))/captions/\(Self.encode(language)).vtt")
    }

    /// A media server name: 1 to 63 letters, digits or `-` (one DNS label).
    static func validServerId(_ s: String) -> Bool {
        (1...63).contains(s.utf8.count) && s.utf8.allSatisfy { c in
            (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x2D
        }
    }

    /// Reads an answer of the playback endpoint (`app_render_video`). `apiBase` is where the
    /// licence proxy lives.
    ///
    /// - Throws: ``WolvyError`` when a required field is missing, or the media server is not one
    ///   DNS label (1 to 63 letters, digits or `-`: `playback_error`, `bad_answer`).
    public static func fromJSON(_ json: [String: Any], apiBase: URL = defaultApiBase) throws -> WolvyPlaybackData {
        guard let token = string(json["token"]), !token.isEmpty,
              let server = string(json["server_id"]), !server.isEmpty else {
            throw WolvyError(.failed, "The playback answer has no licence token or media server.", reason: "bad_answer")
        }
        guard validServerId(server) else {
            throw WolvyError(.playbackError, "The playback answer names an invalid media server.", reason: "bad_answer")
        }
        let wm = json["watermark"] as? [String: Any]
        let captions: [WolvyCaptionTrack] = (json["captions"] as? [[String: Any]] ?? []).compactMap {
            guard let lang = string($0["language_code"]), !lang.isEmpty else { return nil }
            let label = string($0["label"]) ?? ""
            return WolvyCaptionTrack(language: lang, label: label.isEmpty ? lang : label)
        }
        let chapters = (json["chapters"] as? [[String: Any]] ?? []).map {
            WolvyChapter(start: seconds($0["start"]) ?? 0, end: seconds($0["end"]) ?? 0, title: string($0["title"]) ?? "")
        }.sorted { $0.start < $1.start }
        let moments = (json["moments"] as? [[String: Any]] ?? []).map {
            WolvyMoment(timestamp: seconds($0["timestamp"]) ?? 0, label: string($0["label"]) ?? "")
        }
        let color = string(json["player_color"]).flatMap {
            $0.range(of: "^#[0-9A-Fa-f]{6}$", options: .regularExpression) != nil ? $0 : nil
        }
        let ttl = int(json["expires_in"]) ?? 300
        var data = WolvyPlaybackData(
            sessionId: string(json["session_id"]).flatMap { $0.isEmpty ? nil : $0 },
            licenceToken: token,
            licenceTokenTtlSeconds: ttl > 0 ? ttl : 300,
            serverId: server,
            cdnToken: string(json["cdn_token"]).flatMap { $0.isEmpty ? nil : $0 },
            cdnExpires: int64(json["cdn_exp"]),
            poster: string(json["poster"]).flatMap { $0.isEmpty ? nil : URL(string: $0) },
            duration: seconds(json["duration"]).flatMap { $0 > 0 ? $0 : nil },
            captions: captions,
            chapters: chapters,
            moments: moments,
            playerColor: color,
            viewerId: string(json["viewer_id"]).flatMap { $0.isEmpty ? nil : $0 },
            watermark: WolvyWatermark(
                enabled: (wm?["enabled"] as? Bool) ?? ((wm?["enabled"] as? NSNumber)?.boolValue ?? false),
                mode: string(wm?["mode"]).flatMap { $0.isEmpty ? nil : $0 } ?? "moving",
                position: string(wm?["position"]).flatMap { $0.isEmpty ? nil : $0 } ?? "bottom-right",
                opacity: Int(min(100, max(0, double(wm?["opacity"]) ?? 40)))
            ),
            appOnly: (json["app_only_l3"] as? Bool) ?? ((json["app_only_l3"] as? NSNumber)?.boolValue ?? false),
            apiBase: apiBase,
            attested: (json["attested"] as? Bool) ?? ((json["attested"] as? NSNumber)?.boolValue ?? false)
        )
        data.title = string(json["title"]).flatMap { $0.isEmpty ? nil : $0 }
        if let offline = json["offline"] as? [String: Any] {
            guard let id = int64(offline["download_id"]), id > 0,
                  let reportKey = string(offline["report_key"]), !reportKey.isEmpty else {
                throw WolvyError(.failed, "The download answer has no download id or report key.", reason: "bad_answer")
            }
            let devices = offline["devices"] as? [String: Any]
            data.offline = OfflineGrant(
                downloadId: id,
                seconds: max(0, int64(offline["seconds"]) ?? 0),
                expiresAt: max(0, int64(offline["expires_at"]) ?? 0),
                tier: string(offline["tier"]).flatMap { $0.isEmpty ? nil : $0 },
                reportKey: reportKey,
                devicesLimit: max(0, int(devices?["limit"]) ?? 0),
                devicesUsed: max(0, int(devices?["used"]) ?? 0)
            )
            let kept = json.filter { metaFields.contains($0.key) && !($0.value is NSNull) }
            data.meta = try? JSONSerialization.data(withJSONObject: kept)
        }
        return data
    }

    static func string(_ value: Any?) -> String? {
        switch value {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }

    /// A finite number, from a JSON number or a numeric string. NaN and the infinities (and the
    /// strings "nan", "inf"…) are nil.
    static func double(_ value: Any?) -> Double? {
        let d: Double?
        switch value {
        case let n as NSNumber: d = n.doubleValue
        case let s as String: d = Double(s.trimmingCharacters(in: .whitespaces))
        default: d = nil
        }
        guard let d, d.isFinite else { return nil }
        return d
    }

    /// A time in the video, in seconds: finite, 0 to ``maxSeconds`` (anything longer is not a video).
    static func seconds(_ value: Any?) -> Double? {
        double(value).flatMap { (0 ... maxSeconds).contains($0) ? $0 : nil }
    }

    static let maxSeconds: Double = 1_000_000_000

    /// A whole number (the fraction dropped), or nil when it is not finite or does not fit.
    static func int64(_ value: Any?) -> Int64? {
        double(value).flatMap { Int64(exactly: $0.rounded(.towardZero)) }
    }

    static func int(_ value: Any?) -> Int? {
        double(value).flatMap { Int(exactly: $0.rounded(.towardZero)) }
    }

    static func encode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}

/// Printing, dumping or `po` shows the playback data without a token (licence, CDN, the app key
/// id, a download's report key).
extension WolvyPlaybackData: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "WolvyPlaybackData(serverId: \(serverId), attested: \(attested)\(title.map { ", title: \($0)" } ?? ""))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: [
            "sessionId": sessionId as Any,
            "licenceTokenTtlSeconds": licenceTokenTtlSeconds,
            "serverId": serverId,
            "poster": poster as Any,
            "duration": duration as Any,
            "captions": captions,
            "chapters": chapters,
            "moments": moments,
            "playerColor": playerColor as Any,
            "viewerId": viewerId as Any,
            "watermark": watermark,
            "appOnly": appOnly,
            "attested": attested,
            "title": title as Any,
        ], displayStyle: .struct)
    }
}
