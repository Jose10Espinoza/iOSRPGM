import Foundation

/// Rotation re-fit + picture-geometry probe (build 39).
///
/// Jose's two reports on 2026-12-07 ~23:08 PST (build 37 session
/// 2026-12-08T07:03:22–07:06:28Z, log
/// workspace/user/files/iOSRPGM-debug-d58e5822.log, photos +
/// video workspace/user/media_library/video/6e/6e67bb527ed655fd47d90f0e3c119fe053e0c7729ae1010412b619d2b00612a0.mp4):
/// (1) "when some images displayed they were too huge over the
/// map" — a CG (one frame of an img/Special__actionSeq/ image
/// sequence) covers the left half of the screen at a huge size,
/// cropped at top/left, while the map renders correctly scaled
/// on the right half (landscape photo); in portrait the same CG
/// is still huge relative to the small letterboxed canvas and
/// overflows it. (2) "when going from vertical to horizontal or
/// vice versa the image does not scale correctly" — rotating
/// leaves the game as a narrow sideways strip (video frame ~2 s
/// in); back to landscape it fills the width again.
///
/// Diagnosis — what is PROVEN and what is NOT:
/// - The CG is a Pixi sprite, NOT a DOM element. The frames are
///   shown by Drill_PictureActionSequence (ON in the game's
///   plugins.js) on a $gameScreen picture, and its own header
///   says it "only modifies the sprite's bitmap, nothing else"
///   (Drill_PictureActionSequence.js v1.5, public
///   DrillUp/drill_plugins). Neither it nor its core
///   (Drill_CoreOfActionSequence.js v2.0, same repo) contains
///   any `createElement` or `document.` reference at all — both
///   were searched. MoviePicture (also ON) plays videos as
///   pictures, but no video ever got a src in any log, and the
///   CG frames are PNGs, so it is not the CG either. There is
///   therefore NO DOM overlay to scale, and no DOM-scaling fix
///   is built here — that would fix a mechanism that does not
///   exist. The CG's huge/offset rendering has to come from the
///   picture's own data (position/scale/origin, same on PC) or
///   from the canvas geometry around it — and the next log must
///   PROVE which one, so this build adds a geometry probe that
///   logs exactly that (see below).
/// - The rotation gap is real and in OUR code: there is NO
///   resize/rotation handling in the player bridge at all (no
///   viewWillTransition, no resize dispatch, no canvas re-fit
///   trigger, no fillScale re-measure on rotation). MV's canvas
///   re-fit depends on the window resize event
///   (Graphics._onWindowResize -> _updateAllElements), and with
///   MV's index.html viewport (`user-scalable=no`, no
///   width=device-width) the layout viewport is 980 px wide in
///   BOTH orientations (log evidence: inner=980x451 landscape,
///   inner=980x2129 portrait) — so a rotation changes only the
///   height, and if the resize never reaches the engine the
///   canvas keeps its old size. This build fixes that: the native
///   side watches the web view's size and dispatches the resize
///   the engine already listens for, and re-measures the Fill
///   factor for the new size.
///
/// What this build does:
/// 1. Rotation re-fit (the fix): PlayerView's GameWebView gets
///    `.onGeometryChange` (iOS 17+); on a size change
///    GamePlayer.refitCanvasAfterRotation() debounces 250 ms,
///    dispatches a synthetic window resize (the engine's own
///    listener re-fits the canvas), and re-measures the Fill
///    factor with the same snippet didFinish uses (now shared
///    as GameRotationFit.fillMeasureScript). Fit is untouched
///    (fillScale stays 1); autoRotate's default and the
///    orientation lock are unchanged.
/// 2. Rotation logging (the proof): the injected script listens
///    for `resize` + `orientationchange`, debounces 250 ms,
///    calls the engine's own _updateAllElements directly as
///    well (belt and braces — the synthetic event already
///    triggers the engine's listener), then logs one `rotate:`
///    line with orientation, window inner size, devicePixelRatio,
///    visualViewport scale, Graphics size / _realScale /
///    _stretchEnabled, the canvas getBoundingClientRect + style
///    size, the tilemap origin (the camera scroll — if the map
///    is shifted, this shows it), and every visible picture's
///    game rect + screen rect. A second `rotate settled` line
///    follows 700 ms later, but only if the geometry changed
///    (rotation animations report intermediate sizes). Lines
///    are deduped on geometry, so a rotation costs at most 2
///    lines; nothing is logged when the page has no canvas and
///    no Graphics (e.g. the preload page).
/// 3. Picture-geometry probe (the CG proof): the script wraps
///    $gameScreen.showPicture / erasePicture (read-only: it
///    logs then calls through) so the log shows exactly how the
///    action-sequence CG is shown — id, name, origin, x, y,
///    scale, opacity — plus a geometry snapshot 300 ms later,
///    which reads each live picture sprite's screen rect off
///    the canvas rect (Sprite_Picture position/anchor/size in
///    game pixels, mapped through canvasRect.width /
///    Graphics.width). If the CG's screen rect is the left half
///    of the canvas, the picture data says so; if it is the
///    whole canvas while the map is elsewhere, the tilemap
///    origin says so. Either way the next log names the cause
///    instead of another round of photo forensics.
///
/// Diagnostics + the rotation re-fit only. Nothing here changes
/// game logic, picture content, playback, the choice fallback,
/// the plugin scanner, the video observer, or the memory
/// diagnostics. It never writes to game objects (the only
/// writes are the engine's own _updateAllElements re-fit and
/// the log-and-call-through picture wrappers), never touches
/// localStorage or saves, and never restores plugin statuses.
enum GameRotationFit {
    /// The canvas measurement didFinish uses (PlayerView
    /// Coordinator.measureFillScale) and the rotation re-fit
    /// reuses: canvas rect vs window, as a JSON string. Shared
    /// so the two call sites cannot drift apart.
    static let fillMeasureScript = """
    (function () {
      var c = document.querySelector('canvas');
      if (!c) return null;
      var r = c.getBoundingClientRect();
      if (!r.width || !r.height) return null;
      return JSON.stringify({ cw: r.width, ch: r.height,
        ww: window.innerWidth, wh: window.innerHeight });
    })();
    """

