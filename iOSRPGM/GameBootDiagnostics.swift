import Foundation

/// Boot diagnostics (build 31).
///
/// The problem: a second game ("Armored Suit Solgante - Expansion
/// DLC v2.01") black-screens on boot and the old log cannot see why.
/// The session (2026-12-08T00:59:49–01:00:12Z) shows navigation
/// finishing, the 4 default MZ system SEs 404ing
/// (`audio/se/Cursor4.ogg_` etc., "no sibling"), and then nothing
/// — no JS error, no further requests — for ~23 s until exit. A
/// black screen with no error and no requests means the boot is
/// stuck waiting on something the old logging never inspected:
/// the scene never advancing, the database never loading, or a
/// bitmap/audio buffer never becoming ready.
///
/// This shim therefore watches the boot from inside the page and
/// reports, once per second, what the boot is actually waiting on:
/// - Engine (MV vs MZ, from `Utils.RPGMAKER_NAME` + the loaded
///   core script name), Graphics size, canvas size, webview size.
/// - Scene transitions (wraps `SceneManager.goto` / `push`), so
///   the log shows `Boot -> Title` or the absence of it.
/// - `DataManager.isDatabaseLoaded()` and
///   `ImageManager.isReady()`, plus the list of not-ready bitmaps
///   with their URL and state (ready / error / loading state /
///   underlying image complete + natural size). Bitmap URLs are
///   recorded by wrapping `ImageManager.loadBitmap` (MV bitmaps
///   don't keep their source URL), same technique as build 30.
/// - `AudioManager` pending buffers (bgm/bgs/me + the se list),
///   each with ready/error state and URL.
///
/// It only logs on change — a healthy boot is one install line, a
/// couple of scene lines, and silence — plus a "still waiting"
/// line every 10 s while stuck in the boot scene, so a 23 s black
/// screen costs ~3 lines, not 23. Everything is guarded: the shim
/// never throws, never touches the game, and if the game scripts
/// never load at all it says so once after 30 s instead of
/// staying silent.
///
/// Posts via the existing `rpgConsole` handler (kind `boot`), so
/// lines appear as `js boot: …` in the debug log, under the same
/// 50-message cap and dedupe as the other JS lines.
/// Build 43 — stuck-scene proof. The Solgante splash sits at
/// Splash_Screen for 37 s with no error and no advance, and the
/// old poll only logged "still waiting" for Scene_Boot, so the
/// log stayed silent about the stall. A boot-adjacent scene
/// (Scene_Boot, Scene_Base, Splash_Screen) unchanged for 10 s now
/// logs one line every 10 s with Graphics.frameCount (+delta,
/// which proves the rAF/PIXI loop ticks), document.hasFocus(),
/// whether the scene started, the ImageManager/EffectManager/
/// FontManager readiness gate, and — for Splash_Screen — the
/// splash plugin's own counters plus the font states. Scene_Title
/// is excluded: sitting at the title is legitimate idle. The
/// force-advance itself lives in GameSplashWatchdog.swift; this
/// file only proves what is stuck.
/// Build 55 — stock MZ Scene_Splash. The same stall happens at
/// stock MZ's Scene_Splash (a second game, splash disabled, so
/// it should skip instantly) and the build 43 code never saw it:
/// it only recognized the name Splash_Screen. Scene_Splash is
/// now a boot-adjacent scene too, with its own counters
/// (waitCount, enabled, background bitmap) in the stuck line,
/// so the next log names the stuck gate instead of staying
/// silent.
/// Build 57 — the isGameActive gate. The stuck line now also
/// reports SceneManager.isGameActive() alongside hasFocus, so
/// the next log shows the gate itself, not just focus: a
/// healthy session after the watchdog's wrap reads
/// hasFocus=false gameActive=true (focus false, gate forced
/// open); a session before the wrap lands reads both false.
/// The wrap itself lives in GameSplashWatchdog.swift.
enum GameBootDiagnostics {
    /// Injected at document start, after the choice fallback. It
    /// waits for the game to exist before installing, so it never
    /// runs before the engine it wraps is loaded.
    static let script = """
    (function () {
      // Build 45 — boot timing. performance.now() at document
      // start is the zero for every timing below, so the log
      // measures the real boot cost (server start and the
      // preload sync are Swift-side, logged there). The title
      // and map lines are event-driven (the goto wrapper), not
      // poll-based, so they are precise to the transition.
      var docStart = 0;
      try { docStart = performance.now(); } catch (e) {}
      var titleAtMs = -1;
      var mapAtMs = -1;
      var firstFrameAtMs = -1;
      function send(msg) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: 'boot', message: String(msg), source: '', line: 0
          });
        } catch (e) {}
      }

      function shortUrl(u) {
        try {
          u = String(u || '');
          var m = u.match(/^https?:\\/\\/[^/]+(\\/.*)$/);
          return m ? m[1] : u;
        } catch (e) { return String(u || ''); }
      }

      // Bitmap URLs, recorded the same way build 30 does it: MV/MZ
      // bitmaps don't keep their source URL, so wrap loadBitmap.
      var urlByBitmap = (typeof WeakMap !== 'undefined') ? new WeakMap() : null;

      function bitmapState(bmp) {
        var ready = false, errored = false, loading = '', w = 0, h = 0, url = '', complete = false;
        try { if (urlByBitmap) url = urlByBitmap.get(bmp) || ''; } catch (e) {}
        try { if (bmp && typeof bmp.isReady === 'function') ready = !!bmp.isReady(); } catch (e) {}
        try { if (bmp && typeof bmp.isError === 'function') errored = !!bmp.isError(); } catch (e) {}
        try { if (bmp && bmp._loadingState) loading = String(bmp._loadingState); } catch (e) {}
        try {
          if (bmp && bmp._image) {
            complete = !!bmp._image.complete;
            w = bmp._image.naturalWidth || bmp.width || 0;
            h = bmp._image.naturalHeight || bmp.height || 0;
            if (!url && bmp._image.src) url = shortUrl(bmp._image.src);
            if (!errored && complete && w === 0) errored = true;
            if (!ready && complete && w > 0) ready = true;
          }
        } catch (e) {}
        try { if (!w && bmp && bmp.width) w = bmp.width; if (!h && bmp && bmp.height) h = bmp.height; } catch (e) {}
        return { ready: ready, errored: errored, loading: loading, w: w, h: h, url: url, complete: complete };
      }

      function notReadyBitmaps() {
        var out = [];
        try {
          if (typeof window.ImageManager === 'undefined' || !ImageManager._cache) return out;
          var cache = ImageManager._cache;
          var list = [];
          if (typeof Map !== 'undefined' && cache instanceof Map) {
            cache.forEach(function (bmp) { list.push(bmp); });
          } else {
            for (var k in cache) { try { list.push(cache[k]); } catch (e) {} }
          }
          for (var i = 0; i < list.length; i++) {
            var st = bitmapState(list[i]);
            if (!st.ready) {
              out.push((st.url || '(no url)') + ' [' + (st.errored ? 'ERR' : (st.loading || (st.complete ? 'complete?' : 'loading'))) + ']');
            }
          }
        } catch (e) {}
        return out;
      }

      function audioBufState(b) {
        var ready = '?', err = '?', url = '';
        try { if (b && typeof b.isReady === 'function') ready = b.isReady() ? 'ready' : 'pending'; } catch (e) {}
        try { if (b && typeof b.isError === 'function') err = b.isError() ? 'ERR' : 'ok'; } catch (e) {}
        try { if (b && b._url) url = shortUrl(b._url); } catch (e) {}
        return ready + '/' + err + ' ' + url;
      }

      function pendingAudio() {
        var out = [];
        try {
          if (typeof window.AudioManager === 'undefined' || !AudioManager) return out;
          var singles = [['bgm', AudioManager._bgmBuffer], ['bgs', AudioManager._bgsBuffer], ['me', AudioManager._meBuffer]];
          for (var i = 0; i < singles.length; i++) {
            var b = singles[i][1];
            if (b) {
              var s = audioBufState(b);
              if (s.indexOf('pending') === 0 || s.indexOf('ERR') !== -1) out.push(singles[i][0] + ':' + s);
            }
          }
          var ses = AudioManager._seBuffers;
          if (ses && ses.length) {
            for (var j = 0; j < ses.length; j++) {
              if (ses[j]) {
                var s2 = audioBufState(ses[j]);
                if (s2.indexOf('pending') === 0 || s2.indexOf('ERR') !== -1) out.push('se' + j + ':' + s2);
              }
            }
          }
        } catch (e) {}
        return out;
      }

      function sceneName() {
        try {
          if (typeof window.SceneManager !== 'undefined' && SceneManager._scene) {
            return SceneManager._scene.constructor ? SceneManager._scene.constructor.name : String(SceneManager._scene);
          }
          if (typeof window.SceneManager !== 'undefined' && SceneManager._nextScene) {
            return '(next: ' + (SceneManager._nextScene.constructor ? SceneManager._nextScene.constructor.name : '?') + ')';
          }
        } catch (e) {}
        return 'none';
      }

      function dbLoaded() {
        try {
          if (typeof window.DataManager !== 'undefined' && typeof DataManager.isDatabaseLoaded === 'function') {
            return !!DataManager.isDatabaseLoaded();
          }
        } catch (e) {
          // Build 36: the old code returned null here, which made
          // every JB:27 throw look like "the database never
          // loads" — the boot log showed dbLoaded=null for 20 s
          // while the real event was the isDatabaseLoaded alias
          // chain throwing on every call. A throw IS the signal:
          // report it distinctly (name + message) so the log
          // shows whether the check threw, and with what. null
          // now means only "DataManager (or the function) is not
          // there at all". The poll below compares db !== true,
          // so a 'threw:...' string still counts as stuck.
          try {
            var n = (e && e.name) ? e.name : 'Error';
            var m = (e && e.message) ? String(e.message) : String(e);
            return 'threw:' + n + ':' + m;
          } catch (e2) { return 'threw:?'; }
        }
        return null;
      }

      function imgReady() {
        try {
          if (typeof window.ImageManager !== 'undefined' && typeof ImageManager.isReady === 'function') {
            return !!ImageManager.isReady();
          }
        } catch (e) {}
        return null;
      }

      function rendererType() {
        try {
          if (typeof window.Graphics !== 'undefined' && Graphics._renderer) {
            var t = Graphics._renderer.type;
            if (typeof window.PIXI !== 'undefined' && PIXI.RENDERER_TYPE) {
              if (t === PIXI.RENDERER_TYPE.WEBGL) return 'webgl';
              if (t === PIXI.RENDERER_TYPE.CANVAS) return 'canvas';
            }
            return 'type=' + t;
          }
        } catch (e) {}
        return '?';
      }

      // Install once the engine exists. The shim is injected at
      // document start, long before any game script runs.
      var installed = false;
      var tries = 0;
      var bootTimer = setInterval(function () {
        tries++;
        try {
          if (typeof window.SceneManager !== 'undefined' &&
              typeof window.DataManager !== 'undefined' &&
              typeof window.ImageManager !== 'undefined') {
            clearInterval(bootTimer);
            if (!installed) { installed = true; install(); }
          } else if (tries >= 300) {
            clearInterval(bootTimer);
            send('boot: game scripts never loaded (no SceneManager/DataManager/ImageManager after 30s)');
          }
        } catch (e) { clearInterval(bootTimer); }
      }, 100);

      function install() {
        // Engine: MZ reports Utils.RPGMAKER_NAME === 'MZ', MV
        // reports 'MV'. Fall back to the loaded core script name.
        var engine = '?';
        var coreSrc = '';
        try {
          if (typeof window.Utils !== 'undefined' && Utils.RPGMAKER_NAME) {
            engine = String(Utils.RPGMAKER_NAME);
          }
        } catch (e) {}
        try {
          var scripts = [];
          var tags = document.querySelectorAll ? document.querySelectorAll('script[src]') : [];
          for (var i = 0; i < tags.length; i++) {
            var s = tags[i].getAttribute('src') || '';
            var base = s.split('/').pop();
            if (base === 'rpg_core.js' || base === 'rmmz_core.js') coreSrc = base;
            scripts.push(base);
          }
          if (engine === '?') {
            if (coreSrc === 'rmmz_core.js') engine = 'MZ';
            else if (coreSrc === 'rpg_core.js') engine = 'MV';
          }
        } catch (e) {}
        var gw = 0, gh = 0, cw = 0, ch = 0, iw = 0, ih = 0;
        try {
          if (typeof window.Graphics !== 'undefined') { gw = Graphics.width || 0; gh = Graphics.height || 0; }
        } catch (e) {}
        try {
          var c = document.querySelector ? document.querySelector('canvas') : null;
          if (c) { cw = c.width || 0; ch = c.height || 0; }
        } catch (e) {}
        try { iw = window.innerWidth || 0; ih = window.innerHeight || 0; } catch (e) {}
        send('boot engine: ' + engine + ' (core: ' + (coreSrc || '?') + ') Graphics=' + gw + 'x' + gh +
             ' canvas=' + cw + 'x' + ch + ' inner=' + iw + 'x' + ih + ' renderer=' + rendererType());

        // Scene transitions, so the log shows Boot -> Title or
        // the absence of it. Build 45: the goto wrapper is
        // also the precise boot clock — the first goto to
        // Scene_Title and the first goto to Scene_Map after
        // it each log one timing line (document start ->
        // title, title -> map), so the next device log
        // measures the real boot and transition cost instead
        // of guessing it from the 1 s poll.
        try {
          if (typeof SceneManager.goto === 'function') {
            var origGoto = SceneManager.goto;
            SceneManager.goto = function (sceneClass) {
              try {
                var to = (sceneClass && sceneClass.name) ? sceneClass.name : String(sceneClass);
                send('boot scene: ' + sceneName() + ' -> ' + to);
                var nowMs = -1;
                try { nowMs = Math.round(performance.now() - docStart); } catch (e) {}
                if (to === 'Scene_Title' && titleAtMs < 0 && nowMs >= 0) {
                  titleAtMs = nowMs;
                  send('boot timing: title at ' + nowMs + 'ms since document start');
                } else if (to === 'Scene_Map' && titleAtMs >= 0 && mapAtMs < 0 && nowMs >= 0) {
                  mapAtMs = nowMs;
                  send('boot timing: map at ' + nowMs + 'ms (title -> map ' + (nowMs - titleAtMs) + 'ms)');
                }
              } catch (e) {}
              return origGoto.apply(this, arguments);
            };
          }
          if (typeof SceneManager.push === 'function') {
            var origPush = SceneManager.push;
            SceneManager.push = function (sceneClass) {
              try {
                var to2 = (sceneClass && sceneClass.name) ? sceneClass.name : String(sceneClass);
                send('boot scene push: ' + sceneName() + ' + ' + to2);
              } catch (e) {}
              return origPush.apply(this, arguments);
            };
          }
        } catch (e) {}

        // Record bitmap URLs for the diagnostics below.
        try {
          if (ImageManager.loadBitmap) {
            var origLoadBitmap = ImageManager.loadBitmap;
            ImageManager.loadBitmap = function (folder, filename, hue, smooth) {
              var bmp = origLoadBitmap.call(this, folder, filename, hue, smooth);
              try { if (urlByBitmap) urlByBitmap.set(bmp, String(folder) + String(filename) + '.png'); } catch (e) {}
              return bmp;
            };
          }
        } catch (e) {}

        // Build 43 helpers — loop / focus / readiness proof for a
        // stuck scene (see the stuck-scene block in the poll).
        // frameCount proves the rAF/PIXI loop ticks (it is NOT in
        // the change sig — it moves every second and would flood
        // the log). The Scene_Base.isReady gate is ImageManager &&
        // EffectManager && FontManager; a font stuck "loading"
        // holds every scene at the start gate with no error, so
        // the font states are reported whenever a scene is stuck.
        function frameCount() {
          try {
            if (typeof window.Graphics !== 'undefined' && Graphics && typeof Graphics.frameCount === 'number') return Graphics.frameCount;
          } catch (e) {}
          return -1;
        }
        function hasFocus() {
          try { return !!document.hasFocus(); } catch (e) { return null; }
        }
        // Build 57 — the isGameActive gate. Stock updateScene
        // calls scene.update() ONLY when isGameActive() is true,
        // and stock isGameActive is document.hasFocus(), so
        // focus alone does not name the gate: after the
        // watchdog's wrap this reads true while hasFocus stays
        // false. Reported in the stuck line next to hasFocus.
        function gameActive() {
          try {
            if (typeof window.SceneManager !== 'undefined' && SceneManager && typeof SceneManager.isGameActive === 'function') return !!SceneManager.isGameActive();
          } catch (e) {}
          return null;
        }
        function sceneStarted() {
          try {
            if (typeof window.SceneManager !== 'undefined' && SceneManager._scene) return !!SceneManager._scene._started;
          } catch (e) {}
          return null;
        }
        function readiness() {
          var parts = [];
          try {
            if (typeof window.ImageManager !== 'undefined' && typeof ImageManager.isReady === 'function') {
              try { parts.push('img=' + (ImageManager.isReady() ? 'ready' : 'not-ready')); } catch (e) { parts.push('img=threw'); }
            }
          } catch (e) {}
          try {
            if (typeof window.EffectManager !== 'undefined' && typeof EffectManager.isReady === 'function') {
              try { parts.push('eff=' + (EffectManager.isReady() ? 'ready' : 'not-ready')); } catch (e) { parts.push('eff=threw'); }
            }
          } catch (e) {}
          try {
            if (typeof window.FontManager !== 'undefined' && typeof FontManager.isReady === 'function') {
              try { parts.push('font=' + (FontManager.isReady() ? 'ready' : 'not-ready')); } catch (e) { parts.push('font=threw'); }
            }
          } catch (e) {}
          return parts.join(' ');
        }
        function fontStates() {
          try {
            if (typeof window.FontManager !== 'undefined' && FontManager._states) {
              var ps = [];
              for (var f in FontManager._states) { try { ps.push(f + ':' + FontManager._states[f]); } catch (e) {} }
              return ps.length ? ps.join(',') : '(none)';
            }
          } catch (e) {}
          return '?';
        }
        function splashState() {
          try {
            if (typeof window.SceneManager !== 'undefined' && SceneManager._scene &&
                SceneManager._scene.constructor) {
              var sname = SceneManager._scene.constructor.name;
              if (sname === 'Splash_Screen') {
                var s = SceneManager._scene;
                var ps = [];
                try { ps.push('screen=' + (typeof window.CURRENT_SCREEN !== 'undefined' ? window.CURRENT_SCREEN : '?')); } catch (e) {}
                try { ps.push('fadeIn=' + !!s.fadeInDone + ' fadeOut=' + !!s.fadeOutDone + ' wait=' + s.waitTime + ' done=' + !!s.done); } catch (e) {}
                try {
                  if (s.splashImg) {
                    var br = '?';
                    try { if (s.splashImg.bitmap && typeof s.splashImg.bitmap.isReady === 'function') br = s.splashImg.bitmap.isReady() ? 'ready' : 'not-ready'; } catch (e) {}
                    ps.push('imgOp=' + s.splashImg.opacity + ' bmp=' + br);
                  }
                } catch (e) {}
                return ps.join(' ');
              }
              // Build 55 — stock MZ Scene_Splash. Its counters
              // are its own: _waitCount (120 when enabled, 0
              // when disabled — a disabled splash should skip
              // on the first active update), isEnabled() (the
              // optSplashScreen setting), and the background
              // sprite (ImageManager.loadSystem("Splash"),
              // only created when enabled). A wait stuck above
              // 0 with started=false means the Scene_Base
              // isReady gate never cleared; the readiness +
              // font states in the stuck line say which part.
              if (sname === 'Scene_Splash') {
                var s2 = SceneManager._scene;
                var ps2 = [];
                try { ps2.push('wait=' + s2._waitCount); } catch (e) {}
                try { ps2.push('enabled=' + (typeof s2.isEnabled === 'function' ? !!s2.isEnabled() : '?')); } catch (e) {}
                try {
                  if (s2._backSprite) {
                    var br2 = '?';
                    try { if (s2._backSprite.bitmap && typeof s2._backSprite.bitmap.isReady === 'function') br2 = s2._backSprite.bitmap.isReady() ? 'ready' : 'not-ready'; } catch (e) {}
                    ps2.push('backBmp=' + br2 + ' backOp=' + s2._backSprite.opacity);
                  } else {
                    ps2.push('backBmp=(none)');
                  }
                } catch (e) {}
                return ps2.join(' ');
              }
            }
          } catch (e) {}
          return '';
        }

        // One-second poll: log only on change, plus a "still
        // waiting" line every 10 ticks while stuck in the boot
        // scene. Ticks, not wall clock: the interval is 1 s, and
        // a tick counter keeps the cadence right even if timers
        // are throttled or the clock jumps.
        var ticks = 0;
        var lastSig = null;
        var lastWaitingTick = 0;
        var lastSceneName = null;
        var sceneStuckTicks = 0;
        var sceneSinceTick = 0;
        var lastFrameCount = -1;
        var lastStuckSceneTick = 0;
        setInterval(function () {
          try {
            ticks++;
            var scene = sceneName();
            var db = dbLoaded();
            var ir = imgReady();
            var nr = notReadyBitmaps();
            var pa = pendingAudio();
            var sig = scene + '|' + db + '|' + ir + '|' + nr.join(';') + '|' + pa.join(';');
            var stuckInBoot = (scene === 'Scene_Boot' || scene === 'Scene_Base') && (db !== true || ir !== true);
            if (sig !== lastSig) {
              lastSig = sig;
              var detail = 'boot state: scene=' + scene + ' dbLoaded=' + db + ' imgReady=' + ir;
              if (nr.length) detail += ' notReady[' + nr.length + ']: ' + nr.slice(0, 8).join(', ') + (nr.length > 8 ? ' …' : '');
              if (pa.length) detail += ' audioPending[' + pa.length + ']: ' + pa.slice(0, 8).join(', ') + (pa.length > 8 ? ' …' : '');
              send(detail);
            }
            if (stuckInBoot && ticks - lastWaitingTick >= 10) {
              lastWaitingTick = ticks;
              var w = 'boot still waiting ' + ticks + 's in ' + scene + ': dbLoaded=' + db + ' imgReady=' + ir;
              if (nr.length) w += ' notReady[' + nr.length + ']: ' + nr.slice(0, 5).join(', ') + (nr.length > 5 ? ' …' : '');
              if (pa.length) w += ' audioPending[' + pa.length + ']: ' + pa.slice(0, 5).join(', ') + (pa.length > 5 ? ' …' : '');
              send(w);
            }
            // Build 43 — stuck-scene proof. The Solgante splash
            // sits at Splash_Screen for 37 s with no error and
            // no advance, and the old poll only logged "still
            // waiting" for Scene_Boot. A boot-adjacent scene
            // (Scene_Boot, Scene_Base, Splash_Screen, and —
            // build 55 — stock MZ's Scene_Splash) that has
            // not changed in 10 s gets one line every 10 s with
            // the loop state, focus, whether the scene started,
            // and the readiness gate — so the next black-screen
            // log names the cause instead of staying silent.
            // Scene_Title is deliberately excluded: sitting at
            // the title is a legitimate idle state.
            var fc = frameCount();
            // Build 45: first frame. The poll is 1 s, so this
            // is coarse (±1 s), but it separates "the page
            // loaded and the loop is ticking" from "the scene
            // reached the title".
            if (firstFrameAtMs < 0 && fc > 0) {
              try { firstFrameAtMs = Math.round(performance.now() - docStart); } catch (e) {}
              if (firstFrameAtMs >= 0) send('boot timing: first frame at ' + firstFrameAtMs + 'ms since document start');
            }
            if (scene === lastSceneName) {
              sceneStuckTicks++;
            } else {
              lastSceneName = scene;
              sceneStuckTicks = 0;
              sceneSinceTick = ticks;
              lastFrameCount = fc;
            }
            var isBootScene = (scene === 'Scene_Boot' || scene === 'Scene_Base' || scene === 'Splash_Screen' || scene === 'Scene_Splash');
            if (isBootScene && sceneStuckTicks >= 10 && ticks - lastStuckSceneTick >= 10) {
              lastStuckSceneTick = ticks;
              var stuckDetail = 'boot scene stuck ' + scene + ' ' + (ticks - sceneSinceTick) + 's: frameCount=' + fc +
                ' (+' + (fc >= 0 && lastFrameCount >= 0 ? (fc - lastFrameCount) : '?') + ' in 10s)' +
                ' hasFocus=' + hasFocus() + ' gameActive=' + gameActive() + ' started=' + sceneStarted() + ' ' + readiness();
              var ss = splashState();
              if (ss) stuckDetail += ' splash[' + ss + ']';
              var fs = fontStates();
              if (fs && fs !== '(none)' && fs !== '?') stuckDetail += ' fonts[' + fs + ']';
              send(stuckDetail);
              lastFrameCount = fc;
            }
          } catch (e) {}
        }, 1000);
      }
    })();
    """
}
