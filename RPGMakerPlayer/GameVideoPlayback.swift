import Foundation

/// Video playback repair (build 33).
///
/// The problem, read from the evidence — not guessed:
/// - Every log shows `media play() rejected for data::
///   NotSupportedError` when the title movie should play, and
///   Jose reports the video still does not play.
/// - The rejection is NOT the video element failing to decode
///   the movie. It is the obsolete `iphone-inline-video` lib
///   (js/libs/iphone-inline-video.browser.js, iOS 8/9 era) that
///   MV's rpg_core.js calls on its video element
///   (`makeVideoPlayableInline(this._video)`). From the lib's own
///   source (v2.2.2, fetched 2026-12-08): it creates a separate
///   Audio driver element with
///   `driver.src = video.src || video.currentSrc || "data:"` —
///   at wrap time the video has no src yet, so the driver gets
///   `"data:"` — and its wrapped play() only syncs the driver
///   src when it is NOT `"data:"`, so the driver keeps the empty
///   data URL forever and every play() rejects with
///   NotSupportedError. The wrapped play() also never calls the
///   video element's native play() — the lib drives playback
///   itself by seeking the video to follow the audio driver.
///   With a dead driver, nothing advances: black screen.
/// - No game plugin builds data URLs (0 occurrences of
///   createObjectURL / FileReader / base64 / btoa in the game's
///   plugins.js), so the `data:` in the log is the lib's driver,
///   not a game-built data URL. MV's Video.play sets an http URL
///   on the video element, which the server already substitutes
///   with the converted .mp4 — so once the lib is out of the
///   way, the .mp4 the converter produced can actually play.
/// - A second, independent gap: the WKWebView configuration
///   never set `allowsInlineMediaPlayback` (defaults false), so
///   native inline playback was disallowed as well. That flag is
///   set in PlayerView (build 33).
///
/// The fix has three layers, in order of preference:
/// 1. Neutralize the lib before it can wrap anything: at
///    document start, freeze `window.makeVideoPlayableInline`
///    as a no-op (non-writable, non-configurable), so the lib
///    file's own assignment to it silently fails and MV's call
///    does nothing. The video element then keeps native play(),
///    and with allowsInlineMediaPlayback + the playsinline
///    attributes MV already sets, it plays inline natively.
/// 2. Driver sync (defense in depth): if an element somehow got
///    wrapped anyway (e.g. a plugin calling the lib later), the
///    src-setter hook syncs the lib driver's src to the video's
///    real src the moment src is assigned — before play() runs —
///    so the driver's play() no longer rejects and the lib's
///    own seek-to-follow mechanism can work.
/// 3. Instrumentation + fetch rewrite: every video src
///    assignment and play() is logged (scheme + first 80 chars
///    + length, lib state, driver src, readyState), and any
///    same-origin fetch/XHR for a .webm whose .mp4 sibling
///    exists (list supplied by native as
///    `window.__iosrpgmMp4Movies`) is rewritten to the .mp4
///    before it goes out — so even a code path that fetches the
///    movie bytes to build a data: URL gets H.264 bytes. A
///    data:video/webm src assigned shortly after such a rewrite
///    has its MIME rewritten to video/mp4 (the bytes are H.264
///    after the substitution; a webm MIME on H.264 bytes would
///    still be refused). Everything is defensive: a missing
///    handler, a missing sibling map, or any exception leaves
///    playback exactly as it was.
///
/// Build 34: the title-screen session start is usually evicted
/// from the log by the 2000-line cap before Jose can send it,
/// so the video outcome is now also tracked in a small state
/// object and exposed as `window.__iosrpgmVideoSummary()`,
/// which Swift calls at player exit — one line at the END of
/// the file (src kind, readyState, seconds played, error,
/// whether the .mp4 was served) that cannot be evicted.
enum GameVideoPlayback {
    /// Freeze the obsolete inline-video polyfill as a no-op.
    /// Injected FIRST (before GameConsole), at document start:
    /// every atDocumentStart script runs before the page's own
    /// scripts, so this is in place when
    /// js/libs/iphone-inline-video.browser.js loads and when
    /// rpg_core.js calls makeVideoPlayableInline. A plain
    /// assignment would be overwritten by the lib file's own
    /// `window.makeVideoPlayableInline = ...`, so the property
    /// is defined non-writable and non-configurable — the lib's
    /// assignment then fails silently (non-strict code) and the
    /// no-op stands. Fallback is a plain assignment.
    static let neutralizeScript = """
    (function () {
      try {
        Object.defineProperty(window, 'makeVideoPlayableInline', {
          value: function () {},
          writable: false,
          configurable: false
        });
      } catch (e) {
        try { window.makeVideoPlayableInline = function () {}; } catch (e2) {}
      }
      try {
        if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.rpgConsole) {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: 'video', message: 'video lib neutralized: makeVideoPlayableInline is a no-op (obsolete iOS 8/9 polyfill)', source: '', line: 0
          });
        }
      } catch (e) {}
    })();
    """

