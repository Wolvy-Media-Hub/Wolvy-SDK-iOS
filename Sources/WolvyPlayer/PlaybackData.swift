import Foundation

/// Everything the player needs to play one video, as the playback endpoint answers it.
/// A custom ``WolvyPlaybackSource`` builds it with ``fromJSON(_:apiBase:)`` from an answer of the same shape.
public struct WolvyPlaybackData: Sendable {
    public static let cdnDomain = "wolvy-cdn.net"
    public static let defaultApiBase = URL(string: "https://wolvy.net/api")!

    /// The playback session. In every media address (the path form) and sent back when asking again.
    public let sessionId: String?
    /// The licence token. Not readable outside the SDK, so it cannot end up in an app's logs.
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
    /// A proven app's key, for the licence signature. Not readable outside the SDK.
    var licenceKey: String?
    var clock: @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970) }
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

    /// The headers of one licence request: a proven app signs it, fresh each time (FairPlay may ask
    /// again later, for a renewal).
    func licenceHeaders() -> [String: String] {
        guard let licenceKey else { return [:] }
        let ts = clock()
        return [
            "X-Wolvy-Licence-Timestamp": String(ts),
            "X-Wolvy-Licence-Signature": AppSigning.licenceSignature(key: licenceKey, licenceToken: licenceToken, timestamp: ts),
        ]
    }

    /// The FairPlay licence address, with the licence token.
    var licenceUrl: URL {
        var c = URLComponents(url: apiBase.appendingPathComponent("process_videos/fairplay"), resolvingAgainstBaseURL: false)!
        c.percentEncodedQuery = "token=" + Self.encode(licenceToken)
        return c.url!
    }

    /// The FairPlay application certificate.
    var certificateUrl: URL { apiBase.appendingPathComponent("process_videos/fairplay.cer") }

    /// The HLS playlist of `video` on this media server, in the CDN's path form (as the Worker
    /// builds it for Safari): `/p/{cdn_token}/{exp}/{session}/{account}/{video}/hls/playlist.m3u8`.
    /// Every segment address inherits the token and the session id from it.
    func playlistUrl(_ video: WolvyVideo) -> URL {
        var prefix = ""
        if let cdnToken, !cdnToken.isEmpty {
            prefix = "/p/\(Self.encode(cdnToken))/\(cdnExpires.map(String.init) ?? "0")"
            if let sessionId, !sessionId.isEmpty { prefix += "/\(sessionId)" }
        }
        return URL(string: "https://\(serverId).\(Self.cdnDomain)\(prefix)/\(video.accountId)/\(Self.encode(video.videoId))/hls/playlist.m3u8")!
    }

    /// The WebVTT file of one caption language.
    public func captionUrl(_ video: WolvyVideo, language: String) -> URL {
        URL(string: "https://\(serverId).\(Self.cdnDomain)/\(video.accountId)/\(Self.encode(video.videoId))/captions/\(Self.encode(language)).vtt")!
    }

    /// Reads an answer of the playback endpoint (`app_render_video`). `apiBase` is where the
    /// licence proxy lives.
    ///
    /// - Throws: ``WolvyError`` when a required field is missing.
    public static func fromJSON(_ json: [String: Any], apiBase: URL = defaultApiBase) throws -> WolvyPlaybackData {
        guard let token = string(json["token"]), !token.isEmpty,
              let server = string(json["server_id"]), !server.isEmpty else {
            throw WolvyError(.failed, "The playback answer has no licence token or media server.", reason: "bad_answer")
        }
        let wm = json["watermark"] as? [String: Any]
        let captions: [WolvyCaptionTrack] = (json["captions"] as? [[String: Any]] ?? []).compactMap {
            guard let lang = string($0["language_code"]), !lang.isEmpty else { return nil }
            let label = string($0["label"]) ?? ""
            return WolvyCaptionTrack(language: lang, label: label.isEmpty ? lang : label)
        }
        let chapters = (json["chapters"] as? [[String: Any]] ?? []).map {
            WolvyChapter(start: double($0["start"]) ?? 0, end: double($0["end"]) ?? 0, title: string($0["title"]) ?? "")
        }.sorted { $0.start < $1.start }
        let moments = (json["moments"] as? [[String: Any]] ?? []).map {
            WolvyMoment(timestamp: double($0["timestamp"]) ?? 0, label: string($0["label"]) ?? "")
        }
        let color = string(json["player_color"]).flatMap {
            $0.range(of: "^#[0-9A-Fa-f]{6}$", options: .regularExpression) != nil ? $0 : nil
        }
        let ttl = Int(double(json["expires_in"]) ?? 300)
        var data = WolvyPlaybackData(
            sessionId: string(json["session_id"]).flatMap { $0.isEmpty ? nil : $0 },
            licenceToken: token,
            licenceTokenTtlSeconds: ttl > 0 ? ttl : 300,
            serverId: server,
            cdnToken: string(json["cdn_token"]).flatMap { $0.isEmpty ? nil : $0 },
            cdnExpires: double(json["cdn_exp"]).map { Int64($0) },
            poster: string(json["poster"]).flatMap { $0.isEmpty ? nil : URL(string: $0) },
            duration: double(json["duration"]).flatMap { $0 > 0 ? $0 : nil },
            captions: captions,
            chapters: chapters,
            moments: moments,
            playerColor: color,
            viewerId: string(json["viewer_id"]).flatMap { $0.isEmpty ? nil : $0 },
            watermark: WolvyWatermark(
                enabled: (wm?["enabled"] as? Bool) ?? ((wm?["enabled"] as? NSNumber)?.boolValue ?? false),
                mode: string(wm?["mode"]).flatMap { $0.isEmpty ? nil : $0 } ?? "moving",
                position: string(wm?["position"]).flatMap { $0.isEmpty ? nil : $0 } ?? "bottom-right",
                opacity: min(100, max(0, Int(double(wm?["opacity"]) ?? 40)))
            ),
            appOnly: (json["app_only_l3"] as? Bool) ?? ((json["app_only_l3"] as? NSNumber)?.boolValue ?? false),
            apiBase: apiBase,
            attested: (json["attested"] as? Bool) ?? ((json["attested"] as? NSNumber)?.boolValue ?? false)
        )
        data.title = string(json["title"]).flatMap { $0.isEmpty ? nil : $0 }
        if let offline = json["offline"] as? [String: Any] {
            guard let id = double(offline["download_id"]).map({ Int64($0) }), id > 0,
                  let reportKey = string(offline["report_key"]), !reportKey.isEmpty else {
                throw WolvyError(.failed, "The download answer has no download id or report key.", reason: "bad_answer")
            }
            let devices = offline["devices"] as? [String: Any]
            data.offline = OfflineGrant(
                downloadId: id,
                seconds: double(offline["seconds"]).map { Int64($0) } ?? 0,
                expiresAt: double(offline["expires_at"]).map { Int64($0) } ?? 0,
                tier: string(offline["tier"]).flatMap { $0.isEmpty ? nil : $0 },
                reportKey: reportKey,
                devicesLimit: Int(double(devices?["limit"]) ?? 0),
                devicesUsed: Int(double(devices?["used"]) ?? 0)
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

    static func double(_ value: Any?) -> Double? {
        switch value {
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s)
        default: return nil
        }
    }

    static func encode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}
