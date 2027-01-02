import Foundation
import WebKit

/// Saves as real files.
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
/// (`drill_global`, `GlobalData`, …) are saves too — they are
/// listed alongside the slots, and losing them would corrupt a game's state.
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

    /// Delete a whole profile folder, including every save file
    /// inside it. Returns false when the name is blank or the
    /// folder could not be removed. A profile with no folder yet
    /// (e.g. Profile 1 before the first save) is a success —
    /// there is nothing to delete. Backups are never touched:
    /// they live in Documents/Saves/<game>/backups/, outside
    /// profiles/, so removing a profile folder cannot delete
    /// them. Deleting Profile 1 removes its folder and saves,
    /// but the name stays in the picker as an empty default
    /// (profiles(for:) always inserts it).
    @discardableResult
    static func deleteProfile(named name: String, for game: GameInfo) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let dir = profileDir(for: game, profile: trimmed)
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else {
            DebugLog.log("saves: deleted profile \"\(trimmed)\" for \"\(game.folderName)\" (no folder yet)")
            return true
        }
        do {
            try fm.removeItem(at: dir)
            DebugLog.log("saves: deleted profile \"\(trimmed)\" for \"\(game.folderName)\"")
            return true
        } catch {
            DebugLog.log("saves: couldn't delete profile \"\(trimmed)\": \(error.localizedDescription)")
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

    /// True when a save key is a file-slot value owned by the
    /// file-backed save backend (build 40): exactly "RPG File"
    /// + digits. These are the big values (~300 KB each) and the
    /// only ones that can overflow localStorage's ~5 MB quota —
    /// they live in the in-memory JS map on the game page and
    /// are persisted to profile files on every save. Everything
    /// else stays in localStorage: config keys, globals ("RPG
    /// Global", "RPG GlobalData") and Drill keys are small, and
    /// Drill's global-save code reads localStorage DIRECTLY
    /// (bypassing StorageManager), so moving them would break
    /// Drill's reads. "RPG File5bak" is NOT a map key — its
    /// reader is unknown, so it stays where it was.
    static func isMapKey(_ key: String) -> Bool {
        guard key.hasPrefix("RPG File") else { return false }
        let rest = String(key.dropFirst("RPG File".count))
        return !rest.isEmpty && rest.allSatisfy(\.isNumber)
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

    /// The engine's global-info key: MV stores it as "RPG
    /// Global" (rpg_managers.js `webStorageKey(0)`), MZ as "RPG
    /// GlobalData". Distinct from "RPG GlobalData" on MV, which
    /// is a Drill/XdRs plugin key this game also writes — the
    /// two must never be merged (rule 1 of keyForImportedName
    /// keeps them apart by matching existing keys first).
    static func engineGlobalKey(game: GameInfo) -> String {
        game.engine == .mz ? "RPG GlobalData" : "RPG Global"
    }

    /// "RPG File5" → 5, "RPG File5bak" → 5, anything else → nil.
    /// Used for the read-back slot lists and the stale-duplicate
    /// cleanup. The "RPGMV FileN" shape is deliberately NOT
    /// parsed here — it is a misnaming, handled by the repair.
    static func slotNumber(of key: String) -> Int? {
        guard key.hasPrefix("RPG File") else { return nil }
        var rest = String(key.dropFirst("RPG File".count))
        if rest.lowercased().hasSuffix("bak") { rest = String(rest.dropLast(3)) }
        guard !rest.isEmpty, rest.allSatisfy(\.isNumber), let num = Int(rest) else { return nil }
        return num
    }

    /// The lowest save slot 1-20 whose "RPG FileN" key is not in
    /// `taken` (the game's existing keys plus the ones placed
    /// earlier in this import). Nil when all 20 are taken — the
    /// engine only ever checks slots 1-20, so a 21st save has
    /// nowhere playable to go.
    private static func freeFileSlot(excluding taken: Set<String>) -> Int? {
        for n in 1...20 where !taken.contains("RPG File\(n)") { return n }
        return nil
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

    /// The save files in a profile, newest first. A file whose
    /// slot was remapped at import (an above-20 slot moved into
    /// a free slot 1-20) shows its original number — "File 7
    /// (was File 67)" — from the sidecar (see
    /// importedSlotNames), so Jose can tell the remapped saves
    /// apart in Manage Saves.
    static func saveFiles(for game: GameInfo, profile: String) -> [SaveFile] {
        let fm = FileManager.default
        let dir = profileDir(for: game, profile: profile)
        guard let urls = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        let remapped = importedSlotNames(for: game, profile: profile)
        var out: [SaveFile] = []
        for url in urls {
            guard let key = key(fromFileName: url.lastPathComponent),
                  let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize,
                  let modified = values.contentModificationDate else { continue }
            let name: String
            if let orig = remapped[key], let slot = slotNumber(of: key) {
                name = "File \(slot) (was File \(orig))"
            } else {
                name = displayName(for: key)
            }
            out.append(SaveFile(
                key: key,
                name: name,
                url: url,
                size: UInt64(size),
                modified: modified
            ))
        }
        return out.sorted { $0.modified > $1.modified }
    }

    /// The remap sidecar: `__iosrpgm_imported_slots` (no
    /// extension, so saveFiles never lists it as a save) in a
    /// profile folder, a JSON object mapping a remapped key to
    /// its original slot number — {"RPG File7": 67}. Written at
    /// import when an above-20 slot is moved into a free slot
    /// 1-20; read by saveFiles for the display name; travels
    /// with the profile in backup zips (zipDirectory zips the
    /// whole folder). A stale entry (the file was deleted) is
    /// inert — saveFiles only applies it when the key exists —
    /// but deleteSaveFiles and placeSaveFile clear entries they
    /// supersede, so a reused slot is never mislabelled.
    private static func importedSlotSidecarURL(for dir: URL) -> URL {
        dir.appendingPathComponent("__iosrpgm_imported_slots")
    }

    /// Remapped key → original slot number, for one profile.
    /// Empty when the profile has no remapped saves.
    static func importedSlotNames(for game: GameInfo, profile: String) -> [String: Int] {
        let url = importedSlotSidecarURL(for: profileDir(for: game, profile: profile))
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Int] else { return [:] }
        return dict
    }

    /// Record that `remappedKey` ("RPG File7") holds the save
    /// originally from slot `originalSlot` (67).
    private static func noteImportedSlot(originalSlot: Int, remappedKey: String, dir: URL) {
        let url = importedSlotSidecarURL(for: dir)
        var dict: [String: Int] = [:]
        if let data = try? Data(contentsOf: url),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Int] {
            dict = existing
        }
        dict[remappedKey] = originalSlot
        if let data = try? JSONSerialization.data(withJSONObject: dict) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Drop the sidecar entry for `key` — it is a genuine slot
    /// again (a fresh import placed it, or the file was
    /// deleted), so an old "was File N" label must not survive.
    private static func clearImportedSlot(forKey key: String, dir: URL) {
        let url = importedSlotSidecarURL(for: dir)
        guard var dict = (try? Data(contentsOf: url)).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Int] }),
              dict.removeValue(forKey: key) != nil else { return }
        if dict.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else if let data = try? JSONSerialization.data(withJSONObject: dict) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Build 154 — the deleted-keys sidecar:
    /// `__iosrpgm_deleted_keys` (no extension, so saveFiles
    /// never lists it as a save) in a profile folder, a JSON
    /// array of save keys deleted via Manage Saves.
    /// Why it exists: Manage Saves deletes the profile file
    /// but localStorage still holds the key from the last
    /// session — and the build-154 launch rescue files any
    /// localStorage save key the profile lacks. Without this
    /// sidecar the rescue would resurrect a save the user
    /// deliberately deleted. A key is noted here when its file
    /// is deleted (deleteSaveFiles) and cleared when the game
    /// saves that key again (persistSaveKey) — a re-save after
    /// a deletion is a genuine new save. An in-game delete
    /// needs no note: it clears localStorage too (origRemove),
    /// so the rescue never sees the key.
    private static func deletedKeysSidecarURL(for dir: URL) -> URL {
        dir.appendingPathComponent("__iosrpgm_deleted_keys")
    }

    /// Keys deleted via Manage Saves for one profile folder.
    static func deletedKeys(in dir: URL) -> Set<String> {
        let url = deletedKeysSidecarURL(for: dir)
        guard let data = try? Data(contentsOf: url),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String] else { return [] }
        return Set(arr)
    }

    /// Record that `key` was deleted via Manage Saves.
    private static func noteDeletedKey(_ key: String, dir: URL) {
        var keys = deletedKeys(in: dir)
        guard keys.insert(key).inserted else { return }
        let url = deletedKeysSidecarURL(for: dir)
        if let data = try? JSONSerialization.data(withJSONObject: Array(keys)) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Drop the deleted-key note for `key` — the game saved it
    /// again, so it is a live save, not a deleted one.
    private static func clearDeletedKey(_ key: String, dir: URL) {
        var keys = deletedKeys(in: dir)
        guard keys.remove(key) != nil else { return }
        let url = deletedKeysSidecarURL(for: dir)
        if keys.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else if let data = try? JSONSerialization.data(withJSONObject: Array(keys)) {
            try? data.write(to: url, options: .atomic)
        }
    }

    static func deleteSaveFiles(_ files: [SaveFile]) {
        for file in files {
            try? FileManager.default.removeItem(at: file.url)
            // A deleted remapped save must not leave its "was
            // File N" label behind for whatever reuses the slot.
            clearImportedSlot(forKey: file.key, dir: file.url.deletingLastPathComponent())
            // Build 154: note the deletion so the launch rescue
            // never resurrects it from a stale localStorage key.
            noteDeletedKey(file.key, dir: file.url.deletingLastPathComponent())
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

    /// Write save values into a web view's localStorage, in
    /// chunks, playable slots first. The values travel as base64
    /// JSON blobs so no escaping can corrupt them. Returns false
    /// when the write did not land every key.
    ///
    /// Why chunks, and why this order: localStorage holds ~5 MB
    /// per origin, and a 43-save profile is ~13 MB (saves run
    /// 240-472 KB each) — so a big profile's write WILL fail
    /// partway with QuotaExceededError, and the old single
    /// evaluate left the game with a random subset (a Swift
    /// dictionary iterates in an arbitrary order) and a bare
    /// ok=false. Now the keys the title screen actually checks
    /// land first (the globals, then slots 1-20 in order), each
    /// chunk is at most ~1 MB of JSON, and a failed chunk logs
    /// its error name and stops — the read-back in
    /// syncBeforeLaunch then names exactly which keys did not
    /// fit. A quota failure still leaves Continue working.
    @MainActor
    static func writeLocalStorage(_ values: [String: String], into webView: WKWebView) async -> Bool {
        let orderedKeys = values.keys.sorted { writeRank($0) < writeRank($1) }
        let maxChunkBytes = 1_048_576
        var chunks: [[String]] = []
        var current: [String] = []
        var currentBytes = 2 // "{}"
        for key in orderedKeys {
            // JSON overhead per pair (quotes, colon, comma) plus
            // the value; the wire size is ~4/3 of this (base64).
            let pairBytes = key.utf8.count + (values[key]?.utf8.count ?? 0) + 6
            if !current.isEmpty && currentBytes + pairBytes > maxChunkBytes {
                chunks.append(current)
                current = []
                currentBytes = 2
            }
            current.append(key)
            currentBytes += pairBytes
        }
        if !current.isEmpty || chunks.isEmpty { chunks.append(current) }
        var written = 0
        for (index, chunkKeys) in chunks.enumerated() {
            var chunk: [String: String] = [:]
            for key in chunkKeys { chunk[key] = values[key] }
            guard let data = try? JSONSerialization.data(withJSONObject: chunk) else { return false }
            let base64 = data.base64EncodedString()
            // The first chunk also removes the save keys already
            // there (the options keys stay); later chunks only
            // set. The removal list must match isSaveKey's
            // config keys.
            let clearBlock = index == 0 ? """
                var keys = Object.keys(window.localStorage);
                for (var i = 0; i < keys.length; i++) {
                  var k = keys[i];
                  if (k !== 'RPGMV_config' && k !== 'MZ_config' && k !== 'RPGMV Config' && k !== 'RPG Config') { window.localStorage.removeItem(k); }
                }
            """ : ""
            let script = """
            (function(){
              var data = JSON.parse(atob('\(base64)'));
            \(clearBlock)
              var count = 0;
              var error = null;
              for (var k in data) {
                try { window.localStorage.setItem(k, data[k]); count++; }
                catch (e) { error = (e && e.name) ? e.name : String(e); break; }
              }
              return JSON.stringify({ count: count, error: error });
            })()
            """
            guard let text = try? await webView.evaluateJavaScript(script) as? String,
                  let resultData = text.data(using: .utf8),
                  let result = try? JSONSerialization.jsonObject(with: resultData) as? [String: Any],
                  let count = result["count"] as? Int else {
                DebugLog.log("saves: localStorage write FAILED at chunk \(index + 1)/\(chunks.count) (no result from the web view) — wrote \(written)/\(values.count) key(s)")
                return false
            }
            written += count
            if let error = result["error"] as? String {
                DebugLog.log("saves: localStorage write FAILED at chunk \(index + 1)/\(chunks.count) (\(error)) — wrote \(written)/\(values.count) key(s), stopping")
                return false
            }
            if count != chunkKeys.count {
                DebugLog.log("saves: localStorage write FAILED at chunk \(index + 1)/\(chunks.count) (wrote \(count)/\(chunkKeys.count) keys, no error reported) — wrote \(written)/\(values.count) key(s)")
                return false
            }
        }
        if chunks.count > 1 {
            DebugLog.log("saves: localStorage write ok — \(values.count) key(s) in \(chunks.count) chunk(s)")
        }
        return written == values.count
    }

    /// Sort rank for the localStorage write order: globals first
    /// (the Load list needs them), then playable slots 1-20 in
    /// order, then everything else by key. The tuple sorts the
    /// way it reads.
    private static func writeRank(_ key: String) -> (Int, Int, String) {
        if key == "RPG Global" || key == "RPG GlobalData" { return (0, 0, key) }
        if let n = slotNumber(of: key), n >= 1, n <= 20 { return (0, n, key) }
        return (1, 0, key)
    }

    // MARK: - Sync

    /// Export the web view's current save keys into a profile's
    /// files (atomic writes). Returns how many keys were written.
    @MainActor
    @discardableResult
    static func exportCurrent(game: GameInfo, profile: String, from webView: WKWebView) async -> Int {
        guard let all = await readLocalStorage(from: webView) else { return 0 }
        var saves = all.filter { isSaveKey($0.key) }
        // Build 40: file slots live in the backend map, not in
        // localStorage — merge them in, map winning for its
        // keys (a slot the game overwrote mid-session is newest
        // in the map, not in localStorage). The preload page
        // has no map, so this is '{}' there and a no-op.
        if let mapText = try? await webView.evaluateJavaScript(
            "window.__iosrpgmSaveMapExport ? window.__iosrpgmSaveMapExport() : '{}'"
        ) as? String,
        let data = mapText.data(using: .utf8),
        let pairs = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            for (key, value) in pairs where isMapKey(key) { saves[key] = value }
        }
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

    /// Build 154 — rescue localStorage-only saves into the
    /// profile. Reads the web view's localStorage save keys and
    /// writes, as profile files, only the ones the profile does
    /// NOT already have. Never overwrites an existing profile
    /// file (the profile file wins on conflict), and never
    /// rescues a key deleted via Manage Saves (the
    /// deleted-keys sidecar). Returns how many keys were
    /// rescued. Called from syncBeforeLaunch before
    /// writeLocalStorage clears localStorage, so a slot save
    /// that only lived in localStorage (the file persist never
    /// landed, e.g. the session was terminated, or the save
    /// predates build 154) is filed instead of wiped. Only
    /// called when localStorage plausibly holds this game's
    /// saves (lastLoadedGame is this game).
    @MainActor
    private static func rescueLocalStorageOnlyKeys(game: GameInfo, profile: String, from webView: WKWebView) async -> Int {
        guard let all = await readLocalStorage(from: webView) else { return 0 }
        let dir = profileDir(for: game, profile: profile)
        let existing = Set(saveFiles(for: game, profile: profile).map(\.key))
        let deleted = deletedKeys(in: dir)
        var rescued = 0
        for (key, value) in all where isSaveKey(key) && !existing.contains(key) && !deleted.contains(key) {
            let url = dir.appendingPathComponent(fileName(for: key))
            do {
                try value.write(to: url, atomically: true, encoding: .utf8)
                rescued += 1
            } catch {
                DebugLog.log("saves: rescue failed for key \"\(key)\": \(error.localizedDescription)")
            }
        }
        return rescued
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
        // Build 45 — boot timing: the sync is on the critical
        // path (it runs before the game page loads), so its
        // duration is logged on the profile line.
        let syncStart = Date.now
        // Heal the profile first: files saved under the old
        // wrong "RPGMV FileN" shape (build 25-38 imports) are
        // renamed to the key the engine reads, when the correct
        // file does not already exist — so a launch alone, with
        // no re-import, can already make Continue work.
        let repaired = repairMisnamedKeys(in: profileDir(for: game, profile: profile), game: game)
        if !repaired.isEmpty {
            DebugLog.log("saves: repaired \(repaired.count) misnamed save file(s) in profile \"\(profile)\": \(repaired.joined(separator: ", "))")
        }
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
        // Build 154: rescue localStorage-only saves before the
        // sync below wipes localStorage. writeLocalStorage clears
        // every save key, then sets only the profile's keys — a
        // slot save that only lives in localStorage (the file
        // persist never landed, e.g. the session was terminated
        // before it ran, or the save predates build 154) would
        // be destroyed by this sync. When localStorage plausibly
        // holds THIS game's progress (lastLoadedGame is this
        // game), file any save key the profile does not already
        // have — never overwriting an existing profile file (the
        // profile file wins) and never resurrecting a key
        // deleted via Manage Saves (the deleted-keys sidecar).
        // When localStorage holds ANOTHER game's saves, keep the
        // current behaviour: those keys are cleared, and that
        // game's durable copy is its own profile.
        if UserDefaults.standard.string(forKey: Key.lastLoadedGame) == game.folderName {
            let rescued = await rescueLocalStorageOnlyKeys(game: game, profile: profile, from: webView)
            if rescued > 0 {
                DebugLog.log("saves: rescued \(rescued) localStorage-only save key(s) into profile \"\(profile)\" before sync")
            }
        }
        var values: [String: String] = [:]
        var converted: [String] = []
        // Re-read: the rescue may have added files.
        for file in saveFiles(for: game, profile: profile) {
            guard let raw = try? String(contentsOf: file.url, encoding: .utf8) else { continue }
            // Normalize to the Base64 form the engine reads, so a
            // profile imported by an older build (or holding a
            // UTF16/plain-JSON value) heals on launch — and the
            // exit export then persists the converted value back
            // to the profile file.
            let (value, form) = normalizedSaveValue(raw)
            values[file.key] = value
            if form == "UTF16 → LZString" || form == "plain JSON → LZString" {
                converted.append("\(file.key) (\(form))")
            }
        }
        // Build 40: file slots go to the backend map (served by
        // the server endpoint — no 5 MB quota), and only the
        // small keys (globals, Drill, "bak") go to localStorage.
        // A 43-save profile is ~13 MB; writing it all to
        // localStorage failed at chunk 6/10 in build 39.
        let mapKeys = values.keys.filter(isMapKey).sorted()
        let lsValues = values.filter { !isMapKey($0.key) }
        let ok = await writeLocalStorage(lsValues, into: webView)
        UserDefaults.standard.set(game.folderName, forKey: Key.lastLoadedGame)
        let syncMs = Int(Date.now.timeIntervalSince(syncStart) * 1000)
        DebugLog.log("saves: loaded profile \"\(profile)\" (\(mapKeys.count) file slot(s) via backend map, \(lsValues.count) key(s) in localStorage) for \"\(game.folderName)\" ok=\(ok) in \(syncMs) ms")
        if !converted.isEmpty {
            DebugLog.log("saves: sync normalized \(converted.count) value(s) to the Base64 form the engine reads: \(converted.joined(separator: ", "))")
        }
        // Read-back: verify every key actually landed and is
        // readable by the engine — the write can fail partway
        // (localStorage quota) and the game would silently see
        // no saves. Actual keys and filenames are logged, never
        // display names: "File1" on screen is ambiguous between
        // "RPG File1" (read by the game) and "RPGMV File1"
        // (read by nothing). Map keys are verified against the
        // endpoint's JSON, not localStorage — the game page
        // fetches them from there, and the shim clears them
        // from localStorage on load.
        await logReadBack(expected: lsValues, mapKeys: mapKeys, game: game, profile: profile, from: webView)
    }

    /// Read localStorage back after the sync write and verify
    /// every expected key: present with a value the engine can
    /// decompress and parse, or named with its failure kind
    /// (not-present / empty / decompress-null / parse-fail).
    /// Logs one summary line with the slot lists as they
    /// actually are in localStorage (1-20 vs above-20) — that
    /// is what decides whether the title screen's Continue is
    /// enabled. Map keys (build 40) are verified against the
    /// server endpoint's JSON instead: the game page fetches
    /// them from there, and the shim clears them from
    /// localStorage on load — so localStorage is the wrong
    /// place to look for them. The slot lists merge both
    /// stores, because Continue reads through the shim.
    @MainActor
    private static func logReadBack(expected: [String: String], mapKeys: [String], game: GameInfo, profile: String, from webView: WKWebView) async {
        guard let actual = await readLocalStorage(from: webView) else {
            DebugLog.log("saves: readback profile \"\(profile)\": could not read localStorage back")
            return
        }
        var present = 0
        var missing: [String] = []
        var empty: [String] = []
        var bad: [String] = []
        var mzZip: [String] = []
        for key in expected.keys.sorted() {
            guard let value = actual[key] else { missing.append(key); continue }
            present += 1
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { empty.append(key); continue }
            let decompressed = LZString.decompressFromBase64(trimmed)
            if let json = decompressed, !json.isEmpty,
               (try? JSONSerialization.jsonObject(with: Data(json.utf8))) != nil {
                continue // ok — decompresses and parses
            }
            // MZ saves are pako-zipped, not LZString — a value
            // whose Base64 decodes to a zlib stream is an MZ
            // save, flagged separately rather than as corrupt.
            // Build 155: a RAW pako value (an MZ .rpgsave's
            // content — a binary string, not base64) is not
            // Base64 at all, so the check below misses it. Test
            // the untrimmed value for a pako stream first:
            // trimming a pako stream can eat its last byte (see
            // normalizedSaveValue), so the trimmed form must not
            // be the one tested.
            if let json = pakoInflatedJSON(value), looksLikeSaveJSON(json) {
                mzZip.append(key)
            } else if let data = Data(base64Encoded: trimmed), data.first == 0x78 {
                mzZip.append(key)
            } else if decompressed == nil || decompressed == "" {
                bad.append("\(key) (decompress-null)")
            } else {
                bad.append("\(key) (parse-fail)")
            }
        }
        var slotsInRange: [Int] = []
        var slotsAbove: [Int] = []
        for key in actual.keys {
            guard isSaveKey(key), let n = slotNumber(of: key) else { continue }
            if n >= 1 && n <= 20 { slotsInRange.append(n) } else if n > 20 { slotsAbove.append(n) }
        }
        // Build 40: the map's slots (verified against the
        // endpoint below) count for the slot lists too — the
        // title screen's Continue reads through the shim, so a
        // slot that is only in the map still enables it.
        var mapServed: [String] = []
        var mapMissing: [String] = []
        if !mapKeys.isEmpty {
            if let (json, _) = GameSaveBackend.saveMapJSON(game: game, profile: profile),
               let data = json.data(using: .utf8),
               let served = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
                for key in mapKeys.sorted() {
                    if served[key] != nil { mapServed.append(key) } else { mapMissing.append(key) }
                }
            } else {
                mapMissing = mapKeys.sorted()
            }
            for key in mapServed {
                if let n = slotNumber(of: key) {
                    if n >= 1 && n <= 20 { slotsInRange.append(n) } else if n > 20 { slotsAbove.append(n) }
                }
            }
        }
        slotsInRange.sort()
        slotsAbove.sort()
        // The old read-back line logged "X/Y key(s) present"
        // against the localStorage write alone; now the two
        // stores are named separately (the total is the same
        // shape as before: localStorage present + map served).
        var line = "saves: readback profile \"\(profile)\": \(present)/\(expected.count) localStorage key(s) present, \(mapServed.count)/\(mapKeys.count) file slot(s) in backend map, slots 1-20=\(slotsInRange), above-20=\(slotsAbove)"
        if !missing.isEmpty { line += ", missing=[\(missing.joined(separator: ", "))]" }
        if !empty.isEmpty { line += ", empty=[\(empty.joined(separator: ", "))]" }
        if !bad.isEmpty { line += ", bad=[\(bad.joined(separator: ", "))]" }
        if !mzZip.isEmpty { line += ", mz-zip (not LZString-verified)=[\(mzZip.joined(separator: ", "))]" }
        if !mapMissing.isEmpty { line += ", map missing=[\(mapMissing.joined(separator: ", "))]" }
        DebugLog.log(line)
    }

    // MARK: - Backend persist (build 40)

    /// Write one file-slot value to the profile, called from
    /// the save-backend shim (via RPGConsoleHandler.onSave)
    /// whenever the game saves a slot. Atomic: the file is
    /// either the new save or the old one, never a half-write.
    /// Runs on a background queue (the handler is on the main
    /// thread and must never block on disk I/O). Only keys
    /// and byte counts are logged — never the value itself.
    /// Non-map keys are ignored: they live in localStorage
    /// and are exported on exit as before.
    ///
    /// Build 45: the two global keys ("RPG Global", "RPG
    /// GlobalData") are persisted too. The shim posts them
    /// whenever the game saves its global info, so the
    /// profile's global file stays current for the next
    /// launch's map fetch — a stale global file is what greyed
    /// Continue for the imported saves (the headers lived in
    /// another profile while the active profile's file never
    /// got them). Other non-map keys are still ignored.
    static func persistSaveKey(game: GameInfo, profile: String, key: String, value: String) {
        guard isMapKey(key) || key == "RPG Global" || key == "RPG GlobalData" else { return }
        DispatchQueue.global(qos: .utility).async {
            let dir = profileDir(for: game, profile: profile)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                DebugLog.log("saves: persist failed for key \"\(key)\": couldn't create profile folder (\(error.localizedDescription))")
                return
            }
            let url = dir.appendingPathComponent(fileName(for: key))
            do {
                try value.write(to: url, atomically: true, encoding: .utf8)
                // Build 154: a re-save after a Manage Saves
                // deletion is a live save again — drop the
                // deleted-key note so the launch rescue can
                // see it.
                clearDeletedKey(key, dir: dir)
                DebugLog.log("saves: persisted key \"\(key)\" (\(value.utf8.count) bytes) to profile \"\(profile)\"")
            } catch {
                DebugLog.log("saves: persist failed for key \"\(key)\": \(error.localizedDescription)")
            }
        }
    }

    /// Delete one file-slot value from the profile, called
    /// from the save-backend shim when the game deletes a slot.
    /// Build 45: the two global keys are removed too,
    /// mirroring persistSaveKey above.
    static func removeSaveKey(game: GameInfo, profile: String, key: String) {
        guard isMapKey(key) || key == "RPG Global" || key == "RPG GlobalData" else { return }
        DispatchQueue.global(qos: .utility).async {
            let url = profileDir(for: game, profile: profile).appendingPathComponent(fileName(for: key))
            try? FileManager.default.removeItem(at: url)
            DebugLog.log("saves: removed key \"\(key)\" from profile \"\(profile)\"")
        }
    }

    // MARK: - Backup / Import / Share

    /// Zip one profile's save files into
    /// Documents/Saves/<game>/backups/<profile>-<timestamp>.zip, so
    /// it shows up in the Files app. Throws when there is nothing
    /// to back up or the zip could not be written.
    static func backupProfileZip(game: GameInfo, profile: String) throws -> URL {
        let dir = profileDir(for: game, profile: profile)
        guard !saveFiles(for: game, profile: profile).isEmpty else {
            throw NSError(domain: "iOSRPGM", code: 1,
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
            throw NSError(domain: "iOSRPGM", code: 2,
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
            throw NSError(domain: "iOSRPGM", code: 3,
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
    ///   - A .zip of save files, entries at any depth — an
    ///     autobackup.zip keeps its saves under a folder
    ///     (primary/…), and its dated …saves.zip full backups hold
    ///     a whole Saves folder tree. The old code only placed
    ///     .json files, so a zip of bare-named saves imported
    ///     nothing and reported only "No save files were found in
    ///     that import." — with nothing in the log saying what was
    ///     actually in the zip. When zero files match, the zip's
    ///     full entry list (name + size) is logged and the UI
    ///     message says how many entries the zip had.
    ///   - Bare names (the bare-name convention) are mapped to the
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
        // Heal the profile first: files saved under the old
        // wrong "RPGMV FileN" shape (build 25-38 imports) are
        // renamed to the key the engine reads, when the correct
        // file does not already exist.
        let repaired = repairMisnamedKeys(in: dir, game: game)
        if !repaired.isEmpty {
            DebugLog.log("saves: repaired \(repaired.count) misnamed save file(s) in profile \"\(profile)\": \(repaired.joined(separator: ", "))")
        }
        // The keys this game actually uses, from ALL its profiles
        // — a bare name is mapped against these first, so an
        // import into a fresh empty profile still learns the right
        // key shape from Profile 1 instead of guessing from the
        // engine badge (this game writes "RPG File1" / "RPG
        // GlobalData" / "RPG Global", despite its MV badge — the
        // badge must never be trusted for the key shape, see
        // keyForImportedName).
        let existingKeys = Set(profiles(for: game).flatMap { saveFiles(for: game, profile: $0).map(\.key) })
        if !existingKeys.isEmpty {
            DebugLog.log("saves: import knows \(existingKeys.count) existing key(s) for \"\(game.folderName)\": \(existingKeys.sorted().joined(separator: ", "))")
        }
        // Keys taken so far: the existing ones plus the ones
        // placed earlier in this import. The above-20 remap
        // picks the lowest free playable slot against this set,
        // so two imported slots can never collide on one.
        var takenKeys = existingKeys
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
                throw NSError(domain: "iOSRPGM", code: 7,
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
            guard let enumerator = fm.enumerator(at: temp, includingPropertiesForKeys: [.contentModificationDateKey], options: []) else {
                throw NSError(domain: "iOSRPGM", code: 4,
                              userInfo: [NSLocalizedDescriptionKey: "That zip couldn't be read."])
            }
            var extracted: [URL] = []
            for case let file as URL in enumerator {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: file.path, isDirectory: &isDir), !isDir.boolValue else { continue }
                extracted.append(file)
            }
            // Reserve the playable slots this batch will genuinely
            // fill: an above-20 remap must never take a slot that
            // a real low slot in the same import is about to use
            // — otherwise the low slot's placement would overwrite
            // the remapped save. (Without this, file67 remapped
            // to File1 and file1 then clobbered it.) A "bak"
            // file reserves nothing: the backup key is not a
            // playable slot.
            for file in extracted {
                let base = file.deletingPathExtension().lastPathComponent
                guard !base.lowercased().hasSuffix("bak") else { continue }
                if let n = fileSlot(of: file), n >= 1, n <= 20 {
                    takenKeys.insert("RPG File\(n)")
                }
            }
            extracted.sort { a, b in
                // Above-20 slots first, newest first, so the most
                // recent saves get the free playable slots.
                let aAbove = (fileSlot(of: a) ?? 0) > 20
                let bAbove = (fileSlot(of: b) ?? 0) > 20
                if aAbove != bAbove { return aAbove }
                if aAbove {
                    let aDate = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let bDate = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    if aDate != bDate { return aDate > bDate }
                    return (fileSlot(of: a) ?? 0) > (fileSlot(of: b) ?? 0)
                }
                return false
            }
            for file in extracted {
                if placeSaveFile(file, game: game, dir: dir, takenKeys: &takenKeys) {
                    imported += 1
                } else {
                    skipped.append(file.path.replacingOccurrences(of: temp.path + "/", with: ""))
                }
            }
        } else if isSaveLikeFile(url) {
            entries.append((name: url.lastPathComponent, size: size))
            if placeSaveFile(url, game: game, dir: dir, takenKeys: &takenKeys) {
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
            // isn't a dead end — build 25: an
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
            throw NSError(domain: "iOSRPGM", code: 6,
                          userInfo: [NSLocalizedDescriptionKey: "No save files were found in that import (the file had \(entries.count) entr\(entries.count == 1 ? "y" : "ies")). Backups are a zip of bare-named saves (file1, global, …) — the debug log in Files lists everything that was in it."])
        }
        DebugLog.log("saves: imported \(imported) save file(s) into profile \"\(profile)\" for \"\(game.folderName)\" — profile now has \(total) file(s)\(skipped.isEmpty ? "" : "; skipped \(skipped.count): \(skipped.joined(separator: ", "))")")
        // Name the remap outcome: how many above-20 slots got a
        // playable slot, and which ones are still stranded above
        // 20 (no free slot 1-20 was left — the read-back at
        // launch lists them too).
        let remapped = importedSlotNames(for: game, profile: profile)
        let stranded = saveFiles(for: game, profile: profile)
            .compactMap { slotNumber(of: $0.key) }.filter { $0 > 20 }.sorted()
        if !remapped.isEmpty || !stranded.isEmpty {
            DebugLog.log("saves: import remap — \(remapped.count) above-20 slot(s) moved into free playable slots (\(remapped.map { "file\($0.value) → \($0.key)" }.sorted().joined(separator: ", "))); stranded above 20 (no free slot): \(stranded.isEmpty ? "none" : stranded.map(String.init).joined(separator: ", "))")
        }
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
    /// (drill_… — including drill2_global, which starts with
    /// "drill2", not "drill_"), or something that already is a
    /// localStorage key.
    private static func isSaveLikeName(_ base: String) -> Bool {
        let lower = base.lowercased()
        if fileNumberSuffix(of: base, after: "file") != nil { return true }
        if lower == "global" || lower == "globaldata" { return true }
        if lower.hasPrefix("drill") { return true }
        if lower.hasPrefix("rpgmv ") || lower.hasPrefix("rpg ") || lower.hasPrefix("mz_") { return true }
        return false
    }

    /// Normalize one stored save value to the base64 LZString
    /// form the engine reads (`LZString.decompressFromBase64`).
    /// Returns the value to store and a short description of
    /// what it was. Plain JSON (starts with { or [) is
    /// compressed — the engine cannot read it raw, its
    /// decompress returns null. A value that decompresses from
    /// base64 to JSON is already right and is stored untouched.
    /// A value that decompresses from UTF16 to JSON (another
    /// export form) is re-compressed to base64. Anything
    /// else is stored untouched and flagged — the sync read-back
    /// will name it, so it is never silently lost.
    /// Build 155 — inflate a raw pako/zlib save value (an MZ
    /// .rpgsave's content: a binary string, one char per deflate
    /// byte) to its JSON. Returns nil when the value is not a
    /// pako stream or does not inflate. The cheap header
    /// pre-check (first byte 0x78, and the 2-byte zlib header
    /// checksum) means non-pako values fail fast without an
    /// inflate attempt. The string is converted to its deflate
    /// bytes via ISO Latin-1 (one byte per char); a char above
    /// U+00FF cannot be a pako byte and fails the conversion.
    /// Used by normalizedSaveValue (so a pako value is never
    /// trimmed or mislabelled), the global validators, and the
    /// read-back (so a real MZ save is flagged mz-zip, not
    /// corrupt).
    static func pakoInflatedJSON(_ value: String) -> String? {
        guard let latin = value.data(using: .isoLatin1), latin.count >= 2 else { return nil }
        let b0 = latin[0], b1 = latin[1]
        guard b0 == 0x78, (Int(b0) * 256 + Int(b1)) % 31 == 0 else { return nil }
        guard let inflated = try? (latin as NSData).decompressed(using: .zlib) as Data,
              let json = String(data: inflated, encoding: .utf8),
              !json.isEmpty else { return nil }
        return json
    }

    /// Build 155 — deflate a JSON string to the raw pako/zlib
    /// binary string the MZ engine reads (one char per deflate
    /// byte, as `pako.deflate(json, { to: "string" })` produces).
    /// Any valid zlib stream inflates under pako, so the
    /// compressor's level does not matter. Nil on any failure —
    /// callers keep the old value instead.
    static func pakoDeflatedString(_ json: String) -> String? {
        guard let data = json.data(using: .utf8), !data.isEmpty,
              let compressed = try? (data as NSData).compressed(using: .zlib) as Data,
              let str = String(data: compressed, encoding: .isoLatin1),
              !str.isEmpty else { return nil }
        return str
    }

    static func normalizedSaveValue(_ rawValue: String) -> (value: String, form: String) {
        // Build 155: an MZ pako value is a BINARY string — its
        // first byte is always 0x78 (zlib header) and its last
        // byte is arbitrary deflate data. Trimming it corrupts
        // ~1 in 22 saves (measured 9/200 in the build-155
        // harness round-trip: the last byte is a whitespace
        // byte and the trimmed stream no longer inflates).
        // Check pako on the UNTRIMMED raw first and return it
        // byte-exact when it inflates to save JSON; also try
        // the trimmed form, so a file-added trailing newline
        // does not hide a valid stream. A trim that ate a
        // stream byte fails both inflates, so a corrupt value
        // is never served as pako.
        if let json = pakoInflatedJSON(rawValue), looksLikeSaveJSON(json) {
            return (rawValue, "pako")
        }
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return ("", "empty") }
        if let json = pakoInflatedJSON(value), looksLikeSaveJSON(json) {
            return (value, "pako")
        }
        // Build 156: a base64-encoded pako value (a save stored
        // as base64 of the zlib stream). Decode it, inflate to
        // verify, and return the RAW pako string so the engine
        // reads it directly. The JS bridge has the same branch
        // as a backstop for values that reach the page
        // un-normalised.
        if let decoded = Data(base64Encoded: value),
           let decodedStr = String(data: decoded, encoding: .isoLatin1),
           let json = pakoInflatedJSON(decodedStr), looksLikeSaveJSON(json) {
            return (decodedStr, "base64pako")
        }
        if value.hasPrefix("{") || value.hasPrefix("[") {
            return (LZString.compressToBase64(value), "plain JSON → LZString")
        }
        if let json = LZString.decompressFromBase64(value), looksLikeSaveJSON(json) {
            return (value, "lzstring")
        }
        if let json = LZString.decompressFromUTF16(value), looksLikeSaveJSON(json) {
            return (LZString.compressToBase64(json), "UTF16 → LZString")
        }
        return (value, "unknown encoding — stored as-is")
    }

    private static func looksLikeSaveJSON(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("{") || t.hasPrefix("[")
    }

    /// The key for a "fileN" / "fileNbak" style name under
    /// `prefix` ("file", "RPG File", "RPGMV File", "MZ File",
    /// "RPGMV_file", "MZ_file"). Slots 1-20 map to "RPG FileN";
    /// a "bak" suffix maps to the engine's backup key "RPG
    /// FileNbak" — never to the slot itself, or the backup would
    /// overwrite the live save. Slots above 20 remap to the
    /// lowest free playable slot (the original number is
    /// returned so the caller can record it in the sidecar), or
    /// stay as "RPG FileN" when no playable slot is free. Nil
    /// when the name has no numeric slot.
    private static func fileKey(base: String, prefix: String, takenKeys: Set<String>) -> (key: String, remappedFrom: Int?)? {
        guard base.lowercased().hasPrefix(prefix.lowercased()) else { return nil }
        var rest = String(base.dropFirst(prefix.count))
        var isBak = false
        if rest.lowercased().hasSuffix("bak") { isBak = true; rest = String(rest.dropLast(3)) }
        guard !rest.isEmpty, rest.allSatisfy(\.isNumber), let num = Int(rest), num > 0 else { return nil }
        if isBak { return ("RPG File\(num)bak", nil) }
        if num <= 20 { return ("RPG File\(num)", nil) }
        if let free = freeFileSlot(excluding: takenKeys) { return ("RPG File\(free)", num) }
        return ("RPG File\(num)", nil)
    }

    /// Rename profile files whose keys use the old wrong "RPGMV
    /// ..." shape to the key the engine actually reads. Never
    /// overwrites: when the correct file already exists, the
    /// misnamed file is left alone (the import's placement pass
    /// supersedes it — see placeSaveFile's stale-duplicate
    /// cleanup). Returns the renames performed, as
    /// "old → new", for logging. The game's own odd keys are
    /// untouched: "RPG FileRPG drill_global" (a plugin key the
    /// game itself wrote — it is in Profile 1's migrated keys)
    /// matches no pattern here, and neither do "drill_global",
    /// "RPG File5bak", or any "RPG FileN" key.
    @discardableResult
    static func repairMisnamedKeys(in dir: URL, game: GameInfo) -> [String] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
        var renames: [String] = []
        for url in urls {
            guard let key = key(fromFileName: url.lastPathComponent) else { continue }
            let corrected: String?
            // fileNumberSuffix strips a "bak" suffix from its
            // result, so preserve it here: "RPGMV File5bak" is
            // the engine's backup key for slot 5 and repairs to
            // "RPG File5bak", never to the live slot.
            let isBak = key.lowercased().hasSuffix("bak")
            let bak = isBak ? "bak" : ""
            if let n = fileNumberSuffix(of: key, after: "RPGMV File") {
                corrected = "RPG File\(n)\(bak)"
            } else if key == "RPGMV GlobalData" {
                corrected = "RPG GlobalData"
            } else if key == "RPGMV Global" {
                corrected = engineGlobalKey(game: game)
            } else if let n = fileNumberSuffix(of: key, after: "RPGMV_file") {
                corrected = "RPG File\(n)\(bak)"
            } else if let n = fileNumberSuffix(of: key, after: "MZ_file") {
                corrected = "RPG File\(n)\(bak)"
            } else if key.lowercased() == "rpgmv_global" {
                corrected = engineGlobalKey(game: game)
            } else if key.lowercased() == "mz_global" {
                corrected = "RPG GlobalData"
            } else {
                corrected = nil
            }
            guard let target = corrected, target != key else { continue }
            let dest = dir.appendingPathComponent(fileName(for: target))
            guard !fm.fileExists(atPath: dest.path) else { continue }
            do {
                try fm.moveItem(at: url, to: dest)
                renames.append("\"\(key)\" → \"\(target)\"")
            } catch {
                DebugLog.log("saves: repair could not rename \"\(key)\": \(error.localizedDescription)")
            }
        }
        return renames
    }

    /// The misnamed file a correctly-placed key supersedes, if
    /// any — "RPG File5" supersedes "RPGMV File5.json",
    /// "RPG GlobalData" supersedes "RPGMV GlobalData.json",
    /// "RPG Global" supersedes "RPGMV Global.json". Used by
    /// placeSaveFile to remove a stale duplicate after a fresh
    /// import writes the correct key.
    private static func misnamedCounterpart(of key: String, dir: URL) -> URL? {
        let counterpart: String?
        if let n = slotNumber(of: key) {
            counterpart = "RPGMV File\(n)"
        } else if key == "RPG GlobalData" {
            counterpart = "RPGMV GlobalData"
        } else if key == "RPG Global" {
            counterpart = "RPGMV Global"
        } else {
            counterpart = nil
        }
        guard let name = counterpart else { return nil }
        let url = dir.appendingPathComponent(fileName(for: name))
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Copy one save file into a profile folder under its
    /// localStorage-key name. Returns false when it could not be
    /// placed (and logs why — the caller counts it as skipped).
    private static func placeSaveFile(_ file: URL, game: GameInfo, dir: URL, takenKeys: inout Set<String>) -> Bool {
        let base = file.deletingPathExtension().lastPathComponent
        guard !base.isEmpty else { return false }
        guard let mapped = keyForImportedName(base, game: game, takenKeys: takenKeys) else {
            DebugLog.log("saves: import skipped \"\(file.lastPathComponent)\": name doesn't look like a save")
            return false
        }
        let key = mapped.key
        guard let rawValue = try? String(contentsOf: file, encoding: .utf8) else {
            DebugLog.log("saves: import skipped \"\(file.lastPathComponent)\": could not be read as text")
            return false
        }
        var value = rawValue
        if value.hasPrefix("\u{FEFF}") { value.removeFirst() } // UTF-8 BOM
        // Normalize to the Base64 LZString form the engine reads
        // (plain JSON and UTF16 values are converted; anything
        // else is stored untouched and flagged — see
        // normalizedSaveValue).
        let (normalized, form) = normalizedSaveValue(value)
        value = normalized
        let dest = dir.appendingPathComponent(fileName(for: key))
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try value.write(to: dest, atomically: true, encoding: .utf8)
            takenKeys.insert(key)
            if let orig = mapped.remappedFrom {
                noteImportedSlot(originalSlot: orig, remappedKey: key, dir: dir)
            } else {
                clearImportedSlot(forKey: key, dir: dir)
            }
            // A stale misnamed duplicate for this slot ("RPGMV
            // FileN") is superseded by the fresh import — remove
            // it so Manage Saves doesn't show the slot twice
            // under two different keys.
            if let stale = misnamedCounterpart(of: key, dir: dir) {
                try? FileManager.default.removeItem(at: stale)
                DebugLog.log("saves: import removed stale misnamed duplicate \"\(stale.lastPathComponent)\" (superseded by \"\(key)\")")
            }
            var detail = "saves: import \"\(file.lastPathComponent)\" → key \"\(key)\" (\(form))"
            if let orig = mapped.remappedFrom {
                detail += " — slot \(orig) is above the 20-slot range, remapped into a free playable slot (shown as \"File \(slotNumber(of: key) ?? 0) (was File \(orig))\")"
            }
            DebugLog.log(detail)
            return true
        } catch {
            DebugLog.log("saves: couldn't import save file \"\(file.lastPathComponent)\": \(error.localizedDescription)")
            return false
        }
    }

    /// The localStorage key a bare imported name means, for THIS
    /// game, plus the original slot when the name was remapped
    /// (an above-20 slot moved into a free playable slot).
    ///
    /// The key shape is the ENGINE's, not the badge's — and the
    /// badge is not trusted for it. MV and MZ both store slots
    /// as "RPG FileN" (MV rpg_managers.js `webStorageKey`
    /// returns 'RPG File%1' for savefileId > 0; MZ the same),
    /// MV's global is "RPG Global" (same source, savefileId
    /// 0), MZ's global is "RPG GlobalData", and this MV game's
    /// Drill/XdRs global plugins also write "RPG GlobalData"
    /// (it is in Profile 1's migrated keys). The old code built
    /// "RPGMV FileN" / "RPGMV GlobalData" for MV from the badge
    /// — a key NO engine reads — so every bare slot that Profile
    /// 1 did not already have landed under a key the game never
    /// checks, and the title screen's Continue stayed dimmed
    /// with 43 saves in the profile (2026-12-07 video: File1-8
    /// and more all present, Continue greyed out). Rule 1
    /// (match a key the game's profiles already have) still
    /// wins whenever it can; the engine defaults below are only
    /// the fallback. "RPG Global" vs "RPG GlobalData" stay
    /// distinct instead of merging.
    ///
    /// Order matters:
    ///   1. A key the game's profiles already have (or one
    ///      placed earlier in this import), matched by its bare
    ///      form — e.g. "file5" matches the
    ///      profile's "RPG File5", "GlobalData" matches "RPG
    ///      GlobalData", "global" matches "RPG Global".
    ///   1b. A name that already is a key, normalized to the
    ///      engine's shape: "RPGMV FileN" (our old bad default)
    ///      → "RPG FileN" (slots above 20 remap — see fileKey);
    ///      "RPG GlobalData" / "RPG Global" / "drill_…" → as-is
    ///      (real keys).
    ///   2. Our own old underscore export format ("RPGMV_file1",
    ///      "MZ_global") — repaired to the engine's real key
    ///      shape, so our own old backups still import.
    ///   3. Bare names, from the engine default:
    ///      fileN → "RPG FileN" (both engines); global → the
    ///      engine's global key; GlobalData → "RPG GlobalData".
    ///   4. Anything else key-shaped ("MZ_…", "RPG …") → as-is.
    /// Returns nil when the name doesn't look like a save at all.
    private static func keyForImportedName(_ base: String, game: GameInfo, takenKeys: Set<String>) -> (key: String, remappedFrom: Int?)? {
        let lower = base.lowercased()
        // 1. A key the game's profiles already have (or one
        //    placed earlier in this import), matched by its bare
        //    form (engine prefix stripped, case-insensitive).
        for key in takenKeys {
            if displayName(for: key).lowercased() == lower || key.lowercased() == lower {
                return (key, nil)
            }
        }
        // 1b. A name that already is a key, normalized to the
        //     engine's shape.
        if let mapped = fileKey(base: base, prefix: "RPGMV File", takenKeys: takenKeys) { return mapped }
        if let mapped = fileKey(base: base, prefix: "RPG File", takenKeys: takenKeys) { return mapped }
        if let mapped = fileKey(base: base, prefix: "MZ File", takenKeys: takenKeys) { return mapped }
        if lower == "rpg globaldata" || lower == "rpg global" || lower.hasPrefix("drill") {
            return (base, nil)
        }
        // 2. Our own old underscore export format, repaired.
        if let mapped = fileKey(base: base, prefix: "RPGMV_file", takenKeys: takenKeys) { return mapped }
        if let mapped = fileKey(base: base, prefix: "MZ_file", takenKeys: takenKeys) { return mapped }
        if lower == "rpgmv_global" { return (engineGlobalKey(game: game), nil) }
        if lower == "mz_global" { return ("RPG GlobalData", nil) }
        // 3. Bare names, from the engine default.
        if let mapped = fileKey(base: base, prefix: "file", takenKeys: takenKeys) { return mapped }
        if lower == "global" {
            return (engineGlobalKey(game: game), nil)
        }
        if lower == "globaldata" {
            return ("RPG GlobalData", nil)
        }
        // 4. Anything else key-shaped ("MZ_…", "RPG …") → as-is.
        if lower.hasPrefix("rpgmv ") || lower.hasPrefix("rpg ") || lower.hasPrefix("mz_") {
            return (base, nil)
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

    /// The save slot a file URL's bare name means ("file67" →
    /// 67, "RPG File67" → 67, "RPG File5bak" → 5, anything else
    /// → nil). Used only to order the import batch — the newest
    /// above-20 slots get the free playable slots first.
    private static func fileSlot(of url: URL) -> Int? {
        let base = url.deletingPathExtension().lastPathComponent
        for prefix in ["file", "RPG File", "RPGMV File", "MZ File", "RPGMV_file", "MZ_file"] {
            if let n = fileNumberSuffix(of: base, after: prefix), let num = Int(n) {
                return num
            }
        }
        return nil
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
