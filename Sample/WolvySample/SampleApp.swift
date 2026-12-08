import os
import SwiftUI
import UIKit
import WolvyPlayer

@main
struct WolvySampleApp: App {
    @UIApplicationDelegateAdaptor(SampleAppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

/// Passes the download session's background events to the SDK, so a download that finished while
/// the app was closed is recorded.
final class SampleAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        if WolvyDownloads.shared.handleEventsForBackgroundURLSession(identifier, completionHandler: completionHandler) { return }
        completionHandler()
    }
}

/// Owns the player and logs every event, as an app would.
@MainActor
final class SampleModel: ObservableObject, WolvyPlayerListener, WolvyDownloadListener {
    struct Line: Identifiable {
        let id = UUID()
        let text: String
    }

    let player = WolvyPlayer()
    /// Public text, so a remote device cloud's device log shows it (NSLog's text shows there as `<private>`).
    private static let logger = Logger(subsystem: "net.wolvy.player.sample", category: "sample")
    @Published var log: [Line] = []
    @Published var fullscreen = false

    init() {
        player.addListener(self)
        WolvyDownloads.shared.addListener(self)
        say("WolvyPlayer \(WolvyPlayer.sdkVersion), iOS \(UIDevice.current.systemVersion), app \(Bundle.main.bundleIdentifier ?? "?")")
        say("signed by \(Self.signingTeam())")
    }

    /// The team that signed this copy, from its provisioning profile: what app protection must
    /// list (remote device clouds re-sign uploaded apps with their own team).
    private static func signingTeam() -> String {
        guard let plist = profile() else { return "no provisioning profile (App Store or simulator)" }
        let teams = (plist["TeamIdentifier"] as? [String])?.joined(separator: ",") ?? "?"
        return "team \(teams), profile \(plist["Name"] as? String ?? "?")"
    }

    private static func profile() -> [String: Any]? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"), let end = text.range(of: "</plist>") else { return nil }
        return (try? PropertyListSerialization.propertyList(from: Data(text[start.lowerBound..<end.upperBound].utf8), format: nil)) as? [String: Any]
    }

    /// Plays the video: the downloaded copy when there is one, unless `stream`.
    func play(embedUrl: String, stream: Bool = false) {
        do {
            let video = try WolvyVideo.fromEmbedUrl(embedUrl)
            let local = !stream && WolvyDownloads.shared.get(video.videoId)?.state == .downloaded
            say("load \(video)\(stream ? " (stream)" : local ? " (the downloaded copy)" : "")")
            try player.load(video, preferDownload: !stream)
        } catch {
            say("✗ \(error.localizedDescription)")
        }
    }

    // Offline downloads: the embed_url's viewer token must allow downloads (allow_download).

    func download(embedUrl: String) {
        do {
            let video = try WolvyVideo.fromEmbedUrl(embedUrl)
            say("download \(video.videoId)")
            try WolvyDownloads.shared.download(video)
        } catch {
            say("✗ \(error.localizedDescription)")
        }
    }

    func remove(embedUrl: String) {
        guard let video = try? WolvyVideo.fromEmbedUrl(embedUrl) else { say("✗ paste an embed_url"); return }
        say("remove \(video.videoId)")
        WolvyDownloads.shared.remove(video.videoId)
    }

    func listDownloads() {
        let all = WolvyDownloads.shared.list()
        say("downloads: \(all.count)")
        all.forEach { say("  " + describe($0)) }
    }

    func sync() {
        say("sync")
        WolvyDownloads.shared.sync()
    }

    private func describe(_ d: WolvyDownload) -> String {
        let ends = d.expiresAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            .map { DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .medium) } ?? "-"
        let mb = String(format: "%.1f MB", Double(d.bytes) / 1_000_000)
        return "\(d.videoId) \(d.state.rawValue) \(d.percent) % \(mb) \(d.height.map { "\($0)p" } ?? "") ends \(ends)"
            + (d.error.map { " (\($0.reason ?? $0.code.rawValue))" } ?? "")
    }

    func say(_ text: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let line = "\(formatter.string(from: Date())) \(text)"
        Self.logger.log("[WolvySample] \(line, privacy: .public)")   // also in the device log (remote device clouds show it)
        log.append(Line(text: line))
    }

    func copyLog() { UIPasteboard.general.string = log.map(\.text).joined(separator: "\n") }

    // WolvyPlayerListener
    func onReady(_ state: WolvyState) {
        say("ready: \(String(format: "%.1f", state.duration)) s, \(state.attested ? "app proven (app protection)" : "app not proven")")
    }
    func onPlay(_ currentTime: Double) { say("play at \(String(format: "%.1f", currentTime))") }
    func onPause(_ currentTime: Double) { say("pause at \(String(format: "%.1f", currentTime))") }
    func onEnded() { say("ended") }
    func onSeeked(_ currentTime: Double) { say("seeked \(String(format: "%.1f", currentTime))") }
    func onProgress(_ progress: WolvyProgress) {
        if Int(progress.percent * 10) % 50 == 0 { say("progress \(progress.percent) % (\(progress.seconds) s)") }
    }
    func onVolumeChange(_ volume: Float, muted: Bool) { say("volume \(volume) muted \(muted)") }
    func onRateChange(_ playbackRate: Float) { say("rate \(playbackRate)") }
    func onQualityChange(_ q: WolvyQualities) {
        say("quality \(q.available) selected \(q.selected.map(String.init) ?? "auto") playing \(q.playing.map(String.init) ?? "-")")
    }
    func onCaptionsChange(_ active: String?) { say("captions \(active ?? "off")") }
    func onFullscreenChange(_ fullscreen: Bool) {
        say("fullscreen \(fullscreen)")
        self.fullscreen = fullscreen
    }
    func onError(_ error: WolvyError) { say("✗ \(error.code.rawValue) \(error.reason ?? "") \(error.message) \(error.detail ?? "")") }
    func onScreenCaptureChange(_ captured: Bool) { say(captured ? "screen capture started" : "screen capture stopped") }

    // WolvyDownloadListener
    private var lastPercent: [String: Int] = [:]
    func onDownloadProgress(_ d: WolvyDownload) {
        let step = Int(d.percent) / 10
        guard lastPercent[d.videoId] != step else { return }
        lastPercent[d.videoId] = step
        say("⇣ " + describe(d))
    }
    func onDownloadState(_ d: WolvyDownload) { say("⇣ " + describe(d)) }
    func onDownloadFailed(_ d: WolvyDownload, error: WolvyError) {
        say("⇣ ✗ \(d.videoId) \(error.reason ?? error.code.rawValue) \(error.message) \(error.detail ?? "")")
    }
    func onDownloadRemoved(_ videoId: String) { say("⇣ removed \(videoId)") }
}

