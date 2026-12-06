import AVFoundation
import Foundation

/// Converts a game's .ogg audio to .m4a at import time.
///
/// Why: games ship ogg-only audio and WebKit on iOS cannot decode
/// Vorbis, so without this every track is silent unless the runtime
/// WASM shim (GameAudio) decodes it live. A converted .m4a plays
/// natively — no WASM decode, no CPU cost at play time — and the
/// local server serves it in place of the .ogg (see
/// LocalGameServer). The .ogg files are KEPT: the runtime shim stays
/// as the fallback for anything unconverted, and deleting them
/// would save nothing that matters.
///
/// Build 18: the decode is NATIVE now. Builds 16–17 decoded with
/// the vendored WASM decoder inside a hidden WKWebView — one file
/// at a time, with a base64 round-trip through JS for every track,
/// a per-sample WAV built in JS, and a temp WAV file on disk. It
/// worked (build 17 fixed its bridging failure), but it was slow:
/// every file paid the full setup cost, and for the short SE files
/// — most of the 2,181 in a big game — setup cost more than the
/// decode. Now libvorbis 1.3.7 + libogg 1.3.5 are vendored as C
/// sources under Vorbis/ (BSD-style license, COPYING files in each
/// folder) and a thin streaming wrapper (Vorbis/VorbisDecode.c)
/// decodes straight to int16 PCM in chunks. No JS bridge, no
/// base64, no temp WAV: each chunk goes directly into the AAC
/// encoder, so a long track never sits in memory whole. On the VM
/// the native decoder ran at ~550–1000x realtime against real
/// ffmpeg-encoded Vorbis files (PCM matching ffmpeg's own decode
/// within 1 LSB), and 4-thread parallel decode produced identical
/// output — see the verification note in VorbisDecode.c.
/// Conversion runs in 4 parallel lanes (stride-partitioned), each
/// with its own decoder handle, so the 2,181-file job finishes in
/// minutes instead of however long the serial WASM run took.
///
/// Build 19: output is fixed at 44.1 kHz stereo AAC (the
/// converter resamples / upmixes the native PCM to it), because
/// the 182 files that failed in builds 17–18 all failed at
/// `AVAudioFile(forWriting:)` with error 560226676 ('!dat') —
/// the AAC encoder rejected output settings built from their
/// native Vorbis rates. A fresh converter is created per file
/// (no reset() reuse), tracks shorter than one AAC frame
/// (1024 samples) are silence-padded, and if AAC creation is
/// still rejected the file falls back to Apple Lossless in the
/// same .m4a. Vorbis holes (OV_HOLE) no longer fail a file.
///
/// Nothing here ever fails an import: one bad file is logged and
/// skipped, and convertGameAudio returns only the names that
/// failed.
enum AudioConverter {
    /// (phase, file, done, total, detail) — detail is the live
    /// rate + ETA ("12.3 files/s · ~4 min left"), empty until
    /// enough files have finished to estimate it.
    typealias ImportProgress = (_ phase: String, _ file: String, _ done: Int, _ total: Int, _ detail: String) -> Void

    /// LocalizedError so the log shows the real message ("ogg
    /// decode returned no audio") instead of the generic enum
    /// description ("The operation couldn't be completed…").
    enum ConverterError: Error, LocalizedError {
        case decoderMissing
        case decodeFailed(String)
        case encodeFailed(String)

        var errorDescription: String? {
            switch self {
            case .decoderMissing: return "decoder script missing from bundle"
            case .decodeFailed(let message): return message
            case .encodeFailed(let message): return message
            }
        }
    }

    /// Four files convert at once. A decoded 3-minute stereo WAV
    /// is ~30 MB, but the native decoder streams in 4096-frame
    /// chunks straight to the encoder, so a lane holds at most
    /// one chunk (~32 KB) plus the small .ogg itself — memory is
    /// not the limiter, and 4 lanes keeps the phone responsive
    /// while the job runs.
    private static let laneCount = 4

