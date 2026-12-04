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
    static func importFolder(at sourceURL: URL, progress: AudioConverter.ImportProgress? = nil) async throws -> String {
        let fm = FileManager.default
        let gamesDir = GameLibrary.gamesDirectory
        try fm.createDirectory(at: gamesDir, withIntermediateDirectories: true)

        guard sourceURL.deletingLastPathComponent().standardizedFileURL != gamesDir.standardizedFileURL else {
            // Already in the library — just make sure it's a game.
            guard let gameRoot = GameLibrary.gameRoot(for: sourceURL) else {
                throw ImportError.noIndexInFolder
            }
            await convertAudioIfEnabled(in: gameRoot, progress: progress)
            return sourceURL.lastPathComponent
        }
        guard let gameRoot = GameLibrary.gameRoot(for: sourceURL) else {
            throw ImportError.noIndexInFolder
        }
        // Decrypt in place before copying in (never fails the import;
        // unencrypted games are a no-op). Manually dropped folders
        // are not decrypted — use Import Folder for an encrypted game.
        AssetDecrypter.decryptAssets(in: gameRoot)
        await convertAudioIfEnabled(in: gameRoot, progress: progress)
        let title = displayTitle(for: gameRoot, fallback: sourceURL.lastPathComponent)
        guard !title.isEmpty else { throw ImportError.emptyTitle }

        let destination = uniqueFolder(named: title)
        try fm.copyItem(at: sourceURL, to: destination)
        return destination.lastPathComponent
    }

    /// Import `zipURL` — the picked file itself, read in place by
    /// the streaming extractor (no temp copy: a game ZIP can be
    /// ~9 GB). The caller must hold security-scoped access for the
    /// whole call. Throws ImportError or ZipExtractor.ZipError; the
    /// staging area is always cleaned up.
    static func importArchive(at zipURL: URL, progress: AudioConverter.ImportProgress? = nil) async throws -> String {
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
        let title = displayTitle(for: gameRoot, fallback: zipURL.deletingPathExtension().lastPathComponent)
        guard !title.isEmpty else { throw ImportError.emptyTitle }

        try fm.createDirectory(at: GameLibrary.gamesDirectory, withIntermediateDirectories: true)
        let destination = uniqueFolder(named: title)
        try fm.moveItem(at: gameRoot, to: destination)
        return destination.lastPathComponent
    }

    // MARK: - Audio conversion

    /// Convert the game's .ogg audio to .m4a when the setting is
    /// on (default). Never fails the import: the converter logs
    /// per-file failures and returns them; the summary line here
    /// is the only log for the whole pass. Runs on the game root
    /// in place — in importArchive that's the staging folder
    /// (moved into the library right after), in importFolder the
    /// source folder (copied into the library right after, so the
    /// .m4a files travel with it).
    private static func convertAudioIfEnabled(in gameRoot: URL, progress: AudioConverter.ImportProgress?) async {
        guard AppSettings.shared.convertOggAtImport else {
            DebugLog.log("audio conversion skipped (setting off)")
            return
        }
        let pending = oggFilesPendingConversion(in: gameRoot)
        let failed = await AudioConverter.convertGameAudio(
            gameRoot: gameRoot, progress: progress ?? { _, _, _, _ in })
        let converted = max(0, pending - failed.count)
        DebugLog.log("audio conversion: \(converted) converted, \(failed.count) failed")
    }

    /// How many .ogg files under gameRoot/audio still lack a
    /// sibling .m4a — counted before converting, so the summary
    /// line can say how many actually converted (the converter
    /// itself only returns the failures).
    private static func oggFilesPendingConversion(in gameRoot: URL) -> Int {
        let fm = FileManager.default
        let audioDir = gameRoot.appendingPathComponent("audio")
        guard let enumerator = fm.enumerator(
            at: audioDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return 0 }
        var count = 0
        for case let url as URL in enumerator {
            if url.pathExtension.lowercased() == "ogg",
               !fm.fileExists(atPath: url.deletingPathExtension().appendingPathExtension("m4a").path) {
                count += 1
            }
        }
        return count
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
