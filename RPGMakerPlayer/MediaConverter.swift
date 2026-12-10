import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// The ONE media converter (build 29): a game's .ogg audio → .m4a
/// and its .webm movies → .mp4, in a single import pass, one queue,
/// one progress model, one settings toggle, one log summary.
///
/// Why: games ship ogg-only audio and WebM movies, and WebKit on iOS
/// can play neither — Vorbis has no decoder in WebKit, and VP8/VP9
/// is rejected with NotSupportedError. A converted file plays
/// natively and the local server serves it in place of the original
/// (see LocalGameServer). The originals are KEPT: the runtime WASM
/// audio shim stays as the fallback for unconverted audio, and
/// deleting the originals would save nothing that matters.
///
/// Before build 29 this was two converters: AudioConverter
/// (ogg→m4a, native since build 18) and VideoConverter (.webm→.mp4,
/// which could only hand the file to AVFoundation — and AVFoundation
/// cannot read WebM/VP8 at all, so every VP8 movie failed with a
/// "convert it on a PC with ffmpeg" log line). Build 29 vendors the
/// VP8 decoder in-app (VP8/: libnestegg demux + libvpx VP8 decode,
/// see VP8/README.md) so the movie converts on the phone, and folds
/// both converters into this one type: one import-time pass over
/// audio + movies, one progress bar ("Converting media"), one
/// "Convert media at import" setting, one "media conversion:"
/// summary line. The old split is gone — AudioConverter.swift and
/// VideoConverter.swift are deleted, not kept as wrappers.
///
/// Audio path (builds 18–21, unchanged in shape): the decode is
/// NATIVE. libvorbis 1.3.7 + libogg 1.3.5 are vendored as C sources
/// under Vorbis/ and a thin streaming wrapper (Vorbis/VorbisDecode.c)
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
///
/// Video path (build 29, VP9 added build 94): a .webm is demuxed
/// with libnestegg and its VP8/VP9 track is decoded with the
/// vendored libvpx (VP8/VP9 decoder, pure C — see
/// VP8/WebmVpxDecode.c), then re-encoded to
/// H.264 with AVAssetWriter + a pixel-buffer adaptor. A Vorbis
/// audio track in the same .webm is decoded with the same vendored
/// libvorbis the audio path uses (raw packets — Vorbis-in-WebM has
/// no Ogg framing, so the Ogg wrapper cannot be reused) and muxed
/// in as AAC; a video-only .webm produces a video-only .mp4. The
/// .mp4 lands next to the .webm with the same base name and the
/// server serves it in place of the .webm request. A file the
/// in-app decoder cannot handle (a corrupt stream, or a codec
/// other than VP8/VP9) is logged with its real container/codec
/// and the PC ffmpeg fallback — the same fallback build 25
/// logged, now the last resort instead of the only path.
///
/// Nothing here ever fails an import: one bad file is logged and
/// skipped, and convertGameMedia returns only the outcome counts.
enum MediaConverter {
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

