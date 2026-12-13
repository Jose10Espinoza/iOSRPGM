import Foundation
import WebKit

/// The one shared vocabulary for "press a game button", used by both the
/// on-screen gamepad and physical controllers, so the two can never drift
/// apart.
///
/// How a button reaches the game — two channels, because neither alone
/// is reliable for every MV/MZ build:
///   1. A synthetic KeyboardEvent (keydown/keyup) dispatched on window
///      and document, with the keyCode RPG Maker expects. The game's own
///      listeners see this exactly like a real key press.
///   2. A direct write to `Input._currentState[name]` when the game's
///      Input object exists. This covers builds whose listeners miss
///      synthetic events (keyCode on a constructed KeyboardEvent is
///      read-only in some engines), and it is also what makes a *held*
///      direction keep working: Input.update() sees the transition from
///      false to true and treats it as a fresh press, then as held.
///
/// Mapping (RPG Maker MV/MZ default keyMapper — same in both engines):
///   up/down/left/right  = arrow keys 38/40/37/39
///   ok (A)              = Enter 13   (also Space/Z in-game)
///   cancel (B)          = X 88       (the "escape" action)
///   menu                = Esc 27     (also "escape", opens the menu)
///   shift (dash)        = Shift 16
///   pageUp / pageDown   = PgUp 33 / PgDn 34
///
/// Note A and B/Menu all funnel into RPG Maker's `ok` / `escape`
/// actions — that is how the engine itself defines them, not a
/// simplification in this app.
enum GameInputButton: String, CaseIterable {
    case up, down, left, right
    case ok, cancel, menu, shift
    case pageUp, pageDown

    var keyCode: Int {
        switch self {
        case .up: return 38
        case .down: return 40
        case .left: return 37
        case .right: return 39
        case .ok: return 13
        case .cancel: return 88
        case .menu: return 27
        case .shift: return 16
        case .pageUp: return 33
        case .pageDown: return 34
        }
    }
}

