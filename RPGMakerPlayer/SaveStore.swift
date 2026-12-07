import Foundation
import WebKit

/// Saves as real files, RPGPlayer-style.
///
/// The problem this replaces: RPG Maker MV/MZ save into the web
/// view's localStorage, scoped to the one localhost origin
/// (http://127.0.0.1:8123) — NOT per game and NOT in the game folder.
/// Every game shared the same blob, the "Save data too big!" warning
/// came from that blob outgrowing WebKit's localStorage quota, and
/// Manage Saves could only ever dump the whole blob. The live store
/// is still localStorage (the engine reads it), but it is now only a
/// cache of the ACTIVE profile: each game has profiles under
/// Documents/Saves/<game>/profiles/<profile>/, one JSON file per
/// save slot, named after its localStorage key (e.g.
/// `RPG File1.json`, `RPG GlobalData.json`, `drill_global.json`).
/// The file content is the raw localStorage value, untouched — the
/// values are LZString-compressed JSON the engine owns, so they are
/// never parsed here.
///
/// Sync (see GamePlayer's preload step):
///   launch  — the active profile's files are written into
///             localStorage before the game page loads (via a blank
///             preload page from the same origin);
///   exit    — localStorage save keys are exported back to the
///             active profile's files, atomically (write to temp,
///             then move);
///   first launch with no profile files — the current localStorage
///             is migrated into Profile 1 instead of being wiped,
///             so saves made before this build existed survive —
///             but only when localStorage plausibly holds THIS
///             game's saves (tracked via lastLoadedGame); when
///             another game's saves are there, the keys are cleared
///             instead of being copied into the wrong profile.
/// The previous localStorage state is also snapshotted by the
/// existing auto-backup (SaveBackupManager.backupForGame) when a
/// game starts, so an overwrite never destroys the only copy.
///
/// What counts as a save key: every localStorage key EXCEPT the
/// options keys (`RPGMV_config` / `MZ_config`, which stay shared)
/// and anything starting with `__iosrpgm`. Plugin keys
/// (`drill_global`, `GlobalData`, …) are saves too — RPGPlayer
/// lists them, and losing them would corrupt a game's state.
enum SaveStore {
    static let defaultProfile = "Profile 1"

    private enum Key {
        static func activeProfile(_ folder: String) -> String { "saves.activeProfile.\(folder)" }
        static func savedPosition(_ folder: String) -> String { "saves.savedPosition.\(folder)" }
        /// Folder name of the game whose saves were last loaded
        /// into localStorage. localStorage is shared across games
        /// (one origin), so without this the migration below could
        /// copy another game's saves into a fresh profile.
        static let lastLoadedGame = "saves.lastLoadedGame"
    }

    // MARK: - Paths

    static var savesRoot: URL {
        GameLibrary.documentsDirectory.appendingPathComponent("Saves")
    }

    static func gameSavesDir(for game: GameInfo) -> URL {
        savesRoot.appendingPathComponent(safeName(game.folderName))
    }

    static func profilesDir(for game: GameInfo) -> URL {
        gameSavesDir(for: game).appendingPathComponent("profiles")
    }

    static func profileDir(for game: GameInfo, profile: String) -> URL {
        profilesDir(for: game).appendingPathComponent(safeName(profile))
    }

    /// A folder/profile name is a directory name from disk, so it
    /// should already be file-safe — sanitize anyway so a weird name
    /// can never escape its folder.
    static func safeName(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:").union(.controlCharacters)
        let cleaned = name.components(separatedBy: bad).joined(separator: "_")
        return cleaned.isEmpty ? "game" : cleaned
    }

    // MARK: - Profiles

    /// The active profile for a game. Defaults to Profile 1.
    static func activeProfile(for game: GameInfo) -> String {
        UserDefaults.standard.string(forKey: Key.activeProfile(game.folderName)) ?? defaultProfile
    }

