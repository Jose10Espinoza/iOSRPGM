import Foundation

/// Import the RPG Maker game inside an Android APK.
///
/// An APK is a ZIP. The game (an MV/MZ web deploy) lives under
/// some directory inside it — usually `assets/www/`, sometimes
/// `assets/`, sometimes the archive root, sometimes somewhere
/// else entirely. The root is found by looking for a directory
/// that holds all three of index.html, the engine script
/// (js/rpg_core.js for MV or js/rmmz_core.js for MZ) and
/// data/System.json. Only that subtree is extracted into
/// Documents/Games/<title>/ — the rest of the APK (native libs,
/// manifest, resources) is discarded with the staging area.
/// (When the game is at the archive root, the "subtree" is the
/// whole APK, so its metadata files ride along inertly — they do
/// not affect the game.)
///
/// Deliberate limits (all surfaced as errors, never silent):
/// - No game root inside the APK fails with a clear named error;
///   the file is not imported as a half-empty folder.
/// - Only the game subtree is extracted, so the free-space guard
///   counts the selected entries only, not the whole APK.
/// - Symlink entries are skipped, never followed out of the folder.
/// - CRC32 is verified by ZIPFoundation on every extracted file.
enum ApkGameExtractor {
    enum ApkError: LocalizedError {
        case notAnApk
        case noGameFound
        case corruptArchive(String)
        case insufficientSpace(String)

        var errorDescription: String? {
            switch self {
            case .notAnApk:
                return "That file isn't an APK — it isn't a ZIP archive."
            case .noGameFound:
                return "No RPG Maker game found inside this APK — there's no folder with index.html, the engine script (js/rpg_core.js or js/rmmz_core.js) and data/System.json. This APK may not contain an RPG Maker MV/MZ game."
            case .corruptArchive(let detail):
                return "The APK looks damaged: \(detail)"
            case .insufficientSpace(let detail):
                return detail
            }
        }
    }

    /// Free space that must remain after the unpacked game lands
    /// (same margin as the ZIP path).
    private static let freeSpaceMargin: UInt64 = 512 * 1024 * 1024
    /// Read/decompression buffer per entry (same as the ZIP path).
    private static let bufferSize = 256 * 1024

    /// Extract the game subtree inside `apkURL` into `destination`
    /// (created if needed). The archive is read through
    /// ZIPFoundation, streaming — never loaded in full. Progress
    /// reports each extracted file.
    static func extract(
        apkURL: URL, to destination: URL,
        progress: MediaConverter.ImportProgress? = nil
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)

        let archive: Archive
        do {
            archive = try Archive(url: apkURL, accessMode: .read, pathEncoding: nil)
        } catch let error as Archive.ArchiveError {
            switch error {
            case .unreadableArchive, .missingEndOfCentralDirectoryRecord:
                throw ApkError.notAnApk
            default:
                throw ApkError.corruptArchive("couldn't open the archive (\(error))")
            }
        } catch {
            throw ApkError.corruptArchive("couldn't open the archive (\(error.localizedDescription))")
        }

        // Collect the entries once: Archive is a lazy Sequence, and
        // extracting while iterating it would disturb the iteration.
        let entries = Array(archive)
        guard !entries.isEmpty else {
            throw ApkError.corruptArchive("no readable entries — the archive may use encryption, which can't be unpacked")
        }
        // Normalise separators the same way the ZIP path does, so a
        // Windows-built APK still matches.
        let paths = Set(entries.map { $0.path.replacingOccurrences(of: "\\", with: "/") })

        guard let rootPrefix = findGameRoot(in: paths) else {
            throw ApkError.noGameFound
        }
        DebugLog.log("apk game root: \"\(rootPrefix.isEmpty ? "<archive root>" : rootPrefix)\"")

        // Only the game subtree counts for the free-space guard —
        // the rest of the APK is never extracted.
        let selected = entries.filter { entry in
            let name = entry.path.replacingOccurrences(of: "\\", with: "/")
            guard name.hasPrefix(rootPrefix), entry.type == .file else { return false }
            if name.hasPrefix("__MACOSX/") || name.hasSuffix(".DS_Store") { return false }
            return true
        }
        try checkFreeSpace(for: selected, archiveURL: apkURL, on: destination)

