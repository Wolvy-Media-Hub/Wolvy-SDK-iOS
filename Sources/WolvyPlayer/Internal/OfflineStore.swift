import Foundation

/// One download on this phone, as the SDK keeps it between runs. The media itself is in the
/// system's download store (an `.movpkg` the asset download task made); this holds what Wolvy
/// answered and what is still to report.
struct OfflineRecord: Codable, Equatable {
    static let active = "active"
    static let revoked = "revoked"
    static let deleted = "deleted"

    let videoId: String
    let accountId: Int64
    /// The last viewer token that allowed downloads: used again for a renewal while it is valid.
    var viewerToken: String
    /// The download's id on Wolvy.
    let downloadId: Int64
    /// Signs this download's reports (`app_offline_sync`). Derived by the server, given only here.
    let reportKey: String
    /// The licence's life in seconds, and when it was fetched and ends (Unix seconds, by the
    /// phone's clock; FairPlay keeps its own count and has the last word).
    var seconds: Int64
    var licensedAt: Int64
    var expiresAt: Int64
    var tier: String?
    let height: Int
    /// The chosen variant's BANDWIDTH: a restarted download asks for the same one.
    let bandwidth: Int
    var title: String?
    /// The FairPlay key address (`skd://…`): a renewal asks for it without the playlist.
    let keyIdentifier: String
    let serverId: String
    /// The `.movpkg`, relative to the app's home folder (the absolute path changes with updates).
    var location: String?
    /// The media is complete.
    var done: Bool
    var bytes: Int64
    var paused: Bool
    /// Why the media download stopped (`network`, `storage_full`, …); calling download again restarts it.
    var failure: String?
    /// What the player shows offline: title, duration, poster, captions, chapters, watermark, colour (JSON).
    var meta: Data
    /// "active", "revoked" (by the account, or the right ended) or "deleted" (report pending).
    var status: String
    /// Why it was revoked: a server code like `download_revoked`.
    var reason: String?
    var plays: [OfflinePlay]
    /// Caption languages saved next to the media.
    var captionLanguages: [String]
    let createdAt: Int64
    /// The download task's `taskIdentifier` in the background session: its events find this
    /// record even before the session's tasks are adopted at launch.
    var taskId: Int? = nil

    var isActive: Bool { status == Self.active }

    /// A deleted record is kept apart (by its download id), so the same video can be downloaded
    /// again before its report has gone.
    var storeKey: String { status == Self.deleted ? "deleted:\(downloadId)" : videoId }
}

/// The records in one file written atomically, in the SDK's folder (Application Support, left
/// out of backups: the keys and media only play on this phone). Main thread only.
@MainActor
final class OfflineStore {
    private struct File: Codable {
        var version: Int
        var downloads: [OfflineRecord]
    }

    private let file: URL
    private var records: [OfflineRecord] = []

    init(dir: URL) {
        file = dir.appendingPathComponent("downloads.json")
        if let data = try? Data(contentsOf: file) {
            records = Self.decode(data)
        }
    }

    nonisolated static func encode(_ records: [OfflineRecord]) -> Data {
        (try? JSONEncoder().encode(File(version: 1, downloads: records))) ?? Data()
    }

    nonisolated static func decode(_ data: Data) -> [OfflineRecord] {
        (try? JSONDecoder().decode(File.self, from: data))?.downloads ?? []
    }

    /// The download of `videoId` (active or revoked), not a deleted one.
    func get(_ videoId: String) -> OfflineRecord? { records.first { $0.storeKey == videoId } }

    /// Every record, deleted ones waiting to be reported included.
    func all() -> [OfflineRecord] { records }

    /// Active and revoked downloads: what the app lists.
    func downloads() -> [OfflineRecord] { records.filter { $0.status != OfflineRecord.deleted } }

    func put(_ record: OfflineRecord) {
        records.removeAll { $0.storeKey == record.storeKey }
        records.append(record)
        save()
    }

    /// Takes `record` off the list for good (reported, or nothing left to report).
    func drop(_ record: OfflineRecord) {
        let before = records.count
        records.removeAll { $0.storeKey == record.storeKey && $0.downloadId == record.downloadId }
        if records.count != before { save() }
    }

    /// The download of `videoId` becomes a deleted record waiting for its report.
    @discardableResult
    func markDeleted(_ videoId: String) -> OfflineRecord? {
        guard let i = records.firstIndex(where: { $0.storeKey == videoId }) else { return nil }
        var r = records.remove(at: i)
        r.status = OfflineRecord.deleted
        for j in r.plays.indices { r.plays[j].open = false }
        records.removeAll { $0.storeKey == r.storeKey }
        records.append(r)
        save()
        return r
    }

    /// Closes every play still open. At start, a play left open belongs to a run that ended (the
    /// app was closed, or iOS ended it, while a downloaded video played): it is over, and can be
    /// reported with what was saved of it.
    func closeOpenPlays() {
        var changed = false
        for i in records.indices where records[i].plays.contains(where: \.open) {
            for j in records[i].plays.indices { records[i].plays[j].open = false }
            changed = true
        }
        if changed { save() }
    }

    /// Changes the record of `record`'s video and download in place and saves. Returns the
    /// changed record, or nil when it is no longer kept (removed, or replaced by a new download).
    @discardableResult
    func update(_ record: OfflineRecord, _ change: (inout OfflineRecord) -> Void) -> OfflineRecord? {
        guard let i = records.firstIndex(where: { $0.storeKey == record.storeKey && $0.downloadId == record.downloadId }) else { return nil }
        change(&records[i])
        save()
        return records[i]
    }

    func save() {
        do {
            try Self.encode(records).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            NSLog("[WolvyPlayer] offline downloads: the list could not be written (%@)", Scrub.summary(error))
        }
    }
}