    static func setActiveProfile(_ profile: String, for game: GameInfo) {
        UserDefaults.standard.set(profile, forKey: Key.activeProfile(game.folderName))
        DebugLog.log("saves: active profile for \"\(game.folderName)\" is now \"\(profile)\"")
    }

    /// Profile names for a game: existing profile folders, with
    /// Profile 1 first even when it has no folder yet (a game that
    /// has never saved has no files, but still has a profile).
    static func profiles(for game: GameInfo) -> [String] {
        let fm = FileManager.default
        let dir = profilesDir(for: game)
        var names: [String] = []
        if let folders = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) {
            for folder in folders {
                guard let values = try? folder.resourceValues(forKeys: [.isDirectoryKey]),
                      values.isDirectory == true else { continue }
                names.append(folder.lastPathComponent)
            }
        }
        names.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        if !names.contains(defaultProfile) { names.insert(defaultProfile, at: 0) }
        return names
    }

    /// Create a new (empty) profile folder. Returns false when the
    /// name is empty or the folder could not be created.
    @discardableResult
    static func createProfile(named name: String, for game: GameInfo) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let dir = profileDir(for: game, profile: trimmed)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            DebugLog.log("saves: created profile \"\(trimmed)\" for \"\(game.folderName)\"")
            return true
        } catch {
            DebugLog.log("saves: couldn't create profile \"\(trimmed)\": \(error.localizedDescription)")
            return false
        }
    }

    /// (save count, last-modified date) for a profile, from its
    /// files on disk.
    static func profileSummary(for game: GameInfo, profile: String) -> (count: Int, modified: Date?) {
        let files = saveFiles(for: game, profile: profile)
        return (files.count, files.map(\.modified).max())
    }

    // MARK: - Save keys

    /// True when a localStorage key is a save (as opposed to the
    /// game's options, which stay shared across profiles). The
    /// real config keys have a space ("RPGMV Config" / "RPG
    /// Config") — the underscore forms are kept too, for anything
    /// that wrote them that way.
    static func isSaveKey(_ key: String) -> Bool {
        if key == "RPGMV_config" || key == "MZ_config"
            || key == "RPGMV Config" || key == "RPG Config" { return false }
        if key.hasPrefix("__iosrpgm") { return false }
        return true
    }

    /// "RPGMV File1" → "File1", "RPG GlobalData" → "GlobalData",
    /// "RPGMV_file1" → "file1" (our old underscore export
    /// format), "drill_global" → "drill_global" (no prefix to
    /// strip). "RPG Global" → "Global" and "RPG GlobalData" →
    /// "GlobalData" stay distinct — they are separate keys.
    static func displayName(for key: String) -> String {
        if let stripped = key.removingPrefix("RPGMV_") { return stripped }
        if let stripped = key.removingPrefix("MZ_") { return stripped }
        if let stripped = key.removingPrefix("RPGMV ") { return stripped }
        if let stripped = key.removingPrefix("RPG ") { return stripped }
        if let stripped = key.removingPrefix("MZ ") { return stripped }
        return key
    }

    /// The file a save key lives in inside a profile folder.
    static func fileName(for key: String) -> String { "\(key).json" }

    /// The save key a profile file holds ("RPGMV_file1.json" →
    /// "RPGMV_file1"). Nil when the filename isn't a save file.
    static func key(fromFileName name: String) -> String? {
        guard name.hasSuffix(".json") else { return nil }
        let key = String(name.dropLast(".json".count))
        return key.isEmpty ? nil : key
    }

    // MARK: - Save files

    struct SaveFile: Identifiable {
        /// The localStorage key, e.g. "RPGMV_file1".
        let key: String
        /// Display name, e.g. "file1".
        let name: String
        let url: URL
        let size: UInt64
        let modified: Date

        var id: String { key }
    }

    /// The save files in a profile, newest first.
    static func saveFiles(for game: GameInfo, profile: String) -> [SaveFile] {
        let fm = FileManager.default
        let dir = profileDir(for: game, profile: profile)
        guard let urls = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var out: [SaveFile] = []
        for url in urls {
            guard let key = key(fromFileName: url.lastPathComponent),
                  let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize,
                  let modified = values.contentModificationDate else { continue }
            out.append(SaveFile(
                key: key,
                name: displayName(for: key),
                url: url,
                size: UInt64(size),
                modified: modified
            ))
        }
        return out.sorted { $0.modified > $1.modified }
    }

    static func deleteSaveFiles(_ files: [SaveFile]) {
        for file in files {
            try? FileManager.default.removeItem(at: file.url)
        }
        if !files.isEmpty {
            DebugLog.log("saves: deleted \(files.count) save file(s): \(files.map(\.name).joined(separator: ", "))")
        }
    }

    // MARK: - localStorage bridge (MainActor: WKWebView work)

    /// All localStorage entries from a web view on the game origin,
    /// or nil when the read fails.
    @MainActor
    static func readLocalStorage(from webView: WKWebView) async -> [String: String]? {
        guard let text = try? await webView.evaluateJavaScript(
            "JSON.stringify(Object.entries(window.localStorage))"
        ) as? String,
        let data = text.data(using: .utf8),
        let pairs = try? JSONSerialization.jsonObject(with: data) as? [[String]] else { return nil }
        var out: [String: String] = [:]
        for pair in pairs where pair.count == 2 { out[pair[0]] = pair[1] }
        return out
    }

    /// Write save values into a web view's localStorage: first
    /// remove the save keys already there (the options keys stay),
    /// then set the given ones. The values travel as one base64
    /// JSON blob so no escaping can corrupt them. Returns false
    /// when the write did not report the expected count.
    @MainActor
    static func writeLocalStorage(_ values: [String: String], into webView: WKWebView) async -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: values) else { return false }
        let base64 = data.base64EncodedString()
        let script = """
        (function(){
          var data = JSON.parse(atob('\(base64)'));
          var keys = Object.keys(window.localStorage);
          for (var i = 0; i < keys.length; i++) {
            var k = keys[i];
            if (k !== 'RPGMV_config' && k !== 'MZ_config' && k !== 'RPGMV Config' && k !== 'RPG Config') { window.localStorage.removeItem(k); }
          }
          var count = 0;
          for (var k in data) { window.localStorage.setItem(k, data[k]); count++; }
          return count;
        })()
        """
        guard let result = try? await webView.evaluateJavaScript(script) as? NSNumber else { return false }
        return result.intValue == values.count
    }

    // MARK: - Sync

    /// Export the web view's current save keys into a profile's
    /// files (atomic writes). Returns how many keys were written.
    @MainActor
    @discardableResult
    static func exportCurrent(game: GameInfo, profile: String, from webView: WKWebView) async -> Int {
        guard let all = await readLocalStorage(from: webView) else { return 0 }
        let saves = all.filter { isSaveKey($0.key) }
        // Never write when there is nothing to write: an export of
        // 0 keys (e.g. a player that died before the game loaded)
        // must not create the profile folder, let alone touch the
        // profile's existing files — a failed load can never
        // clobber a profile (build 24).
        guard !saves.isEmpty else { return 0 }
        let fm = FileManager.default
        let dir = profileDir(for: game, profile: profile)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            DebugLog.log("saves: couldn't create profile folder for \"\(game.folderName)\": \(error.localizedDescription)")
            return 0
        }
        var written = 0
        for (key, value) in saves {
            let url = dir.appendingPathComponent(fileName(for: key))
            do {
                try value.write(to: url, atomically: true, encoding: .utf8)
                written += 1
            } catch {
                DebugLog.log("saves: couldn't write save file \"\(key)\": \(error.localizedDescription)")
            }
        }
        DebugLog.log("saves: exported \(written) key(s) to profile \"\(profile)\" for \"\(game.folderName)\"")
        return written
    }

    /// Launch sync, run on the preload page before the game loads:
    /// when the profile has files, write them into localStorage
    /// (which first removes every save key already there, so a
    /// previous game's leftovers can never leak in); when it has
    /// none, migrate whatever save keys are currently in
    /// localStorage into the profile — but ONLY when those keys
    /// plausibly belong to this game (this game was the last one
    /// loaded, or nothing has been loaded yet — the case for saves
    /// made before file-based saves existed). When another game was
    /// last loaded, its saves are still sitting in localStorage, so
    /// migrating them here would copy them into the wrong profile:
    /// clear the save keys instead and start this game with none.
    @MainActor
    static func syncBeforeLaunch(game: GameInfo, profile: String, from webView: WKWebView) async {
        let files = saveFiles(for: game, profile: profile)
        if files.isEmpty {
            let lastLoaded = UserDefaults.standard.string(forKey: Key.lastLoadedGame)
            if lastLoaded == nil || lastLoaded == game.folderName {
                let migrated = await exportCurrent(game: game, profile: profile, from: webView)
                DebugLog.log("saves: no profile files for \"\(game.folderName)\" profile \"\(profile)\" — migrated \(migrated) key(s) from localStorage")
            } else {
                // Another game's saves are in localStorage — do not
                // migrate them into this profile. Clear the save
                // keys so this game starts with no saves.
                _ = await writeLocalStorage([:], into: webView)
                DebugLog.log("saves: no profile files for \"\(game.folderName)\" and localStorage holds \"\(lastLoaded ?? "")\"'s saves — cleared, starting with no saves")
            }
            UserDefaults.standard.set(game.folderName, forKey: Key.lastLoadedGame)
            return
        }
        var values: [String: String] = [:]
        for file in files {
            if let value = try? String(contentsOf: file.url, encoding: .utf8) {
                values[file.key] = value
            }
        }
        let ok = await writeLocalStorage(values, into: webView)
        UserDefaults.standard.set(game.folderName, forKey: Key.lastLoadedGame)
        DebugLog.log("saves: loaded profile \"\(profile)\" (\(values.count) key(s)) into localStorage for \"\(game.folderName)\" ok=\(ok)")
    }

    // MARK: - Backup / Import / Share

    /// Zip one profile's save files into
    /// Documents/Saves/<game>/backups/<profile>-<timestamp>.zip, so
    /// it shows up in the Files app. Throws when there is nothing
    /// to back up or the zip could not be written.
    static func backupProfileZip(game: GameInfo, profile: String) throws -> URL {
        let dir = profileDir(for: game, profile: profile)
        guard !saveFiles(for: game, profile: profile).isEmpty else {
            throw NSError(domain: "RPGMakerPlayer", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "No saves in this profile to back up."])
        }
        let fm = FileManager.default
        let backups = gameSavesDir(for: game).appendingPathComponent("backups")
        try fm.createDirectory(at: backups, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let zipURL = backups.appendingPathComponent("\(safeName(profile))-\(stamp).zip")
        let added = try zipDirectory(dir, to: zipURL)
        DebugLog.log("saves: profile backup zip \"\(zipURL.lastPathComponent)\" for \"\(game.folderName)\" (\(added.count) file(s))")
        return zipURL
    }

    /// Zip the whole Documents/Saves/ tree (every game's profiles
    /// and backups) into Documents/Saves-All-<timestamp>.zip.
    /// Throws when there is nothing to back up.
    static func zipSavesDirectory() throws -> URL {
        let fm = FileManager.default
        let dir = savesRoot
        guard fm.fileExists(atPath: dir.path) else {
            throw NSError(domain: "RPGMakerPlayer", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "No save data found to back up — play a game and save at a save point first."])
        }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let zipURL = GameLibrary.documentsDirectory.appendingPathComponent("Saves-All-\(stamp).zip")
        let added = try zipDirectory(dir, to: zipURL)
        DebugLog.log("saves: all-saves backup zip \"\(zipURL.lastPathComponent)\" (\(added.count) file(s))")
        return zipURL
    }

    /// Zip every file under `dir` (relative paths) into `zipURL`.
    /// ZIPFoundation is vendored into the app target, so Archive is
    /// visible without an import. Internal (not private) so
    /// SaveBackupManager can zip a game's profiles folder too.
    /// Returns the entry paths actually added.
    ///
    /// Two build 25 fixes live here. First, the file URL passed to
    /// addEntry is the enumerated file URL itself — the old code
    /// rebuilt it from the relative path ("Profile 1/RPG
    /// GlobalData.json") with appendingPathComponent, which treats
    /// a multi-component string as ONE component and never finds
    /// the file, so the whole backup failed with "The file 'RPG
    /// GlobalData.json' couldn't be opened because there is no
    /// such file." Second, a file that can't be read is skipped
    /// with a log line instead of failing the whole backup — one
    /// bad file must never lose the rest.
    static func zipDirectory(_ dir: URL, to zipURL: URL) throws -> [String] {
        let fm = FileManager.default
        let archive = try Archive(url: zipURL, accessMode: .create)
        guard let enumerator = fm.enumerator(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: []
        ) else {
            throw NSError(domain: "RPGMakerPlayer", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Couldn't read the saves folder."])
        }
        var added: [String] = []
        for case let file as URL in enumerator {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: file.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            let relative = file.path.replacingOccurrences(of: dir.path + "/", with: "")
            do {
                try archive.addEntry(with: relative, fileURL: file)
                added.append(relative)
            } catch {
                DebugLog.log("saves: backup skipped \"\(relative)\": \(error.localizedDescription)")
            }
        }
        return added
    }

    /// Import a save file (or a zip of save files) from Files into
    /// a profile. Loud by design (build 25): every attempt logs
    /// the source name + size, the format detected, every entry's
    /// name → localStorage key mapping, and the result — an import
    /// never fails silently again.
    ///
    /// Formats accepted:
    ///   - One file: .json, .rpgsave, or a bare save name with no
    ///     extension (file1, global, drill_global, …).
    ///   - A .zip of save files, entries at any depth — RPGPlayer's
    ///     autobackup.zip keeps its saves under a folder
    ///     (primary/…), and its dated …saves.zip full backups hold
    ///     a whole Saves folder tree. The old code only placed
    ///     .json files, so a zip of bare-named saves imported
    ///     nothing and reported only "No save files were found in
    ///     that import." — with nothing in the log saying what was
    ///     actually in the zip. When zero files match, the zip's
    ///     full entry list (name + size) is logged and the UI
    ///     message says how many entries the zip had.
    ///   - Bare names (RPGPlayer convention) are mapped to the
    ///     localStorage key this game actually uses (see
    ///     keyForImportedName): fileN → the engine's file key,
    ///     global/GlobalData → the matching global keys — kept
    ///     distinct, never merged. A file that already looks like
    ///     a key ("RPG File1", "RPG GlobalData", "drill_global")
    ///     is used as-is.
    ///   - Values: RPG Maker localStorage values are
    ///     LZString-compressed; some exports store plain JSON
    ///     instead. Plain JSON (leading `{` or `[`) is compressed
    ///     with LZString before writing, so the engine can read it
    ///     after import; anything else is stored untouched.
    /// Returns how many files were imported. Throws a short
    /// message for the UI; details go to the log.
    static func importSaveFile(_ url: URL, game: GameInfo, profile: String) throws -> Int {
        let fm = FileManager.default
        let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? -1
        DebugLog.log("saves: import started source=\"\(url.lastPathComponent)\" size=\(size) bytes profile=\"\(profile)\" game=\"\(game.folderName)\"")
        let dir = profileDir(for: game, profile: profile)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // The keys this game actually uses, from ALL its profiles
        // — a bare name is mapped against these first, so an
        // import into a fresh empty profile still learns the right
        // key shape from Profile 1 instead of guessing from the
        // engine badge (this game writes MZ-style keys, "RPG
        // File1" / "RPG GlobalData", despite its MV badge).
        let existingKeys = Set(profiles(for: game).flatMap { saveFiles(for: game, profile: $0).map(\.key) })
        if !existingKeys.isEmpty {
            DebugLog.log("saves: import knows \(existingKeys.count) existing key(s) for \"\(game.folderName)\": \(existingKeys.sorted().joined(separator: ", "))")
        }
        var imported = 0
        var skipped: [String] = []
        var entries: [(name: String, size: Int)] = []
        if url.pathExtension.lowercased() == "zip" {
            let temp = fm.temporaryDirectory.appendingPathComponent("iosrpgm-save-import-\(UUID().uuidString)")
            try fm.createDirectory(at: temp, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: temp) }
            let archive: Archive
            do {
                archive = try Archive(url: url, accessMode: .read)
            } catch {
                DebugLog.log("saves: import failed — zip \"\(url.lastPathComponent)\" could not be opened: \(error.localizedDescription)")
                throw NSError(domain: "RPGMakerPlayer", code: 7,
                              userInfo: [NSLocalizedDescriptionKey: "That zip couldn't be opened."])
            }
            for entry in archive where entry.type == .file {
                entries.append((name: entry.path, size: Int(entry.uncompressedSize)))
            }
            DebugLog.log("saves: import zip \"\(url.lastPathComponent)\" has \(entries.count) file entr\(entries.count == 1 ? "y" : "ies")")
            for entry in archive where entry.type == .file {
                let dest = temp.appendingPathComponent(entry.path)
                do {
                    try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try archive.extract(entry, to: dest)
                } catch {
                    DebugLog.log("saves: import skipped entry \"\(entry.path)\": could not extract: \(error.localizedDescription)")
                    skipped.append(entry.path)
                }
            }
            guard let enumerator = fm.enumerator(at: temp, includingPropertiesForKeys: nil, options: []) else {
                throw NSError(domain: "RPGMakerPlayer", code: 4,
                              userInfo: [NSLocalizedDescriptionKey: "That zip couldn't be read."])
            }
            for case let file as URL in enumerator {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: file.path, isDirectory: &isDir), !isDir.boolValue else { continue }
                if placeSaveFile(file, game: game, dir: dir, existingKeys: existingKeys) {
                    imported += 1
                } else {
                    skipped.append(file.path.replacingOccurrences(of: temp.path + "/", with: ""))
                }
            }
        } else if isSaveLikeFile(url) {
            entries.append((name: url.lastPathComponent, size: size))
            if placeSaveFile(url, game: game, dir: dir, existingKeys: existingKeys) {
                imported += 1
            } else {
                skipped.append(url.lastPathComponent)
            }
        } else {
            entries.append((name: url.lastPathComponent, size: size))
            skipped.append(url.lastPathComponent)
            DebugLog.log("saves: import skipped \"\(url.lastPathComponent)\": not a save file (.json, .rpgsave, or a bare save name like file1/global)")
        }
        let total = saveFiles(for: game, profile: profile).count
        if imported == 0 {
            // Log the zip's full entry list so the next failure
            // isn't a dead end — build 25: RPGPlayer's
            // autobackup.zip failed with "No save files were
            // found" and nothing in the log said what was actually
            // in it. Capped at 50 entries in the log line.
            if !entries.isEmpty {
                let shown = entries.prefix(50)
                    .map { "\($0.name) (\($0.size) bytes)" }.joined(separator: ", ")
                let more = entries.count > 50 ? ", …and \(entries.count - 50) more" : ""
                DebugLog.log("saves: import found no save files — entries (\(entries.count)): \(shown)\(more)")
            }
            DebugLog.log("saves: import finished — 0 imported, \(skipped.count) skipped, profile \"\(profile)\" still has \(total) file(s)")
            throw NSError(domain: "RPGMakerPlayer", code: 6,
                          userInfo: [NSLocalizedDescriptionKey: "No save files were found in that import (the file had \(entries.count) entr\(entries.count == 1 ? "y" : "ies")). RPGPlayer backups are a zip of bare-named saves (file1, global, …) — the debug log lists everything that was in it."])
        }
        DebugLog.log("saves: imported \(imported) save file(s) into profile \"\(profile)\" for \"\(game.folderName)\" — profile now has \(total) file(s)\(skipped.isEmpty ? "" : "; skipped \(skipped.count): \(skipped.joined(separator: ", "))")")
        return imported
    }

    /// True when a single picked file could be a save: .json,
    /// .rpgsave, or a bare save name with no extension at all.
    /// Anything else (a .txt, a .png, …) is not a save.
    private static func isSaveLikeFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "json" || ext == "rpgsave" { return true }
        if !ext.isEmpty { return false }
        return isSaveLikeName(url.deletingPathExtension().lastPathComponent)
    }

    /// True when a bare (extensionless) name looks like a save:
    /// fileN / fileNbak, global / GlobalData, a plugin key
    /// (drill_…), or something that already is a localStorage key.
    private static func isSaveLikeName(_ base: String) -> Bool {
        let lower = base.lowercased()
        if fileNumberSuffix(of: base, after: "file") != nil { return true }
        if lower == "global" || lower == "globaldata" { return true }
        if lower.hasPrefix("drill_") { return true }
        if lower.hasPrefix("rpgmv ") || lower.hasPrefix("rpg ") || lower.hasPrefix("mz_") { return true }
        return false
    }

    /// Copy one save file into a profile folder under its
    /// localStorage-key name. Returns false when it could not be
    /// placed (and logs why — the caller counts it as skipped).
    private static func placeSaveFile(_ file: URL, game: GameInfo, dir: URL, existingKeys: Set<String>) -> Bool {
        let base = file.deletingPathExtension().lastPathComponent
        guard !base.isEmpty else { return false }
        guard let key = keyForImportedName(base, game: game, existingKeys: existingKeys) else {
            DebugLog.log("saves: import skipped \"\(file.lastPathComponent)\": name doesn't look like a save")
            return false
        }
        guard var value = try? String(contentsOf: file, encoding: .utf8) else {
            DebugLog.log("saves: import skipped \"\(file.lastPathComponent)\": could not be read as text")
            return false
        }
        if value.hasPrefix("\u{FEFF}") { value.removeFirst() } // UTF-8 BOM
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // The engine's StorageManager reads every save value with
        // LZString.decompressFromBase64 — a plain-JSON value would
        // decompress to null and the save would silently fail to
        // load, so compress it first. Anything else is already
        // LZString and is stored untouched.
        var form = "lzstring"
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            value = LZString.compressToBase64(trimmed)
            form = "plain JSON → LZString-compressed"
        }
        let dest = dir.appendingPathComponent(fileName(for: key))
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try value.write(to: dest, atomically: true, encoding: .utf8)
            DebugLog.log("saves: import \"\(file.lastPathComponent)\" → key \"\(key)\" (\(form))")
            return true
        } catch {
            DebugLog.log("saves: couldn't import save file \"\(file.lastPathComponent)\": \(error.localizedDescription)")
            return false
        }
    }

    /// The localStorage key a bare imported name means, for THIS
    /// game. Order matters:
    ///   1. A key the game's profiles already have, matched by
    ///      its bare form (engine prefix stripped,
    ///      case-insensitive) — e.g. RPGPlayer's "file5" matches
    ///      the profile's "RPG File5", "GlobalData" matches "RPG
    ///      GlobalData", "global" matches "RPG Global". The
    ///      game's real key wins, whatever shape the file name
    ///      took — and "RPG Global" vs "RPG GlobalData" stay
    ///      distinct instead of merging.
    ///   2. Our own old underscore export format ("RPGMV_file1",
    ///      "MZ_global") — repaired to the engine's real key
    ///      shape, so our own old backups still import.
    ///   3. A name that already is a key ("RPG File1", "RPG
    ///      GlobalData", "drill_global") — used as-is.
    ///   4. Bare RPGPlayer names, built from the engine default:
    ///      fileN → MV "RPGMV FileN" / MZ "RPG FileN";
    ///      GlobalData → the engine's global-data key; global →
    ///      "RPG Global" when the profiles have it (a plugin key
    ///      this game uses), else the engine's global-data key.
    /// Returns nil when the name doesn't look like a save at all.
    private static func keyForImportedName(_ base: String, game: GameInfo, existingKeys: Set<String>) -> String? {
        let lower = base.lowercased()
        // 1. A key the game's profiles already have, matched by
        //    its bare form (engine prefix stripped,
        //    case-insensitive) — e.g. RPGPlayer's "file5" matches
        //    the profile's "RPG File5", "GlobalData" matches "RPG
        //    GlobalData", "global" matches "RPG Global". The
        //    game's real key wins, whatever shape the file name
        //    took — and "RPG Global" vs "RPG GlobalData" stay
        //    distinct instead of merging.
        for key in existingKeys {
            if displayName(for: key).lowercased() == lower || key.lowercased() == lower {
                return key
            }
        }
        // 2. Our own old underscore export format ("RPGMV_file1",
        //    "MZ_global") — repaired to the engine's real key
        //    shape, so our own old backups still import.
        if let n = fileNumberSuffix(of: base, after: "RPGMV_file") { return "RPGMV File\(n)" }
        if let n = fileNumberSuffix(of: base, after: "MZ_file") { return "RPG File\(n)" }
        if lower == "rpgmv_global" { return "RPGMV GlobalData" }
        if lower == "mz_global" { return "RPG GlobalData" }
        // 3. A name that already is a key ("RPG File1", "RPG
        //    GlobalData", "drill_global") — used as-is.
        if lower.hasPrefix("rpgmv ") || lower.hasPrefix("rpg ") || lower.hasPrefix("mz_") || lower.hasPrefix("drill_") {
            return base
        }
        // 4. Bare RPGPlayer names, built from the engine default.
        if let n = fileNumberSuffix(of: base, after: "file") {
            return game.engine == .mz ? "RPG File\(n)" : "RPGMV File\(n)"
        }
        if lower == "global" {
            if existingKeys.contains("RPG Global") { return "RPG Global" }
            return game.engine == .mz ? "RPG GlobalData" : "RPGMV GlobalData"
        }
        if lower == "globaldata" {
            return game.engine == .mz ? "RPG GlobalData" : "RPGMV GlobalData"
        }
        return nil
    }

    /// "file5" → "5", "file12bak" → "12", anything else → nil.
    /// Case-insensitive on the prefix ("File5" counts).
    private static func fileNumberSuffix(of base: String, after prefix: String) -> String? {
        guard base.lowercased().hasPrefix(prefix.lowercased()) else { return nil }
        var rest = String(base.dropFirst(prefix.count))
        if rest.lowercased().hasSuffix("bak") { rest = String(rest.dropLast(3)) }
        guard !rest.isEmpty, rest.allSatisfy(\.isNumber) else { return nil }
        return rest
    }

    // MARK: - Saved position (Trainer)

    /// The Trainer's saved position for a game (mapId, x, y), or nil.
    static func savedPosition(for game: GameInfo) -> (mapId: Int, x: Int, y: Int)? {
        guard let dict = UserDefaults.standard.dictionary(forKey: Key.savedPosition(game.folderName)),
              let mapId = dict["mapId"] as? Int,
              let x = dict["x"] as? Int,
              let y = dict["y"] as? Int else { return nil }
        return (mapId, x, y)
    }

    static func savePosition(mapId: Int, x: Int, y: Int, for game: GameInfo) {
        UserDefaults.standard.set(
            ["mapId": mapId, "x": x, "y": y],
            forKey: Key.savedPosition(game.folderName)
        )
    }
}

private extension String {
    /// "RPGMV_file1".removingPrefix("RPGMV_") → "file1";
    /// "drill_global".removingPrefix("RPGMV_") → nil.
    func removingPrefix(_ prefix: String) -> String? {
        guard hasPrefix(prefix) else { return nil }
        return String(dropFirst(prefix.count))
    }
}
