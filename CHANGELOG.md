# Changelog

## 1.0.0

- **The first stable release.** From here the public API follows semantic versioning: nothing breaks before 2.0.0.
- **Offline downloads.** `WolvyDownloads.shared.download(video, maxHeight:)` downloads one quality (720p by default) with its audio and captions in a background `AVAssetDownloadURLSession`, and `player.load(video)` plays it with or without a connection (`preferDownload: false` streams). The licence is a persistable FairPlay key fetched before any media, so a refusal costs no bandwidth.
- Wolvy decides who may download: offline on for the account (Multi-DRM plans), `allow_download` in the viewer token, a proven app (app protection), and a device limit per viewer. The app sends this install's id (`X-Wolvy-Device`).
- Licences count from the download and FairPlay enforces the end. The SDK renews it while the phone is online, with a token that allows downloads; `tokenProvider` gives a fresh one. Each play of a downloaded video uses a new key session, so the end date is checked every time.
- Plays of downloaded videos are kept on the phone and sent to Wolvy when online, with deletions; the answer tells the phone of revoked downloads, whose files are then deleted.
- `pause`, `resume`, `remove`, `removeAll`, `list`, `get`, `sync`, `WolvyDownloadListener`, and `handleEventsForBackgroundURLSession` for the app delegate. New reasons: `offline_not_allowed`, `download_not_allowed`, `device_limit`, `download_not_supported`, `download_revoked`, `download_expired`, `download_missing`, `storage_full`.
- `WolvyPlaybackData.title`.

## 0.2.0

- **App protection.** When the account sets up protection for the app (dashboard: Settings → Protection → Allowed apps → Protection: the Apple team id), the app proves it is genuine before playback with Apple's App Attest. The first time on an install it attests a new key; later times it sends an assertion with that key, kept in the Keychain. Wolvy checks Apple's proof against the team ids listed (App Store builds only, unless the app allows test builds) and answers a 6-hour app key. The SDK signs `app_render_video` and every FairPlay licence request with it, and Wolvy treats the app like Wolvy Player.
- Without the setup, or when the proof fails (no App Attest on the device, a refusal), the app plays unproven, as in 0.1.0, unless the account only allows proven apps. New error reasons: `attestation_required`, `app_not_genuine`, `attestation_failed`.
- `WolvyState.attested` and `WolvyPlaybackData.attested`. `WolvyAppRenderVideoSource(appProtection: false)` turns it off.

## 0.1.0

First release of the Wolvy iOS SDK (Swift Package Manager, product `WolvyPlayer`).

- `WolvyPlayer` and `WolvyPlayerView` on AVPlayer: Wolvy's HLS with FairPlay through `wolvy.net/api/app_render_video`, with the app's bundle id checked against the account's Allowed apps (platform iOS).
- FairPlay with `AVContentKeySession`: the certificate and the licence from Wolvy; the licence token never leaves the SDK.
- The CDN's path form with the playback session id, so analytics see every viewing.
- The web Player API's methods, events and error codes; `load` and `retry` for apps; `onCaptionCue`, and `onScreenCaptureChange` on iOS.
- Short viewer tokens: `WolvyVideo` takes an async token provider, asked before a token expires and once if Wolvy refuses it. Tokens are removed from error details.
- Recovery: fresh playback data and a resume at the same position after a licence or CDN token ran out or a longer outage (3 times, counted again after a minute of good playback).
- Viewer watermark (static or moving), WebVTT captions, chapter marks, the account's player colour, a quality (ceiling), captions and speed menu, and a bare view without controls.
- iOS 15 and later. Apache License 2.0.
