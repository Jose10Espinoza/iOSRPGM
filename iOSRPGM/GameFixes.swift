import Foundation

/// Known game fixes (build 153).
///
/// Player-side workarounds for game-data bugs in one RPG Maker game
/// (proven from the game's own event data and a Dec 29 desktop
/// playthrough — see hidden_files/build-153-brief.md). All are opt-in,
/// logged, and gated by the "Known game fixes" setting
/// (AppSettings.gameFixRouteWatchdog / gameFixStoryRepair, both
/// default ON). Nothing here edits the game's files on disk; the CE87
/// guard works at runtime (it suppresses a duplicate story advance),
/// and the 388 repair edits one story variable in memory, once, with
/// a log line. The settings are injected as
/// window.__iosrpgmGameFixes before this script (PlayerView, bisect
/// pattern); absent flags default ON.
///
/// 1. Route-wait watchdog — generalises the build-150 skip. The 411
///    restroom wedge is a non-skippable move route into an impassable
///    tile: the engine only advances _moveRouteIndex when the move
///    succeeds or the route is skippable (rpg_objects.js,
///    advanceMoveRouteIndex), so a failed non-skippable move leaves
///    the index frozen and the interpreter waits on 'route' forever.
///    The watchdog watches the map interpreter (and its child) for a
///    route wait whose forcing character's route index and position
///    have not changed for >= 180 frames, then skips past the wedged
///    205/505 block exactly as build 150 does. Device-proven in
///    build 152 (fired on 411 idx 22 -> 25).
/// 2. CE87 runtime guard — REPLACES the build-152 static ==4 patch.
///    Build 152 removed the CE89 call from CE87's var211==4 branch
///    only, but Jose's var211 is 7 (not 3), and CE87 calls CE89 from
///    SIX branches (var211==19/16/11/10/7/4). A static removal of all
///    six would break seven free-time callers (CE628, Map396 EV21,
///    Map400 EV44/EV63, Map412 EV28, Map413 EV22, Map427 EV21) that
///    rely on CE87's CE89 as their SOLE story advance — they advance
///    time via CE87 and the story advances at the trigger periods.
///    So build 153 suppresses CE87's CE89 ONLY when the caller
///    already called CE89 in the same beat (the double-advance case,
///    e.g. the 1277 dinner: CE89 then CE87). Implemented by wrapping
///    Game_Interpreter.prototype.command117 and tracking the beat
///    (mapId + map-event id). A CE89 call from inside CE87's list is
///    suppressed when the beat flag is set; a direct CE89 call is
///    never suppressed; a CE87 call with no preceding direct CE89
///    (free time) is allowed. The beat is defined by the event
///    execution, not by frames/time, because CE87 shows dialogue
///    before its CE89 (the player may take seconds to read it).
///    Covers all six branches, preserves free-time advances.
/// 3. 388 repair (one-shot) — generalised to ANY var211. If the
///    player is on Map388 at var100=1279 (regardless of var211), set
///    var100 to 1278 once and re-refresh the map's events so Map388
///    EV001 re-decides its page as p2 (the send-off). The page is
///    decided at setup time, so the refresh is required, not
///    optional. Once per session, so it cannot loop.
/// 4. (Telemetry lives in GameMemoryDiagnostics, not here.)
///
/// The script is a self-contained IIFE. It only polls for engine
/// objects (250 ms for the hooks/wrapper, 100 ms for the watchdog)
/// and never touches game logic, pictures, saves, or the splash
/// watchdog. Every action logs to the persistent diagnostics file
/// via kind 'evictlog' (the console handler routes it to logDiag).
/// The hook/wrapper poll has NO try cap (build 152's 480-try cap
/// could silently expire) — it polls until installed, then stops,
/// and re-checks on every Scene_Map start.
enum GameFixes {
    static let script = """
    (function () {
      // Build 153 — known game fixes. Flags arrive as
      // window.__iosrpgmGameFixes, injected before this script;
      // absent flags = both fixes on (the settings default ON).
      var FLAGS = {};
      try { FLAGS = window.__iosrpgmGameFixes || {}; } catch (e) { FLAGS = {}; }
      var ROUTE_WATCHDOG_ON = FLAGS.routeWatchdog !== false;
      var STORY_REPAIR_ON = FLAGS.storyRepair !== false;

      function send(kind, msg) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: kind, message: String(msg), source: '', line: 0
          });
        } catch (e) {}
      }

      // ---- CE87 runtime guard (prevent) ----
      // $dataCommonEvents[87] '温泉-时段推进': [1] var211 += 1, then
      // the IF var211==N branches call CE89 (var100 += 1) at
      // var211==19 (idx 11), ==16 (idx 24), ==11 (idx 32), ==10
      // (idx 57), ==7 (idx 72), ==4 (idx 88). The 1277 dinner
      // (Map386 EV012 p4) calls CE89 itself (1277->1278) and then
      // CE87; if CE87's branch also calls CE89, var100 goes to 1279
      // and skips the Map388 send-off gate (var100==1278). But
      // seven free-time callers (CE628, Map396 EV21, Map400 EV44,
      // Map400 EV63, Map412 EV28, Map413 EV22, Map427 EV21) rely
      // on CE87's CE89 as their SOLE story advance, so the CE89
      // calls must NOT be removed statically. Instead, wrap
      // Game_Interpreter.prototype.command117 and suppress a CE89
      // call that comes FROM inside CE87's list ONLY when the
      // caller already called CE89 in the same beat. A direct CE89
      // call is never suppressed (many events legitimately call
      // CE89 2-5x in one list), and a CE87 call with no preceding
      // direct CE89 (free time) is allowed, so the story still
      // advances at the trigger periods. The beat is (mapId,
      // map-event id); it auto-resets when a new event/map starts,
      // so it is immune to how long the player takes to read
      // CE87's dialogue (shown before its CE89). Fail open: if
      // anything is unavailable, allow the call.
      var ce89Beat = { active: false, mapId: -1, eventId: -1 };
      function currentBeatKey() {
        try {
          if (typeof $gameMap !== 'undefined' && $gameMap && $gameMap._interpreter) {
            return { mapId: $gameMap._mapId, eventId: $gameMap._interpreter._eventId };
          }
        } catch (e) {}
        return null;
      }
      function maybeResetBeat() {
        var k = currentBeatKey();
        if (!k) { ce89Beat.active = false; return; }
        if (ce89Beat.mapId !== k.mapId || ce89Beat.eventId !== k.eventId) {
          ce89Beat.active = false;
          ce89Beat.mapId = k.mapId;
          ce89Beat.eventId = k.eventId;
        }
      }
      function markBeat() {
        var k = currentBeatKey();
        if (k) { ce89Beat.active = true; ce89Beat.mapId = k.mapId; ce89Beat.eventId = k.eventId; }
        else { ce89Beat.active = true; }
      }
      function getCE87List() {
        try {
          if (typeof $dataCommonEvents !== 'undefined' && $dataCommonEvents && $dataCommonEvents[87] && Array.isArray($dataCommonEvents[87].list)) {
            return $dataCommonEvents[87].list;
          }
        } catch (e) {}
        return null;
      }
      var cmd117Installed = false;
      function installCommand117Wrapper() {
        if (cmd117Installed) return true;
        try {
          if (typeof Game_Interpreter === 'undefined' || !Game_Interpreter.prototype || typeof Game_Interpreter.prototype.command117 !== 'function') return false;
          if (Game_Interpreter.prototype.__iosrpgm153Cmd117) { cmd117Installed = true; return true; }
          if (!STORY_REPAIR_ON) {
            send('evictlog', 'ce87Patch: skipped (story repair off)');
            cmd117Installed = true;
            return true;
          }
          var orig117 = Game_Interpreter.prototype.command117;
          Game_Interpreter.prototype.command117 = function () {
            try {
              maybeResetBeat();
              var p = (this._params && this._params.length > 0) ? this._params[0] : undefined;
              if (p === 89) {
                var list87 = getCE87List();
                var fromCE87 = !!(list87 && this._list === list87);
                if (fromCE87) {
                  if (ce89Beat.active) {
                    var v211 = -1, v100 = -1;
                    try { v211 = $gameVariables.value(211); v100 = $gameVariables.value(100); } catch (e) {}
                    var k = currentBeatKey();
                    send('evictlog', 'ce89Guard: suppressed CE89 from CE87 (idx ' + this._index + ') — double-advance prevented (var100=' + v100 + ', var211=' + v211 + ', map=' + (k ? k.mapId : '?') + ' event=' + (k ? k.eventId : '?') + ')');
                    return true;
                  }
                  markBeat();
                  return orig117.call(this);
                }
                markBeat();
                return orig117.call(this);
              }
              return orig117.call(this);
            } catch (e) {
              try { return orig117.call(this); } catch (e2) { return true; }
            }
          };
          Game_Interpreter.prototype.__iosrpgm153Cmd117 = true;
          cmd117Installed = true;
          send('evictlog', 'ce87Patch: runtime guard installed (CE87 CE89 suppressed only after a direct CE89 in the same beat)');
          return true;
        } catch (e) { return false; }
      }

      // ---- 388 repair (one-shot, any var211) ----
      // On map setup AND scene start: if mapId===388 &&
      // var100===1279 (REGARDLESS of var211), set var100 to 1278
      // once and re-refresh the map's events (the page is decided
      // at setup time, so the refresh is what moves Map388 EV001
      // from page 3 back to page 2 — the send-off). Both hooks call
      // the same helper: the transfer path runs setup via
      // performTransfer in onMapLoaded, while a save loaded on 388
      // does NOT run setup (the map objects are restored from the
      // save), so start is the backstop. Once per session, so it
      // cannot loop. Generalised from build 152 (which required
      // var211===4) because the double-advance can now come from
      // any of CE87's six branches (var211==19/16/11/10/7/4).
      var storyRepaired = false;
      function tryStoryRepair(where) {
        if (storyRepaired || !STORY_REPAIR_ON) return;
        try {
          if (typeof $gameMap === 'undefined' || !$gameMap) return;
          if (typeof $gameVariables === 'undefined' || !$gameVariables) return;
          if ($gameMap._mapId !== 388) return;
          if ($gameVariables.value(100) !== 1279) return;
          var v211 = $gameVariables.value(211);
          storyRepaired = true;
          $gameVariables.setValue(100, 1278);
          try {
            var evs = $gameMap.events();
            for (var i = 0; i < evs.length; i++) {
              if (evs[i] && typeof evs[i].refresh === 'function') evs[i].refresh();
            }
          } catch (e) {}
          send('evictlog', 'storyRepair: 388@1279 v211=' + v211 + ' -> v100=1278 (' + where + ')');
        } catch (e) {}
      }
      var hooksDone = false;
      var hookTimer = setInterval(function () {
        if (hooksDone) { clearInterval(hookTimer); return; }
        try {
          if (typeof Game_Map !== 'undefined' && Game_Map.prototype && Game_Map.prototype.setup && !Game_Map.prototype.__iosrpgm153Setup) {
            var origSetup = Game_Map.prototype.setup;
            Game_Map.prototype.setup = function (mapId) {
              var r = origSetup.call(this, mapId);
              tryStoryRepair('setup');
              return r;
            };
            Game_Map.prototype.__iosrpgm153Setup = true;
          }
          if (typeof Scene_Map !== 'undefined' && Scene_Map.prototype && Scene_Map.prototype.start && !Scene_Map.prototype.__iosrpgm153Start) {
            var origStart = Scene_Map.prototype.start;
            Scene_Map.prototype.start = function () {
              var r = origStart.call(this);
              installCommand117Wrapper();
              tryStoryRepair('start');
              return r;
            };
            Scene_Map.prototype.__iosrpgm153Start = true;
          }
          installCommand117Wrapper();
          if (typeof Game_Map !== 'undefined' && Game_Map.prototype && Game_Map.prototype.__iosrpgm153Setup &&
              typeof Scene_Map !== 'undefined' && Scene_Map.prototype && Scene_Map.prototype.__iosrpgm153Start &&
              cmd117Installed) {
            hooksDone = true;
            clearInterval(hookTimer);
          }
        } catch (e) {}
      }, 250);

      // ---- Route-wait watchdog ----
      // If the map interpreter (or its child) waits on a move route
      // ('route') whose forcing character's route index and position
      // have not changed for >= 180 frames, and the route is not
      // skippable, skip past the wedged 205/505 block (the build-150
      // skip). A skippable route advances on failure by itself, so
      // it never fires; a progressing route (index or position
      // moving) resets the timer. 100 ms sampling against
      // Graphics.frameCount (~3 s at 60 fps); falls back to wall
      // time when frameCount is unavailable.
      var WATCHDOG_FRAMES = 180;
      var WATCHDOG_FALLBACK_MS = 3000;
      var wdMain = null, wdChild = null;
      function frameNow() {
        try {
          if (typeof Graphics !== 'undefined' && Graphics && typeof Graphics.frameCount === 'number') return Graphics.frameCount;
        } catch (e) {}
        return -1;
      }
      function skipRouteBlock(ip) {
        try {
          if (!ip._list || ip._waitMode !== 'route') return 'not-route-wait';
          var list = ip._list, i = ip._index, start = i;
          while (i < list.length && (list[i].code === 205 || list[i].code === 505)) i++;
          if (i > start) {
            ip._index = i; ip._waitMode = ''; ip._waitCount = 0;
            return 'skipped:' + start + '->' + i;
          }
          if (typeof ip.clear === 'function') { ip.clear(); return 'cleared-fallback'; }
          return 'no-clear';
        } catch (e) { return 'error:' + (e && e.message ? e.message : String(e)); }
      }
      function checkRouteWait(ip, isChild) {
        var st = isChild ? wdChild : wdMain;
        function setSt(v) { if (isChild) wdChild = v; else wdMain = v; }
        if (!ip || ip._waitMode !== 'route') { setSt(null); return; }
        var ch = ip._character;
        if (!ch || !ch._moveRoute || ch._moveRoute.skippable) { setSt(null); return; }
        var f = frameNow();
        var nowMs = Date.now();
        var mapId = (typeof $gameMap !== 'undefined' && $gameMap) ? $gameMap._mapId : '?';
        var key = mapId + ':' + ip._eventId + ':' + ip._index;
        var ri = ch._moveRouteIndex, x = ch.x, y = ch.y;
        if (!st || st.key !== key || st.ri !== ri || st.x !== x || st.y !== y) {
          setSt({ key: key, ri: ri, x: x, y: y, f: f, ms: nowMs });
          return;
        }
        var stalled = false;
        var frames = -1;
        if (f >= 0 && st.f >= 0) { frames = f - st.f; stalled = frames >= WATCHDOG_FRAMES; }
        else { stalled = (nowMs - st.ms) >= WATCHDOG_FALLBACK_MS; }
        if (!stalled) return;
        var wedgedIdx = ip._index;
        var outcome = skipRouteBlock(ip);
        setSt(null);
        send('evictlog', 'routeWatchdog: ev=' + ip._eventId + ' map=' + mapId + ' idx=' + wedgedIdx + ' routeIdx=' + ri + ' frames=' + (frames >= 0 ? frames : '?') + (isChild ? ' child=1' : '') + ' result=' + outcome);
      }
      setInterval(function () {
        if (!ROUTE_WATCHDOG_ON) return;
        try {
          if (typeof $gameMap === 'undefined' || !$gameMap) return;
          var ip = $gameMap._interpreter;
          if (!ip) return;
          checkRouteWait(ip, false);
          if (ip._childInterpreter) checkRouteWait(ip._childInterpreter, true);
        } catch (e) {}
      }, 100);
    })();
    """
}
