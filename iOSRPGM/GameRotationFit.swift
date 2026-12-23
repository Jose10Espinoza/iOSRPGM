import Foundation

/// Rotation re-fit + picture-geometry probe (build 39).
///
/// Build 40 changes (this file):
/// - The picture hook now wraps Game_Screen.prototype, not the
///   live $gameScreen instance: build 39's instance wrap died
///   when DataManager.createGameObjects() replaced $gameScreen
///   on New Game / Load, which is why the probe logged nothing
///   in the 2026-12-08T08:11:42Z session. The prototype wrap
///   survives recreation; guarded with __iosrpgmWrapped so a
///   reload never double-wraps.
/// - pictureScreenRects now also walks the scene display tree
///   (depth ≤ 4) for Sprite_Pictures outside _pictureContainer;
///   nested entries are marked 'nested' and report size only
///   (their x/y are parent-relative, not game pixels).
/// - geometryLine now reports the Fill state
///   (fill=<applied factor> scaling=<fit|fill>), published by
///   native — the proof of whether Fill zoom crops the CG.
/// - cappedFillFactor caps the Fill cover factor at 5% beyond
///   the fit factor: the uncapped 1.521 in landscape cropped
///   ~34% of the game height (the CG cut at top, message window
///   cut at bottom in Jose's photos).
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
    /// Cap a cover factor so Fill crops at most ~5% beyond
    /// the fit factor (build 40). The uncapped cover factor
    /// in landscape was 1.521 — zooming the 644x451 canvas to
    /// 980x686 and cropping ~172 game px top and bottom, which
    /// is the CG cut at the top and the message window cut at
    /// the bottom in Jose's photos. At most 5% crop keeps the
    /// full game area (pictures and popup text at the edges)
    /// visible while still filling the screen. Never shrinks
    /// (min 1) and never zooms more than 3x. Used by both
    /// Fill call sites (didFinish measure and the rotation
    /// re-fit) so they cannot drift apart.
    static func cappedFillFactor(cw: Double, ch: Double, ww: Double, wh: Double) -> Double {
        let cover = max(ww / cw, wh / ch)
        let fit = min(ww / cw, wh / ch)
        let capped = min(max(cover, 1), max(fit * 1.05, 1))
        return min(capped, 3)
    }

    /// The canvas measurement didFinish uses (PlayerView
    /// Coordinator.measureFillScale) and the rotation re-fit
    /// reuses: canvas rect vs window, as a JSON string. Shared
    /// so the two call sites cannot drift apart. Build 100 adds
    /// cx/cy (the canvas rect's left/top in CSS px) so the
    /// on-screen pad can place controls in the letterbox bars
    /// instead of over the game art.
    static let fillMeasureScript = """
    (function () {
      var c = document.querySelector('canvas');
      if (!c) return null;
      var r = c.getBoundingClientRect();
      if (!r.width || !r.height) return null;
      return JSON.stringify({ cw: r.width, ch: r.height,
        ww: window.innerWidth, wh: window.innerHeight,
        cx: r.left, cy: r.top });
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
      //
      // Build 40: the primary source is still _pictureContainer
      // (standard MV Sprite_Pictures), but if it yields nothing
      // the whole scene display tree is walked (depth ≤ 4, cap
      // 12) for Sprite_Pictures — a plugin may hold them in a
      // custom container. Nested entries are marked 'nested' and
      // report only size + opacity, because their x/y are
      // relative to a parent container, not game pixels — their
      // screen rect cannot be claimed from the tree. The
      // picture-show hook (prototype-wrapped, so it survives
      // $gameScreen recreation) logs the authoritative show
      // params for every picture either way.
      function pictureScreenRects() {
        try {
          if (typeof window.SceneManager === 'undefined' || !SceneManager._scene) return '';
          var cr = canvasRect();
          if (!cr || !cr.width) return '';
          var gw = 0, gh = 0;
          try { if (typeof window.Graphics !== 'undefined') { gw = Graphics.width || 0; gh = Graphics.height || 0; } } catch (e) {}
          if (!gw || !gh) return '';
          var kx = cr.width / gw, ky = cr.height / gh;
          function spritePart(sp, nested) {
            try {
              if (!sp || !sp.visible) return null;
              var pic = (typeof sp.picture === 'function') ? sp.picture() : null;
              if (!pic || !pic.name || !pic.name()) return null;
              var w = sp.width || 0, h = sp.height || 0;
              var id = (typeof sp._pictureId !== 'undefined' && sp._pictureId != null) ? sp._pictureId : '?';
              var op = (typeof sp.opacity !== 'undefined' ? sp.opacity : '?');
              if (nested) {
                return 'pic#' + id + ' "' + String(pic.name()).slice(0, 24) + '" nested ' +
                  Math.round(w) + 'x' + Math.round(h) + ' op=' + op;
              }
              var ax = (sp.anchor && typeof sp.anchor.x === 'number') ? sp.anchor.x : 0;
              var ay = (sp.anchor && typeof sp.anchor.y === 'number') ? sp.anchor.y : 0;
              var gx = (sp.x || 0) - ax * w, gy = (sp.y || 0) - ay * h;
              var sx = cr.left + gx * kx, sy = cr.top + gy * ky;
              var sw = w * kx, sh = h * ky;
              return 'pic#' + id + ' "' + String(pic.name()).slice(0, 24) + '"' +
                ' game=[' + Math.round(gx) + ',' + Math.round(gy) + ' ' + Math.round(w) + 'x' + Math.round(h) + ']' +
                ' screen=[' + Math.round(sx) + ',' + Math.round(sy) + ' ' + Math.round(sw) + 'x' + Math.round(sh) + ']' +
                ' op=' + op;
            } catch (e) { return null; }
          }
          var parts = [];
          var container = null;
          try {
            if (SceneManager._scene._spriteset) container = SceneManager._scene._spriteset._pictureContainer || null;
          } catch (e) {}
          if (container && container.children) {
            var kids = container.children || [];
            for (var i = 0; i < kids.length; i++) {
              var p = spritePart(kids[i], false);
              if (p) parts.push(p);
            }
          }
          if (!parts.length) {
            // Fallback: walk the scene tree for Sprite_Pictures
            // a custom container may hold.
            var seen = 0;
            (function walk(node, depth) {
              if (!node || depth > 4 || parts.length >= 12) return;
              try {
                var kids2 = node.children || [];
                for (var j = 0; j < kids2.length; j++) {
                  var sp2 = kids2[j];
                  if (!sp2) continue;
                  seen++;
                  if (seen > 200) return;
                  var p2 = spritePart(sp2, true);
                  if (p2) parts.push(p2);
                  walk(sp2, depth + 1);
                  if (parts.length >= 12) return;
                }
              } catch (e) {}
            })(SceneManager._scene, 0);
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
          // Build 40: the Fill state, published by native
          // (window.__iosrpgmFillScale / __iosrpgmScaling) on
          // every measure. This is what proves whether Fill
          // zoom is cropping the CG/popups: a fill factor of
          // 1.521 on a 644x451 canvas crops ~34% of the game
          // height; the capped factor (≤1.05x fit) crops ≤5%.
          var fillPart = '';
          try {
            var fs = (typeof window.__iosrpgmFillScale === 'number') ? window.__iosrpgmFillScale : 1;
            var sc = (typeof window.__iosrpgmScaling === 'string') ? window.__iosrpgmScaling : '?';
            fillPart = ' fill=' + round3(fs) + ' scaling=' + sc;
          } catch (e) {}
          var line = tag + ' orient=' + orient + ' inner=' + iw + 'x' + ih + ' dpr=' + dpr + ' vvScale=' + vvs +
            ' Graphics=' + gw + 'x' + gh + ' realScale=' + round3(rs) + ' stretch=' + stretch + ' ' + canvasPart + fillPart;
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
          // Build 49: the fit guard runs here too, so a
          // rotation that lands on a stale fit is corrected
          // at settle time.
          setTimeout(function () { logRotate('rotate settled'); checkFit('resize'); }, 700);
        }, 250);
      }
      try {
        window.addEventListener('resize', onResizeEvent);
        window.addEventListener('orientationchange', onResizeEvent);
      } catch (e) {}

      // Build 49 fit guard (Issue 3). A reload in landscape
      // can boot with a stale fit: the engine sizes the canvas
      // while the viewport is mid-transition (the 21:59:37
      // reload: innerHeight 644, not 451 — min(980/1440,
      // 644/1008) = 0.639, canvas 920x644), and no resize event
      // ever fires after a reload to correct it, so the canvas
      // stays oversized (centred in the 451-tall viewport at
      // y=-96) until a rotation forces a re-fit. After Graphics
      // is nonzero, measure the canvas against the LIVE
      // viewport (innerWidth > innerHeight at fit time, never
      // a cached orientation); if the canvas is taller or
      // wider than the viewport, call the engine's own
      // _updateAllElements and re-measure. Runs for the first
      // 30 s after Graphics is ready (250 ms ticks, stops
      // after 3 consecutive good fits) and once on every
      // resize settle. At most 5 refits, so a game whose box
      // legitimately exceeds the viewport cannot loop.
      var fitGuardRefits = 0;
      var fitGuardGood = 0;
      function checkFit(tag) {
        try {
          if (typeof window.Graphics === 'undefined' || !Graphics.width || !Graphics.height) return false;
          var iw = window.innerWidth || 0, ih = window.innerHeight || 0;
          if (!iw || !ih) return false;
          var cr = canvasRect();
          if (!cr || !cr.width || !cr.height) return false;
          if (cr.width > iw + 1 || cr.height > ih + 1) {
            if (fitGuardRefits >= 5) return false;
            fitGuardRefits++;
            var before = 'canvas=[' + Math.round(cr.left) + ',' + Math.round(cr.top) + ' ' + Math.round(cr.width) + 'x' + Math.round(cr.height) + ']';
            try { if (Graphics._updateAllElements) Graphics._updateAllElements(); } catch (e) {}
            var cr2 = canvasRect();
            var after = cr2 ? ('canvas=[' + Math.round(cr2.left) + ',' + Math.round(cr2.top) + ' ' + Math.round(cr2.width) + 'x' + Math.round(cr2.height) + ']') : 'canvas=none';
            send('rotate', 'fit guard (' + tag + '): oversized ' + before + ' in ' + iw + 'x' + ih + ' — refit #' + fitGuardRefits + ' -> ' + after);
            return true;
          }
          return false;
        } catch (e) { return false; }
      }
      var fitGuardTries = 0;
      var fitGuardTimer = setInterval(function () {
        fitGuardTries++;
        try {
          var refit = checkFit('boot');
          if (refit) {
            fitGuardGood = 0;
          } else if (typeof window.Graphics !== 'undefined' && Graphics.width && Graphics.height) {
            var cr = canvasRect();
            if (cr && cr.width && cr.height) fitGuardGood++;
          }
          if (fitGuardGood >= 3 || fitGuardTries >= 120) clearInterval(fitGuardTimer);
        } catch (e) { clearInterval(fitGuardTimer); }
      }, 250);

      // Picture show/erase hook (read-only logging): the CG in
      // Jose's photos is a $gameScreen picture with a Drill
      // action sequence (img/Special__actionSeq/ frames). The log
      // must show exactly how it is shown — position, scale,
      // origin — because that decides whether the huge/offset
      // rendering is the picture's own data (identical on PC) or
      // the canvas geometry around it. The wrapper logs, calls
      // through unchanged, and snapshots the geometry 300 ms
      // later, once the spriteset has created the sprite.
      //
      // Build 40: the hook wraps Game_Screen.prototype, not the
      // live $gameScreen instance. Build 39 wrapped the
      // instance — but DataManager.createGameObjects() creates a
      // NEW $gameScreen on every New Game / Load, so the wrapper
      // died exactly when gameplay started, and the probe logged
      // nothing all session (zero 'picture show:' / 'cg
      // geometry:' lines in the 2026-12-08T08:11:42Z log even
      // though CGs were on screen for minutes). The prototype
      // survives object recreation. Guarded with
      // __iosrpgmWrapped on the prototype function itself, so a
      // second install (reload) never double-wraps.
      var picHookInstalled = false;
      var picBootTries = 0;
      var picBootTimer = setInterval(function () {
        picBootTries++;
        try {
          if (typeof window.Game_Screen === 'undefined' || !Game_Screen.prototype ||
              typeof Game_Screen.prototype.showPicture !== 'function') {
            if (picBootTries >= 300) clearInterval(picBootTimer);
            return;
          }
          if (Game_Screen.prototype.showPicture.__iosrpgmWrapped) {
            clearInterval(picBootTimer);
            picHookInstalled = true;
            return;
          }
          clearInterval(picBootTimer);
          picHookInstalled = true;
          try { logRotate('rotate baseline'); } catch (e) {}
          var origShow = Game_Screen.prototype.showPicture;
          // Build 144: dedupe show lines by (id, name, x, y,
          // opacity) — parallel events call showPicture ~50x/s
          // with identical params (8,273 calls in ~160 s in
          // the build-143 video run). Repeats are counted
          // natively: a summary line is sent every 1,000
          // repeats and once when the tuple changes, so the
          // bridge carries ~9 lines per id instead of 8,273.
          // The game call itself always runs unchanged.
          var picShowLastById = {};
          var picShowRepeatsById = {};
          var picShowLastLineById = {};
          function wrappedShow(pictureId, name, origin, x, y, scaleX, scaleY, opacity, blendMode) {
            try {
              var __key144 = pictureId + '|' + String(name) + '|' + x + '|' + y + '|' + opacity;
              var __line144 = 'show: id=' + pictureId + ' name="' + String(name).slice(0, 40) + '" origin=' + origin +
                ' x=' + x + ' y=' + y + ' scale=' + scaleX + 'x' + scaleY + ' opacity=' + opacity;
              if (picShowLastById[pictureId] === __key144) {
                var __reps144 = (picShowRepeatsById[pictureId] || 0) + 1;
                picShowRepeatsById[pictureId] = __reps144;
                if (__reps144 % 1000 === 0) {
                  try { send('picture', __line144 + ' (x' + __reps144 + ' repeats)'); } catch (e) {}
                }
              } else {
                var __old144 = picShowRepeatsById[pictureId] || 0;
                if (__old144 > 0 && picShowLastLineById[pictureId]) {
                  try { send('picture', picShowLastLineById[pictureId] + ' (x' + __old144 + ' repeats)'); } catch (e) {}
                }
                picShowLastById[pictureId] = __key144;
                picShowRepeatsById[pictureId] = 0;
                picShowLastLineById[pictureId] = __line144;
                send('picture', __line144);
              }
            } catch (e) {}
            var r = origShow.apply(this, arguments);
            try { setTimeout(function () { logRotate('picture geometry'); }, 300); } catch (e) {}
            return r;
          }
          wrappedShow.__iosrpgmWrapped = true;
          Game_Screen.prototype.showPicture = wrappedShow;
          var origErase = Game_Screen.prototype.erasePicture;
          if (typeof origErase === 'function' && !origErase.__iosrpgmWrapped) {
            var wrappedErase = function (pictureId) {
              try { send('picture', 'erase: id=' + pictureId); } catch (e) {}
              return origErase.apply(this, arguments);
            };
            wrappedErase.__iosrpgmWrapped = true;
            Game_Screen.prototype.erasePicture = wrappedErase;
          }
        } catch (e) { clearInterval(picBootTimer); }
      }, 100);
    })();
    """
}
