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
///
/// Build 35: the _onTouchEnd guard (MV blindly plays the empty
/// Graphics._video on first touch) and the movie-request hooks
/// (playVideo / videoFileExt / canPlayVideoType /
/// getVideoFileExt / setVideoPictureName) — see the section at
/// the end of `script`. The title movie has never been attempted
/// by the game in any logged session, so the hooks exist to
/// NAME the trigger when it finally fires.
///
/// Build 37 — the catch-all video observer (see the section in
/// `script`): Jose reports the title movie DID play, yet no log
/// has ever shown a video src/play line for a session where it
/// played. The standard-path hooks DO install, so the movie must
/// play through a path they do not cover — setAttribute src,
/// <source> children, innerHTML+autoplay, or a detached element.
/// A MutationObserver + first-seen scan logging + setAttribute /
/// <source> hooks + playback-event listeners now record ANY video
/// element's appearance, src, and playback, logging only.
/// Build 43 — the _onTouchEnd guard never fired on MZ. Read from
/// the game's own rmmz_core.js v1.7.0 (extracted from the release
/// archive on the VM): MZ has no Graphics._onTouchEnd at all — the
/// only _onTouchEnd in the file is TouchInput's. MZ's video unlock
/// is Video._onUserGesture, bound to keydown/mousedown/touchend
/// on document, and it calls element.play() on the empty
/// gameVideo element whenever it has no src — the AbortError on
/// every tap in the Solgante logs (2026-12-08T08:32:27Z). The
/// hook poll now also wraps Video._onUserGesture (MZ only; MV
/// has no Video class, so the poll still completes there) with
/// the same rule: a src keeps the original unlock, no src skips
/// the play. The splash itself is NOT a video wait — the game's
/// splash.js shows image logos on a frame timer and never
/// touches video — so this guard only removes the rejected
/// play() on every tap; the splash advance is the watchdog's
/// job (GameSplashWatchdog.swift).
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
      var videoState = { seen: false, observed: false, src: '', readyState: 0, played: 0, duration: 0, paused: true,
                         error: '', mp4Served: false, rewrites: 0, plays: 0, lastReject: '' };
      // Build 57: how many times the movie request entry
      // points were actually called. Jose's 2026-12-08 18:24
      // PST test (build 56): the exit summary said the video
      // element was seen but never given a src, and the title
      // screen rendered green — but no playVideo /
      // videoFileExt / canPlayVideoType line ever appeared, so
      // the trigger never ran and nothing logs the trigger
      // state at the title. The title check below reads these
      // counters; a zero everywhere proves the trigger never
      // fired (an event Jose didn't reach), not a serving
      // failure.
      var playVideoCalls = 0, videoFileExtCalls = 0, canPlayCalls = 0, getVideoFileExtCalls = 0;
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
          if (!videoState.seen && !videoState.observed) return 'video summary: no video element seen this session (title movie never played)';
          if (!videoState.seen) return 'video summary: video element seen but never given a src (movie never started) observed=true';
          return 'video summary: src=' + videoState.src + ' readyState=' + videoState.readyState +
            ' played=' + videoState.played.toFixed(1) + 's/' + (videoState.duration ? videoState.duration.toFixed(1) + 's' : '?') +
            ' paused=' + videoState.paused + ' error=' + (videoState.error || 'none') +
            ' mp4Served=' + videoState.mp4Served + ' rewrites=' + videoState.rewrites +
            ' plays=' + videoState.plays + ' observed=' + videoState.observed + (videoState.lastReject ? ' lastReject=' + videoState.lastReject : '');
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

      // ---- catch-all video observer (build 37) ----
      // Why it exists, read from the evidence (not guessed): Jose
      // reports the title movie DID play, yet no log has ever shown
      // a `video src set` / `video play:` / `video playVideo:` line
      // for a session where it played, and every exit summary said
      // "no video element seen". The hooks above cover MV's standard
      // path (Graphics.playVideo -> _video.src property -> play()),
      // and they DO install (the 2026-12-08T06:01:31Z log shows
      // "video hooks installed"). But a movie can reach the screen
      // without touching any of them: src assigned via
      // setAttribute('src', ...) instead of the property, a <source>
      // child element carrying the URL (video.src stays empty), an
      // element built by innerHTML with autoplay (no play() call at
      // all), or a detached element (the 500 ms scan only sees
      // elements in the document). The scan below only UPDATES
      // videoState — it never logs a line when it first sees a
      // video, so even a video it spotted leaves no trace except
      // the exit summary (which build 33 lacked). This section
      // closes all of those holes with logging only — it never
      // touches playback: a MutationObserver logs any <video> (or
      // <source> inside one) added to the document or given a src,
      // the scan logs the first time it sees a video with a src,
      // setAttribute and <source> src assignments are logged, and
      // loadeddata/playing/pause/ended/error listeners (attached
      // once per element) log playback events — so autoplay without
      // a play() call is recorded too, with seconds played via the
      // scan's currentTime tracking. `seen` means a video with a
      // src was observed; `observed` means any video element
      // existed at all (even MV's empty Graphics._video).
      function videoDesc(el) {
        try {
          var src = '';
          try { src = el.currentSrc || el.src || ''; } catch (e) {}
          var sources = '';
          try {
            var ss = el.querySelectorAll ? el.querySelectorAll('source') : [];
            var parts = [];
            for (var i = 0; i < ss.length; i++) parts.push(ss[i].src || ss[i].getAttribute('src') || '');
            sources = parts.join(',');
          } catch (e) {}
          return 'src=' + shortSrc(src) + ' sources=[' + sources + '] autoplay=' + !!el.autoplay + ' loop=' + !!el.loop +
            ' muted=' + !!el.muted + ' inDOM=' + !!el.isConnected +
            ' readyState=' + (el.readyState || 0) + ' paused=' + !!el.paused;
        } catch (e) { return '?'; }
      }
      function noteVideo(el, how) {
        try {
          if (!el || el.tagName !== 'VIDEO') return;
          if (el.__iosrpgmObserved) return;
          el.__iosrpgmObserved = true;
          videoState.observed = true;
          var hasSrc = false;
          try { hasSrc = !!(el.currentSrc || el.src); } catch (e) {}
          try {
            if (!hasSrc && el.querySelectorAll) {
              var ss = el.querySelectorAll('source');
              for (var i = 0; i < ss.length; i++) {
                if (ss[i].src || ss[i].getAttribute('src')) { hasSrc = true; break; }
              }
            }
          } catch (e) {}
          if (hasSrc) {
            videoState.seen = true;
            try { videoState.src = srcKind(el.currentSrc || el.src); } catch (e) {}
          }
          send('video observed (' + how + '): ' + videoDesc(el));
          try {
            ['loadeddata', 'playing', 'pause', 'ended', 'error'].forEach(function (ev) {
              el.addEventListener(ev, function () {
                try {
                  videoState.seen = true;
                  var cs = el.currentSrc || el.src || '';
                  if (cs) videoState.src = srcKind(cs);
                  send('video event ' + ev + ': src=' + shortSrc(cs) +
                    ' currentTime=' + ((typeof el.currentTime === 'number') ? el.currentTime.toFixed(1) : '?') +
                    ' readyState=' + (el.readyState || 0) + ' paused=' + !!el.paused);
                } catch (e) {}
              });
            });
          } catch (e) {}
        } catch (e) {}
      }
      try {
        if (window.MutationObserver && document.documentElement) {
          var mo = new MutationObserver(function (mutations) {
            try {
              for (var i = 0; i < mutations.length; i++) {
                var m = mutations[i];
                if (m.type === 'attributes' && m.target && m.target.tagName === 'VIDEO' && m.attributeName === 'src') {
                  noteVideo(m.target, 'src-attr');
                  continue;
                }
                if (m.type === 'attributes' && m.target && m.target.tagName === 'SOURCE') {
                  try {
                    var v = m.target.parentNode;
                    if (v && v.tagName === 'VIDEO') noteVideo(v, 'source-attr');
                  } catch (e) {}
                  continue;
                }
                if (m.type !== 'childList') continue;
                var added = m.addedNodes || [];
                for (var j = 0; j < added.length; j++) {
                  var n = added[j];
                  if (!n) continue;
                  if (n.tagName === 'VIDEO') noteVideo(n, 'added');
                  else if (n.querySelectorAll) {
                    var vs = n.querySelectorAll('video');
                    for (var k = 0; k < vs.length; k++) noteVideo(vs[k], 'added-nested');
                  }
                }
              }
            } catch (e) {}
          });
          mo.observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['src'] });
        }
      } catch (e) {}
      // setAttribute('src') bypasses the property setter above —
      // log it (video elements and <source> children), then let it
      // through unchanged.
      try {
        if (window.Element && Element.prototype && Element.prototype.setAttribute) {
          var _setAttr = Element.prototype.setAttribute;
          if (!_setAttr.__iosrpgmWrapped) {
            var wrappedSetAttr = function (name, value) {
              try {
                if (this && this.tagName === 'VIDEO' && String(name).toLowerCase() === 'src') {
                  send('video src setAttribute: ' + shortSrc(value));
                  try {
                    videoState.seen = true; videoState.src = srcKind(value);
                    if (/\\.mp4([?#]|$)/i.test(String(value))) videoState.mp4Served = true;
                  } catch (e) {}
                } else if (this && this.tagName === 'SOURCE' && String(name).toLowerCase() === 'src') {
                  send('video source src setAttribute: ' + shortSrc(value));
                  try { var pv = this.parentNode; if (pv && pv.tagName === 'VIDEO') noteVideo(pv, 'source-attr'); } catch (e) {}
                }
              } catch (e) {}
              return _setAttr.apply(this, arguments);
            };
            wrappedSetAttr.__iosrpgmWrapped = true;
            Element.prototype.setAttribute = wrappedSetAttr;
          }
        }
      } catch (e) {}
      // <source> src property assignments (same bypass as above).
      try {
        var sProto = window.HTMLSourceElement && HTMLSourceElement.prototype;
        var sDesc = sProto && Object.getOwnPropertyDescriptor(sProto, 'src');
        if (sDesc && sDesc.set) {
          var sOrigSet = sDesc.set;
          Object.defineProperty(sProto, 'src', {
            configurable: true,
            enumerable: sDesc.enumerable,
            get: sDesc.get,
            set: function (v) {
              try {
                send('video source src set: ' + shortSrc(v));
                try { var pv2 = this.parentNode; if (pv2 && pv2.tagName === 'VIDEO') noteVideo(pv2, 'source-set'); } catch (e) {}
              } catch (e) {}
              return sOrigSet.call(this, v);
            }
          });
        }
      } catch (e) {}

      // ---- movie-request hooks (build 35) ----
      // Evidence from Jose's 2026-12-08 log: the ONLY play ever
      // seen was MV's Graphics._onTouchEnd blindly playing the
      // EMPTY Graphics._video on first touch (src=(no src),
      // readyState=0, AbortError) — Jose tapped during boot and
      // MV plays the video element whether or not a movie was
      // ever requested. Across ALL logs, no `video src set` line
      // has EVER appeared: the title movie has never been
      // attempted by the game in any logged session. There is
      // also NO title-video plugin in the game (278 plugins, 202
      // on); the only movie plugin is MoviePicture (triacontane,
      // ON), which plays movies as PICTURES via plugin commands
      // in map events, not at the title. MV's own Play Movie
      // (command 261) picks '.mp4' on mobile already, and
      // MoviePicture asks for the .mp4 on iOS too (webm probes
      // false) — so IF an event ever plays the movie, the .mp4
      // sibling (which exists) is what gets asked for. The
      // trigger is still unknown: most likely an event on a path
      // Jose hasn't taken in a logged session (e.g. New Game
      // intro), not the title screen itself.
      //
      // Two changes, both exception-safe and behaviour-preserving:
      // 1. _onTouchEnd guard: MV plays Graphics._video on first
      //    touch when !_videoUnlocked, with no src check. The
      //    guard only plays when the video actually has a src;
      //    otherwise it sets _videoUnlocked = true WITHOUT
      //    playing (the unlock is what the tap was for) and logs
      //    once per session. Real videos keep the original
      //    unlock behaviour.
      // 2. Movie-request hooks: wrap only if the function exists,
      //    and log the exact requested name + caller, so the log
      //    NAMES the trigger when it finally fires. The existing
      //    .webm -> .mp4 rewrite at src-set/fetch/XHR already
      //    covers any .webm request — these hooks do not
      //    duplicate it. Installed by a 100 ms poll (up to 30 s):
      //    the script runs at document start, before the engine
      //    objects exist. Game_Screen is wrapped at the prototype
      //    when the plugin defined it there, so a new $gameScreen
      //    (New Game / load) keeps the hook; the instance is the
      //    fallback when it only exists there.
      var touchSkipLogged = false;
      var gestureSkipLogged = false;
      function stackFrames(max) {
        var frames = [];
        try {
          var st = new Error().stack || '';
          var lines = st.split('\\n');
          for (var i = 0; i < lines.length && frames.length < max; i++) {
            var m = lines[i].match(/([A-Za-z0-9_$-]+\\.js):(\\d+)/);
            if (m) frames.push(m[1] + ':' + m[2]);
          }
        } catch (e) {}
        return frames;
      }
      var hookTries = 0;
      var hookTimer = setInterval(function () {
        hookTries++;
        try {
          if (typeof window.Graphics !== 'undefined' && Graphics) {
            if (typeof Graphics._onTouchEnd === 'function' && !Graphics._onTouchEnd.__iosrpgmWrapped) {
              var origTouchEnd = Graphics._onTouchEnd;
              Graphics._onTouchEnd = function () {
                try {
                  var v = Graphics._video;
                  var src = '';
                  try { src = (v && (v.currentSrc || v.src)) || ''; } catch (e) {}
                  if (src) return origTouchEnd.apply(this, arguments);
                  try { Graphics._videoUnlocked = true; } catch (e) {}
                  if (!touchSkipLogged) {
                    touchSkipLogged = true;
                    send('video touch unlock skipped: no src');
                  }
                  return;
                } catch (e) {
                  try { return origTouchEnd.apply(this, arguments); } catch (e2) {}
                }
              };
              Graphics._onTouchEnd.__iosrpgmWrapped = true;
            }
            if (typeof Graphics.playVideo === 'function' && !Graphics.playVideo.__iosrpgmWrapped) {
              var origPlayVideo = Graphics.playVideo;
              Graphics.playVideo = function (src) {
                try { playVideoCalls++; } catch (e) {}
                try {
                  var fr = stackFrames(6);
                  send('video playVideo: src=' + shortSrc(src) + ' from ' + (fr.length ? fr.join(' <- ') : '?'));
                } catch (e) {}
                return origPlayVideo.apply(this, arguments);
              };
              Graphics.playVideo.__iosrpgmWrapped = true;
            }
            if (typeof Graphics.canPlayVideoType === 'function' && !Graphics.canPlayVideoType.__iosrpgmWrapped) {
              var origCanPlay = Graphics.canPlayVideoType;
              var canPlaySeen = {};
              Graphics.canPlayVideoType = function (type) {
                var r = origCanPlay.apply(this, arguments);
                try { canPlayCalls++; } catch (e) {}
                try {
                  if (!canPlaySeen[type]) {
                    canPlaySeen[type] = true;
                    send('video canPlayVideoType: ' + type + ' -> ' + r);
                  }
                } catch (e) {}
                return r;
              };
              Graphics.canPlayVideoType.__iosrpgmWrapped = true;
            }
          }
          // Build 43 — MZ's REAL touch-unlock gesture handler.
          // The build 35 guard above wraps Graphics._onTouchEnd,
          // which exists in MV but NOT in MZ 1.7.0 (rmmz_core.js
          // has no Graphics._onTouchEnd at all — the only
          // _onTouchEnd in the file is TouchInput's). MZ's video
          // unlock lives in Video._onUserGesture, bound to
          // keydown/mousedown/touchend on document: on ANY tap it
          // calls element.play() on the empty gameVideo element
          // whenever it has no src — the AbortError in every
          // Solgante log (2026-12-08T08:32:27Z: Jose tapped to
          // skip the splash -> play() on a src-less video). The
          // build 35 guard therefore never fired on MZ; the
          // "hooks installed" line was true of the targets it
          // checked, not of this one. Wrap it the same way: a
          // video WITH a src keeps the original unlock
          // behaviour; a video with no src is skipped (the
          // unlock is meaningless without a source) and logged
          // once per session.
          if (typeof window.Video !== 'undefined' && Video &&
              typeof Video._onUserGesture === 'function' &&
              !Video._onUserGesture.__iosrpgmWrapped) {
            var origGesture = Video._onUserGesture;
            Video._onUserGesture = function () {
              try {
                var el = Video._element;
                var gsrc = '';
                try { gsrc = (el && (el.currentSrc || el.src)) || ''; } catch (e) {}
                if (gsrc) return origGesture.apply(this, arguments);
                if (!gestureSkipLogged) {
                  gestureSkipLogged = true;
                  send('video gesture unlock skipped: no src (MZ Video._onUserGesture)');
                }
                return;
              } catch (e) {
                try { return origGesture.apply(this, arguments); } catch (e2) {}
              }
            };
            Video._onUserGesture.__iosrpgmWrapped = true;
          }
          if (typeof window.Game_Interpreter !== 'undefined' && Game_Interpreter.prototype &&
              typeof Game_Interpreter.prototype.videoFileExt === 'function' &&
              !Game_Interpreter.prototype.videoFileExt.__iosrpgmWrapped) {
            var origVFE = Game_Interpreter.prototype.videoFileExt;
            Game_Interpreter.prototype.videoFileExt = function () {
              var r = origVFE.apply(this, arguments);
              try { videoFileExtCalls++; } catch (e) {}
              try {
                var webm = '?';
                try { webm = String(Graphics.canPlayVideoType('video/webm')); } catch (e) {}
                var mob = '?';
                try { mob = String(Utils.isMobileDevice()); } catch (e) {}
                send('video videoFileExt: -> ' + r + ' canPlay webm=' + webm + ' isMobileDevice=' + mob);
              } catch (e) {}
              return r;
            };
            Game_Interpreter.prototype.videoFileExt.__iosrpgmWrapped = true;
          }
          if (typeof window.ImageManager !== 'undefined' && ImageManager &&
              typeof ImageManager.getVideoFileExt === 'function' &&
              !ImageManager.getVideoFileExt.__iosrpgmWrapped) {
            var origIVFE = ImageManager.getVideoFileExt;
            ImageManager.getVideoFileExt = function () {
              var r = origIVFE.apply(this, arguments);
              try { getVideoFileExtCalls++; } catch (e) {}
              try { send('video ImageManager.getVideoFileExt: -> ' + r); } catch (e) {}
              return r;
            };
            ImageManager.getVideoFileExt.__iosrpgmWrapped = true;
          }
          // $gameScreen.setVideoPictureName (MoviePicture): the
          // prototype when the plugin defined it there (survives
          // a new $gameScreen), else the live instance.
          if (typeof window.Game_Screen !== 'undefined' && Game_Screen.prototype &&
              typeof Game_Screen.prototype.setVideoPictureName === 'function' &&
              !Game_Screen.prototype.setVideoPictureName.__iosrpgmWrapped) {
            var origSVPNp = Game_Screen.prototype.setVideoPictureName;
            Game_Screen.prototype.setVideoPictureName = function (name) {
              try { send('video setVideoPictureName: ' + String(name)); } catch (e) {}
              return origSVPNp.apply(this, arguments);
            };
            Game_Screen.prototype.setVideoPictureName.__iosrpgmWrapped = true;
          } else if (typeof window.$gameScreen !== 'undefined' && $gameScreen &&
              typeof $gameScreen.setVideoPictureName === 'function' &&
              !$gameScreen.setVideoPictureName.__iosrpgmWrapped) {
            var origSVPN = $gameScreen.setVideoPictureName;
            $gameScreen.setVideoPictureName = function (name) {
              try { send('video setVideoPictureName: ' + String(name)); } catch (e) {}
              return origSVPN.apply(this, arguments);
            };
            $gameScreen.setVideoPictureName.__iosrpgmWrapped = true;
          }
          // Completion: a hook counts as done when its target
          // object exists and the function is either wrapped or
          // genuinely absent (some engines lack one). A target
          // object that hasn't loaded yet is NOT done — the poll
          // must keep waiting for it, or the wrap would never
          // land. $gameScreen may never exist (no New Game /
          // load yet) — that is not a failure, and the prototype
          // path above covers the plugin case, so svpn never
          // blocks completion.
          var allDone = true;
          var missing = [];
          if (typeof window.Graphics === 'undefined' || !Graphics) {
            allDone = false; missing.push('Graphics');
          } else {
            if (typeof Graphics._onTouchEnd === 'function' && !Graphics._onTouchEnd.__iosrpgmWrapped) { allDone = false; missing.push('_onTouchEnd'); }
            if (typeof Graphics.playVideo === 'function' && !Graphics.playVideo.__iosrpgmWrapped) { allDone = false; missing.push('playVideo'); }
            if (typeof Graphics.canPlayVideoType === 'function' && !Graphics.canPlayVideoType.__iosrpgmWrapped) { allDone = false; missing.push('canPlayVideoType'); }
          }
          // Build 43 — MZ only: Video exists in MZ, not in MV. On
          // MV this block is skipped entirely (Video undefined)
          // so the poll still completes; on MZ the gesture guard
          // must land before the poll reports installed.
          if (typeof window.Video !== 'undefined' && Video) {
            if (typeof Video._onUserGesture === 'function' && !Video._onUserGesture.__iosrpgmWrapped) { allDone = false; missing.push('_onUserGesture'); }
          }
          if (typeof window.Game_Interpreter === 'undefined' || !Game_Interpreter.prototype) {
            allDone = false; if (missing.indexOf('Game_Interpreter') < 0) missing.push('Game_Interpreter');
          } else if (typeof Game_Interpreter.prototype.videoFileExt === 'function' &&
              !Game_Interpreter.prototype.videoFileExt.__iosrpgmWrapped) {
            allDone = false; missing.push('videoFileExt');
          }
          if (typeof window.ImageManager === 'undefined' || !ImageManager) {
            allDone = false; if (missing.indexOf('ImageManager') < 0) missing.push('ImageManager');
          } else if (typeof ImageManager.getVideoFileExt === 'function' &&
              !ImageManager.getVideoFileExt.__iosrpgmWrapped) {
            allDone = false; missing.push('getVideoFileExt');
          }
          if (allDone) {
            clearInterval(hookTimer);
            send('video hooks installed: _onTouchEnd guard + playVideo + canPlayVideoType + videoFileExt + getVideoFileExt + setVideoPictureName + _onUserGesture (MZ)');
          } else if (hookTries >= 300) {
            clearInterval(hookTimer);
            send('video hooks: install timed out after 30s (missing: ' + (missing.length ? missing.join(', ') : 'none — engine objects never appeared') + ')');
          }
        } catch (e) { clearInterval(hookTimer); }
      }, 100);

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
              // Build 37: first-seen logging — a video that plays
              // without ever hitting the src setter or play() hooks
              // (setAttribute src, <source> children, autoplay)
              // still produces a line the first time the scan sees
              // it with a src. Only videos WITH a src: MV's empty
              // Graphics._video must not count as "seen".
              try { var v0 = vs[i]; if (v0 && (v0.currentSrc || v0.src)) noteVideo(v0, 'scan'); } catch (e) {}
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

      // ---- title check (build 57) ----
      // Jose's 2026-12-08 18:24 PST test (build 56): the exit
      // summary said the video element was seen but never given
      // a src (movie never started) and the title screen
      // rendered green — but the cause of NEITHER is proven
      // from that log. The movie hooks above never fired, so
      // the trigger never ran; and nothing logged what the
      // title background actually is (real image vs the 1x1
      // placeholder) or what covers the screen (a video
      // element? the page background?). This poll logs ONE
      // line the first time Scene_Title has been current for
      // 5 s, naming the discriminating facts; it never touches
      // playback. A zero in every call counter proves the
      // trigger never fired (an event Jose didn't reach), not
      // a serving failure. A 1x1 titleBg proves the background
      // is the placeholder; a full-size one proves the green is
      // elsewhere (a tone/filter/video overlay), not the
      // background image. The poll stops after logging, or
      // after 5 minutes without a title.
      try {
        var titleCheckLogged = false;
        var titleSeenMs = -1;
        var titleCheckTicks = 0;
        var titleCheckTimer = setInterval(function () {
          try {
            titleCheckTicks++;
            if (titleCheckLogged || titleCheckTicks > 300) { clearInterval(titleCheckTimer); return; }
            if (typeof window.SceneManager === 'undefined' || !SceneManager._scene) return;
            var sceneName = '';
            try { sceneName = SceneManager._scene.constructor ? SceneManager._scene.constructor.name : ''; } catch (e) {}
            if (sceneName !== 'Scene_Title') { titleSeenMs = -1; return; }
            var nowMs = Date.now();
            if (titleSeenMs < 0) titleSeenMs = nowMs;
            if (nowMs - titleSeenMs < 5000) return;
            titleCheckLogged = true;
            clearInterval(titleCheckTimer);
            var started = '?';
            try {
              if (typeof SceneManager.isCurrentSceneStarted === 'function') started = String(SceneManager.isCurrentSceneStarted());
              else if (typeof SceneManager._sceneStarted !== 'undefined') started = String(SceneManager._sceneStarted);
            } catch (e) {}
            var fc = '?';
            try { if (typeof window.Graphics !== 'undefined' && Graphics && typeof Graphics.frameCount === 'number') fc = String(Graphics.frameCount); } catch (e) {}
            var mp4n = 0;
            try { var mp4list = mp4Map(); mp4n = mp4list ? mp4list.length : 0; } catch (e) {}
            var vel = 'none';
            try {
              var vids = document.querySelectorAll ? document.querySelectorAll('video') : [];
              if (vids.length) {
                var v = vids[0];
                var r = null;
                try { r = v.getBoundingClientRect(); } catch (e) {}
                var vsrc = '';
                try { vsrc = v.currentSrc || v.src || ''; } catch (e) {}
                var verr = 'none';
                try { if (v.error && v.error.code) verr = 'code=' + v.error.code; } catch (e) {}
                vel = 'rect ' + (r ? Math.round(r.width) + 'x' + Math.round(r.height) : '?') +
                  ' src=' + srcKind(vsrc) + ' readyState=' + (v.readyState || 0) +
                  ' error=' + verr + ' paused=' + !!v.paused;
              }
            } catch (e) { vel = '?'; }
            var bg = 'none';
            try {
              var sc = SceneManager._scene;
              var bs = sc && sc._backSprite;
              var bm = bs && bs.bitmap;
              if (bm) {
                var bu = '';
                try { bu = bm.url || ''; } catch (e) {}
                var bw = 0, bh = 0;
                try { bw = bm.width || 0; bh = bm.height || 0; } catch (e) {}
                bg = bw + 'x' + bh + ' url=' + srcKind(bu);
              }
            } catch (e) { bg = '?'; }
            var bodyBg = '?';
            try {
              if (window.getComputedStyle && document.body) bodyBg = getComputedStyle(document.body).backgroundColor || '?';
            } catch (e) {}
            send('video title check: scene=Scene_Title started=' + started + ' frameCount=' + fc +
              ' playVideo=' + playVideoCalls + ' videoFileExt=' + videoFileExtCalls +
              ' canPlay=' + canPlayCalls + ' getVideoFileExt=' + getVideoFileExtCalls +
              ' mp4Movies=' + mp4n + ' videoEl=' + vel + ' titleBg=' + bg + ' bodyBg=' + bodyBg);
          } catch (e) {}
        }, 1000);
      } catch (e) {}
    })();
    """
}
