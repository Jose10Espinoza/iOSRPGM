import Foundation

/// Swift wrapper for the vendored unrar 7.1.7 extractor
/// (Unrar/RarExtract.cpp, the RARLAB unrar DLL API — free to use
/// for handling RAR archives, may not be used to create RAR
/// archives; license.txt is in that folder).
///
/// The C extractor opens the archive and extracts every file into
/// its directory structure, streaming — the archive is read in
/// place, never loaded in full. Path traversal ("../", absolute
/// paths) is rejected inside the wrapper, so a hostile archive
/// can't write outside the game's folder.
///
/// Limits (all surfaced as errors, never silent):
/// - Password-protected (encrypted) archives are not supported
///   and fail with a clear named error; there is no password
///   prompt.
/// - RAR is the only format this handles; ZIP is ZipExtractor,
///   7z is SevenZipExtractor.
enum RarExtractor {
    enum RarError: LocalizedError {
        /// The C extractor's own message (specific: names the
        /// reason) — always preferred over a generic string,
        /// since it says what actually went wrong.
        case extractionFailed(String)

        var errorDescription: String? {
            switch self {
            case .extractionFailed(let message): return message
            }
        }
    }

    /// Extract every file in `rarURL` into `destination`
    /// (created if needed). Directory entries, __MACOSX noise,
    /// .DS_Store files and symlinks are skipped by the wrapper;
    /// path traversal is rejected; CRC32 is verified per file
    /// by unrar itself. The archive is read in place,
    /// streaming — never loaded in full. Progress reports the
    /// start and the finish (the C extractor has no per-file
    /// callback — a RAR import is one synchronous pass).
    /// Throws RarError with the C extractor's message.
    static func extract(
        rarURL: URL, to destination: URL,
        progress: MediaConverter.ImportProgress? = nil
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        progress?("Extracting RAR archive…", rarURL.lastPathComponent, 0, 1, "")

        var errorBuf = [CChar](repeating: 0, count: 1024)
        let code = rarURL.path.withCString { archivePath in
            destination.path.withCString { destPath in
                errorBuf.withUnsafeMutableBufferPointer { errorPtr in
                    iosrpgm_rar_extract(
                        archivePath, destPath,
                        errorPtr.baseAddress, errorPtr.count
                    )
                }
            }
        }
        guard code == 0 else {
            let message = String(cString: errorBuf)
            let fullMessage = message.isEmpty
                ? "Couldn't unpack that RAR archive (error \(code))."
                : message
            DebugLog.log("rar import failed: \(fullMessage)")
            throw RarError.extractionFailed(fullMessage)
        }
        progress?("Extracting RAR archive…", rarURL.lastPathComponent, 1, 1, "")
        DebugLog.log("rar import ok \"\(rarURL.lastPathComponent)\"")
    }
}
