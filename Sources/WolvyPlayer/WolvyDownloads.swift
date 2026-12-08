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
/// protection), and each viewer has a device limit. One quality is downloaded: the tallest at or
/// under `maxHeight` (720 by default), with its audio and captions. The licence is fetched first,
/// so a refusal costs no bandwidth.
///
/// The licence counts from the download (or the last renewal), played or not. When the phone is
/// online and more than half of it is used, the SDK renews it by itself (one licence at Wolvy's
/// DRM provider), with a token that allows downloads: the one the video is played with, the one
/// kept with the download while it lasts, or ``tokenProvider``'s. Revocations reach the phone the
/// next time it is online, and the files are deleted.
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
    private static let deviceKey = "net.wolvy.player.offline.device"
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
    /// and the token kept with the download has expired. Sign it on your server.
    public var tokenProvider: WolvyViewerTokenProvider?

    private var source = WolvyAppRenderVideoSource()
    private let store: OfflineStore
    private var downloadSession: AVAssetDownloadURLSession!
    private var tasks: [String: AVAssetDownloadTask] = [:]
    private var preparing: [String: WolvyDownload] = [:]
    private var providers: [String: WolvyViewerTokenProvider] = [:]
    private var progress: [String: Double] = [:]
    /// Bytes received so far by each running download (saved to the record when it completes).
    private var liveBytes: [String: Int64] = [:]
    private var lastEmitted: [String: (Double, Int64)] = [:]
    private var progressTimer: Timer?
    private var renewals: [String: Task<Renewal, Never>] = [:]
    private var listeners: [WeakDownloadListener] = []
    private let monitor = NWPathMonitor()
    private var wasOnline = false
    private var lastMaintenance = -TimeInterval.infinity
    private var backgroundCompletion: (() -> Void)?
    private let userAgent: String
    /// This install's id (`X-Wolvy-Device`): the device the viewer's downloads are counted on.
    let deviceId: String

    private override init() {
        store = OfflineStore(dir: Self.dir)
        let defaults = UserDefaults.standard
        if let id = defaults.string(forKey: Self.deviceKey), id.count == 32 {
            deviceId = id
        } else {
            let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            defaults.set(id, forKey: Self.deviceKey)
            deviceId = id
        }
        userAgent = "wolvy-ios/\(WolvyPlayer.sdkVersion) (iOS \(UIDevice.current.systemVersion); \(Bundle.main.bundleIdentifier ?? "app"))"
        super.init()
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
    /// Calling it again continues a stopped download, starts a failed one over, or renews a due
    /// licence. Progress and refusals come as events.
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
        if let provider = video.tokenProvider { providers[id] = provider }
        guard preparing[id] == nil else { return }
        if let r = store.get(id) {
            if r.isActive && r.accountId == video.accountId {
                continueDownload(r, video)
                return
            }
            // Revoked, or another account's: clear it before a new one.
            deleteFiles(r)
            store.drop(r)
        }
        let queued = WolvyDownload(videoId: id, accountId: video.accountId, title: nil, state: .queued, percent: 0,
                                   bytes: 0, height: nil, expiresAt: nil, error: nil)
        preparing[id] = queued
        emitState(queued)
        Task { await prepare(video, maxHeight: maxHeight) }
        #endif
    }

    /// Pauses a download in progress.
    public func pause(_ videoId: String) {
        guard let r = store.get(videoId), r.isActive, !r.done else { return }
        tasks[videoId]?.suspend()
        if let r = store.update(r, { $0.paused = true }) { emitState(snapshot(r)) }
    }

    /// Resumes a paused download (or restarts a failed one).
    public func resume(_ videoId: String) {
        guard let r = store.get(videoId), r.isActive, !r.done else { return }
        guard let updated = store.update(r, { $0.paused = false; $0.failure = nil }) else { return }
        if let task = tasks[videoId] {
            task.resume()
            emitState(snapshot(updated))
        } else {
            restart(updated, hint: nil)
        }
    }

    /// Deletes the download: the files, the key, and tells Wolvy (now or when next online), which
    /// frees the viewer's device.
    public func remove(_ videoId: String) {
        if preparing.removeValue(forKey: videoId) != nil {
            // prepare() sees it gone and undoes what it made.
            emitRemoved(videoId)
            return
        }
        guard let r = store.get(videoId) else { return }
        tasks.removeValue(forKey: videoId)?.cancel()
        progress[videoId] = nil
        liveBytes[videoId] = nil
        lastEmitted[videoId] = nil
        deleteFiles(r)
        if r.isActive {
            store.markDeleted(videoId)
        } else {
            store.drop(r)
        }
        emitRemoved(videoId)
        maintain(force: true)
    }

    /// Deletes every download.
    public func removeAll() {
        for id in Array(preparing.keys) { remove(id) }
        for r in store.downloads() { remove(r.videoId) }
    }

    /// Every download on the phone, those being prepared first.
    public func list() -> [WolvyDownload] {
        Array(preparing.values) + store.downloads().filter { preparing[$0.videoId] == nil }.map(snapshot)
    }

    /// One download, or nil.
    public func get(_ videoId: String) -> WolvyDownload? {
        preparing[videoId] ?? store.get(videoId).map(snapshot)
    }

    /// Sends the plays of downloaded videos to Wolvy, learns of revoked downloads (and deletes
    /// them), and renews licences that are due. The SDK does this by itself at start, when the
    /// network comes back and after each play; call it when the app comes to the front if you like.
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

    /// `app_render_video` with a purpose, refreshing the viewer token as streaming does. A
    /// refreshed token must still allow downloads: a renewal with one that doesn't would make
    /// Wolvy revoke the download.
    private func ask(_ video: WolvyVideo, _ ask: WolvyAppRenderVideoSource.OfflineAsk) async throws -> Asked {
        let base = video.tokenProvider ?? providers[video.videoId] ?? tokenProvider
        let provider: WolvyViewerTokenProvider? = base.map { p -> WolvyViewerTokenProvider in
            { @Sendable v in
                guard let t = try await p(v), TokenClaims.allowsDownload(t) else { return nil }
                return t
            }
        }
        let v = try WolvyVideo(videoId: video.videoId, accountId: video.accountId, viewerToken: video.viewerToken, tokenProvider: provider)
        let fetcher = PlaybackFetcher(source: OfflineAskSource(base: source, ask: ask))
        let (used, data) = try await fetcher.fetch(v, sessionId: nil, now: Self.now())
        guard let grant = data.offline else {
            throw WolvyError(.failed, "Wolvy's answer has no download.", reason: "bad_answer")
        }
        return Asked(video: used, data: data, grant: grant)
    }

    private func prepare(_ video: WolvyVideo, maxHeight: Int) async {
        let id = video.videoId
        var granted: Asked?
        do {
            let asked = try await ask(video, .init(purpose: "download", deviceId: deviceId, height: nil, downloadId: nil))
            granted = asked
            let playlist = asked.data.playlistUrl(asked.video)
            let master = try await text(playlist)
            guard let variant = OfflineRules.pick(OfflineRules.variants(master), cap: maxHeight) else {
                throw WolvyError(.playbackError, "This video has no quality that can be downloaded at this size.", reason: "download_not_supported")
            }
            let identifier = try await keyIdentifier(master: master, masterUrl: playlist, variant: variant)

            // The licence first: a refusal costs no bandwidth.
            let key = try await fetchKey(identifier: identifier, data: asked.data)
            try write(key, to: Self.keyFile(id))

            let captions = await saveCaptions(asked.video, asked.data)
            let t = Self.now()
            let record = OfflineRecord(
                videoId: id, accountId: video.accountId, viewerToken: asked.video.viewerToken,
                downloadId: asked.grant.downloadId, reportKey: asked.grant.reportKey,
                seconds: asked.grant.seconds, licensedAt: t, expiresAt: t + asked.grant.seconds,
                tier: OfflineRules.tier(variant.height), height: variant.height, bandwidth: variant.bandwidth,
                title: asked.data.title, keyIdentifier: identifier, serverId: asked.data.serverId,
                location: nil, done: false, bytes: 0, paused: false, failure: nil,
                meta: asked.data.meta ?? Data("{}".utf8), status: OfflineRecord.active, reason: nil,
                plays: [], captionLanguages: captions, createdAt: t
            )
            store.put(record)
            guard preparing.removeValue(forKey: id) != nil else {
                // remove() was called while it was being prepared: undo it, and tell Wolvy.
                deleteFiles(record)
                store.markDeleted(id)
                maintain(force: true)
                return
            }
            startTask(record, playlist: playlist)
        } catch {
            let failure = toError(error)
            NSLog("[WolvyPlayer] download %@: %@", id, failure.description)
            try? FileManager.default.removeItem(at: Self.keyFile(id))
            try? FileManager.default.removeItem(at: Self.captionDir(id))
            // Wolvy holds a slot for the row it opened: tell it the download is gone.
            if let a = granted {
                store.put(failedRow(video, a))
                maintain(force: true)
            }
            guard let was = preparing.removeValue(forKey: id) else { return }
            let failed = WolvyDownload(videoId: was.videoId, accountId: was.accountId, title: was.title, state: .failed,
                                       percent: 0, bytes: 0, height: nil, expiresAt: nil, error: failure)
            emitFailed(failed, failure)
        }
    }

    /// A deleted record for a row Wolvy opened but the phone never used: its report frees the slot.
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
            return try await OfflineKeyFetch.fetch(identifier: identifier, certificate: certificate, licenceUrl: data.licenceUrl,
                                                   userAgent: userAgent, headers: { data.licenceHeaders() })
        } catch let e as OfflineKeyError {
            if e.network { throw WolvyError(.networkError, "The licence could not be fetched.", reason: "network", detail: e.detail) }
            throw WolvyError(.playbackError, "The licence was refused.", reason: "licence_refused",
                             detail: e.status > 0 ? "HTTP \(e.status): \(e.detail)" : e.detail)
        }
    }

    private func saveCaptions(_ video: WolvyVideo, _ data: WolvyPlaybackData) async -> [String] {
        var saved: [String] = []
        for track in data.captions {
            var request = URLRequest(url: data.captionUrl(video, language: track.language), timeoutInterval: 20)
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            guard let (body, response) = try? await URLSession.shared.data(for: request),
                  let status = (response as? HTTPURLResponse)?.statusCode, (200...299).contains(status) else { continue }
            let file = Self.captionFile(video.videoId, language: track.language)
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? write(body, to: file)) != nil { saved.append(track.language) }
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
        tasks[record.videoId] = task
        progress[record.videoId] = 0
        liveBytes[record.videoId] = 0
        lastEmitted[record.videoId] = nil
        if record.paused { task.suspend() } else { task.resume() }
        emitState(snapshot(record))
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
        } else {
            let updated = store.update(r) { $0.paused = false; $0.failure = nil } ?? r
            restart(updated, hint: video.viewerToken)
        }
    }

    /// A failed or lost download starts over: the CDN token is in the playlist's path, so a fresh
    /// one (`download` with the row, no new licence) and a new task from the start.
    private func restart(_ r: OfflineRecord, hint: String?) {
        Task {
            guard let token = await pickToken(r, hint: hint) else {
                let e = WolvyError(.playbackError, "A viewer token that allows downloads is needed.", reason: "viewer_token_required")
                if let failed = store.update(r, { $0.failure = "viewer_token_required" }) { emitFailed(snapshot(failed), e) }
                return
            }
            do {
                let video = try WolvyVideo(videoId: r.videoId, accountId: r.accountId, viewerToken: token)
                let a = try await ask(video, .init(purpose: "download", deviceId: deviceId, height: nil, downloadId: r.downloadId))
                guard let current = store.get(r.videoId), current.downloadId == r.downloadId, current.isActive else { return }
                if let old = current.location { try? FileManager.default.removeItem(at: Self.mediaUrl(old)) }
                guard let updated = store.update(current, {
                    $0.viewerToken = a.video.viewerToken
                    $0.location = nil
                    $0.bytes = 0
                    $0.failure = nil
                }) else { return }
                startTask(updated, playlist: a.data.playlistUrl(a.video))
            } catch {
                let e = toError(error)
                if let reason = e.reason, Self.gone.contains(reason) {
                    revokeLocal(r, e)
                } else if let failed = store.update(r, { $0.failure = e.reason ?? "network" }) {
                    emitFailed(snapshot(failed), e)
                }
            }
        }
    }

    // MARK: - Renewal

    enum Renewal { case renewed, notDue, noToken, revoked, failed }

    /// Renews the licence of `videoId` if more than half of it is used (or `force`): a fresh key
    /// with no new download, one billed licence at the DRM provider. `hint` is a viewer token to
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
            let a = try await ask(video, .init(purpose: "renew", deviceId: deviceId, height: nil, downloadId: r.downloadId))
            let key = try await fetchKey(identifier: r.keyIdentifier, data: a.data)
            guard let current = store.get(videoId), current.downloadId == r.downloadId, current.isActive else { return .revoked }
            try write(key, to: Self.keyFile(videoId))
            let t = Self.now()
            guard let renewed = store.update(current, {
                $0.licensedAt = t
                $0.seconds = a.grant.seconds
                $0.expiresAt = t + a.grant.seconds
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
            return .failed
        }
    }

    /// A viewer token that allows downloads and lasts at least a minute: `hint`, the kept one, or the provider's.
    private func pickToken(_ r: OfflineRecord, hint: String?) async -> String? {
        func usable(_ t: String?) -> Bool {
            guard let t, !t.isEmpty, TokenClaims.allowsDownload(t) else { return false }
            return TokenClaims.expiresAt(t).map { $0 - Self.now() > 60 } ?? true
        }
        if usable(hint) { return hint }
        if usable(r.viewerToken) { return r.viewerToken }
        guard let provider = providers[r.videoId] ?? tokenProvider,
              let video = try? WolvyVideo(videoId: r.videoId, accountId: r.accountId, viewerToken: r.viewerToken.isEmpty ? "-" : r.viewerToken) else { return nil }
        do {
            guard let t = try await provider(video)?.trimmingCharacters(in: .whitespacesAndNewlines), TokenClaims.allowsDownload(t) else { return nil }
            return t
        } catch {
            NSLog("[WolvyPlayer] download %@: the token provider failed (%@)", r.videoId, Scrub.summary(error))
            return nil
        }
    }

    /// Wolvy says the download is gone: delete the files and key, keep the entry as revoked.
    private func revokeLocal(_ r: OfflineRecord, _ error: WolvyError) {
        NSLog("[WolvyPlayer] download %@: revoked (%@)", r.videoId, error.reason ?? "?")
        tasks.removeValue(forKey: r.videoId)?.cancel()
        progress[r.videoId] = nil
        liveBytes[r.videoId] = nil
        lastEmitted[r.videoId] = nil
        deleteFiles(r)
        guard let revoked = store.update(r, {
            $0.status = OfflineRecord.revoked
            $0.reason = error.reason
            $0.location = nil
            $0.done = false
            $0.bytes = 0
        }) else { return }
        emitFailed(snapshot(revoked), error)
    }

    // MARK: - The report: plays and deletions

    private func online() -> Bool { monitor.currentPath.status == .satisfied }

    private func onNetwork(_ online: Bool) {
        defer { wasOnline = online }
        if online && !wasOnline { maintain(force: false) }
    }

    private func maintain(force: Bool) {
        guard online() else { return }
        let t = ProcessInfo.processInfo.systemUptime
        if !force && t - lastMaintenance < Self.maintenanceGap { return }
        lastMaintenance = t
        Task { await maintainNow() }
    }

    private func maintainNow() async {
        await report()
        for r in store.downloads() where r.isActive && r.done {
            _ = await renew(r.videoId, hint: nil)
        }
    }

    /// Sends ended plays and deletions to `app_offline_sync`, signed per download with its report
    /// key. A play is stored once even if sent twice; a deletion frees the viewer's device slot.
    /// Every active download is in it, with or without plays: the answer gives each one's state,
    /// so a revocation reaches the phone the next time it is online, not only at the next renewal.
    /// This costs no licence.
    private func report() async {
        let due = store.all().filter { r in r.status != OfflineRecord.revoked || r.plays.contains { !$0.open } }
        let byAccount = Dictionary(grouping: due, by: \.accountId)
        for (account, records) in byAccount {
            var start = 0
            while start < records.count {
                let chunk = Array(records[start..<min(start + OfflineRules.syncMaxDownloads, records.count)])
                start += OfflineRules.syncMaxDownloads
                let sent: [(OfflineRecord, [OfflinePlay])] = chunk.map { r in
                    (r, Array(r.plays.filter { !$0.open && $0.seconds > 0 }.prefix(OfflineRules.syncMaxPlays)))
                }
                let entries: [[String: Any]] = sent.map { r, plays in
                    let deleted = r.status == OfflineRecord.deleted
                    return [
                        "download_id": r.downloadId,
                        "deleted": deleted,
                        "plays": plays.map { ["id": $0.id, "started_at": $0.startedAt, "seconds": $0.seconds, "position": $0.position] },
                        "sig": OfflineRules.signature(reportKey: r.reportKey,
                                                      message: OfflineRules.syncMessage(downloadId: r.downloadId, deleted: deleted, plays: plays)),
                    ]
                }
                guard let answer = await postReport(["user_id": account, "downloads": entries]) else { return }
                let results = answer["downloads"] as? [[String: Any]] ?? []
                for (i, item) in sent.enumerated() where i < results.count {
                    settle(item.0, plays: item.1, result: results[i])
                }
            }
        }
    }

    private func postReport(_ body: [String: Any]) async -> [String: Any]? {
        var request = URLRequest(url: source.apiBase.appendingPathComponent("app_offline_sync"), timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        source.baseHeaders.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        request.setValue(deviceId, forHTTPHeaderField: "X-Wolvy-Device")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, response) = try? await URLSession.shared.data(for: request) else {
            NSLog("[WolvyPlayer] downloads: report not sent now (network)")
            return nil
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              WolvyPlaybackData.string(json["status"]) == "success" else {
            NSLog("[WolvyPlayer] downloads: report refused (HTTP %d)", status)
            return nil
        }
        return json
    }

    private func settle(_ r: OfflineRecord, plays: [OfflinePlay], result: [String: Any]) {
        guard let outcome = WolvyPlaybackData.string(result["result"]) else { return }
        let deleted = r.status == OfflineRecord.deleted
        let ids = Set(plays.map(\.id))
        // ok: stored. bad_signature or invalid: they never will be. Either way they go.
        let current = store.update(r) { rec in rec.plays.removeAll { ids.contains($0.id) || (!$0.open && $0.seconds <= 0) } } ?? r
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
    }

    /// The downloaded copy of `video`, or nil to stream. An ended licence is renewed first when
    /// the phone is online; one past half its life is renewed in the background. The stored key
    /// has the last word: when the clock says ended but the phone is offline, it is tried anyway.
    func openLocal(_ video: WolvyVideo, assumeEnded: Bool = false) async -> Local? {
        guard let r = store.get(video.videoId), r.accountId == video.accountId, r.isActive, r.done,
              let location = r.location else { return nil }
        guard FileManager.default.fileExists(atPath: Self.mediaUrl(location).path),
              FileManager.default.fileExists(atPath: Self.keyFile(r.videoId).path) else {
            // Deleted outside the app (Settings → iPhone Storage): download it again.
            if let lost = store.update(r, { $0.done = false; $0.location = nil; $0.failure = "download_missing" }) {
                emitFailed(snapshot(lost), WolvyError(.playbackError, "The downloaded files are missing.", reason: "download_missing"))
            }
            return nil
        }
        let ended = assumeEnded || Self.now() >= r.expiresAt
        if ended {
            if assumeEnded, r.expiresAt > Self.now(), let marked = store.update(r, { $0.expiresAt = Self.now() }) {
                emitState(snapshot(marked))
            }
            let result: Renewal = online() ? await renew(r.videoId, hint: video.viewerToken, force: true) : .failed
            if result == .revoked {
                let reason = store.get(r.videoId)?.reason ?? "download_revoked"
                return .failed(WolvyError(.playbackError, "This download was removed.", reason: reason))
            }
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
            (data, response) = try await URLSession.shared.data(for: request)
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
            guard let id = task.taskDescription, let r = store.get(id), r.isActive, !r.done, tasks[id] == nil else {
                if let id = task.taskDescription, tasks[id] !== task { task.cancel() }
                continue
            }
            tasks[id] = task
            if r.paused { task.suspend() } else if task.state == .suspended { task.resume() }
        }
        if !tasks.isEmpty { startProgressTimer() }
        // A download whose task is gone (the app was closed while it was prepared): it starts over
        // when the app calls download() or resume() again.
        for r in store.downloads() where r.isActive && !r.done && r.failure == nil && tasks[r.videoId] == nil && preparing[r.videoId] == nil {
            store.update(r) { $0.failure = "interrupted" }
        }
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

    fileprivate func finishedTo(_ task: AVAssetDownloadTask, location: URL) {
        guard let id = task.taskDescription, tasks[id] === task, let r = store.get(id), r.isActive else {
            // Removed or replaced meanwhile: don't keep the files.
            try? FileManager.default.removeItem(at: location)
            return
        }
        store.update(r) { $0.location = location.relativePath }
    }

    fileprivate func loaded(_ task: AVAssetDownloadTask, fraction: Double) {
        guard let id = task.taskDescription, tasks[id] === task else { return }
        // The timer sends the event.
        progress[id] = max(progress[id] ?? 0, min(1, max(0, fraction)))
    }

    fileprivate func completed(_ task: URLSessionTask, error: Error?) {
        guard let id = task.taskDescription, let asset = task as? AVAssetDownloadTask, tasks[id] === asset else { return }
        tasks[id] = nil
        lastEmitted[id] = nil
        let received = max(liveBytes.removeValue(forKey: id) ?? 0, asset.countOfBytesReceived)
        guard let r = store.get(id), r.isActive else { return }
        if let error {
            if (error as NSError).domain == NSURLErrorDomain, (error as NSError).code == NSURLErrorCancelled { return }
            let e = toError(error)
            if let failed = store.update(r, { $0.failure = e.reason ?? "network" }) { emitFailed(snapshot(failed), e) }
            return
        }
        let bytes = r.location.map { Self.size(of: Self.mediaUrl($0)) }.flatMap { $0 > 0 ? $0 : nil } ?? max(r.bytes, received)
        guard let done = store.update(r, { $0.done = true; $0.bytes = bytes; $0.paused = false }) else { return }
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

/// `app_render_video` with a purpose, as a playback source, so a download refreshes its token as streaming does.
private struct OfflineAskSource: WolvyPlaybackSource {
    let base: WolvyAppRenderVideoSource
    let ask: WolvyAppRenderVideoSource.OfflineAsk

    func fetch(video: WolvyVideo, sessionId: String?) async throws -> WolvyPlaybackData {
        try await base.fetchOffline(video: video, ask: ask)
    }
}

private final class WeakDownloadListener {
    weak var value: WolvyDownloadListener?
    init(_ value: WolvyDownloadListener) { self.value = value }
}