    /// Frames decoded + encoded per chunk. 4096 frames is 93 ms
    /// at 44.1 kHz — small enough to stream, large enough that
    /// per-chunk overhead is negligible.
    private static let chunkFrames = 4096

    // MARK: - Whole-game conversion

    /// Convert every .ogg under gameRoot/audio (recursive: bgm,
    /// bgs, me, se, any subfolder) to a sibling .m4a of the same
    /// base name, next to the original. A file whose sibling .m4a
    /// already exists is skipped. The original .ogg is never
    /// deleted. Calls `progress` once per finished file
    /// ("Converting audio", file name, done/total, rate + ETA).
    /// Returns the file names that failed to convert; never throws.
    ///
    /// Logging: each failure records the file, its size in bytes,
    /// WHICH step failed (read / decode / encode) and the actual
    /// error. The first 20 failures are logged in full, then a
    /// running count with a breakdown every 50 failures, then a
    /// final summary line with the breakdown AND the timing
    /// (total wall time, decode ms vs encode ms, files/s).
    static func convertGameAudio(gameRoot: URL, progress: @escaping ImportProgress) async -> [String] {
        let oggFiles = collectOggFiles(in: gameRoot.appendingPathComponent("audio"))
        let total = oggFiles.count
        let reporter = ConversionReporter(total: total, progress: progress)
        let startedAt = ContinuousClock.now

        let laneResults = await withTaskGroup(of: LaneResult.self) { group in
            for lane in 0..<laneCount {
                group.addTask {
                    var state = LaneState()
                    var result = LaneResult()
                    var index = lane
                    while index < oggFiles.count {
                        let oggURL = oggFiles[index]
                        index += laneCount
                        let m4aURL = oggURL.deletingPathExtension().appendingPathExtension("m4a")
                        if FileManager.default.fileExists(atPath: m4aURL.path) {
                            result.skipped += 1
                            await reporter.fileDone(name: oggURL.lastPathComponent, skipped: true)
                            continue
                        }
                        let size = (try? FileManager.default.attributesOfItem(atPath: oggURL.path)[.size] as? NSNumber)?.intValue ?? -1
                        var info = DecodedInfo()
                        do {
                            let readStart = ContinuousClock.now
                            let oggData = try Data(contentsOf: oggURL)
                            let decodeStart = ContinuousClock.now
                            result.readMs += readStart.duration(to: decodeStart) / .milliseconds(1)
                            let timing = try convertFile(oggData: oggData, destination: m4aURL, name: oggURL.lastPathComponent, lane: &state, info: &info)
                            result.decodeMs += timing.decodeMs
                            result.encodeMs += timing.encodeMs
                            result.converted += 1
                            await reporter.fileDone(name: oggURL.lastPathComponent, skipped: false)
                        } catch {
                            // Which step failed: Data(contentsOf:)
                            // throws a plain NSError (read); anything
                            // convertFile throws is a ConverterError
                            // that names its own step.
                            let step: String
                            if let converterError = error as? ConverterError {
                                switch converterError {
                                case .decodeFailed, .decoderMissing: step = "decode"
                                case .encodeFailed: step = "encode"
                                }
                            } else {
                                step = "read"
                            }
                            switch step {
                            case "decode":
                                result.decodeFailures += 1
                                result.decodeFailedNames.append(oggURL.lastPathComponent)
                            case "encode": result.encodeFailures += 1
                            default: result.readFailures += 1
                            }
                            result.failed.append(oggURL.lastPathComponent)
                            // A failed encode must not leave a
                            // partial .m4a behind — the server would
                            // serve it as if it were a good
                            // conversion.
                            try? FileManager.default.removeItem(at: m4aURL)
                            await reporter.fileFailed(
                                name: oggURL.lastPathComponent, size: size,
                                step: step, error: error, info: info.description)
                        }
                    }
                    return result
                }
            }
            var collected: [LaneResult] = []
            for await result in group {
                collected.append(result)
            }
            return collected
        }

        let converted = laneResults.reduce(0) { $0 + $1.converted }
        let skipped = laneResults.reduce(0) { $0 + $1.skipped }
        let failed = laneResults.flatMap { $0.failed }
        let decodeFailedNames = laneResults.flatMap { $0.decodeFailedNames }
        let decodeFailures = laneResults.reduce(0) { $0 + $1.decodeFailures }
        let encodeFailures = laneResults.reduce(0) { $0 + $1.encodeFailures }
        let readFailures = laneResults.reduce(0) { $0 + $1.readFailures }
        let decodeMs = laneResults.reduce(0.0) { $0 + $1.decodeMs }
        let encodeMs = laneResults.reduce(0.0) { $0 + $1.encodeMs }
        let wallSeconds = startedAt.duration(to: ContinuousClock.now) / .seconds(1)
        let rate = wallSeconds > 0 ? Double(total) / wallSeconds : 0
        DebugLog.log(
            "audio conversion: \(converted) converted, \(failed.count) failed, \(skipped) skipped in \(formatDuration(wallSeconds)) (\(String(format: "%.1f", rate)) files/s) — decode: \(Int(decodeMs)) ms, encode: \(Int(encodeMs)) ms, read: \(Int(laneResults.reduce(0.0) { $0 + $1.readMs })) ms, decode failures: \(decodeFailures), encode failures: \(encodeFailures), read failures: \(readFailures)")
        if !decodeFailedNames.isEmpty {
            DebugLog.log("audio conversion: decode failed files: \(decodeFailedNames.joined(separator: ", "))")
        }
        return failed
    }

