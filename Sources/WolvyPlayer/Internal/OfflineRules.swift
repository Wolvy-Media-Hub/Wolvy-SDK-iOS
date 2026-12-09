import Foundation

/// The rules of offline downloads that need no AVFoundation: which HLS variant to download, when
/// to renew, what the tokens say, and the signed play report. Pure functions, unit-tested; the
/// same rules as the Android SDK's `OfflineRules`.
///
/// The server answers the purposes `download` and `renew` of the app playback endpoint and takes
/// the play reports.
enum OfflineRules {
    /// The default ceiling of ``WolvyDownloads/download(_:maxHeight:)``.
    static let defaultMaxHeight = WolvyDownloads.defaultMaxHeight

    /// The server's Widevine key tier of a height, as the packager splits them (iOS records it
    /// only: the HLS copy has one FairPlay key for every quality). Nil outside 1...4320.
    static func tier(_ height: Int) -> String? {
        switch height {
        case 1...480: return "SD"
        case 481...1080: return "HD"
        case 1081...4320: return "UHD"
        default: return nil
        }
    }

    /// One variant of an HLS master playlist.
    struct Variant: Equatable {
        let bandwidth: Int
        let height: Int
        let uri: String
    }

    /// The video variants of a master playlist (`#EXT-X-STREAM-INF` and the address after it).
    /// I-frame playlists are left out.
    static func variants(_ master: String) -> [Variant] {
        let lines = master.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
        var out: [Variant] = []
        var i = 0
        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            i += 1
            guard line.hasPrefix("#EXT-X-STREAM-INF:") else { continue }
            let attributes = String(line.dropFirst("#EXT-X-STREAM-INF:".count))
            var uri: String?
            while i < lines.count {
                let next = lines[i].trimmingCharacters(in: .whitespaces)
                i += 1
                if next.isEmpty || next.hasPrefix("#") { continue }
                uri = next
                break
            }
            guard let uri else { break }
            let bandwidth = Int(attribute("BANDWIDTH", in: attributes) ?? "") ?? 0
            let height = attribute("RESOLUTION", in: attributes)
                .flatMap { $0.split(separator: "x").last.map(String.init) }
                .flatMap(Int.init) ?? 0
            out.append(Variant(bandwidth: bandwidth, height: height, uri: uri))
        }
        return out
    }

    /// The value of one attribute in an HLS attribute list (`A=1,B="x,y",C=2`), quotes removed.
    static func attribute(_ name: String, in list: String) -> String? {
        let pattern = "(?:^|,)\\s*" + NSRegularExpression.escapedPattern(for: name) + "=(\"[^\"]*\"|[^,]*)"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: list, range: NSRange(list.startIndex..., in: list)),
              let range = Range(match.range(at: 1), in: list) else { return nil }
        var value = String(list[range]).trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 { value = String(value.dropFirst().dropLast()) }
        return value
    }

    /// The tallest variant at or under `cap`; of two the same height, the higher bitrate.
    static func pick(_ variants: [Variant], cap: Int) -> Variant? {
        variants.filter { $0.height >= 1 && $0.height <= cap }
            .max { ($0.height, $0.bandwidth) < ($1.height, $1.bandwidth) }
    }

    /// The FairPlay key address in a playlist (`skd://…`), or nil.
    static func keyIdentifier(in playlist: String) -> String? {
        guard let range = playlist.range(of: "URI=\"skd://[^\"]+\"", options: .regularExpression) else { return nil }
        return String(playlist[range].dropFirst(5).dropLast())
    }

    /// Whether a licence is due for renewal: more than half of its life used.
    static func renewDue(licensedAt: Int64, seconds: Int64, now: Int64) -> Bool {
        let (used, overflow) = now.subtractingReportingOverflow(licensedAt)
        return seconds > 0 && (overflow || used >= seconds / 2)
    }

    /// When a licence of `seconds` fetched at `start` ends (Unix seconds); never overflows.
    static func end(from start: Int64, seconds: Int64) -> Int64 {
        let (sum, overflow) = start.addingReportingOverflow(max(0, seconds))
        return overflow ? .max : sum
    }

    /// The text a sync entry's signature covers, exactly as the server builds it:
    /// `<download_id>|<0 or 1>|<id>,<started_at>,<seconds>,<position>;…`, plays in the order sent.
    static func syncMessage(downloadId: Int64, deleted: Bool, plays: [OfflinePlay]) -> String {
        "\(downloadId)|\(deleted ? "1" : "0")|" + plays.map { "\($0.id),\($0.startedAt),\($0.seconds),\($0.position)" }.joined(separator: ";")
    }

    /// `plays` with their start moved by `offset` (Wolvy's clock minus the phone's): a phone whose
    /// clock is wrong records plays by it, and Wolvy skips a play whose start is far from its own time.
    static func onServerClock(_ plays: [OfflinePlay], offset: Int64) -> [OfflinePlay] {
        plays.map { p in
            let (moved, overflow) = p.startedAt.addingReportingOverflow(offset)
            return OfflinePlay(id: p.id, startedAt: overflow ? p.startedAt : max(0, moved), seconds: p.seconds,
                               position: p.position, open: p.open)
        }
    }

    /// HMAC-SHA256, hex, with the download's report key used as text, as the server does.
    static func signature(reportKey: String, message: String) -> String {
        AppSigning.hmacHex(key: reportKey, message: message)
    }

    /// At most this many plays per download and downloads per report (the server's limits).
    static let syncMaxPlays = 200
    static let syncMaxDownloads = 50
    /// A report's body stays under this many bytes (the server takes up to 256 KiB).
    static let syncMaxBytes = 240_000

    /// Whether an error says a stored FairPlay key has ended (`CoreMediaErrorDomain -42800`, as
    /// seen on an iPhone), anywhere in its chain.
    static func isExpiredKey(_ error: Error?) -> Bool {
        var current = error as NSError?
        var depth = 0
        while let e = current, depth < 8 {
            if e.domain == "CoreMediaErrorDomain", e.code == -42800 { return true }
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }

    /// Whether an error says the phone is out of space, anywhere in its chain.
    static func isStorageFull(_ error: Error?) -> Bool {
        var current = error as NSError?
        var depth = 0
        while let e = current, depth < 8 {
            if e.domain == NSCocoaErrorDomain, e.code == NSFileWriteOutOfSpaceError { return true }
            if e.domain == NSPOSIXErrorDomain, e.code == Int(ENOSPC) { return true }
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }
}

/// One play of a downloaded video, kept on the phone until it is reported. Times in Unix seconds.
struct OfflinePlay: Codable, Equatable {
    /// A UUID: the server stores it as `off_<id>`, so a report sent twice counts once.
    let id: String
    let startedAt: Int64
    /// Seconds watched, each second counted once (the web player's rule).
    var seconds: Int
    /// The last position, in whole seconds.
    var position: Int
    /// Still playing: not reported until it ends (the server keeps the first report of a play).
    var open: Bool

    enum CodingKeys: String, CodingKey {
        case id, seconds, position, open
        case startedAt = "started_at"
    }
}

/// What a token's payload says. Never a verification: only Wolvy's server checks signatures. Used
/// to avoid asking for what would be refused anyway.
enum TokenClaims {
    /// The payload of a viewer token (`payload.signature`) or a JWT (`header.payload.signature`).
    static func payload(_ token: String) -> [String: Any]? {
        let parts = token.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        let part: Substring
        switch parts.count {
        case 2: part = parts[0]
        case 3: part = parts[1]
        default: return nil
        }
        guard let data = Base64Lenient.decode(String(part)) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Whether a viewer token allows downloads, by Wolvy's rule for the claim `dl`: `true`, or a
    /// whole number of days from 1 to 30. Anything else is no right to download, and a renewal
    /// with such a token would revoke the download, so the SDK never sends one.
    static func allowsDownload(_ viewerToken: String) -> Bool {
        guard let dl = payload(viewerToken)?["dl"] else { return false }
        if let n = dl as? NSNumber {
            // JSON true arrives as an NSNumber too: tell a boolean from a number of days.
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
            let days = n.doubleValue
            return days.rounded(.towardZero) == days && (1 ... 30).contains(days)
        }
        return false
    }

    /// The viewer a token is for (claim `vid`), or nil.
    static func viewerId(_ token: String) -> String? {
        guard let vid = WolvyPlaybackData.string(payload(token)?["vid"]), !vid.isEmpty else { return nil }
        return vid
    }

    /// The token's `exp` (Unix seconds), or nil.
    static func expiresAt(_ token: String) -> Int64? {
        guard let exp = (payload(token)?["exp"] as? NSNumber)?.int64Value, exp > 0 else { return nil }
        return exp
    }
}