        var done = 0
        for entry in selected {
            let name = entry.path.replacingOccurrences(of: "\\", with: "/")
            let relative = String(name.dropFirst(rootPrefix.count))
            let target = try safeDestination(for: relative, under: destination)
            do {
                _ = try archive.extract(entry, to: target, bufferSize: bufferSize)
            } catch let error as Archive.ArchiveError {
                switch error {
                case .invalidCompressionMethod:
                    throw ApkError.corruptArchive("compression method used by '\(name)' can't be unpacked")
                case .invalidCRC32:
                    throw ApkError.corruptArchive("'\(name)' failed its checksum")
                default:
                    throw ApkError.corruptArchive("couldn't unpack '\(name)' (\(error))")
                }
            } catch {
                throw ApkError.corruptArchive("couldn't unpack '\(name)' (\(error.localizedDescription))")
            }
            done += 1
            progress?("Extracting APK game…", relative, done, selected.count, "")
        }
    }

    // MARK: - Game-root detection

    /// A game root holds all three: index.html, the engine script
    /// (MV or MZ), and data/System.json.
    private static func isGameRoot(_ prefix: String, in paths: Set<String>) -> Bool {
        guard paths.contains(prefix + "index.html") else { return false }
        guard paths.contains(prefix + "js/rpg_core.js")
            || paths.contains(prefix + "js/rmmz_core.js") else { return false }
        return paths.contains(prefix + "data/System.json")
    }

    /// Find the game root inside the APK. Tries the standard
    /// locations first (assets/www/, then assets/, then the archive
    /// root), then searches every directory that holds an
    /// index.html, shallowest first, so a game at a nonstandard
    /// path is still found. Returns the path prefix (with trailing
    /// "/", empty for the archive root), or nil.
    private static func findGameRoot(in paths: Set<String>) -> String? {
        for prefix in ["assets/www/", "assets/", ""] {
            if isGameRoot(prefix, in: paths) { return prefix }
        }
        // General search: every directory holding an index.html,
        // shallowest first (deterministic — the same APK always
        // picks the same root). If an APK held two games, the
        // shallowest wins; that is documented, not silent.
        var candidates = Set<String>()
        for path in paths where path.hasSuffix("index.html") {
            candidates.insert(String(path.dropLast("index.html".count)))
        }
        let ordered = candidates.sorted {
            let a = $0.split(separator: "/").count
            let b = $1.split(separator: "/").count
            return a != b ? a < b : $0 < $1
        }
        for prefix in ordered where isGameRoot(prefix, in: paths) {
            return prefix
        }
        return nil
    }

    // MARK: - Free-space guard

    /// Sum the selected entries' unpacked sizes first and refuse
    /// up front, with a clear message, instead of dying mid-extract
    /// when the disk fills. (Same rule and wording as the ZIP path.)
    private static func checkFreeSpace(for entries: [Entry], archiveURL: URL, on destination: URL) throws {
        var total: UInt64 = 0
        for entry in entries {
            let (sum, overflow) = total.addingReportingOverflow(entry.uncompressedSize)
            guard !overflow else {
                throw ApkError.corruptArchive("the game's total unpacked size overflows")
            }
            total = sum
        }
        // Build 130: sanity cap, same as the ZIP path — a claimed
        // unpacked total over 100x the archive's own size is a
        // bogus central-directory size, not a real game; distrust
        // it and proceed instead of refusing the import.
        if let archiveSize = try? FileManager.default.attributesOfItem(atPath: archiveURL.path)[.size] as? NSNumber {
            let archiveBytes = archiveSize.uint64Value
            if archiveBytes > 0 {
                let cap = archiveBytes.multipliedReportingOverflow(by: 100)
                if !cap.overflow && total > cap.partialValue {
                    return
                }
            }
        }
        let needed = total + freeSpaceMargin
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfFileSystem(forPath: destination.path),
           let free = attrs[.systemFreeSize] as? NSNumber {
            let availableBytes = free.uint64Value
            guard needed <= availableBytes else {
                throw ApkError.insufficientSpace(
                    "Not enough free space to import this game: it needs \(formatBytes(total)) unpacked, but only \(formatBytes(availableBytes)) is free on this iPhone. Free up \(formatBytes(needed - availableBytes)) and try again."
                )
            }
        }
        // If the volume won't tell us its free space, proceed and let
        // the write fail with its own error rather than blocking import.
    }

    private static func formatBytes(_ bytes: UInt64) -> String {
        let gb = Double(bytes) / 1_000_000_000.0
        if gb >= 1 { return String(format: "%.1f GB", gb) }
        let mb = Double(bytes) / 1_000_000.0
        if mb >= 1 { return String(format: "%.0f MB", mb) }
        return "\(bytes) bytes"
    }

    // MARK: - Safety helpers

    /// Resolve `name` under `destination`, rejecting absolute paths
    /// and any ".." component, so a hostile APK can't write outside
    /// the game's folder. (Same rule as the ZIP path.)
    private static func safeDestination(for name: String, under destination: URL) throws -> URL {
        let parts = name.split(separator: "/").map(String.init)
        guard !name.hasPrefix("/"), !parts.contains(".."), !parts.isEmpty else {
            throw ApkError.corruptArchive("an entry tries to escape the game folder: '\(name)'")
        }
        var url = destination
        for part in parts { url.appendPathComponent(part) }
        return url
    }
}