    /// Synchronous file walk: the directory enumerator's iterator
    /// is unavailable from async contexts (Swift 6), so the walk
    /// lives in this plain function and the async converter only
    /// sees the finished list.
    private static func collectOggFiles(in audioDir: URL) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: audioDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var oggFiles: [URL] = []
        for case let url as URL in enumerator {
            if url.pathExtension.lowercased() == "ogg" {
                oggFiles.append(url)
            }
        }
        oggFiles.sort { $0.path < $1.path }
        return oggFiles
    }

    // MARK: - One file: native decode -> AAC encode, streamed

    /// Decode `oggData` with the native Vorbis decoder and encode
    /// it to AAC at `destination`, chunk by chunk — no WAV file,
    /// no whole-track PCM buffer. Throws a ConverterError naming
    /// the failing step (decode/encode); the read already
    /// happened before this is called. Timing is returned so the
    /// summary can say where the time went. `info` is filled in
    /// as the conversion proceeds, so a failure can still report
    /// the decoded rate/channels/frames.
    ///
    /// Build 19 — why the output is fixed at 44.1 kHz stereo:
    /// the 182 files that failed in builds 17–18 all failed at
    /// the same place, `AVAudioFile(forWriting: settings:)`,
    /// with `com.apple.coreaudio.avfaudio error 560226676`
    /// ('!dat'), under BOTH decoders (WASM in build 17, native
    /// in build 18) — so the decoder is ruled out and the
    /// failure is the output settings, which were built from
    /// each file's native Vorbis sample rate / channel count.
    /// The AAC encoder rejects those settings for these files
    /// (their native rates are not ones it accepts for AAC
    /// output). The output is therefore always 44.1 kHz stereo
    /// AAC — the canonical combination — and the converter
    /// resamples / upmixes the native PCM to it (AVAudioConverter
    /// does rate conversion and mono→stereo mapping natively),
    /// so the file's native rate no longer matters. Resampling
    /// preserves pitch and duration; 44.1 kHz is CD quality, so
    /// nothing audible is lost.
    private static func convertFile(oggData: Data, destination: URL, name: String, lane: inout LaneState, info: inout DecodedInfo) throws -> FileTiming {
        guard let decoder = NativeOggDecoder(data: oggData) else {
            throw ConverterError.decodeFailed("not a valid Ogg Vorbis stream")
        }
        let channels = decoder.channels
        let sampleRate = decoder.sampleRate
        info.sampleRate = sampleRate
        info.channels = channels
        let inFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate),
            channels: AVAudioChannelCount(channels), interleaved: true)
        guard let inFormat else {
            throw ConverterError.decodeFailed("unsupported audio format (\(sampleRate) Hz, \(channels)ch)")
        }
        // Fixed output: 44.1 kHz stereo AAC (see the note above).
        // If even that is rejected, fall back to Apple Lossless
        // in the same .m4a container — ALAC accepts any rate /
        // channel count and plays natively on iOS. The decoder
        // has not been read from yet at this point, so the
        // fallback can reuse the same handle.
        let aacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ]
        let output: AVAudioFile
        do {
            output = try AVAudioFile(forWriting: destination, settings: aacSettings)
        } catch let aacError {
            let alacSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatAppleLossless,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
            ]
            do {
                output = try AVAudioFile(forWriting: destination, settings: alacSettings)
                DebugLog.log("audio convert: \(name) fell back to ALAC (AAC output rejected: \(aacError.localizedDescription))")
            } catch {
                throw ConverterError.encodeFailed("could not create output file (AAC: \(aacError.localizedDescription); ALAC: \(error.localizedDescription))")
            }
        }
        // A fresh converter per file. The old per-lane cache
        // reused a converter across files with reset(), and a
        // reset AAC encoder is exactly the kind of stale state
        // that produced the lone -50 (paramErr) failure in the
        // log; creating one per file is cheap next to a decode
        // and removes the hazard entirely.
        guard let converter = AVAudioConverter(from: inFormat, to: output.processingFormat) else {
            throw ConverterError.encodeFailed("could not create audio converter")
        }

        // Reusable scratch: one chunk of int16 PCM. Sized for the
        // widest channel count this lane has seen so far.
        if lane.pcmScratch.count < chunkFrames * channels {
            lane.pcmScratch = [Int16](repeating: 0, count: chunkFrames * channels)
        }
        var decodeMs = 0.0
        var encodeMs = 0.0
        var totalFramesFed = 0
        var eof = false
        while !eof {
            let decodeStart = ContinuousClock.now
            let framesRead: Int
            do {
                framesRead = try lane.pcmScratch.withUnsafeMutableBufferPointer { ptr in
                    guard let base = ptr.baseAddress else { return 0 }
                    return try decoder.read(into: base, maxFrames: chunkFrames)
                }
            } catch {
                throw ConverterError.decodeFailed(error.localizedDescription)
            }
            decodeMs += decodeStart.duration(to: ContinuousClock.now) / .milliseconds(1)
            if framesRead == 0 { eof = true }
            totalFramesFed += framesRead
            info.totalFrames = totalFramesFed

            let encodeStart = ContinuousClock.now
            do {
                if framesRead > 0 {
                    guard let inBuffer = AVAudioPCMBuffer(
                        pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(chunkFrames)) else {
                        throw ConverterError.encodeFailed("could not allocate input buffer")
                    }
                    inBuffer.frameLength = AVAudioFrameCount(framesRead)
                    let channelData = inBuffer.int16ChannelData!
                    lane.pcmScratch.withUnsafeBufferPointer { src in
                        channelData[0].update(from: src.baseAddress!, count: framesRead * channels)
                    }
                    try encodeChunk(inBuffer, isLast: false, converter: converter, output: output)
                }
                if eof {
                    // AAC frames are 1024 samples: a track
                    // shorter than one frame can make the encoder
                    // fail the flush, so pad the tail with silence
                    // up to a full frame first (inaudible at the
                    // tail of a sub-second effect).
                    if totalFramesFed < 1024 {
                        let padFrames = 1024 - totalFramesFed
                        guard let padBuffer = AVAudioPCMBuffer(
                            pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(padFrames)) else {
                            throw ConverterError.encodeFailed("could not allocate padding buffer")
                        }
                        padBuffer.frameLength = AVAudioFrameCount(padFrames)
                        if let channelData = padBuffer.int16ChannelData {
                            channelData[0].initialize(repeating: 0, count: padFrames * channels)
                        }
                        try encodeChunk(padBuffer, isLast: false, converter: converter, output: output)
                        totalFramesFed += padFrames
                        info.totalFrames = totalFramesFed
                    }
                    // Last chunk (or an empty stream): tell the
                    // converter the stream ends here so it flushes
                    // its trailing frames instead of dropping the
                    // tail of the track.
                    try encodeChunk(nil, isLast: true, converter: converter, output: output)
                }
            } catch let error as ConverterError {
                throw error
            } catch {
                throw ConverterError.encodeFailed(error.localizedDescription)
            }
            encodeMs += encodeStart.duration(to: ContinuousClock.now) / .milliseconds(1)
        }
        return FileTiming(decodeMs: decodeMs, encodeMs: encodeMs)
    }

    /// Feed one input buffer (or nil for the end-of-stream flush)
    /// through the converter, writing every output buffer to the
    /// .m4a. Loops while the converter reports .haveData — it has
    /// more output from this input. .inputRanDry / .endOfStream
    /// mean this input buffer is done.
    private static func encodeChunk(
        _ inBuffer: AVAudioPCMBuffer?, isLast: Bool,
        converter: AVAudioConverter, output: AVAudioFile
    ) throws {
        let outFormat = converter.outputFormat
        // Output capacity: same frame count scaled by the rate
        // ratio, plus headroom for the encoder's internal
        // buffering (AAC frames are 1024 samples). The nil-input
        // flush needs only the headroom.
        let inFrames = inBuffer.map { Double($0.frameLength) } ?? 0
        let outCapacity = AVAudioFrameCount(
            ceil(inFrames * outFormat.sampleRate / converter.inputFormat.sampleRate)
        ) + 2048
        var supplied = false
        var status: AVAudioConverterOutputStatus = .endOfStream
        repeat {
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCapacity) else {
                throw ConverterError.encodeFailed("could not allocate output buffer")
            }
            var error: NSError?
            status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
                if supplied {
                    outStatus.pointee = isLast ? .endOfStream : .noDataNow
                    return nil
                }
                supplied = true
                outStatus.pointee = .haveData
                return inBuffer
            }
            if status == .error {
                throw ConverterError.encodeFailed(
                    error?.localizedDescription ?? "AAC converter error")
            }
            if outBuffer.frameLength > 0 {
                try output.write(from: outBuffer)
            }
        } while status == .haveData
    }

    // MARK: - Helpers

    /// "4 min", "37s", "1 h 5 min" — for the progress detail and
    /// the summary line.
    static func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total)s" }
        if total < 3600 { return "\(total / 60) min" }
        return "\(total / 3600) h \(total % 3600 / 60) min"
    }

    /// What the decoder learned about a file, filled in as the
