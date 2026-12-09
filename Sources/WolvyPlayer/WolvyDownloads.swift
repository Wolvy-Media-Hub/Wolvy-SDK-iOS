import AVFoundation
import Network
import UIKit

/// Offline downloads: a viewer downloads a video in your app and watches it without a connection
/// until its licence ends. The video stays encrypted (FairPlay) on the phone and plays only there.
///
/// ```swift
/// let downloads = WolvyDownloads.shared
/// downloads.tokenProvider = { video in try await myServer.viewerToken(video.videoId, download: true) }
/// downloads.addListener(self)          // a WolvyDownloadListener
/// try downloads.download(try WolvyVideo(videoId: id, accountId: account, viewerToken: tokenWithAllowDownload))
/// // Later, online or not: the downloaded copy plays.
/// try player.load(video)
/// ```
///
/// Wolvy decides who may download, never the app: the account turns offline on (Multi-DRM
/// plans), the viewer token carries `allow_download`, only a proven app downloads (app
/// protection: its Secure Enclave key signs every download request and names the device), and
/// each viewer has a device limit. One quality is downloaded: the tallest at or
/// under `maxHeight` (720 by default), with its audio and captions. The licence is fetched first,
/// so a refused download uses no bandwidth.
///
/// The licence counts from the download (or the last renewal), played or not. While the phone is
/// online, the SDK renews it by itself, with a token that allows downloads and is for the
/// download's viewer: the one the video is played with, the one kept with the download while it
/// lasts, or ``tokenProvider``'s. Revocations reach the phone the next time it is online, and the
/// files are deleted.
///
/// A downloaded copy plays only for the viewer it was downloaded for (the `vid` of the token
/// ``WolvyPlayer/load(_:autoplay:preferDownload:)`` gets); another viewer's token streams. Call
/// ``removeAll()`` when a viewer signs out, so nothing of theirs stays on the phone.
///
/// Downloads go on in the background (a background `URLSession`). To hear when they finish while
/// your app is not running, pass the system's call on from your app delegate:
///
/// ```swift
/// func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
///                  completionHandler: @escaping () -> Void) {
///     if WolvyDownloads.shared.handleEventsForBackgroundURLSession(identifier, completionHandler: completionHandler) { return }
///     completionHandler()
/// }
/// ```
///
/// Main thread only. FairPlay downloads need a real iPhone or iPad (not the simulator).
@MainActor
public final class WolvyDownloads: NSObject {
    /// The app's downloads.
    public static let shared = WolvyDownloads()

    nonisolated static let sessionIdentifier = "net.wolvy.player.downloads"
    /// The random install id of earlier builds, replaced by the device key's id: removed at start.
    private static let oldInstallIdKey = "net.wolvy.player.offline.device"
    private static let maintenanceGap: TimeInterval = 60
    private static let maxKeptPlays = 500
    /// Server codes that mean the download is gone for good.
    private static let gone: Set<String> = ["download_revoked", "download_not_found", "video_not_found"]

    /// The SDK's folder, in Application Support, left out of backups.
    nonisolated static let dir: URL = {
        var url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WolvyOffline", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }()

    /// True once this app has downloaded something: playback then looks for a downloaded copy.
    nonisolated static var used: Bool {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent("downloads.json").path)
    }

    /// Asked for a viewer token that allows downloads (`allow_download`) when a renewal needs one
    /// and the token kept with the download has expired. Sign it on your server. A provider given
    /// with a download's video (`WolvyVideo.tokenProvider`) comes first for that video. A token for
    /// another viewer than the download's is not used. ``clearTokenProviders()`` removes them all.
    public var tokenProvider: WolvyViewerTokenProvider?

    var source = WolvyAppRenderVideoSource()
    let store: OfflineStore
    private var downloadSession: AVAssetDownloadURLSession!
    private var tasks: [String: AVAssetDownloadTask] = [:]
    private var preparing = Preparations()
    /// The providers given with each download's video (the video's own comes before ``tokenProvider``).
    private(set) var providers: [String: WolvyViewerTokenProvider] = [:]
    /// Counts ``clearTokenProviders()``: a request that began before a clear calls no provider after it.
    private var providerGeneration = 0
    private var progress: [String: Double] = [:]
    /// Bytes received so far by each running download (saved to the record when it completes).
    private var liveBytes: [String: Int64] = [:]
    private var lastEmitted: [String: (Double, Int64)] = [:]
    private var progressTimer: Timer?
    private var renewals: [String: Task<Renewal, Never>] = [:]
    /// The restarts under way: the download id each video's restart is for. A second restart of
    /// the same download while one runs (Retry tapped twice) would start a second task.
    private var restarting: [String: Int64] = [:]
    /// Opens once the background session's tasks from earlier runs are adopted. Calls that continue
    /// a download wait for it: before, a task still running would not be found and a second started.
    let started = StartGate()
    private var listeners: [WeakDownloadListener] = []
    private let monitor = NWPathMonitor()
    /// Tests set it; nil reads the network.
    var networkOverride: Bool?
    private var wasOnline = false
    private var lastMaintenance = -TimeInterval.infinity
    private var upkeep = Upkeep()
    private var backgroundCompletion: (() -> Void)?
    private let userAgent: String

