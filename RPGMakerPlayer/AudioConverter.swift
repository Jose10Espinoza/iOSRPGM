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
/// Build 17: the decode result NO LONGER comes back through
/// evaluateJavaScript. In build 16 the decode IIFE returned its
/// base64 WAV as the evaluated script's result, and 1963 of 2181
/// files failed with "JavaScript execution returned a result of an
/// unsupported type" (WKError.javaScriptResultTypeIsUnsupported) —
/// evaluateJavaScript only bridges NSString/NSNumber/NSArray/
/// NSDictionary/NSNull, and something in that return path
/// (promise resolution of a large string) did not survive it.
/// Now the JS posts the WAV back through a WKScriptMessageHandler
/// (`oggDecode`), which accepts plain strings, and every
/// evaluateJavaScript call in this file is forced to complete with
/// a plain string literal, so there is no bridged return value at
/// all. The WAV is streamed in ~1 MB chunks so no single message
/// is huge. Each decode also frees its decoder instance
/// (decoder.free()), so WASM memory does not grow across 2000
/// files, and a 120s per-file timeout keeps one stuck decode from
/// stalling the whole conversion.
///
/// Nothing here ever fails an import: one bad file is logged and
/// skipped, and convertGameAudio returns only the names that
/// failed.
enum AudioConverter {
    typealias ImportProgress = (_ phase: String, _ file: String, _ done: Int, _ total: Int) -> Void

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

    // MARK: - Whole-game conversion

