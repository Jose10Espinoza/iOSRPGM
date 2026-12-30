import Foundation

/// Known game fixes (build 152).
///
/// Player-side workarounds for three game-data bugs in one RPG Maker
/// game (proven from the game's own event data and a Dec 29 desktop
/// playthrough — see hidden_files/build-152-brief.md). All three are
/// opt-in, logged, and gated by the "Known game fixes" setting
/// (AppSettings.gameFixRouteWatchdog / gameFixStoryRepair, both
/// default ON). Nothing here edits the game's files on disk; the
/// CE87 patch edits the in-memory $dataCommonEvents only, and the
/// 388 repair edits one story variable in memory, once, with a log
/// line. The settings are injected as window.__iosrpgmGameFixes
/// before this script (PlayerView, bisect pattern); absent flags
/// default ON.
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
///    205/505 block exactly as build 150 does.
/// 2. CE87 double-advance guard — (a) PREVENT: patch
///    $dataCommonEvents[87] once at database load, removing the CE89
///    call from the var211==4 branch (idx 88) so the 1277 dinner no
///    longer advances var100 twice and skips the Map388 send-off
///    gate; (b) REPAIR: a one-shot repair for a player already stuck
///    on Map388 at var100=1279/var211=4 — set var100 to 1278 and
///    re-refresh the map's events so Map388 EV001 re-decides its
///    page as p2 (the send-off). The page is decided at setup time,
///    so the refresh is required, not optional.
/// 3. (Telemetry lives in GameMemoryDiagnostics, not here.)
///
/// The script is a self-contained IIFE. It only polls for engine
/// objects (250 ms for the patch/hooks, 100 ms for the watchdog)
/// and never touches game logic, pictures, saves, or the splash
/// watchdog. Every action logs to the persistent diagnostics file
/// via kind 'evictlog' (the console handler routes it to logDiag).
enum GameFixes {
    static let script = """
    (function () {
      // Build 152 — known game fixes. Flags arrive as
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

      // ---- CE87 patch (prevent) ----
      // $dataCommonEvents[87] '温泉-时段推进': [1] var211 += 1, then
      // the IF var211==4 branch (idx 82) calls CE89 at idx 88 — the
      // second advance that skips the Map388 send-off gate
      // (var100==1278). Replace that one call with a Wait-0 no-op,
      // once per session, ONLY when the shape matches exactly
      // (another game's CE87 must never be patched). The engine
      // reads the common-event list at call time (command 117), so
      // patching at database load lands long before the dinner.
      var ce87Done = false;
      var ce87Tries = 0;
      var ce87Timer = setInterval(function () {
        if (ce87Done) { clearInterval(ce87Timer); return; }
        if (++ce87Tries > 480) { clearInterval(ce87Timer); return; }
        try {
          var ce = (typeof $dataCommonEvents !== 'undefined') ? $dataCommonEvents : null;
          if (!ce || !ce[87] || !Array.isArray(ce[87].list)) return;
          var list = ce[87].list;
          var c82 = list[82], c88 = list[88];
          var shapeOk = c82 && c82.code === 111 && c82.parameters &&
            c82.parameters[0] === 1 && c82.parameters[1] === 211 &&
            c82.parameters[2] === 0 && c82.parameters[3] === 4 &&
            c88 && c88.code === 117 && c88.parameters && c88.parameters[0] === 89;
          ce87Done = true;
          clearInterval(ce87Timer);
          if (!shapeOk) {
            send('evictlog', 'ce87Patch: skipped (shape mismatch)');
            return;
          }
          if (!STORY_REPAIR_ON) {
            send('evictlog', 'ce87Patch: skipped (story repair off)');
            return;
          }
          var indent = (c88.indent === undefined || c88.indent === null) ? 1 : c88.indent;
          list[88] = { code: 230, indent: indent, parameters: [0] };
          send('evictlog', 'ce87Patch: removed CE89 from var211==4 branch (idx 88)');
        } catch (e) {}
      }, 250);

      // ---- 388 repair (one-shot) ----
      // On map setup AND scene start: if mapId===388 &&
      // var100===1279 && var211===4, set var100 to 1278 once and
      // re-refresh the map's events (the page is decided at setup
      // time, so the refresh is what moves Map388 EV001 from page
      // 3 back to page 2 — the send-off). Both hooks call the same
      // helper: the transfer path runs setup via performTransfer
      // in onMapLoaded, while a save loaded on 388 does NOT run
      // setup (the map objects are restored from the save), so
      // start is the backstop. Once per session, so it cannot loop.
      var storyRepaired = false;
      function tryStoryRepair(where) {
        if (storyRepaired || !STORY_REPAIR_ON) return;
        try {
          if (typeof $gameMap === 'undefined' || !$gameMap) return;
          if (typeof $gameVariables === 'undefined' || !$gameVariables) return;
          if ($gameMap._mapId !== 388) return;
          if ($gameVariables.value(100) !== 1279) return;
          if ($gameVariables.value(211) !== 4) return;
          storyRepaired = true;
          $gameVariables.setValue(100, 1278);
          try {
            var evs = $gameMap.events();
            for (var i = 0; i < evs.length; i++) {
              if (evs[i] && typeof evs[i].refresh === 'function') evs[i].refresh();
            }
          } catch (e) {}
          send('evictlog', 'storyRepair: 388@1279 v211=4 -> v100=1278 (' + where + ')');
        } catch (e) {}
      }
      var hooksDone = false;
      var hookTries = 0;
      var hookTimer = setInterval(function () {
        if (hooksDone) { clearInterval(hookTimer); return; }
        if (++hookTries > 480) { clearInterval(hookTimer); return; }
        try {
          if (typeof Game_Map !== 'undefined' && Game_Map.prototype && Game_Map.prototype.setup && !Game_Map.prototype.__iosrpgm152Setup) {
            var origSetup = Game_Map.prototype.setup;
            Game_Map.prototype.setup = function (mapId) {
              var r = origSetup.call(this, mapId);
              tryStoryRepair('setup');
              return r;
            };
            Game_Map.prototype.__iosrpgm152Setup = true;
          }
          if (typeof Scene_Map !== 'undefined' && Scene_Map.prototype && Scene_Map.prototype.start && !Scene_Map.prototype.__iosrpgm152Start) {
            var origStart = Scene_Map.prototype.start;
            Scene_Map.prototype.start = function () {
              var r = origStart.call(this);
              tryStoryRepair('start');
              return r;
            };
            Scene_Map.prototype.__iosrpgm152Start = true;
          }
          if (typeof Game_Map !== 'undefined' && Game_Map.prototype && Game_Map.prototype.__iosrpgm152Setup &&
              typeof Scene_Map !== 'undefined' && Scene_Map.prototype && Scene_Map.prototype.__iosrpgm152Start) {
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
