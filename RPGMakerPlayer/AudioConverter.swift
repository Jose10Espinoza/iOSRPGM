import AVFoundation
import Foundation
import WebKit

/// Converts a game's .ogg audio to .m4a at import time (build 16).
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
/// The decode reuses the vendored WASM decoder
/// (@wasm-audio-decoders/ogg-vorbis 0.1.19, the same one GameAudio
/// uses) inside a hidden WKWebView, because the decoder only runs
/// in JS. The encode is plain AVFoundation (WAV -> AAC), done off
/// the main thread.
///
/// Nothing here ever fails an import: one bad file is logged and
/// skipped, and convertGameAudio returns only the names that
/// failed.
enum AudioConverter {
    typealias ImportProgress = (_ phase: String, _ file: String, _ done: Int, _ total: Int) -> Void

    enum ConverterError: Error {
        case decoderMissing
        case decodeFailed(String)
        case encodeFailed(String)
    }

    // MARK: - Whole-game conversion

    /// Convert every .ogg under gameRoot/audio (recursive: bgm,
    /// bgs, me, se, any subfolder) to a sibling .m4a of the same
    /// base name, next to the original. A file whose sibling .m4a
    /// already exists is skipped. The original .ogg is never
    /// deleted. Calls `progress` once per file ("Converting audio",
    /// file name only, done/total counting). Returns the file names
    /// that failed to convert; never throws.
    static func convertGameAudio(gameRoot: URL, progress: @escaping ImportProgress) async -> [String] {
        let fm = FileManager.default
        let oggFiles = collectOggFiles(in: gameRoot.appendingPathComponent("audio"))
        let total = oggFiles.count
        var failed: [String] = []
        for (index, oggURL) in oggFiles.enumerated() {
            progress("Converting audio", oggURL.lastPathComponent, index + 1, total)
            let m4aURL = oggURL.deletingPathExtension().appendingPathExtension("m4a")
            guard !fm.fileExists(atPath: m4aURL.path) else { continue }
            do {
                let oggData = try Data(contentsOf: oggURL)
                let wav = try await decodeOggToWAV(oggData)
                try await encodeWAVToAAC(wavData: wav, destination: m4aURL)
            } catch {
                DebugLog.log("audio convert failed \(oggURL.lastPathComponent): \(error.localizedDescription)")
                // A failed encode must not leave a partial .m4a
                // behind — the server would serve it as if it were
                // a good conversion.
                try? fm.removeItem(at: m4aURL)
                failed.append(oggURL.lastPathComponent)
            }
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

    // MARK: - Ogg -> WAV (vendored WASM decoder in a hidden web view)

    /// Decode one .ogg file to 16-bit PCM WAV bytes, using the
    /// vendored @wasm-audio-decoders/ogg-vorbis decoder (the same
    /// decoder GameAudio uses at runtime). Throws when the decoder
    /// resource is missing from the bundle or the decode fails.
    static func decodeOggToWAV(_ ogg: Data) async throws -> Data {
        guard let script = GameAudio.decoderScript else {
            throw ConverterError.decoderMissing
        }
        return try await decodeWithWebView(oggBase64: ogg.base64EncodedString(), decoderScript: script)
    }

    /// Everything WebKit touches runs on the main actor: the hidden
    /// web view must be created on the main thread, and its delegate
    /// callbacks arrive there.
    @MainActor
    private static var decoderHost: OggDecoderHost?

    @MainActor
    private static func decodeWithWebView(oggBase64: String, decoderScript: String) async throws -> Data {
        if decoderHost == nil { decoderHost = OggDecoderHost() }
        guard let host = decoderHost else { throw ConverterError.decodeFailed("no decoder web view") }
        await host.ensureLoaded()
        try await host.ensureDecoder(script: decoderScript)
        let result = try await host.evaluate(decodeScript(oggBase64: oggBase64))
        guard let b64 = result as? String,
              let wav = Data(base64Encoded: b64),
              wav.count >= 44 else {
            throw ConverterError.decodeFailed("decoder returned no WAV data")
        }
        return wav
    }

    /// JS that decodes one ogg (passed in as base64) with the
    /// vendored decoder and returns a 16-bit PCM WAV as base64.
    /// evaluateJavaScript awaits the returned promise, so the async
    /// IIFE resolves to the base64 string. The WAV is built by hand
    /// (44-byte header + interleaved int16 PCM) and base64'd in
    /// chunks — never one giant String.fromCharCode.apply call,
    /// which would blow the stack on a long track. The chunk size
    /// MUST stay a multiple of 3 (0x7FFE): btoa pads a chunk whose
    /// length is not a multiple of 3 with '=', and a '=' in the
    /// middle of the concatenated string makes the whole thing
    /// undecodable (decoders stop at the first padding).
    private static func decodeScript(oggBase64: String) -> String {
        """
        (async function () {
          var decoder = new (window['ogg-vorbis-decoder'].OggVorbisDecoder)();
          await decoder.ready;
          var bin = atob('\(oggBase64)');
          var bytes = new Uint8Array(bin.length);
          for (var i = 0; i < bin.length; i++) { bytes[i] = bin.charCodeAt(i); }
          var out = await decoder.decodeFile(bytes);
          if (!out || !out.channelData || !out.channelData.length || !out.samplesDecoded) {
            throw new Error('ogg decode returned no audio');
          }
          var channels = out.channelData.length;
          var sampleRate = out.sampleRate;
          var samples = out.samplesDecoded;
          var blockAlign = channels * 2;
          var dataSize = samples * blockAlign;
          var buffer = new ArrayBuffer(44 + dataSize);
          var view = new DataView(buffer);
          function wstr(off, s) { for (var i = 0; i < s.length; i++) { view.setUint8(off + i, s.charCodeAt(i)); } }
          wstr(0, 'RIFF');
          view.setUint32(4, 36 + dataSize, true);
          wstr(8, 'WAVE');
          wstr(12, 'fmt ');
          view.setUint32(16, 16, true);
          view.setUint16(20, 1, true);
          view.setUint16(22, channels, true);
          view.setUint32(24, sampleRate, true);
          view.setUint32(28, sampleRate * blockAlign, true);
          view.setUint16(32, blockAlign, true);
          view.setUint16(34, 16, true);
          wstr(36, 'data');
          view.setUint32(40, dataSize, true);
          var off = 44;
          for (var s = 0; s < samples; s++) {
            for (var c = 0; c < channels; c++) {
              var v = out.channelData[c][s];
              if (v > 1) v = 1; else if (v < -1) v = -1;
              view.setInt16(off, v < 0 ? v * 0x8000 : v * 0x7FFF, true);
              off += 2;
            }
          }
          var wavBytes = new Uint8Array(buffer);
          var b64 = '';
          var CHUNK = 0x7FFE;
          for (var i = 0; i < wavBytes.length; i += CHUNK) {
            b64 += btoa(String.fromCharCode.apply(null, wavBytes.subarray(i, i + CHUNK)));
          }
          return b64;
        })()
        """
    }

    // MARK: - WAV -> AAC (.m4a)

    /// Encode 16-bit PCM WAV bytes to AAC in `destination` (.m4a),
    /// off the main thread so a long import never stalls the UI.
    /// Throws on any encode failure; the caller deletes any
    /// partial output.
    private static func encodeWAVToAAC(wavData: Data, destination: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + ".wav")
            try wavData.write(to: tmp)
            defer { try? FileManager.default.removeItem(at: tmp) }

            let input = try AVAudioFile(forReading: tmp)
            let inFormat = input.processingFormat
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: inFormat.sampleRate,
                AVNumberOfChannelsKey: inFormat.channelCount,
                AVEncoderBitRateKey: 128_000,
            ]
            let output = try AVAudioFile(forWriting: destination, settings: settings)
            guard let converter = AVAudioConverter(from: inFormat, to: output.processingFormat) else {
                throw ConverterError.encodeFailed("could not create AAC converter")
            }
            let outRate = output.processingFormat.sampleRate
            let inRate = inFormat.sampleRate
            let frameCapacity: AVAudioFrameCount = 4096
            while input.framePosition < input.length {
                guard let inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: frameCapacity) else {
                    throw ConverterError.encodeFailed("could not allocate input buffer")
                }
                try input.read(into: inBuffer)
                guard inBuffer.frameLength > 0 else { break }
                // The last chunk: tell the converter the stream
                // ends here, so it flushes its trailing frames
                // instead of dropping the tail of the track.
                let isLastInput = input.framePosition >= input.length
                // Output capacity: same frame count scaled by the
                // rate ratio, plus headroom for the encoder's
                // internal buffering (AAC frames are 1024 samples).
                let outCapacity = AVAudioFrameCount(
                    ceil(Double(inBuffer.frameLength) * outRate / inRate)
                ) + 2048
                var supplied = false
                var status: AVAudioConverterOutputStatus = .endOfStream
                repeat {
                    guard let outBuffer = AVAudioPCMBuffer(
                        pcmFormat: output.processingFormat, frameCapacity: outCapacity
                    ) else {
                        throw ConverterError.encodeFailed("could not allocate output buffer")
                    }
                    var error: NSError?
                    status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
                        if supplied {
                            outStatus.pointee = isLastInput ? .endOfStream : .noDataNow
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
                    // .haveData means the converter has more output
                    // from this input — call again. .inputRanDry /
                    // .endOfStream mean this input buffer is done.
                } while status == .haveData
            }
        }.value
    }
}

