import AVFoundation
import CoreMedia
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
///
/// Build 20: the 182 files that failed in build 19 all failed in
/// the CONVERTER with `OSStatus error -1`, and every one of them
/// was a low-rate stream (22050 Hz mono, one 11025 Hz stereo) —
/// exactly the files whose native rate differs from the 44.1 kHz
/// output, so AVAudioConverter had to resample them. The
/// converter is never asked to resample any more: PcmNormalizer
/// normalizes decoded PCM to 44.1 kHz stereo int16 in code
/// first (linear interpolation; verified on the VM against real
/// decoder output — 22050 mono and 11025 stereo sines keep
/// their pitch and amplitude, chunked feeding matches
/// whole-file feeding). Files that are not Vorbis at all are
/// retried through AVFoundation, which reads MP3/AAC/WAV/CAF
/// natively.
///
/// Build 21: build 20 fixed only 4 of the 184 (2001 converted,
/// 180 failed). The 178 encode failures still fail at the
/// CONVERTER with `OSStatus error -1` — still all 22050 Hz mono
/// (one 11025 Hz stereo) — even though the converter is now fed
/// normalized 44.1 kHz stereo PCM. So the resampler was not the
/// (only) cause. The converter here only converts int16 PCM to
/// the file's float32 processing format (the AAC encoding itself
/// happens inside AVAudioFile.write), so a -1 from it means the
/// convert CALL is wrong, not the audio. Two contract violations
/// in the old input block are the suspects: it ignored the
/// `inNumberFrames` the converter asks for, and the end-of-stream
/// flush returned nil while claiming .haveData. The block now
/// honors both. The ALAC fallback also only ran when file
/// creation failed — never when convert failed — so it now runs
/// as a retry, and AVAssetWriter (the standard iOS AAC encoder,
/// no input-block protocol at all) is the last resort for files
/// both converter paths reject. Each failure now logs the
/// converter's input/output formats and the input buffer size,
/// so the next log can say exactly what the converter was given.
/// The 2 decode failures are settled (not Vorbis AND AVFoundation
/// rejects them — corrupt or not audio) and are left alone.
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
                            let timing = try await convertFile(oggData: oggData, oggURL: oggURL, destination: m4aURL, name: oggURL.lastPathComponent, lane: &state, info: &info)
                            result.decodeMs += timing.decodeMs
                            result.encodeMs += timing.encodeMs
                            // Which strategy won — for the summary
                            // line, so we know whether the converter
                            // or the AVAssetWriter fallback did the
                            // work (build 21).
                            if timing.strategy == .alacConverter { result.recoveredViaAlac += 1 }
                            else if timing.strategy == .assetWriter { result.recoveredViaAssetWriter += 1 }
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
        let recoveredViaAlac = laneResults.reduce(0) { $0 + $1.recoveredViaAlac }
        let recoveredViaAssetWriter = laneResults.reduce(0) { $0 + $1.recoveredViaAssetWriter }
        let wallSeconds = startedAt.duration(to: ContinuousClock.now) / .seconds(1)
        let rate = wallSeconds > 0 ? Double(total) / wallSeconds : 0
        DebugLog.log(
            "audio conversion: \(converted) converted, \(failed.count) failed, \(skipped) skipped in \(formatDuration(wallSeconds)) (\(String(format: "%.1f", rate)) files/s) — decode: \(Int(decodeMs)) ms, encode: \(Int(encodeMs)) ms, read: \(Int(laneResults.reduce(0.0) { $0 + $1.readMs })) ms, decode failures: \(decodeFailures), encode failures: \(encodeFailures), read failures: \(readFailures), recovered via ALAC: \(recoveredViaAlac), via AVAssetWriter: \(recoveredViaAssetWriter)")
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
    ///
    /// Build 20 — why the PCM is normalized in code first: the
    /// 182 files that failed in build 19 all failed in the
    /// CONVERTER with `OSStatus error -1`, and every one of them
    /// was a low-rate stream (22050 Hz mono, one 11025 Hz
    /// stereo) — i.e. exactly the files whose native rate
    /// differs from the 44.1 kHz output, so AVAudioConverter had
    /// to resample them. Files already at 44.1 kHz converted
    /// fine, so the converter's own resampler is the suspect
    /// (its block-based input protocol gives it one buffer at a
    /// time and it cannot pull more when upsampling). The
    /// converter is therefore never asked to resample any more:
    /// PcmNormalizer below upsamples / downsamples / upmixes the
    /// decoded PCM to 44.1 kHz stereo int16 in code (linear
    /// interpolation; 22050->44100 is an exact 2x, 11025->44100
    /// an exact 4x), and the converter only ever sees 44.1 kHz
    /// stereo — the exact path the 1,997 converted files took.
    /// Encode failures now also say which path (AAC/ALAC) and
    /// which call (convert/write) failed.
    ///
    /// Decode `oggData` and encode it to `destination`, trying
    /// three encode strategies in order and returning the first
    /// that works: AAC via AVAudioConverter, ALAC via
    /// AVAudioConverter, then AVAssetWriter. Each strategy
    /// re-decodes from scratch (the decode is cheap and
    /// deterministic), so a failed attempt leaves nothing
    /// behind. Throws a ConverterError naming every failed
    /// strategy if all three fail. `info` is filled in as the
    /// conversion proceeds, so a failure can still report the
    /// decoded rate/channels/frames.
    ///
    /// Build 21 — why three strategies: the 178 files that
    /// failed in build 20 all fail at the converter's convert
    /// call with OSStatus -1 even after normalization, and the
    /// ALAC fallback never ran for them (it only triggered on
    /// file-creation failure). So the converter path is tried
    /// with a contract-correct input block, then retried as
    /// ALAC, then retried through AVAssetWriter, which has no
    /// input-block protocol at all.
    private static func convertFile(oggData: Data, oggURL: URL, destination: URL, name: String, lane: inout LaneState, info: inout DecodedInfo) async throws -> FileTiming {
        // Open the source once: native rate/channels plus a
        // factory that makes a FRESH chunk reader per attempt.
        // A Vorbis decoder handle is single-use (it cannot be
        // rewound), so each strategy re-opens it from oggData.
        let source: PCMSource
        if let decoder = NativeOggDecoder(data: oggData) {
            let rate = decoder.sampleRate
            let channels = decoder.channels
            info.sampleRate = rate
            info.channels = channels
            source = PCMSource(rate: rate, channels: channels) {
                guard let fresh = NativeOggDecoder(data: oggData) else {
                    throw ConverterError.decodeFailed("could not reopen ogg decoder")
                }
                return { buffer, maxFrames in try fresh.read(into: buffer, maxFrames: maxFrames) }
            }
        } else {
            // Not an Ogg Vorbis stream. Some games ship audio in
            // another format mislabeled .ogg — AVFoundation reads
            // MP3/AAC/WAV/CAF natively, so try it before giving up.
            // (The runtime WASM shim cannot play these either: it
            // uses the same Vorbis decoder.)
            let pcm: AVFoundationPCM
            do {
                pcm = try readViaAVFoundation(url: oggURL, name: name, info: &info)
            } catch let error as ConverterError {
                throw error
            } catch {
                throw ConverterError.decodeFailed("not a valid Ogg Vorbis stream; AVFoundation also rejects it: \(error.localizedDescription)")
            }
            let samples = pcm.samples
            let totalFrames = pcm.frames
            source = PCMSource(rate: pcm.rate, channels: pcm.channels) {
                var offset = 0
                return { buffer, maxFrames in
                    let n = min(maxFrames, totalFrames - offset)
                    if n > 0 {
                        samples.withUnsafeBufferPointer { src in
                            buffer.update(from: src.baseAddress! + offset * pcm.channels, count: n * pcm.channels)
                        }
                        offset += n
                    }
                    return n
                }
            }
        }

        var failures: [String] = []
        for strategy in [EncodeStrategy.aacConverter, .alacConverter, .assetWriter] {
            // A failed attempt must not leave a partial .m4a
            // behind for the next attempt (or the server) to
            // mistake for a good conversion.
            try? FileManager.default.removeItem(at: destination)
            do {
                switch strategy {
                case .aacConverter, .alacConverter:
                    let reader = try source.makeReader()
                    return try convertPCM(
                        rate: source.rate, channels: source.channels,
                        destination: destination, name: name, lane: &lane, info: &info,
                        strategy: strategy, nextChunk: reader)
                case .assetWriter:
                    return try await convertViaAssetWriter(
                        rate: source.rate, channels: source.channels,
                        destination: destination, name: name, lane: &lane, info: &info,
                        makeReader: source.makeReader)
                }
            } catch {
                failures.append("\(strategy.rawValue): \(error.localizedDescription)")
            }
        }
        throw ConverterError.encodeFailed("all encode strategies failed (\(failures.joined(separator: "; ")))")
    }

    /// Encode PCM from `nextChunk` to `destination`. `nextChunk`
    /// fills the buffer with up to maxFrames of interleaved
    /// int16 PCM at `rate`/`channels` and returns the frames
    /// read (0 at end of stream); it throws a ConverterError
    /// naming the decode step on failure. The PCM is normalized
    /// to 44.1 kHz stereo in code (see PcmNormalizer) before it
    /// reaches the encoder, so the converter never resamples.
    /// `strategy` picks the output codec (AAC or ALAC, both in
    /// the same .m4a container); the strategy loop in convertFile
    /// retries with the next one when this one fails (build 21 —
    /// the old code only fell back to ALAC when file creation
    /// failed, never when convert failed).
    private static func convertPCM(
        rate: Int, channels: Int, destination: URL, name: String,
        lane: inout LaneState, info: inout DecodedInfo,
        strategy: EncodeStrategy, nextChunk: ChunkReader
    ) throws -> FileTiming {
        info.sampleRate = rate
        info.channels = channels
        let inFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: Double(rate),
            channels: AVAudioChannelCount(channels), interleaved: true)
        guard let inFormat else {
            throw ConverterError.decodeFailed("unsupported audio format (\(rate) Hz, \(channels)ch)")
        }
        // Normalized format: everything the encoder sees is
        // 44.1 kHz stereo int16 (see the Build 20 note above).
        // Files already in that format skip the normalizer and
        // take the direct path below.
        let normalizedFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 44_100,
            channels: 2, interleaved: true)
        guard let normalizedFormat else {
            throw ConverterError.encodeFailed("could not create normalized audio format")
        }
        let needsNormalize = !(rate == 44_100 && channels == 2)
        let encodeFormat = needsNormalize ? normalizedFormat : inFormat
        // Fixed output: 44.1 kHz stereo, in the codec this
        // strategy names. ALAC accepts any rate / channel count
        // and plays natively on iOS, so it is the retry when AAC
        // convert fails (build 21).
        let path = strategy.rawValue
        let settings: [String: Any]
        switch strategy {
        case .aacConverter:
            settings = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000,
            ]
        case .alacConverter:
            settings = [
                AVFormatIDKey: kAudioFormatAppleLossless,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2,
            ]
        case .assetWriter:
            // convertPCM never runs the asset-writer strategy.
            throw ConverterError.encodeFailed("internal error: asset-writer strategy in convertPCM")
        }
        let output: AVAudioFile
        do {
            output = try AVAudioFile(forWriting: destination, settings: settings)
        } catch {
            throw ConverterError.encodeFailed("could not create output file (\(path): \(error.localizedDescription))")
        }
        // A fresh converter per file (see the Build 19 note).
        // Its input is the normalized format, so it never
        // resamples — it only converts int16 to the file's PCM
        // processing format at the same rate.
        guard let converter = AVAudioConverter(from: encodeFormat, to: output.processingFormat) else {
            throw ConverterError.encodeFailed("\(path): could not create audio converter")
        }

        var normalizer = PcmNormalizer(inRate: rate, inChannels: channels)
        // Reusable scratch: one chunk of int16 PCM. Sized for
        // the channel count of the file being converted.
        if lane.pcmScratch.count < chunkFrames * channels {
            lane.pcmScratch = [Int16](repeating: 0, count: chunkFrames * channels)
        }
        // Staged normalized frames waiting to be encoded
        // (interleaved 44.1 kHz stereo). Only used when
        // normalizing; a stage holds at most one chunk plus the
        // few frames the resampler emits from it.
        var stage: [Int16] = []
        var stageFrames = 0
        var decodeMs = 0.0
        var encodeMs = 0.0
        var nativeFramesFed = 0
        var outFramesFed = 0
        var eof = false
        while !eof {
            let decodeStart = ContinuousClock.now
            let framesRead: Int
            do {
                framesRead = try lane.pcmScratch.withUnsafeMutableBufferPointer { ptr in
                    guard let base = ptr.baseAddress else { return 0 }
                    return try nextChunk(base, chunkFrames)
                }
            } catch {
                throw ConverterError.decodeFailed(error.localizedDescription)
            }
            decodeMs += decodeStart.duration(to: ContinuousClock.now) / .milliseconds(1)
            if framesRead == 0 { eof = true }
            nativeFramesFed += framesRead
            info.totalFrames = nativeFramesFed

            let encodeStart = ContinuousClock.now
            do {
                if needsNormalize {
                    if framesRead > 0 {
                        normalizer.feed(
                            lane.pcmScratch[0..<(framesRead * channels)],
                            frames: framesRead, isLast: false, into: &stage)
                        stageFrames = stage.count / 2
                    }
                    if eof {
                        normalizer.feed([], frames: 0, isLast: true, into: &stage)
                        stageFrames = stage.count / 2
                    }
                    // Encode full chunks from the stage.
                    while stageFrames >= chunkFrames {
                        try encodeStagedFrames(
                            stage[0..<(chunkFrames * 2)], format: normalizedFormat,
                            converter: converter, output: output, path: path)
                        stage.removeFirst(chunkFrames * 2)
                        stageFrames -= chunkFrames
                        outFramesFed += chunkFrames
                    }
                    if eof {
                        if stageFrames > 0 {
                            try encodeStagedFrames(
                                stage[0..<(stageFrames * 2)], format: normalizedFormat,
                                converter: converter, output: output, path: path)
                            outFramesFed += stageFrames
                            stage.removeAll()
                            stageFrames = 0
                        }
                        // AAC frames are 1024 samples: a track
                        // shorter than one frame can make the
                        // encoder fail the flush, so pad the tail
                        // with silence up to a full frame first
                        // (inaudible at the tail of a sub-second
                        // effect).
                        if outFramesFed < 1024 {
                            let padFrames = 1024 - outFramesFed
                            guard let padBuffer = AVAudioPCMBuffer(
                                pcmFormat: normalizedFormat, frameCapacity: AVAudioFrameCount(padFrames)) else {
                                throw ConverterError.encodeFailed("\(path): could not allocate padding buffer")
                            }
                            padBuffer.frameLength = AVAudioFrameCount(padFrames)
                            if let channelData = padBuffer.int16ChannelData {
                                channelData[0].initialize(repeating: 0, count: padFrames * 2)
                            }
                            try encodeChunk(padBuffer, isLast: false, converter: converter, output: output, path: path)
                            outFramesFed += padFrames
                        }
                        // Last chunk (or an empty stream): tell
                        // the converter the stream ends here so it
                        // flushes its trailing frames instead of
                        // dropping the tail of the track.
                        try encodeChunk(nil, isLast: true, converter: converter, output: output, path: path)
                    }
                } else {
                    if framesRead > 0 {
                        guard let inBuffer = AVAudioPCMBuffer(
                            pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(chunkFrames)) else {
                            throw ConverterError.encodeFailed("\(path): could not allocate input buffer")
                        }
                        inBuffer.frameLength = AVAudioFrameCount(framesRead)
                        let channelData = inBuffer.int16ChannelData!
                        lane.pcmScratch.withUnsafeBufferPointer { src in
                            channelData[0].update(from: src.baseAddress!, count: framesRead * channels)
                        }
                        try encodeChunk(inBuffer, isLast: false, converter: converter, output: output, path: path)
                        outFramesFed += framesRead
                    }
                    if eof {
                        // AAC frames are 1024 samples: a track
                        // shorter than one frame can make the encoder
                        // fail the flush, so pad the tail with silence
                        // up to a full frame first (inaudible at the
                        // tail of a sub-second effect).
                        if outFramesFed < 1024 {
                            let padFrames = 1024 - outFramesFed
                            guard let padBuffer = AVAudioPCMBuffer(
                                pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(padFrames)) else {
                                throw ConverterError.encodeFailed("\(path): could not allocate padding buffer")
                            }
                            padBuffer.frameLength = AVAudioFrameCount(padFrames)
                            if let channelData = padBuffer.int16ChannelData {
                                channelData[0].initialize(repeating: 0, count: padFrames * channels)
                            }
                            try encodeChunk(padBuffer, isLast: false, converter: converter, output: output, path: path)
                            outFramesFed += padFrames
                        }
                        // Last chunk (or an empty stream): tell the
                        // converter the stream ends here so it flushes
                        // its trailing frames instead of dropping the
                        // tail of the track.
                        try encodeChunk(nil, isLast: true, converter: converter, output: output, path: path)
                    }
                }
            } catch let error as ConverterError {
                throw error
            } catch {
                throw ConverterError.encodeFailed("\(path): \(error.localizedDescription)")
            }
            encodeMs += encodeStart.duration(to: ContinuousClock.now) / .milliseconds(1)
        }
        return FileTiming(decodeMs: decodeMs, encodeMs: encodeMs, strategy: strategy)
    }

    /// Feed one input buffer (or nil for the end-of-stream flush)
    /// through the converter, writing every output buffer to the
    /// .m4a. Loops while the converter reports .haveData — it has
    /// more output from this input. .inputRanDry / .endOfStream
    /// mean this input buffer is done.
    ///
    /// Build 21 — the input block honors the converter's
    /// contract, which the old block violated twice: it ignored
    /// the `inNumberFrames` the converter asks for (the block
    /// must never hand it more frames than that — the converter
    /// consumes the buffer in slices and is re-invoked for the
    /// rest), and the end-of-stream flush returned nil while
    /// claiming .haveData (returning nil must mean .noDataNow or
    /// .endOfStream). The converter answers some of these with
    /// OSStatus -1, which is exactly the error the 178 files
    /// hit in build 20. On failure the message now also carries
    /// the converter's input/output formats and the input buffer
    /// size, so the next log can say what the converter was
    /// actually given.
    private static func encodeChunk(
        _ inBuffer: AVAudioPCMBuffer?, isLast: Bool,
        converter: AVAudioConverter, output: AVAudioFile, path: String
    ) throws {
        let outFormat = converter.outputFormat
        let inFormat = converter.inputFormat
        // Output capacity: same frame count scaled by the rate
        // ratio, plus headroom for the encoder's internal
        // buffering (AAC frames are 1024 samples). The nil-input
        // flush needs only the headroom.
        let inFrames = inBuffer.map { Double($0.frameLength) } ?? 0
        let outCapacity = AVAudioFrameCount(
            ceil(inFrames * outFormat.sampleRate / inFormat.sampleRate)
        ) + 2048
        // Frames of inBuffer already handed to the converter,
        // across every block invocation in this call.
        var handedOut: AVAudioFrameCount = 0
        var status: AVAudioConverterOutputStatus = .endOfStream
        repeat {
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCapacity) else {
                throw ConverterError.encodeFailed("could not allocate output buffer")
            }
            var error: NSError?
            status = converter.convert(to: outBuffer, error: &error) { inNumberFrames, outStatus in
                guard let inBuffer else {
                    // Flush call: there is no input buffer —
                    // end the stream here. Never claim .haveData
                    // while returning nil.
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let remaining = inBuffer.frameLength - handedOut
                guard remaining > 0 else {
                    outStatus.pointee = isLast ? .endOfStream : .noDataNow
                    return nil
                }
                let take = min(remaining, inNumberFrames)
                guard take > 0 else {
                    // The converter asked for nothing right now.
                    outStatus.pointee = .noDataNow
                    return nil
                }
                // Hand it at most what it asked for: a fresh
                // buffer holding the next `take` frames.
                guard let slice = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: take) else {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                slice.frameLength = take
                copyPCM(from: inBuffer, offset: handedOut, count: take, into: slice)
                handedOut += take
                outStatus.pointee = .haveData
                return slice
            }
            if status == .error {
                throw ConverterError.encodeFailed(
                    "\(path) convert failed: \(error?.localizedDescription ?? "converter error")"
                    + " (in \(describeFormat(inFormat)), out \(describeFormat(outFormat)),"
                    + " input \(inBuffer.map { "\($0.frameLength)/\($0.frameCapacity) frames" } ?? "nil"),"
                    + " handed out \(handedOut) frames)")
            }
            if outBuffer.frameLength > 0 {
                do {
                    try output.write(from: outBuffer)
                } catch {
                    throw ConverterError.encodeFailed(
                        "\(path) write failed: \(error.localizedDescription)")
                }
            }
        } while status == .haveData
    }

    /// Copy `count` frames of interleaved int16 PCM from `src`
    /// (starting at frame `offset`) into `dst` (from frame 0).
    /// Both buffers are interleaved int16 — the only format this
    /// converter ever feeds the encoder (build 21, for the
    /// input-block slicing in encodeChunk).
    private static func copyPCM(from src: AVAudioPCMBuffer, offset: AVAudioFrameCount, count: AVAudioFrameCount, into dst: AVAudioPCMBuffer) {
        guard let srcData = src.int16ChannelData, let dstData = dst.int16ChannelData else { return }
        let channels = Int(src.format.channelCount)
        dstData[0].update(
            from: srcData[0].advanced(by: Int(offset) * channels),
            count: Int(count) * channels)
    }

    /// "44100 Hz, 2ch, int16 interleaved" — for failure lines, so
    /// the next log can say what the converter was actually
    /// configured with (build 21).
    private static func describeFormat(_ format: AVAudioFormat) -> String {
        let common: String
        switch format.commonFormat {
        case .pcmFormatFloat32: common = "float32"
        case .pcmFormatFloat64: common = "float64"
        case .pcmFormatInt16: common = "int16"
        case .pcmFormatInt32: common = "int32"
        default: common = "\(format.commonFormat)"
        }
        return "\(Int(format.sampleRate)) Hz, \(format.channelCount)ch, \(common)\(format.isInterleaved ? " interleaved" : " non-interleaved")"
    }

    /// Encode `frames` of interleaved 44.1 kHz stereo int16
    /// (from the normalizer's stage) through the converter.
    private static func encodeStagedFrames(
        _ frames: ArraySlice<Int16>, format: AVAudioFormat,
        converter: AVAudioConverter, output: AVAudioFile, path: String
    ) throws {
        let count = frames.count / 2
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else {
            throw ConverterError.encodeFailed("\(path): could not allocate input buffer")
        }
        buffer.frameLength = AVAudioFrameCount(count)
        frames.withUnsafeBufferPointer { src in
            buffer.int16ChannelData![0].update(from: src.baseAddress!, count: frames.count)
        }
        try encodeChunk(buffer, isLast: false, converter: converter, output: output, path: path)
    }

    // MARK: - AVAssetWriter fallback (Build 21)

    /// Encode normalized PCM to `destination` with AVAssetWriter
    /// — the last resort for files both AVAudioConverter paths
    /// reject. AVAssetWriter is the standard iOS AAC encoder
    /// (what recording apps use): it takes CMSampleBuffers of
    /// PCM and handles AAC framing, priming, and the .m4a
    /// container itself, so there is no converter input-block
    /// protocol to get wrong. Streams decoded chunks through the
    /// normalizer into 1-second sample buffers, so a long track
    /// never sits in memory whole. Throws a ConverterError
    /// naming the failing step.
    private static func convertViaAssetWriter(
        rate: Int, channels: Int, destination: URL, name: String,
        lane: inout LaneState, info: inout DecodedInfo,
        makeReader: () throws -> ChunkReader
    ) async throws -> FileTiming {
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: destination, fileType: .m4a)
        } catch {
            throw ConverterError.encodeFailed("AVAssetWriter could not create output file: \(error.localizedDescription)")
        }
        let aacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else {
            throw ConverterError.encodeFailed("AVAssetWriter cannot add audio input")
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw ConverterError.encodeFailed("AVAssetWriter could not start writing: \(writer.error?.localizedDescription ?? "unknown error")")
        }
        writer.startSession(atSourceTime: .zero)

        // PCM format description for the sample buffers: 44.1 kHz
        // stereo int16 interleaved (the normalized format).
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 44_100, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        var formatDesc: CMFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &formatDesc) == noErr, let formatDesc else {
            throw ConverterError.encodeFailed("AVAssetWriter could not create PCM format description")
        }

        let startedAt = ContinuousClock.now
        let reader: ChunkReader
        do {
            reader = try makeReader()
        } catch {
            throw ConverterError.decodeFailed(error.localizedDescription)
        }
        let needsNormalize = !(rate == 44_100 && channels == 2)
        var normalizer = PcmNormalizer(inRate: rate, inChannels: channels)
        if lane.pcmScratch.count < chunkFrames * channels {
            lane.pcmScratch = [Int16](repeating: 0, count: chunkFrames * channels)
        }
        // Normalized frames waiting to be appended (interleaved
        // 44.1 kHz stereo). Drained in 1-second buffers so memory
        // stays bounded on long tracks.
        var pending: [Int16] = []
        var pts = CMTime.zero
        var totalFrames = 0
        var decodeMs = 0.0
        var eof = false
        while !eof {
            let decodeStart = ContinuousClock.now
            let framesRead: Int
            do {
                framesRead = try lane.pcmScratch.withUnsafeMutableBufferPointer { ptr in
                    guard let base = ptr.baseAddress else { return 0 }
                    return try reader(base, chunkFrames)
                }
            } catch {
                throw ConverterError.decodeFailed(error.localizedDescription)
            }
            decodeMs += decodeStart.duration(to: ContinuousClock.now) / .milliseconds(1)
            if framesRead == 0 { eof = true }
            totalFrames += framesRead
            info.totalFrames = totalFrames
            if needsNormalize {
                if framesRead > 0 {
                    normalizer.feed(
                        lane.pcmScratch[0..<(framesRead * channels)],
                        frames: framesRead, isLast: false, into: &pending)
                }
                if eof {
                    normalizer.feed([], frames: 0, isLast: true, into: &pending)
                }
            } else if framesRead > 0 {
                pending.append(contentsOf: lane.pcmScratch[0..<(framesRead * channels)])
            }
            while pending.count >= 44_100 * 2 {
                let slice = Array(pending[0..<(44_100 * 2)])
                try await appendSamples(slice, frames: 44_100, pts: pts, writer: writer, input: input, formatDesc: formatDesc)
                pending.removeFirst(44_100 * 2)
                pts = CMTimeAdd(pts, CMTime(value: 44_100, timescale: 44_100))
            }
            if eof, !pending.isEmpty {
                let frames = pending.count / 2
                try await appendSamples(pending, frames: frames, pts: pts, writer: writer, input: input, formatDesc: formatDesc)
                pending.removeAll()
            }
        }
        let encodeMs = startedAt.duration(to: ContinuousClock.now) / .milliseconds(1) - decodeMs

        input.markAsFinished()
        let completed: Bool = await withCheckedContinuation { continuation in
            writer.finishWriting {
                continuation.resume(returning: writer.status == .completed)
            }
        }
        guard completed else {
            throw ConverterError.encodeFailed("AVAssetWriter finish failed: \(writer.error?.localizedDescription ?? "unknown error")")
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size > 0 else {
            throw ConverterError.encodeFailed("AVAssetWriter produced an empty file")
        }
        return FileTiming(decodeMs: decodeMs, encodeMs: encodeMs, strategy: .assetWriter)
    }

    /// Build one CMSampleBuffer from `frames` of interleaved
    /// 44.1 kHz stereo int16 PCM starting at `pts` and append it
    /// to the writer input, waiting briefly if the input is not
    /// ready. Throws a ConverterError on any failure.
    private static func appendSamples(
        _ samples: [Int16], frames: Int, pts: CMTime,
        writer: AVAssetWriter, input: AVAssetWriterInput, formatDesc: CMFormatDescription
    ) async throws {
        guard frames > 0 else { return }
        var blockBuffer: CMBlockBuffer?
        let byteCount = frames * 2 * 2  // frames * channels * bytesPerSample
        let blockStatus = samples.withUnsafeBytes { ptr in
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: UnsafeMutableRawPointer(mutating: ptr.baseAddress!),
                blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil, offsetToData: 0, dataLength: byteCount,
                flags: [], blockBufferOut: &blockBuffer)
        }
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else {
            throw ConverterError.encodeFailed("AVAssetWriter could not create sample data buffer (status \(blockStatus))")
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: CMTimeValue(frames), timescale: 44_100),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: formatDesc,
            sampleCount: CMItemCount(frames), sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sampleBuffer)
        guard sbStatus == noErr, let sampleBuffer else {
            throw ConverterError.encodeFailed("AVAssetWriter could not create sample buffer (status \(sbStatus))")
        }
        // The writer input is not real-time, so it is almost
        // always ready; wait briefly rather than dropping a
        // buffer.
        var waited = 0
        while !input.isReadyForMoreMediaData, waited < 1000 {
            try await Task.sleep(nanoseconds: 1_000_000)
            waited += 1
        }
        guard input.isReadyForMoreMediaData else {
            throw ConverterError.encodeFailed("AVAssetWriter input never became ready")
        }
        guard input.append(sampleBuffer) else {
            throw ConverterError.encodeFailed("AVAssetWriter append failed: \(writer.error?.localizedDescription ?? "unknown error")")
        }
    }

    // MARK: - PCM normalization (Build 20)

    /// Normalizes decoded PCM to 44.1 kHz stereo int16 in code,
    /// so AVAudioConverter never has to resample (see the Build
    /// 20 note in convertFile). Linear interpolation: for the
    /// exact integer ratios in the wild (22050->44100 is 2x,
    /// 11025->44100 is 4x) this is exact; for other ratios it is
    /// a straight-line approximation between adjacent samples,
    /// which is fine for game audio. Mono input is duplicated to
    /// both channels. Streaming: feed decoded chunks in order;
    /// the tail frame is carried over so interpolation is
    /// continuous across chunks. Verified on the VM against real
    /// decoder output (see /tmp/vorbis-test/test_resampler.py):
    /// 22050 mono and 11025 stereo sines keep their pitch and
    /// amplitude, and chunked feeding matches whole-file feeding.
    private struct PcmNormalizer {
        let inRate: Int
        let inChannels: Int
        private var pending: [Int16] = []
        private var pendingFrames = 0
        private var srcPos: Double = 0

        init(inRate: Int, inChannels: Int) {
            self.inRate = inRate
            self.inChannels = inChannels
        }

        /// Feed `frames` of interleaved int16 PCM (native rate /
        /// channels); appends normalized 44.1 kHz stereo frames
        /// (interleaved) to `out`. Call once more with `frames:
        /// 0, isLast: true` at end of stream to flush the tail.
        mutating func feed(_ input: ArraySlice<Int16>, frames: Int, isLast: Bool, into out: inout [Int16]) {
            if frames > 0 {
                pending.append(contentsOf: input)
                pendingFrames += frames
            }
            let ratio = Double(inRate) / 44_100.0
            // Generate while two input frames are available to
            // interpolate between.
            while srcPos + 1.0 < Double(pendingFrames) {
                appendFrame(at: srcPos, into: &out)
                srcPos += ratio
            }
            // Drop fully consumed input frames, keeping the
            // fractional position.
            let consumed = Int(srcPos)
            if consumed > 0 {
                pending.removeFirst(consumed * inChannels)
                pendingFrames -= consumed
                srcPos -= Double(consumed)
            }
            if isLast {
                // Emit the tail up to the last input frame,
                // holding the final sample (there is no next
                // frame to interpolate to).
                while srcPos < Double(pendingFrames) {
                    appendFrameClamped(at: srcPos, into: &out)
                    srcPos += ratio
                }
                pending.removeAll()
                pendingFrames = 0
                srcPos = 0
            }
        }

        private func appendFrame(at pos: Double, into out: inout [Int16]) {
            let i = Int(pos)
            let frac = Float(pos - Double(i))
            for ch in 0..<2 {
                let srcCh = ch < inChannels ? ch : inChannels - 1
                let a = Int(pending[i * inChannels + srcCh])
                let b = Int(pending[(i + 1) * inChannels + srcCh])
                out.append(Int16(clamping: a + Int(Float(b - a) * frac)))
            }
        }

        private func appendFrameClamped(at pos: Double, into out: inout [Int16]) {
            let i = min(Int(pos), pendingFrames - 1)
            let j = min(i + 1, pendingFrames - 1)
            let frac = Float(pos - Double(i))
            for ch in 0..<2 {
                let srcCh = ch < inChannels ? ch : inChannels - 1
                let a = Int(pending[i * inChannels + srcCh])
                let b = Int(pending[j * inChannels + srcCh])
                out.append(Int16(clamping: a + Int(Float(b - a) * frac)))
            }
        }
    }

    // MARK: - Non-Vorbis fallback (Build 20)

    /// What AVFoundation read from a file that is not Vorbis:
    /// interleaved int16 PCM plus its native rate/channels.
    private struct AVFoundationPCM {
        var samples: [Int16]
        var frames: Int
        var rate: Int
        var channels: Int
    }

    /// Try to read `url` with AVFoundation (MP3/AAC/WAV/CAF…).
    /// Throws a ConverterError on any failure. Logs what the
    /// file actually is when it opens, so the next log says
    /// what those mislabeled files were.
    private static func readViaAVFoundation(url: URL, name: String, info: inout DecodedInfo) throws -> AVFoundationPCM {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw ConverterError.decodeFailed("AVFoundation could not allocate read buffer")
        }
        try file.read(into: buffer)
        let frames = Int(buffer.frameLength)
        guard frames > 0 else {
            throw ConverterError.decodeFailed("AVFoundation file has no audio frames")
        }
        let rate = Int(format.sampleRate)
        let channels = Int(format.channelCount)
        info.sampleRate = rate
        info.channels = channels
        DebugLog.log("audio convert: \(name) is not Vorbis — AVFoundation reads it as \(fourCC(file.fileFormat.streamDescription.pointee.mFormatID)), \(rate) Hz, \(channels)ch, \(frames) frames")
        var samples = [Int16](repeating: 0, count: frames * channels)
        switch format.commonFormat {
        case .pcmFormatFloat32:
            guard let ch = buffer.floatChannelData else {
                throw ConverterError.decodeFailed("AVFoundation float buffer has no channel data")
            }
            if format.isInterleaved {
                for i in 0..<(frames * channels) {
                    samples[i] = Int16(clamping: Int((ch[0][i] * 32767).rounded()))
                }
            } else {
                for f in 0..<frames {
                    for c in 0..<channels {
                        samples[f * channels + c] = Int16(clamping: Int((ch[c][f] * 32767).rounded()))
                    }
                }
            }
        case .pcmFormatInt16:
            guard let ch = buffer.int16ChannelData else {
                throw ConverterError.decodeFailed("AVFoundation int16 buffer has no channel data")
            }
            if format.isInterleaved {
                samples = Array(UnsafeBufferPointer(start: ch[0], count: frames * channels))
            } else {
                for f in 0..<frames {
                    for c in 0..<channels {
                        samples[f * channels + c] = ch[c][f]
                    }
                }
            }
        case .pcmFormatInt32:
            guard let ch = buffer.int32ChannelData else {
                throw ConverterError.decodeFailed("AVFoundation int32 buffer has no channel data")
            }
            if format.isInterleaved {
                for i in 0..<(frames * channels) {
                    samples[i] = Int16(clamping: Int(ch[0][i] >> 16))
                }
            } else {
                for f in 0..<frames {
                    for c in 0..<channels {
                        samples[f * channels + c] = Int16(clamping: Int(ch[c][f] >> 16))
                    }
                }
            }
        default:
            throw ConverterError.decodeFailed("AVFoundation PCM format \(format.commonFormat) is not supported")
        }
        return AVFoundationPCM(samples: samples, frames: frames, rate: rate, channels: channels)
    }

    /// "mp3", "aac", "WAVE" — the 4-char code of an
    /// AudioFormatID, for the log.
    private static func fourCC(_ id: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((id >> 24) & 0xFF), UInt8((id >> 16) & 0xFF),
            UInt8((id >> 8) & 0xFF), UInt8(id & 0xFF),
        ]
        return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? String(format: "%08x", id)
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
        // Build 21: files the converter rejected but a later
        // strategy saved (ALAC converter / AVAssetWriter).
        var recoveredViaAlac = 0
        var recoveredViaAssetWriter = 0
    }

    private struct FileTiming {
        var decodeMs: Double
        var encodeMs: Double
        var strategy: EncodeStrategy
    }

    /// Which encoder produced a file — for the summary line, so
    /// we know whether the converter or the AVAssetWriter
    /// fallback did the work (build 21).
    enum EncodeStrategy: String {
        case aacConverter = "AAC"
        case alacConverter = "ALAC"
        case assetWriter = "AVAssetWriter"
    }

    /// A chunk reader: fills `buffer` with up to `maxFrames` of
    /// interleaved int16 PCM and returns the frames read (0 at
    /// end of stream); throws a ConverterError on failure.
    typealias ChunkReader = (UnsafeMutablePointer<Int16>, Int) throws -> Int

    /// A decoded-audio source: native rate/channels plus a
    /// factory that makes a FRESH chunk reader per encode
    /// attempt. A Vorbis decoder handle is single-use — it
    /// cannot be rewound — so each retry re-opens it from the
    /// .ogg data (build 21).
    private struct PCMSource {
        let rate: Int
        let channels: Int
        let makeReader: () throws -> ChunkReader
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