/// Forwards the game's own JavaScript errors to Swift so they land in
/// the debug log. The log could already see native events (navigation,
/// web-process termination, HTTP 404s) but was blind to what the game
/// itself throws — e.g. the MOG_AnimatedText crash this game is known
/// for in other players. Injected at document start, BEFORE the input
/// bridge script.
///
/// Uses addEventListener (never assigns window.onerror) so a game
/// script that later sets window.onerror of its own does not clobber
/// the capture, and vice versa. console.error/warn are wrapped but
/// the originals still run, so the game's own console behaviour is
/// unchanged. Everything is guarded: if the message handler is ever
/// missing, the game plays on exactly as before.
enum GameConsole {
    static let script = """
    (function () {
      function send(kind, msg, source, line) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: kind, message: String(msg), source: source || '', line: line || 0
          });
        } catch (e) {}
      }
      // Build 125: last-fetched-URL ring + masked-error context.
      // The masked "Script error." (build 124 log, errors line 98)
      // carries no message/file/line/stack — the browser masks it
      // and MV's own onError only prints e.message — so the event
      // itself can never name the cause. What CAN name it is the
      // context at the moment it fires: scene, recent fetches,
      // input state, timestamp. The ring below records every XHR
      // and fetch URL (last 10); the reporter posts them on kind
      // 'errprobe', which has its own reserved Swift quota so the
      // 150-message cap (spent by boot crashdiag dumps) cannot
      // eat them. Diagnostic only: no request/response is touched.
      var __iosrpgmLastUrls = [];
      function __iosrpgmNoteUrl(u) {
        try {
          if (!u) return;
          __iosrpgmLastUrls.push(String(u));
          if (__iosrpgmLastUrls.length > 10) __iosrpgmLastUrls.shift();
        } catch (e) {}
      }
      function __iosrpgmErrContext(tag, ev) {
        try {
          // Build 126: one context line per second at most —
          // five posting paths (window error, window.onerror,
          // catchException, onError, printError) fire for the
          // SAME error, and the 40-line quota must survive the
          // session. The first path wins; the rest are the
          // same error's context.
          var __lastCtx = window.__iosrpgmLastErrCtxAt || 0;
          if (Date.now() - __lastCtx < 1000) return;
          window.__iosrpgmLastErrCtxAt = Date.now();
          var scene = '(none)';
          try {
            var sc = (typeof SceneManager !== 'undefined' && SceneManager) ? SceneManager._scene : null;
            if (sc) scene = sc.constructor ? sc.constructor.name : String(sc);
          } catch (e) {}
          var keys = '';
          try {
            if (typeof Input !== 'undefined' && Input && Input._currentState) {
              var ks = [];
              for (var k in Input._currentState) { if (Input._currentState[k]) ks.push(k); }
              keys = ks.join(',');
            }
          } catch (e) {}
          var touch = '';
          try {
            if (typeof TouchInput !== 'undefined' && TouchInput) {
              touch = 'mouse=' + !!TouchInput._mousePressed + ' x=' + (TouchInput._x || 0) + ' y=' + (TouchInput._y || 0);
            }
          } catch (e) {}
          var where = '';
          var stack = '';
          try {
            if (ev) {
              where = ' file=' + (ev.filename || '') + ' line=' + (ev.lineno || 0) + ' col=' + (ev.colno || 0);
              if (ev.error && ev.error.stack) stack = ' stack: ' + String(ev.error.stack).split('\\n').slice(0, 8).join(' | ');
            }
          } catch (e) {}
          var msg = 'errctx ' + tag + ' scene=' + scene + ' t=' + Math.round(performance.now()) + 'ms keys=[' + keys + '] touch[' + touch + '] urls=[' + __iosrpgmLastUrls.join(' | ') + ']' + where + stack;
          if (msg.length > 2000) msg = msg.slice(0, 2000);
          send('errprobe', msg, '', 0);
        } catch (e) {}
      }
      // Build 126: expose the reporter so the crash script's
      // catchException / onError / printError wraps (which run
      // in a different injected script) can post the same
      // context for errors routed through MV instead of the
      // window 'error' event — the build-125 session proved a
      // masked Script error can occur with zero errprobe lines.
      try { window.__iosrpgmErrContext = __iosrpgmErrContext; } catch (e) {}
      // Build 126: one-shot 'errprobe armed' line at install
      // (reserved quota) so a later absence of errprobe lines
      // is interpretable — installed-but-silent vs never
      // installed. Plus a 2 s delayed script/crossorigin
      // count: at document-start the page's own scripts may
      // not be parsed yet, so the count is taken once the
      // page has loaded.
      // Build 127: wall-clock ts= (ISO) alongside the
      // performance.now() t=, so the armed line cross-
      // references the native log timestamps; the line also
      // lands in the persistent diagnostics file, which
      // survives the main log rolling off the session start.
      try { send('errprobe', 'errprobe armed ts=' + new Date().toISOString() + ' t=' + Math.round(performance.now()) + 'ms url=' + (location.href || '')); } catch (e) {}
      try {
        setTimeout(function () {
          try {
            var n = 0, cross = 0;
            try {
              var scs = document.scripts;
              if (scs) {
                n = scs.length;
                for (var si = 0; si < scs.length; si++) {
                  try { if (scs[si].getAttribute('crossorigin')) cross++; } catch (e) {}
                }
              }
            } catch (e) {}
            send('errprobe', 'errprobe scripts=' + n + ' crossorigin=' + cross);
          } catch (e) {}
        }, 2000);
      } catch (e) {}
      // Build 126: direct window.onerror handler, chained to
      // any previous one. addEventListener survives a game
      // script assigning window.onerror, but MV routes some
      // errors through the onerror property itself — the
      // build-125 masked error reached the log only via
      // Graphics.printError, never via the listener. The
      // crash watchdog re-asserts this handler if a plugin
      // later replaces it (see GameCrashDiagnostics).
      try {
        var __prevOnError = window.onerror;
        var __iosrpgmOnError = function (msg, src, line, col, err) {
          try { __iosrpgmErrContext('window-onerror', { message: msg, filename: src, lineno: line, colno: col, error: err }); } catch (e) {}
          try { if (typeof __prevOnError === 'function') return __prevOnError.apply(window, arguments); } catch (e) {}
          return false;
        };
        __iosrpgmOnError.__iosrpgmErrOnError = true;
        window.onerror = __iosrpgmOnError;
        window.__iosrpgmErrOnError = __iosrpgmOnError;
      } catch (e) {}
      window.addEventListener('error', function (ev) {
        var msg = ev.message || 'unknown error';
        if (ev.error && ev.error.stack) {
          // Full stack, not just the first line (build 31): a
          // black screen with no named cause needs the call
          // chain, e.g. which plugin's boot code threw. Up to 8
          // frames, one log line, truncated so one error can't
          // eat the log.
          var stack = String(ev.error.stack).split('\\n').slice(0, 8).join(' | ');
          msg += ' | stack: ' + stack;
        }
        if (msg.length > 2000) msg = msg.slice(0, 2000);
        // Build 52: share the dedupe key with the crash script's
        // error hooks (catchException / onError / printError) so
        // one error is posted once across all four hooks. If the
        // crash script already posted this message in the last
        // 2 s, skip the post (the fetch + drill state below still
        // run — the fetch dedupes by stack). Otherwise record the
        // key so the hooks can dedupe against this post.
        var skipPost = false;
        try {
          var pk = window.__iosrpgmErrorPostedKey;
          var pa = window.__iosrpgmErrorPostedAt || 0;
          var em = ev.message || 'unknown error';
          if (pk && (Date.now() - pa) < 2000 && (pk === em || pk.indexOf(em) >= 0 || em.indexOf(pk) >= 0)) skipPost = true;
        } catch (e) {}
        if (!skipPost) {
          send('error', msg, ev.filename || '', ev.lineno || 0);
          try { window.__iosrpgmErrorPostedKey = ev.message || 'unknown error'; window.__iosrpgmErrorPostedAt = Date.now(); } catch (e) {}
        }
        // Build 125: masked errors carry no stack, so log the
        // context at the moment it fires (scene, recent URLs,
        // input state) on the reserved 'errprobe' quota — even
        // when the error line itself was deduped above.
        try { __iosrpgmErrContext('window-error', ev); } catch (e) {}
        // Build 51: uncaught errors never reach
        // SceneManager.catchException, so fire the on-error
        // file-lines fetch + drill state here too (the crash
        // script exposes both; no-op when it hasn't run yet).
        try {
          if (ev.error && ev.error.stack) {
            if (typeof window.__iosrpgmFetchCrashLines === 'function') window.__iosrpgmFetchCrashLines(String(ev.error.stack));
            if (typeof window.__iosrpgmLogDrillState === 'function') window.__iosrpgmLogDrillState('crashdiag');
          }
        } catch (e) {}
        // Build 56: a "Failed to load" that reaches window.onerror
        // (and never passes postErrorMessage) still gets diagnosed.
        try {
          var fm2 = String(ev.message || '').match(/Failed to load:\\s*(.+)$/);
          if (fm2 && fm2[1] && typeof window.__iosrpgmDiagnoseFailedImage === 'function') window.__iosrpgmDiagnoseFailedImage(fm2[1]);
        } catch (e) {}
      });
      // Build 128: capture-phase error listener. Resource
      // errors (script/img/link) never reach the bubble
      // listener with a message, and the masked load-time
      // "Script error." (build 127: t=14-73ms, scene none,
      // file/line 0) fires before any game script loads —
      // possibly from an injected script or a cross-origin
      // resource. In capture phase event.target is the
      // failing element: log its tagName/src/href, plus the
      // error stack, currentScript, location, readyState
      // and origin, on the reserved 'errprobe' quota.
      // Capped at 10/session (a run of missing images must
      // not eat the quota). The bubble listener below still
      // posts the errctx for window errors; this line is
      // the extra element-level evidence.
      var captureErrLogs = 0;
      window.addEventListener('error', function (ev) {
        try {
          if (captureErrLogs >= 10) return;
          captureErrLogs++;
          var tgt = ev.target || null;
          var tag = '', tsrc = '';
          try {
            if (tgt) {
              tag = tgt.tagName || '';
              tsrc = tgt.src || tgt.href || '';
            }
          } catch (e) {}
          var stk = '';
          try {
            if (ev.error && ev.error.stack) stk = ' stack: ' + String(ev.error.stack).split('\n').slice(0, 8).join(' | ');
          } catch (e) {}
          var cs = '';
          try { if (document.currentScript && document.currentScript.src) cs = document.currentScript.src; } catch (e) {}
          var cmsg = 'errcapture tag=' + tag + ' src=' + tsrc + ' msg=' + (ev.message || '') +
            ' file=' + (ev.filename || '') + ' line=' + (ev.lineno || 0) + ' col=' + (ev.colno || 0) +
            ' currentScript=' + cs + ' href=' + (location.href || '') +
            ' readyState=' + (document.readyState || '') + ' origin=' + (window.origin || '') + stk;
          if (cmsg.length > 2000) cmsg = cmsg.slice(0, 2000);
          send('errprobe', cmsg, '', 0);
        } catch (e) {}
      }, true);
      window.addEventListener('unhandledrejection', function (ev) {
        var reason = ev.reason;
        var msg = 'unhandled promise rejection: ';
        try { msg += (typeof reason === 'string') ? reason : JSON.stringify(reason); }
        catch (e) { msg += String(reason); }
        send('error', msg, '', 0);
        // Build 125: context for the rejection, same as errors.
        try { __iosrpgmErrContext('unhandledrejection', null); } catch (e) {}
      });
      function wrap(name, kind) {
        var orig = console[name];
        console[name] = function () {
          try {
            var parts = [];
            for (var i = 0; i < arguments.length; i++) {
              var a = arguments[i];
              try { parts.push(typeof a === 'string' ? a : JSON.stringify(a)); }
              catch (e) { parts.push(String(a)); }
            }
            var joined = parts.join(' ');
            // Build 51: the catchException wrapper (GameCrashDiagnostics)
            // already posted this exact stack with its name+message as
            // kind 'error' — MV's catchException calls console.error
            // (e.stack) right after, and posting it again would put a
            // second ~60-line copy in the error ring and evict the
            // message line (the ring keeps the last 100 lines). Skip
            // the duplicate; the original console.error still runs.
            var dup = false;
            try {
              dup = (kind === 'console.error' &&
                typeof window.__iosrpgmCaughtStack === 'string' &&
                window.__iosrpgmCaughtStack !== '' &&
                joined === window.__iosrpgmCaughtStack);
            } catch (e) {}
            if (!dup) send(kind, joined, '', 0);
            // Build 52: the console.error backstop — YEP's driver
            // catches the error and its only trace is
            // console.error(e.stack), which never reaches
            // catchException or the window 'error' listener. When
            // console.error is called with a stack-like string
            // (contains ".js:<digits>:" frames) or an argument
            // with a .stack string, fire the crash-lines fetch
            // with the stack text — the path errors demonstrably
            // take. Runs even when the post above was skipped as
            // a duplicate (the fetch dedupes identical stacks in
            // JS), so a message-only dedupe can never lose the
            // lines. The lines arrive as kind 'crashdiag' (ring).
            if (kind === 'console.error') {
              // Build 125: MV's onError prints a masked error as
              // console.error('Script error.') — the only trace
              // the error leaves. Log the context for it.
              try { if (joined === 'Script error.' || joined.indexOf('Script error.') === 0) __iosrpgmErrContext('console-error', null); } catch (e) {}
              try {
                var stackText = '';
                if (/\\.js:\\d+:/.test(joined)) stackText = joined;
                else {
                  for (var si = 0; si < arguments.length; si++) {
                    var sa = arguments[si];
                    if (sa && typeof sa.stack === 'string' && sa.stack) { stackText = sa.stack; break; }
                  }
                }
                if (stackText && typeof window.__iosrpgmFetchCrashLines === 'function') window.__iosrpgmFetchCrashLines(stackText);
                // Build 56: a "Failed to load" printed via
                // console.error (YEP's driver's only trace) also
                // gets diagnosed — the isReady wrap is the primary
                // trigger, this is the backstop.
                try {
                  var fm3 = joined.match(/Failed to load:\\s*(.+)/);
                  if (fm3 && fm3[1] && typeof window.__iosrpgmDiagnoseFailedImage === 'function') window.__iosrpgmDiagnoseFailedImage(fm3[1]);
                } catch (e3) {}
              } catch (e2) {}
            }
          } catch (e) {}
          orig.apply(console, arguments);
        };
      }
      wrap('error', 'console.error');
      wrap('warn', 'console.warn');
      // Video: a title movie's play() promise rejects when WebKit
      // can't decode the codec (e.g. .webm/VP8 on iOS) — the
      // game's own inline-video library swallows it, so the only
      // trace was an "unhandled promise rejection" with no file
      // name. Report the failing video's src + error name, and
      // capture-phase media load errors (a <video>/<audio> load
      // error doesn't bubble to window, so the listener above
      // never sees it).
      try {
        var _play = HTMLMediaElement.prototype.play;
        HTMLMediaElement.prototype.play = function () {
          var el = this;
          var p = _play.call(this);
          if (p && p.catch) {
            p.catch(function (e) {
              send('error', 'media play() rejected for ' + (el.currentSrc || el.src || '(no src)') + ': ' + (e && e.name ? e.name : String(e)), '', 0);
            });
          }
          return p;
        };
      } catch (e) {}
      window.addEventListener('error', function (ev) {
        var t = ev.target;
        if (t && (t.tagName === 'VIDEO' || t.tagName === 'AUDIO' || t.tagName === 'SOURCE')) {
          send('error', 'media failed to load: ' + (t.currentSrc || t.src || ''), '', 0);
        }
      }, true);
      // Resource load failures (build 31): a <img>/<script>/
      // <link> that 404s fires an error event on the element
      // that does NOT bubble to window, so the listener above
      // never sees it. Capture-phase catches it. (VIDEO/AUDIO/
      // SOURCE are handled by the listener just above.)
      window.addEventListener('error', function (ev) {
        var t = ev.target;
        if (t && t !== window && (t.tagName === 'IMG' || t.tagName === 'SCRIPT' || t.tagName === 'LINK')) {
          send('error', 'resource failed to load: ' + t.tagName + ' ' + (t.src || t.href || ''), '', 0);
        }
      }, true);
      // Failed network requests (build 31): the engine loads
      // its data/*.json and images through XHR, so a missing or
      // broken data file shows here even when the server log is
      // out of reach. Only failures are reported, and the Swift
      // side dedupes repeats. Listeners only — the request and
      // its response are never touched.
      try {
        var _open = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function (method, url) {
          try { this._iosrpgmMethod = String(method); this._iosrpgmUrl = String(url); } catch (e) {}
          try { __iosrpgmNoteUrl(url); } catch (e) {} // Build 125: last-URL ring.
          return _open.apply(this, arguments);
        };
        var _send = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.send = function () {
          var xhr = this;
          try {
            xhr.addEventListener('load', function () {
              try {
                if (xhr.status >= 400) {
                  send('error', 'load failed: ' + (xhr._iosrpgmMethod || 'GET') + ' ' + (xhr._iosrpgmUrl || '') + ' -> HTTP ' + xhr.status, '', 0);
                }
              } catch (e) {}
            });
            xhr.addEventListener('error', function () {
              try { send('error', 'load failed: ' + (xhr._iosrpgmMethod || 'GET') + ' ' + (xhr._iosrpgmUrl || '') + ' -> network error', '', 0); } catch (e) {}
            });
          } catch (e) {}
          return _send.apply(this, arguments);
        };
      } catch (e) {}
      try {
        if (window.fetch) {
          var _fetch = window.fetch;
          window.fetch = function () {
            var url = '';
            try { url = (typeof arguments[0] === 'string') ? arguments[0] : (arguments[0] && arguments[0].url ? String(arguments[0].url) : ''); } catch (e) {}
            try { __iosrpgmNoteUrl(url); } catch (e) {} // Build 125: last-URL ring.
            return _fetch.apply(this, arguments).then(function (resp) {
              try {
                if (resp && !resp.ok) send('error', 'load failed: fetch ' + url + ' -> HTTP ' + resp.status, '', 0);
              } catch (e) {}
              return resp;
            }, function (err) {
              try { send('error', 'load failed: fetch ' + url + ' -> network error', '', 0); } catch (e) {}
              throw err;
            });
          };
        }
      } catch (e) {}
    })();
    """