// MARK: - Hidden decoder web view

/// A WKWebView that exists only to run the vendored WASM ogg
/// decoder. Created on the main thread, kept alive by the
/// converter for the whole import so the decoder is loaded once,
/// not once per file. Loads a blank page first and waits for
/// didFinish before any JS runs.
@MainActor
private final class OggDecoderHost: NSObject, WKNavigationDelegate {
    private let webView: WKWebView
    private var loaded = false
    private var loading = false
    private var loadWaiters: [CheckedContinuation<Void, Never>] = []
    private var decoderInjected = false

    override init() {
        webView = WKWebView(frame: .zero)
        super.init()
        webView.navigationDelegate = self
    }

    /// Wait until the blank page has finished loading. Safe to
    /// call from several tasks at once — they all wait on the one
    /// load.
    func ensureLoaded() async {
        if loaded { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            loadWaiters.append(continuation)
            if !loading {
                loading = true
                webView.loadHTMLString(
                    "<!doctype html><html><head><meta charset=\"utf-8\"></head><body></body></html>",
                    baseURL: nil)
            }
        }
    }

    /// Evaluate the vendored decoder source once, so
    /// window['ogg-vorbis-decoder'] exists for every decode.
    func ensureDecoder(script: String) async throws {
        if decoderInjected { return }
        _ = try await webView.evaluateJavaScript(script)
        decoderInjected = true
    }

    func evaluate(_ javaScript: String) async throws -> Any {
        try await webView.evaluateJavaScript(javaScript) as Any
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        loading = false
        let waiters = loadWaiters
        loadWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// A failed blank-page load must not hang an import forever:
    /// release the waiters so the decode throws and the file is
    /// logged as failed instead. (The blank page has no network
    /// dependency, so this should never fire — it is a safety net.)
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failLoad()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failLoad()
    }

    private func failLoad() {
        loaded = true
        loading = false
        let waiters = loadWaiters
        loadWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}