/// conversion proceeds so a failure can still report it (the
/// next log then shows the rate/channels/frames that failed,
/// instead of only the file size).
private struct DecodedInfo {
    var sampleRate = 0
    var channels = 0
    var totalFrames = 0
    var description: String {
        "\(sampleRate) Hz, \(channels)ch, \(totalFrames) frames"
    }
}

/// One lane's totals, collected by the task group.
    private struct LaneResult {
        var converted = 0
        var skipped = 0
        var failed: [String] = []
        var decodeFailedNames: [String] = []
        var decodeFailures = 0
        var encodeFailures = 0
        var readFailures = 0
        var readMs = 0.0
        var decodeMs = 0.0
        var encodeMs = 0.0
    }

    private struct FileTiming {
        var decodeMs: Double
        var encodeMs: Double
    }

    /// Per-lane reusable state: a scratch PCM buffer. (Build 19
    /// removed the per-format AVAudioConverter cache: a fresh
    /// converter is created per file in convertFile, so no
    /// reset() state can leak from one file into the next.)
    /// Each lane owns its own state — never shared across tasks.
    private struct LaneState {
        var pcmScratch: [Int16] = []
    }
}

// MARK: - Progress + failure reporting (shared across lanes)

/// The one place lanes report completions and failures, so the
/// counts, the log lines, and the progress UI can never drift.
/// An actor because 4 lanes report concurrently.
private actor ConversionReporter {
    private let total: Int
    private let startedAt: ContinuousClock.Instant
    private let progress: AudioConverter.ImportProgress
    private var done = 0
    private var decodeFailures = 0
    private var encodeFailures = 0
    private var readFailures = 0
    private var failuresLogged = 0

    init(total: Int, progress: @escaping AudioConverter.ImportProgress) {
        self.total = total
        self.startedAt = ContinuousClock.now
        self.progress = progress
    }

    /// A file finished (converted or skipped — both count toward
    /// done). Reports live progress with rate + ETA once enough
    /// files have finished to estimate it.
    func fileDone(name: String, skipped: Bool) {
        done += 1
        progress("Converting audio", name, done, total, detail())
    }

    func fileFailed(name: String, size: Int, step: String, error: Error, info: String) {
        done += 1
        switch step {
        case "decode": decodeFailures += 1
        case "encode": encodeFailures += 1
        default: readFailures += 1
        }
        let totalFailures = decodeFailures + encodeFailures + readFailures
        // Decode failures are rare and their names matter (the
        // build 18 log only counted them), so they are always
        // logged in full; encode/read failures log the first 20.
        // `info` is the decoded rate/channels/frames, so the log
        // alone can say what the file was.
        if step == "decode" || failuresLogged < 20 {
            DebugLog.log("audio convert failed \(name) (\(size) bytes, step: \(step), \(info)): \(error.localizedDescription)")
            if step != "decode" { failuresLogged += 1 }
        } else if totalFailures % 50 == 0 {
            DebugLog.log("audio convert: \(totalFailures) failures so far — decode: \(decodeFailures), encode: \(encodeFailures), read: \(readFailures)")
        }
        progress("Converting audio", name, done, total, detail())
    }

    /// "12.3 files/s · ~4 min left". Empty until 5 files are done
    /// (the early rate is too noisy to show) or nothing is left.
    private func detail() -> String {
        guard done >= 5, total > 0, done < total else { return "" }
        let elapsed = startedAt.duration(to: ContinuousClock.now) / .seconds(1)
        guard elapsed > 0 else { return "" }
        let rate = Double(done) / elapsed
        guard rate > 0 else { return "" }
        let eta = Double(total - done) / rate
        return String(format: "%.1f files/s · ~%@ left", rate, AudioConverter.formatDuration(eta))
    }
}