    /// The Swift side of the "rpgConsole" message handler. Only logs
    /// to DebugLog — it never touches the game. Capped at 150 forwarded
    /// messages per player session so a chatty game cannot flood the
    /// log; when the cap is hit it says so once and then stays silent.
    /// (Build 35: raised from 50 — the crash file-lines diagnostic
    /// alone is ~24 messages, and the crash-context block must never
    /// be dropped by the cap. The debug log itself holds 2000 lines,
    /// so 150 JS messages still leaves ample room.)
    /// Build 62: kind 'choice' messages get a reserved quota
    /// (choiceMessageQuota) that survives the general cap — see
    /// RPGConsoleHandler.userContentController.
    static let maxMessagesPerSession = 150
    static let choiceMessageQuota = 40
    /// Build 118b: reserved quota for kind "scenedump" (scene bitmap
    /// diagnostic). The 150-message cap is spent by boot-time crash
    /// dumps before the title scene, so the build 117/118 dump lines
    /// never reached the log. Same floor-not-second-cap semantics as
    /// choice lines.
    static let sceneDumpMessageQuota = 60
    /// Build 122: reserved quota for kind "ttgprobe" (Drill title
    /// animation probe). Same floor-not-second-cap semantics as
    /// the scenedump quota: the two probe lines fire minutes
    /// after boot, long after the 150-message cap is spent.
    static let ttgProbeMessageQuota = 20
    /// Build 125: reserved quota for kind "errprobe" (masked-error
    /// context: scene, last URLs, input state, timestamp). The
    /// masked "Script error." fires minutes after boot, long after
    /// the 150-message cap is spent — without this, the context
    /// lines would never reach the log. Same floor-not-second-cap
    /// semantics as the scenedump/ttgprobe quotas.
    static let errProbeMessageQuota = 40
    /// Build 126: reserved quota for kind "evictlog" (every
    /// evict/clear URL + path + scene, and the eviction
    /// context line). The build-125 tilesets were emptied by a
    /// path the 15-cap non-seq log never named, so every clear
    /// now logs — a bulk eviction is ~100 lines, hence the
    /// larger quota. Same floor-not-second-cap semantics.
    static let evictMessageQuota = 120
    /// Build 127: reserved quota for kind "tileset" (once-per-
    /// map current-tileset state lines at +2s/+6s). Same
    /// floor-not-second-cap semantics as the other diagnostic
    /// kinds.
    static let tilesetMessageQuota = 40
    /// Build 134: reserved quota for kind "scenehook"
    /// (scene-transition + menu-load hook lines: before/
    /// after push/goto/pop, burst end, menu create/start/
    /// terminate begin/end, install line). The build-133
    /// hooks rode kind "memory" and never survived — only
    /// the exit-flush repeat summary of `menu create begin`
    /// x16 appeared, with no end, no before/after-push, no
    /// burst end. Same floor-not-second-cap semantics as
    /// the other diagnostic kinds.
    static let sceneHookMessageQuota = 60
    /// Build 122: total budget for kind "crashdiag" source-code
    /// dumps in the MAIN log. The build 121 log proved ~130 of
    /// the 150-message session cap was spent by crashdiag file
    /// lines (MOG function bodies, per-error stack lines, Drill
    /// state) before the title scene — starving every later
    /// diagnostic. Crashdiag lines still ride the 100-line error
    /// ring (written before this cap), so the first error's
    /// lines survive there; the main log keeps only the first
    /// 20. Crashdiag never counts toward `forwarded`, so it
    /// can no longer eat the session budget.
    static let crashdiagMessageQuota = 20
    /// Build 133, item 4: native ring-buffer capacity — the
    /// last N first-occurrence JS lines received, kept for
    /// the termination report. 50 lines cover the ~2 s
    /// before a kill at the game's chatty peak, and cost
    /// nothing (short strings, dropped oldest-first).
    static let jsRingCapacity = 50
}