    private override init() {
        store = OfflineStore(dir: Self.dir)
        // The device the viewer's downloads count on is the device key's (`X-Wolvy-Device`,
        // derived from the key that signs each request); the old random id is not used any more.
        UserDefaults.standard.removeObject(forKey: Self.oldInstallIdKey)
        userAgent = "wolvy-ios/\(WolvyPlayer.sdkVersion) (iOS \(UIDevice.current.systemVersion); \(Bundle.main.bundleIdentifier ?? "app"))"
        super.init()
        // A play still open belongs to a run that ended: it is over, and goes with the next report.
        store.closeOpenPlays()
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.sessionSendsLaunchEvents = true
        downloadSession = AVAssetDownloadURLSession(configuration: config, assetDownloadDelegate: self, delegateQueue: .main)
        downloadSession.getAllTasks { [weak self] found in
            let assetTasks = found.compactMap { $0 as? AVAssetDownloadTask }
            Task { @MainActor in self?.adopt(assetTasks) }
        }
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in self?.onNetwork(online) }
        }
        monitor.start(queue: DispatchQueue(label: "net.wolvy.player.offline.network"))
    }

    // MARK: - The app's calls

    /// The Flutter and React Native wrappers send their own `X-Wolvy-SDK`.
    public func setSdkHeader(_ sdk: String) {
        source = WolvyAppRenderVideoSource(sdk: sdk)
    }

    /// The quality ``download(_:maxHeight:)`` takes when none is named: 720p balances the phone's
    /// storage and the account's bandwidth, and uses the same key and licence as 1080p.
    public nonisolated static let defaultMaxHeight = 720

    /// Downloads `video`: the tallest quality at or under `maxHeight`, its audio and captions.
    /// Calling it again for the same viewer continues a stopped download, starts a failed one over,
    /// or renews a due licence. A download of the video for another viewer (the `vid` of the token)
    /// or account is deleted first and reported to Wolvy, then the video is downloaded anew.
    /// Progress and refusals come as events.
    ///
    /// - Parameter video: its viewer token must allow downloads (`allow_download`). Its
    ///   `tokenProvider`, if any, is kept for this download's renewals.
    /// - Throws: ``WolvyError`` (`invalid_argument`) for a `maxHeight` outside 144...4320, and
    ///   (`download_not_supported`) in the simulator, where FairPlay doesn't run.
    public func download(_ video: WolvyVideo, maxHeight: Int = WolvyDownloads.defaultMaxHeight) throws {
        guard (144...4320).contains(maxHeight) else {
            throw WolvyError(.invalidArgument, "maxHeight must be from 144 to 4320.")
        }
        #if targetEnvironment(simulator)
        throw WolvyError(.playbackError, "Downloads need a real iPhone or iPad: FairPlay doesn't run in the simulator.",
                         reason: "download_not_supported")
        #else
        let id = video.videoId
        keepProvider(video)
        guard preparing[id] == nil else { return }
        if let r = store.get(id) {
            if Self.continues(r, with: video) {
                guard started.isOpen else {
                    started.run { [weak self] in try? self?.download(video, maxHeight: maxHeight) }
                    return
                }
                continueDownload(r, video)
                return
            }
            // Revoked, or another account's or viewer's: it goes before a new one. Wolvy finds a
            // download only with its own viewer's token, so this one could neither continue nor renew it.
            discard(r)
        }
        let queued = WolvyDownload(videoId: id, accountId: video.accountId, title: nil, state: .queued, percent: 0,
                                   bytes: 0, height: nil, expiresAt: nil, error: nil)
        let mark = preparing.begin(queued)
        emitState(queued)
        Task { await prepare(video, maxHeight: maxHeight, mark: mark) }
        #endif
    }

    /// Whether ``download(_:maxHeight:)`` of `video` continues `r`: it is active, of the same account,
    /// and `video`'s token is for its viewer. Anything else is replaced.
    nonisolated static func continues(_ r: OfflineRecord, with video: WolvyVideo) -> Bool {
        r.isActive && r.accountId == video.accountId && sameViewer(r, video)
    }

    /// Pauses a download in progress.
    public func pause(_ videoId: String) {
        guard let r = store.get(videoId), r.isActive, !r.done else { return }
        tasks[videoId]?.suspend()
        if let r = store.update(r, { $0.paused = true }) { emitState(snapshot(r)) }
    }

    /// Resumes a paused download (or restarts a failed one).
    public func resume(_ videoId: String) {
        guard started.isOpen else {
            started.run { [weak self] in self?.resume(videoId) }
            return
        }
        guard let r = store.get(videoId), r.isActive, !r.done else { return }
        guard let updated = store.update(r, { $0.paused = false; $0.failure = nil }) else { return }
        if let task = tasks[videoId] {
            task.resume()
            emitState(snapshot(updated))
        } else {
            restart(updated, hint: nil)
        }
    }

    /// Keeps the provider given with a download's video, for its renewals.
    func keepProvider(_ video: WolvyVideo) {
        if let provider = video.tokenProvider { providers[video.videoId] = provider }
    }

    /// Deletes the download: the files, the key, and tells Wolvy (now or when next online), which
    /// frees the viewer's device. The provider given with its video goes too.
    public func remove(_ videoId: String) {
        providers[videoId] = nil
        if preparing.cancel(videoId) != nil {
            // prepare() sees it lost its mark and undoes what it made.
            emitRemoved(videoId)
            return
        }
        guard let r = store.get(videoId) else { return }
        discard(r)
        emitRemoved(videoId)
    }

    /// Takes `r` off the phone: its task, media, key and captions. An active one becomes a deletion
    /// to report (now, or when next online), which frees its viewer's device on Wolvy.
    private func discard(_ r: OfflineRecord) {
        tasks.removeValue(forKey: r.videoId)?.cancel()
        progress[r.videoId] = nil
        liveBytes[r.videoId] = nil
        lastEmitted[r.videoId] = nil
        deleteFiles(r)
        if r.isActive {
            store.markDeleted(r.videoId)
            maintain(force: true)
        } else {
            store.drop(r)
        }
    }

    /// Deletes every download, and the providers given with their videos (``tokenProvider``
    /// stays). Call it when the viewer signs out: a downloaded copy plays only for the viewer it
    /// was downloaded for, but its files would stay on the phone.
    public func removeAll() {
        for id in preparing.videoIds { remove(id) }
        for r in store.downloads() { remove(r.videoId) }
        providers.removeAll()
    }

    /// Removes every token provider: the ones given with downloads' videos and ``tokenProvider``.
    /// Call it when the code that registered the providers goes away (a JavaScript reload in
    /// React Native, a Flutter engine that detaches), so the SDK never calls into it; register
    /// new ones afterwards. Downloads stay; renewals use the token kept with each download until
    /// a provider is set again. A request already under way calls no provider after this either.
    public func clearTokenProviders() {
        providers.removeAll()
        tokenProvider = nil
        providerGeneration &+= 1
    }

    /// Every download on the phone, newest first (those being prepared before the others).
    public func list() -> [WolvyDownload] {
        let kept = store.downloads().filter { preparing[$0.videoId] == nil }.sorted { $0.createdAt > $1.createdAt }
        return preparing.downloads + kept.map(snapshot)
    }

    /// One download, or nil.
    public func get(_ videoId: String) -> WolvyDownload? {
        preparing[videoId] ?? store.get(videoId).map(snapshot)
    }

    /// Sends the ended plays of downloaded videos to Wolvy, learns of revoked downloads (and deletes
    /// them), and renews licences that are due. The SDK does this by itself at start, when the
    /// network comes back and when a play of a downloaded video ends; call it when the app comes to
    /// the front if you like.
    public func sync() {
        maintain(force: true)
    }

    public func addListener(_ listener: WolvyDownloadListener) {
        listeners.removeAll { $0.value == nil || $0.value === listener }
        listeners.append(WeakDownloadListener(listener))
    }

    public func removeListener(_ listener: WolvyDownloadListener) {
        listeners.removeAll { $0.value == nil || $0.value === listener }
    }

    /// Pass on `application(_:handleEventsForBackgroundURLSession:completionHandler:)`. Returns
    /// false when the session is not the SDK's (call the handler yourself then).
    public func handleEventsForBackgroundURLSession(_ identifier: String, completionHandler: @escaping () -> Void) -> Bool {
        guard identifier == Self.sessionIdentifier else { return false }
        backgroundCompletion = completionHandler
        return true
    }

    // MARK: - A new download

    private struct Asked {
        let video: WolvyVideo
        let data: WolvyPlaybackData
        let grant: WolvyPlaybackData.OfflineGrant
    }

    /// `app_render_video` with a purpose, refreshing the viewer token as streaming does. For an
    /// existing download, `viewerId` is its viewer: Wolvy finds the download only with that viewer's
    /// token (another's gets "not found"), so no other is sent.
    private func ask(_ video: WolvyVideo, _ ask: WolvyAppRenderVideoSource.OfflineAsk, viewerId: String? = nil) async throws -> Asked {
        if let viewerId, !Self.tokenFits(video.viewerToken, viewerId: viewerId) { throw Self.viewerTokenNeeded }
        let v = try WolvyVideo(videoId: video.videoId, accountId: video.accountId, viewerToken: video.viewerToken,
                               tokenProvider: downloadProvider(for: video, viewerId: viewerId))
        let fetcher = PlaybackFetcher(source: OfflineAskSource(base: source, ask: ask))
        let (used, data) = try await fetcher.fetch(v, sessionId: nil, now: Self.now())
        // The token that worked is kept with the download: only its viewer's.
        if let viewerId, !Self.tokenFits(used.viewerToken, viewerId: viewerId) { throw Self.viewerTokenNeeded }
        guard let grant = data.offline else {
            throw WolvyError(.failed, "Wolvy's answer has no download.", reason: "bad_answer")
        }
        return Asked(video: used, data: data, grant: grant)
    }

    private static let viewerTokenNeeded = WolvyError(.playbackError, "A viewer token that allows downloads is needed.",
                                                      reason: "viewer_token_required")

    /// The provider a download's request refreshes its token with: the video's own, the one given
    /// with the download, or ``tokenProvider``. A token it gives is used only if it allows downloads
    /// (a renewal with one that doesn't would make Wolvy revoke the download) and, for an existing
    /// download, is its viewer's (`viewerId`). After ``clearTokenProviders()`` it calls nothing.
    func downloadProvider(for video: WolvyVideo, viewerId: String?) -> WolvyViewerTokenProvider? {
        guard let p = video.tokenProvider ?? providers[video.videoId] ?? tokenProvider else { return nil }
        let generation = providerGeneration
        return { @MainActor v in
            // Checked and called on the main thread with nothing in between: a clear comes before or after.
            guard self.providerGeneration == generation else { return nil }
            guard let t = try await p(v), Self.tokenFits(t, viewerId: viewerId) else { return nil }
            return t
        }
    }

    /// Whether `token` may be sent for a download: it allows downloads and, when `viewerId` is
    /// given (an existing download), it is that viewer's (`vid`).
    nonisolated static func tokenFits(_ token: String, viewerId: String?) -> Bool {
        guard TokenClaims.allowsDownload(token) else { return false }
        guard let viewerId else { return true }
        return TokenClaims.viewerId(token) == viewerId
    }

    /// `mark` is this prepare's: it may write the video's key and captions, keep its record and
    /// start its task only while it still holds the video's entry (a remove and a new download of
    /// the same video meanwhile give the entry to another prepare).
    private func prepare(_ video: WolvyVideo, maxHeight: Int, mark: UUID) async {
        let id = video.videoId
        var granted: Asked?
        do {
            let asked = try await ask(video, .init(purpose: "download", height: nil, downloadId: nil))
            granted = asked
            let playlist = try asked.data.playlistUrl(asked.video)
            let master = try await text(playlist)
            guard let variant = OfflineRules.pick(OfflineRules.variants(master), cap: maxHeight) else {
                throw WolvyError(.playbackError, "This video has no quality that can be downloaded at this size.", reason: "download_not_supported")
            }
            let identifier = try await keyIdentifier(master: master, masterUrl: playlist, variant: variant)

            // The licence first: a refused download uses no bandwidth.
            let key = try await fetchKey(identifier: identifier, data: asked.data)
            let captions = await fetchCaptions(asked.video, asked.data)

            // Nothing waits from here to the task's start, so no other call comes in between. The key's
            // and captions' places are the video's: only the prepare that holds the video writes them.
            guard preparing.owns(id, mark) else {
                // remove() was called while it was being prepared (and maybe a new download of the
                // video began): leave the video's files alone, and tell Wolvy the download it opened is gone.
                store.put(failedRow(video, asked))
                maintain(force: true)
                return
            }
            try write(key, to: Self.keyFile(id))
            let saved = writeCaptions(id, captions)
            let t = Self.now()
            let record = OfflineRecord(
                videoId: id, accountId: video.accountId, viewerToken: asked.video.viewerToken,
                downloadId: asked.grant.downloadId, reportKey: asked.grant.reportKey,
                seconds: asked.grant.seconds, licensedAt: t, expiresAt: OfflineRules.end(from: t, seconds: asked.grant.seconds),
                tier: OfflineRules.tier(variant.height), height: variant.height, bandwidth: variant.bandwidth,
                title: asked.data.title, keyIdentifier: identifier, serverId: asked.data.serverId,
                location: nil, done: false, bytes: 0, paused: false, failure: nil,
                meta: asked.data.meta ?? Data("{}".utf8), status: OfflineRecord.active, reason: nil,
                plays: [], captionLanguages: saved, createdAt: t
            )
            store.put(record)
            _ = preparing.end(id, mark)
            startTask(record, playlist: playlist)
        } catch {
            let failure = toError(error)
            NSLog("[WolvyPlayer] download %@: %@", id, failure.description)
            // Wolvy counts the download it opened against the viewer's devices: tell it the download is gone.
            if let a = granted {
                store.put(failedRow(video, a))
                maintain(force: true)
            }
            // Only the prepare that holds the video clears its places and says it failed.
            guard let was = preparing.end(id, mark) else { return }
            try? FileManager.default.removeItem(at: Self.keyFile(id))
            try? FileManager.default.removeItem(at: Self.captionDir(id))
            let failed = WolvyDownload(videoId: was.videoId, accountId: was.accountId, title: was.title, state: .failed,
                                       percent: 0, bytes: 0, height: nil, expiresAt: nil, error: failure)
            emitFailed(failed, failure)
        }
    }

    /// A deleted record for a download Wolvy opened but the phone never used: its report frees the viewer's device.
    private func failedRow(_ video: WolvyVideo, _ a: Asked) -> OfflineRecord {
        OfflineRecord(videoId: video.videoId, accountId: video.accountId, viewerToken: a.video.viewerToken,
                      downloadId: a.grant.downloadId, reportKey: a.grant.reportKey, seconds: 0, licensedAt: 0, expiresAt: 0,
                      tier: nil, height: 0, bandwidth: 0, title: nil, keyIdentifier: "", serverId: a.data.serverId,
                      location: nil, done: false, bytes: 0, paused: false, failure: nil, meta: Data("{}".utf8),
                      status: OfflineRecord.deleted, reason: "failed", plays: [], captionLanguages: [], createdAt: Self.now())
    }

    /// The FairPlay key address: in the master playlist (a session key) or the variant's playlist.
    private func keyIdentifier(master: String, masterUrl: URL, variant: OfflineRules.Variant) async throws -> String {
        if let skd = OfflineRules.keyIdentifier(in: master) { return skd }
        guard let media = URL(string: variant.uri, relativeTo: masterUrl)?.absoluteURL,
              let skd = OfflineRules.keyIdentifier(in: try await text(media)) else {
            throw WolvyError(.playbackError, "This video has no FairPlay key.", reason: "download_not_supported")
        }
        return skd
    }

    private func fetchKey(identifier: String, data: WolvyPlaybackData) async throws -> Data {
        guard let certificate = await FairPlayKeys.certificate(url: data.certificateUrl, userAgent: userAgent) else {
            throw WolvyError(.networkError, "The FairPlay certificate could not be loaded.", reason: "network")
        }
        do {
            return try await OfflineKeyFetch.fetch(identifier: identifier, certificate: certificate, licenceUrl: try data.licenceUrl,
                                                   userAgent: userAgent, headers: { spc in data.licenceHeaders(body: spc) })
        } catch let e as OfflineKeyError {
            if e.network { throw WolvyError(.networkError, "The licence could not be fetched.", reason: "network", detail: e.detail) }
            throw WolvyError(.playbackError, "The licence was refused.", reason: "licence_refused",
                             detail: e.status > 0 ? "HTTP \(e.status): \(e.detail)" : e.detail)
        }
    }

    /// The captions' files, fetched; ``writeCaptions(_:_:)`` keeps them once the download is the video's.
    private func fetchCaptions(_ video: WolvyVideo, _ data: WolvyPlaybackData) async -> [(language: String, body: Data)] {
        var fetched: [(language: String, body: Data)] = []
        for track in data.captions {
            guard let url = data.captionUrl(video, language: track.language) else { continue }
            var request = URLRequest(url: url, timeoutInterval: 20)
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            guard let (body, response) = try? await WolvyNetwork.session.data(for: request),
                  let status = (response as? HTTPURLResponse)?.statusCode, (200...299).contains(status) else { continue }
            fetched.append((track.language, body))
        }
        return fetched
    }

    /// Writes the fetched captions next to the media; returns the languages kept.
    private func writeCaptions(_ videoId: String, _ captions: [(language: String, body: Data)]) -> [String] {
        var saved: [String] = []
        for (language, body) in captions {
            let file = Self.captionFile(videoId, language: language)
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? write(body, to: file)) != nil { saved.append(language) }
        }
        return saved
    }

    private func startTask(_ record: OfflineRecord, playlist: URL) {
        let options: [String: Any]? = record.bandwidth > 0 ? [AVAssetDownloadTaskMinimumRequiredMediaBitrateKey: record.bandwidth] : nil
        guard let task = downloadSession.makeAssetDownloadTask(asset: AVURLAsset(url: playlist),
                                                               assetTitle: record.title ?? "Video \(record.videoId)",
                                                               assetArtworkData: nil, options: options) else {
            if let r = store.update(record, { $0.failure = "download_failed" }) {
                emitFailed(snapshot(r), WolvyError(.failed, "The download could not be started.", reason: "download_failed"))
            }
            return
        }
        task.taskDescription = record.videoId
        // The record names its task, so the task's events find it even before the background
        // session's tasks are adopted at the next launch.
        let tracked = store.update(record) { $0.taskId = task.taskIdentifier } ?? record
        // A task the video still has would download it a second time, and pause or remove would not reach it.
        if let old = tasks[tracked.videoId], old !== task { old.cancel() }
        tasks[tracked.videoId] = task
        progress[tracked.videoId] = 0
        liveBytes[tracked.videoId] = 0
        lastEmitted[tracked.videoId] = nil
        if tracked.paused { task.suspend() } else { task.resume() }
        emitState(snapshot(tracked))
        startProgressTimer()
    }

    /// Reads every running download's progress once a second (the task's own count, and the
    /// delegate's loaded time ranges when iOS sends them) and sends a progress event when it moved.
    private func startProgressTimer() {
        guard progressTimer == nil else { return }
        progressTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollProgress() }
        }
    }

    private func pollProgress() {
        guard !tasks.isEmpty else {
            progressTimer?.invalidate()
            progressTimer = nil
            return
        }
        for (id, task) in tasks where task.state == .running {
            let fraction = task.progress.fractionCompleted
            if fraction.isFinite, fraction > (progress[id] ?? 0) { progress[id] = min(1, fraction) }
            liveBytes[id] = max(liveBytes[id] ?? 0, task.countOfBytesReceived)
            let now = (progress[id] ?? 0, liveBytes[id] ?? 0)
            if let last = lastEmitted[id], last == now { continue }
            lastEmitted[id] = now
            guard let r = store.get(id) else { continue }
            emitProgress(snapshot(r))
        }
    }

    // MARK: - An existing download

    private func continueDownload(_ r: OfflineRecord, _ video: WolvyVideo) {
        if r.done {
            Task {
                if await renew(r.videoId, hint: video.viewerToken) == .notDue, let now = store.get(r.videoId) { emitState(snapshot(now)) }
            }
        } else if let task = tasks[r.videoId] {
            if r.paused { resume(r.videoId) } else { task.resume(); emitState(snapshot(r)) }
        } else if let updated = store.update(r, { $0.paused = false; $0.failure = nil }) {
            restart(updated, hint: video.viewerToken)
        }
    }

    /// A failed or lost download starts over: the CDN token is in the playlist's path, so a fresh
    /// one (`download` with the record: the licence keeps its end) and a new task from the start. A
    /// key that went missing is fetched again first, so the copy plays when it is done.
    private func restart(_ r: OfflineRecord, hint: String?) {
        Task { await restartNow(r, hint: hint) }
    }

    func restartNow(_ r: OfflineRecord, hint: String?) async {
        guard restarting[r.videoId] != r.downloadId else { return }
        restarting[r.videoId] = r.downloadId
        defer { if restarting[r.videoId] == r.downloadId { restarting[r.videoId] = nil } }
        guard let token = await pickToken(r, hint: hint) else {
            if let failed = store.update(r, { $0.failure = "viewer_token_required" }) { emitFailed(snapshot(failed), Self.viewerTokenNeeded) }
            return
        }
        do {
            let video = try WolvyVideo(videoId: r.videoId, accountId: r.accountId, viewerToken: token)
            let a = try await ask(video, .init(purpose: "download", height: nil, downloadId: r.downloadId), viewerId: Self.viewerId(of: r))
            // The licence first, as for a new download: a refused download uses no bandwidth.
            let key: Data? = FileManager.default.fileExists(atPath: Self.keyFile(r.videoId).path)
                ? nil : try await fetchKey(identifier: r.keyIdentifier, data: a.data)
            guard let current = store.get(r.videoId), current.downloadId == r.downloadId, current.isActive else { return }
            if let key { try write(key, to: Self.keyFile(current.videoId)) }
            if let old = current.location { try? FileManager.default.removeItem(at: Self.mediaUrl(old)) }
            let t = Self.now()
            guard let updated = store.update(current, {
                $0.viewerToken = a.video.viewerToken
                $0.location = nil
                $0.bytes = 0
                $0.failure = nil
                if key != nil {
                    // The new key lives as long as the download has left.
                    $0.licensedAt = t
                    $0.seconds = a.grant.seconds
                    $0.expiresAt = OfflineRules.end(from: t, seconds: a.grant.seconds)
                }
            }) else { return }
            startTask(updated, playlist: try a.data.playlistUrl(a.video))
        } catch {
            let e = toError(error)
            if let reason = e.reason, Self.gone.contains(reason) {
                revokeLocal(r, e)
            } else if let failed = store.update(r, { $0.failure = e.reason ?? "network" }) {
                emitFailed(snapshot(failed), e)
            }
        }
    }

    // MARK: - Renewal

    /// `failed`: the network, or Wolvy busy; `refused`: Wolvy refused it for another reason.
    enum Renewal { case renewed, notDue, noToken, revoked, failed, refused }

    /// Renews the licence of `videoId` if more than half of it is used (or `force`): a fresh key
    /// with no new download. `hint` is a viewer token to
    /// try first (the one the video is played with); used only if it allows downloads.
    func renew(_ videoId: String, hint: String?, force: Bool = false) async -> Renewal {
        if let running = renewals[videoId] { return await running.value }
        let task = Task { await renewNow(videoId, hint: hint, force: force) }
        renewals[videoId] = task
        let result = await task.value
        renewals[videoId] = nil
        return result
    }

    private func renewNow(_ videoId: String, hint: String?, force: Bool) async -> Renewal {
        guard let r = store.get(videoId) else { return .notDue }
        guard r.isActive else { return .revoked }
        if !force && !OfflineRules.renewDue(licensedAt: r.licensedAt, seconds: r.seconds, now: Self.now()) { return .notDue }
        guard let token = await pickToken(r, hint: hint) else { return .noToken }
        do {
            let video = try WolvyVideo(videoId: r.videoId, accountId: r.accountId, viewerToken: token)
            let a = try await ask(video, .init(purpose: "renew", height: nil, downloadId: r.downloadId), viewerId: Self.viewerId(of: r))
            let key = try await fetchKey(identifier: r.keyIdentifier, data: a.data)
            guard let current = store.get(videoId), current.downloadId == r.downloadId, current.isActive else { return .revoked }
            try write(key, to: Self.keyFile(videoId))
            let t = Self.now()
            guard let renewed = store.update(current, {
                $0.licensedAt = t
                $0.seconds = a.grant.seconds
                $0.expiresAt = OfflineRules.end(from: t, seconds: a.grant.seconds)
                $0.viewerToken = a.video.viewerToken
            }) else { return .revoked }
            NSLog("[WolvyPlayer] download %@: licence renewed for %lld s", videoId, a.grant.seconds)
            emitState(snapshot(renewed))
            return .renewed
        } catch {
            let e = toError(error)
            if let reason = e.reason, Self.gone.contains(reason) {
                revokeLocal(r, e)
                return .revoked
            }
            NSLog("[WolvyPlayer] download %@: not renewed now (%@)", videoId, e.reason ?? "?")
            return e.code == .networkError ? .failed : .refused
        }
    }

    /// A viewer token for `r`: `hint`, the kept one, or the provider's. It must allow downloads and be
    /// for `r`'s viewer: Wolvy finds a download only with its viewer's token, and its "not found" to
    /// another's would delete the download here. `hint` and the kept one must also last a minute.
    func pickToken(_ r: OfflineRecord, hint: String?) async -> String? {
        guard let viewer = Self.viewerId(of: r) else { return nil }
        func usable(_ t: String?) -> Bool { t.map { Self.tokenUsable($0, viewerId: viewer, now: Self.now()) } ?? false }
        if usable(hint) { return hint }
        if usable(r.viewerToken) { return r.viewerToken }
        guard let provider = providers[r.videoId] ?? tokenProvider,
              let video = try? WolvyVideo(videoId: r.videoId, accountId: r.accountId, viewerToken: r.viewerToken.isEmpty ? "-" : r.viewerToken) else { return nil }
        do {
            guard let t = try await provider(video)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  Self.tokenFits(t, viewerId: viewer) else { return nil }
            return t
        } catch {
            NSLog("[WolvyPlayer] download %@: the token provider failed (%@)", r.videoId, Scrub.summary(error))
            return nil
        }
    }

    /// Whether a `hint` or kept token may renew or continue a download of `viewerId`: it fits
    /// (``tokenFits(_:viewerId:)``) and lasts at least another minute.
    nonisolated static func tokenUsable(_ token: String, viewerId: String, now: Int64) -> Bool {
        guard !token.isEmpty, tokenFits(token, viewerId: viewerId) else { return false }
        return TokenClaims.expiresAt(token).map { $0 - now > 60 } ?? true
    }

    /// Wolvy says the download `r` is gone: delete its files and key, keep the entry as revoked. Only
    /// while `r` is still the video's download: an answer about an older one (the video removed and
    /// downloaded again meanwhile) must not touch the newer one's task, key or captions.
    func revokeLocal(_ r: OfflineRecord, _ error: WolvyError) {
        guard let current = store.get(r.videoId), current.downloadId == r.downloadId, current.isActive else { return }
        NSLog("[WolvyPlayer] download %@: revoked (%@)", r.videoId, error.reason ?? "?")
        tasks.removeValue(forKey: current.videoId)?.cancel()
        progress[current.videoId] = nil
        liveBytes[current.videoId] = nil
        lastEmitted[current.videoId] = nil
        deleteFiles(current)
        guard let revoked = store.update(current, {
            $0.status = OfflineRecord.revoked
            $0.reason = error.reason
            $0.location = nil
            $0.done = false
            $0.bytes = 0
        }) else { return }
        emitFailed(snapshot(revoked), error)
    }

    // MARK: - The report: plays and deletions

    private func online() -> Bool { networkOverride ?? (monitor.currentPath.status == .satisfied) }

    private func onNetwork(_ online: Bool) {
        defer { wasOnline = online }
        if online && !wasOnline { maintain(force: false) }
    }

    private func maintain(force: Bool) {
        guard online() else { return }
        let t = ProcessInfo.processInfo.systemUptime
        if !force && t - lastMaintenance < Self.maintenanceGap { return }
        lastMaintenance = t
        guard upkeep.request() else { return }
        Task {
            repeat {
                upkeep.begin()
                await maintainNow()
            } while upkeep.end()
        }
    }

    private func maintainNow() async {
        await report()
        for r in store.downloads() where r.isActive && r.done {
            _ = await renew(r.videoId, hint: nil)
        }
    }

    /// Sends ended plays and deletions to Wolvy, signed per download with its report key. A play
    /// is stored once even if sent twice; a deletion frees the viewer's device. Every active
    /// download is in it, with or without plays: the answer gives each one's state, so a
    /// revocation reaches the phone the next time it is online, not only at the next renewal.
    func report() async {
        await report(store.all().filter { r in r.status != OfflineRecord.revoked || r.plays.contains { !$0.open } })
    }

    /// Reports `due`, account by account, in requests Wolvy takes (``reportChunks(account:_:)``).
    /// An account whose report can't go now (the app not proven for it, no network, a refusal)
    /// leaves the next account's to go on.
    func report(_ due: [OfflineRecord]) async {
        let byAccount = Dictionary(grouping: due, by: \.accountId)
        for account in byAccount.keys.sorted() {
            // Wolvy takes reports from proven apps only, and checks when each play started by its
            // own clock: the plays are moved to it with the app key's clock offset.
            guard let offset = await source.clockOffset(accountId: account) else {
                NSLog("[WolvyPlayer] downloads: report not sent now (the app is not verified)")
                continue
            }
            let items = (byAccount[account] ?? []).map { Self.reportItem($0, clockOffset: offset) }
            for chunk in Self.reportChunks(account: account, items) {
                guard let answer = await postReport(account, Self.reportBody(account, chunk)) else { break }
                let results = answer["downloads"] as? [[String: Any]] ?? []
                for (i, item) in chunk.enumerated() where i < results.count {
                    settle(item.record, plays: item.plays, result: results[i])
                }
            }
        }
    }

    /// One download in a report: the record and plays sent (the answer settles them), and its entry.
    struct ReportItem {
        let record: OfflineRecord
        let plays: [OfflinePlay]
        let entry: [String: Any]
        /// The entry's size as JSON, in bytes.
        let size: Int
    }

    /// `r`'s entry: its ended plays (at most ``OfflineRules/syncMaxPlays``) with their start on
    /// Wolvy's clock (`clockOffset`: Wolvy's time minus the phone's), whether it was deleted, and
    /// the signature by its report key.
    nonisolated static func reportItem(_ r: OfflineRecord, clockOffset: Int64) -> ReportItem {
        let plays = Array(r.plays.filter { !$0.open && $0.seconds > 0 }.prefix(OfflineRules.syncMaxPlays))
        let sent = OfflineRules.onServerClock(plays, offset: clockOffset)
        let deleted = r.status == OfflineRecord.deleted
        let entry: [String: Any] = [
            "download_id": r.downloadId,
            "deleted": deleted,
            "plays": sent.map { ["id": $0.id, "started_at": $0.startedAt, "seconds": $0.seconds, "position": $0.position] },
            "sig": OfflineRules.signature(reportKey: r.reportKey,
                                          message: OfflineRules.syncMessage(downloadId: r.downloadId, deleted: deleted, plays: sent)),
        ]
        return ReportItem(record: r, plays: plays, entry: entry, size: jsonSize(entry))
    }

    nonisolated static func reportBody(_ account: Int64, _ items: [ReportItem]) -> [String: Any] {
        ["user_id": account, "downloads": items.map(\.entry)]
    }

    /// `items` in the requests Wolvy takes: at most ``OfflineRules/syncMaxDownloads`` downloads
    /// each, and a body under ``OfflineRules/syncMaxBytes``.
    nonisolated static func reportChunks(account: Int64, _ items: [ReportItem]) -> [[ReportItem]] {
        let empty = jsonSize(reportBody(account, []))
        var chunks: [[ReportItem]] = []
        var current: [ReportItem] = []
        var size = empty
        for item in items {
            // The body grows by the entry, and the comma before it.
            if !current.isEmpty, current.count >= OfflineRules.syncMaxDownloads || size + 1 + item.size >= OfflineRules.syncMaxBytes {
                chunks.append(current)
                current = []
                size = empty
            }
            size += (current.isEmpty ? 0 : 1) + item.size
            current.append(item)
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    nonisolated private static func jsonSize(_ object: Any) -> Int {
        (try? JSONSerialization.data(withJSONObject: object))?.count ?? 0
    }

    /// One signed report (purpose `sync`, with `X-Wolvy-Device`). A key Wolvy no longer takes is
    /// proven again once.
    private func postReport(_ account: Int64, _ body: [String: Any]) async -> [String: Any]? {
        guard let bytes = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        for attempt in 0 ..< 2 {
            guard let request = await source.syncRequest(accountId: account, body: bytes, userAgent: userAgent) else {
                NSLog("[WolvyPlayer] downloads: report not sent now (the app is not verified)")
                return nil
            }
            guard let (data, response) = try? await source.session.data(for: request) else {
                NSLog("[WolvyPlayer] downloads: report not sent now (network)")
                return nil
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if let json, WolvyPlaybackData.string(json["status"]) == "success" { return json }
            let code = WolvyPlaybackData.string(json?["code"])
            if attempt == 0, code == "app_key_expired" || code == "app_key_invalid" {
                await source.invalidateKey()
                continue
            }
            NSLog("[WolvyPlayer] downloads: report refused (HTTP %d, %@)", status, code ?? "?")
            return nil
        }
        return nil
    }

    func settle(_ r: OfflineRecord, plays: [OfflinePlay], result: [String: Any]) {
        guard let outcome = WolvyPlaybackData.string(result["result"]) else { return }
        let deleted = r.status == OfflineRecord.deleted
        let ids = Set(plays.map(\.id))
        // ok: stored. bad_signature or invalid: they never will be. Either way they go. A record no
        // longer kept as it was sent (removed, or the video downloaded again meanwhile): nothing to do,
        // and nothing of the video's newer download is touched.
        guard let current = store.update(r, { rec in rec.plays.removeAll { ids.contains($0.id) || (!$0.open && $0.seconds <= 0) } }) else { return }
        let state = WolvyPlaybackData.string(result["state"]) ?? ""
        if deleted, ["ok", "not_found", "bad_signature", "invalid"].contains(outcome) {
            store.drop(current)
        } else if outcome == "not_found", current.isActive {
            revokeLocal(current, WolvyError(.playbackError, "This download is not on Wolvy any more.", reason: "download_not_found"))
        } else if outcome == "ok", current.isActive, ["revoked", "deleted", "replaced"].contains(state) {
            revokeLocal(current, WolvyError(.playbackError, "This download was removed.", reason: "download_revoked"))
        }
    }

    // MARK: - For WolvyPlayer: offline plays

    /// What ``WolvyPlayer`` plays instead of streaming.
    struct LocalCopy {
        let videoId: String
        let media: URL
        let keyFile: URL
        let data: WolvyPlaybackData
        let captionLanguages: [String]
        /// The one quality on the phone.
        let height: Int
    }

    enum Local {
        case play(LocalCopy)
        case failed(WolvyError)
        /// The copy's licence has ended and can't be renewed now, but the phone is online: the
        /// video streams with `video`'s token (and fails with streaming's error if that is refused too).
        case stream
    }

    /// The downloaded copy of `video`, or nil to stream. Only for the viewer it was downloaded
    /// for: `video`'s token must name that viewer (``sameViewer(_:_:)``). An ended licence is
    /// renewed first when the phone is online; one past half its life is renewed in the
    /// background. An ended one that is not renewed while online (no token that allows downloads,
    /// or Wolvy refused) streams instead. The stored key has the last word: when the clock says
    /// ended but the phone is offline, it is tried anyway.
    func openLocal(_ video: WolvyVideo, assumeEnded: Bool = false) async -> Local? {
        guard let r = store.get(video.videoId), r.accountId == video.accountId, r.isActive, r.done,
              let location = r.location, Self.sameViewer(r, video) else { return nil }
        guard FileManager.default.fileExists(atPath: Self.mediaUrl(location).path),
              FileManager.default.fileExists(atPath: Self.keyFile(r.videoId).path) else {
            // Deleted outside the app (Settings → iPhone Storage), or the key is gone: download it again
            // (a restart fetches a missing key too). Media left behind is deleted: the record no longer names it.
            if let lost = store.update(r, { $0.done = false; $0.location = nil; $0.failure = "download_missing" }) {
                try? FileManager.default.removeItem(at: Self.mediaUrl(location))
                emitFailed(snapshot(lost), WolvyError(.playbackError, "The downloaded files are missing.", reason: "download_missing"))
            }
            return nil
        }
        let ended = assumeEnded || Self.now() >= r.expiresAt
        if ended {
            if assumeEnded, r.expiresAt > Self.now(), let marked = store.update(r, { $0.expiresAt = Self.now() }) {
                emitState(snapshot(marked))
            }
            let isOnline = online()
            let result: Renewal = isOnline ? await renew(r.videoId, hint: video.viewerToken, force: true) : .failed
            // Wolvy would not renew it (no token that allows downloads, refused, or the download was
            // revoked): online, the video streams with the token passed to `load`, as on Android.
            if isOnline, result == .noToken || result == .refused || result == .revoked { return .stream }
            if result != .renewed && assumeEnded { return .failed(Self.expiredError) }
        } else if OfflineRules.renewDue(licensedAt: r.licensedAt, seconds: r.seconds, now: Self.now()) {
            let hint = video.viewerToken
            Task { if self.online() { _ = await self.renew(r.videoId, hint: hint) } }
        }
        guard let current = store.get(video.videoId), current.isActive, let loc = current.location,
              var data = WolvyPlaybackData.local(meta: current.meta) else { return nil }
        data.captions = data.captions.filter { current.captionLanguages.contains($0.language) }
        return .play(LocalCopy(videoId: current.videoId, media: Self.mediaUrl(loc), keyFile: Self.keyFile(current.videoId),
                               data: data, captionLanguages: current.captionLanguages, height: current.height))
    }

    /// Whether `video`'s viewer token is for the viewer `r` was downloaded for: the token's `vid`
    /// is the viewer id Wolvy answered with the download. No viewer on either side: no.
    nonisolated static func sameViewer(_ r: OfflineRecord, _ video: WolvyVideo) -> Bool {
        guard let stored = viewerId(of: r), let viewer = TokenClaims.viewerId(video.viewerToken) else { return false }
        return stored == viewer
    }

    /// The viewer `r` was downloaded for: the viewer id Wolvy answered with it, or nil.
    nonisolated static func viewerId(of r: OfflineRecord) -> String? {
        guard let json = (try? JSONSerialization.jsonObject(with: r.meta)) as? [String: Any],
              let stored = WolvyPlaybackData.string(json["viewer_id"]), !stored.isEmpty else { return nil }
        return stored
    }

    /// After FairPlay refused the stored key while playing: renewed (play again) or the error to show.
    func afterLocalLicenceError(_ video: WolvyVideo) async -> Local {
        await openLocal(video, assumeEnded: true) ?? .failed(Self.expiredError)
    }

    static let expiredError = WolvyError(.playbackError, "This download has expired. Connect to the internet to renew it.",
                                                 reason: "download_expired")

    /// A play of a downloaded video starts: returns its id.
    func playStarted(_ videoId: String) -> String {
        let id = UUID().uuidString.lowercased()
        let t = Self.now()
        if let r = store.get(videoId) {
            store.update(r) {
                $0.plays.append(OfflinePlay(id: id, startedAt: t, seconds: 0, position: 0, open: true))
                if $0.plays.count > Self.maxKeptPlays { $0.plays.removeFirst($0.plays.count - Self.maxKeptPlays) }
            }
        }
        return id
    }

    /// Saves how far a play got; `ended` closes it, and its report goes when the phone is online.
    func playProgress(_ videoId: String, playId: String, seconds: Int, position: Int, ended: Bool) {
        if let r = store.get(videoId) {
            store.update(r) { rec in
                guard let i = rec.plays.firstIndex(where: { $0.id == playId }) else { return }
                rec.plays[i].seconds = max(rec.plays[i].seconds, seconds)
                rec.plays[i].position = max(0, position)
                if ended { rec.plays[i].open = false }
            }
        }
        if ended { maintain(force: true) }
    }

    // MARK: - Files

    nonisolated static func keyFile(_ videoId: String) -> URL {
        let folder = dir.appendingPathComponent("keys", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(safe(videoId) + ".key")
    }

    nonisolated static func captionDir(_ videoId: String) -> URL {
        dir.appendingPathComponent("captions", isDirectory: true).appendingPathComponent(safe(videoId), isDirectory: true)
    }

    nonisolated static func captionFile(_ videoId: String, language: String) -> URL {
        captionDir(videoId).appendingPathComponent(safe(language) + ".vtt")
    }

    /// The `.movpkg`: the system gives its place relative to the app's home folder.
    nonisolated static func mediaUrl(_ location: String) -> URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(location)
    }

    nonisolated private static func safe(_ s: String) -> String {
        s.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
    }

    private func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func deleteFiles(_ r: OfflineRecord) {
        let fm = FileManager.default
        if let location = r.location { try? fm.removeItem(at: Self.mediaUrl(location)) }
        try? fm.removeItem(at: Self.keyFile(r.videoId))
        try? fm.removeItem(at: Self.captionDir(r.videoId))
    }

    private static func size(of url: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker {
            total += Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
        }
        return total
    }

    // MARK: - Helpers

    private static func now() -> Int64 { Int64(Date().timeIntervalSince1970) }

    private func text(_ url: URL) async throws -> String {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await WolvyNetwork.session.data(for: request)
        } catch {
            throw WolvyError(.networkError, "The video could not be reached.", reason: "network", detail: Scrub.summary(error))
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw WolvyError(status >= 500 ? .networkError : .playbackError, "The video's playlist could not be read (HTTP \(status)).", reason: "http_\(status)")
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func toError(_ error: Error) -> WolvyError {
        if let e = error as? WolvyError { return e }
        if OfflineRules.isStorageFull(error) {
            return WolvyError(.playbackError, "The phone is out of space.", reason: "storage_full", detail: Scrub.summary(error))
        }
        if WolvyPlayer.isNetwork(error) {
            return WolvyError(.networkError, "The download stopped: no connection.", reason: "network", detail: Scrub.summary(error))
        }
        return WolvyError(.failed, "The download failed.", reason: "download_failed", detail: Scrub.summary(error))
    }

    /// Adopts the tasks the background session kept across app launches.
    private func adopt(_ found: [AVAssetDownloadTask]) {
        for task in found {
            guard let id = task.taskDescription, let r = store.get(id), r.isActive, !r.done, tasks[id] == nil,
                  r.taskId == nil || r.taskId == task.taskIdentifier else {
                if let id = task.taskDescription, tasks[id] !== task { task.cancel() }
                continue
            }
            tasks[id] = task
            if r.paused { task.suspend() } else if task.state == .suspended { task.resume() }
        }
        if !tasks.isEmpty { startProgressTimer() }
        // A download whose task is gone (the app was closed while it was prepared): it starts over
        // when the app calls download() or resume() again.
        for r in store.downloads() where r.isActive && !r.done && r.failure == nil && tasks[r.videoId] == nil
            && preparing[r.videoId] == nil && restarting[r.videoId] == nil {
            store.update(r) { $0.failure = "interrupted" }
        }
        // The calls that waited for this go on now.
        started.open()
        maintain(force: false)
    }

    func snapshot(_ r: OfflineRecord) -> WolvyDownload {
        let state: WolvyDownloadState
        var error: WolvyError?
        if r.status == OfflineRecord.revoked {
            state = .revoked
            error = WolvyError(.playbackError, "This download was removed.", reason: r.reason ?? "download_revoked")
        } else if let failure = r.failure {
            state = .failed
            error = WolvyError(failure == "network" ? .networkError : .playbackError, "The download stopped.", reason: failure)
        } else if r.done {
            state = Self.now() >= r.expiresAt ? .expired : .downloaded
        } else if r.paused {
            state = .paused
        } else if let task = tasks[r.videoId], task.state == .running {
            state = .downloading
        } else {
            state = .queued
        }
        return WolvyDownload(videoId: r.videoId, accountId: r.accountId, title: r.title, state: state,
                             percent: r.done ? 100 : ((progress[r.videoId] ?? 0) * 1000).rounded() / 10,
                             bytes: max(r.bytes, liveBytes[r.videoId] ?? 0), height: r.height > 0 ? r.height : nil,
                             expiresAt: r.status == OfflineRecord.revoked ? nil : r.expiresAt, error: error)
    }

    private func emitState(_ d: WolvyDownload) { for l in listeners.compactMap(\.value) { l.onDownloadState(d) } }
    private func emitFailed(_ d: WolvyDownload, _ e: WolvyError) { for l in listeners.compactMap(\.value) { l.onDownloadFailed(d, error: e) } }
    private func emitRemoved(_ id: String) { for l in listeners.compactMap(\.value) { l.onDownloadRemoved(id) } }
    private func emitProgress(_ d: WolvyDownload) { for l in listeners.compactMap(\.value) { l.onDownloadProgress(d) } }

    // MARK: - The download session's events (main queue)

    /// Whether a download task's event (finished, completed) is the record's: the task this run
    /// started or adopted (`knownTaskId`), or, when the background session reports before its
    /// tasks are adopted at launch, the task the record names. Anything else is stale.
    nonisolated static func taskEventBelongs(record: OfflineRecord?, knownTaskId: Int?, taskId: Int) -> Bool {
        guard let r = record, r.isActive, !r.done else { return false }
        if let knownTaskId { return knownTaskId == taskId }
        return r.taskId == nil || r.taskId == taskId
    }

    fileprivate func finishedTo(_ task: AVAssetDownloadTask, location: URL) {
        guard let id = task.taskDescription, let r = store.get(id),
              Self.taskEventBelongs(record: r, knownTaskId: tasks[id]?.taskIdentifier, taskId: task.taskIdentifier) else {
            // Removed or replaced meanwhile: don't keep the files.
            try? FileManager.default.removeItem(at: location)
            return
        }
        // A relaunch in the background: the session can report before getAllTasks adopted the task.
        if tasks[id] == nil { tasks[id] = task }
        store.update(r) {
            $0.location = location.relativePath
            $0.failure = nil
        }
    }

    fileprivate func loaded(_ task: AVAssetDownloadTask, fraction: Double) {
        guard let id = task.taskDescription, tasks[id] === task else { return }
        // The timer sends the event.
        progress[id] = max(progress[id] ?? 0, min(1, max(0, fraction)))
    }

    fileprivate func completed(_ task: URLSessionTask, error: Error?) {
        guard let id = task.taskDescription, let asset = task as? AVAssetDownloadTask else { return }
        let r = store.get(id)
        let belongs = Self.taskEventBelongs(record: r, knownTaskId: tasks[id]?.taskIdentifier, taskId: asset.taskIdentifier)
        guard belongs || tasks[id] === asset else { return }
        tasks[id] = nil
        lastEmitted[id] = nil
        let received = max(liveBytes.removeValue(forKey: id) ?? 0, asset.countOfBytesReceived)
        guard belongs, let r else { return }
        if let error {
            if (error as NSError).domain == NSURLErrorDomain, (error as NSError).code == NSURLErrorCancelled { return }
            let e = toError(error)
            if let failed = store.update(r, { $0.failure = e.reason ?? "network" }) { emitFailed(snapshot(failed), e) }
            return
        }
        let bytes = r.location.map { Self.size(of: Self.mediaUrl($0)) }.flatMap { $0 > 0 ? $0 : nil } ?? max(r.bytes, received)
        guard let done = store.update(r, { $0.done = true; $0.bytes = bytes; $0.paused = false; $0.failure = nil }) else { return }
        progress[id] = nil
        emitState(snapshot(done))
    }

    fileprivate func finishBackgroundEvents() {
        backgroundCompletion?()
        backgroundCompletion = nil
    }
}

extension WolvyDownloads: AVAssetDownloadDelegate {
    public nonisolated func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, didFinishDownloadingTo location: URL) {
        MainActor.assumeIsolated { finishedTo(assetDownloadTask, location: location) }
    }

    public nonisolated func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, didLoad timeRange: CMTimeRange,
                                       totalTimeRangesLoaded loadedTimeRanges: [NSValue], timeRangeExpectedToLoad: CMTimeRange) {
        let loaded = loadedTimeRanges.map { $0.timeRangeValue.duration.seconds }.reduce(0, +)
        let expected = timeRangeExpectedToLoad.duration.seconds
        guard expected > 0, loaded.isFinite else { return }
        MainActor.assumeIsolated { self.loaded(assetDownloadTask, fraction: loaded / expected) }
    }

    public nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        MainActor.assumeIsolated { completed(task, error: error) }
    }

    public nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async { MainActor.assumeIsolated { self.finishBackgroundEvents() } }
    }
}

