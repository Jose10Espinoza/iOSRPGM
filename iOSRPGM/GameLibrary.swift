import Foundation

/// MV or MZ, detected from the game's own files. Both are HTML5 games and
/// play the same way in the web view; the badge is informational, and
/// "unknown" still plays as long as an index.html was found.
enum GameEngine: String {
    case mv
    case mz
    case unknown

    var displayName: String {
        switch self {
        case .mv: return "MV"
        case .mz: return "MZ"
        case .unknown: return "?"
        }
    }
}

/// One imported game on disk: Documents/Games/<folderName>/.
struct GameInfo: Identifiable, Equatable {
    /// Folder name under Documents/Games. This is the stable identity:
    /// two games can share a display title, but never a folder.
    let folderName: String
    var title: String
    var engine: GameEngine

    var id: String { folderName }

    var folderURL: URL {
        GameLibrary.gamesDirectory.appendingPathComponent(folderName)
    }

    /// The folder the game actually runs from (root index.html's
    /// folder, or www/ when that's the layout) — the folder the
    /// localhost server serves, and where js/plugins.js lives.
    var rootURL: URL {
        indexURL.deletingLastPathComponent()
    }

    /// The entry point the web view loads. Root index.html first, then
    /// www/index.html — a folder dropped in by hand via the Files app
    /// often keeps the deploy layout (game/www/index.html), while the
    /// ZIP importer flattens www/ to the root, so both must work.
    var indexURL: URL {
        let root = folderURL.appendingPathComponent("index.html")
        if FileManager.default.fileExists(atPath: root.path) { return root }
        return folderURL.appendingPathComponent("www/index.html")
    }
}

/// Owns the on-disk library: Documents/Games/<game>/.
///
/// Scanning (not a database) is the source of truth, so the library can
/// never drift from what's actually on disk — deleting a folder in Files
/// just makes the game disappear from the list on next refresh.
final class GameLibrary: ObservableObject {
    @Published private(set) var games: [GameInfo] = []
    @Published var isImporting = false
    @Published var importError: String?
    /// Live import progress, set by the import task (extraction /
    /// decryption / audio conversion). The overlay in LibraryView
    /// reads these; empty phase means "just importing".
    @Published var importPhase = ""
    @Published var importFile = ""
    @Published var importDone = 0
    @Published var importTotal = 0
    /// Live rate + ETA for the audio-conversion phase
    /// ("12.3 files/s · ~4 min left"); empty outside conversion
    /// or until enough files have finished to estimate it.
    @Published var importDetail = ""

    func resetImportProgress() {
        importPhase = ""
        importFile = ""
        importDone = 0
        importTotal = 0
        importDetail = ""
    }

    static var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var gamesDirectory: URL {
        documentsDirectory.appendingPathComponent("Games")
    }

    init() {
        ensureDocuments()
        refresh()
    }