final class RPGConsoleHandler: NSObject, WKScriptMessageHandler {
    private var forwarded = 0
    private var capLogged = false
    /// Build 62: how many kind 'choice' messages have been
    /// forwarded to the debug log this session (counted both
    /// before and after the general cap is hit). The choice
    /// quota is a floor, not a second cap: choice lines keep
    /// flowing after the 150-message cap until this reaches
    /// GameConsole.choiceMessageQuota.
    private var choiceForwarded = 0
    private var sceneDumpForwarded = 0
    private var ttgProbeForwarded = 0
    private var errProbeForwarded = 0
    private var evictForwarded = 0
    private var tilesetForwarded = 0
    private var crashdiagForwarded = 0
    /// Build 134: how many kind 'scenehook' messages have
    /// been forwarded (same floor semantics as the other
    /// reserved quotas above).
    private var sceneHookForwarded = 0
    /// Build 127: first-occurrence errprobe lines this session
    /// (post-dedupe, so one entry per distinct line), capped at
    /// the errprobe quota. Re-emitted into the main log at exit
    /// by flushErrprobeReplay() and also written to the
    /// persistent diagnostics file as they arrive — the build
    /// 126 session proved real-time errprobe lines roll off
    /// the 2000-line main log before the retained window starts.
    private(set) var errprobeLines: [String] = []
    /// Build 137 (Claude item 6): the ring lines carried
    /// only the report-print time, so their original event
    /// times were lost (build-138 handoff: "do not read it
    /// as sweep was running at 21:11:59.4"). Stamp each
    /// line with its receipt time at append.
    private static let jsRingDateFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    /// Build 133, item 4: the last 50 first-occurrence JS
    /// lines received (any kind), oldest first. Flushed
    /// into the termination report on
    /// webContentProcessDidTerminate (see
    /// GameMemoryDiagnostics.terminationLines) — the build
    /// 132 kill had no JS line in the last 3 s because the
    /// 150-message session cap had been spent long before,
    /// not because the game was silent. The ring is fed
    /// after dedupe (repeats add nothing) and before every
    /// quota/cap branch, so lines that never reach the main
    /// log are still kept. Never cleared mid-session; a
    /// reload starts a fresh handler. Build 137: each line
    /// is prefixed with its receipt timestamp (see
    /// jsRingDateFormatter above).
    private(set) var lastJSLines: [String] = []
    /// Called for every JS error whose source is a plugin file
    /// (js/plugins/<Name>.js), with the plugin file name and the
    /// error text — build 27's runtime detection. The player
    /// decides whether it happened during load and records it; the
    /// handler itself never touches the game. Fired before the
    /// dedupe/cap below, so the first occurrence of each error is
    /// always seen even when the log is full.
    var onPluginError: ((String, String) -> Void)?
    /// Called for boot-diagnostic messages that name the current
    /// scene ("boot state: scene=..." / "boot scene: ... -> ..."),
    /// with the scene name and the raw message text — build 38's
    /// memory diagnostics need the last scene (and last boot-state
    /// lines) when the web content process dies, and a dead process
    /// cannot be asked. The player records them; the handler itself
    /// never touches the game. Fired before the dedupe/cap below,
    /// so the latest scene is always seen even when the log is full.
    var onBootState: ((String, String) -> Void)?

