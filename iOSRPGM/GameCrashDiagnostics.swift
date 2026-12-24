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
///    Build 145: the fetch still runs at document start, but
///    the windows are NO LONGER logged then — the text is
///    cached in memory and dumped (kind 'crashdiag', so it
///    rides the error ring) only when an error's stack names
///    the file, so the ~320 boot lines no longer eat the
///    150-message JS cap. Runs once per player session
///    (sessionStorage flag) so a reload doesn't re-fetch.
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
///
/// Build 52 — the second crash exposed by the guard
/// (MOG_AnimatedText:163), and build 51's diagnostics did NOT
/// fire on device. Read from Jose's 2026-12-08 16:07 PST test
/// (log iOSRPGM-debug-83078f88.log + errors file
/// iOSRPGM-errors-3793c7be.log): a DIFFERENT save file crashed
/// with top frame MOG_AnimatedText.js:163:55; the
/// EventMutiSwitch guard HELD (no :210 frame anywhere). Why the
/// build 51 diagnostics produced NOTHING — not eviction (the
/// second error at 00:06:14 is INSIDE the visible main-log
/// window, and the ring is never evicted): the stack proves the
/// update path BYPASSES SceneManager.update — bottom frames are
/// YEP_X_CoreUpdatesOpt:7930/7941 -> Drill wrappers :596/:326
/// -> rpg_managers:2018 (updateScene), with NO
/// SceneManager.update frame whose try/catch calls
/// catchException. YEP_X_CoreUpdatesOpt replaces the
/// SceneManager main-loop functions with 1.4.0/1.5.x base code
/// (Yanfly's own wiki: "adds in the updates and new functions
/// from the versions leading up to 1.5.2", "utilizing the 1.4.0
/// source code"), so errors thrown in updateScene never reach
/// catchException. The error is caught by YEP's own driver,
/// whose only trace is a console.error(e.stack) call — which
/// is why the ring has ONLY console.error entries. And the
/// early poll-installed catchException wrap is likely clobbered
/// anyway: YEP loads AFTER rpg_managers.js and redefines the
/// SceneManager functions our wrap landed on. (No device log
/// ever contains "crash wrap installed:
/// SceneManager.catchException" — the wrap never survived to a
/// device log.) Fix: hook the paths the error demonstrably
/// takes, redundantly — (a) a continuous re-wrap watchdog
/// (500 ms, never cleared) for catchException + onError, so a
/// plugin redefinition cannot kill the wrap; (b) a
/// Graphics.printError wrap (same watchdog): MV's
/// catchException calls printError(e.name, e.message) before
/// console.error, and the red error screen demonstrably
/// appears on device, so printError IS called with (name,
/// message) — the most reliable message capture, with a 2 s
/// dedupe key so it never double-posts when the catchException
/// wrap already posted the same error; (c) a console.error
/// backstop in GameConsole (GameInput.swift): when
/// console.error is called with a stack-like string, fire the
/// crash-lines fetch — the path errors demonstrably take. The
/// load diagnostics now post as kind 'crashdiag' (ring)
/// instead of kind 'crash' (main log only, evicted by the
/// 2000-line cap). MOG_AnimatedText (130-180, marks
/// 144/154/163) and YEP_X_CoreUpdatesOpt (7890-7950, marks
/// 7901/7930/7941) join the document-start FILES list, so the
/// next log has the exact lines even if the on-error fetch
/// fails. The MOG fix (Claude §6B, triggered because the guard
/// exposed a second crash): a generic backfill after
/// DataManager.extractSaveContents — for each map event,
/// construct a fresh Game_Event and copy any OWN property the
/// loaded object lacks; NEVER overwrite saved state. The exact
/// MOG line-163 read is still UNCONFIRMED (Moghunter's source
/// is only in the 108 MB master demo; the fixed diagnostic
/// reads it from the running game on the next device run) —
/// the backfill is the general remedy for the proven class of
/// bug (init-only fields missing from JsonEx-restored old
/// saves), and its summary line names the properties it
/// added, so the next log shows whether the MOG field was
/// among them. If the crash recurs, the ring will hold the
/// message + the lines, and the next build targets the exact
/// read. The second error (YEP_X_CoreUpdatesOpt:7901, 18 s
/// after the first, main loop frozen at frameCount=11266883)
/// was called here "most likely the same broken state
/// throwing again" — CORRECTION (build 56, proven by Jose's
/// 2026-12-08 17:30 PST test, log iOSRPGM-debug-5a80a63c.log +
/// errors file iOSRPGM-errors-32eef700.log): YEP:7901 is
/// ImageManager.isReady throwing `Error: Failed to load:
/// img/Special__actionSeq/7-22情人酒店接吻前戏 (13).png` for a
/// FAILED BITMAP — the crashdiag lines give the exact code
/// (YEP L7897-7908 iterates the cache and throws when any
/// bitmap isError()). So the build 51 second error was most
/// likely also an image-load failure, not the MOG broken
/// state re-throwing. The MOG crash and the image failure are
/// two separate failures that happen to share the YEP driver
/// as their last frame. The on-error fetch (generic frame
/// parser) and the FILES addition capture lines 7890-7950 on
/// the next run to confirm.
///
/// Build 54 — the MOG line-163 read, proven on device (Jose's
/// 2026-12-08 16:43 PST test, log iOSRPGM-debug-c54bf6fd.log +
/// errors file iOSRPGM-errors-aa309f77.log): the crash recurred
/// on build 52, but the build 52 diagnostics captured it
/// exactly — `TypeError: undefined is not an object
/// (evaluating 'this._infoText[i]')` at
/// MOG_AnimatedText.js:163:55 (via :154:61,
/// Drill_MouseTriggerPicture.js:459:29, YEP driver :7930:20),
/// and the ring holds the MOG lines L136-171. Line 163 reads
/// `this._infoText[i]`; `this._infoText` is undefined on the
/// Spriteset_Base whose update ran refreshInfoText.
/// `this._infoText` is created by `createInfoTextField()`,
/// which MOG's initialize wrapper (L142-146) calls — so on
/// this spriteset the wrapper never ran or never set the
/// field. Same bug class as Drill's `_drill_EMS` (init-only
/// field missing), but on a Spriteset field, so the §6B
/// Game_Event backfill does NOT cover it. Note the save DOES
/// carry MOG data: the throw is at `this._infoText[i]`, not
/// at `$gameSystem._infoTextData.length` (L162) — so
/// `_infoTextData` exists and the save was made with MOG
/// active; the spriteset is the thing missing its field.
/// Which of the three hypotheses that is — (a) a plugin loaded
/// after MOG (#206 of 278) replaces
/// `Spriteset_Base.prototype.initialize` without chaining to
/// MOG's wrapper, (b) the spriteset was created on a path
/// that bypasses `initialize`, (c) `createInfoTextField`
/// threw partway — is UNPROVEN from the VM (no plugin
/// sources here; the game lives on the phone). Fix: the same
/// backfill pattern as §6B, applied to the Spriteset — wrap
/// `refreshInfoText` (the crash site) and
/// `Spriteset_Base.prototype.initialize` so a missing
/// `_infoText` is rebuilt via `createInfoTextField()` (or
/// `[]` if that is unavailable), never overwriting an
/// existing array, with one `crashdiag` line naming what was
/// backfilled. Diagnose: fetch `createInfoTextField` /
/// `createInfoText` / `disposeInfoText` from the running game
/// (once per session, kind `crashdiag` so it survives in the
/// ring), probe the installed `initialize` source for MOG's
/// wrapper text, and record at extractSaveContents whether
/// `_infoTextDataRefresh` was already true in the save — the
/// three together discriminate (a) / (b) / (c) on the next
/// device run.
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
      // Build 55 — per-game FILES list. The list used to be a
      // hardcoded literal of one game's files (JB_YEP_...,
      // Drill_*, MOG_AnimatedText, YEP_X_CoreUpdatesOpt) plus
      // MV core names (rpg_managers.js etc.). An MZ game without
      // those plugins 404ed every entry — the caves session's
      // errors file holds 8 fetch-failed lines of pure noise,
      // and its engine files are rmmz_*, so the MV core names
      // 404ed too. The list is now built at document start from
      // the game's own js/plugins.js (only plugins the game
      // actually lists — a listed plugin that 404s is a real
      // anomaly, listed but not shipped) and an engine probe
      // (rmmz_core.js present -> MZ, else rpg_core.js -> MV).
      // The per-file ranges/marks are the same ones build 50/52
      // chose for the known crash files. The MZ core ranges are
      // from stock MZ 1.9.0 (SceneManager.update ~L1982 and
      // updateScene ~L2143 in rmmz_managers.js; the boot ->
      // splash goto ~L345 in rmmz_scenes.js) and shift with the
      // engine version — logFile prints what's there, so a
      // shifted file still yields its neighbourhood.
      // If plugins.js itself fails to fetch, the plugin list is
      // unknown: the list is core files only, and the MOG
      // function fetch below still runs as a probe (its 404
      // line says the game has no MOG_AnimatedText).
      var KNOWN_PLUGIN_FILES = {
        'JB_YEP_BattleAICore_AutoBattleActors': { url: 'js/plugins/JB_YEP_BattleAICore_AutoBattleActors.js', ranges: [[1, 60]] },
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
        // guessing from the stack alone.
        'Drill_EventMutiSwitch': { url: 'js/plugins/Drill_EventMutiSwitch.js', ranges: [[190, 220], [305, 320]], marks: [199, 210, 314] },
        'Drill_EventAutoTrigger': { url: 'js/plugins/Drill_EventAutoTrigger.js', ranges: [[872, 890], [1245, 1260], [1320, 1340]], marks: [881, 1251, 1329] },
        // Build 52 — the second crash exposed by the guard: a
        // different save dies with top frame
        // MOG_AnimatedText.js:163:55, via :154:61, called from
        // Drill_MouseTriggerPicture.js:459 during Spriteset_Map
        // update, with a second MOG frame at :144:42 (called
        // from rpg_sprites.js:2261). Moghunter's source is only
        // in the 108 MB master demo — not published anywhere
        // searchable — so the running game is the only copy, the
        // way the Drill lines above are read. The second error
        // (YEP_X_CoreUpdatesOpt.js:7901:22, 18 s after the
        // first) gets the same treatment: the driver frames
        // :7930/:7941 sit at the BOTTOM of both stacks, i.e.
        // YEP's code drives the update loop that bypasses
        // SceneManager.update's try/catch — the next log must
        // show what those lines do.
        'MOG_AnimatedText': { url: 'js/plugins/MOG_AnimatedText.js', ranges: [[130, 180]], marks: [144, 154, 163] },
        'YEP_X_CoreUpdatesOpt': { url: 'js/plugins/YEP_X_CoreUpdatesOpt.js', ranges: [[7890, 7950]], marks: [7901, 7930, 7941] }
      };
      var CORE_FILES_MV = [
        { url: 'js/rpg_managers.js', ranges: [[1899, 1915], [1965, 1981], [2010, 2026]], marks: [1907, 1973, 2018] },
        { url: 'js/rpg_scenes.js', ranges: [[360, 385]] },
        { url: 'js/rpg_core.js', ranges: [[1, 5]] }
      ];
      var CORE_FILES_MZ = [
        { url: 'js/rmmz_managers.js', ranges: [[1974, 1990], [2094, 2110], [2135, 2151]], marks: [1982, 2102, 2143] },
        { url: 'js/rmmz_scenes.js', ranges: [[335, 350]] },
        { url: 'js/rmmz_core.js', ranges: [[1, 5]] }
      ];
      // Text already fetched by the probes below (the engine
      // core file), so the list fetch does not re-fetch it.
      var prefetched = {};
      function fetchText(url) {
        return fetch(url).then(function (resp) {
          if (!resp || !resp.ok) return { ok: false, status: resp ? resp.status : '?' };
          return resp.text().then(function (text) { return { ok: true, text: text }; });
        }).catch(function (err) {
          return { ok: false, status: 'threw: ' + (err && err.message ? err.message : String(err)) };
        });
      }
      function parsePluginNames(text) {
        var names = [];
        try {
          var re = /"name"\\s*:\\s*"([^"]+)"/g, m;
          while ((m = re.exec(String(text || ''))) !== null) names.push(m[1]);
        } catch (e) {}
        return names;
      }
      function buildFileList(pluginNames, engine) {
        var list = (engine === 'MZ') ? CORE_FILES_MZ.slice() : CORE_FILES_MV.slice();
        for (var i = 0; i < pluginNames.length; i++) {
          var entry = KNOWN_PLUGIN_FILES[pluginNames[i]];
          if (entry) list.push(entry);
        }
        return list;
      }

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

      // Build 145 — the boot source dump is GATED, not
      // removed. The document-start fetch filled the capped
      // 'crash' channel with ~320 source-window lines on
      // every launch with no error (build 144 run), eating
      // the 150-message JS cap before any real probe/guard
      // line. The fetch still runs at document start, but
      // its text now lands in crashFileCache (memory only,
      // no log lines); the windows are dumped — as kind
      // 'crashdiag', which rides the error ring — only when
      // an error's stack names the file
      // (fetchCrashLinesForStack below). A file never named
      // by a stack is never dumped. The per-file fetch-failed
      // lines stay on 'crash': one line per failed file, and
      // only on failure. knownPluginNames is the plugin list
      // the boot chain read, kept so the deferred MOG fetch
      // (decideMogFetch, below) can decide on the first
      // error instead of at boot.
      var crashFileCache = {};
      var crashFileDumped = {};
      var knownPluginNames = null;
      function knownFileEntry(url) {
        try {
          for (var kn in KNOWN_PLUGIN_FILES) {
            if (KNOWN_PLUGIN_FILES[kn].url === url) return KNOWN_PLUGIN_FILES[kn];
          }
          var cores = CORE_FILES_MV.concat(CORE_FILES_MZ);
          for (var ci = 0; ci < cores.length; ci++) {
            if (cores[ci].url === url) return cores[ci];
          }
        } catch (e) {}
        return null;
      }
      function dumpKnownCrashFile(url) {
        try {
          if (!url || crashFileDumped[url]) return;
          var entry = knownFileEntry(url);
          if (!entry) return;
          crashFileDumped[url] = true;
          var sendDiag = function (msg) { sendKind('crashdiag', msg); };
          var cached = crashFileCache[url];
          if (cached !== undefined) {
            logFile(url, cached, entry.ranges, entry.marks, sendDiag);
            return;
          }
          fetch(url).then(function (resp) {
            if (!resp || !resp.ok) {
              sendDiag('crash file ' + url + ': fetch failed (HTTP ' + (resp ? resp.status : '?') + ')');
              return;
            }
            resp.text().then(function (text) {
              crashFileCache[url] = text;
              logFile(url, text, entry.ranges, entry.marks, sendDiag);
            });
          }).catch(function (err) {
            sendDiag('crash file ' + url + ': fetch failed (' + (err && err.message ? err.message : String(err)) + ')');
          });
        } catch (e) {}
      }

      // Fetch the files in order into crashFileCache (build
      // 145 — no log lines for a successful fetch); a failure
      // is logged as a line (that itself is diagnostic) and
      // the rest still run. The done flag is set only when
      // every file came back, so a reload retries a failed
      // fetch. Build 55: the list is built from the game's
      // own plugins.js + engine probe (above), so a listed
      // file that 404s means it is listed but not shipped —
      // not "another game's file".
      function runFileFetch(FILES) {
        (function fetchNext(i, failed) {
          if (i >= FILES.length) { if (!failed) markDiagDone(); return; }
          var f = FILES[i];
          var pre = prefetched[f.url];
          if (pre !== undefined) {
            crashFileCache[f.url] = pre;
            fetchNext(i + 1, failed);
            return;
          }
          try {
            fetch(f.url).then(function (resp) {
              if (!resp || !resp.ok) {
                send('crash file ' + f.url + ': fetch failed (HTTP ' + (resp ? resp.status : '?') + ')');
                fetchNext(i + 1, true);
                return;
              }
              resp.text().then(function (text) {
                crashFileCache[f.url] = text;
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
      // Build 145: this decides the MOG function fetch, but
      // it is NO LONGER called at boot — fetchCrashLinesForStack
      // (below) calls it on the first error, so the ~15
      // 'crash mog fn' ring lines only exist when an error
      // actually fired. Same decision as build 55: it runs when
      // MOG_AnimatedText is listed, or when the list itself
      // could not be read (probe fallback); when the list is
      // known and MOG is absent it is skipped with one line.
      function decideMogFetch(pluginNames) {
        try {
          if (pluginNames === null || pluginNames.indexOf('MOG_AnimatedText') !== -1) {
            fetchMogFunctions();
            return;
          }
          if (window.sessionStorage && window.sessionStorage.getItem('__iosrpgmMogFnDone') === '1') return;
          sendKind('crashdiag', 'crash mog fn: MOG_AnimatedText not in plugins.js — skipping');
          if (window.sessionStorage) window.sessionStorage.setItem('__iosrpgmMogFnDone', '1');
        } catch (e) {}
      }
      if (!diagDone()) {
        fetchText('js/plugins.js').then(function (pl) {
          var pluginNames = null;
          if (pl.ok) {
            pluginNames = parsePluginNames(pl.text);
          } else {
            send('crash files: plugins.js fetch failed (' + pl.status + ') — plugin list unknown, core files only');
          }
          fetchText('js/rmmz_core.js').then(function (mz) {
            if (mz.ok) {
              prefetched['js/rmmz_core.js'] = mz.text;
              runFileFetch(buildFileList(pluginNames || [], 'MZ'));
              knownPluginNames = pluginNames;
              return;
            }
            fetchText('js/rpg_core.js').then(function (mv) {
              if (!mv.ok) {
                send('crash files: engine probe failed — neither rmmz_core.js (' + mz.status + ') nor rpg_core.js (' + mv.status + ') fetched');
                knownPluginNames = pluginNames;
                return;
              }
              prefetched['js/rpg_core.js'] = mv.text;
              runFileFetch(buildFileList(pluginNames || [], 'MV'));
              knownPluginNames = pluginNames;
            });
          });
        });
      } else {
        // Doc-start files are done (rerun): nothing is
        // fetched at boot any more (build 145) — the cache is
        // empty after a reload, so the on-error dump fetches
        // the file it needs, and the MOG fetch is deferred to
        // the first error like the first run.
      }

      // ---------- MOG info-text function source (build 54) ----------
      // Why: the build 52 device log proved the throw
      // (`this._infoText[i]` at MOG:163) but not WHY
      // `this._infoText` is undefined — `createInfoTextField`
      // is the only place that sets it, and its source is not
      // published anywhere searchable. So the running game is
      // the only copy: fetch MOG_AnimatedText.js once per
      // session, find the three info-text function definitions
      // by name (indexOf, not regex — `createInfoText` is a
      // prefix of `createInfoTextField`, so the character after
      // the name must be a space, `=` or tab), and post each
      // body as kind 'crashdiag' (ring — the main log evicts).
      // A 404 says the game has no MOG_AnimatedText at all.
      // Cost: ~15 ring lines, once per session.
      var MOG_FNS = ['createInfoTextField', 'createInfoText', 'disposeInfoText'];
      function mogFnDefAt(lines, fname) {
        try {
          for (var li = 0; li < lines.length; li++) {
            var line = lines[li] || '';
            var idx = line.indexOf('.' + fname);
            if (idx < 0) continue;
            var after = line.charAt(idx + 1 + fname.length);
            if (after !== ' ' && after !== '=' && after !== '\\t') continue;
            if (line.indexOf('function', idx) < 0) continue;
            return li;
          }
        } catch (e) {}
        return -1;
      }
      function fetchMogFunctions() {
        try {
          if (window.sessionStorage && window.sessionStorage.getItem('__iosrpgmMogFnDone') === '1') return;
        } catch (e) {}
        var markMogFnDone = function () {
          try { if (window.sessionStorage) window.sessionStorage.setItem('__iosrpgmMogFnDone', '1'); } catch (e) {}
        };
        try {
          fetch('js/plugins/MOG_AnimatedText.js').then(function (resp) {
            if (!resp || !resp.ok) {
              sendKind('crashdiag', 'crash mog fn: MOG_AnimatedText.js fetch failed (HTTP ' + (resp ? resp.status : '?') + ') — game has no MOG_AnimatedText?');
              markMogFnDone();
              return;
            }
            resp.text().then(function (text) {
              var lines = String(text).split('\\n');
              for (var fi = 0; fi < MOG_FNS.length; fi++) {
                var fname = MOG_FNS[fi];
                var start = mogFnDefAt(lines, fname);
                if (start < 0) {
                  sendKind('crashdiag', 'crash mog fn: ' + fname + ' NOT FOUND in MOG_AnimatedText.js (' + lines.length + ' lines)');
                  continue;
                }
                var last = Math.min(start + 25, lines.length);
                sendKind('crashdiag', 'crash mog fn: ' + fname + ' at L' + (start + 1) + ':');
                for (var s = start + 1; s <= last; s += 6) {
                  var e = Math.min(s + 5, last);
                  var parts = [];
                  for (var ln = s; ln <= e; ln++) parts.push(ln + ': ' + trunc(lines[ln - 1] || ''));
                  sendKind('crashdiag', 'crash mog fn: ' + fname + ' L' + s + '-' + e + ': ' + parts.join(' | '));
                }
              }
              markMogFnDone();
            });
          }).catch(function (err) {
            sendKind('crashdiag', 'crash mog fn: fetch failed (' + (err && err.message ? err.message : String(err)) + ')');
            markMogFnDone();
          });
        } catch (e) { markMogFnDone(); }
      }
      // Build 145: no immediate call here — decideMogFetch
      // (above) is called by fetchCrashLinesForStack on the
      // first error, so a game without MOG_AnimatedText never
      // fetches its file and a game with it only fetches on
      // an error. (Build 55 called it at boot, once the
      // plugin list was known.)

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
          // Build 145: an error is what gates the source
          // dumps — run the deferred MOG function fetch for
          // this first error (decideMogFetch skips it with
          // one line when MOG is not in plugins.js).
          try { decideMogFetch(knownPluginNames); } catch (e) {}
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
          // Build 145: dump the known ranges for every file
          // this stack names (from the boot cache when the
          // file was fetched, else a fresh fetch) — the
          // document-start windows, gated on this error.
          for (var di = 0; di < byFile.length; di++) {
            try { dumpKnownCrashFile(byFile[di].url); } catch (e) {}
          }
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

      // ---------- Error hooks watchdog (build 52) ----------
      // Why the build 51 one-shot catchException wrap never
      // fired on device (see the header comment): the update
      // path bypasses SceneManager.update, and YEP redefines
      // the SceneManager functions AFTER an early wrap lands.
      // This watchdog runs every 500 ms for the whole session
      // and (re-)wraps three functions whenever they exist and
      // are not already ours:
      //   SceneManager.catchException(e) — posts name+message+
      //     stack as one kind 'error' message, fires the
      //     on-error lines + drill state, then calls the
      //     original (red screen intact).
      //   SceneManager.onError — MV's window-error handler;
      //     extracts a message + stack from whatever it is
      //     called with (an Error, an ErrorEvent, or
      //     window.onerror's (message, source, lineno, colno,
      //     error) args) and posts the same way, then calls
      //     the original.
      //   Graphics.printError(name, message) — the most
      //     reliable hook: MV's catchException calls
      //     printError(name, message) before console.error,
      //     and the red error screen demonstrably appears on
      //     device, so printError IS called with the message.
      //     Posts kind 'error' `name: message` (one line —
      //     the stack follows from the console.error backstop),
      //     fires the drill state, then calls the original
      //     (the red screen still draws). A 2 s dedupe key
      //     (window.__iosrpgmErrorPostedKey) stops it
      //     double-posting when the catchException wrap already
      //     posted the same error a moment earlier — and the
      //     GameConsole 'error' listener consults the same key
      //     (GameInput.swift) so an uncaught error is posted
      //     once across all four hooks.
      // Re-wraps are logged (capped at 5 per function, then a
      // "further re-wraps suppressed" line) so the log shows a
      // plugin redefining the functions without flooding.
      function noteErrorPosted(key) {
        try {
          window.__iosrpgmErrorPostedKey = key;
          window.__iosrpgmErrorPostedAt = Date.now();
        } catch (e) {}
      }
      function errorPostedRecently(key) {
        try {
          if (!key) return false;
          var pk = window.__iosrpgmErrorPostedKey;
          var pa = window.__iosrpgmErrorPostedAt || 0;
          if (!pk || (Date.now() - pa) >= 2000) return false;
          return pk === key || pk.indexOf(key) >= 0 || key.indexOf(pk) >= 0;
        } catch (e) {}
        return false;
      }
      function postErrorMessage(name, msg, stack) {
        try {
          // A "Failed to load" that reaches postErrorMessage gets
          // diagnosed even when the dedupe below swallows the
          // re-post — the diagnosis has its own per-URL dedupe.
          try {
            var fm = String(msg).match(/Failed to load:\\s*(.+)$/);
            if (fm && fm[1]) diagnoseFailedImage(fm[1]);
          } catch (e2) {}
          var key = name + ': ' + msg;
          if (errorPostedRecently(key)) return false;
          noteErrorPosted(key);
          try { window.__iosrpgmCaughtStack = stack || ''; } catch (e2) {}
          try {
            window.webkit.messageHandlers.rpgConsole.postMessage({
              kind: 'error',
              message: key + (stack ? '\\n' + stack : ''),
              source: '', line: 0
            });
          } catch (e2) {}
          return true;
        } catch (e) {}
        return false;
      }
      var rewrapCounts = { catchException: 0, onError: 0, printError: 0, isReady: 0, windowOnError: 0 };
      function logRewrap(fnName, slot) {
        try {
          rewrapCounts[slot] = (rewrapCounts[slot] || 0) + 1;
          if (rewrapCounts[slot] <= 5) send('crash wrap re-installed: ' + fnName + ' (a plugin redefined it — count ' + rewrapCounts[slot] + ')');
          else if (rewrapCounts[slot] === 6) send('crash wrap: further ' + fnName + ' re-wraps suppressed');
        } catch (e) {}
      }
      var wrapState = { catchException: false, onError: false, printError: false };
      function wrapCatchException() {
        try {
          if (typeof window.SceneManager === 'undefined' || !SceneManager ||
              typeof SceneManager.catchException !== 'function') return false;
          if (SceneManager.catchException.__iosrpgmWrapped) return false;
          var origCatch = SceneManager.catchException;
          var wrappedCatch = function (e) {
            try {
              var name = (e && e.name) ? String(e.name) : 'Error';
              var msg = (e && e.message) ? String(e.message) : String(e);
              var stack = (e && e.stack) ? String(e.stack) : '';
              postErrorMessage(name, msg, stack);
              // Build 126: masked errors carry no stack, so
              // post the errprobe context (scene, recent URLs,
              // input state) for the catchException path too —
              // the build-125 masked error reached the log
              // only via printError, never via the window
              // 'error' listener, so the listener alone cannot
              // be trusted to capture it.
              try { if (typeof window.__iosrpgmErrContext === 'function') window.__iosrpgmErrContext('catchException', (e && typeof e === 'object') ? e : null); } catch (e2) {}
              try { fetchCrashLinesForStack(stack); } catch (e2) {}
              try { logDrillState('crashdiag'); } catch (e2) {}
            } catch (e2) {}
            return origCatch.apply(this, arguments);
          };
          wrappedCatch.__iosrpgmWrapped = true;
          SceneManager.catchException = wrappedCatch;
          return true;
        } catch (e) { return false; }
      }
      function wrapOnError() {
        try {
          if (typeof window.SceneManager === 'undefined' || !SceneManager ||
              typeof SceneManager.onError !== 'function') return false;
          if (SceneManager.onError.__iosrpgmWrapped) return false;
          var origOnError = SceneManager.onError;
          var wrappedOnError = function () {
            try {
              var name = 'Error', msg = '', stack = '';
              var a0 = arguments[0];
              if (a0 && typeof a0 === 'object') {
                if (a0.error && a0.error.stack) {
                  stack = String(a0.error.stack);
                  msg = a0.message ? String(a0.message) : '';
                  name = (a0.error.name) ? String(a0.error.name) : 'Error';
                } else if (a0.stack) {
                  stack = String(a0.stack);
                  msg = a0.message ? String(a0.message) : String(a0);
                  name = a0.name ? String(a0.name) : 'Error';
                } else if (a0.message) {
                  msg = String(a0.message);
                }
              } else if (typeof a0 === 'string') {
                msg = a0;
                var a4 = arguments[4];
                if (a4 && a4.stack) {
                  stack = String(a4.stack);
                  name = a4.name ? String(a4.name) : 'Error';
                }
              }
              if (msg) postErrorMessage(name, msg, stack);
              // Build 126: errprobe context for the onError
              // path (same reason as catchException above).
              try { if (typeof window.__iosrpgmErrContext === 'function') window.__iosrpgmErrContext('onError', (a0 && typeof a0 === 'object') ? a0 : null); } catch (e2) {}
              if (stack) { try { fetchCrashLinesForStack(stack); } catch (e2) {} }
              try { logDrillState('crashdiag'); } catch (e2) {}
            } catch (e2) {}
            return origOnError.apply(this, arguments);
          };
          wrappedOnError.__iosrpgmWrapped = true;
          SceneManager.onError = wrappedOnError;
          return true;
        } catch (e) { return false; }
      }
      function wrapPrintError() {
        try {
          if (typeof window.Graphics === 'undefined' || !Graphics ||
              typeof Graphics.printError !== 'function') return false;
          if (Graphics.printError.__iosrpgmWrapped) return false;
          var origPrintError = Graphics.printError;
          var wrappedPrintError = function (name, message) {
            try {
              var n = (name != null) ? String(name) : 'Error';
              var m = (message != null) ? String(message) : '';
              if (m) {
                postErrorMessage(n, m, '');
                // Build 126: errprobe context for the
                // printError path — this is the path the
                // build-125 masked "Script error." actually
                // took (red error screen), and it carries no
                // stack, so context is the only evidence.
                try { if (typeof window.__iosrpgmErrContext === 'function') window.__iosrpgmErrContext('printError', null); } catch (e2) {}
                try { logDrillState('crashdiag'); } catch (e2) {}
              }
            } catch (e2) {}
            return origPrintError.apply(this, arguments);
          };
          wrappedPrintError.__iosrpgmWrapped = true;
          Graphics.printError = wrappedPrintError;
          return true;
        } catch (e) { return false; }
      }
      // Build 126: re-assert the direct window.onerror
      // handler (installed by GameConsole at document start)
      // if a plugin later replaced it. The handler is
      // identified by its __iosrpgmErrOnError marker, so a
      // re-assert never double-wraps; a foreign handler is
      // chained, never dropped. Returns true when it
      // installed (or re-installed) the handler.
      var onErrorAssertLogged = false;
      function ensureWindowOnError() {
        try {
          var cur = null;
          try { cur = window.onerror; } catch (e) { cur = null; }
          if (cur && cur.__iosrpgmErrOnError) return false;
          var prev = (typeof cur === 'function') ? cur : null;
          var wrapped = function (msg, src, line, col, err) {
            try { if (typeof window.__iosrpgmErrContext === 'function') window.__iosrpgmErrContext('window-onerror', { message: msg, filename: src, lineno: line, colno: col, error: err }); } catch (e) {}
            try { if (prev) return prev.apply(window, arguments); } catch (e) {}
            return false;
          };
          wrapped.__iosrpgmErrOnError = true;
          window.onerror = wrapped;
          try { window.__iosrpgmErrOnError = wrapped; } catch (e) {}
          return true;
        } catch (e) { return false; }
      }
      setInterval(function () {
        try {
          if (ensureWindowOnError()) {
            if (!onErrorAssertLogged) {
              onErrorAssertLogged = true;
              send('crash wrap installed: window.onerror (direct handler, chained — errprobe context for errors routed through the onerror property)');
            } else {
              logRewrap('window.onerror', 'windowOnError');
            }
          }
          if (wrapCatchException()) {
            if (!wrapState.catchException) {
              wrapState.catchException = true;
              send('crash wrap installed: SceneManager.catchException (name+message first, then on-error lines + drill state)');
            } else {
              logRewrap('SceneManager.catchException', 'catchException');
            }
          }
          if (wrapOnError()) {
            if (!wrapState.onError) {
              wrapState.onError = true;
              send('crash wrap installed: SceneManager.onError (message + on-error lines)');
            } else {
              logRewrap('SceneManager.onError', 'onError');
            }
          }
          if (wrapPrintError()) {
            if (!wrapState.printError) {
              wrapState.printError = true;
              send('crash wrap installed: Graphics.printError (name+message for the red error screen)');
            } else {
              logRewrap('Graphics.printError', 'printError');
            }
          }
          if (wrapImageManagerIsReady()) {
            if (!isReadyWrapState) {
              isReadyWrapState = true;
              send('crash wrap installed: ImageManager.isReady (one error bitmap no longer vetoes the scene — it is logged, diagnosed, removed from the cache, and the scene starts)');
            } else {
              logRewrap('ImageManager.isReady', 'isReady');
            }
          }
          // Build 146: missing-asset audio substitution (see
          // wrapAudioManagerMissing below).
          if (wrapAudioManagerMissing()) {
            if (!audioMissingWrapState) {
              audioMissingWrapState = true;
              send('crash wrap installed: AudioManager playBgm/playBgs/playMe/playSe (a name the Health check lists as missing is replaced with silence instead of attempting the load)');
            } else {
              logRewrap('AudioManager.playBgm', 'audioMissing');
            }
          }
        } catch (e) {}
      }, 500);

      // ---------- failed-image diagnosis + ImageManager.isReady resilience (build 56) ----------
      // What the device log proves (Jose's 2026-12-08 17:30 PST test,
      // log iOSRPGM-debug-5a80a63c.log + errors file
      // iOSRPGM-errors-32eef700.log): the MOG guard worked (no
      // TypeError; the guard backfilled _infoText on a later
      // Spriteset_Map), and the game then died on a NEW failure at
      // 01:30:07.070Z — `Error: Failed to load:
      // img/Special__actionSeq/7-22情人酒店接吻前戏 (13).png`,
      // thrown by YEP_X_CoreUpdatesOpt.js:7901 during
      // Scene_Map.isReady, so the map never started and the loop
      // froze (watchdog 01:30:17, frameCount=11266883). The
      // crashdiag lines give YEP's exact code (L7897-7908): it
      // iterates the cache and `throw new Error('Failed to load:
      // ' + bitmap.url)` when any bitmap isError(). One failed
      // bitmap therefore vetoes the whole scene: SceneManager.
      // updateScene calls isReady every frame while the scene
      // hasn't started, it throws every frame, and
      // Graphics.render never runs (it only runs for a started
      // scene) — so the map is a frozen black screen, not a red
      // error screen. Why THAT image failed is UNPROVEN: there
      // are ZERO http 404 lines, so the server served it, and
      // the decrypter verifies the PNG signature after decrypt
      // (AssetDecrypter.decryptFile) — a bad decrypt would have
      // been skipped at import, not served. Candidates, in
      // order: (a) truncated file (valid signature, body cut
      // off), (b) a PNG feature the decoder rejects, (c) a
      // transient/memory decode failure (3,400+ cached images,
      // 4.28B nominal pixels). The diagnosis below names it on
      // the next run instead of guessing: it re-fetches the
      // file the server served and reports the HTTP status, the
      // byte length, the first 16 bytes as hex, and the verdict
      // — PNG signature? RPGMV header (never decrypted)? IHDR
      // dimensions + color type when it is a PNG? IEND present
      // (a missing IEND = truncated)? The fix does not wait for
      // that verdict: the isReady wrap (installed outermost by
      // the 500 ms watchdog above, so it lands on top of YEP's
      // override however late YEP loads) catches the throw,
      // logs + diagnoses every error-state bitmap in the cache,
      // removes them from the cache, and returns true so the
      // scene can start — the failed image draws nothing, and
      // the log names it loudly. This does NOT disable YEP's
      // isReady: YEP's version never returns false (it only
      // throws on error, else true), so returning true on a
      // caught throw changes nothing about the loading-wait
      // behaviour — it only stops one error bitmap from
      // vetoing the scene. A genuinely missing file is still
      // reported (its diagnosis says the fetch failed), not
      // silently hidden. The server half (LocalGameServer,
      // build 56) serves a valid 1x1 transparent PNG for a
      // file that is not a decodable image, so a re-fetch
      // after the cache removal succeeds instead of erroring
      // again. Build 145 verified the assumption against the
      // server: an invalid sniff verdict serves the
      // placeholder on EVERY serve of that path (the verdict
      // is cached per path), so the retry re-fetch gets the
      // valid 1x1 PNG too — the retry should decode, not
      // re-throw, for an undecodable file. It does NOT hold
      // for a failure the server never sees (a transient
      // decode failure in the web process): that retry may
      // error again, and the wrap logs it once and stops.
      var imgDiagDone = {};
      var imgDiagCount = 0;
      var imgSkipLogged = {};
      // Build 145: one retry per removed URL per scene start.
      // The set resets whenever SceneManager._scene changes
      // (a transfer builds a new scene object), so a bitmap
      // that is still bad on the next scene gets one fresh
      // retry there — and never more than one per scene.
      var isReadyRetrySceneRef = null;
      var isReadyRetriedUrls = {};
      var isReadyRetryFailedUrls = {};
      var IMG_DIAG_MAX = 5;
      var isReadyWrapState = false;
      // Build 146: missing-asset audio substitution — the
      // injected window.__iosrpgmMissingAudio array (display
      // paths, "audio/bgm/Foo") is the Health check's full
      // missing list. A playBgm/playBgs/playMe/playSe for a
      // missing name never attempts the load: the channel is
      // silenced instead (stopBgm/stopBgs/stopMe; an SE is
      // one-shot, so it is just skipped) and one evictlog
      // line names the substitution. The lookup is built
      // lazily on first use; an absent or empty set means
      // "nothing known missing" — every play passes through,
      // exactly as before. Never throws; on any doubt the
      // original call runs.
      var audioMissingWrapState = false;
      var audioMissingSet146 = null;
      var audioMissingLogged146 = {};
      function isMissingAudio146(dir, name) {
        try {
          if (!name) return false;
          if (audioMissingSet146 === null) {
            audioMissingSet146 = {};
            var arr = null;
            try { arr = window.__iosrpgmMissingAudio; } catch (e) {}
            if (arr && arr.length) {
              for (var i = 0; i < arr.length; i++) {
                try { audioMissingSet146[String(arr[i])] = true; } catch (e) {}
              }
            }
          }
          return !!audioMissingSet146['audio/' + String(dir) + '/' + String(name)];
        } catch (e) { return false; }
      }
      function wrapAudioManagerMissing() {
        try {
          if (typeof window.AudioManager === 'undefined' || !AudioManager) return false;
          // Returns true when at least one method was newly
          // wrapped, so the poller re-installs a method a
          // plugin later replaced (the per-method flag, not
          // the object flag, is the install record).
          var wrappedAny = false;
          var methods = [
            ['playBgm', 'bgm', 'stopBgm'],
            ['playBgs', 'bgs', 'stopBgs'],
            ['playMe', 'me', 'stopMe'],
            ['playSe', 'se', null]
          ];
          for (var mi = 0; mi < methods.length; mi++) {
            (function (playName, dir, stopName) {
              var orig = AudioManager[playName];
              if (typeof orig !== 'function' || orig.__iosrpgmMissingWrap) return;
              var wrapped = function (audio, pos) {
                try {
                  var nm = audio && audio.name;
                  if (typeof nm === 'string' && nm && isMissingAudio146(dir, nm)) {
                    var key146 = 'audio/' + dir + '/' + nm;
                    if (!audioMissingLogged146[key146]) {
                      audioMissingLogged146[key146] = true;
                      sendKind('evictlog', 'audio missing: ' + key146 + ' substituted');
                    }
                    // Silence the channel instead of loading:
                    // a BGM/BGS/ME that is already playing
                    // stops; an SE is a one-shot, so skipping
                    // the call is the silence.
                    if (stopName && typeof AudioManager[stopName] === 'function') {
                      try { AudioManager[stopName](); } catch (e) {}
                    }
                    return;
                  }
                } catch (e) {}
                return orig.apply(this, arguments);
              };
              try { wrapped.__iosrpgmMissingWrap = true; } catch (e) {}
              AudioManager[playName] = wrapped;
              wrappedAny = true;
            })(methods[mi][0], methods[mi][1], methods[mi][2]);
          }
          if (wrappedAny) { try { AudioManager.__iosrpgmMissingWrap = true; } catch (e) {} }
          return wrappedAny;
        } catch (e) { return false; }
      }
      function imgHex(bytes, n) {
        try {
          var out = [];
          var lim = Math.min(n, bytes.length);
          for (var i = 0; i < lim; i++) {
            var h = bytes[i].toString(16);
            out.push(h.length < 2 ? '0' + h : h);
          }
          return out.join('');
        } catch (e) { return ''; }
      }
      function imgU32BE(bytes, off) {
        try {
          return ((bytes[off] << 24) >>> 0) + (bytes[off + 1] << 16) + (bytes[off + 2] << 8) + bytes[off + 3];
        } catch (e) { return -1; }
      }
      function diagnoseFailedImage(url) {
        try {
          if (!url || imgDiagDone[url] || imgDiagCount >= IMG_DIAG_MAX) return;
          imgDiagDone[url] = true;
          imgDiagCount++;
          fetch(url).then(function (resp) {
            var status = resp ? resp.status : '?';
            if (!resp || !resp.ok) {
              sendKind('crashdiag', 'crash img: ' + url + ' fetch failed (HTTP ' + status + ') — file missing on the server after all');
              return;
            }
            var clen = -1;
            try {
              var cl = (resp.headers && resp.headers.get) ? resp.headers.get('Content-Length') : null;
              if (cl) clen = parseInt(cl, 10);
            } catch (e) {}
            var p = null;
            try { if (resp.arrayBuffer) p = resp.arrayBuffer(); } catch (e) {}
            if (!p || !p.then) {
              sendKind('crashdiag', 'crash img: ' + url + ' served HTTP ' + status + ' (body could not be read as bytes in this runtime)');
              return;
            }
            p.then(function (buf) {
              try {
                var bytes = new Uint8Array(buf);
                var total = bytes.length;
                var head = imgHex(bytes, Math.min(16, total));
                var verdict = '';
                var extra = '';
                var isPng = total >= 8 && bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4E && bytes[3] === 0x47 &&
                  bytes[4] === 0x0D && bytes[5] === 0x0A && bytes[6] === 0x1A && bytes[7] === 0x0A;
                var isRpgmv = total >= 5 && bytes[0] === 0x52 && bytes[1] === 0x50 && bytes[2] === 0x47 && bytes[3] === 0x4D && bytes[4] === 0x56;
                if (total === 0) {
                  verdict = 'empty (0 bytes)';
                } else if (isRpgmv) {
                  verdict = 'NOT DECRYPTED — RPGMV header still present (the decrypt step missed this file)';
                } else if (isPng) {
                  var w = imgU32BE(bytes, 16), h = imgU32BE(bytes, 20);
                  var depth = (total > 24) ? bytes[24] : -1, ctype = (total > 25) ? bytes[25] : -1;
                  var iend = false;
                  if (total >= 12) {
                    iend = bytes[total - 12] === 0 && bytes[total - 11] === 0 && bytes[total - 10] === 0 && bytes[total - 9] === 0 &&
                      bytes[total - 8] === 0x49 && bytes[total - 7] === 0x45 && bytes[total - 6] === 0x4E && bytes[total - 5] === 0x44 &&
                      bytes[total - 4] === 0xAE && bytes[total - 3] === 0x42 && bytes[total - 2] === 0x60 && bytes[total - 1] === 0x82;
                  }
                  verdict = 'valid PNG ' + w + 'x' + h + ' depth=' + depth + ' color=' + ctype + (iend ? '' : ' TRUNCATED (no IEND chunk)');
                  if (!iend) extra = ' — the file was cut off; the decode failed on the missing tail, not the header';
                } else if (total >= 2 && bytes[0] === 0xFF && bytes[1] === 0xD8) {
                  var eoi = total >= 2 && bytes[total - 2] === 0xFF && bytes[total - 1] === 0xD9;
                  verdict = 'JPEG' + (eoi ? '' : ' TRUNCATED (no EOI marker)');
                } else {
                  verdict = 'not a PNG (first bytes do not match any known image header)';
                }
                sendKind('crashdiag', 'crash img: ' + url + ' served HTTP ' + status + ' bytes=' + total +
                  ((clen >= 0 && clen !== total) ? ' (Content-Length ' + clen + ' — short transfer)' : '') +
                  ' head=' + head + ' verdict=' + verdict + extra);
              } catch (e2) {}
            }).catch(function (err) {
              sendKind('crashdiag', 'crash img: ' + url + ' served HTTP ' + status + ' but the body could not be read (' + (err && err.message ? err.message : String(err)) + ')');
            });
          }).catch(function (err) {
            sendKind('crashdiag', 'crash img: ' + url + ' fetch threw (' + (err && err.message ? err.message : String(err)) + ')');
          });
        } catch (e) {}
      }
      // Every error-state bitmap in the cache, across the cache
      // shapes the engine can have — and remove each one, so the
      // next isReady call does not throw for it again. Returns
      // the removed bitmaps as { url, state } (state is the
      // bitmap's _loadingState, 'error' when it has none).
      // Never throws. Build 145: the state rides along so the
      // isReady swallow line can name it.
      function removeErrorBitmaps() {
        var removed = [];
        try {
          var IM = (typeof window.ImageManager !== 'undefined') ? window.ImageManager : null;
          if (!IM) return removed;
          var isErr = function (b) { try { return b && typeof b.isError === 'function' && b.isError(); } catch (e) { return false; } };
          var urlOf = function (b) { try { return (b && b.url) ? String(b.url) : '(no url)'; } catch (e) { return '(no url)'; } };
          var stateOf = function (b) {
            try { if (b && b._loadingState) return String(b._loadingState); } catch (e) {}
            try { return isErr(b) ? 'error' : '?'; } catch (e) { return '?'; }
          };
          // YEP shape (device-proven, YEP L7899):
          // ImageManager.cache._inner[key].item
          try {
            var inner = IM.cache && IM.cache._inner;
            if (inner) {
              for (var k in inner) {
                try {
                  var ent = inner[k];
                  var bmp = (ent && ent.item) ? ent.item : ent;
                  if (isErr(bmp)) { removed.push({ url: urlOf(bmp), state: stateOf(bmp) }); try { delete inner[k]; } catch (e2) {} }
                } catch (e2) {}
              }
              if (removed.length) return removed;
            }
          } catch (e) {}
          // Stock MV: ImageManager._imageCache._items[key].bitmap
          try {
            var items = IM._imageCache && IM._imageCache._items;
            if (items) {
              for (var k2 in items) {
                try {
                  var b2 = items[k2] && items[k2].bitmap;
                  if (isErr(b2)) { removed.push({ url: urlOf(b2), state: stateOf(b2) }); try { delete items[k2]; } catch (e3) {} }
                } catch (e3) {}
              }
              if (removed.length) return removed;
            }
          } catch (e) {}
          // MZ: ImageManager._cache is a Map (url -> bitmap).
          try {
            var mc = IM._cache;
            if (mc && typeof mc.forEach === 'function' && typeof mc.delete === 'function') {
              var dead = [];
              mc.forEach(function (b3, key3) { if (isErr(b3)) dead.push([key3, b3]); });
              for (var di = 0; di < dead.length; di++) {
                removed.push({ url: urlOf(dead[di][1]) || String(dead[di][0]), state: stateOf(dead[di][1]) });
                try { mc.delete(dead[di][0]); } catch (e4) {}
              }
            }
          } catch (e) {}
        } catch (e) {}
        return removed;
      }
      // Build 145: split a bitmap URL back into the (folder,
      // filename) pair ImageManager.loadBitmap takes
      // ('img/pictures/foo.png' -> folder 'img/pictures',
      // name 'foo'). Returns null when the URL has no
      // img/<folder>/<name> shape. The name is URI-decoded
      // (loadBitmap re-encodes it); a trailing .png / .jpg /
      // .jpeg / .rpgmvp suffix is stripped. A hue is NOT
      // preserved — the retry loads hue 0.
      function parseIsReadyRetryTarget(url) {
        try {
          var s = String(url || '');
          var idx = s.indexOf('img/');
          if (idx < 0) return null;
          var rest = s.slice(idx + 4);
          var slash = rest.indexOf('/');
          if (slash < 0) return null;
          var folder = 'img/' + rest.slice(0, slash);
          var name = rest.slice(slash + 1);
          name = name.replace(/\\.(png|jpg|jpeg|rpgmvp)$/i, '');
          if (!name) return null;
          try { name = decodeURIComponent(name); } catch (e) {}
          return { folder: folder, name: name };
        } catch (e) { return null; }
      }
      function wrapImageManagerIsReady() {
        try {
          if (typeof window.ImageManager === 'undefined' || !ImageManager ||
              typeof ImageManager.isReady !== 'function') return false;
          if (ImageManager.isReady.__iosrpgmImgGuarded) return false;
          var origIsReady = ImageManager.isReady;
          var wrappedIsReady = function () {
            try {
              var readyResult = origIsReady.apply(this, arguments);
              // Build 113: a bitmap the sweeper purged (state
              // 'purged', no pixels) must not veto the scene.
              // Nothing is waiting on it: whoever needs it calls
              // ImageManager.loadBitmap, which decode()s a
              // purged bitmap back to 'requesting'. Only when
              // EVERY unready cache item is purged do we
              // override the false.
              if (readyResult === false) {
                try {
                  var pcache = ImageManager.cache || null;
                  var pinner = pcache ? (pcache._inner || pcache._items || null) : null;
                  if (pinner) {
                    var anyBlocking = false;
                    var anyPurged = false;
                    for (var pk in pinner) {
                      var pent = pinner[pk];
                      var pbm = pent ? (pent.item || pent.bitmap || null) : null;
                      if (!pbm || typeof pbm.isReady !== 'function') continue;
                      if (pbm.isReady()) continue;
                      if (pbm._loadingState === 'purged') { anyPurged = true; continue; }
                      anyBlocking = true;
                      break;
                    }
                    if (!anyBlocking && anyPurged) {
                      try { window.__iosrpgmPurgeReadyOverrides = (window.__iosrpgmPurgeReadyOverrides || 0) + 1; } catch (e3) {}
                      return true;
                    }
                  }
                } catch (e3) {}
              }
              return readyResult;
            } catch (e) {
              var msg = (e && e.message) ? String(e.message) : String(e);
              var m = msg.match(/Failed to load:\\s*(.+)$/);
              var removed = [];
              try { removed = removeErrorBitmaps(); } catch (e2) {}
              // Build 145: per-event swallow record + retry.
              // removed is [{url, state}] now (state is the
              // bitmap's _loadingState); a URL the throw names
              // but the cache no longer holds has state
              // 'unknown'. The scene name comes from
              // SceneManager._scene at throw time. The retry
              // set resets whenever the scene object changes,
              // so one retry is allowed per URL per scene start.
              var sceneName145 = '?';
              var sceneRef145 = null;
              try {
                sceneRef145 = (typeof window.SceneManager !== 'undefined' && SceneManager) ? SceneManager._scene : null;
                if (sceneRef145 && sceneRef145.constructor && sceneRef145.constructor.name) sceneName145 = String(sceneRef145.constructor.name);
              } catch (e2) {}
              try {
                if (sceneRef145 !== isReadyRetrySceneRef) {
                  isReadyRetrySceneRef = sceneRef145;
                  isReadyRetriedUrls = {};
                  isReadyRetryFailedUrls = {};
                }
              } catch (e2) {}
              var removedUrls145 = [];
              for (var ri145 = 0; ri145 < removed.length; ri145++) removedUrls145.push(removed[ri145].url);
              var urls = removedUrls145.slice();
              if (m && m[1] && urls.indexOf(m[1]) < 0) urls.push(m[1]);
              for (var i = 0; i < urls.length; i++) {
                var u = urls[i];
                var uState145 = 'unknown';
                for (var si145 = 0; si145 < removed.length; si145++) {
                  if (removed[si145].url === u) { uState145 = removed[si145].state; break; }
                }
                // Persistent swallow counter (window, like
                // __iosrpgmPurgeReadyOverrides) + the per-event
                // line the heap line forwards (build 145).
                try { window.__iosrpgmIsReadySwallowed = (window.__iosrpgmIsReadySwallowed || 0) + 1; } catch (e2) {}
                sendKind('crashdiag', 'isReady swallowed: ' + u + ', ' + uState145 + ', ' + sceneName145);
                if (!imgSkipLogged[u]) {
                  imgSkipLogged[u] = true;
                  if (removedUrls145.indexOf(u) >= 0) {
                    sendKind('crashdiag', 'crash img skip: error bitmap removed from the cache so the scene can start: ' + u +
                      (urls.length > 1 ? ' (' + urls.length + ' error bitmaps this throw)' : ''));
                  } else {
                    // The throw named a URL that is not in the
                    // cache (any more) — log it as named, not
                    // removed; the diagnosis below still runs.
                    sendKind('crashdiag', 'crash img skip: ImageManager.isReady threw for ' + u + ' but no error bitmap was in the cache — diagnosed, scene allowed to start');
                  }
                }
                try { diagnoseFailedImage(u); } catch (e2) {}
                // Build 145: retry the load once per URL per
                // scene start — re-request through
                // ImageManager.loadBitmap so the bitmap re-enters
                // the cache in 'requesting' state. The server
                // serves its valid 1x1 placeholder PNG for a
                // file that is not a decodable image (build 56),
                // so a re-fetch should decode instead of
                // re-throwing. If the retried bitmap errors
                // again it surfaces as another isReady throw
                // naming the same URL: that is logged as a
                // retry failure and never retried again in this
                // scene — no loop. A retry whose bitmap errors
                // only after the scene has started (isReady is
                // no longer polled then) is NOT detected here;
                // the image simply stays missing.
                try {
                  if (isReadyRetriedUrls[u]) {
                    if (!isReadyRetryFailedUrls[u]) {
                      isReadyRetryFailedUrls[u] = true;
                      try { window.__iosrpgmIsReadyRetryFailed = (window.__iosrpgmIsReadyRetryFailed || 0) + 1; } catch (e2) {}
                      sendKind('crashdiag', 'isReady retry failed: ' + u + ', ' + uState145 + ', ' + sceneName145);
                    }
                  } else {
                    var parsed145 = parseIsReadyRetryTarget(u);
                    if (!parsed145) {
                      sendKind('crashdiag', 'isReady retry skipped: ' + u + ' (could not parse folder/name from the URL)');
                    } else if (typeof window.ImageManager !== 'undefined' && ImageManager && typeof ImageManager.loadBitmap === 'function') {
                      isReadyRetriedUrls[u] = true;
                      try { window.__iosrpgmIsReadyRetried = (window.__iosrpgmIsReadyRetried || 0) + 1; } catch (e2) {}
                      try { ImageManager.loadBitmap(parsed145.folder, parsed145.name); } catch (e2) {}
                      sendKind('crashdiag', 'isReady retry: ' + u + ' -> ' + parsed145.folder + '/' + parsed145.name);
                    }
                  }
                } catch (e2) {}
              }
              if (!urls.length) {
                sendKind('crashdiag', 'crash img skip: ImageManager.isReady threw but no error bitmap was found in the cache (throw was: ' + msg.slice(0, 120) + ')');
              }
              return true;
            }
          };
          wrappedIsReady.__iosrpgmImgGuarded = true;
          ImageManager.isReady = wrappedIsReady;
          return true;
        } catch (e) { return false; }
      }
      // Exposed for GameInput's window 'error' listener + the
      // console.error backstop, so a "Failed to load" that
      // reaches those paths (and never passes postErrorMessage)
      // still gets diagnosed. No-op when the crash script has
      // not run yet.
      try { window.__iosrpgmDiagnoseFailedImage = diagnoseFailedImage; } catch (e) {}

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

      // ---------- MOG _infoText guard + initialize wrap (build 54) ----------
      // Root cause (device log, build 52 test): `refreshInfoText`
      // reads `this._infoText[i]` at MOG:163 and `this._infoText`
      // is undefined — `createInfoTextField()` (MOG's initialize
      // wrapper, L142-146) never set it on this spriteset. Same
      // class as the Drill `_drill_EMS` bug, but a Spriteset
      // field, so the §6B Game_Event backfill cannot cover it.
      // The guard backfills the field the way §6B backfills
      // events, at both places it can be caught:
      //   (a) `Spriteset_Base.prototype.initialize` — wrapped
      //       outermost once MOG is loaded (the poll gates on
      //       `refreshInfoText` existing, and MOG defines it
      //       AFTER the initialize wrapper in the same file, so
      //       MOG's wrapper is already installed when this
      //       lands). After the original returns, a still-
      //       missing `_infoText` means MOG's wrapper did not
      //       run/set it on this instance — backfill it here and
      //       log one `crashdiag` line. Init errors still
      //       propagate (only the post-check is guarded).
      //   (b) `refreshInfoText` itself — the crash site. If
      //       `_infoText` is missing when a refresh fires,
      //       rebuild it via `createInfoTextField()` (or `[]`
      //       if that is unavailable / throws) and log one
      //       `crashdiag` line with the constructor name,
      //       whether `createInfoTextField` exists, and whether
      //       the refresh flag came from the save
      //       (`refreshAtLoad`, recorded at extractSaveContents)
      //       or was set during the session. An existing
      //       `_infoText` array is never touched. Also ensures
      //       `$gameSystem._infoTextData` is an array (a missing
      //       one would throw at L162 instead) and notes it.
      //   The install line also probes the installed
      //   `initialize` source for MOG's wrapper text
      //   (`createInfoTextField` / `_mog_infoText`) — a direct
      //   test of hypothesis (a) (a later plugin replacing
      //   initialize without chaining). A plugin replacing
      //   initialize AFTER this probe would discard this wrap
      //   too, so the probe is a snapshot, not proof — the
      //   post-initialize check and the refresh-site guard are
      //   the live evidence. One control line per session when
      //   the first spriteset initializes WITH `_infoText`
      //   (the normal path works — the crash's spriteset then
      //   bypassed initialize, hypothesis (b)).
      var mogGuardTries = 0;
      var mogGuardTimer = setInterval(function () {
        mogGuardTries++;
        try {
          if (typeof window.Spriteset_Base !== 'undefined' && Spriteset_Base && Spriteset_Base.prototype &&
              typeof Spriteset_Base.prototype.refreshInfoText === 'function') {
            clearInterval(mogGuardTimer);
            var initSrcHasMog = false;
            try {
              var initSrc = Function.prototype.toString.call(Spriteset_Base.prototype.initialize);
              initSrcHasMog = initSrc.indexOf('createInfoTextField') >= 0 || initSrc.indexOf('_mog_infoText') >= 0;
            } catch (e2) {}
            var updateHasRefresh = false;
            try {
              var updSrc = Function.prototype.toString.call(Spriteset_Base.prototype.update);
              updateHasRefresh = updSrc.indexOf('refreshInfoText') >= 0;
            } catch (e2) {}
            send('crash mog guard installed: refreshInfoText + Spriteset_Base.initialize (init source has MOG wrapper=' + initSrcHasMog + ', update calls refreshInfoText=' + updateHasRefresh + ')');
            var mogInitOkLogged = false;
            var mogGuardLogCount = 0;
            function mogGuardLog(msg) {
              try {
                if (mogGuardLogCount >= 5) return;
                mogGuardLogCount++;
                sendKind('crashdiag', msg);
              } catch (e2) {}
            }
            function mogCtorName(obj) {
              try {
                if (obj && obj.constructor && obj.constructor.name) return String(obj.constructor.name);
              } catch (e2) {}
              return '?';
            }
            function mogBackfillInfoText(obj) {
              // Returns 'createInfoTextField' / '[]' / 'exists' /
              // 'failed' — never throws.
              try {
                if (obj._infoText) return 'exists';
                var hasField = false;
                try { hasField = (typeof obj.createInfoTextField === 'function'); } catch (e2) {}
                if (hasField) {
                  try { obj.createInfoTextField(); } catch (e2) {}
                  if (obj._infoText) return 'createInfoTextField';
                }
                try { obj._infoText = []; } catch (e2) {}
                return obj._infoText ? '[]' : 'failed';
              } catch (e2) { return 'failed'; }
            }
            function mogRefreshState() {
              var st = { atLoad: 'unknown', now: false, dataLen: -1, dataFixed: false };
              try {
                if (typeof window.__iosrpgmInfoTextRefreshAtLoad !== 'undefined') {
                  st.atLoad = window.__iosrpgmInfoTextRefreshAtLoad ? 'true' : 'false';
                }
              } catch (e2) {}
              try {
                var gs = (typeof window.$gameSystem !== 'undefined') ? window.$gameSystem : null;
                if (gs) {
                  st.now = !!gs._infoTextDataRefresh;
                  if (gs._infoTextData && typeof gs._infoTextData.length === 'number') {
                    st.dataLen = gs._infoTextData.length;
                  } else {
                    try { gs._infoTextData = []; st.dataFixed = true; st.dataLen = 0; } catch (e2) {}
                  }
                }
              } catch (e2) {}
              return st;
            }
            if (typeof Spriteset_Base.prototype.initialize === 'function' &&
                !Spriteset_Base.prototype.initialize.__iosrpgmMogGuarded) {
              var origSprBaseInit = Spriteset_Base.prototype.initialize;
              var guardedSprBaseInit = function () {
                var r = origSprBaseInit.apply(this, arguments);
                try {
                  if (!this._infoText) {
                    var via = mogBackfillInfoText(this);
                    mogGuardLog('crash mog diag: initialize returned with _infoText=undefined ctor=' + mogCtorName(this) +
                      ' initHasMog=' + initSrcHasMog + ' — backfilled via ' + via);
                  } else if (!mogInitOkLogged) {
                    mogInitOkLogged = true;
                    sendKind('crashdiag', 'crash mog diag: first Spriteset_Base.initialize set _infoText (ctor=' + mogCtorName(this) + ') — normal path OK');
                  }
                } catch (e2) {}
                return r;
              };
              guardedSprBaseInit.__iosrpgmGuarded = true;
              Spriteset_Base.prototype.initialize = guardedSprBaseInit;
            }
            if (!Spriteset_Base.prototype.refreshInfoText.__iosrpgmGuarded) {
              var origRefreshInfoText = Spriteset_Base.prototype.refreshInfoText;
              var guardedRefreshInfoText = function () {
                try {
                  if (!this._infoText) {
                    var hasField = false;
                    try { hasField = (typeof this.createInfoTextField === 'function'); } catch (e2) {}
                    var via2 = mogBackfillInfoText(this);
                    var st = mogRefreshState();
                    mogGuardLog('crash mog guard: _infoText missing on ' + mogCtorName(this) +
                      ' — backfilled via ' + via2 + ' createInfoTextField=' + (hasField ? 'exists' : 'missing') +
                      ' refreshAtLoad=' + st.atLoad + ' refreshNow=' + st.now +
                      ' infoTextDataLen=' + st.dataLen + ' infoTextDataFixed=' + st.dataFixed);
                  } else {
                    // Field exists — still make sure the data it
                    // iterates is an array (L162 would throw
                    // otherwise). Silent when nothing is fixed.
                    var st2 = mogRefreshState();
                    if (st2.dataFixed) {
                      mogGuardLog('crash mog guard: $gameSystem._infoTextData was missing on ' + mogCtorName(this) + ' — set to []');
                    }
                  }
                } catch (e2) {}
                return origRefreshInfoText.apply(this, arguments);
              };
              guardedRefreshInfoText.__iosrpgmGuarded = true;
              Spriteset_Base.prototype.refreshInfoText = guardedRefreshInfoText;
            }
          } else if (mogGuardTries >= 300) {
            clearInterval(mogGuardTimer);
            send('crash mog guard: Spriteset_Base.refreshInfoText never appeared after 30s — no MOG guard installed (game has no MOG_AnimatedText?)');
          }
        } catch (e) { clearInterval(mogGuardTimer); }
      }, 100);

      // ---------- load + _drill_EMS count diagnostics (build 51, revised brief) ----------
      // Build 52: the two load lines now post as kind 'crashdiag' (ring)
      // instead of kind 'crash' (main log only) — build 51's log proved
      // the 2000-line cap evicts them before Jose sends the log.
      // The §6B generic backfill (below) rides the same install poll.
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
                  sendKind('crashdiag', 'crash load: slot=' + savefileId + ' header=' + hText);
                  lastLoadSlot = savefileId;
                } catch (e2) {}
                return origLoadGame.apply(this, arguments);
              };
              wrappedLoadGame.__iosrpgmWrapped = true;
              DataManager.loadGame = wrappedLoadGame;
            }
            // Build 52 — §6B generic backfill (Claude): the
            // _drill_EMS guard exposed a second crash
            // (MOG_AnimatedText:163 on a different save), same
            // class — a field created only in initialize() is
            // missing from a JsonEx-restored old save. After
            // extractSaveContents, for each map event construct
            // a fresh Game_Event and copy any OWN property the
            // loaded object lacks; NEVER overwrite saved state.
            // Full construction when the map data is there
            // ($dataMap.events[eventId] exists — runs every
            // initialize alias, including the plugin ones);
            // otherwise a character-initialize-only template
            // (Object.create(Game_Event.prototype) +
            // Game_Character.prototype.initialize — map-data
            // free, so it works on a fresh boot from the title
            // when $dataMap is still null). Page-derived field
            // NAMES are fixed by clearPageSettings and already
            // present on any saved event, so a stale $dataMap
            // can only supply init-time/plugin fields here.
            // Per-event try/catch so one bad event can't break
            // the load; events with no entry in $dataMap.events
            // are skipped. One summary line as kind 'crashdiag'
            // (ring): events backfilled / total, properties
            // added, ms, property names (first 8, deduped) — so
            // the next log shows whether the MOG field was
            // among them.
            if (typeof DataManager.extractSaveContents === 'function' &&
                !DataManager.extractSaveContents.__iosrpgmWrapped) {
              var origExtract = DataManager.extractSaveContents;
              var wrappedExtract = function (contents) {
                var r = origExtract.apply(this, arguments);
                // Build 54 — record whether the save itself had
                // $gameSystem._infoTextDataRefresh set (MOG data
                // in the save) and how many info-text entries it
                // carries, so the MOG guard line can say whether
                // the refresh flag came from the save or was set
                // during the session. Unknown (never extracted)
                // stays undefined until the first load.
                try {
                  var gs54 = (typeof window.$gameSystem !== 'undefined') ? window.$gameSystem : null;
                  window.__iosrpgmInfoTextRefreshAtLoad = !!(gs54 && gs54._infoTextDataRefresh);
                  window.__iosrpgmInfoTextDataLenAtLoad = (gs54 && gs54._infoTextData) ? gs54._infoTextData.length : -1;
                } catch (e2) {}
                try {
                  var t0 = Date.now();
                  var evs = ($gameMap && typeof $gameMap.events === 'function') ? $gameMap.events() : null;
                  var totalEv = evs ? evs.length : 0;
                  var backfilled = 0, propsAdded = 0;
                  var namesSeen = {}, namesList = [];
                  if (evs && typeof window.Game_Event === 'function' &&
                      typeof window.Game_Character === 'function') {
                    for (var bi = 0; bi < evs.length; bi++) {
                      try {
                        var ev = evs[bi];
                        if (!ev || typeof ev.eventId !== 'function') continue;
                        var eid = ev.eventId();
                        // When $dataMap exists but has no entry for this
                        // event, skip it (not this map's event). When
                        // $dataMap is null (fresh boot from the title),
                        // proceed: the fallback template below needs no
                        // map data, so the backfill still runs.
                        var dataEv = ($dataMap && $dataMap.events) ? $dataMap.events[eid] : null;
                        if ($dataMap && !dataEv) continue;
                        var fresh = null;
                        try {
                          fresh = new Game_Event($gameMap.mapId(), eid);
                        } catch (e4) { fresh = null; }
                        if (!fresh) {
                          try {
                            fresh = Object.create(Game_Event.prototype);
                            Game_Character.prototype.initialize.call(fresh);
                            fresh._mapId = $gameMap.mapId();
                            fresh._eventId = eid;
                          } catch (e4) { fresh = null; }
                        }
                        if (!fresh) continue;
                        var added = 0;
                        for (var pk in fresh) {
                          if (!Object.prototype.hasOwnProperty.call(fresh, pk)) continue;
                          if (Object.prototype.hasOwnProperty.call(ev, pk)) continue;
                          try { ev[pk] = fresh[pk]; added++; } catch (e4) {}
                          if (!namesSeen[pk]) { namesSeen[pk] = true; namesList.push(pk); }
                        }
                        if (added > 0) { backfilled++; propsAdded += added; }
                      } catch (e3) {}
                    }
                  }
                  var ms = Date.now() - t0;
                  sendKind('crashdiag', 'crash backfill: events=' + backfilled + '/' + totalEv +
                    ' propsAdded=' + propsAdded + ' ms=' + ms +
                    ' props=[' + namesList.slice(0, 8).join(',') + ']' +
                    (namesList.length > 8 ? ' (+' + (namesList.length - 8) + ' more)' : ''));
                } catch (e2) {}
                return r;
              };
              wrappedExtract.__iosrpgmWrapped = true;
              DataManager.extractSaveContents = wrappedExtract;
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
                    sendKind('crashdiag', 'crash load: slot=' + slot + ' map setup: _drill_EMS missing=' + missing + '/' + total +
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