    /// Convert every .ogg in `oggFiles` to a sibling .m4a of the
    /// same base name, next to the original. A file whose sibling
    /// .m4a already exists is skipped. The original .ogg is never
    /// deleted. Calls `progress` once per finished file
    /// ("Converting media", file name, done/total, rate + ETA).
    /// Returns the outcome counts; never throws. The list is
    /// collected by convertGameMedia (which needs the combined
    /// audio + video total for the single progress bar), and the
    /// summary line is logged there — this phase logs only its
    /// per-file failures.
    ///
    /// Logging: each failure records the file, its size in bytes,
    /// WHICH step failed (read / decode / encode) and the actual
    /// error. The first 20 failures are logged in full, then a
    /// running count with a breakdown every 50 failures.
    static func convertGameAudio(oggFiles: [URL], gameRoot: URL, progress: @escaping ImportProgress) async -> AudioOutcome {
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
                        // Build 97 — per-file log: the conversion
                        // used to log only one summary line at the
                        // end, so a crash mid-phase left the log
                        // silent about which file it died on (the
                        // 2026-12-10 01:25:37 crash, build 95).
                        // Every file logs started/finished with
                        // its index/total, so the last "started"
                        // without a "finished" names the file.
                        // Lanes run concurrently, so lines from
                        // the 4 lanes interleave — each line
                        // carries its own index.
                        let fileIndex = index + 1
                        let fileName = oggURL.lastPathComponent
                        // Build 98 — game-relative path (not just
                        // the file name): same-named files in
                        // different folders (e.g. se/ and bgs/)
                        // are indistinguishable by name alone, and
                        // the 192 kHz file that trapped
                        // PcmNormalizer on builds 95/97 was
                        // invisible in the log for exactly that
                        // reason. Falls back to the file name if
                        // the URL is ever outside the game root.
                        let relPath: String
                        if oggURL.path.hasPrefix(gameRoot.path + "/") {
                            relPath = String(oggURL.path.dropFirst(gameRoot.path.count + 1))
                        } else {
                            relPath = fileName
                        }
                        index += laneCount
                        DebugLog.log("media convert audio \(fileIndex)/\(total) \(relPath) started")
                        let m4aURL = oggURL.deletingPathExtension().appendingPathExtension("m4a")
                        if FileManager.default.fileExists(atPath: m4aURL.path) {
                            result.skipped += 1
                            await reporter.fileDone(name: fileName, skipped: true)
                            DebugLog.log("media convert audio \(fileIndex)/\(total) \(relPath) finished — skipped (.m4a already exists)")
                            continue
                        }
                        let size = (try? FileManager.default.attributesOfItem(atPath: oggURL.path)[.size] as? NSNumber)?.intValue ?? -1
                        var info = DecodedInfo()
                        do {
                            let readStart = ContinuousClock.now
                            let oggData = try Data(contentsOf: oggURL)
                            let decodeStart = ContinuousClock.now
                            result.readMs += readStart.duration(to: decodeStart) / .milliseconds(1)
                            let timing = try await convertFile(oggData: oggData, oggURL: oggURL, destination: m4aURL, name: relPath, lane: &state, info: &info)
                            result.decodeMs += timing.decodeMs
                            result.encodeMs += timing.encodeMs
                            // Which strategy won — for the summary
                            // line, so we know whether the converter
                            // or the AVAssetWriter fallback did the
                            // work (build 21).
                            if timing.strategy == .alacConverter { result.recoveredViaAlac += 1 }
                            else if timing.strategy == .assetWriter { result.recoveredViaAssetWriter += 1 }
                            result.converted += 1
                            await reporter.fileDone(name: fileName, skipped: false)
                            DebugLog.log("media convert audio \(fileIndex)/\(total) \(relPath) finished")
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
                                name: fileName, size: size,
                                step: step, error: error, info: info.description)
                            DebugLog.log("media convert audio \(fileIndex)/\(total) \(relPath) finished — failed")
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
        let readMs = laneResults.reduce(0.0) { $0 + $1.readMs }
        let recoveredViaAlac = laneResults.reduce(0) { $0 + $1.recoveredViaAlac }
        let recoveredViaAssetWriter = laneResults.reduce(0) { $0 + $1.recoveredViaAssetWriter }
        let wallSeconds = startedAt.duration(to: ContinuousClock.now) / .seconds(1)
        // No summary log here: convertGameMedia logs the one
        // "media conversion:" summary for the whole job.
        return AudioOutcome(
            converted: converted, skipped: skipped, failed: failed,
            decodeFailedNames: decodeFailedNames,
            decodeFailures: decodeFailures, encodeFailures: encodeFailures,
            readFailures: readFailures, decodeMs: decodeMs,
            encodeMs: encodeMs, readMs: readMs,
            recoveredViaAlac: recoveredViaAlac,
            recoveredViaAssetWriter: recoveredViaAssetWriter,
            wallSeconds: wallSeconds)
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
                        // Build 97 — no force unwrap: an empty
                        // sample array (0 channels, or a file
                        // whose frame count disagrees with its
                        // samples) has a nil baseAddress, and the
                        // old `src.baseAddress!` trapped here with
                        // EXC_BREAKPOINT instead of failing the
                        // file. Throw so the file is logged and
                        // skipped and the import continues.
                        var copied = false
                        samples.withUnsafeBufferPointer { src in
                            if let base = src.baseAddress {
                                buffer.update(from: base + offset * pcm.channels, count: n * pcm.channels)
                                copied = true
                            }
                        }
                        guard copied else {
                            throw ConverterError.decodeFailed("empty PCM buffer for \(name) (\(totalFrames) frames, \(pcm.channels)ch)")
                        }
                        offset += n
                    }
                    return n
                }
            }
        }

        // Build 98 — log the file's native rate/channels with
        // its game-relative path (not just the file name):
        // same-named files in different folders (e.g. se/ and
        // bgs/) are indistinguishable by name alone, and the
        // rate is what decides the normalize path — the 192 kHz
        // file that trapped PcmNormalizer on builds 95/97 was
        // invisible in the log for exactly that reason.
        DebugLog.log("media convert audio \(name): \(source.rate) Hz, \(source.channels)ch")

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
                        // Build 97 — no force unwrap: a buffer
                        // whose int16 channel data is nil, or an
                        // empty scratch array (nil baseAddress),
                        // trapped here with EXC_BREAKPOINT
                        // (crash report 2026-12-10 01:25:37, build
                        // 95) instead of failing the file. Throw
                        // so the file is logged and skipped and
                        // the import continues.
                        guard let channelData = inBuffer.int16ChannelData else {
                            throw ConverterError.encodeFailed("\(path): input buffer has no int16 channel data (\(name))")
                        }
                        var copied = false
                        lane.pcmScratch.withUnsafeBufferPointer { src in
                            if let base = src.baseAddress {
                                channelData[0].update(from: base, count: framesRead * channels)
                                copied = true
                            }
                        }
                        guard copied else {
                            throw ConverterError.encodeFailed("\(path): empty PCM scratch buffer (\(name))")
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
        // Build 97 — no force unwrap: a buffer whose int16
        // channel data is nil, or an empty staged slice (nil
        // baseAddress), trapped here with EXC_BREAKPOINT
        // (this helper is inlined into convertPCM — the two
        // convertPCM frames in the 2026-12-10 01:25:37 crash
        // report, build 95) instead of failing the file. Throw
        // so the file is logged and skipped and the import
        // continues.
        guard let channelData = buffer.int16ChannelData else {
            throw ConverterError.encodeFailed("\(path): staged buffer has no int16 channel data")
        }
        var copied = false
        frames.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                channelData[0].update(from: base, count: frames.count)
                copied = true
            }
        }
        guard copied else {
            throw ConverterError.encodeFailed("\(path): empty staged frames")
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
        // Build 97 — the sample count must cover the frames
        // being copied; a short array would read past its end.
        // Fail the file instead of reading out of bounds.
        guard samples.count >= frames * 2 else {
            throw ConverterError.encodeFailed("AVAssetWriter PCM sample count mismatch (\(samples.count) samples for \(frames) frames)")
        }
        var blockBuffer: CMBlockBuffer?
        let byteCount = frames * 2 * 2  // frames * channels * bytesPerSample
        // Build 29 — ownership fix: the PCM is malloc'd and handed
        // to the block buffer WITH kCFAllocatorDefault as the block
        // allocator, so the block buffer owns it and frees it when
        // done. The old code passed a pointer into the Swift array
        // with the same allocator — the block buffer would free()
        // storage the array still owned (a double-free). That path
        // never ran on device before build 21's log showed the AAC
        // converter winning every file, so it never fired; the
        // video transcode uses this for real now, so it is fixed.
        guard let raw = malloc(byteCount) else {
            throw ConverterError.encodeFailed("AVAssetWriter could not allocate sample data buffer")
        }
        // Build 97 — no force unwrap: an empty sample array has
        // a nil baseAddress, and the old `ptr.baseAddress!`
        // trapped with EXC_BREAKPOINT instead of failing the
        // file. Throw (freeing the malloc'd buffer) so the file
        // is logged and skipped and the import continues. This
        // path serves both the audio AVAssetWriter fallback and
        // the video transcode's audio track.
        var copied = false
        samples.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                raw.copyMemory(from: base, byteCount: byteCount)
                copied = true
            }
        }
        guard copied else {
            free(raw)
            throw ConverterError.encodeFailed("AVAssetWriter could not read PCM samples")
        }
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: raw,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: byteCount,
            flags: 0, blockBufferOut: &blockBuffer)
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else {
            free(raw)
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
            // Build 98 — clamp the drop: at input rates above
            // 44.1 kHz, ratio > 1, so srcPos can overshoot
            // pendingFrames (192 kHz, ratio 4.354: the loop
            // exits with srcPos up to pendingFrames - 1 + ratio,
            // so Int(srcPos) can be 4097 against 4096 held) and
            // the old removeFirst(consumed) trapped with
            // EXC_BREAKPOINT ("can't remove more items than it
            // contains") — builds 95/97, crash reports
            // 2026-12-10 01:25:37 and 02:12:44, inRate 192000,
            // consumed 4097, pending.count 8192. Dropping only
            // what is held is correct for decimation: the
            // leftover offset carries into the next chunk.
            let drop = min(Int(srcPos), pendingFrames)
            if drop > 0 {
                pending.removeFirst(drop * inChannels)
                pendingFrames -= drop
                srcPos -= Double(drop)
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

    // MARK: - Unified entry (build 29)

    /// What one import-time media pass returns: the outcome counts
    /// for both kinds, so the library and the per-game options can
    /// report one result instead of two.
    struct MediaResult {
        var audioConverted = 0
        var audioSkipped = 0
        var audioFailed: [String] = []
        var videoConverted = 0
        var videoSkipped = 0
        var videoFailed: [String] = []
        var totalConverted: Int { audioConverted + videoConverted }
        var totalSkipped: Int { audioSkipped + videoSkipped }
        var totalFailed: [String] { audioFailed + videoFailed }
        var totalFiles: Int { totalConverted + totalSkipped + totalFailed.count }
    }

    /// What the audio phase returns (for the one summary line).
    struct AudioOutcome {
        var converted = 0
        var skipped = 0
        var failed: [String] = []
        var decodeFailedNames: [String] = []
        var decodeFailures = 0
        var encodeFailures = 0
        var readFailures = 0
        var decodeMs = 0.0
        var encodeMs = 0.0
        var readMs = 0.0
        var recoveredViaAlac = 0
        var recoveredViaAssetWriter = 0
        var wallSeconds = 0.0
    }

    /// What the video phase returns (for the one summary line).
    struct VideoOutcome {
        var converted = 0
        var skipped = 0
        var failed: [(name: String, reason: String)] = []
        var wallSeconds = 0.0
    }

    /// Convert a game's media in ONE pass: every .ogg under
    /// gameRoot/audio to a sibling .m4a, then every movie under
    /// gameRoot/movies/ to a sibling .mp4. One progress stream
    /// ("Converting media", done/total across both kinds), one
    /// summary log line. Never throws and never fails an import:
    /// a bad file is logged and skipped. The per-game options
    /// sheet calls this for already-imported games; the importer
    /// calls it for fresh imports.
    static func convertGameMedia(gameRoot: URL, progress: @escaping ImportProgress) async -> MediaResult {
        let oggFiles = collectOggFiles(in: gameRoot.appendingPathComponent("audio"))
        let videoFiles = collectVideoFiles(in: gameRoot.appendingPathComponent("movies"))
        let combinedTotal = oggFiles.count + videoFiles.count
        let startedAt = ContinuousClock.now
        var result = MediaResult()

        // Audio first (4 lanes), then video (serial, one file at a
        // time — movies are big). Each phase reports into the same
        // combined progress: the audio phase's done counts from 0,
        // the video phase's from oggFiles.count.
        let audioOutcome = await convertGameAudio(oggFiles: oggFiles, gameRoot: gameRoot) { _, file, done, _, detail in
            progress("Converting media", file, done, combinedTotal, detail)
        }
        result.audioConverted = audioOutcome.converted
        result.audioSkipped = audioOutcome.skipped
        result.audioFailed = audioOutcome.failed

        let videoOutcome = await convertGameVideos(videoFiles: videoFiles, audioDone: oggFiles.count) { _, file, done, _, detail in
            progress("Converting media", file, oggFiles.count + done, combinedTotal, detail)
        }
        result.videoConverted = videoOutcome.converted
        result.videoSkipped = videoOutcome.skipped
        result.videoFailed = videoOutcome.failed.map(\.name)

        // The ONE summary line for the whole job.
        let wallSeconds = startedAt.duration(to: ContinuousClock.now) / .seconds(1)
        let rate = wallSeconds > 0 ? Double(combinedTotal) / wallSeconds : 0
        DebugLog.log(
            "media conversion: \(result.totalConverted) converted, \(result.totalFailed.count) failed, \(result.totalSkipped) skipped in \(formatDuration(wallSeconds)) (\(String(format: "%.1f", rate)) files/s) — audio: \(audioOutcome.converted) converted, \(audioOutcome.failed.count) failed (decode: \(audioOutcome.decodeFailures), encode: \(audioOutcome.encodeFailures), read: \(audioOutcome.readFailures); decode \(Int(audioOutcome.decodeMs)) ms, encode \(Int(audioOutcome.encodeMs)) ms, recovered via ALAC: \(audioOutcome.recoveredViaAlac), via AVAssetWriter: \(audioOutcome.recoveredViaAssetWriter)); video: \(videoOutcome.converted) converted, \(videoOutcome.failed.count) failed")
        if !audioOutcome.decodeFailedNames.isEmpty {
            DebugLog.log("media conversion: audio decode failed files: \(audioOutcome.decodeFailedNames.joined(separator: ", "))")
        }
        for (name, reason) in videoOutcome.failed.prefix(20) {
            DebugLog.log("media convert failed \(name) (video): \(reason)")
        }
        if videoOutcome.failed.count > 20 {
            DebugLog.log("media conversion: …and \(videoOutcome.failed.count - 20) more video failures")
        }
        return result
    }

    // MARK: - Video: WebM → MP4 (build 29, in-app VP8 decode; VP9 added build 94)

    /// Convert every movie in `videoFiles` to a sibling .mp4 of the
    /// same base name, next to the original. A .webm whose sibling
    /// .mp4 already exists is skipped; an .mp4 AVFoundation can
    /// already read is skipped too. The original is never deleted.
    /// Runs serially (one file at a time — movies are big) with
    /// progress ("Converting media", file name, done/total, rate +
    /// ETA). Returns the outcome; never throws. Each failure is
    /// logged by convertGameMedia with the file, its probed
    /// container/codec, and the actual error.
    private static func convertGameVideos(videoFiles: [URL], audioDone: Int = 0, progress: @escaping ImportProgress) async -> VideoOutcome {
        let total = videoFiles.count
        let startedAt = ContinuousClock.now
        var converted = 0
        var skipped = 0
        var failed: [(name: String, reason: String)] = []
        var done = 0
        // Build 97 — heartbeat state (same reason as the audio
        // phase): every 10 files or every 5 s, whichever comes
        // first, so a crash mid-conversion leaves a trail.
        var lastHeartbeatAt = startedAt
        var lastHeartbeatDone = 0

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
            // Build 97 — per-file log (same reason as the audio
            // phase): the last "started" without a "finished"
            // names the file a crash died on. The probe info
            // (container + codecs) rides on the started line;
            // the dimensions are logged by transcodeWebmToMp4
            // once the track opens, before any frame is decoded.
            // This loop is serial, so a started line without a
            // matching finished line IS the file it died on.
            let fileIndex = done + 1
            DebugLog.log("media convert video \(fileIndex)/\(total) \(name) started — \(probeInfo)")
            var outcome = "finished"
            if ext == "webm" {
                let mp4URL = url.deletingPathExtension().appendingPathExtension("mp4")
                if FileManager.default.fileExists(atPath: mp4URL.path) {
                    skipped += 1
                    outcome = "finished — skipped (.mp4 already exists)"
                    // Skips are logged, not silent: a run that
                    // converts 0 files because every sibling
                    // already exists must not look in the log like
                    // a run that did nothing (build 33 — Jose's
                    // "0 of 2183 converted" run had no video
                    // lines at all).
                    DebugLog.log("media convert video \(name): skipped — .mp4 sibling already exists")
                } else {
                    do {
                        try await transcodeWebmToMp4(source: url, destination: mp4URL, name: name, probeInfo: probeInfo)
                        converted += 1
                    } catch {
                        // The exact stage that failed (build 33):
                        // demux = the WebM could not be opened /
                        // has no VP8/VP9 track, decode = a VP8/VP9 frame
                        // failed, encode = AVAssetWriter setup /
                        // append, mux = finishWriting, write = the
                        // output came out empty. The summary loop
                        // in convertGameMedia prints this reason,
                        // so the next log names the stage instead
                        // of just saying "see the debug log".
                        outcome = "finished — failed"
                        failed.append((name, "stage=\(videoFailureStage(error)) \(probeInfo) — \(error.localizedDescription)"))
                        try? FileManager.default.removeItem(at: mp4URL)
                    }
                }
            } else {
                // .mp4/.mov/.m4v: already the playable shape when
                // AVFoundation reads it — nothing to convert.
                if await avFoundationCanRead(url) {
                    skipped += 1
                    outcome = "finished — skipped (already playable)"
                    DebugLog.log("media convert video \(name): skipped — already playable")
                } else {
                    outcome = "finished — failed"
                    failed.append((name, "stage=probe \(probeInfo) — AVFoundation cannot read this file (codec not supported on iOS); convert it on a PC with ffmpeg and place the .mp4 next to it"))
                }
            }
            DebugLog.log("media convert video \(fileIndex)/\(total) \(name) \(outcome)")
            done += 1
            progress("Converting media", name, done, total, detail())
            let now = ContinuousClock.now
            let sinceLast = lastHeartbeatAt.duration(to: now) / .seconds(1)
            if done - lastHeartbeatDone >= 10 || sinceLast >= 5 {
                let elapsed = startedAt.duration(to: now) / .seconds(1)
                DebugLog.log("media convert: \(done)/\(total) audio=\(audioDone) video=\(done) elapsed=\(formatDuration(elapsed))")
                lastHeartbeatDone = done
                lastHeartbeatAt = now
            }
        }

        let wallSeconds = startedAt.duration(to: ContinuousClock.now) / .seconds(1)
        return VideoOutcome(converted: converted, skipped: skipped, failed: failed, wallSeconds: wallSeconds)
    }

    /// The pipeline stage a video transcode error came from
    /// (build 33), read off the ConverterError the throw sites
    /// already produce — no error-type change needed. demux =
    /// the WebM could not be opened or has no VP8/VP9 track /
    /// dimensions; decode = a VP8/VP9 frame failed mid-stream;
    /// encode = AVAssetWriter setup or frame append; mux =
    /// finishWriting; write = the output came out empty.
    private static func videoFailureStage(_ error: Error) -> String {
        guard let converterError = error as? ConverterError else { return "read" }
        switch converterError {
        case .decoderMissing:
            return "decode"
        case .decodeFailed(let message):
            if message.contains("no VP8/VP9 video track") || message.contains("no dimensions") {
                return "demux"
            }
            return "decode"
        case .encodeFailed(let message):
            if message.contains("finish failed") { return "mux" }
            if message.contains("empty file") { return "write" }
            return "encode"
        }
    }

    /// The ffmpeg fallback line, kept from build 25: the remaining
    /// path for a file the in-app decoder cannot handle (a
    /// corrupt stream, or a codec other than VP8/VP9). It is now
    /// the last resort, not the only path — a VP8/VP9 file
    /// converts on the phone.
    private static func vp8FallbackMessage(name: String, probeInfo: String, detail: String) -> String {
        "\(probeInfo) — \(detail). Convert it on a PC: ffmpeg -i \(name) -c:v libx264 -pix_fmt yuv420p -c:a aac \(name.replacingOccurrences(of: ".webm", with: ".mp4")) and place the .mp4 next to the .webm."
    }

    /// Transcode one .webm to H.264 .mp4 with the in-app VP8/VP9
    /// decoder (VP8/WebmVpxDecode.c: libnestegg demux + libvpx
    /// VP8/VP9 decode → I420 frames → H.264 via AVAssetWriter + a
    /// pixel-buffer adaptor). If the WebM has a Vorbis audio
    /// track, it is decoded with the vendored libvorbis (the same
    /// library the audio path uses — raw packets, since
    /// Vorbis-in-WebM has no Ogg framing) and muxed in as AAC;
    /// a video-only .webm produces a video-only .mp4. Throws a
    /// ConverterError naming the failing step. The destination is
    /// removed by the caller on failure, so a partial .mp4 is
    /// never served as a good conversion.
    private static func transcodeWebmToMp4(source: URL, destination: URL, name: String, probeInfo: String) async throws {
        // --- Open the VP8/VP9 video track.
        var videoErr = [CChar](repeating: 0, count: 512)
        var width: Int32 = 0
        var height: Int32 = 0
        guard let video = source.path.withCString({ cPath in
            iosrpgm_webm_video_open(cPath, &width, &height, &videoErr, videoErr.count)
        }) else {
            let detail = String(cString: videoErr)
            throw ConverterError.decodeFailed(vp8FallbackMessage(
                name: name, probeInfo: probeInfo,
                detail: detail.isEmpty ? "no VP8/VP9 video track found" : detail))
        }
        defer { iosrpgm_webm_video_close(video) }
        guard width > 0, height > 0 else {
            throw ConverterError.decodeFailed(vp8FallbackMessage(
                name: name, probeInfo: probeInfo,
                detail: "video track has no dimensions"))
        }
        // Build 97 — dimensions in the log before any frame is
        // decoded, so a crash mid-transcode names the file and
        // its size (the probe line in convertGameVideos has the
        // container/codecs but no dimensions).
        DebugLog.log("media convert video \(name): opened \(width)x\(height) — \(probeInfo)")

        // --- Optional Vorbis audio track. nil with an empty error
        // means the file is video-only (normal); a non-empty error
        // means the track exists but is broken — log it and
        // continue video-only (audio is a bonus, never a blocker).
        var audioErr = [CChar](repeating: 0, count: 512)
        var audioRate: Int32 = 0
        var audioChannels: Int32 = 0
        let audio = source.path.withCString { cPath in
            iosrpgm_webm_audio_open(cPath, &audioRate, &audioChannels, &audioErr, audioErr.count)
        }
        if audio == nil {
            let msg = String(cString: audioErr)
            if !msg.isEmpty {
                DebugLog.log("media convert: \(name) audio track unusable (\(msg)) — continuing video-only")
            }
        }
        defer { if let audio { iosrpgm_webm_audio_close(audio) } }
        let hasAudio = audio != nil

        // --- Writer + video input.
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        } catch {
            throw ConverterError.encodeFailed("could not create output file: \(error.localizedDescription)")
        }
        // Bitrate scales with pixels (~0.15 bits per pixel per
        // frame at 30 fps): ~1 Mbps at 640x360, ~9 Mbps at 1080p.
        let bitrate = min(12_000_000, max(500_000, Int(width) * Int(height) * 30 * 15 / 100))
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(width),
            AVVideoHeightKey: Int(height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoMaxKeyFrameIntervalKey: 60,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ] as [String: Any],
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else {
            throw ConverterError.encodeFailed("AVAssetWriter cannot add video input")
        }
        writer.add(videoInput)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8Planar,
                kCVPixelBufferWidthKey as String: Int(width),
                kCVPixelBufferHeightKey as String: Int(height),
            ])

        // --- Audio input, if the first audio chunk produces
        // samples. Peeking first means a track that yields nothing
        // never gets added (an empty audio track fails
        // finishWriting), and the peeked chunk is the first chunk
        // the audio loop appends.
        var audioInput: AVAssetWriterInput?
        var audioFormatDesc: CMFormatDescription?
        var pendingAudio: [Int16] = []
        var pendingAudioFrames = 0
        var firstAudioPtsNs: Int64 = 0
        if let audio, hasAudio {
            var pcm = [Int16](repeating: 0, count: 4096 * max(1, Int(audioChannels)))
            var pts: Int64 = 0
            let n = iosrpgm_webm_audio_read(audio, &pcm, 4096, &pts)
            if n > 0 {
                pendingAudio = Array(pcm[0..<(Int(n) * Int(audioChannels))])
                pendingAudioFrames = Int(n)
                firstAudioPtsNs = pts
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
                audioInput = input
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
                audioFormatDesc = formatDesc
            } else if n < 0 {
                DebugLog.log("media convert: \(name) audio decode failed at the first packet — continuing video-only")
            }
            // n == 0: the audio track is empty — video-only.
        }

        guard writer.startWriting() else {
            throw ConverterError.encodeFailed("AVAssetWriter could not start writing: \(writer.error?.localizedDescription ?? "unknown error")")
        }
        writer.startSession(atSourceTime: .zero)

        // --- Video: decode frames and append them. Presentation
        // times are the packet timestamps, rebased so the first
        // frame is at zero (WebM timestamps normally start at 0
        // already; this only guards against a late-starting file).
        guard let pool = adaptor.pixelBufferPool else {
            throw ConverterError.encodeFailed("AVAssetWriter has no pixel buffer pool")
        }
        var framesWritten = 0
        var basePtsNs: Int64?
        while true {
            var y: UnsafePointer<UInt8>?
            var u: UnsafePointer<UInt8>?
            var v: UnsafePointer<UInt8>?
            var yStride: Int32 = 0
            var uStride: Int32 = 0
            var vStride: Int32 = 0
            var fw: Int32 = 0
            var fh: Int32 = 0
            var ptsNs: Int64 = 0
            var durNs: Int64 = 0
            var keyframe: Int32 = 0
            var frameErr = [CChar](repeating: 0, count: 512)
            let r = iosrpgm_webm_video_read_frame(
                video, &y, &u, &v, &yStride, &uStride, &vStride,
                &fw, &fh, &ptsNs, &durNs, &keyframe, &frameErr, frameErr.count)
            if r < 0 {
                throw ConverterError.decodeFailed("decode failed: \(String(cString: frameErr))")
            }
            if r == 0 { break }
            guard let y, let u, let v else {
                throw ConverterError.decodeFailed("decoder returned a frame with no planes")
            }
            if basePtsNs == nil { basePtsNs = ptsNs }
            let pts = CMTime(value: ptsNs - (basePtsNs ?? 0), timescale: 1_000_000_000)
            // Copy the I420 planes into a fresh pixel buffer,
            // honoring both strides. Only the display size is
            // copied (the coded size is macroblock-padded); chroma
            // is half size in each dimension, rounded up.
            var px: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &px) == kCVReturnSuccess, let px else {
                throw ConverterError.encodeFailed("could not allocate pixel buffer")
            }
            CVPixelBufferLockBaseAddress(px, [])
            // Unlocked by the defer at the end of this iteration —
            // including on the throw paths below.
            defer { CVPixelBufferUnlockBaseAddress(px, []) }
            guard let yDst = CVPixelBufferGetBaseAddressOfPlane(px, 0),
                  let uDst = CVPixelBufferGetBaseAddressOfPlane(px, 1),
                  let vDst = CVPixelBufferGetBaseAddressOfPlane(px, 2) else {
                throw ConverterError.encodeFailed("could not lock pixel buffer planes")
            }
            let yDstStride = CVPixelBufferGetBytesPerRowOfPlane(px, 0)
            let uDstStride = CVPixelBufferGetBytesPerRowOfPlane(px, 1)
            let vDstStride = CVPixelBufferGetBytesPerRowOfPlane(px, 2)
            let w = Int(fw), h = Int(fh)
            let cw = (w + 1) / 2, ch = (h + 1) / 2
            for row in 0..<h {
                memcpy(yDst + row * yDstStride, y + row * Int(yStride), w)
            }
            for row in 0..<ch {
                memcpy(uDst + row * uDstStride, u + row * Int(uStride), cw)
                memcpy(vDst + row * vDstStride, v + row * Int(vStride), cw)
            }
            var waited = 0
            while !videoInput.isReadyForMoreMediaData, waited < 1000 {
                try await Task.sleep(nanoseconds: 1_000_000)
                waited += 1
            }
            guard videoInput.isReadyForMoreMediaData else {
                throw ConverterError.encodeFailed("video input never became ready")
            }
            guard adaptor.append(px, withPresentationTime: pts) else {
                throw ConverterError.encodeFailed("video append failed: \(writer.error?.localizedDescription ?? "unknown error")")
            }
            framesWritten += 1
        }
        guard framesWritten > 0 else {
            throw ConverterError.decodeFailed(vp8FallbackMessage(
                name: name, probeInfo: probeInfo,
                detail: "video track produced no frames"))
        }

        // --- Audio: normalize the Vorbis PCM to 44.1 kHz stereo
        // (the same PcmNormalizer the audio path uses) and append
        // it in 1-second sample buffers. Audio failure mid-stream
        // never fails the video: it is logged and the video stands
        // alone.
        if let audio, let audioInput, let audioFormatDesc {
            do {
                try await appendWebmAudio(
                    audio: audio, rate: Int(audioRate), channels: Int(audioChannels),
                    pendingAudio: pendingAudio, pendingAudioFrames: pendingAudioFrames,
                    firstAudioPtsNs: firstAudioPtsNs, basePtsNs: basePtsNs ?? 0,
                    writer: writer, input: audioInput, formatDesc: audioFormatDesc)
            } catch {
                DebugLog.log("media convert: \(name) audio mux failed (\(error.localizedDescription)) — video kept, audio dropped")
            }
        }

        videoInput.markAsFinished()
        audioInput?.markAsFinished()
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
            throw ConverterError.encodeFailed("transcode produced an empty file")
        }
        DebugLog.log("media converted \(name) → \(destination.lastPathComponent) (\(GameLibrary.formattedSize(UInt64(size)))) (\(framesWritten) frames\(audioInput == nil ? ", video-only" : ", with audio"))")
    }

    /// Append a WebM Vorbis audio track to the writer: normalize
    /// the native-rate PCM to 44.1 kHz stereo and append it in
    /// 1-second sample buffers, starting at the track's first
    /// packet timestamp (rebased to the video time base). The
    /// peeked first chunk is fed first, then the rest is streamed
    /// from the C handle. Throws a ConverterError on failure; the
    /// caller logs it and keeps the video.
    private static func appendWebmAudio(
        audio: OpaquePointer, rate: Int, channels: Int,
        pendingAudio: [Int16], pendingAudioFrames: Int,
        firstAudioPtsNs: Int64, basePtsNs: Int64,
        writer: AVAssetWriter, input: AVAssetWriterInput, formatDesc: CMFormatDescription
    ) async throws {
        var normalizer = PcmNormalizer(inRate: rate, inChannels: channels)
        // Normalized frames waiting to be appended (interleaved
        // 44.1 kHz stereo). Drained in 1-second buffers so memory
        // stays bounded on long movies.
        var pendingNorm: [Int16] = []
        var audioPtsFrames: Int64 = 0
        let audioStartPts = CMTime(value: max(0, firstAudioPtsNs - basePtsNs), timescale: 1_000_000_000)
        func audioPts() -> CMTime {
            CMTimeAdd(audioStartPts, CMTime(value: audioPtsFrames, timescale: 44_100))
        }
        var firstChunk: (samples: [Int16], frames: Int)? =
            pendingAudioFrames > 0 ? (pendingAudio, pendingAudioFrames) : nil
        var streamEnded = false
        while true {
            while pendingNorm.count >= 44_100 * 2 {
                let slice = Array(pendingNorm[0..<(44_100 * 2)])
                try await appendSamples(slice, frames: 44_100, pts: audioPts(), writer: writer, input: input, formatDesc: formatDesc)
                pendingNorm.removeFirst(44_100 * 2)
                audioPtsFrames += 44_100
            }
            if streamEnded { break }
            let chunk: (samples: [Int16], frames: Int)?
            if let first = firstChunk {
                chunk = first
                firstChunk = nil
            } else {
                var buf = [Int16](repeating: 0, count: 4096 * max(1, channels))
                var pts: Int64 = 0
                let n = iosrpgm_webm_audio_read(audio, &buf, 4096, &pts)
                if n < 0 {
                    throw ConverterError.decodeFailed("Vorbis decode error in WebM audio track")
                } else if n == 0 {
                    streamEnded = true
                    chunk = nil
                } else {
                    chunk = (Array(buf[0..<(Int(n) * channels)]), Int(n))
                }
            }
            if let chunk {
                normalizer.feed(
                    chunk.samples[0..<(chunk.frames * channels)],
                    frames: chunk.frames, isLast: false, into: &pendingNorm)
            } else if streamEnded {
                normalizer.feed([], frames: 0, isLast: true, into: &pendingNorm)
            }
        }
        if !pendingNorm.isEmpty {
            let frames = pendingNorm.count / 2
            try await appendSamples(pendingNorm, frames: frames, pts: audioPts(), writer: writer, input: input, formatDesc: formatDesc)
            audioPtsFrames += Int64(frames)
            pendingNorm.removeAll()
        }
    }

    // MARK: - Header probing + inventory (from build 25, moved here)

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


    /// Base names (no extension) of .webm movies under
    /// gameRoot/movies/ that have a converted .mp4 sibling next
    /// to them. The player injects this as
    /// `window.__iosrpgmMp4Movies` so the video hook can rewrite
    /// a .webm request to its .mp4 before it goes out (build 33).
    /// A .webm with no sibling is absent from the list, so the
    /// rewrite never turns a request into a 404.
    static func mp4SiblingBaseNames(gameRoot: URL) -> [String] {
        let moviesDir = gameRoot.appendingPathComponent("movies")
        let fm = FileManager.default
        return collectVideoFiles(in: moviesDir)
            .filter { $0.pathExtension.lowercased() == "webm" }
            .filter { fm.fileExists(atPath: $0.deletingPathExtension().appendingPathExtension("mp4").path) }
            .map { $0.deletingPathExtension().lastPathComponent }
            .sorted()
    }

    /// One line per movie file under gameRoot/movies/ (recursive,
    /// sorted, capped at 20) plus a summary line — the same shape
    /// as the audio inventory, so the next log says what the
    /// movies actually are instead of making anyone guess from
    /// the extension. Each .webm line also says whether its .mp4
    /// sibling exists (build 33): the title video not playing is
    /// only a conversion problem when the sibling is missing —
    /// when it exists, the failure is in playback (see
    /// GameVideoPlayback.swift), and the Convert-media result
    /// must not blame the PC ffmpeg step.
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
            var line = "movies inventory \(url.lastPathComponent) (\(GameLibrary.formattedSize(size))): \(probe(url: url).description)"
            if url.pathExtension.lowercased() == "webm" {
                let mp4URL = url.deletingPathExtension().appendingPathExtension("mp4")
                if let mp4Size = (try? FileManager.default.attributesOfItem(atPath: mp4URL.path)[.size] as? NSNumber)?.uint64Value {
                    line += " | .mp4 sibling EXISTS (\(GameLibrary.formattedSize(mp4Size)))"
                } else {
                    line += " | .mp4 sibling MISSING — no converted copy; the game will request the .webm and WebKit cannot play VP8/VP9"
                }
            }
            lines.append(line)
        }
        if files.count > 20 {
            lines.append("movies inventory: …and \(files.count - 20) more")
        }
        return lines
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

}

