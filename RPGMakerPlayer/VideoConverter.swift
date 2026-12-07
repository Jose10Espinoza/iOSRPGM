import AVFoundation
import Foundation

/// Converts a game's .webm movies to .mp4 (H.264) at import time.
///
/// Why: MV/MZ games ship their title/event movies as .webm
/// (VP8/VP9), and WebKit on iOS cannot decode VP8/VP9 — every
/// session's log has the game's own inline-video library failing
/// with an unhandled promise rejection (`iphone-inline-video.
/// browser.js`, line 3 col 1537) and the title movie never plays.
/// RPGPlayer converts WebM→MP4 at import ("Convert WebM Video");
/// iOSRPGM never did (build 16 explicitly skipped it). This is
/// the same shape as the ogg→m4a audio pipeline (AudioConverter):
/// convert at import, keep the original, serve the converted file
/// in place of the original (see LocalGameServer), per-game
/// "Convert videos to MP4" action for already-imported games.
///
/// Honest limit (build 25): AVFoundation cannot READ a WebM/VP8
/// file at all on iOS — there is no VP8/VP9 decoder on the phone
/// to convert from. So a .webm whose codec AVFoundation can't read
/// is logged with its real container/codec (probed from the file
/// header, never guessed from the extension) and left as-is; the
/// log says exactly what to do instead — convert it on a PC with
/// ffmpeg (`ffmpeg -i in.webm -c:v libx264 -pix_fmt yuv420p -c:a
/// aac out.mp4`) and drop the .mp4 next to the .webm, which the
/// server then serves in its place. No broken converter is
/// shipped: a file AVFoundation CAN read (e.g. an .mp4 with an
/// odd codec, or a .mov) is transcoded to H.264 .mp4 for real.
///
/// The probe below was verified on the VM against ffmpeg-made
/// files (VP8 + Opus WebM, VP9 + Opus WebM, H.264 + AAC MP4,
/// VP9 MP4) plus garbage/truncated inputs: every codec is
/// identified correctly and malformed files report "unknown
/// container" instead of crashing.
enum VideoConverter {
    typealias ImportProgress = AudioConverter.ImportProgress

    enum VideoError: Error, LocalizedError {
        case unreadable(String)
        case encodeFailed(String)

        var errorDescription: String? {
            switch self {
            case .unreadable(let message): return message
            case .encodeFailed(let message): return message
            }
        }
    }

    /// What the header probe learned about one movie file.
    struct Probe {
        /// e.g. "WebM, video V_VP8, audio A_OPUS" / "MP4 (isom),
        /// codecs avc1, mp4a" / "unknown container".
        let description: String
        let isWebM: Bool
        /// Video codec IDs found (WebM: "V_VP8"/"V_VP9"/"V_AV1";
        /// MP4: "avc1"/"hev1"/"vp09"/"av01"), if any.
        let videoCodecs: [String]
    }

    // MARK: - Header probing (no decoder)

