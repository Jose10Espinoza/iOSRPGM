import Foundation

/// Crash diagnostics (build 35).
///
/// The problem, read from Jose's 2026-12-08 log
/// (workspace/user/files/Pasted_text.txt) — not guessed:
/// - The game dies in Scene_Boot with RPG Maker's red error
///   screen. The error MESSAGE is empty (both console.error
///   entries go straight to the stack, no message line before
///   them) and the top frame is
///   JB_YEP_BattleAICore_AutoBattleActors.js:27:32, reached
///   through the DataManager.isDatabaseLoaded alias chain
///   (XdRs_GlobalData -> the YEP notetag-processing aliases ->
///   JB:27), called from Scene_Boot.update via the Drill
///   aliases. dbLoaded stays null; the title is never reached.
/// - It crashed in BOTH launches in that log (05:29:41Z and
///   05:29:52Z, build 34), but the 05:13 session the same day
///   (build 33) loaded fine and reached Scene_Title ->
///   Scene_Map. So it is timing/order-dependent, NOT a pure
///   always-throws data bug. Both crashing sessions used save
///   profile "Import Saves"; the working session's profile is
///   unknown — an open question, not a conclusion.
/// - The JB plugin is Yanfly's Actor Auto Battle A.I. (YEP),
///   renamed with a JB_ prefix; the game's file has a DIFFERENT
///   layout from Yanfly's original (whose line 27 would be a
///   help comment), so nothing about line 27 can be guessed from
///   the original. The real file has to be read from the running
///   game — which is what this shim does.
/// - The app's own injected scripts do NOT touch
///   DataManager.isDatabaseLoaded or extractMetadata, and the
///   server serves data/*.json from disk (a truncated file
///   would throw a JSON SyntaxError in onLoad, not in JB:27).
///   An app-side cause is unlikely, but this shim must prove it
///   either way — it never assumes it.
///
/// What the shim does (diagnosis only — it NEVER blocks boot,
/// NEVER changes game behaviour, NEVER patches game files):
/// 1. File-lines diagnostic: at document start it fetches the
///    live game files and logs the exact lines — the JB file's
///    lines 1-60 (reveals line 27 exactly), the
///    rpg_managers.js windows around 1907 / 1973 / 2018 with
///    their enclosing function names, rpg_scenes.js 360-385
///    (line 374 + context), and the first 5 lines of
///    rpg_core.js (MV version, to map line numbers). Build 50
///    adds the Drill files around the EventMutiSwitch error
///    wall's frames (MutiSwitch 190-220 + 305-320, AutoTrigger
///    872-890 + 1245-1260 + 1320-1340) — Drill's source is not
///    published anywhere searchable, so the running game is the
///    only copy. A fetch failure is itself logged as a line.
///    Runs once per player session (sessionStorage flag) so a
///    reload doesn't re-eat the JS-message budget.
/// 2. Log-and-RETHROW wraps on DataManager.isDatabaseLoaded
///    and DataManager.extractMetadata (outermost, guarded
///    against double-wrap). On a throw it logs ONE context
///    block — the error name + message, which $data* globals
///    are null vs loaded, $dataClasses length, and the active
///    save profile — then re-throws, so the game's red error
///    screen still appears exactly as before. This settles
///    data vs race: some $data* null at throw time = the chain
///    ran before the database was ready (a race — some alias
///    processed early); all loaded = a specific data entry
///    (then the file-lines diagnostic names it). It also logs
///    the FIRST isDatabaseLoaded call and whenever the
///    loaded-set changes (a few lines max, not per frame).
///
/// What it deliberately does NOT do: no try/catch that
/// swallows the crash and lets boot continue with partial
/// notetags. Diagnosis first; the remedy decision comes from
/// what the diagnostics show. The remedy for Jose RIGHT NOW
/// (no build needed) is the Plugins manager: turn OFF
/// JB_YEP_BattleAICore_AutoBattleActors and relaunch — it only
/// reads class notetags at boot and drives auto-battle actor
/// decisions in battle, writes NOTHING to saves, and actors
/// with the Auto Battle trait fall back to MV's default
/// auto-battle. See the build 35 report for the full reasoning.
///
/// Posts via the existing `rpgConsole` handler (kind `crash`),
/// so lines appear as `js crash: …` in the debug log. The
/// 50-message-per-session cap in GameConsole was raised to
/// 150 in build 35 partly for this: the file-lines diagnostic
/// alone is ~24 messages, and the crash-context block must
/// never be dropped by the cap.
///
/// Build 51 — REVISED per Claude (2026-12-08 15:47 PST,
/// file workspace/user/files/Claude_load_walk_crash_for_Muse.md):
/// the crash is NOT the Drill global-save file. It is a
/// save-compatibility bug in Drill_EventMutiSwitch, read from
/// the plugin source itself: line 210 does
/// `this._drill_EMS.keys = {}` inside
/// `Game_Event.prototype.drill_EMS_setupMutiSwitch`, and
/// `_drill_EMS` (with `keys` and `locks`) is created in exactly
/// one place — `Game_Character.prototype.initialize` — which
/// JsonEx NEVER calls when restoring a save. A saved Game_Event
/// serialised before the plugin existed has no `_drill_EMS`, so
/// the first `setupPage` after load (when EventAutoTrigger flips
/// a self-switch in a proximity zone) throws
/// `TypeError: undefined is not an object (evaluating
/// 'this._drill_EMS.keys=')`. The fix is the small in-memory
/// guard below (backfill `{ keys: {}, locks: {} }` if missing,
/// then call the original); game files untouched. The earlier
/// global-save theory is dropped: COGS reads localStorage via
/// `drill_COGS_loadFromWebStorage`, a missing value returns
/// `""` and the caller returns `null`, not a throw.
/// (1) The error MESSAGE: a poll-installed wrap on
/// `SceneManager.catchException` posts `e.name + ': ' +
/// e.message` plus the stack as ONE kind 'error' message (so
/// the message is the ring's first line — JavaScriptCore's
/// stack is frames only, no name/message line, which is why
/// the build 50 ring's first line was a stack frame), then
/// fires the on-error diagnostics below, then calls the
/// original — the red error screen still appears exactly as
/// before. The wrapper records the stack in
/// `window.__iosrpgmCaughtStack` so the GameConsole
/// console.error wrapper can skip the duplicate post MV's
/// original makes a moment later (two ~60-line copies would
/// evict the message from the 100-line ring).
/// (2) The plugin-lines diagnostic did NOT survive in the build
/// 50 log: it fires once at document start and the 2000-line
/// main-log cap evicted it before Jose sent the log (the log
/// starts mid-session). It now ALSO fires on every caught error
/// (and every uncaught error via the GameConsole window.onerror
/// hook, which calls the exposed
/// `window.__iosrpgmFetchCrashLines`), parsing the stack's
/// frames and fetching the exact lines around each one, posted
/// as kind 'crashdiag' — which the Swift handler writes to the
/// error ring (build 51), so the lines survive the session. A
/// repeating identical stack is skipped in JS so the fetch
/// never runs every frame.
/// (3) The guard + setupPage wrapper (this build's fix): after
/// plugins load, `drill_EMS_setupMutiSwitch` is wrapped to
/// backfill `_drill_EMS` when a loaded event lacks it, and
/// `Game_Event.prototype.setupPage` is wrapped outermost — on
/// error it logs event id, map id, page index, `typeof
/// this._drill_EMS` and the `_drill_EMS*` keys, then rethrows.
/// No generic backfill (Claude's option B) is built: only if
/// the guard exposes a second crash.
/// (4) Load diagnostics: `DataManager.loadGame` is wrapped to
/// log slot id + header on every Load, and the first
/// `Game_Map.setup` after a load logs the count of
/// `$gameMap.events()` with no `_drill_EMS` plus the total —
/// the on-device check of the old-save theory (imported save:
/// nonzero; fresh in-app save: zero). The flag is cleared by
/// a New Game or a return to the title, so a stale load can
/// never mislabel a later map.
/// (5) Drill key-shape check — SEPARATE from the crash, not
/// its fix: stock MV `webStorageKey("RPG drill_global")`
/// produces `RPG FileRPG drill_global` (the `'RPG File' +
/// savefileId` branch), which is exactly the key the game
/// itself wrote into Profile 1 — so the app's preload sync
/// (which writes profile keys verbatim to localStorage) DOES
/// write the key Drill reads. The drill-state log below
/// confirms it on device: every /drill/i localStorage key
/// with its byte size, whether it decompresses as
/// LZString-Base64 JSON and whether it parses as plain JSON,
/// plus an explicit line when the expected key
/// `RPG FileRPG drill_global` is absent. Runs at document
/// start (once LZString exists) and on every caught error.
enum GameCrashDiagnostics {
    /// Injected at document start, after the boot diagnostics.
    /// It waits for DataManager to exist before wrapping, so it
    /// never runs before the engine it wraps is loaded. The
    /// file-lines fetch runs immediately (the server is already
    /// up — the save-sync preload loaded from it).
    static let script = """
    (function () {
      function send(msg) { sendKind('crash', msg); }
      function sendKind(kind, msg) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: kind, message: String(msg), source: '', line: 0
          });
        } catch (e) {}
      }

      // The save-sync preload page is a blank document from the
      // same origin: diagnostics belong on the game page only.
      var isPreload = false;
      try {
        var p = (window.location && window.location.pathname) || '';
        isPreload = String(p).indexOf('__iosrpgm_preload') >= 0;
      } catch (e) {}
      if (isPreload) return;

      // ---------- file-lines diagnostic ----------
      var FILES = [
        { url: 'js/plugins/JB_YEP_BattleAICore_AutoBattleActors.js', ranges: [[1, 60]] },
        { url: 'js/rpg_managers.js', ranges: [[1899, 1915], [1965, 1981], [2010, 2026]], marks: [1907, 1973, 2018] },
        { url: 'js/rpg_scenes.js', ranges: [[360, 385]] },
        { url: 'js/rpg_core.js', ranges: [[1, 5]] },
        // Build 50 — the EventMutiSwitch error wall: after
        // loading a save and walking a few steps, the game dies
        // with top frame Drill_EventMutiSwitch.js:210:17, via
        // :199:35, Drill_EventAutoTrigger.js:881:33, and a second
        // MutiSwitch frame at :314:28 (plus AutoTrigger
        // :1251:29 / :1329:32 further down the stack). The
        // error MESSAGE was evicted from the build 49 log by the
        // 2000-line cap (the error ring, new in build 50, keeps
        // it now), and Drill's plugin source is not published
        // anywhere searchable — so the app reads the exact lines
        // from the running game itself, the way the JB lines
        // above are read. The next log then names what line 210
        // (and 199 / 314 / 881 / 1251 / 1329) reads, instead of
        // guessing from the stack alone. A game without Drill
        // logs two 404 failure lines — that itself says the
        // game has no Drill plugins.
        { url: 'js/plugins/Drill_EventMutiSwitch.js', ranges: [[190, 220], [305, 320]], marks: [199, 210, 314] },
        { url: 'js/plugins/Drill_EventAutoTrigger.js', ranges: [[872, 890], [1245, 1260], [1320, 1340]], marks: [881, 1251, 1329] }
      ];

      function trunc(s) {
        try {
          s = String(s == null ? '' : s);
          if (s.length > 140) return s.slice(0, 137) + '...';
          return s;
        } catch (e) { return ''; }
      }

      // Nearest enclosing function above line idx (0-based),
      // scanning back up to 60 lines: DataManager.foo = function,
      // function foo(, or Foo.bar = function.
      function enclosingFn(lines, idx) {
        try {
          for (var i = idx; i >= 0 && i > idx - 60; i--) {
            var l = lines[i] || '';
            var m = l.match(/(DataManager\\.[A-Za-z0-9_$]+)\\s*=\\s*function/);
            if (m) return m[1];
            var m2 = l.match(/function\\s+([A-Za-z0-9_$]+)\\s*\\(/);
            if (m2) return m2[1];
            var m3 = l.match(/([A-Za-z0-9_$]+\\.[A-Za-z0-9_$]+)\\s*[:=]\\s*function/);
            if (m3) return m3[1];
          }
        } catch (e) {}
        return '?';
      }

      function logFile(name, text, ranges, marks, sendFn) {
        try {
          var lines = String(text).split('\\n');
          for (var r = 0; r < ranges.length; r++) {
            var a = ranges[r][0], b = ranges[r][1];
            var head = 'crash file ' + name + ' L' + a + '-' + b;
            if (marks) {
              for (var mi = 0; mi < marks.length; mi++) {
                var ml = marks[mi];
                if (ml >= a && ml <= b) head += ' (L' + ml + ' in ' + enclosingFn(lines, ml - 1) + ')';
              }
            }
            sendFn(head + ':');
            for (var s = a; s <= b; s += 6) {
              var e = Math.min(s + 5, b);
              var parts = [];
              for (var ln = s; ln <= e; ln++) {
                var t = (ln - 1 < lines.length) ? lines[ln - 1] : '';
                parts.push(ln + ': ' + trunc(t));
              }
              sendFn('crash file ' + name + ' L' + s + '-' + e + ': ' + parts.join(' | '));
            }
          }
        } catch (e) {}
      }

      function diagDone() {
        try {
          if (window.sessionStorage) {
            return window.sessionStorage.getItem('__iosrpgmCrashDiagDone') === '1';
          }
        } catch (e) {}
        return false;
      }
      function markDiagDone() {
        try { if (window.sessionStorage) window.sessionStorage.setItem('__iosrpgmCrashDiagDone', '1'); } catch (e) {}
      }

      // Fetch the files in order; a failure is logged as a line
      // (that itself is diagnostic) and the rest still run. The
      // done flag is set only when every file came back, so a
      // reload retries a failed fetch.
      if (!diagDone()) {
        (function fetchNext(i, failed) {
          if (i >= FILES.length) { if (!failed) markDiagDone(); return; }
          var f = FILES[i];
          try {
            fetch(f.url).then(function (resp) {
              if (!resp || !resp.ok) {
                send('crash file ' + f.url + ': fetch failed (HTTP ' + (resp ? resp.status : '?') + ')');
                fetchNext(i + 1, true);
                return;
              }
              resp.text().then(function (text) {
                logFile(f.url, text, f.ranges, f.marks, send);
                fetchNext(i + 1, failed);
              });
            }).catch(function (err) {
              send('crash file ' + f.url + ': fetch failed (' + (err && err.message ? err.message : String(err)) + ')');
              fetchNext(i + 1, true);
            });
          } catch (e) {
            send('crash file ' + f.url + ': fetch threw (' + String(e) + ')');
            fetchNext(i + 1, true);
          }
        })(0, false);
      }

      // ---------- on-error file lines (build 51) ----------
      // Why: the build 50 log proved the document-start file-lines
      // diagnostic can be evicted from the 2000-line main log before
      // Jose sends it (the build 50 log starts mid-session), and the
      // error MESSAGE was still missing — MV's catchException calls
      // console.error(e.stack), and JavaScriptCore's stack is frames
      // only, no name/message line. So on every (distinct) caught
      // exception this parses the stack, fetches the exact lines
      // around each frame from the running game, and posts them as
      // kind 'crashdiag' — which the Swift handler also writes to
      // the error ring (build 51), so they survive the session.
      // Fires on EVERY error, not once per session: the
      // sessionStorage done-flag gates only the document-start
      // fetch above. A repeating identical stack is skipped in JS
      // (the Swift dedupe would suppress the re-posts anyway, but
      // the fetch itself must not run every frame).
      var lastErrorStackForDiag = null;
      function parseStackFrames(stack) {
        var frames = [];
        try {
          var re = /(js\\/[^\\s:'"]+\\.js):(\\d+):(\\d+)/g;
          var m, seen = {};
          while ((m = re.exec(String(stack || ''))) !== null) {
            var key = m[1] + ':' + m[2];
            if (seen[key]) continue;
            seen[key] = true;
            frames.push({ url: m[1], line: parseInt(m[2], 10) });
            if (frames.length >= 12) break;
          }
        } catch (e) {}
        return frames;
      }
      function fetchCrashLinesForStack(stack) {
        try {
          if (!stack || stack === lastErrorStackForDiag) return;
          lastErrorStackForDiag = stack;
          var frames = parseStackFrames(stack);
          if (frames.length === 0) {
            sendKind('crashdiag', 'crash lines: no js frames parsed from stack');
            return;
          }
          // Group frames by file (first-appearance order, max 4
          // files); merge each file's frame lines into ±8 ranges.
          var byFile = [], byUrl = {};
          for (var i = 0; i < frames.length; i++) {
            var f = frames[i];
            if (!byUrl[f.url]) { byUrl[f.url] = { url: f.url, lines: [] }; byFile.push(byUrl[f.url]); }
            byUrl[f.url].lines.push(f.line);
          }
          if (byFile.length > 4) byFile = byFile.slice(0, 4);
          var sendDiag = function (msg) { sendKind('crashdiag', msg); };
          (function fetchNextFile(fi) {
            if (fi >= byFile.length) return;
            var entry = byFile[fi];
            var ranges = [], marks = entry.lines.slice();
            var sorted = entry.lines.slice().sort(function (a, b) { return a - b; });
            for (var j = 0; j < sorted.length; j++) {
              var a = Math.max(1, sorted[j] - 8), b = sorted[j] + 8;
              if (ranges.length && a <= ranges[ranges.length - 1][1] + 1) {
                ranges[ranges.length - 1][1] = Math.max(ranges[ranges.length - 1][1], b);
              } else {
                ranges.push([a, b]);
              }
            }
            try {
              fetch(entry.url).then(function (resp) {
                if (!resp || !resp.ok) {
                  sendDiag('crash file ' + entry.url + ': fetch failed (HTTP ' + (resp ? resp.status : '?') + ')');
                  fetchNextFile(fi + 1);
                  return;
                }
                resp.text().then(function (text) {
                  logFile(entry.url, text, ranges, marks, sendDiag);
                  fetchNextFile(fi + 1);
                });
              }).catch(function (err) {
                sendDiag('crash file ' + entry.url + ': fetch failed (' + (err && err.message ? err.message : String(err)) + ')');
                fetchNextFile(fi + 1);
              });
            } catch (e) {
              sendDiag('crash file ' + entry.url + ': fetch threw (' + String(e) + ')');
              fetchNextFile(fi + 1);
            }
          })(0);
        } catch (e) {}
      }

      // ---------- Drill global-save state (build 51) ----------
      // Why: the prime suspect for the load+walk error is Drill's
      // global-save data missing or unreadable in web mode
      // (Drill_CoreOfGlobalSave ON, save/drill_global.rpgsave,
      // poll 10). The preload sync writes the profile's drill keys
      // into localStorage and the exit export writes them back, so
      // they SHOULD round-trip — but the next log must prove what
      // Drill actually sees when it throws, not assume it. This
      // logs every localStorage key matching /drill/i with its byte
      // size, whether it decompresses as LZString-Base64 JSON
      // (what the engine's StorageManager produces) and whether it
      // parses as plain JSON (what a direct JSON.parse reader
      // expects) — the two encodings are mutually exclusive, and
      // which one Drill reads decides whether the sync's
      // plain-JSON -> Base64 normalisation helps or breaks it.
      // No drill keys at all is itself the answer (data missing).
      // Runs at document start (once LZString exists) and again on
      // every caught error, as kind 'crashdiag' so it lands in the
      // error ring next to the throw.
      function logDrillState(kind) {
        try {
          var keys = [];
          try {
            for (var i = 0; i < window.localStorage.length; i++) {
              var k = window.localStorage.key(i);
              if (k && /drill/i.test(k)) keys.push(k);
            }
          } catch (e) {
            sendKind(kind, 'crash drill: localStorage unreadable (' + String(e) + ')');
            return;
          }
          // Separate key-shape check (build 51, revised brief):
          // Drill reads webStorageKey("RPG drill_global") =
          // "RPG FileRPG drill_global" — the key the game itself
          // wrote into Profile 1, and the key the preload sync
          // writes verbatim from the profile file. If it is
          // absent here, Drill's global data silently never loads.
          try {
            if (window.localStorage.getItem('RPG FileRPG drill_global') == null) {
              sendKind(kind, 'crash drill: expected key "RPG FileRPG drill_global" NOT in localStorage (Drill reads webStorageKey("RPG drill_global"))');
            }
          } catch (e) {}
          if (keys.length === 0) {
            sendKind(kind, 'crash drill: no drill keys in localStorage (Drill global data MISSING in this session)');
            return;
          }
          var hasLZ = false;
          try { hasLZ = !!(window.LZString && typeof LZString.decompressFromBase64 === 'function'); } catch (e) {}
          for (var j = 0; j < keys.length; j++) {
            var key = keys[j];
            var raw = '';
            try { raw = String(window.localStorage.getItem(key) || ''); } catch (e) {}
            var lz = hasLZ ? '?' : 'no-LZString';
            if (hasLZ) {
              try {
                var dec = LZString.decompressFromBase64(raw);
                if (dec == null) lz = 'null';
                else if (dec.charAt(0) === '{' || dec.charAt(0) === '[') lz = 'json';
                else lz = 'non-json';
              } catch (e) { lz = 'throw'; }
            }
            var js = '?';
            try { JSON.parse(raw); js = 'json'; } catch (e) { js = 'not-json'; }
            var head = raw.replace(/[\\r\\n]+/g, ' ').slice(0, 60);
            sendKind(kind, 'crash drill: key="' + key + '" bytes=' + raw.length +
              ' lzstring=' + lz + ' jsonparse=' + js + ' head="' + head + '"');
          }
        } catch (e) {}
      }
      // Document-start call: the engine's lz-string.js loads after
      // this document-start script, so poll for LZString (bounded
      // 10 s) before logging — otherwise every value reports
      // no-LZString and the verdict is unreadable.
      (function () {
        var tries = 0;
        var t = setInterval(function () {
          tries++;
          try {
            if ((window.LZString && typeof LZString.decompressFromBase64 === 'function') || tries >= 100) {
              clearInterval(t);
              logDrillState('crash');
            }
          } catch (e) { clearInterval(t); }
        }, 100);
      })();

      // ---------- SceneManager.catchException wrap (build 51) ----------
      // Why: MV's catchException calls console.error(e.stack) — and
      // JavaScriptCore's stack is frames only, no name/message line
      // — so the build 50 error ring's first line was a stack frame
      // and the message is still unknown. This wraps catchException
      // (poll-installed, guarded against double-wrap) and posts
      // e.name + ': ' + e.message plus the stack as ONE kind
      // 'error' message, so the message is the ring's first line;
      // then it fires the on-error file-lines fetch and the Drill
      // state log, and calls the original — the red error screen
      // still appears exactly as before. The wrapper also records
      // the stack in window.__iosrpgmCaughtStack so the
      // GameConsole console.error wrapper can skip the duplicate
      // post MV's original makes a moment later (without the skip
      // the ring would hold two ~60-line copies and the message
      // line would be evicted — the ring keeps the last 100).
      var catchTries = 0;
      var catchTimer = setInterval(function () {
        catchTries++;
        try {
          if (typeof window.SceneManager !== 'undefined' && SceneManager &&
              typeof SceneManager.catchException === 'function') {
            clearInterval(catchTimer);
            if (!SceneManager.catchException.__iosrpgmWrapped) {
              var origCatch = SceneManager.catchException;
              var wrappedCatch = function (e) {
                try {
                  var name = (e && e.name) ? String(e.name) : 'Error';
                  var msg = (e && e.message) ? String(e.message) : String(e);
                  var stack = (e && e.stack) ? String(e.stack) : '';
                  try { window.__iosrpgmCaughtStack = stack; } catch (e2) {}
                  try {
                    window.webkit.messageHandlers.rpgConsole.postMessage({
                      kind: 'error',
                      message: name + ': ' + msg + (stack ? '\\n' + stack : ''),
                      source: '', line: 0
                    });
                  } catch (e2) {}
                  try { fetchCrashLinesForStack(stack); } catch (e2) {}
                  try { logDrillState('crashdiag'); } catch (e2) {}
                } catch (e2) {}
                return origCatch.apply(this, arguments);
              };
              wrappedCatch.__iosrpgmWrapped = true;
              SceneManager.catchException = wrappedCatch;
              send('crash wrap installed: SceneManager.catchException (name+message first, then on-error lines + drill state)');
            }
          } else if (catchTries >= 300) {
            clearInterval(catchTimer);
            send('crash wrap: SceneManager.catchException never appeared after 30s — no message wrap installed');
          }
        } catch (e) { clearInterval(catchTimer); }
      }, 100);

      // ---------- Drill _drill_EMS guard + setupPage wrapper (build 51, revised brief) ----------
      // Root cause (Claude, from the plugin source): line 210 does
      // `this._drill_EMS.keys = {}` inside
      // `Game_Event.prototype.drill_EMS_setupMutiSwitch`, and
      // `_drill_EMS` is created in exactly one place —
      // `Game_Character.prototype.initialize` — which JsonEx never
      // calls when restoring a save. A saved Game_Event serialised
      // before the plugin existed has no `_drill_EMS`, so the first
      // setupPage after load throws. The guard backfills
      // `{ keys: {}, locks: {} }` when missing, then calls the
      // original (which rebuilds `keys` itself; `locks` starts
      // empty, so the worst case is multi-switch locks resetting
      // on old saves). Installed only once Drill's own function
      // exists — polling for it also guarantees the setupPage
      // wrapper below lands OUTERMOST (after Drill's own wrapper),
      // so its catch sees the throw. Never touches game files or
      // saved state: an event that already has `_drill_EMS` is
      // passed through untouched.
      var drillGuardTries = 0;
      var drillGuardTimer = setInterval(function () {
        drillGuardTries++;
        try {
          if (typeof window.Game_Event !== 'undefined' && Game_Event && Game_Event.prototype &&
              typeof Game_Event.prototype.drill_EMS_setupMutiSwitch === 'function') {
            clearInterval(drillGuardTimer);
            if (!Game_Event.prototype.drill_EMS_setupMutiSwitch.__iosrpgmGuarded) {
              var origSetupMuti = Game_Event.prototype.drill_EMS_setupMutiSwitch;
              var guardedSetupMuti = function () {
                try {
                  if (!this._drill_EMS) this._drill_EMS = { keys: {}, locks: {} };
                } catch (e2) {}
                return origSetupMuti.apply(this, arguments);
              };
              guardedSetupMuti.__iosrpgmGuarded = true;
              Game_Event.prototype.drill_EMS_setupMutiSwitch = guardedSetupMuti;
              send('crash guard installed: drill_EMS_setupMutiSwitch backfills _drill_EMS {keys, locks} when a loaded event lacks it');
            }
            if (typeof Game_Event.prototype.setupPage === 'function' &&
                !Game_Event.prototype.setupPage.__iosrpgmWrapped) {
              var origSetupPage = Game_Event.prototype.setupPage;
              var wrappedSetupPage = function () {
                try {
                  return origSetupPage.apply(this, arguments);
                } catch (e) {
                  try {
                    var emsKeys = [];
                    try { for (var k in this) { if (k.indexOf('_drill_EMS') === 0) emsKeys.push(k); } } catch (e2) {}
                    var mapId = '?';
                    try { mapId = (typeof $gameMap !== 'undefined' && $gameMap) ? $gameMap.mapId() : '?'; } catch (e2) {}
                    var pageIdx = '?', properIdx = '?';
                    try { pageIdx = (typeof this._pageIndex !== 'undefined') ? this._pageIndex : '?'; } catch (e2) {}
                    try { properIdx = (typeof this.findProperPageIndex === 'function') ? this.findProperPageIndex() : '?'; } catch (e2) {}
                    sendKind('crashdiag', 'crash setupPage: eventId=' + this._eventId + ' mapId=' + mapId +
                      ' pageIndex=' + pageIdx + ' properPageIndex=' + properIdx +
                      ' typeof _drill_EMS=' + (typeof this._drill_EMS) +
                      ' _drill_EMS keys=[' + emsKeys.join(',') + ']');
                  } catch (e2) {}
                  throw e;
                }
              };
              wrappedSetupPage.__iosrpgmWrapped = true;
              Game_Event.prototype.setupPage = wrappedSetupPage;
              send('crash wrap installed: Game_Event.setupPage (logs event/map/page + _drill_EMS state on error, then rethrows)');
            }
          } else if (drillGuardTries >= 300) {
            clearInterval(drillGuardTimer);
            send('crash guard: drill_EMS_setupMutiSwitch never appeared after 30s — no Drill guard installed (game has no Drill_EventMutiSwitch?)');
          }
        } catch (e) { clearInterval(drillGuardTimer); }
      }, 100);

      // ---------- load + _drill_EMS count diagnostics (build 51, revised brief) ----------
      // The old-save theory needs an on-device check: on every Load,
      // log the slot id + header; at the first Game_Map.setup after
      // a load, log how many $gameMap.events() lack _drill_EMS and
      // the total (imported save: nonzero; fresh in-app save: zero).
      // The flag is set by the loadGame wrap and consumed by the
      // setup wrap; a New Game or a return to the title clears it,
      // so a stale load can never mislabel a later map.
      var lastLoadSlot = null;
      function clearLoadFlag() { lastLoadSlot = null; }
      var loadDiagTries = 0;
      var loadDiagTimer = setInterval(function () {
        loadDiagTries++;
        try {
          if (typeof window.DataManager !== 'undefined' && DataManager &&
              typeof DataManager.loadGame === 'function' &&
              typeof DataManager.setupNewGame === 'function' &&
              typeof window.Game_Map !== 'undefined' && Game_Map && Game_Map.prototype &&
              typeof Game_Map.prototype.setup === 'function' &&
              typeof window.Scene_Title !== 'undefined' && Scene_Title && Scene_Title.prototype &&
              typeof Scene_Title.prototype.start === 'function') {
            clearInterval(loadDiagTimer);
            if (!DataManager.loadGame.__iosrpgmWrapped) {
              var origLoadGame = DataManager.loadGame;
              var wrappedLoadGame = function (savefileId) {
                try {
                  var header = null;
                  try {
                    var gi = DataManager._globalInfo || null;
                    if (gi && gi[savefileId]) header = gi[savefileId];
                  } catch (e2) {}
                  var hText = '(none)';
                  try { hText = header ? JSON.stringify(header).slice(0, 200) : '(none)'; } catch (e2) {}
                  send('crash load: slot=' + savefileId + ' header=' + hText);
                  lastLoadSlot = savefileId;
                } catch (e2) {}
                return origLoadGame.apply(this, arguments);
              };
              wrappedLoadGame.__iosrpgmWrapped = true;
              DataManager.loadGame = wrappedLoadGame;
            }
            if (!DataManager.setupNewGame.__iosrpgmWrapped) {
              var origNewGame = DataManager.setupNewGame;
              var wrappedNewGame = function () {
                try { clearLoadFlag(); } catch (e2) {}
                return origNewGame.apply(this, arguments);
              };
              wrappedNewGame.__iosrpgmWrapped = true;
              DataManager.setupNewGame = wrappedNewGame;
            }
            if (!Game_Map.prototype.setup.__iosrpgmWrapped) {
              var origMapSetup = Game_Map.prototype.setup;
              var wrappedMapSetup = function () {
                var r = origMapSetup.apply(this, arguments);
                try {
                  if (lastLoadSlot !== null && lastLoadSlot !== undefined) {
                    var slot = lastLoadSlot;
                    lastLoadSlot = null;
                    var total = 0, missing = 0, ok = true;
                    try {
                      var evs = (typeof this.events === 'function') ? this.events() : null;
                      if (evs) {
                        total = evs.length;
                        for (var i = 0; i < evs.length; i++) {
                          if (!evs[i] || !evs[i]._drill_EMS) missing++;
                        }
                      } else { ok = false; }
                    } catch (e2) { ok = false; }
                    send('crash load: slot=' + slot + ' map setup: _drill_EMS missing=' + missing + '/' + total +
                      (ok ? '' : ' (events unreadable)') + ' — imported save should show nonzero, fresh in-app save zero');
                  }
                } catch (e2) {}
                return r;
              };
              wrappedMapSetup.__iosrpgmWrapped = true;
              Game_Map.prototype.setup = wrappedMapSetup;
            }
            if (!Scene_Title.prototype.start.__iosrpgmWrapped) {
              var origTitleStart = Scene_Title.prototype.start;
              var wrappedTitleStart = function () {
                try { clearLoadFlag(); } catch (e2) {}
                return origTitleStart.apply(this, arguments);
              };
              wrappedTitleStart.__iosrpgmWrapped = true;
              Scene_Title.prototype.start = wrappedTitleStart;
            }
            send('crash wrap installed: loadGame + Game_Map.setup _drill_EMS count + New Game/title flag clear');
          } else if (loadDiagTries >= 300) {
            clearInterval(loadDiagTimer);
            send('crash wrap: DataManager.loadGame / Game_Map.setup never appeared after 30s — no load diagnostics installed');
          }
        } catch (e) { clearInterval(loadDiagTimer); }
      }, 100);

      // Expose the on-error diagnostics for the GameConsole
      // window.onerror hook (uncaught errors never reach
      // SceneManager.catchException): guarded, never throws.
      try { window.__iosrpgmFetchCrashLines = fetchCrashLinesForStack; } catch (e) {}
      try { window.__iosrpgmLogDrillState = logDrillState; } catch (e) {}

      // ---------- log-and-rethrow wraps ----------
      var DATA_NAMES = ['Actors', 'Classes', 'Skills', 'Items', 'Weapons', 'Armors',
        'Enemies', 'States', 'System', 'MapInfos', 'Map', 'Tilesets',
        'CommonEvents', 'Troops', 'Animations'];

      // Which $data* globals are loaded right now, plus the
      // active save profile (set by native at player creation,
      // same pattern as window.__iosrpgmMp4Movies).
      function dataState() {
        var parts = [];
        for (var i = 0; i < DATA_NAMES.length; i++) {
          var n = DATA_NAMES[i];
          var v = null;
          try { v = window['$data' + n]; } catch (e) {}
          parts.push(n + '=' + (v == null ? 'null' : 'ok'));
        }
        var clsLen = '?';
        try { if (window.$dataClasses) clsLen = String(window.$dataClasses.length); } catch (e) {}
        var profile = '(none)';
        try { if (window.__iosrpgmProfile) profile = String(window.__iosrpgmProfile); } catch (e) {}
        return parts.join(' ') + ' | $dataClasses.length=' + clsLen + ' | profile=' + profile;
      }

      // Short signature of the loaded-set, for change detection.
      function loadedSig() {
        var bits = '';
        for (var i = 0; i < DATA_NAMES.length; i++) {
          var v = null;
          try { v = window['$data' + DATA_NAMES[i]]; } catch (e) {}
          bits += (v == null ? '0' : '1');
        }
        return bits;
      }

      function crashLine(e, where) {
        var name = '?', msg = '';
        try { name = (e && e.name) ? e.name : 'Error'; } catch (e2) {}
        try { msg = (e && e.message) ? String(e.message) : String(e); } catch (e2) { msg = String(e); }
        return 'crash context: ' + name + ': ' + msg + ' in ' + where + ' | ' + dataState();
      }

      // Install once the engine exists. The shim is injected at
      // document start, long before any game script runs; the
      // first isDatabaseLoaded call happens after all scripts
      // load, so the 100 ms poll lands the wrap in time.
      var wrapTries = 0;
      var wrapInstalled = false;
      var wrapTimer = setInterval(function () {
        wrapTries++;
        try {
          if (typeof window.DataManager !== 'undefined' && DataManager &&
              typeof DataManager.isDatabaseLoaded === 'function') {
            clearInterval(wrapTimer);
            if (wrapInstalled) return;
            wrapInstalled = true;
            installWraps();
          } else if (wrapTries >= 300) {
            clearInterval(wrapTimer);
            send('crash wrap: DataManager never appeared after 30s — no wraps installed');
          }
        } catch (e) { clearInterval(wrapTimer); }
      }, 100);

      function installWraps() {
        var firstLogged = false;
        var lastSig = null;
        try {
          if (!DataManager.isDatabaseLoaded.__iosrpgmWrapped) {
            var origIsDb = DataManager.isDatabaseLoaded;
            var wrappedIsDb = function () {
              try {
                // Build 37: the plugin probe also runs here as a
                // fallback if the goto hook was missed — the first
                // isDatabaseLoaded call happens at Scene_Boot,
                // after every plugin has executed.
                runPluginProbe('isDatabaseLoaded');
                var result = origIsDb.apply(this, arguments);
                var sig = loadedSig();
                if (!firstLogged || sig !== lastSig) {
                  firstLogged = true;
                  lastSig = sig;
                  send('crash db: isDatabaseLoaded -> ' + result + ' loaded=' + sig);
                }
                return result;
              } catch (e) {
                // Log ONE context block, then re-throw: the
                // game's red error screen must still appear.
                send(crashLine(e, 'isDatabaseLoaded'));
                throw e;
              }
            };
            wrappedIsDb.__iosrpgmWrapped = true;
            DataManager.isDatabaseLoaded = wrappedIsDb;
          }
        } catch (e) {}
        try {
          if (typeof DataManager.extractMetadata === 'function' &&
              !DataManager.extractMetadata.__iosrpgmWrapped) {
            var origExtract = DataManager.extractMetadata;
            var wrappedExtract = function () {
              try {
                return origExtract.apply(this, arguments);
              } catch (e) {
                send(crashLine(e, 'extractMetadata'));
                throw e;
              }
            };
            wrappedExtract.__iosrpgmWrapped = true;
            DataManager.extractMetadata = wrappedExtract;
          }
        } catch (e) {}
        send('crash wrap installed: isDatabaseLoaded + extractMetadata (log-and-rethrow only; game behaviour unchanged)');
      }

      // ---------- isDatabaseLoaded guard (build 36) ----------
      // Why it exists, read from Jose's 2026-12-08 log (not
      // guessed): the game dies in Scene_Boot with an empty
      // error message, top frame JB:27, reached through the
      // isDatabaseLoaded alias chain — and the boot log showed
      // dbLoaded=null for 20 s. The null did NOT mean "the
      // database never loads": the boot diagnostics' dbLoaded()
      // swallowed the throw and reported null. The throw fires
      // while $data* are still null — Scene_Boot's first frames,
      // before the data XHRs finish — and the 05:13 session the
      // same day reached Scene_Map with the same game data, so
      // it is timing-dependent, not a pure data bug. MV's
      // contract is that isDatabaseLoaded() returns false until
      // loaded; the JB alias breaks it by throwing early.
      // The guard catches a throw and, when the database files
      // are provably not all loaded yet, returns false so boot
      // waits instead of dying. Once every database file is
      // loaded, a throw is re-thrown: that is a genuine data
      // bug, and the red error screen must still appear. It
      // never touches game files or data, and it logs every
      // swallow once, so the log shows it working.
      // Installed OUTERMOST, via the SceneManager.goto hook
      // below: goto(Scene_Boot) runs after every plugin has
      // aliased isDatabaseLoaded, and Scene_Boot.update cannot
      // run before goto returns — so the install is
      // deterministic, not a race with the first update frame.
      // The build 35 log-and-rethrow wrap above stays innermost
      // (diagnosis); a throw in JB's own wrapper code sits
      // above it in the stack, so the guard is the one that
      // catches it. $dataMap is deliberately NOT in the list:
      // it is null until a map loads, even in a healthy boot —
      // only the files DataManager.loadDatabase loads count.
      var DB_NAMES = ['Actors', 'Classes', 'Skills', 'Items', 'Weapons', 'Armors',
        'Enemies', 'Troops', 'States', 'System', 'Animations', 'Tilesets',
        'CommonEvents', 'MapInfos'];
      function dbFilesReady() {
        try {
          for (var i = 0; i < DB_NAMES.length; i++) {
            if (window['$data' + DB_NAMES[i]] == null) return false;
          }
          return true;
        } catch (e) { return false; }
      }
      var guardInstalled = false;
      var guardSwallowLogged = false;
      function installDbGuard() {
        if (guardInstalled) return;
        try {
          if (typeof window.DataManager === 'undefined' ||
              typeof DataManager.isDatabaseLoaded !== 'function') return;
          if (DataManager.isDatabaseLoaded.__iosrpgmGuarded) return;
          var current = DataManager.isDatabaseLoaded;
          var guarded = function () {
            try {
              return current.apply(this, arguments);
            } catch (e) {
              if (!dbFilesReady()) {
                if (!guardSwallowLogged) {
                  guardSwallowLogged = true;
                  var en = (e && e.name) ? e.name : 'Error';
                  var em = (e && e.message) ? String(e.message) : String(e);
                  send('crash guard: isDatabaseLoaded threw while database still loading — returning false so boot waits (throw was ' + en + ': ' + em + ')');
                }
                return false;
              }
              throw e;
            }
          };
          guarded.__iosrpgmGuarded = true;
          DataManager.isDatabaseLoaded = guarded;
          guardInstalled = true;
          send('crash guard installed: isDatabaseLoaded throw-while-loading returns false');
        } catch (e) {}
      }
      var gotoTries = 0;
      var gotoTimer = setInterval(function () {
        gotoTries++;
        try {
          if (typeof window.SceneManager !== 'undefined' && SceneManager &&
              typeof SceneManager.goto === 'function' &&
              !SceneManager.goto.__iosrpgmGuarded) {
            clearInterval(gotoTimer);
            var origGoto = SceneManager.goto;
            SceneManager.goto = function (sceneClass) {
              try {
                var nm = (sceneClass && sceneClass.name) ? String(sceneClass.name) : '';
                if (nm === 'Scene_Boot') { installDbGuard(); runPluginProbe('goto-Scene_Boot'); }
              } catch (e) {}
              return origGoto.apply(this, arguments);
            };
            SceneManager.goto.__iosrpgmGuarded = true;
          } else if (gotoTries >= 300) {
            clearInterval(gotoTimer);
          }
        } catch (e) { clearInterval(gotoTimer); }
      }, 100);

      // ---------- plugin probe (build 37) ----------
      // Diagnosis only: logs the LIVE plugin state at boot — what
      // the phone's actual js/plugins.js says is on, whether
      // YEP_BattleAICore's file executed (Imported flag + the
      // DataManager functions it defines), and what the
      // PluginStatus records say — so the next log proves the
      // false-positive fix holds on device, instead of assuming
      // it. Runs once, at goto(Scene_Boot) (after every plugin has
      // executed) or, if goto was missed, on the first
      // isDatabaseLoaded call. Read-only typeof checks + the
      // native payload (window.__iosrpgmPluginProbe); it never
      // changes anything. The verdict line names the remedy if
      // the boot is still broken: BattleAICore OFF -> turn it back
      // on in Plugins & Settings; ON but the function missing ->
      // version mismatch, try the JB toggle instead.
      var probeDone = false;
      function runPluginProbe(where) {
        if (probeDone) return;
        probeDone = true;
        try {
          var p = window.__iosrpgmPluginProbe || null;
          var fn1 = '?', fn2 = '?';
          try { fn1 = typeof DataManager.processCoreAINotetags1; } catch (e) {}
          try { fn2 = typeof DataManager.processCoreAINotetags2; } catch (e) {}
          var yanfly = '?', battleAI = '?', imported = '?';
          try { yanfly = typeof Yanfly; } catch (e) {}
          try { battleAI = (typeof Yanfly !== 'undefined' && Yanfly) ? typeof Yanfly.BattleAI : '?'; } catch (e) {}
          try { imported = (typeof Imported !== 'undefined' && Imported) ? String(!!Imported.YEP_BattleAICore) : '?'; } catch (e) {}
          var jbAlias = '?';
          try { jbAlias = (typeof JB !== 'undefined' && JB && JB.CoreAIAutoBattleActors) ? typeof JB.CoreAIAutoBattleActors.DataManager_isDatabaseLoaded : '?'; } catch (e) {}
          send('plugin probe (' + where + '): DataManager.processCoreAINotetags1=' + fn1 +
            ' processCoreAINotetags2=' + fn2 + ' Yanfly=' + yanfly + ' Yanfly.BattleAI=' + battleAI +
            ' Imported.YEP_BattleAICore=' + imported + ' JB alias=' + jbAlias);
          if (p && p.plugins) {
            var names = ['YEP_BattleAICore', 'YEP_BattleEngineCore', 'JB_YEP_BattleAICore_AutoBattleActors'];
            for (var i = 0; i < names.length; i++) {
              var n = names[i];
              var rec = p.plugins[n] || null;
              if (!rec) { send('plugin probe: ' + n + ' — not in payload (not in plugins.js?)'); continue; }
              send('plugin probe: ' + n + ' status=' + (rec.status ? 'ON' : 'OFF') + ' fileExists=' + !!rec.fileExists +
                ' record=' + (rec.kind ? rec.kind + ' autoDisabled=' + !!rec.autoDisabled + ' userOverridden=' + !!rec.userOverridden : 'none') +
                (rec.reason ? ' reason=' + String(rec.reason).slice(0, 120) : ''));
            }
            var verdict = 'unknown';
            try {
              var ba = p.plugins['YEP_BattleAICore'];
              if (ba && ba.status && fn1 === 'function') verdict = 'OK: BattleAICore ON and its function exists — boot should proceed';
              else if (ba && !ba.status) verdict = 'BROKEN: BattleAICore OFF on the phone — turn it back on in Plugins & Settings';
              else if (ba && ba.status && fn1 !== 'function') verdict = 'MISMATCH: BattleAICore ON but processCoreAINotetags1 is ' + fn1 + ' — version mismatch, try the JB toggle instead';
            } catch (e) {}
            send('plugin probe verdict: ' + verdict + ' | onCount=' + (p.onCount != null ? p.onCount : '?') +
              ' autoDisabled=' + ((p.autoDisabled && p.autoDisabled.length) ? p.autoDisabled.join(', ') : '(none)'));
          } else {
            send('plugin probe: no native payload (window.__iosrpgmPluginProbe missing)');
          }
        } catch (e) {}
      }
    })();
    """
}