/// WolvyPlayerView in SwiftUI.
struct PlayerSurface: UIViewRepresentable {
    let player: WolvyPlayer
    let fullscreen: Bool

    func makeUIView(context: Context) -> WolvyPlayerView {
        let view = WolvyPlayerView()
        view.player = player
        return view
    }

    func updateUIView(_ view: WolvyPlayerView, context: Context) {
        view.isFullscreen = fullscreen
    }
}

struct ContentView: View {
    @StateObject private var model = SampleModel()
    @State private var embedUrl = ""

    var body: some View {
        Group {
            if model.fullscreen {
                // The same player, in a new layout: playback goes on.
                PlayerSurface(player: model.player, fullscreen: true)
                    .ignoresSafeArea()
                    .statusBarHidden()
            } else {
                VStack(spacing: 10) {
                    PlayerSurface(player: model.player, fullscreen: false)
                        .aspectRatio(16 / 9, contentMode: .fit)
                    TextField("Paste an embed_url", text: $embedUrl)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .font(.footnote)
                    HStack {
                        Button("Load") { model.play(embedUrl: embedUrl) }.buttonStyle(.borderedProminent)
                        Button("Stream") { model.play(embedUrl: embedUrl, stream: true) }.buttonStyle(.bordered)
                        Button("Seek +30 s") { _ = try? model.player.seek(model.player.currentTime + 30) }.buttonStyle(.bordered)
                        Spacer()
                        Button("Copy log") { model.copyLog() }.buttonStyle(.bordered)
                    }
                    HStack {
                        Button("Download") { model.download(embedUrl: embedUrl) }.buttonStyle(.bordered)
                        Button("Remove") { model.remove(embedUrl: embedUrl) }.buttonStyle(.bordered)
                        Button("List") { model.listDownloads() }.buttonStyle(.bordered)
                        Button("Sync") { model.sync() }.buttonStyle(.bordered)
                        Spacer()
                    }
                    .font(.footnote)
                    List(model.log.reversed()) { line in
                        Text(line.text).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                    }
                    .listStyle(.plain)
                }
                .padding()
            }
        }
        .background(Color.black.opacity(model.fullscreen ? 1 : 0))
    }
}