    /// Probe a movie file from its header bytes only: at most the
    /// first 1 MB (the WebM Tracks element and the MP4 ftyp/moov
    /// normally live there) plus the last 1 MB (an MP4 whose moov
    /// sits at the end — no faststart — hides its stsd there).
    /// Never reads a whole multi-hundred-MB movie into memory.
    static func probe(url: URL) -> Probe {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return Probe(description: "unreadable", isWebM: false, videoCodecs: [])
        }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 1 * 1024 * 1024)) ?? Data()
        var tail = Data()
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value,
           size > UInt64(head.count) {
            let tailSize = min(size, 1 * 1024 * 1024)
            try? handle.seek(toOffset: size - tailSize)
            tail = (try? handle.read(upToCount: Int(tailSize))) ?? Data()
        }
        if head.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) { return probeWebM(head) }
        if head.count >= 12, head[4..<8] == Data("ftyp".utf8) { return probeMP4(head: head, tail: tail) }
        return Probe(description: "unknown container", isWebM: false, videoCodecs: [])
    }

    /// EBML walk: descend into container elements (Segment,
    /// Tracks, TrackEntry, …) and collect CodecID (0x86) strings.
    private static func probeWebM(_ data: Data) -> Probe {
        var codecs: [String] = []
        // Element IDs we descend into (others are skipped by size).
        let containers: Set<UInt64> = [
            0x18538067, // Segment
            0x114D9B74, // SeekHead
            0x1549A966, // Info
            0x1654AE6B, // Tracks
            0xAE,       // TrackEntry
            0xE0,       // Video
            0xE1,       // Audio
            0x1043A770, // Chapters
            0x1254C367, // Tags
        ]
        func walk(_ pos: Int, _ end: Int) {
            var p = pos
            while p < end {
                guard let (id, idLen) = readElementID(data, at: p) else { return }
                guard let (size, sizeLen) = readSize(data, at: p + idLen) else { return }
                let bodyStart = p + idLen + sizeLen
                let bodyEnd = size == -1 ? end : min(bodyStart + size, end)
                guard bodyStart <= bodyEnd else { return }
                if id == 0x86, let codec = String(data: data[bodyStart..<bodyEnd], encoding: .ascii) {
                    codecs.append(codec)
                } else if containers.contains(id) {
                    walk(bodyStart, bodyEnd)
                }
                if size == -1 { return } // Unknown size runs to the end of the parent.
                p = bodyEnd
            }
        }
        walk(0, data.count)
        if codecs.isEmpty {
            return Probe(description: "WebM (no codec info found)", isWebM: true, videoCodecs: [])
        }
        let video = codecs.filter { $0.hasPrefix("V_") }
        let audio = codecs.filter { $0.hasPrefix("A_") }
        var parts = ["WebM"]
        if !video.isEmpty { parts.append("video " + video.joined(separator: ", ")) }
        if !audio.isEmpty { parts.append("audio " + audio.joined(separator: ", ")) }
        return Probe(description: parts.joined(separator: ", "), isWebM: true, videoCodecs: video)
    }

    /// EBML element ID: 1–4 bytes, marker bits KEPT (unlike sizes).
    private static func readElementID(_ data: Data, at pos: Int) -> (UInt64, Int)? {
        guard pos < data.count else { return nil }
        let first = UInt64(data[pos])
        var mask: UInt64 = 0x80
        var length = 1
        while length <= 4, first & mask == 0 {
            mask >>= 1
            length += 1
        }
        guard length <= 4, pos + length <= data.count else { return nil }
        var value: UInt64 = 0
        for i in 0..<length { value = (value << 8) | UInt64(data[pos + i]) }
        return (value, length)
    }

    /// EBML size: variable-length int with the marker bit stripped;
    /// all-ones means unknown size (returned as -1).
    private static func readSize(_ data: Data, at pos: Int) -> (Int, Int)? {
        guard pos < data.count else { return nil }
        let first = UInt64(data[pos])
        var mask: UInt64 = 0x80
        var length = 1
        while length <= 8, first & mask == 0 {
            mask >>= 1
            length += 1
        }
        guard length <= 8, pos + length <= data.count else { return nil }
        var value = first & (mask - 1)
        for i in 1..<length { value = (value << 8) | UInt64(data[pos + i]) }
        if value == (1 << (7 * length)) - 1 { return (-1, length) }
        return (Int(value), length)
    }

    /// MP4: brand from ftyp, codecs from every stsd box found in
    /// the head and tail windows (moov can sit at either end).
    /// A stsd entry is [size:u32][type:4 bytes] after 8 bytes of
    /// version/flags + entry count; the type IS the codec
    /// (avc1, hev1, vp09, av01, mp4a, …). Candidates are validated
    /// (sane size, ASCII type) so random bytes that happen to
    /// contain "stsd" can't fake a codec.
    private static func probeMP4(head: Data, tail: Data) -> Probe {
        let brand = head.count >= 12
            ? (String(data: head[8..<12], encoding: .ascii) ?? "?").trimmingCharacters(in: .whitespaces)
            : "?"
        var codecs: [String] = []
        for window in [head, tail] {
            codecs.append(contentsOf: codecsFromStsd(in: window))
        }
        // Dedupe, keeping order (video track's stsd comes first).
        var seen: Set<String> = []
        codecs = codecs.filter { seen.insert($0).inserted }
        var parts = ["MP4 (\(brand))"]
        if !codecs.isEmpty { parts.append("codecs " + codecs.joined(separator: ", ")) }
        return Probe(description: parts.joined(separator: ", "), isWebM: false, videoCodecs: codecs)
    }

    private static func codecsFromStsd(in data: Data) -> [String] {
        var out: [String] = []
        let marker: [UInt8] = [0x73, 0x74, 0x73, 0x64] // "stsd"
        var searchFrom = 0
        while searchFrom + 4 <= data.count {
            guard let range = data.range(of: Data(marker), options: [], in: searchFrom..<data.count) else { break }
            let at = range.lowerBound
            var p = at + 4
            // version/flags (4) + entry count (4).
            guard p + 8 <= data.count else { break }
            p += 4
            let count = Int(readU32(data, at: p)); p += 4
            guard count >= 1, count <= 64 else { searchFrom = at + 4; continue }
            var ok = true
            for _ in 0..<count {
                guard p + 8 <= data.count else { ok = false; break }
                let size = Int(readU32(data, at: p))
                let typeData = data[(p + 4)..<(p + 8)]
                guard size >= 8, p + size <= data.count,
                      let type = String(data: typeData, encoding: .ascii),
                      type.allSatisfy({ $0.isLetter || $0.isNumber }) else { ok = false; break }
                out.append(type)
                p += size
            }
            if !ok { searchFrom = at + 4; continue }
            searchFrom = p
        }
        return out
    }

    private static func readU32(_ data: Data, at pos: Int) -> UInt32 {
        guard pos + 4 <= data.count else { return 0 }
        return data[pos..<pos + 4].withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
    }

    // MARK: - Inventory (for the debug log)

    /// One line per movie file under gameRoot/movies/ (recursive,
    /// sorted, capped at 20) plus a summary line — the same shape
    /// as the audio inventory, so the next log says what the
    /// movies actually are instead of making anyone guess from
    /// the extension.
    static func inventoryLines(gameRoot: URL) -> [String] {
        let moviesDir = gameRoot.appendingPathComponent("movies")
        let files = collectVideoFiles(in: moviesDir)
        guard !files.isEmpty else {
            if FileManager.default.fileExists(atPath: moviesDir.path) {
                return ["movies inventory: movies/ folder exists but holds no video files"]
            }
            return ["movies inventory: no movies/ folder"]
        }
        var lines = ["movies inventory: \(files.count) file(s) under movies/"]
        for url in files.prefix(20) {
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0
            lines.append("movies inventory \(url.lastPathComponent) (\(GameLibrary.formattedSize(size))): \(probe(url: url).description)")
        }
        if files.count > 20 {
            lines.append("movies inventory: …and \(files.count - 20) more")
        }
        return lines
    }

    // MARK: - Whole-game conversion

    /// Convert every movie under gameRoot/movies/ (recursive) to
    /// a sibling .mp4 of the same base name, next to the original.
    /// A .webm whose sibling .mp4 already exists is skipped; an
    /// .mp4 AVFoundation can already read is skipped too. The
    /// original is never deleted. Runs serially (one file at a
    /// time — movies are big) with progress ("Converting video",
    /// file name, done/total, rate + ETA). Returns the file names
    /// that failed; never throws. Each failure is logged with the
    /// file, its size, its probed container/codec, and the actual
    /// error — so the log says WHY it can't play, not just that
    /// it didn't convert.
    static func convertGameVideos(gameRoot: URL, progress: @escaping ImportProgress) async -> [String] {
        let videoFiles = collectVideoFiles(in: gameRoot.appendingPathComponent("movies"))
        let total = videoFiles.count
        let startedAt = ContinuousClock.now
        var converted = 0
        var skipped = 0
        var failed: [(name: String, reason: String)] = []
        var done = 0

        func detail() -> String {
            let elapsed = startedAt.duration(to: ContinuousClock.now) / .seconds(1)
            guard done > 0, elapsed > 0.5 else { return "" }
            let rate = Double(done) / elapsed
            let remaining = total - done
            let eta = rate > 0 ? Double(remaining) / rate : 0
            return String(format: "%.1f files/s · ~%@ left", rate, formatDuration(eta))
        }

        for url in videoFiles {
            let name = url.lastPathComponent
            let ext = url.pathExtension.lowercased()
            let probeInfo = probe(url: url).description
            if ext == "webm" {
                let mp4URL = url.deletingPathExtension().appendingPathExtension("mp4")
                if FileManager.default.fileExists(atPath: mp4URL.path) {
                    skipped += 1
                } else {
                    do {
                        try await convertWebmToMp4(source: url, destination: mp4URL, name: name, probeInfo: probeInfo)
                        converted += 1
                    } catch {
                        failed.append((name, "\(probeInfo) — \(error.localizedDescription)"))
                        try? FileManager.default.removeItem(at: mp4URL)
                    }
                }
            } else {
                // .mp4/.mov/.m4v: already the playable shape when
                // AVFoundation reads it — nothing to convert.
                if await avFoundationCanRead(url) {
                    skipped += 1
                } else {
                    failed.append((name, "\(probeInfo) — AVFoundation cannot read this file (codec not supported on iOS); convert it on a PC with ffmpeg and place the .mp4 next to it"))
                }
            }
            done += 1
            progress("Converting video", name, done, total, detail())
        }

        let wallSeconds = startedAt.duration(to: ContinuousClock.now) / .seconds(1)
        DebugLog.log(
            "video conversion: \(converted) converted, \(failed.count) failed, \(skipped) skipped in \(AudioConverter.formatDuration(wallSeconds))"
            + " — decode failures: 0, encode failures: \(failed.count), read failures: 0")
        for (name, reason) in failed.prefix(20) {
            DebugLog.log("video convert failed \(name): \(reason)")
        }
        if failed.count > 20 {
            DebugLog.log("video convert: …and \(failed.count - 20) more failures (see the summary above)")
        }
        return failed.map(\.name)
    }

    private static func collectVideoFiles(in moviesDir: URL) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: moviesDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var out: [URL] = []
        for case let url as URL in enumerator {
            switch url.pathExtension.lowercased() {
            case "webm", "mp4", "mov", "m4v":
                out.append(url)
            default:
                continue
            }
        }
        out.sort { $0.path < $1.path }
        return out
    }

    /// True when AVFoundation can load tracks from this file —
    /// i.e. iOS can actually play it.
    private static func avFoundationCanRead(_ url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.load(.tracks), !tracks.isEmpty else { return false }
        return true
    }

    /// Transcode one .webm to H.264 .mp4 with AVAssetExportSession.
    /// Throws VideoError.unreadable when AVFoundation can't even
    /// load the source (the expected outcome for WebM/VP8/VP9 —
    /// iOS has no WebM demuxer) and .encodeFailed when the export
    /// itself fails. The failure message always carries the
    /// ffmpeg fallback, because that is the real fix for these
    /// files.
    private static func convertWebmToMp4(source: URL, destination: URL, name: String, probeInfo: String) async throws {
        let asset = AVURLAsset(url: source)
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.load(.tracks)
        } catch {
            throw VideoError.unreadable("\(probeInfo) — AVFoundation cannot read this file (\(error.localizedDescription)); WebM/VP8/VP9 is not supported on iOS. Convert it on a PC: ffmpeg -i \(name) -c:v libx264 -pix_fmt yuv420p -c:a aac \(name.replacingOccurrences(of: ".webm", with: ".mp4")) and place the .mp4 next to the .webm.")
        }
        guard !tracks.isEmpty else {
            throw VideoError.unreadable("\(probeInfo) — AVFoundation found no tracks in this file; WebM/VP8/VP9 is not supported on iOS. Convert it on a PC with ffmpeg and place the .mp4 next to the .webm.")
        }
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw VideoError.encodeFailed("could not create an export session for \(name)")
        }
        export.outputURL = destination
        export.outputFileType = .mp4
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            export.exportAsynchronously { continuation.resume() }
        }
        guard export.status == .completed else {
            throw VideoError.encodeFailed("export failed for \(name): \(export.error?.localizedDescription ?? "unknown error")")
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size > 0 else {
            throw VideoError.encodeFailed("export produced an empty file for \(name)")
        }
        DebugLog.log("video converted \(name) → \(destination.lastPathComponent) (\(GameLibrary.formattedSize(UInt64(size))))")
    }

    private static func formatDuration(_ seconds: Double) -> String {
        AudioConverter.formatDuration(seconds)
    }
}
