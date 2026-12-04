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

    /// The entry point the web view loads. Always the index.html inside
    /// this game's own folder (root, or its www/ subfolder at import time —
    /// the importer flattens that, so the player never has to guess).
    var indexURL: URL {
        folderURL.appendingPathComponent("index.html")
    }
}

/// Owns the on-disk library: Documents/Games/<game>/.
///
/// Scanning (not a database) is the source of truth, so the library can
/// never drift from what's actually on disk — deleting a folder in Files
/// just makes the game disappear from the list on next launch.
final class GameLibrary: ObservableObject {
    @Published private(set) var games: [GameInfo] = []
    @Published var isImporting = false
    @Published var importError: String?

    static var gamesDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Games")
    }

    init() {
        refresh()
    }

    /// Re-scan Documents/Games. Safe to call after an import or a delete.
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
            guard fm.fileExists(atPath: folder.appendingPathComponent("index.html").path) else { continue }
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
        refresh()
    }

    // MARK: - Metadata

    /// Title priority: data/System.json "gameTitle" (what the game calls
    /// itself in its own title screen), then package.json "name", then the
    /// folder name. Never crashes on a malformed file — falls through.
    private static func title(for folder: URL) -> String {
        let systemURL = folder.appendingPathComponent("data/System.json")
        if let data = try? Data(contentsOf: systemURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let title = json["gameTitle"] as? String,
           !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return title
        }
        let packageURL = folder.appendingPathComponent("package.json")
        if let data = try? Data(contentsOf: packageURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let name = json["name"] as? String,
           !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        return folder.lastPathComponent
    }

    /// MZ ships js/rmmz_core.js, MV ships js/rpg_core.js. Checked against
    /// the files, not the folder name or the F95 thread.
    private static func engine(for folder: URL) -> GameEngine {
        let fm = FileManager.default
        if fm.fileExists(atPath: folder.appendingPathComponent("js/rmmz_core.js").path) {
            return .mz
        }
        if fm.fileExists(atPath: folder.appendingPathComponent("js/rpg_core.js").path) {
            return .mv
        }
        return .unknown
    }
}
