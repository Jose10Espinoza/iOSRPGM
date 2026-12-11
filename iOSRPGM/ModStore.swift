import Foundation

/// Mods (build 79): folders of replacement files served in place of
/// the game's own files at the same relative path. Per-game mods live
/// in Documents/Mods/<game-folder>/, global mods in
/// Documents/Mods/Global/<engine>/ ("mv", "mz", "unknown"). The game
/// folder is never touched — the override happens at serve time in
/// LocalGameServer. Mods are discovered by scanning the disk (like
/// the library), so folders dropped in via the Files app just appear.
enum ModStore {

    // MARK: - Locations

    static var modsRoot: URL {
        GameLibrary.documentsDirectory.appendingPathComponent("Mods")
    }

    static func gameModsRoot(for game: GameInfo) -> URL {
        modsRoot.appendingPathComponent(game.folderName)
    }

    static func globalModsRoot(engine: GameEngine) -> URL {
        modsRoot.appendingPathComponent("Global").appendingPathComponent(engine.rawValue)
    }

    /// One mod folder on disk.
    struct Mod: Identifiable, Equatable {
        /// Folder name (the mod's display name).
        let name: String
        let url: URL
        /// State-file key: "game/<folder>/<mod>" or
        /// "global/<engine>/<mod>".
        let key: String
        var isEnabled: Bool
        var id: String { key }
    }

    enum Scope {
        case perGame(GameInfo)
        case global(GameEngine)
    }

    // MARK: - Enabled state (Documents/Mods/mod-state.json)

    /// A mod nobody has toggled is enabled; "Use Global Mods" is on
    /// unless Jose turned it off for that game. The state file only
    /// records choices that differ from those defaults, so deleting
    /// it resets everything to on.
    private struct ModState: Codable {
        var enabled: [String: Bool] = [:]
        var useGlobalMods: [String: Bool] = [:]
    }

    private static var stateURL: URL {
        modsRoot.appendingPathComponent("mod-state.json")
    }

    private static func loadState() -> ModState {
        guard let data = try? Data(contentsOf: stateURL),
              let state = try? JSONDecoder().decode(ModState.self, from: data) else {
            return ModState()
        }
        return state
    }

    private static func saveState(_ state: ModState) {
        do {
            try FileManager.default.createDirectory(at: modsRoot, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(state)
            try data.write(to: stateURL, options: .atomic)
        } catch {
            DebugLog.log("mods: couldn't save state (\(error.localizedDescription))")
        }
    }

    // MARK: - Discovery

    /// Mod folders in a root: subdirectories only, sorted by name.
    private static func scanMods(in root: URL, keyPrefix: String) -> [Mod] {
        let state = loadState()
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return [] }
        return names.sorted().compactMap { name -> Mod? in
            let url = root.appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return nil }
            let key = "\(keyPrefix)/\(name)"
            return Mod(name: name, url: url, key: key, isEnabled: state.enabled[key] ?? true)
        }
    }

    static func mods(for game: GameInfo) -> [Mod] {
        scanMods(in: gameModsRoot(for: game), keyPrefix: "game/\(game.folderName)")
    }

    static func globalMods(engine: GameEngine) -> [Mod] {
        scanMods(in: globalModsRoot(engine: engine), keyPrefix: "global/\(engine.rawValue)")
    }

    /// Engine sections for the Global Mods screen: MV and MZ always,
    /// Unknown only when it actually has mods.
    static func enginesWithGlobalMods() -> [GameEngine] {
        var engines: [GameEngine] = [.mv, .mz]
        if !globalMods(engine: .unknown).isEmpty { engines.append(.unknown) }
        return engines
    }

    static func useGlobalMods(for game: GameInfo) -> Bool {
        loadState().useGlobalMods[game.folderName] ?? true
    }

    static func setUseGlobalMods(_ value: Bool, for game: GameInfo) {
        var state = loadState()
        state.useGlobalMods[game.folderName] = value
        saveState(state)
    }

    static func setEnabled(_ mod: Mod, enabled: Bool) {
        var state = loadState()
        state.enabled[mod.key] = enabled
        saveState(state)
    }

    /// Enabled mod folders in serve order: per-game mods first
    /// (name order), then this engine's global mods — only when
    /// "Use Global Mods" is on for the game. Resolved once per
    /// server session, so mods apply the next time the game loads.
    static func enabledModFolders(for game: GameInfo) -> [(name: String, url: URL)] {
        var folders = mods(for: game).filter { $0.isEnabled }.map { (name: $0.name, url: $0.url) }
        if useGlobalMods(for: game) {
            folders += globalMods(engine: game.engine).filter { $0.isEnabled }.map { (name: $0.name, url: $0.url) }
        }
        return folders
    }

    // MARK: - Serve-time override

    /// The mod file at the same relative path as the game's file,
    /// first match wins. Returns nil when no enabled mod has it.
    /// The candidate is built component by component and must stay
    /// inside the mod folder — a ".." in the request path is
    /// already rejected by the server, but the check is kept here
    /// so this function is safe on its own.
    static func overrideURL(for relativePath: String, from modFolders: [(name: String, url: URL)]) -> (url: URL, modName: String)? {
        let components = relativePath.split(separator: "/").map(String.init)
        guard !components.isEmpty, !components.contains("..") else { return nil }
        let fm = FileManager.default
        for folder in modFolders {
            var candidate = folder.url
            for component in components { candidate.appendPathComponent(component) }
            candidate = candidate.standardizedFileURL
            guard candidate.path == folder.url.path || candidate.path.hasPrefix(folder.url.path + "/") else { continue }
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue {
                return (candidate, folder.name)
            }
        }
        return nil
    }

    // MARK: - Add / remove

    /// Copy a picked folder into a mods folder. Returns the mod's
    /// folder name. A folder already inside the destination is
    /// already a mod — no copy, its name is returned. A name clash
    /// gets " 2", " 3", ... The caller's security-scoped access
    /// must be held for the whole copy.
    static func addMod(from sourceURL: URL, to destinationRoot: URL) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: destinationRoot, withIntermediateDirectories: true)
        let source = sourceURL.standardizedFileURL
        let destRoot = destinationRoot.standardizedFileURL
        if source.path == destRoot.path || source.path.hasPrefix(destRoot.path + "/") {
            return source.lastPathComponent
        }
        let base = source.lastPathComponent
        var name = base
        var n = 2
        while fm.fileExists(atPath: destRoot.appendingPathComponent(name).path) {
            name = "\(base) \(n)"
            n += 1
        }
        try fm.copyItem(at: source, to: destRoot.appendingPathComponent(name))
        return name
    }

    /// Delete a mod folder (and drop its state entry). The game
    /// folder is never touched — mods live under Documents/Mods/.
    static func removeMod(_ mod: Mod) throws {
        try FileManager.default.removeItem(at: mod.url)
        var state = loadState()
        state.enabled.removeValue(forKey: mod.key)
        saveState(state)
    }
}
