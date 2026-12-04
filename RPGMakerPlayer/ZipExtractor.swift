import Compression
import Foundation

/// Minimal ZIP reader: stored (method 0) and deflate (method 8) only, no
/// external dependency, so the project stays a single Xcode project with
/// no Swift Package to resolve on the Actions runner.
///
/// Deliberate limits for v1 (all surfaced as errors, never silent):
/// - No RAR / 7z — ZIP only (see README, future work).
/// - No Zip64, no encrypted entries.
/// - CRC32 of every inflated file is verified against the central
///   directory, so a bad decode is caught instead of launching a
///   half-extracted game.
///
/// Deflate note: a ZIP entry holds *raw* deflate data, but Apple's
/// Compression framework only decodes the zlib wrapper format. We feed
/// the raw stream with a synthetic 2-byte zlib header (0x78 0x9C) and
/// finish with COMPRESSION_STREAM_FINALIZE, which ends the stream
/// without requiring the trailing Adler-32 checksum. The CRC32 check
/// below is what proves the output is actually correct.
enum ZipExtractor {
    enum ZipError: LocalizedError {
        case notAZipFile
        case corruptArchive(String)
        case unsupportedEntry(String)

        var errorDescription: String? {
            switch self {
            case .notAZipFile: return "That file isn't a ZIP archive."
            case .corruptArchive(let detail): return "The ZIP archive looks damaged: \(detail)"
            case .unsupportedEntry(let detail): return "This ZIP uses a feature v1 can't unpack: \(detail)"
            }
        }
    }

    /// Extract every file in `zipURL` into `destination` (created if
    /// needed). Directory entries, __MACOSX noise and .DS_Store files
    /// are skipped. Path traversal ("../", absolute paths) is rejected.
    static func extract(zipURL: URL, to destination: URL) throws {
        let data = try Data(contentsOf: zipURL)
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)