    /// Called for the save backend (build 40): the JS shim
    /// posts kind 'save' with a JSON body
    /// `{op: "set"|"remove", key: "RPG FileN", value: "..."}`
    /// whenever the game saves or deletes a slot. Native
    /// writes (or deletes) the profile file immediately, so
    /// a crash cannot lose the save. This is a CONTROL
    /// channel, not a log line: it bypasses the dedupe and
    /// the session cap entirely, and the value is NEVER
    /// logged (it is the save data itself, up to ~300 KB).
    var onSave: ((String, String, String) -> Void)?

    /// The scene named by a boot-diagnostic line, or nil when the
    /// line names none. "boot state: scene=Scene_Map ..." →
    /// "Scene_Map"; "boot scene: Scene_Title -> Scene_Map" →
    /// "Scene_Map" (the target). "boot still waiting ..." and
    /// "boot scene push: ... + ..." name no scene and return nil.
    private static func scene(fromBootLine text: String) -> String? {
        if let range = text.range(of: "scene=") {
            let rest = text[range.upperBound...]
            return rest.split(separator: " ", maxSplits: 1).first.map(String.init)
        }
        if text.hasPrefix("boot scene: "), let arrow = text.range(of: " -> ") {
            let target = String(text[arrow.upperBound...]).trimmingCharacters(in: .whitespaces)
            return target.isEmpty ? nil : target
        }
        return nil
    }
    /// Identical JS messages already logged once this session, with
    /// the log line they produced and how many times each repeated.
    /// A game can throw the same error every frame — without this,
    /// repeats ate the 50-message cap and drowned the log. Repeats
    /// are counted, not re-logged; totals are flushed in
    /// flushRepeatSummary() when the player closes.
    private var seen: [String: (count: Int, line: String)] = [:]