    /// Make sure Documents/Games/ exists — and with it, the app's folder
    /// in the Files app — even before any import has succeeded. The
    /// plist keys (UIFileSharingEnabled / LSSupportsOpeningDocumentsInPlace)
    /// expose Documents in Files, but Files only shows the app's folder
    /// once Documents actually exists on disk, and it never existed
    /// before because it was only created as a side effect of a
    /// successful ZIP import. Also leaves a short README in Documents
    /// (not inside Games/) explaining how to drop games in by hand.
    func ensureDocuments() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.gamesDirectory, withIntermediateDirectories: true)
        // Create the debug log on launch, not only when a game is
        // opened: in build 11 the log was first written inside
        // GamePlayer.init, so a crash before that left no log file
        // at all — which is why Jose "cant find a log".
        DebugLog.log("app launched — Documents ready")
        // Build 35: the app disappeared from the Files app even
        // though build 34's IPA was verified to contain
        // UIFileSharingEnabled=true. Prove the flags at RUNTIME
        // instead of assuming: if they are present in the
        // running app's own Info.plist, the cause is iOS Files
        // not re-indexing after the reinstall (Jose-side fix:
        // force-quit Files, reopen, Browse → On My iPhone →
        // iOSRPGM; or restart the phone), and the in-app View
        // Logs share is the workaround. If a flag is absent
        // here despite being in the IPA, the project.pbxproj
        // PlistBuddy Run Script phase ("Inject
        // UIFileSharingEnabled") is the suspect — Xcode 26 is
        // known to strip UIFileSharingEnabled from the generated
        // plist, and that phase is the existing countermeasure.
        let info = Bundle.main.infoDictionary ?? [:]
        func plistFlag(_ key: String) -> String {
            if let value = info[key] as? Bool { return value ? "true" : "false" }
            if let value = info[key] as? NSNumber { return value.boolValue ? "true" : "false" }
            return "missing"
        }
        DebugLog.log("files keys: UIFileSharingEnabled=\(plistFlag("UIFileSharingEnabled")) LSSupportsOpeningDocumentsInPlace=\(plistFlag("LSSupportsOpeningDocumentsInPlace")) Documents=\(Self.documentsDirectory.path)")
        let readme = Self.documentsDirectory.appendingPathComponent("README.txt")
        guard !fm.fileExists(atPath: readme.path) else { return }
        let text = """
        iOSRPGM — your games live here.

        Drop an extracted RPG Maker MV or MZ game folder into the Games/
        folder (the folder with index.html in it, or with a www/ folder
        holding index.html), then open the app — it picks the game up
        automatically. Or import a ZIP from inside the app with the +
        button, and choose "Import Folder" for a folder you already
        extracted in Files.

        Do not rename game folders by hand: saves are tied to the folder
        location, so renaming a folder orphans its saves.
        """
        try? text.write(to: readme, atomically: true, encoding: .utf8)
    }

    /// Re-scan Documents/Games. Safe to call after an import or a delete,
    /// or when the app returns to the foreground (folders may have been
    /// added or removed in Files while it was backgrounded).
    func refresh() {
        let fm = FileManager.default
        let dir = Self.gamesDirectory
        guard let folders = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else {
            games = []
            return
        }
        var found: [GameInfo] = []
        for folder in folders {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else { continue }
            // Accept index.html at the folder root OR in www/ — the
            // latter is the layout of a folder dropped in by hand.
            guard Self.gameRoot(for: folder) != nil else { continue }
            found.append(GameInfo(
                folderName: folder.lastPathComponent,
                title: Self.title(for: folder),
                engine: Self.engine(for: folder)
            ))
        }
        games = found.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    func delete(_ game: GameInfo) {
        try? FileManager.default.removeItem(at: game.folderURL)
        // The custom cover lives outside the game folder, so it
        // would otherwise orphan — remove it with the game. Same
        // for the plugin-compatibility records (build 27).
        GameCover.removeCustomCover(for: game)
        PluginCompatibilityStore.clear(game: game)
        GameHealthStore.clear(game: game)
        // Build 147: the translation state lives outside the game
        // folder too (the data-en/ folder goes away with the game
        // itself, but the state file does not).
        GameTranslationStore.clear(game: game)
        refresh()
    }

    /// Build 77: delete the game AND its saves and backups
    /// (Documents/Saves/<folder>/, which holds profiles and
    /// backups). The plain delete() keeps saves so a re-import
    /// brings them back; this one is the destructive "Delete Game"
    /// from the long-press menu. Also clears the favorite flag
    /// (a deleted game can't stay favorited). The global
    /// Saves-All-*.zip backups are NOT per-game and are left
    /// alone.
    func deleteCompletely(_ game: GameInfo) {
        try? FileManager.default.removeItem(at: game.folderURL)
        try? FileManager.default.removeItem(at: SaveStore.gameSavesDir(for: game))
        GameCover.removeCustomCover(for: game)
        PluginCompatibilityStore.clear(game: game)
        GameHealthStore.clear(game: game)
        AppSettings.shared.removeFavorite(game.folderName)
        // Build 147: same as the plain delete — the translation
        // state lives outside the game folder.
        GameTranslationStore.clear(game: game)
        // Build 80: a deleted game leaves no stale lock behind —
        // a later re-import of the same folder starts unlocked.
        GameLockStore.removeLock(for: game)
        refresh()
    }

    /// Total on-disk size of a game folder, in bytes (recursive).
    /// Used by Storage Manager; runs on the caller's thread, so call
    /// it off the main thread for big games.
    static func folderSize(for game: GameInfo) -> UInt64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: game.folderURL,
            includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
            options: []
        ) else { return 0 }
        var total: UInt64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]),
                  values.isDirectory != true,
                  let size = values.fileSize else { continue }
            total += UInt64(size)
        }
        return total
    }

    /// Total on-disk size of any directory, in bytes (recursive).
    /// 0 when the directory doesn't exist. Runs on the caller's
    /// thread, so call it off the main thread for big trees.
    /// Used by Storage Manager's Overview (Saves, cache, the app
    /// bundle itself).
    static func sizeOfDirectory(at url: URL) -> UInt64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
            options: []
        ) else { return 0 }
        var total: UInt64 = 0
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]),
                  values.isDirectory != true,
                  let size = values.fileSize else { continue }
            total += UInt64(size)
        }
        return total
    }

    /// Size of one file in bytes, or 0 when it doesn't exist.
    static func fileSize(at url: URL) -> UInt64 {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]),
              values.isDirectory != true,
              let size = values.fileSize else { return 0 }
        return UInt64(size)
    }

    /// "1.2 GB", "340 MB", "12 KB" — for Storage Manager rows.
    static func formattedSize(_ bytes: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }

    // MARK: - Layout

    /// The folder the game actually runs from: the folder itself when
    /// index.html is at its root, its www/ subfolder when that's where
    /// index.html lives, nil when there's no game here at all.
    /// Build 94: the search is recursive (see locateGameRoot) — a
    /// game nested two folders down, or inside a bin/ folder, is
    /// found instead of failing the import, and when several
    /// index.html files exist the one next to js/ and data/ wins.
    static func gameRoot(for folder: URL) -> URL? {
        locateGameRoot(in: folder)
    }

    /// Find the game root under `folder`: the directory holding
    /// index.html. Searches breadth-first to `maxDepth` levels
    /// (4 — a game nested two folders down, or inside a bin/
    /// folder, is found; deeper than that is not a game layout,
    /// it is a junk drawer). When several index.html files exist,
    /// the one whose directory contains js/ AND data/ wins — the
    /// real game root, not a subdirectory's copy (a game that
    /// ships a second index.html under uicustom/ must not boot
    /// from there). Among candidates at the same level the
    /// js/+data/ one wins; otherwise the shallowest index.html
    /// wins. Symlinked directories are not followed (no cycles);
    /// hidden directories are skipped. Pure file existence, so
    /// it never throws.
    static func locateGameRoot(in folder: URL, maxDepth: Int = 4) -> URL? {
        let fm = FileManager.default
        func hasIndex(_ url: URL) -> Bool {
            fm.fileExists(atPath: url.appendingPathComponent("index.html").path)
        }
        func hasGameDirs(_ url: URL) -> Bool {
            var isDir: ObjCBool = false
            let js = url.appendingPathComponent("js")
            let data = url.appendingPathComponent("data")
            return fm.fileExists(atPath: js.path, isDirectory: &isDir) && isDir.boolValue
                && fm.fileExists(atPath: data.path, isDirectory: &isDir) && isDir.boolValue
        }
        func subdirectories(of url: URL) -> [URL] {
            guard let entries = try? fm.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else { return [] }
            return entries.compactMap { entry in
                guard let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      values.isDirectory == true, values.isSymbolicLink != true
                else { return nil }
                return entry
            }
        }
        // Breadth-first, level by level: a js/+data/ candidate at
        // a shallow level beats any candidate deeper down.
        var level: [URL] = [folder]
        var fallback: URL? = nil
        for _ in 0...maxDepth {
            var next: [URL] = []
            for dir in level {
                if hasIndex(dir) {
                    if hasGameDirs(dir) { return dir }
                    if fallback == nil { fallback = dir }
                }
                next.append(contentsOf: subdirectories(of: dir))
            }
            if next.isEmpty { break }
            level = next
        }
        return fallback
    }

    // MARK: - Metadata

    /// Title priority: data/System.json "gameTitle" (what the game calls
    /// itself in its own title screen), then package.json "name", then the
    /// folder name. Looks inside www/ when that's the game root, so a
    /// hand-dropped folder gets the right title too. Never crashes on a
    /// malformed file — falls through.
    private static func title(for folder: URL) -> String {
        let root = gameRoot(for: folder) ?? folder
        let systemURL = root.appendingPathComponent("data/System.json")
        if let data = try? Data(contentsOf: systemURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let title = json["gameTitle"] as? String,
           !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return title
        }
        let packageURL = root.appendingPathComponent("package.json")
        if let data = try? Data(contentsOf: packageURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let name = json["name"] as? String,
           !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        return folder.lastPathComponent
    }

    /// MZ ships js/rmmz_core.js, MV ships js/rpg_core.js. Checked against
    /// the files (inside www/ when that's the game root), not the folder
    /// name or the download thread.
    /// MV vs MZ, from which core file the game ships. Used by the
    /// library scan — and by the importer (build 27), which needs a
    /// GameInfo for the finished folder before the library refreshes.
    static func engine(for folder: URL) -> GameEngine {
        let fm = FileManager.default
        let root = gameRoot(for: folder) ?? folder
        if fm.fileExists(atPath: root.appendingPathComponent("js/rmmz_core.js").path) {
            return .mz
        }
        if fm.fileExists(atPath: root.appendingPathComponent("js/rpg_core.js").path) {
            return .mv
        }
        return .unknown
    }
}
