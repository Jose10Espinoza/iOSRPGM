import Foundation

/// Ogg Vorbis audio on iOS, via a WASM decoder.
///
/// The problem: RPG Maker MV/MZ games ship .ogg audio only, and
/// WebKit on iOS cannot decode Vorbis, so the engine asks for .m4a
/// (which does not exist) and every track is silent. The fix is a
/// proven WASM decoder — @wasm-audio-decoders/ogg-vorbis 0.1.19
/// (eshaz/wasm-audio-decoders, MIT, vendored at
/// OggVorbis/ogg-vorbis-decoder.min.js, 102 KB, self-contained: the
/// WASM is embedded in the file, no network fetch, no Web Worker) —
/// plus a small shim (below) that makes the engine request .ogg and
/// decodes it to PCM in decodeAudioData.
///
/// Verified on the VM (not just compiled): the vendored file was
/// loaded in a browser-like JS sandbox and decoded a real
/// ffmpeg-encoded Vorbis file (44,100 samples, 44.1 kHz, 2ch,
/// correct sine PCM, no errors, reusable for a second decode), and
/// the shim was tested end-to-end in the same harness — canPlayType
/// returns 'probably' for ogg and is unchanged for mp4/webm, an ogg
/// buffer decodes through the patched decodeAudioData, a non-ogg
/// buffer takes the native path, and with the decoder absent the
/// shim does nothing at all. What is NOT verified until Jose hears
/// it on his phone is playback inside WKWebView — the shim is
/// defensive (see below), but the final proof is his ears.
///
/// Safety: the shim only activates when the decoder class actually
/// loaded; if the bundle resource is missing, or a decode fails, the
/// game continues exactly as before (silently). A failed decode
/// never throws into the game, and the shim never touches non-ogg
/// audio. The existing .m4a path is untouched — a game that ships
/// real .m4a files plays them natively, as today.
enum GameAudio {
    /// The vendored decoder source, loaded from the app bundle at
    /// runtime (never embedded in Swift source — it is 102 KB).
    /// Nil when the resource is missing from the bundle, in which
    /// case the shim below safely no-ops.
    static var decoderScript: String? {
        let bundle = Bundle.main
        let url = bundle.url(forResource: "ogg-vorbis-decoder.min", withExtension: "js")
            ?? bundle.url(forResource: "ogg-vorbis-decoder.min", withExtension: "js", subdirectory: "OggVorbis")
        guard let url, let source = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return source
    }

    /// The shim. Injected at document start AFTER the decoder
    /// script and BEFORE the input bridge. See the comment block
    /// at the top of the script for what each patch does.
    static let shimScript = """
    (function () {
      function oggLog(msg) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: 'ogg', message: msg, source: '', line: 0
          });
        } catch (e) {}
      }

      var DecoderClass = null;
      try {
        DecoderClass = window['ogg-vorbis-decoder'] &&
          window['ogg-vorbis-decoder'].OggVorbisDecoder;
      } catch (e) {}
      if (!DecoderClass) { return; }

      try {
        var origCanPlay = HTMLAudioElement.prototype.canPlayType;
        HTMLAudioElement.prototype.canPlayType = function (type) {
          if (type && /ogg|vorbis/i.test(type)) return 'probably';
          try { return origCanPlay.call(this, type); } catch (e) { return ''; }
        };
      } catch (e) {}

      var decoder = null;
      var decoderReady = null;
      var queue = Promise.resolve();
      var loggedFirstDecode = false;
      var loggedDecodeFail = false;

      function getDecoder() {
        if (!decoder) {
          decoder = new DecoderClass();
          decoderReady = decoder.ready;
        }
        return decoderReady;
      }

      function isOgg(buf) {
        try {
          var b = new Uint8Array(buf);
          return b.length > 3 && b[0] === 0x4F && b[1] === 0x67 &&
            b[2] === 0x67 && b[3] === 0x53;
        } catch (e) { return false; }
      }

      try {
        var AC = window.AudioContext || window.webkitAudioContext;
        if (AC && AC.prototype && AC.prototype.decodeAudioData) {
          var origDecode = AC.prototype.decodeAudioData;
          AC.prototype.decodeAudioData = function (arrayBuffer, successCallback, errorCallback) {
            var ctx = this;
            function done(buf, err) {
              if (buf && successCallback) { try { successCallback(buf); } catch (e) {} }
              if (err && errorCallback) { try { errorCallback(err); } catch (e) {} }
            }
            if (!isOgg(arrayBuffer)) {
              try {
                var p = origDecode.call(ctx, arrayBuffer, successCallback, errorCallback);
                if (p && typeof p.then === 'function') return p;
                return Promise.resolve(null);
              } catch (e) {
                done(null, e);
                return Promise.reject(e);
              }
            }
            var task = queue.then(function () { return getDecoder(); })
              .then(function () { return decoder.decodeFile(new Uint8Array(arrayBuffer)); })
              .then(function (out) {
                if (!out || !out.channelData || !out.channelData.length || !out.samplesDecoded) {
                  throw new Error('ogg decode returned no audio');
                }
                var buf = ctx.createBuffer(out.channelData.length, out.samplesDecoded, out.sampleRate);
                for (var c = 0; c < out.channelData.length; c++) {
                  buf.getChannelData(c).set(out.channelData[c].subarray(0, out.samplesDecoded));
                }
                if (!loggedFirstDecode) {
                  loggedFirstDecode = true;
                  oggLog('ogg audio decoded OK (' + out.sampleRate + ' Hz, ' +
                    out.channelData.length + 'ch) — sound should be working');
                }
                done(buf, null);
                return buf;
              })
              .catch(function (e) {
                if (!loggedDecodeFail) {
                  loggedDecodeFail = true;
                  oggLog('ogg decode failed: ' + (e && e.message ? e.message : e));
                }
                done(null, e);
                throw e;
              });
            queue = task.catch(function () {});
            return task;
          };
        }
      } catch (e) {}

      oggLog('ogg audio shim installed');
    })();
    """
}
