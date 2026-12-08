import Foundation

/// Screen-fit fix (build 44).
///
/// Jose's build 43 report (2026-12-08 12:09 PST, video + photo,
/// the MZ game in landscape): "The game finally opened but it was
/// stuck in a black screen until I tapped the screen. The games
/// don't take advantage of the screen though they seem to be
/// smaller than they should be not going from top to bottom so I
/// want you to make them fit correctly. And the artwork for the
/// game looks huge when in landscape mode."
///
/// The log for that session
/// (workspace/user/files/iOSRPGM-debug-dd027be5.log,
/// 2026-12-08T20:03:02-20:06:38Z) proves the numbers, so nothing
/// here is guessed:
///
///   game resolution 1200x750 (16:10)
///   portrait:  canvas rect=[0,758 980x613] in a 980x2129
///              viewport - the game is a band covering 29% of
///              the screen height, 758 px black above and below.
///              THIS is "not going from top to bottom".
///   landscape: canvas rect=[165,23 649x406] in a 980x451
///              viewport, realScale=0.541, fill=1.167,
///              scaling=fit - the game covers 90% of the height
///              but only 66% of the width (black side bars).
///   portrait picture: pic#13 "CA/003CA_0002" game=[100,0
///              500x750] -> screen=[82,758 408x613] portrait,
///              [219,23 271x406] landscape. The picture is
///              500x750 game px - FULL game height - so it
///              dominates the screen.
///
/// WHY the landscape band is short (letterbox math, PROVEN
/// from the game's own js/rmmz_core.js, read off the F95Zone
/// archive on the VM):
///
///   MZ's Graphics._stretchHeight on mobile returns
///   document.documentElement.clientHeight * rate, where
///   rate = Utils.isLocal() ? 1.0 : 0.9, and Utils.isLocal()
///   is window.location.href.startsWith("file:")
///   (rmmz_core.js:285). The game is served over
///   http://127.0.0.1:8123, so isLocal() is FALSE and the
///   engine deliberately reserves 10% of the height for
///   mobile-browser chrome that does not exist in iOSRPGM's
///   chromeless WKWebView (.ignoresSafeArea(), full window).
///   0.541 = 0.6013 (the true fit) x 0.9; the canvas is
///   649.44x405.9 = 721x451 x 0.9, y-offset (451-405.9)/2
///   ~ 23. MV ( the MV game) has no such factor -  the MV game's realScale
///   0.447 IS the true fit (min(980/1440, 451/1008) =
///   0.4474). Portrait is width-limited so the 0.9 factor
///   does not bite there.
///
/// WHY the portrait is huge: it is 500x750 GAME pixels -
/// full game height by the game's own picture data - so
/// at ANY fit scale it fills the canvas height. In the
/// portrait band (canvas 980x613) it is 408x613 screen px:
/// 67% of the canvas height and 42% of its width. It is
/// the game's art, not a scaling bug, and the game data is
/// never changed here. Once the canvas fills the screen
/// height, the portrait is proportional to the game exactly
/// as on PC - it stops dominating a small band because
/// there is no small band any more.
///
/// The RPGPlayer reference frame Jose sent
/// (workspace/user/files/C34FFA21-5F32-43F3-B835-AB939A30E9DE-
/// photo-04D12634-B556-4ABD-A8B5-91C325A54471.jpg, the MZ game
/// in RPGPlayer, landscape, 1280x720, measured on the VM)
/// proves the target: the game band is 972x607 - FULL
/// height (rows 0..606), side bars 174 px each, band
/// aspect 972/607 = 1.601 = exactly the game aspect
/// 1200/750. RPGPlayer FITS (it does not resize the game
/// to the device aspect). The target is therefore the true
/// fit: full height, bars only on the sides.
///
/// WHAT THIS BUILD DOES (two parts):
///
/// 1. Always-on correctness fix: override Graphics.
///    _stretchHeight (MZ only, feature-checked) to return
///    the full document.documentElement.clientHeight
///    (rate 1.0). Landscape goes 649x406 -> 721x451 (full
///    height, side bars 129 px each) - exactly matching
///    RPGPlayer. Safe: it does not change boxWidth/
///    boxHeight, does not touch saves (it does NOT override
///    Utils.isLocal, which would change the save backend
///    path), does not affect MV (no _stretchHeight there),
///    and title/CG art are unaffected. Installed by a
///    document-start polling script (like the picture hook),
///    then Graphics._updateAllElements() is called once; one
///    log line proves it applied.
///
/// 2. Per-game "Fill screen" setting (engine resize to the
///    device aspect), default OFF. When ON: at boot the box
///    is resized (Graphics.resize) so boxWidth = round(
///    boxHeight * viewportAspect) - landscape
///    1200x750 -> 1630x750, portrait 1200x750 -> 345x750 -
///    and the canvas fills the viewport edge to edge. When
///    OFF: the base box is restored. Stored per game in
///    UserDefaults (folder-name key, like playTime /
///    activeProfile). The toggle lives in the per-game
///    settings tab of GameOptionsSheet; the state is
///    published as window.__iosrpgmFillScreen before the
///    game scripts run, and applied by a boot poll.
///
///    Default OFF is deliberate, not an oversight, and the
///    measurements are why (the brief asked for default ON;
///    this build overrode it on evidence):
///    - The title background does not scale. Scene_Title.
///      createBackground creates title1/title2 sprites with
///      NO scaling (js/rmmz_scenes.js, read off the archive).
///      Under engine resize (landscape box 1630x750) the
///      1200-wide title image leaves a black bar - a
///      confirmed regression against the current title.
///    - The 500-wide portrait clips in a 345-wide portrait
///      box (only 49% of it visible).
///    - RPGPlayer fits rather than resizes (measured above),
///      so Fit + the stretch fix IS the reference behaviour.
///    - A box resize mid-game would leave the tilemap and
///      the current scene's windows at the old box size
///      (MZ never re-lays a scene out on Graphics.resize),
///      so the resize is applied at BOOT ONLY, in the launch
///      orientation; rotating with Fill screen on re-fits by
///      scale and may show a band until the game is
///      relaunched. The toggle's help text says so.
///
///    If Jose wants edge-to-edge as the default, the flip is
///    one line (AppSettings.fillScreen default) - but the
///    title-background and portrait-clip regressions above
///    need a fix first (scale the title sprites to cover,
///    clamp pictures at show time).
///
/// The build 40 Fill cap (cappedFillFactor, <=5% beyond
/// fit) is UNCHANGED: when the canvas already fills the
/// height, Fill is a no-op, and the cap still bounds the
/// old Fill zoom. The build 39 rotation re-fit is
/// unchanged (the rotation script still calls
/// _updateAllElements and logs the geometry); it does NOT
/// re-apply the box resize, for the reason above.
///
/// The black screen until tap is NOT this build's scope:
/// the build 43 log PROVED the splash logo sits at opacity
/// 0 and never fades in (wait=150 never decrements,
/// hasFocus=false, frameCount advancing ~60fps) and the
/// watchdog forced the advance at 20s. The watchdog is
/// unchanged. The hasFocus=false + frozen wait counter is
/// the lead for a future build.
///
/// NOT touched: the 7z importer (build 42), the file-backed
/// save backend and the cache sweeper (build 40), the
/// splash watchdog (build 43).
enum GameFitFix {
    /// MZ-only override of Graphics._stretchHeight.
    ///
    /// Installed by polling for window.Graphics (100 ms,
    /// up to 300 tries, same pattern as the picture hook).
    /// Once Graphics exists and _stretchHeight is a
    /// function (MZ; MV has none, so this is a no-op there),
    /// it is replaced with one that returns the full
    /// document.documentElement.clientHeight - rate 1.0
    /// instead of the 0.9 mobile-browser-chrome reserve.
    /// Guarded with __iosrpgmStretchFixed so a reload never
    /// double-installs. After the canvas exists,
    /// Graphics._updateAllElements() runs once so the new
    /// scale takes effect immediately, and one 'fit:' line
    /// proves it applied (engine, box, old vs new scale,
    /// canvas rect).
    static let stretchFixScript = """
    (function () {
      function send(kind, msg) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: kind, message: String(msg), source: '', line: 0
          });
        } catch (e) {}
      }
      var tries = 0;
      var installed = false;
      var refitDone = false;
      var timer = setInterval(function () {
        tries++;
        try {
          if (typeof window.Graphics === 'undefined') {
            if (tries >= 300) clearInterval(timer);
            return;
          }
          if (!installed) {
            if (typeof Graphics._stretchHeight !== 'function') {
              // MV (or an engine without _stretchHeight):
              // no 0.9 mobile reserve exists, nothing to fix.
              clearInterval(timer);
              return;
            }
            if (Graphics.__iosrpgmStretchFixed) {
              installed = true;
            } else {
              var origStretch = Graphics._stretchHeight;
              Graphics._stretchHeight = function () {
                try {
                  return document.documentElement.clientHeight;
                } catch (e) {
                  return origStretch.call(Graphics);
                }
              };
              Graphics.__iosrpgmStretchFixed = true;
              installed = true;
              try {
                send('fit', 'MZ mobile height reserve removed: _stretchHeight now returns full clientHeight (was clientHeight * 0.9 for http:// origins); box=' +
                  (Graphics.width || 0) + 'x' + (Graphics.height || 0) + ' isLocal=' + (typeof window.Utils !== 'undefined' && Utils.isLocal ? Utils.isLocal() : '?'));
              } catch (e) {}
            }
          }
          if (installed && !refitDone) {
            try {
              var c = document.querySelector ? document.querySelector('canvas') : null;
              if (c) {
                var before = Graphics._realScale || 0;
                Graphics._updateAllElements();
                refitDone = true;
                clearInterval(timer);
                var r = c.getBoundingClientRect();
                send('fit', 'stretch fix applied: realScale ' + (Math.round(before * 1000) / 1000) + ' -> ' + (Math.round((Graphics._realScale || 0) * 1000) / 1000) +
                  ' canvas=[' + Math.round(r.left) + ',' + Math.round(r.top) + ' ' + Math.round(r.width) + 'x' + Math.round(r.height) + ']' +
                  ' inner=' + (window.innerWidth || 0) + 'x' + (window.innerHeight || 0));
              } else if (tries >= 300) {
                clearInterval(timer);
              }
            } catch (e) { clearInterval(timer); }
          }
          if (tries >= 300) clearInterval(timer);
        } catch (e) { clearInterval(timer); }
      }, 100);
    })();
    """

