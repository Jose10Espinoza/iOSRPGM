import Foundation

/// Backs up RPG Maker save data.
///
/// Since build 23, saves live as real files under
/// Documents/Saves/<game>/profiles/<profile>/ (see SaveStore), so
/// a backup is a zip of those files — not a localStorage dump.
/// Backups are plain zip files under Documents/Saves/<game>/
/// backups/ (per-game, taken when a game starts) or
/// Documents/Saves-Backup-<timestamp>.zip (Backup All Game Saves from
/// the library). A backup never deletes or modifies anything.
///
/// The per-game backup is taken at didFinish, before this
/// session's play overwrites anything, so if a session corrupts a
/// save the previous state is on disk. A failure only ever logs —
/// it never blocks playing.
enum SaveBackupManager {
    static var savesDirectory: URL {
        GameLibrary.documentsDirectory.appendingPathComponent("Saves")
    }

    /// Back up one game's save files (all profiles) to
    /// Documents/Saves/<game>/backups/saves-<timestamp>.zip.
    /// Called from the player's didFinish. Does nothing when the
    /// game has no save files yet.
    static func backupForGame(_ game: GameInfo) {
        let folder = SaveStore.gameSavesDir(for: game)
        let profiles = folder.appendingPathComponent("profiles")
        let fm = FileManager.default
        guard fm.fileExists(atPath: profiles.path) else { return }
        let files = (try? fm.subpathsOfDirectory(atPath: profiles.path)) ?? []
        guard files.contains(where: { $0.hasSuffix(".json") }) else { return }
        do {
            let backups = folder.appendingPathComponent("backups")
            try fm.createDirectory(at: backups, withIntermediateDirectories: true)
            let stamp = ISO8601DateFormatter().string(from: Date())
                .replacingOccurrences(of: ":", with: "-")
            let dest = backups.appendingPathComponent("saves-\(stamp).zip")
            // Zip the profiles folder only — the destination lives
            // in backups/ next to it, so the zip never contains
            // itself. zipDirectory skips unreadable files instead
            // of failing the whole backup (build 25), and returns
            // what actually went in, so the log says which files
            // the backup holds.
            let added = try SaveStore.zipDirectory(profiles, to: dest)
            guard !added.isEmpty else {
                try? fm.removeItem(at: dest)
                DebugLog.log("save backup skipped game=\"\(game.folderName)\" — no save files to back up")
                return
            }
            DebugLog.log("save backup written \"\(dest.lastPathComponent)\" game=\"\(game.folderName)\" files=\(added.count) (\(added.prefix(10).joined(separator: ", "))\(added.count > 10 ? ", …" : ""))")
        } catch {
            DebugLog.log("save backup failed game=\"\(game.folderName)\" error=\"\(error.localizedDescription)\"")
        }
    }

    /// Backup All Game Saves from the library: zip the whole Saves
    /// tree (every game, every profile) to
    /// Documents/Saves-Backup-<timestamp>.zip. Throws only a short
    /// message for the UI; details go to the log.
    static func backupAll() async throws -> URL {
        try SaveStore.zipSavesDirectory()
    }
}