    /// Video instrumentation + .webm -> .mp4 fetch rewrite +
    /// lib-driver sync. Injected at document start, AFTER
    /// GameConsole (so the rpgConsole handler and its fetch/XHR
    /// wrappers are already in place — this script's wrappers
    /// sit outside theirs, so a rewritten URL is what the
    /// failure logging sees).
    static let script = """
    (function () {
      function send(msg) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: 'video', message: String(msg), source: '', line: 0
          });
        } catch (e) {}
      }
      function shortSrc(s) {
        try {
          s = String(s || '');
          if (!s) return '(no src)';
          var head = s.slice(0, 80);
          return s.slice(0, 5) + ' len=' + s.length + ' ' + head + (s.length > 80 ? '...' : '');
        } catch (e) { return '(?)'; }
      }
      // Base names (no extension) of movies that have a converted
      // .mp4 sibling on disk, supplied by native at player
      // creation. Absent/empty -> no rewrites: a .webm fetched
      // without a sibling stays a .webm (VP8 bytes fail as before,
      // but nothing is made worse by a 404).
      function mp4Map() {
        try {
          var m = window.__iosrpgmMp4Movies;
          if (m && m.length) return m;
        } catch (e) {}
        return null;
      }
      function webmBase(url) {
        try {
          var u = String(url || '');
          var q = u.indexOf('?'); if (q >= 0) u = u.slice(0, q);
          var h = u.indexOf('#'); if (h >= 0) u = u.slice(0, h);
          if (!/\\.webm$/i.test(u)) return null;
          var base = u.split('/').pop().replace(/\\.webm$/i, '');
          return base || null;
        } catch (e) { return null; }
      }
      function hasMp4(base) {
        try {
          var m = mp4Map();
          if (!m) return false;
          for (var i = 0; i < m.length; i++) if (m[i] === base) return true;
        } catch (e) {}
        return false;
      }
      function rewriteWebmUrl(url) {
        try {
          var base = webmBase(url);
          if (!base || !hasMp4(base)) return null;
          return String(url).replace(/\\.webm([?#]|$)/i, '.mp4$1');
        } catch (e) { return null; }
      }
      // When a .webm fetch was rewritten to .mp4, bytes fetched
      // after that are H.264 — a data: URL built from them with
      // a video/webm MIME would still be refused, so the src
      // setter below rewrites the MIME for a short window after
      // a rewrite. Only a recent rewrite counts: a stale flag
      // must never relabel real VP8 bytes.
      var lastMp4RewriteMs = 0;
      var rewrittenUrls = {};

      // ---- video outcome tracking (build 34) ----
      // Small running record of what the video element actually
      // did this session, for the one-line exit summary. src is
      // stored as scheme+extension only (e.g. 'http:.mp4',
      // 'data:video/mp4') — never the full URL or file name.
      var videoState = { seen: false, src: '', readyState: 0, played: 0, duration: 0, paused: true,
                         error: '', mp4Served: false, rewrites: 0, plays: 0, lastReject: '' };
      function srcKind(s) {
        try {
          s = String(s || '');
          if (!s) return '(no src)';
          if (/^data:/i.test(s)) {
            var m = s.match(/^data:([^;,]+)/i);
            return 'data:' + (m ? m[1] : '?');
          }
          var ext = '';
          var mm = s.match(/\\.([a-z0-9]+)([?#]|$)/i);
          if (mm) ext = '.' + mm[1].toLowerCase();
          var scheme = 'http';
          var sm = s.match(/^([a-z]+):/i);
          if (sm) scheme = sm[1].toLowerCase();
          return scheme + ':' + ext;
        } catch (e) { return '?'; }
      }
      // One-line outcome, called by Swift at player exit. Lives
      // at the END of the debug log, so the log cap cannot evict
      // it the way it evicted the title-screen lines.
      window.__iosrpgmVideoSummary = function () {
        try {
          if (!videoState.seen) return 'video summary: no video element seen this session (title movie never played)';
          return 'video summary: src=' + videoState.src + ' readyState=' + videoState.readyState +
            ' played=' + videoState.played.toFixed(1) + 's/' + (videoState.duration ? videoState.duration.toFixed(1) + 's' : '?') +
            ' paused=' + videoState.paused + ' error=' + (videoState.error || 'none') +
            ' mp4Served=' + videoState.mp4Served + ' rewrites=' + videoState.rewrites +
            ' plays=' + videoState.plays + (videoState.lastReject ? ' lastReject=' + videoState.lastReject : '');
        } catch (e) { return 'video summary: error building summary'; }
      };

      // ---- fetch / XHR rewrite: .webm -> .mp4 before the
      // request goes out (the server already substitutes on its
      // side; this covers code paths that read the bytes, e.g.
      // to build a data: URL, where the server substitution
      // alone cannot fix the MIME the game code chooses).
      try {
        if (window.fetch) {
          var _fetch = window.fetch;
          window.fetch = function () {
            try {
              var url = (typeof arguments[0] === 'string') ? arguments[0] : (arguments[0] && arguments[0].url ? String(arguments[0].url) : '');
              var rw = rewriteWebmUrl(url);
              if (rw) {
                lastMp4RewriteMs = Date.now();
                videoState.mp4Served = true; videoState.rewrites++;
                if (!rewrittenUrls[url]) { rewrittenUrls[url] = true; send('video fetch rewrite: ' + url + ' -> ' + rw); }
                if (typeof arguments[0] === 'string') arguments[0] = rw;
                else if (arguments[0] && arguments[0].url) {
                  try { arguments[0] = new Request(rw, arguments[0]); } catch (e2) {}
                }
              }
            } catch (e) {}
            return _fetch.apply(this, arguments);
          };
        }
      } catch (e) {}
      try {
        if (window.XMLHttpRequest && XMLHttpRequest.prototype && XMLHttpRequest.prototype.open) {
          var _open = XMLHttpRequest.prototype.open;
          XMLHttpRequest.prototype.open = function (method, url) {
            try {
              var rw = rewriteWebmUrl(url);
              if (rw) {
                lastMp4RewriteMs = Date.now();
                videoState.mp4Served = true; videoState.rewrites++;
                if (!rewrittenUrls[String(url)]) { rewrittenUrls[String(url)] = true; send('video XHR rewrite: ' + url + ' -> ' + rw); }
                arguments[1] = rw;
              }
            } catch (e) {}
            return _open.apply(this, arguments);
          };
        }
      } catch (e) {}

      // ---- lib driver sync + unwrap scan ----
      // The lib stores its state on the element under
      // 'bfred-it:iphone-inline-video'; its audio driver is
      // .driver, created with src 'data:' when the video had no
      // src at wrap time. Sync the driver to the video's real
      // src the moment src is assigned (before play() runs) so
      // the driver's play() stops rejecting with
      // NotSupportedError and the lib's seek-to-follow playback
      // can work. Native play/pause are NOT restored here: the
      // lib also proxies paused/muted/etc. to the driver via
      // non-configurable accessors, so restoring play() alone
      // would leave isVideoPlaying() reading a stuck driver.
      // The primary fix is the neutralize script above (the lib
      // never wraps); this sync is only for elements wrapped by
      // some other path.
      function syncDriver(el) {
        try {
          var st = el && el['bfred-it:iphone-inline-video'];
          if (!st || !st.driver) return;
          var src = el.src || el.currentSrc || '';
          if (!src || src === 'data:' || /^data:/.test(src)) return;
          if (st.driver.src === src) return;
          st.driver.src = src;
          send('video driver src synced: data: -> ' + shortSrc(src));
        } catch (e) {}
      }
      function libState(el) {
        try {
          var st = el && el['bfred-it:iphone-inline-video'];
          if (!st) return 'native';
          var ds = '?';
          try { ds = st.driver ? shortSrc(st.driver.src) : '(no driver)'; } catch (e) {}
          return 'lib-wrapped driverSrc=' + ds;
        } catch (e) { return '?'; }
      }

      // ---- src setter: log + rewrite + driver sync ----
      try {
        var proto = window.HTMLVideoElement && HTMLVideoElement.prototype;
        var desc = proto && Object.getOwnPropertyDescriptor(window.HTMLMediaElement ? HTMLMediaElement.prototype : proto, 'src');
        if (desc && desc.set) {
          var origSet = desc.set;
          var setterTarget = window.HTMLMediaElement ? HTMLMediaElement.prototype : proto;
          Object.defineProperty(setterTarget, 'src', {
            configurable: true,
            enumerable: desc.enumerable,
            get: desc.get,
            set: function (v) {
              try {
                // Video elements only: this setter lives on
                // HTMLMediaElement.prototype, so every audio
                // element's src assignment passes through here
                // too — logging those would flood the debug log
                // with one line per BGM/SE. Non-video elements
                // go straight to the original setter, untouched.
                if (!this || this.tagName !== 'VIDEO') { origSet.call(this, v); return; }
                var s = String(v == null ? '' : v);
                if (/\\.webm([?#]|$)/i.test(s)) {
                  var rw = rewriteWebmUrl(s);
                  if (rw) { lastMp4RewriteMs = Date.now(); send('video src rewrite: ' + s + ' -> ' + rw); s = rw; }
                } else if (/^data:video\\/webm/i.test(s) && (Date.now() - lastMp4RewriteMs) < 10000) {
                  // Bytes came from a rewritten .mp4 fetch: the
                  // MIME must say mp4 or WebKit refuses H.264
                  // bytes labelled webm.
                  var fixed = s.replace(/^data:video\\/webm/i, 'data:video/mp4');
                  send('video data mime rewrite: webm -> mp4 (bytes came from converted .mp4 fetch)');
                  s = fixed;
                } else {
                  send('video src set: ' + shortSrc(s));
                }
                origSet.call(this, s);
                try {
                  videoState.seen = true;
                  videoState.src = srcKind(s);
                  if (/\\.mp4([?#]|$)/i.test(s)) videoState.mp4Served = true;
                } catch (e) {}
                if (this && this.tagName === 'VIDEO') syncDriver(this);
              } catch (e) {
                try { origSet.call(this, v); } catch (e2) {}
              }
            }
          });
        }
      } catch (e) {}

      // ---- play() logging (native videos only: a lib-wrapped
      // element shadows this with its own instance play, which
      // is why the driver sync above is the fix for those).
      try {
        var _play = HTMLVideoElement.prototype.play;
        HTMLVideoElement.prototype.play = function () {
          var el = this;
          try {
            videoState.seen = true; videoState.plays++;
            try { videoState.src = srcKind(el.currentSrc || el.src); } catch (e) {}
            var r = null;
            try { if (el.getBoundingClientRect) r = el.getBoundingClientRect(); } catch (e) {}
            send('video play: src=' + shortSrc(el.currentSrc || el.src) + ' lib=' + libState(el) +
              ' readyState=' + (el.readyState || 0) + ' networkState=' + (el.networkState || 0) +
              ' buffered=' + (el.buffered ? el.buffered.length : 0) +
              ' rect=' + (r ? Math.round(r.width) + 'x' + Math.round(r.height) + '@(' + Math.round(r.left) + ',' + Math.round(r.top) + ')' : '?') +
              ' display=' + (window.getComputedStyle ? getComputedStyle(el).display : '?'));
          } catch (e) {}
          var p = _play.call(this);
          if (p && p.catch) {
            p.catch(function (err) {
              try {
                videoState.lastReject = err && err.name ? err.name : String(err);
                send('video play rejected: src=' + shortSrc(el.currentSrc || el.src) + ' lib=' + libState(el) + ' err=' + (err && err.name ? err.name : String(err)));
              } catch (e) {}
            });
          }
          return p;
        };
      } catch (e) {}

      // ---- periodic scan: sync drivers on lib-wrapped videos
      // whose src changed since the last scan (the src setter
      // above catches assignments; this catches elements the
      // engine reuses across movies). Also refreshes the video
      // outcome state (build 34): readyState, furthest
      // currentTime reached, duration, pause state, and any
      // media error — the exit summary reads this.
      try {
        setInterval(function () {
          try {
            var vs = document.querySelectorAll ? document.querySelectorAll('video') : [];
            for (var i = 0; i < vs.length; i++) {
              syncDriver(vs[i]);
              try {
                var v = vs[i];
                var cs = v.currentSrc || v.src || '';
                if (cs) {
                  videoState.seen = true;
                  videoState.src = srcKind(cs);
                  if (/\\.mp4([?#]|$)/i.test(cs)) videoState.mp4Served = true;
                }
                if (typeof v.readyState === 'number') videoState.readyState = v.readyState;
                if (typeof v.currentTime === 'number' && v.currentTime > videoState.played) videoState.played = v.currentTime;
                if (typeof v.duration === 'number' && isFinite(v.duration)) videoState.duration = v.duration;
                videoState.paused = !!v.paused;
                if (v.error && v.error.code) videoState.error = 'code=' + v.error.code;
              } catch (e) {}
            }
          } catch (e) {}
        }, 500);
      } catch (e) {}
    })();
    """
}
