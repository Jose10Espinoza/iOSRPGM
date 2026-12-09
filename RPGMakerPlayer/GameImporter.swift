import Foundation

/// Turns an archive picked in the Files app into a game folder in
/// Documents/Games/<title>/.
///
/// Accepted archives (build 41 adds 7z and APK to the ZIP that was
/// there from the start):
///   - .zip — extracted with the vendored ZIPFoundation streamer
///   - .7z — extracted with the vendored LZMA SDK streamer
///     (SevenZipExtractor); password-protected archives fail with a
///     named error, there is no password prompt
///   - .apk — an Android APK is a ZIP holding the game under
///     assets/www/ (or elsewhere); only the game subtree is
///     extracted (ApkGameExtractor), the rest is discarded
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
    /// What an import returns: the new folder name, the
    /// plugin-compatibility report (build 27) — the scan runs on
    /// the finished folder, so the library can show "3 plugins
    /// turned off" right after the import instead of silently —
    /// and the boot check (build 31): the files the game needs to
    /// show its title that were not found.
    struct ImportResult {
        let folderName: String
        let compatibility: PluginCompatReport
        let bootCheck: GameBootCheck.Result

        /// The import summary shown in the library alert, if
        /// anything is worth telling Jose: the plugin report,
        /// the boot-check warnings, or both. Nil when the import
        /// was entirely clean — the old behaviour (no alert).
        var summaryText: String? {
            var parts: [String] = []
            if !compatibility.isEmpty { parts.append(compatibility.summaryText) }
            if !bootCheck.isEmpty {
                parts.append(
                    "Boot check: this game is missing files it needs to start: "
                    + bootCheck.missing.joined(separator: ", ")
                    + ". It may still load, but expect a black screen, missing sounds, or missing title art."
                )
            }
            return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
        }
    }

    enum ImportError: LocalizedError {
        case noIndexFound
        case noIndexInFolder
        case emptyTitle
        case unsupportedArchiveType(String)

        var errorDescription: String? {
            switch self {
            case .noIndexFound:
                return "No RPG Maker game found in that archive — there's no index.html at the root, in a www/ folder, or one folder down. It may not be an MV/MZ game, or the archive may hold something else (like an installer)."
            case .noIndexInFolder:
                return "That folder isn't an MV/MZ game — there's no index.html at its root or in a www/ folder inside it. Pick the folder that holds index.html (or the www/ folder)."
            case .emptyTitle:
                return "Couldn't work out a name for this game."
            case .unsupportedArchiveType(let ext):
                return "That file type (.\(ext)) can't be imported — pick a .zip, .7z or .apk file, or an already-extracted game folder."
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
    static func importFolder(at sourceURL: URL, progress: MediaConverter.ImportProgress? = nil) async throws -> ImportResult {
        let fm = FileManager.default
        let gamesDir = GameLibrary.gamesDirectory
        try fm.createDirectory(at: gamesDir, withIntermediateDirectories: true)

        guard sourceURL.deletingLastPathComponent().standardizedFileURL != gamesDir.standardizedFileURL else {
            // Already in the library — just make sure it's a game.
            guard let gameRoot = GameLibrary.gameRoot(for: sourceURL) else {
                throw ImportError.noIndexInFolder
            }
            // Manually dropped folders are NOT decrypted (the
            // decrypter never runs here — use Import Folder for
            // an encrypted game). Say so in the log: without this
            // line a black screen on a dropped encrypted game
            // looks like the decrypter ran and found nothing.
            DebugLog.log("decrypt skipped for \"\(sourceURL.lastPathComponent)\" — folder already in the library; manually dropped folders are not decrypted")
            await convertMediaIfEnabled(in: gameRoot, progress: progress)
            let bootCheck = logBootCheck(in: gameRoot)
            let game = GameInfo(
                folderName: sourceURL.lastPathComponent,
                title: displayTitle(for: gameRoot, fallback: sourceURL.lastPathComponent),
                engine: GameLibrary.engine(for: sourceURL)
            )
            let compatibility = await checkCompatibility(game: game, progress: progress)
            return ImportResult(folderName: sourceURL.lastPathComponent, compatibility: compatibility, bootCheck: bootCheck)
        }
        guard let gameRoot = GameLibrary.gameRoot(for: sourceURL) else {
            throw ImportError.noIndexInFolder
        }
        // Decrypt in place before copying in (never fails the import;
        // unencrypted games are a no-op). Manually dropped folders
        // are not decrypted — use Import Folder for an encrypted game.
        decryptAndLog(in: gameRoot)
        await convertMediaIfEnabled(in: gameRoot, progress: progress)
        let title = displayTitle(for: gameRoot, fallback: sourceURL.lastPathComponent)
        guard !title.isEmpty else { throw ImportError.emptyTitle }

        let destination = uniqueFolder(named: title)
        try fm.copyItem(at: sourceURL, to: destination)
        let bootCheck = logBootCheck(in: destination)
        let game = GameInfo(
            folderName: destination.lastPathComponent,
            title: title,
            engine: GameLibrary.engine(for: destination)
        )
        let compatibility = await checkCompatibility(game: game, progress: progress)
        return ImportResult(folderName: destination.lastPathComponent, compatibility: compatibility, bootCheck: bootCheck)
    }

    /// Import `archiveURL` — the picked file itself, read in place
    /// by the streaming extractor for that format (no temp copy: a
    /// game archive can be ~9 GB). Dispatches on the file extension:
    /// .zip, .7z, or .apk. The caller must hold security-scoped
    /// access for the whole call. Throws ImportError, ZipError,
    /// SevenZipError, or ApkError; the staging area is always
    /// cleaned up.
    static func importArchive(at archiveURL: URL, progress: MediaConverter.ImportProgress? = nil) async throws -> ImportResult {
        switch archiveURL.pathExtension.lowercased() {
        case "zip":
            return try await importZip(at: archiveURL, progress: progress)
        case "7z":
            return try await importSevenZip(at: archiveURL, progress: progress)
        case "apk":
            return try await importApk(at: archiveURL, progress: progress)
        default:
            throw ImportError.unsupportedArchiveType(archiveURL.pathExtension)
        }
    }

    /// ZIP: extract into staging, then the shared tail.
    private static func importZip(at zipURL: URL, progress: MediaConverter.ImportProgress? = nil) async throws -> ImportResult {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: staging) }
        try ZipExtractor.extract(zipURL: zipURL, to: staging)
        return try await finishImport(
            from: staging,
            fallbackTitle: zipURL.deletingPathExtension().lastPathComponent,
            progress: progress
        )
    }

    /// 7z: extract into staging with the LZMA SDK streamer, then
    /// the shared tail.
    private static func importSevenZip(at sevenZipURL: URL, progress: MediaConverter.ImportProgress? = nil) async throws -> ImportResult {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: staging) }
        try SevenZipExtractor.extract(sevenZipURL: sevenZipURL, to: staging, progress: progress)
        return try await finishImport(
            from: staging,
            fallbackTitle: sevenZipURL.deletingPathExtension().lastPathComponent,
            progress: progress
        )
    }

    /// APK: extract only the game subtree into staging, then the
    /// shared tail.
    private static func importApk(at apkURL: URL, progress: MediaConverter.ImportProgress? = nil) async throws -> ImportResult {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: staging) }
        try ApkGameExtractor.extract(apkURL: apkURL, to: staging, progress: progress)
        return try await finishImport(
            from: staging,
            fallbackTitle: apkURL.deletingPathExtension().lastPathComponent,
            progress: progress
        )
    }

    /// Shared tail for every archive format: locate the game root
    /// in the staging area, decrypt, convert media, work out the
    /// title, move the game into the library, then the boot check
    /// and the plugin-compatibility scan.
    private static func finishImport(
        from staging: URL, fallbackTitle: String,
        progress: MediaConverter.ImportProgress? = nil
    ) async throws -> ImportResult {
        let fm = FileManager.default
        guard let gameRoot = locateGameRoot(in: staging) else {
            throw ImportError.noIndexFound
        }
        // Decrypt the extracted game before moving it into the
        // library (never fails the import; unencrypted games are
        // a no-op). The web view then loads plain files.
        decryptAndLog(in: gameRoot)
        await convertMediaIfEnabled(in: gameRoot, progress: progress)
        let title = displayTitle(for: gameRoot, fallback: fallbackTitle)
        guard !title.isEmpty else { throw ImportError.emptyTitle }

        try fm.createDirectory(at: GameLibrary.gamesDirectory, withIntermediateDirectories: true)
        let destination = uniqueFolder(named: title)
        try fm.moveItem(at: gameRoot, to: destination)
        let bootCheck = logBootCheck(in: destination)
        let game = GameInfo(
            folderName: destination.lastPathComponent,
            title: title,
            engine: GameLibrary.engine(for: destination)
        )
        let compatibility = await checkCompatibility(game: game, progress: progress)
        return ImportResult(folderName: destination.lastPathComponent, compatibility: compatibility, bootCheck: bootCheck)
    }

    // MARK: - Decryption + boot check logging (build 31)

    /// Decrypt the game in place and log what happened — whether
    /// a key existed, how many encrypted files were found, and how
    /// many were actually decrypted (split by kind). The old code
    /// discarded the count entirely, so a later black screen gave
    /// no way to tell whether the decrypter ran, the key was
    /// missing, or the game was never encrypted.
    private static func decryptAndLog(in gameRoot: URL) {
        let report = AssetDecrypter.decryptAssetsReporting(in: gameRoot)
        DebugLog.log(
            "decrypt game=\"\(gameRoot.lastPathComponent)\" key=\(report.keyFound ? "found" : "none")"
            + " encrypted=\(report.encryptedFound) decrypted=\(report.decrypted)"
            + " (images=\(report.decryptedImages) audio=\(report.decryptedAudio)) skipped=\(report.skipped)"
        )
        // Build 56: a file whose decrypted bytes failed the PNG
        // signature check used to be counted in `skipped` with no
        // name — name the first 10 here so the import log says
        // which files stayed encrypted instead of surfacing as a
        // runtime "Failed to load".
        if !report.invalidSignatureFiles.isEmpty {
            let shown = report.invalidSignatureFiles.prefix(10).joined(separator: ", ")
            let more = report.invalidSignatureFiles.count > 10
                ? " (+\(report.invalidSignatureFiles.count - 10) more)" : ""
            DebugLog.log("decrypt game=\"\(gameRoot.lastPathComponent)\" invalid PNG signature after decrypt: \(shown)\(more)")
        }
    }

    /// Check the finished game folder for the files the engine
    /// needs to boot and show its title, and log the result —
    /// one line either way, so the log proves the check ran.
    /// Returns the result for the import summary.
    private static func logBootCheck(in gameRoot: URL) -> GameBootCheck.Result {
        let result = GameBootCheck.check(gameRoot: gameRoot)
        if result.isEmpty {
            DebugLog.log("boot check game=\"\(gameRoot.lastPathComponent)\" ok — all boot files present")
        } else {
            DebugLog.log("boot check game=\"\(gameRoot.lastPathComponent)\" missing: \(result.missing.joined(separator: ", "))")
        }
        return result
    }

    // MARK: - Plugin compatibility (build 27)

    /// Static scan of the finished game folder: flags desktop-only
    /// plugins and turns them off, with the reasons stored for the
    /// Plugins manager. Runs after the game is in place (it edits
    /// plugins.js in the final folder). Never fails the import:
    /// the scan itself never throws, and it runs on the import's
    /// background task, so a 278-plugin game doesn't block the UI.
    private static func checkCompatibility(
        game: GameInfo, progress: MediaConverter.ImportProgress?
    ) async -> PluginCompatReport {
        progress?("Checking plugin compatibility…", "", 0, 0, "")
        return PluginCompatibilityChecker.scanAndApply(game: game)
    }

    // MARK: - Audio conversion

    /// Convert the game's media when the setting is on (default):
    /// the one converter (build 29) turns .ogg audio into .m4a
    /// and .webm movies into .mp4 in a single pass, with one
    /// progress stream and one summary line. Never fails the
    /// import: the converter logs per-file failures and its own
    /// summary line (with the decode/encode/read breakdown) and
    /// returns the failures. Runs on the game root in place — in
    /// importArchive that's the staging folder (moved into the
    /// library right after), in importFolder the source folder
    /// (copied into the library right after, so the converted
    /// files travel with it).
    private static func convertMediaIfEnabled(in gameRoot: URL, progress: MediaConverter.ImportProgress?) async {
        guard AppSettings.shared.convertMediaAtImport else {
            DebugLog.log("media conversion skipped (setting off)")
            return
        }
        _ = await MediaConverter.convertGameMedia(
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
