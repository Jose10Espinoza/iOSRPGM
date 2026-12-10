/// Build 91 — decrypt tolerance + TRP_CORE.remove polyfill.
///
/// Two import-and-play fixes, both in the injected JS shim
/// (installed at document start, polling for the engine objects
/// — see PlayerView):
///
/// (1) Decrypter.decryptArrayBuffer tolerance. MV/MZ's WebAudio
/// requests `.rpgmvo` and calls decryptArrayBuffer whenever
/// `Decrypter.hasEncryptedAudio` is true (set at runtime from
/// System.json's hasEncryptedAudio). The server's 404 fallback
/// serves the PLAIN `.ogg` (or the converted `.m4a` sibling) for
/// a `.rpgmvo` request when the encrypted file is gone, so the
/// engine gets plain bytes and decryptArrayBuffer throws
/// "Header is wrong" — three MV games hit exactly this at boot
/// (audio fails, game otherwise reaches title/map). The wrap
/// checks the first 5 bytes: if they are not "RPGMV" the buffer
/// is returned unchanged (already plain, or never encrypted) and
/// the load decodes normally; only a buffer that starts with
/// the RPGMV header goes through the original decrypt, so
/// genuinely encrypted files still decrypt. The same single
/// function covers the image path too — MV's
/// Decrypter.decryptImg and decryptHTML5Audio both call
/// decryptArrayBuffer (verified in the game's rpg_core.js), so
/// no separate image wrapper is needed. One diagnostic line
/// per session when a plain buffer passes through, so the log
/// proves the shim fired; never throws, never fails the load.
///
/// (2) TRP_CORE.remove polyfill. An MZ game's TRP_MapFilter
/// calls `TRP_CORE.remove(data.target.filters, filter)` in
/// FilterManager.filterClear on scene change, but the loaded
/// TRP_Core is a version without `remove` — the game boots to
/// the map, runs ~30 s, then throws on the first scene change.
/// If TRP_CORE exists and has no `remove` function, define one
/// that removes the element from the array (splice by indexOf,
/// no-op when absent — the semantics TRP_MapFilter expects).
/// An existing `remove` is never overwritten; if TRP_CORE is
/// absent entirely, nothing is defined (that is a different,
/// missing-plugin case — do not invent a whole TRP_CORE).
/// Game files on disk are never touched.
///
/// (3) Build 92 — Bitmap.prototype._onError null-_image guard.
/// MV's `Bitmap.prototype._clearImgInstance` (called by the
/// app's image-cache sweeper when it evicts a Bitmap) ends
/// with `Bitmap._reuseImages.push(this._image); this._image
/// = null;` — it nulls `_image` but only clears the
/// `onerror`/`onload` PROPERTIES, not the
/// `addEventListener('error')` listener. So when a picture's
/// load fails (404) after the sweeper nulled `_image`, the
/// pending error event still fires `_onError`, which does
/// `this._image.removeEventListener(...)` on a null `_image`
/// and throws — every frame, freezing the game (one game hit
/// this x600 in the log). The wrap returns early with
/// `_loadingState = 'error'` when `_image` is null/falsy;
/// with a real `_image` it calls the original unchanged.
/// Never throws; one diagnostic line per session when the
/// guard fires. Same poll, same once-only marker.
///
/// All three parts are guarded no-ops on failure and install only
/// once (the `__iosrpgmWrapped` marker / `trpDone` flag), so a
/// re-run of the script cannot double-wrap. The poll is bounded
/// (100 ms, 300 tries = 30 s) and clears itself; a game that
/// never defines Decrypter or TRP_CORE just never gets the
/// patch, and plays exactly as before.
enum GameDecryptTolerance {
    static let script = """
    (function () {
      function sendKind(kind, msg) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: kind, message: String(msg), source: '', line: 0
          });
        } catch (e) {}
      }

      // The save-sync preload page is a blank document from the
      // same origin: shims belong on the game page only.
      var isPreload = false;
      try {
        var p = (window.location && window.location.pathname) || '';
        isPreload = String(p).indexOf('__iosrpgm_preload') >= 0;
      } catch (e) {}
      if (isPreload) return;

      var decryptDone = false;
      var trpDone = false;
      var bitmapDone = false;
      var loggedPlain = false;
      var loggedTrp = false;
      var loggedBitmap = false;
      var tries = 0;
      var timer = setInterval(function () {
        tries++;
        try {
          // (1) Decrypter.decryptArrayBuffer tolerance. The
          // engine defines Decrypter when rpg_core.js /
          // rmmz_core.js parses, well before the first audio
          // load (title BGM loads after the database, ~1 s in),
          // so the poll lands the wrap in time.
          if (!decryptDone && typeof window.Decrypter !== 'undefined' && window.Decrypter &&
              typeof window.Decrypter.decryptArrayBuffer === 'function') {
            var D = window.Decrypter;
            if (!D.decryptArrayBuffer.__iosrpgmWrapped) {
              var origDecrypt = D.decryptArrayBuffer;
              var wrappedDecrypt = function (arrayBuffer) {
                if (!arrayBuffer) return origDecrypt.call(D, arrayBuffer);
                try {
                  var len = arrayBuffer.byteLength || 0;
                  if (len < 5) return arrayBuffer;
                  var head = new Uint8Array(arrayBuffer, 0, 5);
                  var isRpgmv = head[0] === 0x52 && head[1] === 0x50 && head[2] === 0x47 &&
                    head[3] === 0x4D && head[4] === 0x56;
                  if (!isRpgmv) {
                    if (!loggedPlain) {
                      loggedPlain = true;
                      sendKind('decrypt', 'plain buffer passed through unchanged (no RPGMV header — file was already decrypted or never encrypted)');
                    }
                    return arrayBuffer;
                  }
                } catch (e) {}
                return origDecrypt.call(D, arrayBuffer);
              };
              wrappedDecrypt.__iosrpgmWrapped = true;
              D.decryptArrayBuffer = wrappedDecrypt;
              sendKind('decrypt', 'decryptArrayBuffer tolerance installed (plain buffers pass through, RPGMV-header buffers still decrypt)');
            }
            decryptDone = true;
          }
          // (2) TRP_CORE.remove polyfill. TRP_Core loads with
          // the plugins, after the engine core, so this half of
          // the poll usually lands later than (1).
          if (!trpDone && typeof window.TRP_CORE !== 'undefined' && window.TRP_CORE) {
            if (typeof window.TRP_CORE.remove !== 'function') {
              window.TRP_CORE.remove = function (array, element) {
                try {
                  if (!array || typeof array.indexOf !== 'function') return;
                  var i = array.indexOf(element);
                  if (i >= 0) array.splice(i, 1);
                } catch (e) {}
              };
              if (!loggedTrp) {
                loggedTrp = true;
                sendKind('trp', 'TRP_CORE.remove polyfilled (loaded TRP_Core lacks it — TRP_MapFilter filterClear needs it)');
              }
            }
            trpDone = true;
          }
          // (3) Bitmap.prototype._onError null-_image guard.
          // MV's _clearImgInstance (called by the app's
          // image-cache sweeper when it evicts a Bitmap) ends
          // with `Bitmap._reuseImages.push(this._image);
          // this._image = null;` — it nulls _image but only
          // clears the onerror/onload PROPERTIES, not the
          // addEventListener('error') listener. So when a
          // picture's load fails (404) after the sweeper
          // nulled _image, the pending error event still
          // fires _onError, which does
          // `this._image.removeEventListener(...)` on a null
          // _image and throws — every frame, freezing the
          // game. The wrap returns early with _loadingState
          // = 'error' when _image is null; with a real
          // _image it calls the original unchanged.
          if (!bitmapDone && typeof window.Bitmap !== 'undefined' && window.Bitmap &&
              window.Bitmap.prototype && typeof window.Bitmap.prototype._onError === 'function') {
            var B = window.Bitmap.prototype;
            if (!B._onError.__iosrpgmWrapped) {
              var origOnError = B._onError;
              var wrappedOnError = function () {
                try {
                  if (!this._image) {
                    if (!loggedBitmap) {
                      loggedBitmap = true;
                      sendKind('bitmap', 'Bitmap._onError skipped: _image already cleared by the sweeper (failed picture load after eviction) — marked error, game continues');
                    }
                    this._loadingState = 'error';
                    return;
                  }
                  return origOnError.call(this);
                } catch (e) {
                  try { this._loadingState = 'error'; } catch (e2) {}
                }
              };
              wrappedOnError.__iosrpgmWrapped = true;
              B._onError = wrappedOnError;
              sendKind('bitmap', 'Bitmap._onError guard installed (null _image after sweep no longer throws)');
            }
            bitmapDone = true;
          }
          if ((decryptDone && trpDone && bitmapDone) || tries >= 300) {
            clearInterval(timer);
          }
        } catch (e) { clearInterval(timer); }
      }, 100);
    })();
    """
}
