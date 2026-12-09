# Changelog

## 1.0.1

Fixes. Nothing in the public API changes.

- **Downloads never run twice.** Retry tapped twice, or `resume()` called at launch before the downloads still running in the background were found again, could start a second download of the same video that pause and remove did not reach. A restart now runs once, and `download` and `resume` of an existing download wait until the running ones are found.
- **Offline plays reach your analytics.** A play left open when the app was closed (the viewer left the app and iOS ended it later) is now closed at the next start and reported. The play is also saved when the app goes to the background. Each play counts only the seconds watched in it, so a replay after the end no longer repeats the earlier count.
- **Plays are reported on Wolvy's clock**, so a phone whose clock is wrong no longer loses them.
- **Reports:** one at a time (`removeAll()` sends one, not one per download); each account's report goes on when another's can't be sent; and a request stays under 240,000 bytes, so a phone with many unsent plays is no longer refused every time.
- **An ended download that can't be renewed streams while online.** With a streaming token (no `allow_download`), or when Wolvy refuses the renewal, the video now streams with the token it was loaded with instead of asking to connect to the internet. Offline, nothing changes.
- **A token's `dl` counts only as Wolvy reads it:** `true` or a whole number of days from 1 to 30. Any other value is no download right, so it is never sent for a renewal (which would revoke the download).
- `list()` is newest first, as on Android.
- `retry()` loads the way the last `load` asked (`preferDownload` kept).
- While streaming, one failure starts one recovery: a second signal of the same error no longer fetches the playback data twice, and nothing plays after the player has failed.
- **App protection:** after a reinstall the app proves itself at once with a new key, instead of playing unproven the first time. A busy or rate-limited answer is tried again after 30 seconds instead of 10 minutes. A device that fails Wolvy's security checks gets `device_not_supported`, as on Android.
- Docs: a viewer token is for one video and one viewer; one complete list of download failure reasons; when offline plays are sent.

## 1.0.0

