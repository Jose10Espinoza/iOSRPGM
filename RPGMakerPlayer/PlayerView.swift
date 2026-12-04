import SwiftUI
import WebKit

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
        // The virtual gamepad / controller bridge (GameInput.swift).
        config.userContentController.addUserScript(WKUserScript(
            source: GameInput.bridgeScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // RPG Maker loads its data files (data/*.json, audio, images)
        // with XHR/fetch from a file:// page. Without these, those
        // requests are blocked and the game never gets past a black
        // screen. These are undocumented WKPreferences keys, but they
        // are the standard approach every local-file game wrapper uses;
        // the fallback if they ever stop working is to serve the game
        // folder over an embedded localhost HTTP server instead.
        config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
        config.preferences.setValue(true, forKey: "allowUniversalAccessFromFileURLs")

        let webView = WKWebView(frame: .zero, configuration: config)
        // The game owns touch input: no scrolling, no bounce, no
        // pull-to-refresh behaviour fighting the game's own gestures.
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsBackForwardNavigationGestures = false
        self.webView = webView
        // Read access is scoped to this game's folder only — the page
        // can load its own files and nothing else on disk.
        webView.loadFileURL(game.indexURL, allowingReadAccessTo: game.folderURL)
    }

    /// One press/release of a virtual or physical button.
    func send(_ button: GameInputButton, pressed down: Bool) {
        webView.evaluateJavaScript(GameInput.javaScript(for: button, pressed: down), completionHandler: nil)
    }

    func reload() {
        loadError = nil
        isLoading = true
        webView.loadFileURL(game.indexURL, allowingReadAccessTo: game.folderURL)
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
            Task { @MainActor in self.player.isLoading = false }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            Task { @MainActor in
                self.player.isLoading = false
                self.player.loadError = error.localizedDescription
            }
        }

        func webView(
            _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error
        ) {
            Task { @MainActor in
                self.player.isLoading = false
                self.player.loadError = error.localizedDescription
            }
        }

        /// A game page is local files only. If anything in it tries to
        /// leave (a plugin link, for example), open it in Safari
        /// instead of navigating the game view away.
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            if let url = navigationAction.request.url, url.scheme != "file" {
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
    @State private var showPad = false
    @State private var showExitConfirm = false

    init(game: GameInfo, onExit: @escaping () -> Void) {
        self.game = game
        self.onExit = onExit
        _player = StateObject(wrappedValue: GamePlayer(game: game))
    }

    var body: some View {
        ZStack {
            GameWebView(player: player)
                .ignoresSafeArea()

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
                    GamepadOverlay(send: { player.send($0, pressed: $1) })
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
        }
        .onDisappear {
            controllers.releaseAll()
            controllers.stop()
            UIApplication.shared.isIdleTimerDisabled = false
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