    /// Build 50 — the error ring (see DebugLog.logError): how many
    /// DISTINCT js errors / console.errors this session produced,
    /// and the first one's full log line. Fed by
    /// userContentController below; read by
    /// GamePlayer.logErrorSummary() at player exit, so the count +
    /// first error land at the END of the main log where the
    /// 2000-line cap cannot evict them. Repeats do not count (the
    /// dedupe above already returned for them).
    private(set) var errorCount = 0
    private(set) var firstErrorLine: String?

    /// The plugin file behind a JS error's source URL, or nil when
    /// the error didn't come from a plugin (engine files, libs,
    /// inline code). "http://127.0.0.1:8123/js/plugins/Foo.js" →
    /// "Foo.js". Build 27: only js/plugins files count — an error
    /// in rpg_core.js or iphone-inline-video is the engine's or the
    /// game's, not one plugin's.
    private static func pluginFileName(from source: String) -> String? {
        guard source.contains("/js/plugins/"), source.hasSuffix(".js"),
              let url = URL(string: source) else { return nil }
        let file = url.lastPathComponent
        return file.isEmpty ? nil : file
    }

    /// Log one summary line per repeated JS message, so the counts
    /// aren't lost. Called when the player closes.
    func flushRepeatSummary() {
        for (_, entry) in seen where entry.count > 1 {
            DebugLog.log("\(entry.line) (x\(entry.count) total — repeats suppressed)")
        }
        seen.removeAll()
    }

