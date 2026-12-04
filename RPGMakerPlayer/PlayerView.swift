import SwiftUI
import WebKit

/// Append-only debug log the user can send us when a game crashes on
/// boot: Documents/iOSRPGM-debug.log (NOT inside Games/, so it is
/// visible in the Files app next to the Games folder). Kept to the
/// last ~200 lines so it never grows unbounded. Logging never throws
/// and never affects play — every failure here is swallowed.
enum DebugLog {
    static let fileName = "iOSRPGM-debug.log"
    private static let maxLines = 200

    static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(fileName)
    }

    static func read() -> String {
        if let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty {
            return text
        }
        return "No log file yet — the app hasn't written one."
    }

    static func log(_ message: String) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let line = "\(formatter.string(from: Date())) \(message)"
        do {
            var lines: [String] = []
            if let existing = try? String(contentsOf: url, encoding: .utf8) {
                lines = existing.components(separatedBy: .newlines)
            }
            lines.append(line)
            let kept = lines.filter { !$0.isEmpty }.suffix(maxLines)
            try kept.joined(separator: "\n").appending("\n")
                .write(to: url, atomically: true, encoding: .utf8)
        } catch {
            // Never let logging break the game.
        }
    }
}

/// Owns the single WKWebView that plays one game.
///
/// Saves: the configuration uses `WKWebsiteDataStore.default()` — the
/// shared, persistent data store — and nothing in this app ever clears
/// it. RPG Maker MV/MZ save to `localStorage`, which WebKit persists in
/// that store, so saves survive quitting the game, quitting the app,
/// and updating the app. Do NOT switch this to `.nonPersistent()`, and
/// do NOT call `WKWebsiteDataStore.removeData(...)` anywhere: either
/// would silently wipe every game's saves.
final class GamePlayer: ObservableObject {
    let game: GameInfo
    let webView: WKWebView
    @Published var isLoading = true
    @Published var loadError: String?
    /// Fill-scaling zoom factor (1 when Fit, or when the canvas
    /// hasn't been measured yet). Measured from the game's own
    /// canvas rect vs the window — see GameWebView.Coordinator.
    @Published var fillScale: CGFloat = 1

    /// Localhost server serving this game's folder. Kept alive for
    /// the whole player session — stopping it would kill the page.
    private let server: LocalGameServer
    /// Receives the game's JS errors via the "rpgConsole" message
    /// handler. Kept alive here (the user content controller also
    /// retains it) for the whole player session.
    private let consoleHandler = RPGConsoleHandler()
    /// The http://127.0.0.1:<port>/index.html URL the game loads
    /// from, once the server is up. Nil while starting / if the
    /// server failed (then loadFileURL is the fallback).
    private var baseURL: URL?

