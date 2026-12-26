import Foundation

/// Turns an archive picked in the Files app into a game folder in
/// Documents/Games/<title>/.
///
/// Accepted archives (build 41 adds 7z and APK to the ZIP that was
/// there from the start; build 94 adds RAR):
///   - .zip — extracted with the vendored ZIPFoundation streamer
///   - .7z — extracted with the vendored LZMA SDK streamer
///     (SevenZipExtractor); password-protected archives fail with a
///     named error, there is no password prompt
///   - .rar — extracted with the vendored unrar 7.1.7 (RarExtractor,
///     DLL API); password-protected archives fail with a named
///     error, there is no password prompt
///   - .apk — an Android APK is a ZIP holding the game under
///     assets/www/ (or elsewhere); only the game subtree is
///     extracted (ApkGameExtractor), the rest is discarded
///
/// Archive layouts handled (MV/MZ downloads ship in all three):
///   1. index.html at the archive root
///   2. index.html inside a www/ subfolder (the usual MV/MZ deploy layout)
///   3. everything one folder deep — a single top-level folder holding
///      either of the above (the usual "extract and run" download)
///   4. (build 94) index.html nested deeper — up to 4 levels down
///      (a bin/ folder, two folders down), and the right index.html
///      when several exist (the one next to js/ and data/)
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
        /// The build-85 keybind detection (keys the game's plugins
        /// bind, put on the gamepad). Empty for an update — the
        /// detector runs at import only; the keybind editor's
        /// "Detect game keys" button re-runs it after an update.
        /// (No default here: the memberwise initializer does not
        /// accept a defaulted property passed explicitly, so every
        /// construction site passes it.)
        let keybinds: KeybindDetectionReport
        /// Build 147: the import-time translation scan (how much
        /// non-English text this game has). Nil when the scan
        /// didn't run — the summary just omits the line.
        /// (Same memberwise-initializer rule as keybinds: every
        /// construction site passes it.)
        let translationScan: GameTranslationExtractor.Scan?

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
            if !keybinds.added.isEmpty {
                let keys = keybinds.added.map { KeyBindings.keyLabel(for: $0.keyCode) }.joined(separator: ", ")
                parts.append("Game keys found in this game's plugins and added to the gamepad: \(keys).")
            }
            // Build 147: when the game looks non-English, say so
            // and point at the Translate sheet — the offer is the
            // import-time moment for this feature.
            if let scan = translationScan, scan.isNonEnglish {
                parts.append("This game appears to be in \(scan.detectedLanguage ?? "a non-English language") — \(scan.stringCount) lines of text in \(scan.fileCount) files. To play it in English, open the game, tap Game Settings, then Translation.")
            }
            return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
        }
    }

    enum ImportError: LocalizedError {
        case noIndexFound
        case noIndexInFolder
        case emptyTitle
        case sameFolder
        case unsupportedArchiveType(ext: String, detected: String)

        var errorDescription: String? {
            switch self {
            case .noIndexFound:
                return "No RPG Maker game found in that archive — there's no index.html at the root, in a www/ folder, or one folder down. It may not be an MV/MZ game, or the archive may hold something else (like an installer)."
            case .noIndexInFolder:
                return "That folder isn't an MV/MZ game — there's no index.html at its root or in a www/ folder inside it. Pick the folder that holds index.html (or the www/ folder)."
            case .emptyTitle:
                return "Couldn't work out a name for this game."
            case .sameFolder:
                return "That's the game itself — pick a different folder or archive with the new version."
            case .unsupportedArchiveType(let ext, let detected):
                // Build 95: name what the file actually is (by
                // magic, or "unrecognised") — never claim it is a
                // specific type it is not.
                let name = ext.isEmpty ? "no extension" : ".\(ext)"
                return "That file (\(name)) can't be imported — its contents are \(detected), not a ZIP, 7z, RAR or APK. Pick a .zip, .7z, .rar or .apk file, or an already-extracted game folder."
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
            extractNestedArchives(in: gameRoot)
            await convertMediaIfEnabled(in: gameRoot, progress: progress)
            let bootCheck = logBootCheck(in: gameRoot)
            let game = GameInfo(
                folderName: sourceURL.lastPathComponent,
                title: displayTitle(for: gameRoot, fallback: sourceURL.lastPathComponent),
                engine: GameLibrary.engine(for: sourceURL)
            )
            let compatibility = await checkCompatibility(game: game, progress: progress)
            let keybinds = detectKeybinds(game: game, progress: progress)
            runHealthCheck(game: game, progress: progress)
            let translationScan = scanAndStoreTranslation(game: game)
            return ImportResult(folderName: sourceURL.lastPathComponent, compatibility: compatibility, bootCheck: bootCheck, keybinds: keybinds, translationScan: translationScan)
        }
        guard let gameRoot = GameLibrary.gameRoot(for: sourceURL) else {
            throw ImportError.noIndexInFolder
        }
        // Decrypt in place before copying in (never fails the import;
        // unencrypted games are a no-op). Manually dropped folders
        // are not decrypted — use Import Folder for an encrypted game.
        extractNestedArchives(in: gameRoot)
        decryptAndLog(in: gameRoot)
        ensureGameTitle(in: gameRoot, fallback: sourceURL.lastPathComponent)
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
        let keybinds = detectKeybinds(game: game, progress: progress)
        runHealthCheck(game: game, progress: progress)
        let translationScan = scanAndStoreTranslation(game: game)
        return ImportResult(folderName: destination.lastPathComponent, compatibility: compatibility, bootCheck: bootCheck, keybinds: keybinds, translationScan: translationScan)
    }

    /// Import `archiveURL` — the picked file itself, read in place
    /// by the streaming extractor for that format (no temp copy: a
    /// game archive can be ~9 GB). Dispatches on the file's own
    /// magic bytes (build 95), not its name — so a .rar that
    /// arrived named ".rar.apk" is extracted as a RAR instead of
    /// failing as "not an APK". The caller must hold
    /// security-scoped access for the whole call. Throws ImportError,
    /// ZipError, SevenZipError, RarError, or ApkError; the staging
    /// area is always cleaned up.
    static func importArchive(at archiveURL: URL, progress: MediaConverter.ImportProgress? = nil) async throws -> ImportResult {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: staging) }
        try extractArchiveByMagic(at: archiveURL, to: staging, progress: progress)
        return try await finishImport(
            from: staging,
            fallbackTitle: archiveURL.deletingPathExtension().lastPathComponent,
            progress: progress
        )
    }

    // MARK: - Archive magic sniffing (build 95)

    /// The archive format a file actually is, from its first bytes
    /// (build 95) — so a misnamed file (a .rar that arrived named
    /// ".rar.apk") is routed to the right extractor instead of
    /// failing with the wrong error. The filename extension is only
    /// used to disambiguate inside the ZIP family (an APK is a ZIP).
    private enum ArchiveKind {
        case zip      // "PK" — a plain ZIP, or an APK when the name says .apk
        case sevenZip // "7z"
        case rar      // "Rar!"
        case unknown  // no recognised magic (or the file can't be read)

        /// Human-readable name for the unsupported-file error.
        var displayName: String {
            switch self {
            case .zip: return "a ZIP"
            case .sevenZip: return "a 7z"
            case .rar: return "a RAR"
            case .unknown: return "unrecognised"
            }
        }
    }

    /// Read the first bytes of `url` and name the archive format.
    /// Returns .unknown when the file can't be read or the magic
    /// matches nothing we extract. Never throws. Only the first 8
    /// bytes are read — a ~9 GB game archive is never loaded.
    private static func archiveKind(at url: URL) -> ArchiveKind {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .unknown }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 8), head.count >= 2 else { return .unknown }
        let b = [UInt8](head)
        // RAR: "Rar!" (0x52 0x61 0x72 0x21) — covers RAR 4.x
        // ("Rar!\x1a\x07\x00") and RAR 5.0 ("Rar!\x1a\x07\x01\x00").
        if b.count >= 4 && b[0] == 0x52 && b[1] == 0x61 && b[2] == 0x72 && b[3] == 0x21 { return .rar }
        // 7z: 37 7A BC AF 27 1C.
        if b.count >= 6 && b[0] == 0x37 && b[1] == 0x7A && b[2] == 0xBC && b[3] == 0xAF && b[4] == 0x27 && b[5] == 0x1C { return .sevenZip }
        // ZIP: "PK" (0x50 0x4B). An APK is a ZIP, so the extension
        // disambiguates inside this family (see extractZipFamily).
        if b[0] == 0x50 && b[1] == 0x4B { return .zip }
        return .unknown
    }

    /// Extract `archiveURL` into `staging` using the extractor that
    /// matches the file's own magic bytes (build 95), not its name.
    /// RAR and 7z are unambiguous from their magic; a ZIP ("PK") is
    /// the ZIP family, where the extension disambiguates APK vs
    /// plain ZIP, with a fallback to the other ZIP-family extractor
    /// when the preferred one fails (see extractZipFamily).
    /// Throws ImportError.unsupportedArchiveType when the magic
    /// matches nothing we extract. Never creates `staging` itself —
    /// the caller owns it (and cleans it up).
    private static func extractArchiveByMagic(at archiveURL: URL, to staging: URL, progress: MediaConverter.ImportProgress? = nil) throws {
        switch archiveKind(at: archiveURL) {
        case .rar:
            try RarExtractor.extract(rarURL: archiveURL, to: staging, progress: progress)
        case .sevenZip:
            try SevenZipExtractor.extract(sevenZipURL: archiveURL, to: staging, progress: progress)
        case .zip:
            try extractZipFamily(at: archiveURL, to: staging, progress: progress)
        case .unknown:
            throw ImportError.unsupportedArchiveType(
                ext: archiveURL.pathExtension,
                detected: ArchiveKind.unknown.displayName
            )
        }
    }

    /// Extract a PK-magic file: try the ZIP-family extractor the
    /// extension prefers (.apk → the APK extractor, anything else →
    /// the plain ZIP extractor); if it fails, try the other one, so
    /// a .zip named .apk and an .apk named .zip both work. The
    /// fallback starts from a clean staging directory, so partial
    /// files from the failed attempt can never confuse the retry.
    /// Throws the preferred extractor's error when both fail.
    /// (ApkGameExtractor validates the game root itself — index.html
    /// + engine script + System.json — so its "no game found" is a
    /// real no-game signal, not a reason to keep the ZIP result.)
    private static func extractZipFamily(at url: URL, to staging: URL, progress: MediaConverter.ImportProgress? = nil) throws {
        let fm = FileManager.default
        let preferApk = url.pathExtension.lowercased() == "apk"
        if preferApk {
            do {
                try ApkGameExtractor.extract(apkURL: url, to: staging, progress: progress)
            } catch let preferredError {
                try? fm.removeItem(at: staging)
                try fm.createDirectory(at: staging, withIntermediateDirectories: true)
                do {
                    try ZipExtractor.extract(zipURL: url, to: staging)
                } catch {
                    throw preferredError
                }
            }
        } else {
            do {
                try ZipExtractor.extract(zipURL: url, to: staging)
            } catch let preferredError {
                try? fm.removeItem(at: staging)
                try fm.createDirectory(at: staging, withIntermediateDirectories: true)
                do {
                    try ApkGameExtractor.extract(apkURL: url, to: staging, progress: progress)
                } catch {
                    throw preferredError
                }
            }
        }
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
        // Build 94: nested archives inside the game folder are
        // extracted in place first, so their files are present
        // for decryption and media conversion below.
        extractNestedArchives(in: gameRoot)
        // Decrypt the extracted game before moving it into the
        // library (never fails the import; unencrypted games are
        // a no-op). The web view then loads plain files.
        decryptAndLog(in: gameRoot)
        // Build 94: an empty gameTitle is replaced with the
        // fallback name, so the engine's title screen and save
        // headers carry the same name the library shows.
        ensureGameTitle(in: gameRoot, fallback: fallbackTitle)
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
        let keybinds = detectKeybinds(game: game, progress: progress)
        runHealthCheck(game: game, progress: progress)
        let translationScan = scanAndStoreTranslation(game: game)
        return ImportResult(folderName: destination.lastPathComponent, compatibility: compatibility, bootCheck: bootCheck, keybinds: keybinds, translationScan: translationScan)
    }

    // MARK: - Game update (build 78)

    /// Update an existing game in place: extract the new version
    /// into staging, validate it, then swap it into the game's
    /// folder under the SAME folder name — so saves
    /// (Documents/Saves/<folder>/, outside the game folder), the
    /// favorite flag (UserDefaults, keyed by folder name), the
    /// custom cover (outside the game folder) and the
    /// plugin-compatibility records (Documents/PluginStatus/,
    /// keyed by folder name) all survive untouched. The old
    /// plugin on/off choices are carried over to the new
    /// version's plugins.js where the plugin still exists.
    ///
    /// The swap is backup-guarded: the old folder moves aside
    /// first, and if the new version won't move in, it comes
    /// back — so a failed update never leaves the game
    /// half-replaced. Throws BEFORE the swap when the new
    /// version is invalid (no index.html) or can't be extracted,
    /// in which case the existing game is untouched.
    static func updateGame(_ game: GameInfo, from sourceURL: URL, progress: MediaConverter.ImportProgress? = nil) async throws -> ImportResult {
        let fm = FileManager.default
        // The game itself is not a new version of itself.
        if sourceURL.standardizedFileURL == game.folderURL.standardizedFileURL {
            throw ImportError.sameFolder
        }
        let isDir = (try? sourceURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        let staging: URL
        if isDir {
            staging = try stageFolder(at: sourceURL)
        } else {
            staging = try await stageArchive(at: sourceURL, progress: progress)
        }
        defer { try? fm.removeItem(at: staging) }
        guard let newRoot = locateGameRoot(in: staging) else {
            throw isDir ? ImportError.noIndexInFolder : ImportError.noIndexFound
        }
        // Same preparation as a fresh import: nested archives,
        // decrypt, then convert media (never fails the update;
        // unencrypted games and conversion failures are logged,
        // not thrown).
        extractNestedArchives(in: newRoot)
        decryptAndLog(in: newRoot)
        ensureGameTitle(in: newRoot, fallback: game.folderName)
        await convertMediaIfEnabled(in: newRoot, progress: progress)
        // Snapshot the old plugin on/off choices BEFORE the swap
        // — the old plugins.js goes away with the old folder.
        let oldStatuses = pluginStatuses(for: game)
        // Swap with backup/restore.
        let backupDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: backupDir) }
        let existingURL = game.folderURL
        let backupURL = backupDir.appendingPathComponent(game.folderName)
        do {
            try fm.moveItem(at: existingURL, to: backupURL)
        } catch {
            // The old folder never moved, so it is still in
            // place — rethrow without touching anything.
            throw error
        }
        do {
            try fm.moveItem(at: newRoot, to: existingURL)
        } catch {
            // Move-in failed — put the old game back.
            try? fm.moveItem(at: backupURL, to: existingURL)
            throw error
        }
        // New version in place; the backup is no longer needed.
        try? fm.removeItem(at: backupURL)
        DebugLog.log("update game=\"\(game.folderName)\" swapped in new version from \"\(sourceURL.lastPathComponent)\"")
        // Carry the old on/off choices over to the new
        // plugins.js (plugins that no longer exist are dropped).
        applyPluginStatuses(oldStatuses, to: game)
        let bootCheck = logBootCheck(in: existingURL)
        let updatedGame = GameInfo(
            folderName: game.folderName,
            title: displayTitle(for: GameLibrary.gameRoot(for: existingURL) ?? existingURL, fallback: game.folderName),
            engine: GameLibrary.engine(for: existingURL)
        )
        let compatibility = await checkCompatibility(game: updatedGame, progress: progress)
        runHealthCheck(game: updatedGame, progress: progress)
        // Build 147: the folder swap discarded the old version's
        // data-en/ folder, so the old translation is gone with
        // it — re-scan the new version's data so the state (and
        // the import summary) matches what is actually on disk.
        let translationScan = scanAndStoreTranslation(game: updatedGame)
        DebugLog.log("update game=\"\(game.folderName)\" ok — saves, favorite, custom cover and plugin records kept")
        return ImportResult(folderName: game.folderName, compatibility: compatibility, bootCheck: bootCheck, keybinds: .empty, translationScan: translationScan)
    }

    /// Extract an archive into a fresh staging directory and
    /// return it — the caller owns the staging area (unlike the
    /// import methods, whose staging is cleaned up by their own
    /// defer). Dispatches on the file's magic bytes (build 95),
    /// same as importArchive.
    private static func stageArchive(at archiveURL: URL, progress: MediaConverter.ImportProgress? = nil) async throws -> URL {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try extractArchiveByMagic(at: archiveURL, to: staging, progress: progress)
        return staging
    }

    /// Copy an already-extracted folder into a fresh staging
    /// directory and return it — the caller owns the staging
    /// area. The source folder is NEVER modified: importFolder
    /// decrypts and converts media in place, which is right for
    /// an import but wrong for an update (the user's original
    /// folder would be altered). The game root is located inside
    /// staging by locateGameRoot, so a folder holding the game at
    /// its root, in www/, or one folder deep all work.
    private static func stageFolder(at folderURL: URL) throws -> URL {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let dest = staging.appendingPathComponent(folderURL.lastPathComponent)
        try fm.copyItem(at: folderURL, to: dest)
        return staging
    }

    /// The old version's plugin on/off choices, by plugin name —
    /// read before the swap. Empty when there is no plugins.js
    /// (or it can't be read); the new version's defaults stand
    /// in that case.
    private static func pluginStatuses(for game: GameInfo) -> [String: Bool] {
        guard case .loaded(let entries) = PluginManager.load(game: game) else { return [:] }
        var map: [String: Bool] = [:]
        for entry in entries { map[entry.name] = entry.status }
        return map
    }

    /// Carry the old on/off choices onto the new version's
    /// plugins.js: for each plugin that exists in BOTH versions,
    /// flip it to the old status when it differs. Plugins that
    /// are new in this version keep their default status;
    /// plugins that are gone are dropped. Best-effort — a
    /// failure here only means the new version's defaults stand,
    /// never a failed update (the compatibility scan below still
    /// turns off desktop-only plugins in the new version, and it
    /// respects the user's override records).
    private static func applyPluginStatuses(_ old: [String: Bool], to game: GameInfo) {
        guard !old.isEmpty else { return }
        guard case .loaded(let entries) = PluginManager.load(game: game) else { return }
        var turnOn: [PluginEntry] = []
        var turnOff: [PluginEntry] = []
        for entry in entries {
            guard let oldStatus = old[entry.name], oldStatus != entry.status else { continue }
            if oldStatus { turnOn.append(entry) } else { turnOff.append(entry) }
        }
        if !turnOn.isEmpty {
            let flipped = PluginManager.setStatuses(game: game, entries: turnOn, enabled: true)
            DebugLog.log("update game=\"\(game.folderName)\" restored \(flipped.count) plugin(s) to on")
        }
        if !turnOff.isEmpty {
            let flipped = PluginManager.setStatuses(game: game, entries: turnOff, enabled: false)
            DebugLog.log("update game=\"\(game.folderName)\" restored \(flipped.count) plugin(s) to off")
        }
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
            DebugLog.log("decrypt game=\"\(gameRoot.lastPathComponent)\" invalid PNG/WebP signature after decrypt: \(shown)\(more)")
        }
    }

    // MARK: - Nested archives + empty title (build 94)

    /// Extract archives nested inside the game folder (a .zip in
    /// img/system/, a .zip in img/tilesets/) in place, into the
    /// folder that holds each archive, so the files the game needs
    /// from them are present for decryption and media conversion
    /// below. One level deep only: the nested archives are
    /// collected in a single enumeration pass and the folder is
    /// never re-scanned, so an archive inside a nested archive is
    /// not extracted and the loop cannot recurse. A nested archive
    /// that extracts cleanly is deleted afterwards (its files are
    /// now in place, and the game never references the archive
    /// itself); one that fails is left in place and logged, and
    /// the import continues — a bad nested archive must not fail
    /// the whole import. Never throws.
    /// Build 95: the archive type is detected by magic, not
    /// extension, so a nested archive with a wrong extension is
    /// still extracted. Every regular file is sniffed (one 8-byte
    /// read each — the magics are distinctive, so a game file never
    /// matches by accident). A PK-magic nested file is extracted
    /// as a ZIP (an APK is a ZIP; nested APKs are not a separate
    /// case).
    private static func extractNestedArchives(in gameRoot: URL) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: gameRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return }
        var nested: [(url: URL, kind: ArchiveKind)] = []
        for case let url as URL in enumerator {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            let kind = archiveKind(at: url)
            switch kind {
            case .zip, .sevenZip, .rar: nested.append((url, kind))
            case .unknown: continue
            }
        }
        guard !nested.isEmpty else { return }
        for (archive, kind) in nested {
            let dest = archive.deletingLastPathComponent()
            do {
                switch kind {
                case .zip:
                    try ZipExtractor.extract(zipURL: archive, to: dest)
                case .sevenZip:
                    try SevenZipExtractor.extract(sevenZipURL: archive, to: dest)
                case .rar:
                    try RarExtractor.extract(rarURL: archive, to: dest)
                case .unknown:
                    continue
                }
                try? fm.removeItem(at: archive)
                DebugLog.log("nested archive extracted \"\(archive.lastPathComponent)\" (\(kind.displayName)) in \"\(dest.lastPathComponent)\"")
            } catch {
                DebugLog.log("nested archive skipped \"\(archive.lastPathComponent)\": \(error.localizedDescription)")
            }
        }
    }

    /// When data/System.json has no gameTitle, or it is empty or
    /// whitespace-only, write the fallback title (the folder or
    /// archive name) into it — so the engine's title screen and
    /// the save headers it writes carry the same name the library
    /// shows, and the save identity is the folder name. The
    /// library display title and the folder name already fall
    /// back on their own; this closes the engine side, which
    /// reads $dataSystem.gameTitle directly. Only the gameTitle
    /// key is touched, and only when it is missing/empty — a
    /// real title is never rewritten. A failed write is
    /// swallowed; the import continues with the fallback title.
    private static func ensureGameTitle(in gameRoot: URL, fallback: String) {
        let systemURL = gameRoot.appendingPathComponent("data/System.json")
        guard let data = try? Data(contentsOf: systemURL),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        let current = (json["gameTitle"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard current.isEmpty else { return }
        let title = sanitized(fallback)
        guard !title.isEmpty else { return }
        json["gameTitle"] = title
        guard let out = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted]) else { return }
        do {
            try out.write(to: systemURL, options: [.atomic])
            DebugLog.log("game title was empty — set to \"\(title)\" in System.json")
        } catch {
            DebugLog.log("could not write fallback game title: \(error.localizedDescription)")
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

    // MARK: - Health check (build 93)

    /// Run the import health check on the finished game folder
    /// and store the result for the detail page. Never fails the
    /// import: the check only reads, and a failure to store only
    /// means the detail page shows "Not checked yet" until a
    /// Re-check. Runs on the import's background task.
    private static func runHealthCheck(game: GameInfo, progress: MediaConverter.ImportProgress?) {
        progress?("Checking game health…", "", 0, 0, "")
        let report = GameHealthCheck.check(game: game)
        GameHealthStore.save(report, for: game)
    }

    // MARK: - Translation scan (build 147)

    /// Run the read-only translation scan on the finished game
    /// folder and store the result, so the Translate sheet knows
    /// how much non-English text the game has without re-scanning
    /// and the import summary can offer the translation. Runs on
    /// the import's background task, next to the health check.
    /// Never fails the import: the scan only reads, and a failure
    /// to store only means the sheet scans on first open.
    private static func scanAndStoreTranslation(game: GameInfo) -> GameTranslationExtractor.Scan {
        let scan = GameTranslationExtractor.scan(game: game)
        var state = GameTranslationStore.load(game: game) ?? .empty
        state.status = .scanned
        state.detectedLanguage = scan.detectedLanguage
        state.stringCount = scan.stringCount
        state.fileCount = scan.fileCount
        state.translatedStrings = 0
        state.enabled = false
        state.translatedAt = nil
        state.errorMessage = nil
        GameTranslationStore.save(state, for: game)
        DebugLog.log("translation scan game=\"\(game.folderName)\" strings=\(scan.stringCount) files=\(scan.fileCount) language=\(scan.detectedLanguage ?? "none")")
        return scan
    }

    // MARK: - Keybind detection (build 85)

    /// Detect the keys this game's plugins bind and put them on
    /// the gamepad as custom keys (showOnPad = true, marked with
    /// the plugin they came from), so the first time the user
    /// turns on the pad the game's keys are already there. Runs
    /// AFTER the compatibility scan, so a plugin the scan just
    /// turned off is never scanned for keys. Never fails the
    /// import: the detector itself never throws.
    private static func detectKeybinds(
        game: GameInfo, progress: MediaConverter.ImportProgress?
    ) -> KeybindDetectionReport {
        progress?("Detecting game keys…", "", 0, 0, "")
        return KeybindDetector.detectAndApply(game: game)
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
        // Build 94: the shared recursive search (GameLibrary) —
        // root, www/, one folder deep, two folders deep, inside
        // bin/, and the right index.html when several exist (the
        // one next to js/ and data/). The old local version only
        // handled root, www/, and exactly one top-level folder.
        GameLibrary.locateGameRoot(in: staging)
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
