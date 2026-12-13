import Foundation

/// ZIP extraction via ZIPFoundation (weichsel/ZIPFoundation 0.9.19,
/// MIT, vendored under iOSRPGM/ZIPFoundation/ — no SPM, so
/// nothing has to resolve on the Actions runner; LICENSE is in that
/// folder).
///
/// Why a library now: the custom inflate was written twice
/// (in-memory, then streaming) and failed on real data both times.
/// The last failure was COMPRESSION_STATUS_ERROR from our
/// synthetic-zlib-header + COMPRESSION_STREAM_FINALIZE trick on a
/// large real-world archive (9,325,370,630 bytes). ZIPFoundation is the
/// standard Swift ZIP library, built on Apple's libcompression, and
/// handles Zip64, streaming extraction and CRC checking.
///
/// Deliberate limits (all surfaced as errors, never silent):
/// - No RAR — ZIP only (7z is handled by SevenZipExtractor, build
///   41; RAR by RarExtractor, build 94; see README).
/// - No encrypted ZIP entries: ZIPFoundation drops encrypted
///   entries from the archive listing entirely, so an archive with
///   no readable entries is reported as damaged/possibly encrypted.
/// - Symlink entries are skipped, never followed out of the folder.
/// - CRC32 is verified by the library on every extracted file.
enum ZipExtractor {
    enum ZipError: LocalizedError {
        case notAZipFile
        case corruptArchive(String)
        case unsupportedEntry(String)
        case insufficientSpace(String)

        var errorDescription: String? {
            switch self {
            case .notAZipFile: return "That file isn't a ZIP archive."
            case .corruptArchive(let detail): return "The ZIP archive looks damaged: \(detail)"
            case .unsupportedEntry(let detail): return "This ZIP uses a feature that can't be unpacked: \(detail)"
            case .insufficientSpace(let detail): return detail
            }
        }
    }

    /// Free space that must remain after the unpacked game lands.
    private static let freeSpaceMargin: UInt64 = 512 * 1024 * 1024
    /// Read/decompression buffer per entry (ZIPFoundation default is
    /// 16 KiB; a bigger buffer speeds up a ~9 GB archive).
    private static let bufferSize = 256 * 1024

    /// Extract every file in `zipURL` into `destination` (created if
    /// needed). Directory entries, __MACOSX noise, .DS_Store files
    /// and symlinks are skipped. Path traversal ("../", absolute
    /// paths) is rejected. The archive is read through ZIPFoundation,
    /// streaming — never loaded in full.
    static func extract(zipURL: URL, to destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)

        let archive: Archive
        do {
            // pathEncoding passed explicitly: the library also has a
            // deprecated failable init with a different third label,
            // and a two-argument call would be ambiguous.
            archive = try Archive(url: zipURL, accessMode: .read, pathEncoding: nil)
        } catch let error as Archive.ArchiveError {
            switch error {
            case .unreadableArchive, .missingEndOfCentralDirectoryRecord:
                throw ZipError.notAZipFile
            default:
                throw ZipError.corruptArchive("couldn't open the archive (\(error))")
            }
        } catch {
            throw ZipError.corruptArchive("couldn't open the archive (\(error.localizedDescription))")
        }

        // Collect the entries once: Archive is a lazy Sequence, and
        // extracting while iterating it would disturb the iteration.
        // Encrypted entries never appear here — ZIPFoundation's Entry
        // initializer returns nil for them — so an archive with no
        // readable entries at all is most likely an encrypted one.
        let entries = Array(archive)
        guard !entries.isEmpty else {
            throw ZipError.corruptArchive("no readable entries — the archive may use encryption, which can't be unpacked")
        }
        try checkFreeSpace(for: entries, archiveURL: zipURL, on: destination)

        for entry in entries {
            let name = entry.path.replacingOccurrences(of: "\\", with: "/")
            if entry.type == .directory || name.hasSuffix("/") {
                continue
            }
            if entry.type == .symlink {
                continue // never follow a link out of the game folder
            }
            if name.hasPrefix("__MACOSX/") || name.hasSuffix(".DS_Store") {
                continue
            }
            let target = try safeDestination(for: name, under: destination)
            do {
                _ = try archive.extract(entry, to: target, bufferSize: bufferSize)
            } catch let error as Archive.ArchiveError {
                switch error {
                case .invalidCompressionMethod:
                    throw ZipError.unsupportedEntry("compression method used by '\(name)'")
                case .invalidCRC32:
                    throw ZipError.corruptArchive("'\(name)' failed its checksum")
                default:
                    throw ZipError.corruptArchive("couldn't unpack '\(name)' (\(error))")
                }
            } catch {
                throw ZipError.corruptArchive("couldn't unpack '\(name)' (\(error.localizedDescription))")
            }
        }
    }

    // MARK: - Free-space guard

    /// Sum the uncompressed sizes first and refuse up front, with a
    /// clear message, instead of dying mid-extract when the disk fills.
    private static func checkFreeSpace(for entries: [Entry], archiveURL: URL, on destination: URL) throws {
        var total: UInt64 = 0
        for entry in entries where entry.type == .file {
            let (sum, overflow) = total.addingReportingOverflow(entry.uncompressedSize)
            guard !overflow else {
                throw ZipError.corruptArchive("the archive's total unpacked size overflows")
            }
            total = sum
        }
        // Build 130: sanity cap — a real archive's unpacked total
        // cannot exceed ~100x its compressed size (games here
        // compress at most ~10-20x; 100x is generous). A 4.41 GB
        // zip claimed 1,773,297,461.5 GB unpacked — a bogus
        // central-directory size — and the guard refused an import
        // with 58.6 GB free. When the claimed total is physically
        // impossible for the archive, distrust it and proceed; a
        // genuinely full disk still fails on the real write with
        // its own error.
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
        // FileManager's filesystem attributes report free space as
        // an NSNumber — the URL resource-values accessor for this
        // key doesn't type-check cleanly in this SDK, so use this.
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfFileSystem(forPath: destination.path),
           let free = attrs[.systemFreeSize] as? NSNumber {
            let availableBytes = free.uint64Value
            guard needed <= availableBytes else {
                throw ZipError.insufficientSpace(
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

    /// Resolve `name` under `destination`, rejecting absolute paths and
    /// any ".." component, so a hostile archive can't write outside the
    /// game's folder.
    private static func safeDestination(for name: String, under destination: URL) throws -> URL {
        let parts = name.split(separator: "/").map(String.init)
        guard !name.hasPrefix("/"), !parts.contains(".."), !parts.isEmpty else {
            throw ZipError.corruptArchive("an entry tries to escape the game folder: '\(name)'")
        }
        var url = destination
        for part in parts { url.appendPathComponent(part) }
        return url
    }
}
