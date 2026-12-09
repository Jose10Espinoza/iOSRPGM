import Foundation

/// Splash watchdog (build 43).
///
/// The problem, read from the evidence — not guessed:
/// - Solgante reaches Splash_Screen and never advances: the
///   2026-12-08T08:32:01–08:32:38Z session (log
///   iOSRPGM-debug-9889660e.log) shows the scene, dbLoaded=true,
///   imgReady=true, and then nothing for 37 s until Jose exits.
///   No JS error, no LoadError, no red error screen.
/// - The splash is NOT a video wait. The game's own splash.js
///   (extracted from the release archive on the VM) shows three
///   image logos (DisclaimerLogo, KaguraLogo, DevLogo — all
///   present, decrypted at import) on a frame timer: fade in 60
///   frames, wait 150, fade out 40, then the next image; three
///   images is 750 frames, ~13 s at 60 fps. It never touches
///   video and never waits on a movie. The release has no movies/
///   folder at all (verified locally: zero matches), so the video
///   was never shipped in any copy.
/// - The video element in the log is MZ's own empty gameVideo
///   (Video._element, created at Video.initialize, opacity 0,
///   zIndex 2, always in the DOM). The play() at 08:32:27 is
///   MZ's Video._onUserGesture — bound to keydown/mousedown/
///   touchend on document, it calls element.play() on the empty
///   video on ANY tap. That is Jose tapping to skip the splash;
///   the AbortError is the tap's side effect, not a movie the
///   splash waits for. (The build 35 _onTouchEnd guard never
///   fired on MZ: Graphics._onTouchEnd does not exist in MZ
///   1.7.0. The guard for it is in GameVideoPlayback.swift.)
/// - RPGPlayer "skipping past" is therefore not a video skip:
///   its native QuickJS runtime runs the same frame timer and
///   the splash advances there. In the webview the splash does
///   not advance, and the old logs cannot say whether the main
///   loop stopped ticking, the scene never started (the
///   Scene_Base.isReady gate is ImageManager && EffectManager
///   && FontManager), the scene update is gated off
///   (SceneManager.isGameActive is document.hasFocus()), or the
///   splash logic itself is stuck.
///
/// This watchdog does not guess which one it is. It watches the
/// loop state from a setInterval (independent of the game's
/// rAF/PIXI loop) and:
/// 1. If the main loop is frozen (Graphics.frameCount not
///    advancing for 10 s while the page is visible), it logs
///    that once per 10 s and forces nothing — a dead loop cannot
///    be fixed from JS, and the frozen frameCount is the proof
///    the next step needs.
/// 2. If the loop IS ticking but a splash scene (Splash_Screen,
///    the splash plugin's scene, or Scene_Splash, stock MZ's
///    built-in splash) has not changed for a 20 s wall /
///    1200-frame budget, it forces SceneManager.goto(Scene_Title)
///    once and logs the full state (scene name, frames since
///    entry, focus, started). The budget is deliberately
///    frame-based as well as time-based: a healthy plugin splash
///    is 750 frames, so a slow-but-healthy 30 fps device
///    (25 s for the same 750 frames) never triggers it; a
///    healthy stock Scene_Splash is 120 frames when enabled and
///    instant (waitCount 0) when disabled, so 1200 frames is
///    10x headroom there too. Only the two splash scenes are
///    ever forced — no other scene is touched.
/// 3. If the forced advance did not take after another 20 s, it
///    says so once and stops forcing (no goto loop).
///
/// Build 55 — stock MZ Scene_Splash. A second game reaches
/// stock MZ's Scene_Splash (defined in the game's own
/// rmmz_scenes.js, reached from Scene_Boot) and never advances,
/// with the splash DISABLED (optSplashScreen false, so it should
/// skip instantly) — the scene never becomes active because the
/// Scene_Base.isReady gate (ImageManager && EffectManager &&
/// FontManager) never clears. The build 43 watchdog only watched
/// for the name 'Splash_Screen', so it never fired for
/// 'Scene_Splash' and the log stayed silent. Both names are now
/// watched identically.
///
/// Build 56 — frameCount resolution. The watchdog froze at
/// frameCount=11266883 in BOTH the build 51 session and Jose's
/// 2026-12-08 17:30 PST test — the identical value across
/// sessions is correct, not stale reporting. MV's
/// Game_System.onBeforeSave records `this._framesOnSave =
/// Graphics.frameCount`, and onAfterLoad restores it
/// (`Graphics.frameCount = this._framesOnSave`, via
/// SceneManager.setFrameCount) — so the value is the save's
/// total playtime in frames (~52 h at 60 fps), not frames
/// since boot. Graphics.frameCount++ happens in
/// Graphics.render, which SceneManager.renderScene only calls
/// when the current scene has started, so a scene stuck at
/// the isReady gate leaves frameCount frozen at the save's
/// value. The frozen detection (fc unchanged for 10 s) is
/// still valid; the absolute value is a save-restored
/// playtime counter. The frozen line now also reports the
/// delta since the scene was entered, so the two numbers
/// can't be confused again. (MZ: SceneManager.
/// updateFrameCount does Graphics.frameCount++ from
/// updateMain, same save-restore pattern.)
///
/// Build 57 — the isGameActive gate, PROVEN. Stock
/// SceneManager.updateScene calls scene.update() ONLY when
/// isGameActive() is true, and stock isGameActive is
/// window.top.document.hasFocus() (MZ rmmz_managers.js L2113;
/// updateScene L2102; isGameActive also gates the effekseer
/// update at L2076). In this WKWebView document.hasFocus() is
/// false forever: every stuck line in the Solgante sessions
/// (logs iOSRPGM-debug-bd1471ea.log, sessions 02:25:34 and
/// 02:26:23) and the caves session (iOSRPGM-debug-4b815387.log)
/// reads hasFocus=false, the plugin splash wait stays 150, the
/// stock splash wait stays 0, and after the watchdog forces
/// Scene_Title the screen stays black — the forced scene's
/// update() never runs either, so the title never draws (the
/// caves title image is valid on disk, served HTTP 200, yet
/// cached at 0 nominal pixels: imageCache=1 cacheNominalPx=0).
/// A tap does NOT restore focus (Solgante session 2: the tap
/// fired the video gesture unlock yet the 20 s stuck line still
/// reads hasFocus=false). The fix is a JS wrap forcing
/// isGameActive true, installed here the moment SceneManager
/// exists, plus a native becomeFirstResponder attempt
/// (PlayerView.swift) so hasFocus() itself can become true
/// where possible. The webview only runs while the app is
/// foreground — iOS suspends it when backgrounded — so
/// always-true is safe for a fullscreen game player. The
/// 20 s / 1200-frame watchdog budget is unchanged.
///
/// The boot diagnostics (GameBootDiagnostics.swift) log the same
/// stuck state every 10 s (frameCount delta, focus, started,
/// readiness gate, splash counters, font states), so the next
/// device log proves the cause whether or not the force fired.
/// Everything is guarded: a missing engine, a missing
/// Scene_Title, or any exception leaves the game exactly as it
/// was.
enum GameSplashWatchdog {
    /// Injected at document start, after the video script. It
    /// waits for the engine to exist before installing, so it
    /// never runs before SceneManager/Graphics are loaded.
    static let script = """
    (function () {
      function send(msg) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: 'splash', message: String(msg), source: '', line: 0
          });
        } catch (e) {}
      }

      var installed = false;
      var tries = 0;
      var installTimer = setInterval(function () {
        tries++;
        try {
          if (typeof window.SceneManager !== 'undefined' &&
              typeof window.Graphics !== 'undefined') {
            clearInterval(installTimer);
            if (!installed) { installed = true; install(); }
          } else if (tries >= 300) {
            clearInterval(installTimer);
          }
        } catch (e) { clearInterval(installTimer); }
      }, 100);

      function install() {
        var lastScene = null;
        var sceneEntryMs = 0;
        var sceneEntryFrames = -1;
        var lastFrames = -1;
        var frozenLoggedMs = 0;
        var forcedForScene = null;
        var forcedAtMs = 0;
        var didNotTakeReported = false;

        function frameCount() {
          try {
            if (typeof window.Graphics !== 'undefined' && Graphics && typeof Graphics.frameCount === 'number') return Graphics.frameCount;
          } catch (e) {}
          return -1;
        }
        function hasFocus() {
          try { return !!document.hasFocus(); } catch (e) { return null; }
        }
        function pageVisible() {
          try {
            if (typeof document.visibilityState === 'string') return document.visibilityState !== 'hidden';
          } catch (e) {}
          return true;
        }
        function sceneName() {
          try {
            if (typeof window.SceneManager !== 'undefined' && SceneManager._scene &&
                SceneManager._scene.constructor) return SceneManager._scene.constructor.name;
          } catch (e) {}
          return 'none';
        }
        function sceneStarted() {
          try {
            if (typeof window.SceneManager !== 'undefined' && SceneManager._scene) return !!SceneManager._scene._started;
          } catch (e) {}
          return null;
        }

        // Build 57 — the isGameActive gate (see the header).
        // SceneManager.updateScene calls scene.update() ONLY
        // when isGameActive() is true, and stock isGameActive
        // is window.top.document.hasFocus(), which is false
        // forever in this WKWebView — so no scene ever updates:
        // splash waits never decrement and forced titles never
        // draw. Force it true the moment SceneManager exists.
        // The webview only runs while the app is foreground
        // (iOS suspends it when backgrounded), so always-true
        // is safe for a fullscreen game player. The install
        // line logs the ORIGINAL value, so the next device log
        // confirms the gate was actually closed at install.
        var activeWrapFn = function() { return true; };
        var activeReinstallLogged = false;
        try {
          if (typeof SceneManager.isGameActive === 'function' && !window.__iosrpgmGameActiveWrapped) {
            var origActive = null;
            try { origActive = SceneManager.isGameActive(); } catch (e) {}
            SceneManager.isGameActive = activeWrapFn;
            window.__iosrpgmGameActiveWrapped = true;
            send('game active wrap: SceneManager.isGameActive forced true (was ' + origActive + ' document.hasFocus=' + hasFocus() + ')');
          }
        } catch (e) {
          send('game active wrap: install threw: ' + (e && e.message ? e.message : String(e)));
        }

        setInterval(function () {
          try {
            // Build 57 — re-assert the wrap if a later plugin
            // replaced isGameActive (the build 52 lesson: YEP
            // clobbered the catchException wrap the same way).
            // No plugin in either game touches it (verified:
            // Solgante js/ and the caves game's plugins have
            // zero isGameActive matches outside the stock
            // engine), so this should never fire — it is
            // insurance, logged once.
            try {
              if (window.__iosrpgmGameActiveWrapped && typeof SceneManager.isGameActive === 'function' &&
                  SceneManager.isGameActive !== activeWrapFn) {
                SceneManager.isGameActive = activeWrapFn;
                if (!activeReinstallLogged) {
                  activeReinstallLogged = true;
                  send('game active wrap: re-installed (isGameActive was replaced)');
                }
              }
            } catch (e) {}
            var now = Date.now();
            var scene = sceneName();
            var fc = frameCount();
            if (scene !== lastScene) {
              lastScene = scene;
              sceneEntryMs = now;
              sceneEntryFrames = fc;
              lastFrames = fc;
              forcedForScene = null;
              didNotTakeReported = false;
              return;
            }
            // Frozen loop: frames not advancing at all for 10 s
            // while the page is visible. A dead loop cannot be
            // fixed from JS — log the frozen frameCount (the
            // proof) and force nothing. Backgrounded pages
            // legitimately stop ticking, so hidden pages stay
            // silent.
            if (fc >= 0 && fc === lastFrames && now - sceneEntryMs >= 10000 &&
                now - frozenLoggedMs >= 10000 && pageVisible()) {
              frozenLoggedMs = now;
              // Build 56: frameCount is a save-restored playtime
              // counter, not frames since boot (Game_System.
              // onAfterLoad restores _framesOnSave) — so the
              // absolute value can be huge and identical across
              // sessions. The delta since scene entry is the
              // number that proves the loop is dead (0 here).
              var framesInSceneFrozen = (sceneEntryFrames >= 0) ? (fc - sceneEntryFrames) : -1;
              send('splash watchdog: main loop frozen at frameCount=' + fc +
                ' (+' + framesInSceneFrozen + ' since scene entry) (scene=' + scene + ' hasFocus=' + hasFocus() + ' started=' + sceneStarted() + ') — cannot force-advance from JS');
              return;
            }
            lastFrames = fc;
            // Build 55: stock MZ's splash scene is named
            // Scene_Splash, not Splash_Screen — watch both.
            // Any other scene returns here, so nothing but a
            // splash is ever force-advanced.
            if (scene !== 'Splash_Screen' && scene !== 'Scene_Splash') return;
            var inSceneMs = now - sceneEntryMs;
            var framesInScene = (fc >= 0 && sceneEntryFrames >= 0) ? (fc - sceneEntryFrames) : -1;
            // Budget: 20 s wall AND 1200 frames since entry. A
            // healthy plugin splash is 3 images x 250 frames =
            // 750 frames (~13 s at 60 fps, ~25 s at 30 fps);
            // a healthy stock Scene_Splash is 120 frames when
            // enabled and instant when disabled. Both thresholds
            // together mean a slow-but-healthy device never
            // triggers.
            if (inSceneMs >= 20000 && framesInScene >= 1200 && forcedForScene !== scene) {
              forcedForScene = scene;
              forcedAtMs = now;
              didNotTakeReported = false;
              send('splash watchdog: ' + scene + ' stuck ' + Math.round(inSceneMs / 1000) + 's (frameCount +' + framesInScene +
                ' hasFocus=' + hasFocus() + ' started=' + sceneStarted() + ') — forcing advance to Scene_Title');
              try {
                if (typeof window.Scene_Title !== 'undefined' && typeof SceneManager.goto === 'function') {
                  SceneManager.goto(Scene_Title);
                }
              } catch (e) {
                send('splash watchdog: forced goto threw: ' + (e && e.message ? e.message : String(e)));
              }
            } else if (forcedForScene === scene && !didNotTakeReported && now - forcedAtMs >= 20000) {
              didNotTakeReported = true;
              send('splash watchdog: forced advance did not take (still ' + scene + ' 20s later, frameCount=' + fc +
                ' hasFocus=' + hasFocus() + ' started=' + sceneStarted() + ')');
            }
          } catch (e) {}
        }, 1000);
      }
    })();
    """
}