// MARK: - Progress + failure reporting (shared across lanes)

/// The one place lanes report completions and failures, so the
/// counts, the log lines, and the progress UI can never drift.
/// An actor because 4 lanes report concurrently.
private actor ConversionReporter {
    private let total: Int
    private let startedAt: ContinuousClock.Instant
    private let progress: MediaConverter.ImportProgress
    private var done = 0
    private var decodeFailures = 0
    private var encodeFailures = 0
    private var readFailures = 0
    private var failuresLogged = 0
    // Build 97 — heartbeat state: a crash mid-conversion
    // used to leave the log silent about how far it got
    // (the 2026-12-10 01:25:37 crash, build 95).
    private var lastHeartbeatAt: ContinuousClock.Instant
    private var lastHeartbeatDone = 0

    init(total: Int, progress: @escaping MediaConverter.ImportProgress) {
        self.total = total
        // `lastHeartbeatAt` reads the same instant as
        // `startedAt` — via a local, not `self.startedAt`,
        // which the compiler rejects here (not all stored
        // properties are initialized yet at that point).
        let now = ContinuousClock.now
        self.startedAt = now
        self.progress = progress
        self.lastHeartbeatAt = now
    }

    /// A file finished (converted or skipped — both count toward
    /// done). Reports live progress with rate + ETA once enough
    /// files have finished to estimate it.
    func fileDone(name: String, skipped: Bool) {
        done += 1
        progress("Converting media", name, done, total, detail())
        maybeHeartbeat()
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
            DebugLog.log("media convert failed \(name) (audio, \(size) bytes, step: \(step), \(info)): \(error.localizedDescription)")
            if step != "decode" { failuresLogged += 1 }
        } else if totalFailures % 50 == 0 {
            DebugLog.log("media convert: \(totalFailures) audio failures so far — decode: \(decodeFailures), encode: \(encodeFailures), read: \(readFailures)")
        }
        progress("Converting media", name, done, total, detail())
        maybeHeartbeat()
    }

    /// Heartbeat so a crash mid-conversion leaves a trail of
    /// how far it got: every 10 files completed, or every 5 s,
    /// whichever comes first. The video phase has not started
    /// yet during the audio phase, so video=0 here; the video
    /// loop logs its own heartbeat with the audio count filled
    /// in (build 97).
    private func maybeHeartbeat() {
        let now = ContinuousClock.now
        let sinceLast = lastHeartbeatAt.duration(to: now) / .seconds(1)
        guard done - lastHeartbeatDone >= 10 || sinceLast >= 5 else { return }
        let elapsed = startedAt.duration(to: now) / .seconds(1)
        DebugLog.log("media convert: \(done)/\(total) audio=\(done) video=0 elapsed=\(MediaConverter.formatDuration(elapsed))")
        lastHeartbeatDone = done
        lastHeartbeatAt = now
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
        return String(format: "%.1f files/s · ~%@ left", rate, MediaConverter.formatDuration(eta))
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
            throw MediaConverter.ConverterError.decodeFailed("vorbis decode error")
        }
        return n
    }
}