    init(game: GameInfo) {
        self.game = game
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webpagePreferences = WKWebpagePreferences()
        webpagePreferences.allowsContentJavaScript = true
        config.defaultWebpagePreferences = webpagePreferences
        // Games play their own audio/video on their own schedule — no
        // tap-to-play gate.
        config.mediaTypesRequiringUserActionForPlayback = []
        // The game's own JS errors, forwarded to the debug log
        // (GameConsole). Injected BEFORE the bridge script so it is
        // in place before any game script runs.
        config.userContentController.add(consoleHandler, name: "rpgConsole")
        config.userContentController.addUserScript(WKUserScript(
            source: GameConsole.script,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // The virtual gamepad / controller bridge (GameInput.swift).
        // Before it: the ogg audio decoder + shim (GameAudio.swift).
        // The engine ships .ogg audio only and WebKit on iOS cannot
        // decode Vorbis, so without this every track is silent. The
        // decoder is a vendored WASM file loaded from the bundle; if
        // it is missing, the shim safely does nothing and audio stays
        // exactly as it was. Verified in a JS harness on the VM (see
        // GameAudio.swift) — playback on device is still unproven.
        if let decoderSource = GameAudio.decoderScript {
            config.userContentController.addUserScript(WKUserScript(
                source: decoderSource,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
        } else {
            DebugLog.log("ogg decoder resource missing from bundle — audio stays silent")
        }
        config.userContentController.addUserScript(WKUserScript(
            source: GameAudio.shimScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        config.userContentController.addUserScript(WKUserScript(
            source: GameInput.bridgeScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // NO private-API KVC calls on WKPreferences here. The old
        // code set allowFileAccessFromFileURLs /
        // allowUniversalAccessFromFileURLs via setValue(forKey:);
        // on iOS 27 that can throw NSUnknownKeyException and crash
        // the whole app the moment a game is tapped — before any
        // log line, which is exactly the build 11 crash. Instead the
        // game is served over http://127.0.0.1 by LocalGameServer,
        // where XHR/fetch to the same origin just works.

        let webView = WKWebView(frame: .zero, configuration: config)
        // The game owns touch input: no scrolling, no bounce, no
        // pull-to-refresh behaviour fighting the game's own gestures.
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsBackForwardNavigationGestures = false
        self.webView = webView

        // Serve the folder holding index.html (the game root — root
        // index.html, or www/ when that's the layout).
        let gameRoot = game.indexURL.deletingLastPathComponent()
        let server = LocalGameServer(root: gameRoot)
        self.server = server
        logAudioInventory(root: gameRoot)
        DebugLog.log("player created game=\"\(game.title)\" folder=\"\(game.folderName)\" index=\"\(game.indexURL.path)\"")
        server.start { [weak self] port in
            guard let self else { return }
            guard let port else {
                // No free localhost port (shouldn't happen): fall back
                // to loading the file directly. XHR from file:// may
                // be blocked, but a black screen beats a crash.
                DebugLog.log("http server failed — falling back to loadFileURL")
                self.webView.loadFileURL(self.game.indexURL, allowingReadAccessTo: self.game.folderURL)
                return
            }
            let url = URL(string: "http://127.0.0.1:\(port)/index.html")!
            self.baseURL = url
            DebugLog.log("loading game over http url=\"\(url.absoluteString)\"")
            self.webView.load(URLRequest(url: url))
        }
    }

    func stopServer() {
        consoleHandler.flushRepeatSummary()
        DebugLog.log("http server stopping game=\"\(game.title)\"")
        server.stop()
    }

    /// One-line summary of what is actually on disk for the two
    /// audio files the build 12 log showed 404ing (audio/bgm/
    /// 悲しみを越えて.m4a and audio/se/文字响声_1_键盘.m4a), plus how
    /// many files each audio folder holds. Answers, without anyone
    /// having to browse Japanese filenames in Files, whether the
    /// game ships .m4a at all, ships only .ogg, or still has the
    /// encrypted .rpgmvm the decrypter should have handled.
    private func logAudioInventory(root: URL) {
        let fm = FileManager.default
        func extensionsPresent(dir: String, base: String) -> [String] {
            let folder = root.appendingPathComponent(dir)
            guard let files = try? fm.contentsOfDirectory(atPath: folder.path) else { return [] }
            return files
                .filter { $0.hasPrefix(base + ".") }
                .map { String($0.dropFirst(base.count + 1)) }
                .sorted()
        }
        func fileCount(in dir: String) -> String {
            guard let files = try? fm.contentsOfDirectory(
                atPath: root.appendingPathComponent(dir).path
            ) else { return "folder missing" }
            return "\(files.count) files"
        }
        let bgm = extensionsPresent(dir: "audio/bgm", base: "悲しみを越えて")
        let se = extensionsPresent(dir: "audio/se", base: "文字响声_1_键盘")
        DebugLog.log(
            "audio inventory bgm/悲しみを越えて.* = \(bgm.isEmpty ? "none" : bgm.joined(separator: ","))"
            + " (audio/bgm: \(fileCount(in: "audio/bgm")));"
            + " se/文字响声_1_键盘.* = \(se.isEmpty ? "none" : se.joined(separator: ","))"
            + " (audio/se: \(fileCount(in: "audio/se")))"
        )
    }

    /// One press/release of a virtual or physical button.
    func send(_ button: GameInputButton, pressed down: Bool) {
        webView.evaluateJavaScript(GameInput.javaScript(for: button, pressed: down), completionHandler: nil)
    }

    func reload() {
        loadError = nil
        isLoading = true
        DebugLog.log("reload tapped game=\"\(game.title)\"")
        if let baseURL {
            DebugLog.log("loading game over http url=\"\(baseURL.absoluteString)\"")
            webView.load(URLRequest(url: baseURL))
        } else {
            DebugLog.log("loadFileURL started index=\"\(game.indexURL.path)\"")
            webView.loadFileURL(game.indexURL, allowingReadAccessTo: game.folderURL)
        }
    }
}

/// SwiftUI wrapper around the player's web view.
struct GameWebView: UIViewRepresentable {
    @ObservedObject var player: GamePlayer

    func makeCoordinator() -> Coordinator { Coordinator(player: player) }

    func makeUIView(context: Context) -> WKWebView {
        let webView = player.webView
        webView.navigationDelegate = context.coordinator
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let player: GamePlayer

        init(player: GamePlayer) { self.player = player }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            DebugLog.log("didFinish navigation")
            Task { @MainActor in self.player.isLoading = false }
            measureFillScale(in: webView)
            // Auto backup saves (Settings): snapshot localStorage
            // now, before this session's play overwrites anything.
            // A failure only logs — it never blocks the game.
            if AppSettings.shared.autoBackupSaves {
                Task {
                    await SaveBackupManager.backupForGame(self.player.game, from: webView)
                }
            }
        }

        /// Fill scaling: the engine letterboxes its canvas inside
        /// the window (bars on the sides or top/bottom). Measure the
        /// canvas rect vs the window and work out the zoom that
        /// would make the canvas cover the screen. Fit ignores it;
        /// Fill applies it as a centred scaleEffect (see PlayerView).
        /// Retries once after 2s — the canvas may not exist yet at
        /// didFinish for a slow-loading game.
        private func measureFillScale(in webView: WKWebView) {
            let js = """
            (function () {
              var c = document.querySelector('canvas');
              if (!c) return null;
              var r = c.getBoundingClientRect();
              if (!r.width || !r.height) return null;
              return JSON.stringify({ cw: r.width, ch: r.height,
                ww: window.innerWidth, wh: window.innerHeight });
            })();
            """
            let measure: () -> Void = {
                webView.evaluateJavaScript(js) { [weak self] result, _ in
                    guard let self,
                          let text = result as? String,
                          let data = text.data(using: .utf8),
                          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Double],
                          let cw = json["cw"], let ch = json["ch"],
                          let ww = json["ww"], let wh = json["wh"],
                          cw > 0, ch > 0, ww > 0, wh > 0 else { return }
                    let factor = max(ww / cw, wh / ch)
                    // Sanity: never shrink, never zoom more than 3x.
                    let clamped = min(max(factor, 1), 3)
                    Task { @MainActor in self.player.fillScale = clamped }
                }
            }
            measure()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { measure() }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            DebugLog.log("didFail navigation error=\"\(error.localizedDescription)\" (\( (error as NSError).domain) \((error as NSError).code))")
            Task { @MainActor in
                self.player.isLoading = false
                self.player.loadError = error.localizedDescription
            }
        }

        func webView(
            _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error
        ) {
            DebugLog.log("didFailProvisionalNavigation error=\"\(error.localizedDescription)\" (\( (error as NSError).domain) \((error as NSError).code))")
            Task { @MainActor in
                self.player.isLoading = false
                self.player.loadError = error.localizedDescription
            }
        }

        /// The web content process died (most commonly the OS killed
        /// it for memory — a heavy game can do this on boot). The app
        /// itself did not crash, so do NOT leave a blank screen: show
        /// the error UI with Try Again, and log it so the cause can
        /// be diagnosed from the debug log.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            DebugLog.log("webContentProcessDidTerminate — game process stopped (often out of memory)")
            Task { @MainActor in
                self.player.isLoading = false
                self.player.loadError = "The game process stopped — this usually means it ran out of memory. Try reloading, and if it keeps happening, tell Kairi at what point it stops."
            }
        }

        /// The game is served from http://127.0.0.1 by the embedded
        /// server (or, as a fallback, from file://). Anything else
        /// leaving (a plugin link, for example) opens in Safari
        /// instead of navigating the game view away.
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            if let url = navigationAction.request.url {
                if url.scheme == "about" || url.scheme == "file" { decisionHandler(.allow); return }
                if url.scheme == "http" && (url.host == "127.0.0.1" || url.host == "localhost") {
                    decisionHandler(.allow)
                    return
                }
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        }
    }
}

/// Full-screen player: the game fills the screen, with a minimal top
/// bar (back / reload / gamepad toggle) and the optional on-screen pad.
struct PlayerView: View {
    let game: GameInfo
    let onExit: () -> Void

    @StateObject private var player: GamePlayer
    @StateObject private var controllers = GameControllerManager()
    @ObservedObject private var settings = AppSettings.shared
    @State private var showPad = false
    @State private var showExitConfirm = false
    /// When this session started, for the play-time counter.
    @State private var sessionStartedAt: Date?

    init(game: GameInfo, onExit: @escaping () -> Void) {
        self.game = game
        self.onExit = onExit
        // Log BEFORE GamePlayer is created: in build 11 the first
        // log line was inside GamePlayer.init, after the WKWebView
        // setup — so a crash in that setup left no log at all.
        DebugLog.log("opening game \"\(game.title)\" folder=\"\(game.folderName)\"")
        _player = StateObject(wrappedValue: GamePlayer(game: game))
    }

    var body: some View {
        ZStack {
            GameWebView(player: player)
                .ignoresSafeArea()
                // Fill scaling: zoom the letterboxed canvas to cover
                // the screen (factor measured from the game's own
                // canvas). Fit leaves the web view untouched.
                .scaleEffect(settings.scaling == .fill ? player.fillScale : 1)
                .clipped()

            // "Touch game while pad is open" off: the pad takes over
            // the screen — taps anywhere except the pad buttons and
            // the top bar are swallowed instead of reaching the game.
            // Sits above the web view but below the top bar + pad.
            if showPad && !settings.touchWithPad {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {}
                    .ignoresSafeArea()
            }

            if player.isLoading {
                ProgressView()
                    .progressViewStyle(.circular)
                    .controlSize(.large)
            }

            if let error = player.loadError {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle)
                    Text("This game didn't load")
                        .font(.headline)
                    Text(error)
                        .font(.caption)
                        .multilineTextAlignment(.center)
                    Button("Try Again") { player.reload() }
                        .buttonStyle(.borderedProminent)
                }
                .padding()
                .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 16))
                .padding()
            }

            VStack {
                topBar
                Spacer()
                if showPad {
                    GamepadOverlay(
                        send: { player.send($0, pressed: $1) },
                        scale: settings.padSize,
                        opacity: settings.padOpacity,
                        hapticsEnabled: settings.hapticsEnabled
                    )
                    .padding(.bottom, 8)
                }
            }
        }
        .statusBarHidden()
        .confirmationDialog("Leave this game?", isPresented: $showExitConfirm) {
            Button("Leave Game", role: .destructive) { onExit() }
            Button("Stay", role: .cancel) {}
        } message: {
            // Saves happen when the game itself saves (save points /
            // save menu), not on exit — leaving is always safe.
            Text("Your saves are kept. Leaving just closes the game.")
        }
        .onAppear {
            controllers.onInput = { button, pressed in player.send(button, pressed: pressed) }
            controllers.start()
            UIApplication.shared.isIdleTimerDisabled = true
            sessionStartedAt = Date()
            showPad = settings.autoActivatePad
            // Auto-rotate off: lock to landscape while a game is open.
            AppDelegate.orientationLock = settings.autoRotate ? .all : .landscape
        }
        .onDisappear {
            if let started = sessionStartedAt {
                AppSettings.addPlayTime(Date().timeIntervalSince(started), for: game.folderName)
                sessionStartedAt = nil
            }
            DebugLog.log("player disappeared game=\"\(game.title)\"")
            player.stopServer()
            controllers.releaseAll()
            controllers.stop()
            UIApplication.shared.isIdleTimerDisabled = false
            AppDelegate.orientationLock = .all
        }
    }

    private var topBar: some View {
        HStack {
            Button { showExitConfirm = true } label: {
                Image(systemName: "chevron.left")
            }
            Text(game.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Spacer()
            if let name = controllers.controllerName {
                Label(name, systemImage: "gamecontroller.fill")
                    .font(.caption)
            }
            Button { player.reload() } label: {
                Image(systemName: "arrow.clockwise")
            }
            Button { showPad.toggle() } label: {
                Image(systemName: showPad ? "gamecontroller.fill" : "gamecontroller")
            }
            // The toggle icon alone is a ~24pt tap target over the
            // web view — Jose had to long-hold it to open the pad.
            // Give it a full 44x44 hit area.
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .font(.title3)
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }
}