    /// Convert every .ogg under gameRoot/audio (recursive: bgm,
    /// bgs, me, se, any subfolder) to a sibling .m4a of the same
    /// base name, next to the original. A file whose sibling .m4a
    /// already exists is skipped. The original .ogg is never
    /// deleted. Calls `progress` once per file ("Converting audio",
    /// file name only, done/total counting). Returns the file names
    /// that failed to convert; never throws.
    ///
    /// Logging (build 17): each failure records the file, its size
    /// in bytes, WHICH step failed (read / decode / encode) and the
    /// actual error. The first 20 failures are logged in full, then
    /// a running count with a breakdown every 50 failures, then a
    /// final summary line with the breakdown.
    static func convertGameAudio(gameRoot: URL, progress: @escaping ImportProgress) async -> [String] {
        let fm = FileManager.default
        let oggFiles = collectOggFiles(in: gameRoot.appendingPathComponent("audio"))
        let total = oggFiles.count
        var failed: [String] = []
        var skipped = 0
        var decodeFailures = 0, encodeFailures = 0, readFailures = 0
        var failuresLogged = 0
        for (index, oggURL) in oggFiles.enumerated() {
            progress("Converting audio", oggURL.lastPathComponent, index + 1, total)
            let m4aURL = oggURL.deletingPathExtension().appendingPathExtension("m4a")
            guard !fm.fileExists(atPath: m4aURL.path) else { skipped += 1; continue }
            let size = (try? fm.attributesOfItem(atPath: oggURL.path)[.size] as? NSNumber)?.intValue ?? -1
            // `step` is set BEFORE each throwing call, so the catch
            // knows exactly which stage failed.
            var step = "read"
            do {
                let oggData = try Data(contentsOf: oggURL)
                step = "decode"
                let wav = try await decodeOggToWAV(oggData)
                step = "encode"
                try await encodeWAVToAAC(wavData: wav, destination: m4aURL)
            } catch {
                switch step {
                case "decode": decodeFailures += 1
                case "encode": encodeFailures += 1
                default: readFailures += 1
                }
                let totalFailures = failed.count + 1
                if failuresLogged < 20 {
                    DebugLog.log("audio convert failed \(oggURL.lastPathComponent) (\(size) bytes, step: \(step)): \(error.localizedDescription)")
                    failuresLogged += 1
                } else if totalFailures % 50 == 0 {
                    DebugLog.log("audio convert: \(totalFailures) failures so far — decode: \(decodeFailures), encode: \(encodeFailures), read: \(readFailures)")
                }
                // A failed encode must not leave a partial .m4a
                // behind — the server would serve it as if it were
                // a good conversion.
                try? fm.removeItem(at: m4aURL)
                failed.append(oggURL.lastPathComponent)
            }
        }
        let converted = total - skipped - failed.count
        DebugLog.log("audio conversion: \(converted) converted, \(failed.count) failed — decode failures: \(decodeFailures), encode failures: \(encodeFailures), read failures: \(readFailures)")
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
        return try await host.decode(oggBase64: oggBase64)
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
///
/// Build 17: the decoded WAV comes back through the `oggDecode`
/// WKScriptMessageHandler, NOT through evaluateJavaScript's return
/// value — see the AudioConverter header comment for why. Every
/// evaluateJavaScript call here is forced to complete with a plain
/// string literal, so no bridged return value is ever involved.
@MainActor
private final class OggDecoderHost: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private let webView: WKWebView
    private var loaded = false
    private var loading = false
    private var loadWaiters: [CheckedContinuation<Void, Never>] = []
    private var decoderInjected = false

    /// One decode at a time — the converter is sequential, and a
    /// second decode while one is pending is a bug, not a queue.
    private var pending: CheckedContinuation<Data, Error>?
    private var pendingChunks: [Int: String] = [:]
    private var pendingExpected = 0
    private var pendingTimeout: Task<Void, Never>?

    override init() {
        webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        super.init()
        webView.navigationDelegate = self
        webView.configuration.userContentController.add(self, name: "oggDecode")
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

    /// Evaluate the vendored decoder source once, then define the
    /// decode function, so window['ogg-vorbis-decoder'] and
    /// window.__iosrpgmDecodeOgg exist for every decode. Each
    /// evaluation ends with a string literal statement, forcing a
    /// plain-string completion value (see the header comment).
    /// A failure leaves decoderInjected false, so the next file
    /// retries the injection instead of failing the whole run.
    func ensureDecoder(script: String) async throws {
        if decoderInjected { return }
        _ = try await webView.evaluateJavaScript(script + "\n; 'decoder-loaded';")
        _ = try await webView.evaluateJavaScript(Self.decodeFunctionScript + "\n; 'decode-function-ready';")
        decoderInjected = true
    }

    /// Decode one ogg (base64) to WAV bytes. Kicks off the JS
    /// decode function — which posts its result back through the
    /// `oggDecode` message handler — and waits for it. The
    /// evaluated script's last statement is a string literal, so
    /// evaluateJavaScript returns immediately with 'decode-started'
    /// and never awaits (or bridges) the decode promise. A decode
    /// that produces no message within 120s fails with a timeout
    /// instead of stalling the conversion forever.
    func decode(oggBase64: String) async throws -> Data {
        guard pending == nil else {
            throw AudioConverter.ConverterError.decodeFailed("another decode is already in progress")
        }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            pending = continuation
            pendingChunks = [:]
            pendingExpected = 0
            pendingTimeout = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 120_000_000_000)
                await self?.failPending(with: AudioConverter.ConverterError.decodeFailed("decode timed out after 120s"))
            }
            Task { [weak self] in
                guard let self else { return }
                do {
                    _ = try await self.webView.evaluateJavaScript(
                        "window.__iosrpgmDecodeOgg('\(oggBase64)'); 'decode-started';")
                } catch {
                    self.failPending(with: error)
                }
            }
        }
    }

    // MARK: - Message handler (decode results arrive here)

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "oggDecode",
              let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }
        switch type {
        case "chunk":
            guard let index = body["index"] as? Int,
                  let total = body["total"] as? Int,
                  let data = body["data"] as? String else { return }
            pendingChunks[index] = data
            pendingExpected = total
        case "done":
            finishPending()
        case "error":
            failPending(with: AudioConverter.ConverterError.decodeFailed(
                body["message"] as? String ?? "decode failed"))
        default:
            break
        }
    }

    /// All chunks arrived: reassemble the base64 WAV in index
    /// order and resume the waiting decode. A missing chunk means
    /// the WAV would be corrupt, so that fails instead of
    /// returning bad bytes.
    private func finishPending() {
        guard let continuation = pending else { return }
        pendingTimeout?.cancel()
        pendingTimeout = nil
        let chunks = pendingChunks
        let expected = pendingExpected
        pending = nil
        pendingChunks = [:]
        pendingExpected = 0
        guard expected > 0,
              chunks.count == expected,
              (0..<expected).allSatisfy({ chunks[$0] != nil }) else {
            continuation.resume(throwing: AudioConverter.ConverterError.decodeFailed(
                "decoder returned incomplete WAV data (\(chunks.count) of \(expected) chunks)"))
            return
        }
        let b64 = (0..<expected).compactMap { chunks[$0] }.joined()
        guard let wav = Data(base64Encoded: b64), wav.count >= 44 else {
            continuation.resume(throwing: AudioConverter.ConverterError.decodeFailed("decoder returned no WAV data"))
            return
        }
        continuation.resume(returning: wav)
    }

    private func failPending(with error: Error) {
        guard let continuation = pending else { return }
        pendingTimeout?.cancel()
        pendingTimeout = nil
        pending = nil
        pendingChunks = [:]
        pendingExpected = 0
        continuation.resume(throwing: error)
    }

    // MARK: - Navigation delegate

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

    // MARK: - Decode function (injected once, called per file)

    /// Defines window.__iosrpgmDecodeOgg(oggBase64): decodes one
    /// ogg with the vendored WASM decoder, builds a 16-bit PCM WAV
    /// by hand (44-byte header + interleaved int16 PCM), base64s
    /// it in chunks — never one giant String.fromCharCode.apply
    /// call, which would blow the stack on a long track — and
    /// streams it back to Swift through the `oggDecode` message
    /// handler in ~1 MB messages. The btoa input chunks MUST stay
    /// a multiple of 3 bytes (0x7FFE): btoa pads a chunk whose
    /// length is not a multiple of 3 with '=', and a '=' in the
    /// middle of the reassembled string makes the whole thing
    /// undecodable. Message splits happen on 4-char boundaries, so
    /// plain concatenation in Swift reassembles the exact string.
    /// Errors are posted as {type:'error'} instead of throwing
    /// into evaluateJavaScript. The decoder instance is freed
    /// after every file so WASM memory does not grow across a
    /// 2000-file conversion.
    private static let decodeFunctionScript = """
    window.__iosrpgmDecodeOgg = async function (oggB64) {
      function post(msg) { try { window.webkit.messageHandlers.oggDecode.postMessage(msg); } catch (e) {} }
      var decoder = null;
      try {
        decoder = new (window['ogg-vorbis-decoder'].OggVorbisDecoder)();
        await decoder.ready;
        var bin = atob(oggB64);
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
        var totalB64 = 4 * Math.ceil(wavBytes.length / 3);
        var MSG = 1024 * 1024;
        var total = Math.max(1, Math.ceil(totalB64 / MSG));
        var piece = '';
        var index = 0;
        var CHUNK = 0x7FFE;
        for (var i = 0; i < wavBytes.length; i += CHUNK) {
          piece += btoa(String.fromCharCode.apply(null, wavBytes.subarray(i, i + CHUNK)));
          while (piece.length >= MSG) {
            post({type: 'chunk', index: index, total: total, data: piece.substring(0, MSG)});
            piece = piece.substring(MSG);
            index++;
          }
        }
        if (piece.length > 0 || index === 0) {
          post({type: 'chunk', index: index, total: total, data: piece});
          index++;
        }
        post({type: 'done', total: total});
      } catch (e) {
        post({type: 'error', message: (e && e.message) ? e.message : String(e)});
      } finally {
        try { if (decoder && decoder.free) { await decoder.free(); } } catch (e) {}
      }
    };
    """
}