- **The first stable release.** From here the public API follows semantic versioning: nothing breaks before 2.0.0.
- **Offline downloads.** `WolvyDownloads.shared.download(video, maxHeight:)` downloads one quality (720p by default) with its audio and captions in a background `AVAssetDownloadURLSession`, and `player.load(video)` plays it with or without a connection (`preferDownload: false` streams). The licence is a persistable FairPlay key fetched before any media, so a refused download uses no bandwidth.
- Wolvy decides who may download: offline on for the account (Multi-DRM plans), `allow_download` in the viewer token, a proven app (app protection), and a device limit per viewer. The app names its device (`X-Wolvy-Device`) with an id derived from its Secure Enclave key, which signs the request.
- Licences count from the download and FairPlay enforces the end. The SDK renews it while the phone is online, with a token that allows downloads; `tokenProvider` gives a fresh one. Each play of a downloaded video uses a new key session, so the end date is checked every time.
- Plays of downloaded videos are kept on the phone and sent to Wolvy when online, with deletions; the answer tells the phone of revoked downloads, whose files are then deleted.
- `pause`, `resume`, `remove`, `removeAll`, `list`, `get`, `sync`, `WolvyDownloadListener`, and `handleEventsForBackgroundURLSession` for the app delegate. New reasons: `offline_not_allowed`, `download_not_allowed`, `device_limit`, `download_not_supported`, `download_revoked`, `download_expired`, `download_missing`, `storage_full`.
- `WolvyPlaybackData.title`.
- **App signing with a hardware key.** The SDK makes one P-256 signing key per install in the Secure Enclave (its handle kept in the Keychain, this device only, never synced). App Attest's proof now covers that key, and Wolvy answers a key id with no secret. Every request of a proven app to `app_render_video`, the FairPlay licence server and the download reports is signed by the device key (ECDSA, base64url DER) over the purpose, the key id, the time, a one-time nonce, `X-Wolvy-Device` and SHA-256 of the exact body (and of the licence token): `X-Wolvy-App-Key-Id`, `-Timestamp`, `-Nonce`, `-Signature`. The shared app key and its signatures (`X-Wolvy-Licence-*`) are gone. A device without a Secure Enclave, or an answer that isn't a key id of this kind, plays unproven. Callers that need a key while the app is being proven wait for that one proof instead of starting another.
- The download device id is derived from the device key's public key; the random install id earlier builds kept in `UserDefaults` is no longer used and is removed.
- **A downloaded copy plays only for its viewer:** `load` plays it when the `vid` of the token is the viewer the download was made for; another viewer's token streams. Call `removeAll()` when a viewer signs out.
- `WolvyDownloads.clearTokenProviders()` removes every token provider (the video's own and `tokenProvider`), for wrappers whose JavaScript or Dart side goes away; `remove` and `removeAll` also drop the providers given with those videos.
- **AirPlay and external screens** get no video route while the account's watermark is on (`allowsExternalPlayback = false`), since they would show the picture without it.
- Hardened answer parsing: numbers that are not finite or don't fit are refused instead of trapping, licence ends can't overflow, `server_id` must be one DNS label (else `playback_error`, `bad_answer`), and the session id is percent-encoded in the CDN path. No force-unwrapped addresses: `WolvyPlaybackData.captionUrl(_:language:)` returns `URL?`.
- `print`, `dump` and `po` of `WolvyVideo`, `WolvyPlaybackData`, `WolvyAppRenderVideoSource`, `WolvyPlayer` and `WolvyDownloads` show no token, key id or report key.
- Requests that carry a token use a session with no URL cache, so their addresses are never written to the app's cache database.
- The package ships a privacy manifest (`PrivacyInfo.xcprivacy`): device ID, user ID (the viewer id from the token), coarse location (the country Wolvy derives from the IP address) and product interaction, each linked to the viewer and none used for tracking.
- A download that finished while the app was in the background is no longer discarded when the system reports it before the SDK has reattached the session's tasks.
- **A download stays its viewer's.** It is continued and renewed only with a token whose `vid` is the viewer it was made for: the token played with, the one kept with it, a provider's, or a refreshed one. Another viewer's token is never sent for it, so Wolvy's "not found" to such a token can no longer delete the first viewer's copy. `download` of the video by another viewer, or for another account, deletes the earlier download and reports the deletion to Wolvy, then downloads anew.
- `download`, `remove` and `download` again while the first was still being prepared no longer leaves the video with nothing: each preparation finishes or cleans up only its own, and one that was removed leaves the video's key and captions alone.
- An answer about an older download of a video (removed and downloaded again since) no longer cancels, revokes or deletes the files of the newer one.
- A download restarted after its files went missing fetches its key again first when the key is gone too, instead of downloading media that can't play.
- **A phone whose clock is wrong** no longer fails app protection: the SDK learns Wolvy's time from the app key's answer and signs with it, and renews the key by it.
- App Attest keys are kept per account, so an app that plays videos of two Wolvy accounts no longer attests a new key each time it switches. The one key of earlier versions moves to the account it was attested for.
- The Secure Enclave device key is replaced only when its stored handle is definitely invalid; a failure that may pass plays unproven that time and keeps the key (a new key is a new device id).
- `clearTokenProviders()` also stops requests already under way from calling a provider afterwards.

## 0.2.0

- **App protection.** When the account sets up protection for the app (dashboard: Settings → Apps → Allowed apps → Protection: the Apple team id), the app proves it is genuine before playback with Apple's App Attest. The first time on an install it attests a new key; later times it sends an assertion with that key, kept in the Keychain. Wolvy checks Apple's proof against the team ids listed (App Store builds only, unless the app allows test builds) and answers a 6-hour app key. The SDK signs `app_render_video` and every FairPlay licence request with it, and Wolvy treats the app like Wolvy Player.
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
