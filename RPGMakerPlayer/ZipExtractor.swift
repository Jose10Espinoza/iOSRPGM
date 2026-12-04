import Compression
import Foundation

/// Streaming, Zip64-capable ZIP reader: stored (method 0) and deflate
/// (method 8) only, no external dependency, so the project stays a
/// single Xcode project with no Swift Package to resolve on the
/// Actions runner.
///
/// Why streaming: a game ZIP can be ~9 GB (SAO β10 is 9,325,370,630
/// bytes). The old extractor did `Data(contentsOf:)` on the whole
/// archive, which fails outright on a file that big, and the caller
/// also copied it to a temp file first. This version never loads the
/// whole archive — or any whole entry — into memory: it seeks with a
/// FileHandle, parses the central directory entry by entry, and
/// inflates each file in 256 KiB chunks, writing output in chunks.
///
/// Zip64: a file that big is necessarily Zip64 (offsets/sizes over
/// 4 GiB don't fit in 32 bits). The End Of Central Directory record,
/// the Zip64 EOCD locator/record, and the per-entry Zip64 extra field
/// (0x0001) are all handled, with UInt64 sizes/offsets throughout.
///
/// Deliberate limits (all surfaced as errors, never silent):
/// - No RAR / 7z — ZIP only (see README, future work).
/// - No encrypted entries.
/// - CRC32 of every file is verified incrementally against the
///   central directory, so a bad decode is caught instead of
///   launching a half-extracted game.
///
/// Deflate note: a ZIP entry holds *raw* deflate data, but Apple's
/// Compression framework only decodes the zlib wrapper format. We
/// feed the raw stream with a synthetic 2-byte zlib header (0x78
/// 0x9C) and finish with COMPRESSION_STREAM_FINALIZE, which ends
/// the stream without requiring the trailing Adler-32 checksum.
/// The CRC32 check is what proves the output is actually correct.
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

    // fileprivate (not private): ZipReader below, a separate type
    // in this file, builds and reads these.
    fileprivate struct Entry {
        let name: String
        let flags: UInt16
        let method: UInt16
        let crc: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
    }

    private static let chunkSize = 256 * 1024
    /// Free space that must remain after the unpacked game lands.
    private static let freeSpaceMargin: UInt64 = 512 * 1024 * 1024

    /// Extract every file in `zipURL` into `destination` (created if
    /// needed). Directory entries, __MACOSX noise and .DS_Store files
    /// are skipped. Path traversal ("../", absolute paths) is rejected.
    /// The archive is read through a FileHandle, never loaded in full.
    static func extract(zipURL: URL, to destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)

        let reader = try ZipReader(url: zipURL)
        defer { reader.close() }

        let entries = try reader.centralDirectoryEntries()
        try checkFreeSpace(for: entries, on: destination)

        for entry in entries {
            if entry.flags & 0x0001 != 0 {
                throw ZipError.unsupportedEntry("encrypted entries")
            }
            let name = entry.name.replacingOccurrences(of: "\\", with: "/")
            if name.hasSuffix("/") || name.hasPrefix("__MACOSX/") || name.hasSuffix(".DS_Store") {
                continue
            }
            let target = try safeDestination(for: name, under: destination)
            switch entry.method {
            case 0, 8:
                try extractEntry(entry, name: name, target: target, reader: reader)
            default:
                throw ZipError.unsupportedEntry("compression method \(entry.method)")
            }
        }
    }

    // MARK: - Free-space guard

    /// Sum the uncompressed sizes first and refuse up front, with a
    /// clear message, instead of dying mid-extract when the disk fills.
    private static func checkFreeSpace(for entries: [Entry], on destination: URL) throws {
        var total: UInt64 = 0
        for entry in entries {
            let (sum, overflow) = total.addingReportingOverflow(entry.uncompressedSize)
            guard !overflow else {
                throw ZipError.corruptArchive("the archive's total unpacked size overflows")
            }
            total = sum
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

    // MARK: - Per-entry extraction

    private static func extractEntry(_ entry: Entry, name: String, target: URL, reader: ZipReader) throws {
        let fm = FileManager.default
        let (dataStart, _) = try reader.localDataStart(
            localHeaderOffset: entry.localHeaderOffset,
            compressedSize: entry.compressedSize
        )
        try fm.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        guard fm.createFile(atPath: target.path, contents: nil) else {
            throw ZipError.corruptArchive("couldn't create '\(name)'")
        }
        let outHandle = try FileHandle(forWritingTo: target)
        defer { try? outHandle.close() }

        var crcState: UInt32 = 0xFFFF_FFFF
        var produced: UInt64 = 0
        switch entry.method {
        case 0:
            var remaining = entry.compressedSize
            try reader.seek(to: dataStart)
            while remaining > 0 {
                let toRead = Int(min(UInt64(chunkSize), remaining))
                let chunk = try reader.readExact(count: toRead)
                crcState = updateCRC(crcState, chunk)
                try outHandle.write(contentsOf: chunk)
                produced += UInt64(chunk.count)
                remaining -= UInt64(chunk.count)
            }
        case 8:
            produced = try inflate(
                reader: reader, dataStart: dataStart,
                compressedSize: entry.compressedSize,
                outHandle: outHandle, crcState: &crcState
            )
        default:
            throw ZipError.unsupportedEntry("compression method \(entry.method)")
        }
        guard produced == entry.uncompressedSize else {
            throw ZipError.corruptArchive("'\(name)' unpacked to the wrong size")
        }
        guard (crcState ^ 0xFFFF_FFFF) == entry.crc else {
            throw ZipError.corruptArchive("'\(name)' failed its checksum")
        }
    }

    // MARK: - Streaming inflate

    /// Inflate a raw-deflate stream in chunks. The 2-byte synthetic
    /// zlib header is fed first, then the compressed data chunk by
    /// chunk; the last chunk is processed with FINALIZE. Output is
    /// written to `outHandle` in chunks as it is produced, and the
    /// CRC is updated incrementally. Returns the total bytes produced.
    private static func inflate(
        reader: ZipReader, dataStart: UInt64, compressedSize: UInt64,
        outHandle: FileHandle, crcState: inout UInt32
    ) throws -> UInt64 {
        let inBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        // Xcode 26 SDK: compression_stream has no zero-arg init, and
        // its memberwise init takes non-optional pointers, so seed it
        // with a real 1-byte scratch buffer (never used — the real
        // pointers are assigned right after init).
        let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer {
            inBuf.deallocate()
            outBuf.deallocate()
            scratch.deallocate()
        }
        var stream = compression_stream(
            dst_ptr: scratch, dst_size: 0, src_ptr: UnsafePointer(scratch), src_size: 0, state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
            == COMPRESSION_STATUS_OK
        else {
            // The defer above deallocates the scratch buffer.
            throw ZipError.corruptArchive("couldn't start the decompressor")
        }
        defer { compression_stream_destroy(&stream) }

        var produced: UInt64 = 0

        // Feed the synthetic zlib header first (flags 0, not final).
        // Copy it into the (long-lived) input buffer — a pointer
        // taken inside a withUnsafeBytes closure must not escape it.
        inBuf[0] = 0x78
        inBuf[1] = 0x9C
        stream.src_ptr = UnsafePointer(inBuf)
        stream.src_size = 2
        try drain(stream: &stream, outBuf: outBuf, isFinal: false, outHandle: outHandle, crcState: &crcState, produced: &produced)

        try reader.seek(to: dataStart)
        var remaining = compressedSize
        var status: compression_status = COMPRESSION_STATUS_OK
        while remaining > 0 {
            let toRead = Int(min(UInt64(chunkSize), remaining))
            let chunk = try reader.readExact(count: toRead)
            remaining -= UInt64(chunk.count)
            let isFinal = remaining == 0
            // Copy into the long-lived input buffer for the same
            // reason as the header above.
            chunk.withUnsafeBytes { raw in
                inBuf.update(from: raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: chunk.count)
            }
            stream.src_ptr = UnsafePointer(inBuf)
            stream.src_size = chunk.count
            // Drain this input chunk. Keep calling while the stream
            // still holds input (output buffer filled) — and, on the
            // final chunk, keep calling with FINALIZE until the
            // stream reports END.
            var calls = 0
            var emptyFinalCalls = 0
            while true {
                calls += 1
                guard calls <= 10_000 else {
                    throw ZipError.corruptArchive("decompression stalled")
                }
                stream.dst_ptr = outBuf
                stream.dst_size = chunkSize
                status = compression_stream_process(
                    &stream, isFinal ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                )
                let made = chunkSize - stream.dst_size
                if made > 0 {
                    let outData = Data(bytes: outBuf, count: made)
                    crcState = updateCRC(crcState, outData)
                    try outHandle.write(contentsOf: outData)
                    produced += UInt64(made)
                    emptyFinalCalls = 0
                }
                guard status != COMPRESSION_STATUS_ERROR else {
                    throw ZipError.corruptArchive("decompression failed (status \(status))")
                }
                if status == COMPRESSION_STATUS_END { break }
                if stream.src_size == 0 && !isFinal { break }
                if stream.src_size == 0 && isFinal && made == 0 {
                    // Final input consumed but the stream hasn't
                    // ended yet — give it a couple more FINALIZE
                    // calls before calling the stream truncated.
                    emptyFinalCalls += 1
                    guard emptyFinalCalls < 3 else {
                        throw ZipError.corruptArchive("decompression ended early (stream truncated)")
                    }
                }
            }
            if status == COMPRESSION_STATUS_END { break }
        }
        // The stream should have ended on the final chunk. If the
        // archive's last chunk produced END already, this is a no-op
        // guard; if it didn't, flush once more with empty input.
        if status != COMPRESSION_STATUS_END && compressedSize > 0 {
            stream.src_ptr = UnsafePointer(scratch)
            stream.src_size = 0
            try drain(stream: &stream, outBuf: outBuf, isFinal: true, outHandle: outHandle, crcState: &crcState, produced: &produced)
        }
        return produced
    }

    /// Process calls until the stream's current input is consumed
    /// (or, with `isFinal`, until it reports END), writing whatever
    /// it produces. Used for the synthetic header and the final flush.
    private static func drain(
        stream: inout compression_stream, outBuf: UnsafeMutablePointer<UInt8>,
        isFinal: Bool, outHandle: FileHandle, crcState: inout UInt32, produced: inout UInt64
    ) throws {
        var calls = 0
        while true {
            calls += 1
            guard calls <= 100 else {
                throw ZipError.corruptArchive("decompression stalled")
            }
            stream.dst_ptr = outBuf
            stream.dst_size = chunkSize
            let status = compression_stream_process(
                &stream, isFinal ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            )
            let made = chunkSize - stream.dst_size
            if made > 0 {
                let outData = Data(bytes: outBuf, count: made)
                crcState = updateCRC(crcState, outData)
                try outHandle.write(contentsOf: outData)
                produced += UInt64(made)
            }
            guard status != COMPRESSION_STATUS_ERROR else {
                throw ZipError.corruptArchive("decompression failed (status \(status))")
            }
            if status == COMPRESSION_STATUS_END { return }
            if stream.src_size == 0 && !isFinal { return }
            if stream.src_size == 0 && isFinal && made == 0 { return }
        }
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

    // fileprivate: used by ZipReader below.
    fileprivate static func u16(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    fileprivate static func u32(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    fileprivate static func u64(_ data: Data, _ offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(data[offset + i]) << (8 * i) }
        return value
    }

    private static let crcTable: [UInt32] = {
        (0..<256).map { i in
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1) }
            return c
        }
    }()

    /// Incremental CRC32: `state` starts at 0xFFFF_FFFF; the final
    /// CRC is `state ^ 0xFFFF_FFFF`.
    private static func updateCRC(_ state: UInt32, _ data: Data) -> UInt32 {
        var crc = state
        for byte in data { crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc
    }
}

// MARK: - FileHandle-based ZIP reader

/// Seeks and reads a ZIP archive without loading it into memory.
/// All offsets/sizes are UInt64 so Zip64 archives work.
private final class ZipReader {
    private let handle: FileHandle
    private let fileSize: UInt64

    init(url: URL) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = attrs[.size] as? NSNumber else {
            throw ZipExtractor.ZipError.corruptArchive("couldn't get the archive's size")
        }
        self.fileSize = UInt64(size.uint64Value)
        self.handle = try FileHandle(forReadingFrom: url)
    }

    func close() { try? handle.close() }

    func seek(to offset: UInt64) throws {
        try handle.seek(toOffset: offset)
    }

    /// Read exactly `count` bytes from the current position, looping
    /// if a read returns short. Throws on EOF.
    func readExact(count: Int) throws -> Data {
        var result = Data()
        result.reserveCapacity(count)
        var remaining = count
        while remaining > 0 {
            guard let chunk = try handle.read(upToCount: remaining), !chunk.isEmpty else {
                throw ZipExtractor.ZipError.corruptArchive("unexpected end of archive")
            }
            result.append(chunk)
            remaining -= chunk.count
        }
        return result
    }

    /// Read `count` bytes at `offset` without disturbing the caller's
    /// sequential position (callers re-seek afterwards as needed).
    func readAt(offset: UInt64, count: Int) throws -> Data {
        try seek(to: offset)
        return try readExact(count: count)
    }

    // MARK: Central directory

    /// Parse the End Of Central Directory (handling Zip64) and then
    /// every central-directory entry, in order.
    func centralDirectoryEntries() throws -> [ZipExtractor.Entry] {
        let (cdOffset, cdSize, totalEntries) = try endOfCentralDirectory()
        guard totalEntries <= UInt64(Int.max) else {
            throw ZipExtractor.ZipError.corruptArchive("archive has too many entries")
        }
        var entries: [ZipExtractor.Entry] = []
        entries.reserveCapacity(Int(min(totalEntries, 10_000)))
        var cursor = cdOffset
        let cdEnd = cdOffset + cdSize
        for _ in 0..<totalEntries {
            guard cursor + 46 <= cdEnd, cursor + 46 <= fileSize else {
                throw ZipExtractor.ZipError.corruptArchive("central directory entry is truncated or has a bad signature")
            }
            let header = try readAt(offset: cursor, count: 46)
            guard ZipExtractor.u32(header, 0) == 0x02014b50 else {
                throw ZipExtractor.ZipError.corruptArchive("central directory entry is truncated or has a bad signature")
            }
            let flags = ZipExtractor.u16(header, 8)
            let method = ZipExtractor.u16(header, 10)
            let crc = ZipExtractor.u32(header, 16)
            var compressedSize = UInt64(ZipExtractor.u32(header, 20))
            var uncompressedSize = UInt64(ZipExtractor.u32(header, 24))
            let nameLength = Int(ZipExtractor.u16(header, 28))
            let extraLength = Int(ZipExtractor.u16(header, 30))
            let commentLength = Int(ZipExtractor.u16(header, 32))
            var localHeaderOffset = UInt64(ZipExtractor.u32(header, 42))
            let recordLength = 46 + nameLength + extraLength + commentLength
            guard cursor + UInt64(recordLength) <= cdEnd else {
                throw ZipExtractor.ZipError.corruptArchive("central directory entry runs past the end of the file")
            }
            let nameData = try readAt(offset: cursor + 46, count: nameLength)
            guard let rawName = String(data: nameData, encoding: .utf8) else {
                throw ZipExtractor.ZipError.corruptArchive("a file name inside the ZIP isn't valid UTF-8")
            }
            if compressedSize == 0xFFFF_FFFF || uncompressedSize == 0xFFFF_FFFF
                || localHeaderOffset == 0xFFFF_FFFF {
                let extra = try readAt(offset: cursor + 46 + UInt64(nameLength), count: extraLength)
                // Zip64 extra values appear only for the fields whose
                // 32-bit value was 0xFFFFFFFF, in the order:
                // uncompressed, compressed, local offset, disk start.
                let zip64 = parseZip64Extra(
                    extra,
                    needsUncompressed: uncompressedSize == 0xFFFF_FFFF,
                    needsCompressed: compressedSize == 0xFFFF_FFFF,
                    needsOffset: localHeaderOffset == 0xFFFF_FFFF
                )
                if compressedSize == 0xFFFF_FFFF { compressedSize = zip64.compressedSize }
                if uncompressedSize == 0xFFFF_FFFF { uncompressedSize = zip64.uncompressedSize }
                if localHeaderOffset == 0xFFFF_FFFF { localHeaderOffset = zip64.localHeaderOffset }
            }
            entries.append(ZipExtractor.Entry(
                name: rawName, flags: flags, method: method, crc: crc,
                compressedSize: compressedSize, uncompressedSize: uncompressedSize,
                localHeaderOffset: localHeaderOffset
            ))
            cursor += UInt64(recordLength)
        }
        return entries
    }

    /// Zip64 extra field (header 0x0001): values appear only for the
    /// fields whose 32-bit value was 0xFFFFFFFF, in the order
    /// uncompressed size, compressed size, local header offset,
    /// disk start. Consume them in that order, assigning only the
    /// ones the caller asked for.
    private func parseZip64Extra(
        _ extra: Data,
        needsUncompressed: Bool, needsCompressed: Bool, needsOffset: Bool
    ) -> (uncompressedSize: UInt64, compressedSize: UInt64, localHeaderOffset: UInt64) {
        var cursor = 0
        var result: (UInt64, UInt64, UInt64) = (0, 0, 0)
        while cursor + 4 <= extra.count {
            let headerID = ZipExtractor.u16(extra, cursor)
            let dataSize = Int(ZipExtractor.u16(extra, cursor + 2))
            cursor += 4
            guard cursor + dataSize <= extra.count else { break }
            if headerID == 0x0001 {
                var p = cursor
                let end = cursor + dataSize
                if needsUncompressed, p + 8 <= end {
                    result.0 = ZipExtractor.u64(extra, p); p += 8
                }
                if needsCompressed, p + 8 <= end {
                    result.1 = ZipExtractor.u64(extra, p); p += 8
                }
                if needsOffset, p + 8 <= end {
                    result.2 = ZipExtractor.u64(extra, p); p += 8
                }
                return result
            }
            cursor += dataSize
        }
        return result
    }

    /// Find the EOCD record (last ≤ 64 KiB + 22 bytes), following the
    /// Zip64 locator/record when the 16/32-bit fields are maxed out.
    /// Returns (central directory offset, size, total entry count).
    private func endOfCentralDirectory() throws -> (offset: UInt64, size: UInt64, count: UInt64) {
        guard fileSize >= 22 else { throw ZipExtractor.ZipError.notAZipFile }
        let tailSize = Int(min(fileSize, 65_557 + 22))
        let tailStart = fileSize - UInt64(tailSize)
        let tail = try readAt(offset: tailStart, count: tailSize)
        var eocdInTail = -1
        var i = tail.count - 22
        while i >= 0 {
            if ZipExtractor.u32(tail, i) == 0x06054b50 { eocdInTail = i; break }
            i -= 1
        }
        guard eocdInTail >= 0 else { throw ZipExtractor.ZipError.notAZipFile }
        let eocdOffsetInFile = tailStart + UInt64(eocdInTail)
        var count16 = ZipExtractor.u16(tail, eocdInTail + 10)
        let cdSize32 = ZipExtractor.u32(tail, eocdInTail + 12)
        let cdOffset32 = ZipExtractor.u32(tail, eocdInTail + 16)
        // Also check the per-disk count (offset +8) — a Zip64 archive
        // maxes out both count fields.
        if ZipExtractor.u16(tail, eocdInTail + 8) == 0xFFFF { count16 = 0xFFFF }
        if count16 == 0xFFFF || cdSize32 == 0xFFFF_FFFF || cdOffset32 == 0xFFFF_FFFF {
            // Zip64 EOCD locator sits 20 bytes before the EOCD record.
            guard eocdOffsetInFile >= 20 else {
                throw ZipExtractor.ZipError.corruptArchive("Zip64 locator is missing")
            }
            let locator = try readAt(offset: eocdOffsetInFile - 20, count: 20)
            guard ZipExtractor.u32(locator, 0) == 0x07064b50 else {
                throw ZipExtractor.ZipError.corruptArchive("Zip64 locator is missing")
            }
            let zip64Offset = ZipExtractor.u64(locator, 8)
            let record = try readAt(offset: zip64Offset, count: 56)
            guard ZipExtractor.u32(record, 0) == 0x06064b50 else {
                throw ZipExtractor.ZipError.corruptArchive("Zip64 end-of-central-directory record is missing")
            }
            return (
                offset: ZipExtractor.u64(record, 48),
                size: ZipExtractor.u64(record, 40),
                count: ZipExtractor.u64(record, 32)
            )
        }
        return (offset: UInt64(cdOffset32), size: UInt64(cdSize32), count: UInt64(count16))
    }

    // MARK: Local headers

    /// Read a local file header and return (data start offset, data
    /// size from the central directory). Sizes come from the central
    /// directory, never the local header, so data-descriptor archives
    /// (flag bit 3, zero sizes in the local header) work.
    func localDataStart(localHeaderOffset: UInt64, compressedSize: UInt64) throws -> (UInt64, UInt64) {
        guard localHeaderOffset + 30 <= fileSize else {
            throw ZipExtractor.ZipError.corruptArchive("a local file header is missing or has a bad signature")
        }
        let header = try readAt(offset: localHeaderOffset, count: 30)
        guard ZipExtractor.u32(header, 0) == 0x04034b50 else {
            throw ZipExtractor.ZipError.corruptArchive("a local file header is missing or has a bad signature")
        }
        let nameLength = UInt64(ZipExtractor.u16(header, 26))
        let extraLength = UInt64(ZipExtractor.u16(header, 28))
        let start = localHeaderOffset + 30 + nameLength + extraLength
        guard start + compressedSize <= fileSize else {
            throw ZipExtractor.ZipError.corruptArchive("a file's data runs past the end of the archive")
        }
        return (start, compressedSize)
    }
}
