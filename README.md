# Wolvy iOS SDK

**1.0.1**, through Swift Package Manager. The [Flutter](https://github.com/Wolvy-Media-Hub/Wolvy-SDK-Flutter) and [React Native](https://github.com/Wolvy-Media-Hub/Wolvy-SDK-React-Native) SDKs use it on iOS.

Plays Wolvy's DRM-protected video (HLS and FairPlay, through AVPlayer) in your own iPhone or iPad app, with the viewer watermark and the account's look, and with the same methods and events as Wolvy's web Player API and the Android SDK.

- iOS 15 and later.
- Your app's bundle id must be on your account's **Allowed apps**, platform iOS (Wolvy dashboard → Settings → Apps). An empty list lets no app play.
- The viewer token is made on **your server**: `POST /v1/videos/{id}/playback-tokens` on the Developer API, or `signViewerToken` in the [PHP](https://github.com/Wolvy-Media-Hub/Wolvy-SDK-PHP) and [Node.js](https://github.com/Wolvy-Media-Hub/Wolvy-SDK-Node) SDKs. Nothing secret goes into the app.

## Install

Xcode → File → Add Package Dependencies → `https://github.com/Wolvy-Media-Hub/Wolvy-SDK-iOS`, product **WolvyPlayer**. Or in `Package.swift`:

```swift
.package(url: "https://github.com/Wolvy-Media-Hub/Wolvy-SDK-iOS", from: "1.0.1")
```

## Use

```swift
import WolvyPlayer

final class LessonViewController: UIViewController, WolvyPlayerListener {
    private let player = WolvyPlayer()           // asks wolvy.net/api/app_render_video with your bundle id
    private let playerView = WolvyPlayerView()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.addSubview(playerView)              // lay it out at 16:9
        playerView.player = player
        player.addListener(self)                 // kept weakly, like a delegate
        try? player.load(WolvyVideo(videoId: videoId, accountId: accountId, viewerToken: viewerTokenFromYourServer))
    }

    func onProgress(_ progress: WolvyProgress) {
        if progress.percent >= 90 { markLessonComplete() }   // seconds actually watched, each once
    }

    func onError(_ error: WolvyError) { print(error.code.rawValue, error.reason ?? "") }

    deinit { /* player.release() when the screen goes away */ }
}
```

In SwiftUI, wrap `WolvyPlayerView` in a `UIViewRepresentable` and keep the `WolvyPlayer` in your model (the sample app shows how). `WolvyVideo.fromEmbedUrl(embedUrl)` reads the three values from the `embed_url` that `POST /v1/videos/{id}/playback-tokens` returns.

### Short viewer tokens (recommended)

A viewer token is for one video and one viewer, and plays it until it expires, so keep it short (for example 10 minutes) and give the player a way to get a fresh one from your server:

```swift
let video = try WolvyVideo(videoId: id, accountId: account, viewerToken: tokenFromYourServer) { video in
    try await myApi.freshViewerToken(for: video.videoId)    // signed on your server
}
try player.load(video)
```

The player asks for a fresh token before it talks to Wolvy when the one it has expires within a minute (it reads the expiry from the token; only Wolvy verifies it), and once more if Wolvy refuses the token. Without a provider, the token must outlive the viewing: a reload after an error needs it again. Tokens never appear in `WolvyError` messages or details, and `print`, `dump` and `po` show `WolvyVideo`, `WolvyPlaybackData`, `WolvyPlayer` and `WolvyDownloads` without them. Requests that carry a token use a session with no URL cache.

## What it does for you

| | |
|---|---|
| FairPlay | HLS with one FairPlay key for the whole ladder: the certificate and the licence come from Wolvy (the licence token stays inside the SDK) |
| Screen capture | iOS keeps FairPlay video out of screenshots, screen recordings and mirroring by itself: the picture is black there. `onScreenCaptureChange` tells you when capture starts if you want to react too |
| AirPlay | While the account's watermark is on, the player turns off external playback (`allowsExternalPlayback = false`): AirPlay and external screens would show the video without the watermark, which your app draws on the phone. AirPlay can then only mirror the screen, where FairPlay video is black. Without the watermark, AirPlay works as usual |
| Quality | AVPlayer adapts to the network; `setQuality` sets a ceiling (as in Safari) |
| Recovery | A network drop is ridden out by AVPlayer. A licence or CDN token that ran out, or a longer outage: fresh playback data for the same session, then playback resumes at the same position, up to 3 times (counted again after a minute of good playback) |
| Analytics | Every media address carries the playback session id, so watch time and usage appear in your dashboard as for the web player |
| Watermark | The verified viewer id from the token, static or moving, inside the picture, as set in the dashboard |
| Captions | Fetched and drawn by the SDK (WebVTT); `onCaptionCue` gives the text for apps that draw their own |
| Chapters | Marks on the seek bar; `player.videoInfo` has chapters and highlights |
| Look | The account's player colour; quality, captions and speed in a menu. `playerView.showControls = false` for a bare view with your own controls |
| Fullscreen | The button reports `onFullscreenChange(true/false)`; your app changes the layout (the same player can move to another `WolvyPlayerView`, and playback goes on) |

## App protection

Set it up once per app in the dashboard (Settings → Apps → Allowed apps → Protection): enter your Apple team id. There's nothing to code, and no capability to add.

The SDK then proves the app before playback with Apple's App Attest, and Wolvy checks Apple's proof against your team id. A copy signed by anyone else is refused, and only App Store builds are proven unless you allow test builds (TestFlight, Xcode) for your own testing. A proven app plays like Wolvy Player. Without the setup, or when the proof fails, the app plays as before, unless you turn on "Only allow apps that prove they are genuine". `WolvyState.attested` tells you which applies.

The proof also covers a signing key the SDK makes once per install in the phone's Secure Enclave (kept in the Keychain, this device only; the key itself never leaves the hardware). Wolvy answers a key id and no secret, and every request of a proven app (playback data, each FairPlay licence, the download reports) is signed by that key over the exact request, the time and a one-time nonce: traffic read off the phone can't be replayed or used to sign as the app. A device without a Secure Enclave (the simulator) plays unproven.

## Offline downloads

A viewer downloads a video in your app and watches it without a connection until its licence ends. The video stays encrypted with FairPlay in the app's storage (removed with the app) and plays only on that iPhone or iPad. Wolvy decides who may download, never the app:

- **Your account** turns offline on in the dashboard (every Multi-DRM plan) and sets how many days a download plays (7 by default, up to 30) and how many devices a viewer may hold downloads on (2 by default).
- **Your server** allows it per viewer: `allow_download: true` (or a whole number of days, 1 to 30) on `POST /v1/videos/{id}/playback-tokens`.
- **Only proven apps** download: set up app protection first (above). A copy signed by someone else is refused (`attestation_required`). The device a download counts on is the one whose Secure Enclave key signed it.

Downloads go on in the background. Pass the system's background call on from your app delegate, so a download that finishes while your app is closed is recorded (in SwiftUI, through `@UIApplicationDelegateAdaptor`):

```swift
func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                 completionHandler: @escaping () -> Void) {
    if WolvyDownloads.shared.handleEventsForBackgroundURLSession(identifier, completionHandler: completionHandler) { return }
    completionHandler()
}
```

```swift
let downloads = WolvyDownloads.shared
// Renewals need a fresh token that allows downloads when the one kept with the download has expired.
downloads.tokenProvider = { video in try await myServer.viewerToken(video.videoId, download: true) }
downloads.addListener(self)   // a WolvyDownloadListener; kept weakly
try downloads.download(WolvyVideo(videoId: videoId, accountId: accountId, viewerToken: tokenWithAllowDownload))   // 720p by default

// Later, online or not: the downloaded copy plays.
try player.load(WolvyVideo(videoId: videoId, accountId: accountId, viewerToken: anyToken))
```

| | |
|---|---|
| `download(_:maxHeight:)` | The tallest quality at or under `maxHeight` (`WolvyDownloads.defaultMaxHeight`, 720) and its audio and captions. The licence is fetched first, so a refused download uses no bandwidth. Calling it again for the same viewer continues a stopped download or renews a due licence; for another viewer (the token's `vid`) or account, the earlier download is deleted and the video downloaded anew. Throws `download_not_supported` in the simulator, where FairPlay doesn't run |
| `pause(_:)`, `resume(_:)` | By video id |
| `remove(_:)`, `removeAll()` | Deletes the files and the key, and tells Wolvy (now or when next online), which frees the viewer's device; the token provider given with the video goes too. **Call `removeAll()` when the viewer signs out** |
| `clearTokenProviders()` | Removes every token provider: those given with downloads' videos and `tokenProvider`. Call it when the code that registered the providers goes away (a React Native JavaScript reload, a Flutter engine that detaches), then register new ones. Requests already under way call none of the old ones afterwards |
| `list()`, `get(_:)` | `list()` is newest first. `WolvyDownload`: `state` (`queued`, `downloading`, `paused`, `downloaded`, `expired`, `revoked`, `failed`), `percent`, `bytes`, `height`, `expiresAt`, `error` |
| `sync()` | Sends offline plays, deletes revoked downloads and renews due licences. The SDK also does it at start, when the network comes back and when a play of a downloaded video ends (the video ends, another one is loaded or the player is released) |
| Events (`WolvyDownloadListener`) | `onDownloadProgress`, `onDownloadState`, `onDownloadFailed(_:error:)`, `onDownloadRemoved(_:)`, on the main thread |
| Playing | `player.load(video)` plays the downloaded copy when there is one for the same viewer (the `vid` in `video`'s token is the viewer it was downloaded for), with or without a connection; another viewer's token streams. `load(video, preferDownload: false)` streams |

- **Licence time** counts from the download (or the last renewal), played or not, and FairPlay itself enforces the end. While the phone is online, the SDK renews it by itself with a token that allows downloads and is for the download's viewer (its `vid`): the one the video is played with, the one kept with the download while it is valid, or `tokenProvider`'s. Another viewer's token is never used for it, so `tokenProvider` may return the token of whoever is signed in. An active viewer never sees an expiry; a phone that stays offline past the end gets `download_expired` until it is online again. Online, a copy whose licence ended and can't be renewed (no token that allows downloads, or Wolvy refuses) streams instead, with the token `load` was given.
- **Revocation:** when you remove a viewer's downloads (dashboard, or `DELETE /v1/viewers/{viewer_id}/downloads`), or the viewer may no longer download, the SDK finds it the next time the phone is online (it asks at start, when the network comes back and when a play ends) and deletes the files (`revoked`). A phone that never comes online keeps playing until its licence ends: that is the limit of offline DRM everywhere.
- **Analytics:** a download is not a view. Plays of a downloaded video are kept on the phone and sent once they end, when it is online. A play still going when the app is closed is saved every 15 seconds and when the app goes to the background, and sent after the next start.
- **iPhone Storage:** iOS lists downloaded videos under your app in Settings → General → iPhone Storage, where the viewer can delete them. The SDK then reports `download_missing`; `download` fetches it again.
- **Failure reasons:** `offline_not_allowed`, `download_not_allowed`, `device_limit`, `attestation_required`, `viewer_token_required`, `download_not_supported`, `licence_refused`, `storage_full`, `network`, `interrupted`, `download_failed`, `download_missing`, `download_expired`, `download_revoked`, `download_not_found`, `video_not_found`.

## API

The web Player API's names, so the same code ideas work in every Wolvy SDK. Call on the main thread (the player is `@MainActor`). Methods throw `WolvyError`.

| Methods | Notes |
|---|---|
| `load(_:autoplay:preferDownload:)` | Apps only: starts a video (`video` may carry a token provider). A downloaded copy plays unless `preferDownload` is false |
| `play()`, `pause()` | |
| `seek(_:)` | Returns the time jumped to; `not_ready` before the length is known |
| `mute()`, `unmute()`, `setVolume(_:)` | 0 to 1 |
| `setPlaybackRate(_:)` | 0.5, 0.75, 1, 1.25, 1.5 or 2 |
| `setQuality(_:)` | A height from `getQualities().available` (a ceiling); nil = automatic |
| `setCaptions(_:)` | A language from `getCaptions().available`; nil = off |
| `currentTime`, `duration`, `paused`, `isMuted`, `volume`, `playbackRate` | Properties |
| `getState()`, `getQualities()`, `getCaptions()`, `getProgress()` | |
| `retry()` | Apps only: after an error |
| `release()` | The web `destroy()` |

| Events (`WolvyPlayerListener`) | |
|---|---|
| `onReady`, `onPlay`, `onPause`, `onEnded`, `onSeeked` | |
| `onTimeUpdate(_:duration:)` | About 4 times a second while playing |
| `onProgress(_:)` | Share of the video's seconds played, each counted once, with one decimal: the same numbers as the web and Android |
| `onVolumeChange`, `onRateChange`, `onQualityChange`, `onCaptionsChange`, `onFullscreenChange` | |
| `onError(_:)` | `error.code` is one of the web codes: `network_error`, `playback_error`, `device_not_supported`, `not_ready`, `invalid_argument`, `destroyed`, `failed`; `error.reason` is the server's code (`app_not_allowed`, `viewer_token_required`, `update_required`…) or the device's (`licence_refused`, `network`, `playback_failed`) |
| `onCaptionCue(_:)` | The caption text to show now, for apps that draw their own captions |
| `onScreenCaptureChange(_:)` | iOS only: the screen started or stopped being recorded or mirrored |

## Another source of playback data

`WolvyPlayer(source:)` takes any `WolvyPlaybackSource`. The default, `WolvyAppRenderVideoSource`, posts to `https://wolvy.net/api/app_render_video` with `X-Wolvy-Platform: ios`, `X-Wolvy-App-Id` (the bundle id) and `X-Wolvy-SDK: wolvy-ios/<version>`. A source answers with `WolvyPlaybackData.fromJSON(_:)` from an answer of the same shape; it refuses an answer whose `server_id` is not one DNS label (1 to 63 letters, digits or `-`), and numbers that are not finite.

## Privacy manifest

The package ships `PrivacyInfo.xcprivacy`: no tracking and no tracking domains. It declares four collected data types, each linked to the viewer and none used for tracking:

- **Device ID** (app functionality): the id derived from the install's Secure Enclave key, sent with downloads and their reports (`X-Wolvy-Device`).
- **User ID** (app functionality, analytics): the viewer id from your viewer token, which Wolvy keeps with each playback session and download.
- **Coarse location** (app functionality, analytics): Wolvy derives the country from the request's IP address, for the account's country rules and the session statistics. The SDK reads no location itself.
- **Product interaction** (app functionality, analytics): the playback analytics.

It also declares the required-reason APIs it uses: user defaults (`CA92.1`, to remove an id earlier builds kept) and the system boot time (`35F9.1`, to time events within the app). Xcode adds it to your app's privacy report.

## Build

Xcode 16 or later:

```bash
xcodebuild -scheme WolvyPlayer -destination 'platform=iOS Simulator,name=iPhone 17' test
```

`Sample/` is a small SwiftUI app that plays the `embed_url` you paste, downloads it (Download, Remove, List, Sync; Stream skips the downloaded copy) and logs every event (also to the device log); add `net.wolvy.player.sample` (platform iOS) to a test account's Allowed apps. Its Xcode project is generated from `Sample/project.yml` with [XcodeGen](https://github.com/yonaskolb/XcodeGen). FairPlay plays on real iPhones and iPads only, not in the simulator.

Other Wolvy SDKs: [web](https://github.com/Wolvy-Media-Hub/Wolvy-SDK) · [PHP](https://github.com/Wolvy-Media-Hub/Wolvy-SDK-PHP) · [Node.js](https://github.com/Wolvy-Media-Hub/Wolvy-SDK-Node) · [Android](https://github.com/Wolvy-Media-Hub/Wolvy-SDK-Android) · [Flutter](https://github.com/Wolvy-Media-Hub/Wolvy-SDK-Flutter) · [React Native](https://github.com/Wolvy-Media-Hub/Wolvy-SDK-React-Native)

## Licence

Apache License 2.0 ([LICENSE](LICENSE)).
