import Foundation

/// Where playback data comes from. The default, ``WolvyAppRenderVideoSource``, asks
/// `https://wolvy.net/api/app_render_video`.
public protocol WolvyPlaybackSource: Sendable {
    /// Returns playback data for `video`.
    ///
    /// - Parameter sessionId: set when the player asks again during the same viewing (a fresh
    ///   licence or CDN token after an error); send it back so the viewing stays one session.
    /// - Throws: ``WolvyError`` when the video cannot be played.
    func fetch(video: WolvyVideo, sessionId: String?) async throws -> WolvyPlaybackData
}

/// The SDK's own source: `POST {apiBase}/app_render_video` as an iOS app, with the app's bundle id.
/// The bundle id must be on the account's Allowed apps (Settings → Apps, platform iOS).
///
/// With `appProtection` (the default), it also proves the app is genuine when the account has set
/// up app protection for it (the dashboard's Protection panel: the Apple team id), with Apple's
/// App Attest, for a signing key kept in the phone's Secure Enclave. A proven app signs its
/// requests with that key and is treated like Wolvy Player. Without the setup, or when the proof
/// fails (or the device has no Secure Enclave), it plays unproven, as before, unless the account
/// only allows proven apps. Downloads need a proven app.
public struct WolvyAppRenderVideoSource: WolvyPlaybackSource {
    /// The bundle id sent as X-Wolvy-App-Id.
    public let appId: String
    /// The SDK's name and version, sent as X-Wolvy-SDK (the wrappers send their own).
    public let sdk: String
    public let apiBase: URL
    let session: URLSession
    let attestor: AppAttestor?
    let clock: @Sendable () -> Int64

    public init(appId: String = Bundle.main.bundleIdentifier ?? "",
                sdk: String = "wolvy-ios/\(WolvyPlayer.sdkVersion)",
                apiBase: URL = WolvyPlaybackData.defaultApiBase,
                appProtection: Bool = true) {
        let attestor = appProtection ? Self.sharedAttestor(appId: appId, sdk: sdk, apiBase: apiBase) : nil
        self.init(appId: appId, sdk: sdk, apiBase: apiBase, session: WolvyNetwork.session, attestor: attestor)
    }

    /// One attestor per app id, SDK and API address for the whole process: the player, every
    /// other player and the downloads share its app keys, so the app proves itself once per run
    /// (each proof is a round trip, and after the first launch an assertion).
    private static let attestorLock = NSLock()
    nonisolated(unsafe) private static var attestors: [String: AppAttestor] = [:]

    private static func sharedAttestor(appId: String, sdk: String, apiBase: URL) -> AppAttestor {
        let key = "\(appId)|\(sdk)|\(apiBase.absoluteString)"
        attestorLock.lock()
        defer { attestorLock.unlock() }
        if let found = attestors[key] { return found }
        let made = AppAttestor(appId: appId, sdk: sdk, apiBase: apiBase, service: AppleAppAttest(),
                               store: KeychainAttestKeyStore(appId: appId), post: wolvyPostForm())
        attestors[key] = made
        return made
    }