// MARK: - Native Vorbis decoder (vendored libvorbis)

/// Thin Swift wrapper around Vorbis/VorbisDecode.c — one handle
/// per file, opened from the .ogg Data and read in chunks. Holds
/// the Data for the decoder's lifetime: the C code reads from the
/// Data's own bytes, so the buffer must not move or free until
/// close. Each handle is independent and thread-safe to use from
/// its own lane.
private final class NativeOggDecoder {
    private let handle: OpaquePointer
    private let data: Data
    let sampleRate: Int
    let channels: Int

    init?(data: Data) {
        guard !data.isEmpty else { return nil }
        var rate: Int32 = 0
        var channels: Int32 = 0
        var opened: OpaquePointer?
        data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            opened = iosrpgm_ogg_open(
                base.assumingMemoryBound(to: UInt8.self), data.count, &rate, &channels)
        }
        guard let handle = opened, rate > 0, channels > 0 else { return nil }
        self.handle = handle
        self.data = data
        self.sampleRate = Int(rate)
        self.channels = Int(channels)
    }

    deinit {
        iosrpgm_ogg_close(handle)
    }

    /// Read up to maxFrames of interleaved int16 PCM into
    /// `buffer`. Returns frames read, 0 at end of stream. Throws
    /// on a decode error.
    func read(into buffer: UnsafeMutablePointer<Int16>, maxFrames: Int) throws -> Int {
        let n = iosrpgm_ogg_read(handle, buffer, maxFrames)
        guard n >= 0 else {
            throw AudioConverter.ConverterError.decodeFailed("vorbis decode error")
        }
        return n
    }
}
