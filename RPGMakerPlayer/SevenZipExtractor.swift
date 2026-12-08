import Foundation

/// Swift wrapper for the vendored streaming 7z extractor
/// (SevenZip/SevenZipExtract.c, LZMA SDK 25.01, public domain).
///
/// The C extractor decodes each solid block in 1 MB chunks
/// straight into its files — a ~9 GB game archive extracts with
/// a few tens of MB of live memory (the codec dictionary, sized
/// by the archive itself, plus buffers). Nothing is ever loaded
/// whole, and the archive is read in place, like the ZIP path.
///
/// Limits (all surfaced as errors, never silent — see
/// SevenZipExtract.h for the full list):
/// - Password-protected (AES) archives are not supported and fail
///   with a clear named error; there is no password prompt.
/// - Deflate, Brotli, LZ4/LZ5/Lizard, non-x86 BCJ variants and
///   other methods are not supported; the error names the method
///   (method ID in hex) instead of a generic "layout" message.
/// - PPMd, LZMA, LZMA2, BZip2, Zstandard and Copy are supported,
///   with an optional BCJ-x86 or Delta filter; BCJ2 is supported
///   in the 2-coder layout real 7-Zip writes, the SDK's 4-coder
///   layout, and the 1-coder layout `7z a -m0=BCJ2` writes. The
///   Zstandard method ID is 0x04F71101
///   (7-Zip ZS / py7zr); build 41's 0x040501 matched no archive.
///
/// The archive's coder chain is logged (DebugLog) before
/// extraction, and a failure is logged too, so the debug log
/// names the method even when the import dialog is dismissed.
enum SevenZipExtractor {
    enum SevenZipError: LocalizedError {
        /// The C extractor's own message (specific: names the
        /// method, the file, or the reason) — always preferred
        /// over a generic string, since it says what actually
        /// went wrong.
        case extractionFailed(String)

        var errorDescription: String? {
            switch self {
            case .extractionFailed(let message): return message
            }
        }
    }

    /// Extract every file in `sevenZipURL` into `destination`
    /// (created if needed). Directory entries, __MACOSX noise,
    /// .DS_Store files and symlinks are skipped; path traversal
    /// ("../", absolute paths) is rejected; CRC32 is verified
    /// per file. The archive is read in place, streaming — never
    /// loaded in full. Progress reports each finished file.
    /// Throws SevenZipError with the C extractor's message.
    static func extract(
        sevenZipURL: URL, to destination: URL,
        progress: MediaConverter.ImportProgress? = nil
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)

        // Log the archive's coder chain before extracting, so the
        // debug log names the method even if the import fails and
        // the dialog is dismissed. Describe only reads the header;
        // if it fails, extraction produces the real error.
        var describeBuf = [CChar](repeating: 0, count: 2048)
        let described = sevenZipURL.path.withCString { archivePath in
            describeBuf.withUnsafeMutableBufferPointer { buf in
                Sz7_DescribeMethods(archivePath, buf.baseAddress, buf.count)
            }
        }
        if described == 0 {
            DebugLog.log("7z methods: \(String(cString: describeBuf))")
        }

        // The C progress callback runs on the calling thread (the
        // import task) — box the Swift closure so the C function
        // pointer can reach it. The box lives for the whole call
        // (withExtendedLifetime) and is never retained by C. It
        // needs no Sendable conformance: the extractor is
        // synchronous on this thread, and the C callback only
        // receives the box through its opaque context pointer.
        final class ProgressBox {
            let progress: MediaConverter.ImportProgress?
            init(_ progress: MediaConverter.ImportProgress?) { self.progress = progress }
        }
        let box = ProgressBox(progress)
        let ctx = Unmanaged.passUnretained(box).toOpaque()
        let cProgress: Sz7ProgressFn = { fileName, done, total, ctx in
            guard let ctx else { return }
            let box = Unmanaged<ProgressBox>.fromOpaque(ctx).takeUnretainedValue()
            let name = fileName.map { String(cString: $0) } ?? ""
            box.progress?("Extracting 7z archive…", name, Int(done), Int(total), "")
        }

        var errorBuf = [CChar](repeating: 0, count: 1024)
        let code = sevenZipURL.path.withCString { archivePath in
            destination.path.withCString { destPath in
                errorBuf.withUnsafeMutableBufferPointer { errorPtr in
                    Sz7_Extract(
                        archivePath, destPath, cProgress, ctx,
                        errorPtr.baseAddress, errorPtr.count
                    )
                }
            }
        }
        withExtendedLifetime(box) {}
        guard code == SZ7_OK else {
            let message = String(cString: errorBuf)
            let fullMessage = message.isEmpty
                ? "Couldn't unpack that 7z archive (error \(code))."
                : message
            DebugLog.log("7z import failed: \(fullMessage)")
            throw SevenZipError.extractionFailed(fullMessage)
        }
    }
}
