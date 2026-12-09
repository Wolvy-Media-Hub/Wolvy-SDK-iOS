import Foundation

/// Where a download stands.
public enum WolvyDownloadState: String, Sendable {
    /// Waiting: being prepared (the licence is fetched first), or waiting for the network.
    case queued
    case downloading
    /// Paused by the app (``WolvyDownloads/pause(_:)``).
    case paused
    /// Complete: plays with or without a connection until its licence ends.
    case downloaded
    /// Its licence has ended and the phone has not been online to renew it.
    case expired
    /// Wolvy removed it (the account, the Developer API, or the right to download ended); its
    /// files are deleted.
    case revoked
    /// It stopped; see `error`. ``WolvyDownloads/download(_:maxHeight:)`` again starts it over.
    case failed
}

/// One download, as ``WolvyDownloads/list()`` and the events give it.
public struct WolvyDownload: Equatable, Sendable {
    public let videoId: String
    public let accountId: Int64
    /// The video's title, when Wolvy sent one.
    public let title: String?
    public let state: WolvyDownloadState
    /// 0 to 100.
    public let percent: Double
    /// Bytes on the phone (an estimate while downloading).
    public let bytes: Int64
    /// The height of the downloaded quality, e.g. 720.
    public let height: Int?
    /// When the licence ends (Unix seconds), by the phone's clock. FairPlay keeps its own count.
    public let expiresAt: Int64?
    /// Why it failed or was revoked.
    public let error: WolvyError?
}

/// Download events. All on the main thread. The downloads keep listeners weakly: keep a reference
/// to yours.
///
/// Reasons a download fails or is refused (``WolvyError/reason``): `offline_not_allowed` (offline
/// is off for the account, or its plan isn't Multi-DRM), `download_not_allowed` (the viewer token
/// has no `allow_download`), `device_limit` (the viewer has downloads on too many devices),
/// `attestation_required` (only a proven app may download: set up app protection),
/// `viewer_token_required` (no token that allows downloads for a restart), `download_not_supported`,
/// `licence_refused`, `storage_full`, `network`, `interrupted` (the app was closed while the download
/// was prepared: `download` or `resume` starts it again), `download_failed`, `download_missing` (the
/// files were deleted, for example in iPhone Storage), `download_expired`, `download_revoked`,
/// `download_not_found`, `video_not_found`.
@MainActor
public protocol WolvyDownloadListener: AnyObject {
    /// About every second while downloading.
    func onDownloadProgress(_ download: WolvyDownload)
    /// The state changed (queued, downloading, paused, downloaded, expired, revoked), or the
    /// licence was renewed (a new `expiresAt`).
    func onDownloadState(_ download: WolvyDownload)
    func onDownloadFailed(_ download: WolvyDownload, error: WolvyError)
    /// ``WolvyDownloads/remove(_:)`` finished: the files and the key are gone.
    func onDownloadRemoved(_ videoId: String)
}

public extension WolvyDownloadListener {
    func onDownloadProgress(_ download: WolvyDownload) {}
    func onDownloadState(_ download: WolvyDownload) {}
    func onDownloadFailed(_ download: WolvyDownload, error: WolvyError) {}
    func onDownloadRemoved(_ videoId: String) {}
}
