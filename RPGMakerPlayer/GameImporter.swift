import Foundation

/// Turns a ZIP picked in the Files app into a game folder in
/// Documents/Games/<title>/.
///
/// Archive layouts handled (MV/MZ downloads ship in all three):
///   1. index.html at the archive root
///   2. index.html inside a www/ subfolder (the usual MV/MZ deploy layout)
///   3. everything one folder deep — a single top-level folder holding
///      either of the above (the usual "extract and run" download)
///
/// The located game root is moved into place as-is; anything else in the
/// archive (readmes, extra folders) is discarded with the staging area.
enum GameImporter {
    /// What an import returns: the new folder name, plus the
    /// plugin-compatibility report (build 27) — the scan runs on
    /// the finished folder, so the library can show "3 plugins
    /// turned off" right after the import instead of silently.
    struct ImportResult {
        let folderName: String
        let compatibility: PluginCompatReport
    }

    enum ImportError: LocalizedError {
        case noIndexFound
        case noIndexInFolder
        case emptyTitle

        var errorDescription: String? {
            switch self {
            case .noIndexFound:
                return "No RPG Maker game found in that ZIP — there's no index.html at the root, in a www/ folder, or one folder down. It may not be an MV/MZ game, or the archive may hold something else (like an installer)."
            case .noIndexInFolder:
                return "That folder isn't an MV/MZ game — there's no index.html at its root or in a www/ folder inside it. Pick the folder that holds index.html (or the www/ folder)."
            case .emptyTitle:
                return "Couldn't work out a name for this game."
            }
        }
    }

    /// Import an already-extracted game folder picked in Files (the
    /// manual-drop path that bypasses ZIP unpacking entirely). Copies the
    /// whole folder into Documents/Games/<title>/ and returns the new
    /// folder name. The folder must hold index.html at its root or in a
    /// www/ subfolder — that layout is kept as-is, since the library
    /// now understands www/ (see GameLibrary.gameRoot). If the folder is
    /// already a direct child of Games/ (i.e. the user picked it from
    /// inside the app's own folder), there is nothing to copy.
    static func importFolder(at sourceURL: URL, progress: AudioConverter.ImportProgress? = nil) async throws -> ImportResult {
        let fm = FileManager.default
        let gamesDir = GameLibrary.gamesDirectory
        try fm.createDirectory(at: gamesDir, withIntermediateDirectories: true)

        guard sourceURL.deletingLastPathComponent().standardizedFileURL != gamesDir.standardizedFileURL else {
            // Already in the library — just make sure it's a game.
            guard let gameRoot = GameLibrary.gameRoot(for: sourceURL) else {
                throw ImportError.noIndexInFolder
            }
            await convertAudioIfEnabled(in: gameRoot, progress: progress)
        await convertVideoIfEnabled(in: gameRoot, progress: progress)
            let game = GameInfo(
                folderName: sourceURL.lastPathComponent,
                title: displayTitle(for: gameRoot, fallback: sourceURL.lastPathComponent),
                engine: GameLibrary.engine(for: sourceURL)
            )
            let compatibility = await checkCompatibility(game: game, progress: progress)
            return ImportResult(folderName: sourceURL.lastPathComponent, compatibility: compatibility)
        }
        guard let gameRoot = GameLibrary.gameRoot(for: sourceURL) else {
            throw ImportError.noIndexInFolder
        }
        // Decrypt in place before copying in (never fails the import;
        // unencrypted games are a no-op). Manually dropped folders
        // are not decrypted — use Import Folder for an encrypted game.
        AssetDecrypter.decryptAssets(in: gameRoot)
        await convertAudioIfEnabled(in: gameRoot, progress: progress)
        await convertVideoIfEnabled(in: gameRoot, progress: progress)
        let title = displayTitle(for: gameRoot, fallback: sourceURL.lastPathComponent)
        guard !title.isEmpty else { throw ImportError.emptyTitle }

        let destination = uniqueFolder(named: title)
        try fm.copyItem(at: sourceURL, to: destination)
        let game = GameInfo(
            folderName: destination.lastPathComponent,
            title: title,
            engine: GameLibrary.engine(for: destination)
        )
        let compatibility = await checkCompatibility(game: game, progress: progress)
        return ImportResult(folderName: destination.lastPathComponent, compatibility: compatibility)
    }