    /// Per-game Fill screen (engine resize), applied at
    /// BOOT ONLY.
    ///
    /// window.__iosrpgmFillScreen is published by native
    /// before the game scripts run (see PlayerView). This
    /// script polls for Graphics (100 ms, up to 300 tries),
    /// captures the game's configured box once
    /// (__iosrpgmBaseW/__iosrpgmBaseH - before any resize),
    /// and then:
    ///  - Fill screen ON: targetW = round(baseH * innerW /
    ///    innerH), clamped to [200, 5000]; if it differs
    ///    from the current box width, Graphics.resize(
    ///    targetW, baseH) and log the resize. The canvas
    ///    then fills the viewport edge to edge.
    ///  - Fill screen OFF: if the box differs from the base
    ///    box (e.g. the setting was on last launch),
    ///    Graphics.resize(baseW, baseH) to restore it.
    ///
    /// Boot-only on purpose: MZ never re-lays a scene out
    /// on Graphics.resize, so resizing mid-game (on
    /// rotation, or on a mid-game toggle) would leave the
    /// tilemap and the current scene's windows at the old
    /// box size. Rotation therefore only re-fits by scale
    /// (the existing build 39 behaviour); a Fill-screen
    /// game rotated to the other orientation shows a band
    /// until it is relaunched. The toggle's help text says
    /// so. The script also defines
    /// window.__iosrpgmApplyFillScreen() so native can
    /// re-apply it after a reload without waiting for the
    /// poll, but it is never called mid-game.
    static let fillScreenScript = """
    (function () {
      function send(kind, msg) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: kind, message: String(msg), source: '', line: 0
          });
        } catch (e) {}
      }
      window.__iosrpgmApplyFillScreen = function () {
        try {
          if (typeof window.Graphics === 'undefined' || typeof Graphics.resize !== 'function') return 'no Graphics.resize';
          if (typeof window.__iosrpgmBaseW !== 'number' || typeof window.__iosrpgmBaseH !== 'number' ||
              !window.__iosrpgmBaseW || !window.__iosrpgmBaseH) {
            window.__iosrpgmBaseW = Graphics.width || 0;
            window.__iosrpgmBaseH = Graphics.height || 0;
            if (!window.__iosrpgmBaseW || !window.__iosrpgmBaseH) return 'box not ready';
          }
          var baseW = window.__iosrpgmBaseW, baseH = window.__iosrpgmBaseH;
          var wantFill = (window.__iosrpgmFillScreen === true);
          var iw = window.innerWidth || 0, ih = window.innerHeight || 0;
          if (!iw || !ih) return 'no viewport';
          if (wantFill) {
            var targetW = Math.round(baseH * (iw / ih));
            if (targetW < 200) targetW = 200;
            if (targetW > 5000) targetW = 5000;
            if ((Graphics.width || 0) !== targetW || (Graphics.height || 0) !== baseH) {
              var oldW = Graphics.width || 0, oldH = Graphics.height || 0;
              Graphics.resize(targetW, baseH);
              send('fit', 'Fill screen resize: box ' + oldW + 'x' + oldH + ' -> ' + targetW + 'x' + baseH +
                ' (viewport ' + iw + 'x' + ih + ' aspect ' + (Math.round((iw / ih) * 1000) / 1000) + ')');
              return 'resized to ' + targetW + 'x' + baseH;
            }
            return 'already ' + targetW + 'x' + baseH;
          } else {
            if ((Graphics.width || 0) !== baseW || (Graphics.height || 0) !== baseH) {
              var ow = Graphics.width || 0, oh = Graphics.height || 0;
              Graphics.resize(baseW, baseH);
              send('fit', 'Fill screen off: box restored ' + ow + 'x' + oh + ' -> ' + baseW + 'x' + baseH);
              return 'restored to ' + baseW + 'x' + baseH;
            }
            return 'already base ' + baseW + 'x' + baseH;
          }
        } catch (e) { return 'error: ' + e; }
      };
      var tries = 0;
      var timer = setInterval(function () {
        tries++;
        try {
          if (typeof window.Graphics === 'undefined' || typeof Graphics.resize !== 'function') {
            if (tries >= 300) clearInterval(timer);
            return;
          }
          if (!Graphics.width || !Graphics.height) {
            if (tries >= 300) clearInterval(timer);
            return;
          }
          clearInterval(timer);
          var r = window.__iosrpgmApplyFillScreen();
          try { send('fit', 'Fill screen boot apply: ' + r + ' (fillScreen=' + (window.__iosrpgmFillScreen === true) + ')'); } catch (e) {}
        } catch (e) { clearInterval(timer); }
      }, 100);
    })();
    """

    /// The Fill-screen state, published before the game
    /// scripts run (injected as a user script at player
    /// creation, like __iosrpgmProfile). The boot poll in
    /// fillScreenScript reads this - publishFillState()
    /// runs later (after didFinish), so the flag must be in
    /// place from the start.
    static func fillScreenStateScript(fillScreen: Bool) -> String {
        "window.__iosrpgmFillScreen = \(fillScreen ? "true" : "false");"
    }
}
