import Foundation
import ObjectiveC
import WebKit

/// Backs up RPG Maker save data.
///
/// Saves live in the web view's localStorage, scoped to the
/// localhost origin (http://127.0.0.1:8123) — NOT in the game
/// folder, and NOT per game: every game shares the same origin, so
/// the backup is always a snapshot of the whole localStorage (all
/// games' saves together). Backups are plain JSON files under
/// Documents/Saves/<game>/ (per-game, taken when a game starts) or
/// Documents/Saves/AllGames/ (Backup All Saves from the library).
/// A backup never deletes or modifies anything in localStorage.
///
/// How it reads localStorage: the game's own web view for the
/// per-game backup (after the page loads), or a throwaway hidden
/// WKWebView pointed at the same localhost origin for Backup All
/// Saves (the server answers any path — even a 404 body is a
/// document from that origin, so localStorage is readable).
/// A failure only ever logs — it never blocks playing.
enum SaveBackupManager {
    static var savesDirectory: URL {
        GameLibrary.documentsDirectory.appendingPathComponent("Saves")
    }

    /// Snapshot of localStorage from a web view that is already on
    /// the game origin. Nil when there is nothing to back up (empty
    /// localStorage) or the read fails.
    static func snapshot(from webView: WKWebView) async -> String? {
        let json = try? await webView.evaluateJavaScript("JSON.stringify(window.localStorage)")
        guard let text = json as? String, !text.isEmpty, text != "{}" else { return nil }
        return text
    }

    /// Write one snapshot to Documents/Saves/<subfolder>/<timestamp>.json.
    /// Returns the file URL, or nil on failure.
    @discardableResult
    static func writeBackup(_ json: String, subfolder: String) -> URL? {
        let fm = FileManager.default
        let folder = savesDirectory.appendingPathComponent(subfolder)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let stamp = ISO8601DateFormatter().string(from: Date())
                .replacingOccurrences(of: ":", with: "-")
            let url = folder.appendingPathComponent("saves-\(stamp).json")
            try json.write(to: url, atomically: true, encoding: .utf8)
            DebugLog.log("save backup written \"\(url.lastPathComponent)\" folder=\"\(subfolder)\"")
            return url
        } catch {
            DebugLog.log("save backup failed folder=\"\(subfolder)\" error=\"\(error.localizedDescription)\"")
            return nil
        }
    }

    /// Back up the current localStorage, for the game that just
    /// started (called from the player's didFinish). The snapshot
    /// is taken before this session's play, so if the session
    /// overwrites a save, the previous state is on disk.
    static func backupForGame(_ game: GameInfo, from webView: WKWebView) async {
        guard let json = await snapshot(from: webView) else { return }
        writeBackup(json, subfolder: game.folderName)
    }

    /// Backup All Saves from the library: spin up a throwaway
    /// localhost server (same origin as the player, so the same
    /// localStorage), load any page from it in a hidden web view,
    /// read localStorage, write the backup, stop the server.
    /// Throws only a short message for the UI; details go to the log.
    /// MainActor: every WKWebView touch (init, delegate, load) is
    /// main-actor-isolated, and this whole function is web-view work.
    @MainActor
    static func backupAll() async throws -> URL {
        let server = LocalGameServer(root: GameLibrary.gamesDirectory)
        let port = await withCheckedContinuation { (continuation: CheckedContinuation<UInt16?, Never>) in
            server.start { continuation.resume(returning: $0) }
        }
        guard let port else {
            server.stop()
            throw NSError(domain: "RPGMakerPlayer", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Couldn't start the local server to read saves."])
        }
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let url = URL(string: "http://127.0.0.1:\(port)/__iosrpgm_blank__")!
        // Load the page, then read localStorage from it. The server
        // answers this path with a 404 body, which is still a
        // document from the game origin — localStorage is readable.
        // The continuation must resume exactly once, whichever fires
        // first (load done, or the 10s give-up timer).
        let loaded = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = OnceBool()
            let delegate = BackupNavigationDelegate {
                if once.take() { continuation.resume(returning: true) }
            }
            webView.navigationDelegate = delegate
            // Keep the delegate alive until it fires.
            objc_setAssociatedObject(webView, "backupDelegate", delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            webView.load(URLRequest(url: url))
            // Give up after 10s rather than hanging the sheet.
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                if once.take() { continuation.resume(returning: false) }
            }
        }
        defer { server.stop() }
        guard loaded, let json = await snapshot(from: webView) else {
            throw NSError(domain: "RPGMakerPlayer", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "No save data found to back up — play a game and save at a save point first."])
        }
        guard let file = writeBackup(json, subfolder: "AllGames") else {
            throw NSError(domain: "RPGMakerPlayer", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Couldn't write the backup file."])
        }
        return file
    }
}

/// Navigation delegate that fires exactly once, on finish or
/// failure — a 404 body still counts as a finished load, which is
/// what the backup read needs.
private final class BackupNavigationDelegate: NSObject, WKNavigationDelegate {
    private let onDone: () -> Void
    private var done = false

    init(onDone: @escaping () -> Void) { self.onDone = onDone }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish() }

    private func finish() {
        guard !done else { return }
        done = true
        onDone()
    }
}

/// Tiny once-flag so a continuation is never resumed twice. Both
/// users (the navigation delegate and the give-up timer) run on the
/// main thread, so there is no real race — @unchecked Sendable just
/// says so to the @Sendable closures that capture it.
private final class OnceBool: @unchecked Sendable {
    private var taken = false
    func take() -> Bool {
        guard !taken else { return false }
        taken = true
        return true
    }
}