    /// Build 127: re-emit the session's first-occurrence
    /// errprobe lines into the main log at exit (called from
    /// GamePlayer.logErrprobeReplay, after the error summary).
    /// A "none" line proves the replay ran and no errprobe
    /// fired this session.
    func flushErrprobeReplay() {
        if errprobeLines.isEmpty {
            DebugLog.log("errprobe replay: none this session")
        } else {
            for line in errprobeLines {
                DebugLog.log("errprobe replay: \(line)")
            }
        }
        errprobeLines.removeAll()
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "rpgConsole" else { return }
        guard let body = message.body as? [String: Any] else { return }
        let kind = body["kind"] as? String ?? "error"
        let text = body["message"] as? String ?? ""
        let source = body["source"] as? String ?? ""
        let line = body["line"] as? Int ?? 0
        // Plugin load errors (build 27): the source is the full
        // script URL, e.g. http://127.0.0.1:8123/js/plugins/
        // Irina_ActionCutins.js. Only real errors, never warnings.
        if kind == "error", let file = Self.pluginFileName(from: source) {
            onPluginError?(file, text)
        }
        // Build 38: boot-diagnostic scene lines feed the memory
        // diagnostics' last-scene record (see onBootState above).
        if kind == "boot", let scene = Self.scene(fromBootLine: text) {
            onBootState?(scene, text)
        }
        // Build 40: save-backend persist channel. Handled before
        // the dedupe/cap and never logged — the value is save
        // data, and a save must never be dropped by a full log.
        if kind == "save" {
            if let data = text.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let op = json["op"] as? String, let key = json["key"] as? String {
                onSave?(op, key, json["value"] as? String ?? "")
            }
            return
        }
        var location = ""
        if !source.isEmpty {
            location = " (\(source)" + (line > 0 ? ":\(line)" : "") + ")"
        }
        let logLine = "js \(kind): \(text)\(location)"
        // Dedupe on kind + location + the start of the message, so
        // repeats don't consume the cap or flood the log.
        // Build 109: kind "memory" lines key on the FULL text.
        // The 120-char prefix merged re-fetch lines whose URLs
        // differ only by frame-number digits past char 120, so a
        // whole sequence read as one frame re-fetched 177 times
        // (Claude's design review, point 6). Exact URLs now count
        // separately; identical lines still dedupe.
        let key = kind == "memory"
            ? "\(kind)|\(source)|\(line)|\(text)"
            : "\(kind)|\(source)|\(line)|\(text.prefix(120))"
        if var entry = seen[key] {
            entry.count += 1
            seen[key] = entry
            return
        }
        seen[key] = (count: 1, line: logLine)
        // Build 133, item 4: feed the ring buffer (see the
        // property comment) — first occurrences only, every
        // kind, before any quota/cap branch below. Build 137:
        // prefix the receipt timestamp so the termination
        // report shows when each line actually arrived.
        lastJSLines.append("[\(RPGConsoleHandler.jsRingDateFormatter.string(from: Date()))] \(logLine)")
        if lastJSLines.count > GameConsole.jsRingCapacity {
            lastJSLines.removeFirst(lastJSLines.count - GameConsole.jsRingCapacity)
        }
        // Build 127: persistent diagnostics file — first-
        // occurrence lines of kinds errprobe, evictlog and
        // tileset ALSO go to Documents/iOSRPGM-diagnostics.log
        // (non-rolling, one file per session). Written here,
        // before the 150-message session cap below, so the cap
        // can never eat them; the dedupe above already ensures
        // only first occurrences land here. Errprobe lines are
        // also stored for the exit replay (flushErrprobeReplay).
        // Build 134: kind "scenehook" joins them — the
        // build-133 hook lines proved the main log alone
        // cannot be trusted for transition evidence.
        if kind == "errprobe" || kind == "evictlog" || kind == "tileset" || kind == "scenehook" {
            DebugLog.logDiag(logLine)
        }
        if kind == "errprobe", errprobeLines.count < GameConsole.errProbeMessageQuota {
            errprobeLines.append(logLine)
        }
        // Build 50 — the error ring: every FIRST occurrence of a
        // JS error / console.error ALSO goes to
        // Documents/iOSRPGM-errors.log (capped at 100 lines,
        // never evicted by the main log's 2000-line cap), so the
        // exact message survives a play session — build 49's
        // EventMutiSwitch error was evicted before Jose sent the
        // log. Written BEFORE the 150-message session cap below,
        // so errors are kept even when the cap is hit; repeats
        // are not re-written (the dedupe above already returned
        // for them). Warnings and diagnostic kinds are not
        // errors and stay out of the ring. Build 51: kind
        // 'crashdiag' (the on-error plugin lines + Drill state
        // from the catchException wrapper) rides the ring too —
        // they belong next to the error — but does NOT count as
        // an error and never becomes the first-error line.
        // Build 59: the choice pixel verdict ('choice pixels:'
        // lines — render truth + readPixels drawn / NOTHING
        // DRAWN) rides the ring too. It is the only evidence
        // that proves whether the Drill buttons actually draw,
        // and the build 58 session proved it is otherwise
        // lost twice over: the 150-message cap dropped it
        // (cap hit at 07:27:06, the choice opened after), and
        // the 2000-line main-log cap evicts it under the
        // image-serve flood. Pixel lines do NOT count as
        // errors and never become the first-error line — the
        // ring is their carrier, not their verdict.
        // Build 60: the choice watcher install line ('choice
        // install:' — one line per boot) rides the ring too,
        // so a future log proves whether the watcher was
        // installed even when the debug log is capped or
        // evicted. It also does NOT count as an error.
        // Build 62: the fade-sprite discriminator line
        // ('choice fade:' — brightness, fade-sprite opacity,
        // picture-area and fade display-list indices at choice
        // open) rides the ring too, for the same reason: it is
        // the one line that proves the occlusion mechanism on
        // device, and it must survive the cap and the eviction.
        // It also does NOT count as an error.
        let isPixelLine = kind == "choice" && text.hasPrefix("choice pixels:")
        let isInstallLine = kind == "choice" && text.hasPrefix("choice install:")
        let isFadeLine = kind == "choice" && text.hasPrefix("choice fade:")
        if kind == "error" || kind == "console.error" || kind == "crashdiag" || isPixelLine || isInstallLine || isFadeLine {
            DebugLog.logError(logLine)
            if kind != "crashdiag" && !isPixelLine && !isInstallLine && !isFadeLine {
                errorCount += 1
                if firstErrorLine == nil { firstErrorLine = logLine }
            }
        }
        // Build 122: crashdiag source dumps get their own small
        // main-log budget and never count toward `forwarded`
        // (see GameConsole.crashdiagMessageQuota). The ring write
        // above already preserved them; this only bounds what
        // the main log carries.
        if kind == "crashdiag" {
            if crashdiagForwarded < GameConsole.crashdiagMessageQuota {
                crashdiagForwarded += 1
                DebugLog.log(logLine)
            }
            return
        }
        if forwarded >= GameConsole.maxMessagesPerSession {
            // Build 62: per-category quota for choice
            // diagnostics. The 150-message session cap is
            // shared by every JS message, and the build 58/59
            // sessions proved a chatty game can hit it before
            // a choice even opens — starving every choice
            // line after it. Kind 'choice' messages get a
            // reserved quota (40) that survives the general
            // cap: once the cap is hit, choice lines keep
            // flowing until the quota is spent, so the
            // discriminator, the pixel verdict and the
            // fallback lines can never be silenced by the cap.
            // Choice lines also count toward `forwarded` while
            // the cap is not yet hit, so the quota is a floor
            // (at least 40 choice lines per session), not a
            // second cap — the session total can reach
            // 150 + 40 lines, well inside the 2000-line log.
            if kind == "scenedump" && sceneDumpForwarded < GameConsole.sceneDumpMessageQuota {
                sceneDumpForwarded += 1
                DebugLog.log(logLine)
                return
            }
            if kind == "ttgprobe" && ttgProbeForwarded < GameConsole.ttgProbeMessageQuota {
                ttgProbeForwarded += 1
                DebugLog.log(logLine)
                return
            }
            if kind == "errprobe" && errProbeForwarded < GameConsole.errProbeMessageQuota {
                errProbeForwarded += 1
                DebugLog.log(logLine)
                return
            }
            if kind == "evictlog" && evictForwarded < GameConsole.evictMessageQuota {
                evictForwarded += 1
                DebugLog.log(logLine)
                return
            }
            if kind == "tileset" && tilesetForwarded < GameConsole.tilesetMessageQuota {
                tilesetForwarded += 1
                DebugLog.log(logLine)
                return
            }
            if kind == "scenehook" && sceneHookForwarded < GameConsole.sceneHookMessageQuota {
                sceneHookForwarded += 1
                DebugLog.log(logLine)
                return
            }
            if kind == "choice" && choiceForwarded < GameConsole.choiceMessageQuota {
                choiceForwarded += 1
                DebugLog.log(logLine)
                return
            }
            if !capLogged {
                capLogged = true
                DebugLog.log("js log cap reached (\(GameConsole.maxMessagesPerSession)) — further JS messages dropped")
            }
            return
        }
        forwarded += 1
        if kind == "choice" { choiceForwarded += 1 }
        if kind == "ttgprobe" { ttgProbeForwarded += 1 }
        if kind == "errprobe" { errProbeForwarded += 1 }
        if kind == "evictlog" { evictForwarded += 1 }
        if kind == "tileset" { tilesetForwarded += 1 }
        if kind == "scenehook" { sceneHookForwarded += 1 }
        DebugLog.log(logLine)
    }
}