/// `dump` and the debugger's descriptions show no download state (it holds viewer tokens and
/// report keys).
extension WolvyDownloads: CustomReflectable {
    public nonisolated var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .class) }
}

/// `app_render_video` with a purpose, as a playback source, so a download refreshes its token as streaming does.
private struct OfflineAskSource: WolvyPlaybackSource {
    let base: WolvyAppRenderVideoSource
    let ask: WolvyAppRenderVideoSource.OfflineAsk

    func fetch(video: WolvyVideo, sessionId: String?) async throws -> WolvyPlaybackData {
        try await base.fetchOffline(video: video, ask: ask)
    }
}

/// One maintenance (the report, then the renewals) at a time. A call while one waits to start
/// joins it, and a call while one runs asks for one more after it: many calls at once
/// (``WolvyDownloads/removeAll()``) make one report, not one each.
struct Upkeep {
    enum State { case idle, waiting, running, runningThenAgain }
    private(set) var state = State.idle

    /// A maintenance is wanted. True when the caller must start one.
    mutating func request() -> Bool {
        switch state {
        case .idle:
            state = .waiting
            return true
        case .running:
            state = .runningThenAgain
            return false
        case .waiting, .runningThenAgain:
            return false
        }
    }

    mutating func begin() { state = .running }

    /// The maintenance ended. True when another is wanted.
    mutating func end() -> Bool {
        let again = state == .runningThenAgain
        state = again ? .waiting : .idle
        return again
    }
}