    /// Injected at document start, after the boot diagnostics.
    /// Listens for resize/orientationchange, logs the geometry,
    /// and wraps $gameScreen.showPicture/erasePicture for the
    /// picture-geometry probe. Everything is guarded: the script
    /// never throws, and if the game scripts never load it logs
    /// nothing (the boot diagnostics already cover that case).
    static let script = """
    (function () {
      function send(kind, msg) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: kind, message: String(msg), source: '', line: 0
          });
        } catch (e) {}
      }

      function canvasRect() {
        try {
          var c = document.querySelector ? document.querySelector('canvas') : null;
          if (!c) return null;
          var r = c.getBoundingClientRect();
          return { left: r.left, top: r.top, width: r.width, height: r.height,
                   styleW: (c.style && c.style.width) || '', styleH: (c.style && c.style.height) || '' };
        } catch (e) { return null; }
      }

      function round3(v) {
        try { var n = Number(v); return isFinite(n) ? Math.round(n * 1000) / 1000 : 0; } catch (e) { return 0; }
      }

      // Every visible $gameScreen picture's game rect + screen
      // rect. The screen rect is the sprite's game-pixel rect
      // mapped through the canvas: screenLeft = canvasRect.left
      // + (sprite.x - anchor.x * sprite.width) * (canvasRect.width
      // / Graphics.width). A full-screen picture's screen rect is
      // the canvas rect itself; a picture centred at (0,0) is the
      // canvas's left/top half — exactly the shape in Jose's
      // photos, so this line settles which one it is.
      function pictureScreenRects() {
        try {
          if (typeof window.$gameScreen === 'undefined' || !$gameScreen) return '';
          if (typeof window.SceneManager === 'undefined' || !SceneManager._scene || !SceneManager._scene._spriteset ||
              !SceneManager._scene._spriteset._pictureContainer) return '';
          var cr = canvasRect();
          if (!cr || !cr.width) return '';
          var gw = 0, gh = 0;
          try { if (typeof window.Graphics !== 'undefined') { gw = Graphics.width || 0; gh = Graphics.height || 0; } } catch (e) {}
          if (!gw || !gh) return '';
          var kx = cr.width / gw, ky = cr.height / gh;
          var kids = SceneManager._scene._spriteset._pictureContainer.children || [];
          var parts = [];
          for (var i = 0; i < kids.length; i++) {
            var sp = kids[i];
            try {
              if (!sp || !sp.visible) continue;
              var pic = (typeof sp.picture === 'function') ? sp.picture() : null;
              if (!pic || !pic.name || !pic.name()) continue;
              var w = sp.width || 0, h = sp.height || 0;
              var ax = (sp.anchor && typeof sp.anchor.x === 'number') ? sp.anchor.x : 0;
              var ay = (sp.anchor && typeof sp.anchor.y === 'number') ? sp.anchor.y : 0;
              var gx = (sp.x || 0) - ax * w, gy = (sp.y || 0) - ay * h;
              var sx = cr.left + gx * kx, sy = cr.top + gy * ky;
              var sw = w * kx, sh = h * ky;
              var id = (typeof sp._pictureId !== 'undefined' && sp._pictureId != null) ? sp._pictureId : '?';
              parts.push('pic#' + id + ' "' + String(pic.name()).slice(0, 24) + '"' +
                ' game=[' + Math.round(gx) + ',' + Math.round(gy) + ' ' + Math.round(w) + 'x' + Math.round(h) + ']' +
                ' screen=[' + Math.round(sx) + ',' + Math.round(sy) + ' ' + Math.round(sw) + 'x' + Math.round(sh) + ']' +
                ' op=' + (typeof sp.opacity !== 'undefined' ? sp.opacity : '?'));
            } catch (e) {}
          }
          return parts.length ? ('pictures(' + parts.length + '): ' + parts.join(' | ')) : 'pictures: none visible';
        } catch (e) { return ''; }
      }

      // One geometry line: orientation, window, viewport scale,
      // engine size + realScale + stretch, canvas rect + style,
      // tilemap origin (the camera scroll), and the pictures.
      function geometryLine(tag) {
        try {
          var iw = window.innerWidth || 0, ih = window.innerHeight || 0;
          var orient = iw >= ih ? 'landscape' : 'portrait';
          var dpr = (typeof window.devicePixelRatio === 'number') ? window.devicePixelRatio : 0;
          var vvs = 1;
          try { if (window.visualViewport && typeof window.visualViewport.scale === 'number') vvs = window.visualViewport.scale; } catch (e) {}
          var gw = 0, gh = 0, rs = 0, stretch = '?';
          try {
            if (typeof window.Graphics !== 'undefined') {
              gw = Graphics.width || 0; gh = Graphics.height || 0;
              rs = Graphics._realScale || 0;
              stretch = Graphics._stretchEnabled ? 'on' : 'off';
            }
          } catch (e) {}
          var cr = canvasRect();
          var canvasPart = cr ? ('canvas rect=[' + Math.round(cr.left) + ',' + Math.round(cr.top) + ' ' +
            Math.round(cr.width) + 'x' + Math.round(cr.height) + '] style=' + (cr.styleW || '?') + ' x ' + (cr.styleH || '?'))
            : 'canvas=none';
          var line = tag + ' orient=' + orient + ' inner=' + iw + 'x' + ih + ' dpr=' + dpr + ' vvScale=' + vvs +
            ' Graphics=' + gw + 'x' + gh + ' realScale=' + round3(rs) + ' stretch=' + stretch + ' ' + canvasPart;
          try {
            if (typeof window.SceneManager !== 'undefined' && SceneManager._scene && SceneManager._scene._spriteset &&
                SceneManager._scene._spriteset._tilemap && SceneManager._scene._spriteset._tilemap.origin) {
              var tm = SceneManager._scene._spriteset._tilemap;
              line += ' tilemapOrigin=' + Math.round(tm.origin.x || 0) + ',' + Math.round(tm.origin.y || 0);
            }
          } catch (e) {}
          var pics = pictureScreenRects();
          if (pics) line += ' ' + pics;
          return line;
        } catch (e) { return tag + ' (geometry read failed: ' + e + ')'; }
      }

      var lastGeomSig = null;
      function logRotate(tag) {
        try {
          // No canvas and no engine (e.g. the preload page):
          // nothing to measure, stay silent.
          var cr = canvasRect();
          var hasGraphics = (typeof window.Graphics !== 'undefined');
          if (!cr && !hasGraphics) return;
          var line = geometryLine(tag);
          // Dedupe on the geometry, not the tag: 'rotate' and
          // 'rotate settled' with identical geometry are one
          // line, not two.
          var sig = line.slice(tag.length);
          if (sig === lastGeomSig) return;
          lastGeomSig = sig;
          send('rotate', line);
        } catch (e) {}
      }

      var resizeTimer = null;
      function onResizeEvent() {
        if (resizeTimer) clearTimeout(resizeTimer);
        resizeTimer = setTimeout(function () {
          resizeTimer = null;
          try {
            // The engine's own re-fit: MV registers a resize
            // listener that calls Graphics._updateAllElements
            // (realScale + canvas + video). Calling it directly
            // as well covers the case where the web view never
            // fired a real resize for the rotation (the 980px
            // layout viewport hides it: its width stays 980,
            // only the height changes).
            if (typeof window.Graphics !== 'undefined' && Graphics._updateAllElements) {
              try { Graphics._updateAllElements(); } catch (e) {}
            }
          } catch (e) {}
          logRotate('rotate');
          // Re-measure once the rotation animation has settled:
          // iOS can fire resize mid-animation with an
          // intermediate size. logRotate dedupes, so an
          // unchanged geometry costs no second line.
          setTimeout(function () { logRotate('rotate settled'); }, 700);
        }, 250);
      }
      try {
        window.addEventListener('resize', onResizeEvent);
        window.addEventListener('orientationchange', onResizeEvent);
      } catch (e) {}

      // Picture show/erase hook (read-only logging): the CG in
      // Jose's photos is a $gameScreen picture with a Drill
      // action sequence (img/Special__actionSeq/ frames). The log
      // must show exactly how it is shown — position, scale,
      // origin — because that decides whether the huge/offset
      // rendering is the picture's own data (identical on PC) or
      // the canvas geometry around it. The wrapper logs, calls
      // through unchanged, and snapshots the geometry 300 ms
      // later, once the spriteset has created the sprite.
      var picHookInstalled = false;
      var picBootTries = 0;
      var picBootTimer = setInterval(function () {
        picBootTries++;
        try {
          if (typeof window.$gameScreen !== 'undefined' && $gameScreen &&
              typeof $gameScreen.showPicture === 'function' && !picHookInstalled) {
            picHookInstalled = true;
            clearInterval(picBootTimer);
            try { logRotate('rotate baseline'); } catch (e) {}
            var origShow = $gameScreen.showPicture;
            $gameScreen.showPicture = function (pictureId, name, origin, x, y, scaleX, scaleY, opacity, blendMode) {
              try {
                send('picture', 'show: id=' + pictureId + ' name="' + String(name).slice(0, 40) + '" origin=' + origin +
                  ' x=' + x + ' y=' + y + ' scale=' + scaleX + 'x' + scaleY + ' opacity=' + opacity);
              } catch (e) {}
              var r = origShow.apply(this, arguments);
              try { setTimeout(function () { logRotate('picture geometry'); }, 300); } catch (e) {}
              return r;
            };
            var origErase = $gameScreen.erasePicture;
            if (typeof origErase === 'function') {
              $gameScreen.erasePicture = function (pictureId) {
                try { send('picture', 'erase: id=' + pictureId); } catch (e) {}
                return origErase.apply(this, arguments);
              };
            }
          } else if (picBootTries >= 300) {
            clearInterval(picBootTimer);
          }
        } catch (e) { clearInterval(picBootTimer); }
      }, 100);
    })();
    """
}