enum GameInput {
    /// Injected once, at document start, into every game page. Defines
    /// `window.__rpgInput(name, down)`; the Swift side calls it through
    /// `evaluateJavaScript` with the button's own name (`ok`, `cancel`,
    /// `menu`, …) — not the RPG Maker Input name, because Cancel and
    /// Menu both feed the engine's `escape` action yet need different
    /// keyCodes (X 88 vs Esc 27). Safe to call before the game has
    /// booted: the Input write is guarded, and the event dispatch is
    /// harmless.
    static let bridgeScript = """
    (function () {
      var codes = { up: 38, down: 40, left: 37, right: 39, ok: 13, cancel: 88, menu: 27, shift: 16, pageUp: 33, pageDown: 34 };
      var inputNames = { cancel: 'escape', menu: 'escape', pageUp: 'pageup', pageDown: 'pagedown' };
      window.__rpgInput = function (name, down) {
        var code = codes[name];
        if (!code) return;
        try {
          var type = down ? 'keydown' : 'keyup';
          var ev = new KeyboardEvent(type, { bubbles: true, cancelable: true });
          try { Object.defineProperty(ev, 'keyCode', { value: code }); } catch (e) {}
          try { Object.defineProperty(ev, 'which', { value: code }); } catch (e) {}
          // Native game keys (pad / controller): the key remap
          // below must ignore these — they already carry the
          // action's own keyCode, and remapping them would turn a
          // Cancel press into whatever the Cancel key is bound to.
          try { Object.defineProperty(ev, '__rpgNative', { value: true }); } catch (e) {}
          window.dispatchEvent(ev);
          document.dispatchEvent(ev);
        } catch (e) {}
        try {
          if (window.Input && window.Input._currentState) {
            window.Input._currentState[inputNames[name] || name] = !!down;
          }
        } catch (e) {}
      };
      // Raw keystrokes from the on-screen keyboard (PlayerOverlay):
      // a letter/digit/space/backspace/return the game listens for
      // directly (e.g. name entry). No Input._currentState write —
      // letters are not game buttons, only keydown/keyup events.
      window.__rpgKey = function (code, down) {
        try {
          var type = down ? 'keydown' : 'keyup';
          var ev = new KeyboardEvent(type, { bubbles: true, cancelable: true });
          try { Object.defineProperty(ev, 'keyCode', { value: code }); } catch (e) {}
          try { Object.defineProperty(ev, 'which', { value: code }); } catch (e) {}
          window.dispatchEvent(ev);
          document.dispatchEvent(ev);
        } catch (e) {}
      };
      // Keybind remap (build 26): the user can bind an action to a
      // different keyboard key than the one the game listens for
      // (e.g. OK on Z instead of Enter, phone on F instead of T).
      // A hardware keyboard's events reach the page directly — the
      // app cannot intercept them in Swift — so the page itself
      // translates: a capture-phase listener on window AND document
      // (registered here, at document start, before any game
      // script attaches its own listeners) rewrites the pressed
      // key's code to the action's native code and suppresses the
      // original, so the game only ever sees the key it expects.
      // The on-screen keyboard's __rpgKey events flow through the
      // same listener, so both keyboards share one translation.
      // Events the app itself dispatched (__rpgInput) carry
      // __rpgNative and are skipped; remapped events carry
      // __rpgRemapped so they are never translated twice (a swap
      // like T<->F would otherwise loop); __rpgRemapHandled stops
      // the same event object being processed twice, once per
      // dispatch target (window, then document).
      window.__rpgKeyRemap = {};
      window.__rpgSetKeyRemap = function (map) {
        window.__rpgKeyRemap = map || {};
      };
      (function () {
        function remap(ev) {
          try {
            if (ev.__rpgNative || ev.__rpgRemapped || ev.__rpgRemapHandled) return;
            try { Object.defineProperty(ev, '__rpgRemapHandled', { value: true }); } catch (e) {}
            var code = ev.keyCode || ev.which;
            var mapped = window.__rpgKeyRemap[code];
            if (!mapped || mapped === code) return;
            ev.stopImmediatePropagation();
            ev.preventDefault();
            var type = ev.type;
            var nev = new KeyboardEvent(type, { bubbles: true, cancelable: true });
            try { Object.defineProperty(nev, 'keyCode', { value: mapped }); } catch (e) {}
            try { Object.defineProperty(nev, 'which', { value: mapped }); } catch (e) {}
            try { Object.defineProperty(nev, '__rpgRemapped', { value: true }); } catch (e) {}
            window.dispatchEvent(nev);
            document.dispatchEvent(nev);
          } catch (e) {}
        }
        window.addEventListener('keydown', remap, true);
        window.addEventListener('keyup', remap, true);
        document.addEventListener('keydown', remap, true);
        document.addEventListener('keyup', remap, true);
      })();
    })();
    """

    /// One call the Swift side makes per press/release. `down: true` on
    /// touch-down / button-down, `down: false` on release — never a
    /// fire-and-forget tap, or a held direction would stick forever.
    static func javaScript(for button: GameInputButton, pressed down: Bool) -> String {
        "__rpgInput('\(button.rawValue)', \(down ? "true" : "false"))"
    }

    /// The same, for a bound action: standard buttons go through
    /// `__rpgInput`, custom letter keys through `__rpgKey` with
    /// their native keyCode.
    static func javaScript(for action: GameAction, pressed down: Bool) -> String {
        switch action {
        case .button(let button):
            return javaScript(for: button, pressed: down)
        case .key(let code):
            return "__rpgKey(\(code), \(down ? "true" : "false"))"
        }
    }

    /// JS that installs the keybind remap table for the current
    /// bindings: `{"70": 84}` means "F triggers the phone key T".
    /// An empty table clears the remap. Safe to call before the
    /// bridge script ran (the `&&` guards it).
    static func remapScript(for bindings: KeyBindings) -> String {
        let pairs = bindings.remapMap
            .map { "\"\($0.key)\": \($0.value)" }
            .sorted()
            .joined(separator: ", ")
        return "window.__rpgSetKeyRemap && window.__rpgSetKeyRemap({\(pairs)})"
    }
}