    /// Import `zipURL` — the picked file itself, read in place by
    /// the streaming extractor (no temp copy: a game ZIP can be
    /// ~9 GB). The caller must hold security-scoped access for the
    /// whole call. Throws ImportError or ZipExtractor.ZipError; the
    /// staging area is always cleaned up.
    static func importArchive(at zipURL: URL, progress: AudioConverter.ImportProgress? = nil) async throws -> ImportResult {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: staging) }
        try ZipExtractor.extract(zipURL: zipURL, to: staging)

        guard let gameRoot = locateGameRoot(in: staging) else {
            throw ImportError.noIndexFound
        }
        // Decrypt the extracted game before moving it into the
        // library (never fails the import; unencrypted games are
        // a no-op). The web view then loads plain files.
        AssetDecrypter.decryptAssets(in: gameRoot)
        await convertAudioIfEnabled(in: gameRoot, progress: progress)
        await convertVideoIfEnabled(in: gameRoot, progress: progress)
        let title = displayTitle(for: gameRoot, fallback: zipURL.deletingPathExtension().lastPathComponent)
        guard !title.isEmpty else { throw ImportError.emptyTitle }

        try fm.createDirectory(at: GameLibrary.gamesDirectory, withIntermediateDirectories: true)
        let destination = uniqueFolder(named: title)
        try fm.moveItem(at: gameRoot, to: destination)
        let game = GameInfo(
            folderName: destination.lastPathComponent,
            title: title,
            engine: GameLibrary.engine(for: destination)
        )
        let compatibility = await checkCompatibility(game: game, progress: progress)
        return ImportResult(folderName: destination.lastPathComponent, compatibility: compatibility)
    }

    // MARK: - Plugin compatibility (build 27)

    /// Static scan of the finished game folder: flags desktop-only
    /// plugins and turns them off, with the reasons stored for the
    /// Plugins manager. Runs after the game is in place (it edits
    /// plugins.js in the final folder). Never fails the import:
    /// the scan itself never throws, and it runs on the import's
    /// background task, so a 278-plugin game doesn't block the UI.
    private static func checkCompatibility(
        game: GameInfo, progress: AudioConverter.ImportProgress?
    ) async -> PluginCompatReport {
        progress?("Checking plugin compatibility…", "", 0, 0, "")
        return PluginCompatibilityChecker.scanAndApply(game: game)
    }

    // MARK: - Audio conversion

    /// Convert the game's .ogg audio to .m4a when the setting is
    /// on (default). Never fails the import: the converter logs
    /// per-file failures and its own summary line (with the
    /// decode/encode/read breakdown) and returns the failures.
    /// Runs on the game root in place — in importArchive that's
    /// the staging folder (moved into the library right after), in
    /// importFolder the source folder (copied into the library
    /// right after, so the .m4a files travel with it).
    private static func convertAudioIfEnabled(in gameRoot: URL, progress: AudioConverter.ImportProgress?) async {
        guard AppSettings.shared.convertOggAtImport else {
            DebugLog.log("audio conversion skipped (setting off)")
            return
        }
        _ = await AudioConverter.convertGameAudio(
            gameRoot: gameRoot, progress: progress ?? { _, _, _, _, _ in })
    }

    /// Convert the game's .webm movies to .mp4 when the setting
    /// is on (default) — same shape as the audio step above, and
    /// runs right after it so the import overlay shows one
    /// conversion after the other. Never fails the import: the
    /// converter logs per-file failures and its own summary line.
    /// A .webm AVFoundation can't read (VP8/VP9) is logged with
    /// its real codec and left as-is — see VideoConverter for
    /// the ffmpeg fallback.
    private static func convertVideoIfEnabled(in gameRoot: URL, progress: AudioConverter.ImportProgress?) async {
        guard AppSettings.shared.convertWebmAtImport else {
            DebugLog.log("video conversion skipped (setting off)")
            return
        }
        _ = await VideoConverter.convertGameVideos(
            gameRoot: gameRoot, progress: progress ?? { _, _, _, _, _ in })
    }

    // MARK: - Layout detection

    private static func locateGameRoot(in staging: URL) -> URL? {
        let fm = FileManager.default
        func hasIndex(_ url: URL) -> Bool {
            fm.fileExists(atPath: url.appendingPathComponent("index.html").path)
        }
        if hasIndex(staging) { return staging }
        let www = staging.appendingPathComponent("www")
        if hasIndex(www) { return www }
        // One folder deep: exactly one real top-level folder (ignoring
        // __MACOSX, which the extractor already skips, and dot-files).
        guard let entries = try? fm.contentsOfDirectory(
            at: staging, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return nil }
        let folders = entries.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        guard folders.count == 1, let only = folders.first else { return nil }
        if hasIndex(only) { return only }
        if hasIndex(only.appendingPathComponent("www")) {
            return only.appendingPathComponent("www")
        }
        return nil
    }

    // MARK: - Naming

    /// Same title rule as the library scan, so the folder name matches
    /// what the library will show: data/System.json "gameTitle" first,
    /// then package.json "name", then the archive file name.
    private static func displayTitle(for gameRoot: URL, fallback: String) -> String {
        let systemURL = gameRoot.appendingPathComponent("data/System.json")
        if let data = try? Data(contentsOf: systemURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let title = json["gameTitle"] as? String {
            let clean = sanitized(title)
            if !clean.isEmpty { return clean }
        }
        let packageURL = gameRoot.appendingPathComponent("package.json")
        if let data = try? Data(contentsOf: packageURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let name = json["name"] as? String {
            let clean = sanitized(name)
            if !clean.isEmpty { return clean }
        }
        return sanitized(fallback)
    }

    /// Folder-safe: no path separators or control characters, trimmed.
    private static func sanitized(_ raw: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:").union(.controlCharacters)
        return raw.components(separatedBy: bad).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// First free name under Documents/Games: "Title", "Title (2)", …
    private static func uniqueFolder(named title: String) -> URL {
        let fm = FileManager.default
        var candidate = GameLibrary.gamesDirectory.appendingPathComponent(title)
        var n = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = GameLibrary.gamesDirectory.appendingPathComponent("\(title) (\(n))")
            n += 1
        }
        return candidate
    }
}