        let (centralOffset, entryCount) = try endOfCentralDirectory(in: data)
        var cursor = centralOffset
        for _ in 0..<entryCount {
            guard cursor + 46 <= data.count, u32(data, cursor) == 0x02014b50 else {
                throw ZipError.corruptArchive("central directory entry is truncated or has a bad signature")
            }
            let flags = u16(data, cursor + 8)
            let method = u16(data, cursor + 10)
            let crc = u32(data, cursor + 16)
            let compressedSize = u32(data, cursor + 20)
            let uncompressedSize = u32(data, cursor + 24)
            let nameLength = Int(u16(data, cursor + 28))
            let extraLength = Int(u16(data, cursor + 30))
            let commentLength = Int(u16(data, cursor + 32))
            let localHeaderOffset = Int(u32(data, cursor + 42))
            guard cursor + 46 + nameLength + extraLength + commentLength <= data.count else {
                throw ZipError.corruptArchive("central directory entry runs past the end of the file")
            }
            let nameData = data[cursor + 46 ..< cursor + 46 + nameLength]
            guard let rawName = String(data: nameData, encoding: .utf8) else {
                throw ZipError.corruptArchive("a file name inside the ZIP isn't valid UTF-8")
            }
            cursor += 46 + nameLength + extraLength + commentLength

            if compressedSize == 0xFFFF_FFFF || uncompressedSize == 0xFFFF_FFFF {
                throw ZipError.unsupportedEntry("Zip64 archives")
            }
            if flags & 0x0001 != 0 {
                throw ZipError.unsupportedEntry("encrypted entries")
            }
            let name = rawName.replacingOccurrences(of: "\\", with: "/")
            if name.hasSuffix("/") || name.hasPrefix("__MACOSX/") || name.hasSuffix(".DS_Store") {
                continue
            }
            let target = try safeDestination(for: name, under: destination)

            let payload = try localPayload(
                in: data, localHeaderOffset: localHeaderOffset, compressedSize: Int(compressedSize)
            )
            let contents: Data
            switch method {
            case 0:
                contents = payload
            case 8:
                contents = try inflate(payload, expectedSize: Int(uncompressedSize))
            default:
                throw ZipError.unsupportedEntry("compression method \(method)")
            }
            guard contents.count == Int(uncompressedSize) else {
                throw ZipError.corruptArchive("'\(name)' unpacked to the wrong size")
            }
            guard crc32(contents) == crc else {
                throw ZipError.corruptArchive("'\(name)' failed its checksum")
            }
            try fm.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try contents.write(to: target, options: [.atomic])
        }
    }

    // MARK: - Central directory

    private static func endOfCentralDirectory(in data: Data) throws -> (offset: Int, count: Int) {
        // The End Of Central Directory record is the last ≤ 64 KiB + 22 bytes.
        let searchStart = max(0, data.count - 65_557)
        var cursor = data.count - 22
        while cursor >= searchStart {
            if u32(data, cursor) == 0x06054b50 {
                let count = Int(u16(data, cursor + 10))
                let offset = Int(u32(data, cursor + 16))
                return (offset, count)
            }
            cursor -= 1
        }
        throw ZipError.notAZipFile
    }

    // MARK: - Local file data

    private static func localPayload(in data: Data, localHeaderOffset: Int, compressedSize: Int) throws -> Data {
        guard localHeaderOffset + 30 <= data.count, u32(data, localHeaderOffset) == 0x04034b50 else {
            throw ZipError.corruptArchive("a local file header is missing or has a bad signature")
        }
        let nameLength = Int(u16(data, localHeaderOffset + 26))
        let extraLength = Int(u16(data, localHeaderOffset + 28))
        let start = localHeaderOffset + 30 + nameLength + extraLength
        guard start + compressedSize <= data.count else {
            throw ZipError.corruptArchive("a file's data runs past the end of the archive")
        }
        return data[start ..< start + compressedSize]
    }

    // MARK: - Inflate

    private static func inflate(_ data: Data, expectedSize: Int) throws -> Data {
        // Synthetic zlib header in front of the raw deflate stream.
        var input = Data([0x78, 0x9C])
        input.append(data)
        var output = Data(count: max(expectedSize, 1))

        // Xcode 26 SDK: compression_stream has no zero-arg init, and its
        // memberwise init takes non-optional pointers, so seed it with a
        // real 1-byte scratch buffer (never used — the real pointers are
        // assigned right after init).
        let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        var stream = compression_stream(
            dst_ptr: scratch, dst_size: 0, src_ptr: UnsafePointer(scratch), src_size: 0, state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
            == COMPRESSION_STATUS_OK
        else {
            scratch.deallocate()
            throw ZipError.corruptArchive("couldn't start the decompressor")
        }
        defer {
            compression_stream_destroy(&stream)
            scratch.deallocate()
        }

        // Hoist counts before the closures: reading `input.count` /
        // `output.count` inside `withUnsafeMutableBytes` is an overlapping
        // access (exclusive-access violation) while the buffers are borrowed.
        let inputCount = input.count
        let outputCount = output.count

        let produced = try input.withUnsafeBytes { inputPtr in
            try output.withUnsafeMutableBytes { outputPtr in
                guard let src = inputPtr.baseAddress, let dst = outputPtr.baseAddress else {
                    throw ZipError.corruptArchive("couldn't access the decompression buffers")
                }
                stream.src_ptr = src.assumingMemoryBound(to: UInt8.self)
                stream.src_size = inputCount
                stream.dst_ptr = dst.assumingMemoryBound(to: UInt8.self)
                stream.dst_size = outputCount
                let status = compression_stream_process(
                    &stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
                )
                guard status == COMPRESSION_STATUS_END || status == COMPRESSION_STATUS_OK else {
                    throw ZipError.corruptArchive("decompression failed (status \(status))")
                }
                return outputCount - stream.dst_size
            }
        }
        return output.prefix(produced)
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

    // MARK: - Little-endian reads + CRC32

    private static func u16(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func u32(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static let crcTable: [UInt32] = {
        (0..<256).map { i in
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1) }
            return c
        }
    }()

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data { crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }
}