/// Work that waits for one moment at start (the background session's tasks adopted), then runs
/// in the order it came; anything after that runs at once.
@MainActor
final class StartGate {
    private(set) var isOpen = false
    private var waiting: [@MainActor () -> Void] = []

    func run(_ work: @escaping @MainActor () -> Void) {
        if isOpen { work() } else { waiting.append(work) }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let ready = waiting
        waiting = []
        for work in ready { work() }
    }
}

/// The downloads being prepared, each with its own mark. ``WolvyDownloads/remove(_:)`` ends a
/// video's entry, and a new download of the same video begins another with a new mark, so only the
/// prepare that still holds the video's mark may finish it or clean up after it.
struct Preparations {
    private var entries: [String: (mark: UUID, download: WolvyDownload)] = [:]

    subscript(videoId: String) -> WolvyDownload? { entries[videoId]?.download }
    var videoIds: [String] { Array(entries.keys) }
    var downloads: [WolvyDownload] { entries.values.map(\.download) }

    /// A new prepare of `download`'s video: its mark.
    mutating func begin(_ download: WolvyDownload) -> UUID {
        let mark = UUID()
        entries[download.videoId] = (mark, download)
        return mark
    }

    /// Whether the prepare with `mark` still holds `videoId`'s entry.
    func owns(_ videoId: String, _ mark: UUID) -> Bool { entries[videoId]?.mark == mark }

    /// Ends `videoId`'s entry if `mark` holds it, and returns it.
    mutating func end(_ videoId: String, _ mark: UUID) -> WolvyDownload? {
        guard owns(videoId, mark) else { return nil }
        return entries.removeValue(forKey: videoId)?.download
    }

    /// Ends `videoId`'s entry whichever prepare holds it (the download was removed).
    mutating func cancel(_ videoId: String) -> WolvyDownload? { entries.removeValue(forKey: videoId)?.download }
}

private final class WeakDownloadListener {
    weak var value: WolvyDownloadListener?
    init(_ value: WolvyDownloadListener) { self.value = value }
}
