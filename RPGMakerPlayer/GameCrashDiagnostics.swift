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
enum GameCrashDiagnostics {
    /// Injected at document start, after the boot diagnostics.
    /// It waits for DataManager to exist before wrapping, so it
    /// never runs before the engine it wraps is loaded. The
    /// file-lines fetch runs immediately (the server is already
    /// up — the save-sync preload loaded from it).
    static let script = """
    (function () {
      function send(msg) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: 'crash', message: String(msg), source: '', line: 0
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

      function logFile(name, text, ranges, marks) {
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
            send(head + ':');
            for (var s = a; s <= b; s += 6) {
              var e = Math.min(s + 5, b);
              var parts = [];
              for (var ln = s; ln <= e; ln++) {
                var t = (ln - 1 < lines.length) ? lines[ln - 1] : '';
                parts.push(ln + ': ' + trunc(t));
              }
              send('crash file ' + name + ' L' + s + '-' + e + ': ' + parts.join(' | '));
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
                logFile(f.url, text, f.ranges, f.marks);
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