    init(appId: String, sdk: String, apiBase: URL, session: URLSession, attestor: AppAttestor? = nil,
         clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970) }) {
        self.appId = appId
        self.sdk = sdk
        self.apiBase = apiBase
        self.session = session
        self.attestor = attestor
        self.clock = clock
    }

    public func fetch(video: WolvyVideo, sessionId: String?) async throws -> WolvyPlaybackData {
        try await withKeyRetry { try await once(video: video, sessionId: sessionId, ask: nil) }
    }

    /// A download (`purpose` download or renew): the device key's id in `X-Wolvy-Device`, and for
    /// a download the height and, to continue one, its download id.
    struct OfflineAsk: Sendable {
        let purpose: String
        let height: Int?
        let downloadId: Int64?
    }

    func fetchOffline(video: WolvyVideo, ask: OfflineAsk) async throws -> WolvyPlaybackData {
        try await withKeyRetry { try await once(video: video, sessionId: nil, ask: ask) }
    }

    /// Wolvy no longer takes the app key, or its signature's time (the phone's clock moved since
    /// the key came): prove the app again, once, which also learns Wolvy's clock again.
    private func withKeyRetry(_ call: () async throws -> WolvyPlaybackData) async throws -> WolvyPlaybackData {
        do {
            return try await call()
        } catch let error as WolvyError where attestor != nil && (error.reason == "app_key_expired" || error.reason == "app_key_invalid") {
            await attestor?.invalidate()
            return try await call()
        }
    }

    /// The headers every SDK request to Wolvy carries.
    var baseHeaders: [String: String] {
        ["X-Wolvy-Platform": "ios", "X-Wolvy-App-Id": appId, "X-Wolvy-SDK": sdk]
    }

    private func once(video: WolvyVideo, sessionId: String?, ask: OfflineAsk?) async throws -> WolvyPlaybackData {
        let key = await attestor?.keyFor(video.accountId)
        if ask != nil, key == nil {
            // Downloads need a proven app, whose device key signs the request (the server says the same).
            if let refusal = await attestor?.refusal() { throw refusal }
            throw WolvyError(.playbackError, "This app couldn't verify itself. Downloads need a verified app.", reason: "attestation_required")
        }
        var request = URLRequest(url: apiBase.appendingPathComponent("app_render_video"), timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("ios", forHTTPHeaderField: "X-Wolvy-Platform")
        request.setValue(appId, forHTTPHeaderField: "X-Wolvy-App-Id")
        request.setValue(sdk, forHTTPHeaderField: "X-Wolvy-SDK")
        var fields = [
            "user_id=\(video.accountId)",
            "video_id=\(WolvyPlaybackData.encode(video.videoId))",
            "vt=\(WolvyPlaybackData.encode(video.viewerToken))",
        ]
        if let sessionId, !sessionId.isEmpty { fields.append("session_id=\(WolvyPlaybackData.encode(sessionId))") }
        if let ask {
            fields.append("purpose=\(WolvyPlaybackData.encode(ask.purpose))")
            if let height = ask.height { fields.append("height=\(height)") }
            if let id = ask.downloadId { fields.append("download_id=\(id)") }
        }
        // The exact bytes sent are the bytes signed.
        let form = Data(fields.joined(separator: "&").utf8)
        request.httpBody = form
        if let key {
            do {
                // A download names the device whose key signs it.
                let headers = try key.signer(clock: clock).headers(.render, body: form, deviceHeader: ask != nil ? key.device.deviceId : nil)
                headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
            } catch {
                if ask != nil { throw WolvyError(.playbackError, "The download request could not be signed.", reason: "attestation_required") }
                NSLog("[WolvyPlayer] app_render_video could not be signed; asking unproven (%@)", Scrub.summary(error))
            }
        }

        let body: Data
        let status: Int
        do {
            let (data, response) = try await session.data(for: request)
            body = data
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
        } catch {
            throw WolvyError(.networkError, "Could not reach Wolvy.", reason: "network", detail: Scrub.summary(error))
        }
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            throw WolvyError(status >= 500 ? .networkError : .failed, "Wolvy answered HTTP \(status) without JSON.", reason: "http_\(status)")
        }
        guard WolvyPlaybackData.string(json["status"]) == "success" else {
            let code = WolvyPlaybackData.string(json["code"]).flatMap { $0.isEmpty ? nil : $0 }
            // The account only allows proven apps, and Wolvy refused this app's proof: say why.
            if code == "attestation_required", let refusal = await attestor?.refusal() { throw refusal }
            throw WolvyError.fromServer(status: status, serverCode: code, message: WolvyPlaybackData.string(json["message"]))
        }
        var data = try WolvyPlaybackData.fromJSON(json, apiBase: apiBase)
        if let key, data.attested {
            data.signer = key.signer(clock: clock)
        }
        return data
    }

    /// `POST {api}/app_offline_sync` for `accountId` with `body` (the exact JSON), signed by the
    /// device key (purpose `sync`) with `X-Wolvy-Device`. Nil when the app is not proven: Wolvy
    /// takes download reports from proven apps only.
    func syncRequest(accountId: Int64, body: Data, userAgent: String) async -> URLRequest? {
        guard let key = await attestor?.keyFor(accountId) else { return nil }
        var request = URLRequest(url: apiBase.appendingPathComponent("app_offline_sync"), timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        baseHeaders.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        do {
            let headers = try key.signer(clock: clock).headers(.sync, body: body, deviceHeader: key.device.deviceId)
            headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        } catch {
            NSLog("[WolvyPlayer] downloads: the report could not be signed (%@)", Scrub.summary(error))
            return nil
        }
        request.httpBody = body
        return request
    }

    /// Wolvy's clock minus the phone's, from the app key for `accountId`; nil when the app is not
    /// proven for the account (Wolvy then takes no download report).
    func clockOffset(accountId: Int64) async -> Int64? {
        await attestor?.keyFor(accountId)?.clockOffset
    }

    /// Wolvy no longer takes the app key: the next request proves the app again.
    func invalidateKey() async {
        await attestor?.invalidate()
    }
}

/// `print`, `dump` and `po` show the source without its app keys.
extension WolvyAppRenderVideoSource: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "WolvyAppRenderVideoSource(appId: \(appId), sdk: \(sdk), apiBase: \(apiBase.absoluteString))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["appId": appId, "sdk": sdk, "apiBase": apiBase, "appProtection": attestor != nil], displayStyle: .struct)
    }
}

/// Asks the source, refreshing the viewer token through the video's provider when it is about to
/// expire, and once more when the server refuses it. Returns the video with the token that
/// worked, so the next reload uses it.
struct PlaybackFetcher {
    /// Refresh when the token has this little time left: covers the request and a slow network.
    static let refreshMargin: Int64 = 60

    let source: WolvyPlaybackSource

    static func needsRefresh(_ video: WolvyVideo, now: Int64) -> Bool {
        guard video.tokenProvider != nil, let exp = video.tokenExpiresAt else { return false }
        return exp - now <= refreshMargin
    }

    func fetch(_ video: WolvyVideo, sessionId: String?, now: Int64) async throws -> (WolvyVideo, WolvyPlaybackData) {
        var current = video
        var refreshed = false
        if Self.needsRefresh(current, now: now) {
            current = try await refresh(current)
            refreshed = true
        }
        do {
            return (current, try await source.fetch(video: current, sessionId: sessionId))
        } catch let error as WolvyError {
            guard error.reason == "viewer_token_required", current.tokenProvider != nil, !refreshed else { throw error }
            current = try await refresh(current)
            return (current, try await source.fetch(video: current, sessionId: sessionId))
        }
    }

    private func refresh(_ video: WolvyVideo) async throws -> WolvyVideo {
        guard let provider = video.tokenProvider else { return video }
        let token: String?
        do {
            token = try await provider(video)
        } catch {
            throw WolvyError(.networkError, "A fresh viewer token could not be fetched.",
                             reason: "token_provider_failed", detail: Scrub.summary(error))
        }
        guard let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WolvyError(.playbackError, "No fresh viewer token was given.", reason: "viewer_token_required")
        }
        return try video.withToken(token)
    }
}
