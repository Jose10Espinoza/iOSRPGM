import Foundation

/// Invisible Drill choice buttons (build 30).
///
/// The problem: this game's choices are rendered by Drill's
/// Drill_DialogChoiceButton plugin, which replaces the standard MV
/// text choice window (Window_ChoiceList) with image buttons loaded
/// from `img/Menu__ui_messageBtn/` — the default button image
/// ("选项框") or a per-choice image sequence (character names such
/// as "亚丝娜"). On Jose's phone the question text renders, the
/// buttons never appear, and tapping the invisible spot still
/// advances the game.
///
/// What the evidence rules out:
/// - The server. The embedded server already percent-decodes the
///   request path before lookup (`removingPercentEncoding`), and
///   the device logs prove it: a Chinese-named audio request
///   arrived percent-encoded and the server decoded it and found
///   the `.ogg` sibling on disk. The video-session log
///   (2026-12-07T23:51:45Z) contains zero picture 404s — the
///   button images were served (or never requested), not 404'd.
/// - Positioning. The game runs at 1440x1008 (YEP_CoreEngine) and
///   the Drill styles place the group at (720,336) / (408,140) /
///   (730,253) — well inside the game area. The dots at the screen
///   edge in Jose's video are iOS Vehicle Motion Cues, not the
///   game, so there is no off-screen sliver to chase.
///
/// What is left is rendering: the Drill button group is created
/// and its buttons are tappable, but the group never becomes
/// visible. The core's update loop early-returns while any button
/// bitmap is not ready (`drill_COSB_isReady`), and the delayed
/// init that sets `visible = true` only runs inside that update —
/// so a bitmap that never resolves, or an opacity ramp that never
/// advances while the choice window is not open-and-active, leaves
/// the buttons invisible forever. Meanwhile the standard choice
/// window underneath stays active (Drill only hides it visually),
/// which is why blind taps still work.
///
/// This shim therefore does two things, both guarded so the game
/// plays exactly as before when Drill renders fine:
/// 1. Diagnostics: at every choice, log the options, the active
///    Drill style and group position, each button's absolute
///    position/size/visible/opacity/bitmap state, and
///    Graphics vs canvas vs webview size. The next log settles
///    positioning vs rendering definitively.
/// 2. Fallback: if the Drill buttons are not visibly rendering
///    after a settle window, hide the Drill group and show the
///    standard MV text choice window for that choice (message
///    text renders fine in this game, so the standard window is
///    the known-good renderer). Drill is re-enabled when the
///    choice closes, so the next choice is evaluated fresh.
///    When Drill is disabled the standard window is untouched.
///
/// Verified on the VM (not just compiled): the shim was run in a
/// Node mock-DOM harness against fake MV/Drill objects — Drill-OK
/// (visible buttons) leaves the window alone, errored bitmaps
/// and invisible-after-settle both fall back to the standard
/// window, and closing the choice restores Drill. Device proof
/// is still Jose's step.
enum GameChoiceFallback {
    /// Injected at document start, after the input bridge. It waits
    /// for the game (and Drill) to exist before installing, so it
    /// never runs before the plugins it wraps are loaded.
    static let script = """
    (function () {
      function send(msg) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: 'choice', message: String(msg), source: '', line: 0
          });
        } catch (e) {}
      }

      // Install once the game (and Drill) exists. The shim is
      // injected at document start, long before any game script
      // runs, so poll until the pieces it wraps are there.
      var installed = false;
      var tries = 0;
      var bootTimer = setInterval(function () {
        tries++;
        try {
          if (typeof window.Window_ChoiceList !== 'undefined' &&
              typeof window.$gameSystem !== 'undefined' && window.$gameSystem &&
              typeof window.$gameSystem._drill_DCBu_enable !== 'undefined') {
            clearInterval(bootTimer);
            if (!installed) { installed = true; install(); }
          } else if (tries >= 300) {
            clearInterval(bootTimer);
            send('choice fallback: Drill choice buttons not detected after 30s - standard window untouched');
          }
        } catch (e) { clearInterval(bootTimer); }
      }, 100);

      function install() {
        // MV Bitmaps don't keep their source URL - record it so
        // the diagnostics can name the file behind each button.
        var urlByBitmap = (typeof WeakMap !== 'undefined') ? new WeakMap() : null;
        try {
          if (window.ImageManager && ImageManager.loadBitmap) {
            var origLoadBitmap = ImageManager.loadBitmap;
            ImageManager.loadBitmap = function (folder, filename, hue, smooth) {
              var bmp = origLoadBitmap.call(this, folder, filename, hue, smooth);
              try { if (urlByBitmap) urlByBitmap.set(bmp, String(folder) + String(filename) + '.png'); } catch (e) {}
              return bmp;
            };
          }
        } catch (e) {}

        // True while the current choice was flipped to the standard
        // window; restored when the choice closes.
        var fallbackArmed = false;
        var evaluating = false;

        function bitmapState(bmp) {
          var ready = false, errored = false, w = 0, h = 0, url = '';
          try { if (urlByBitmap) url = urlByBitmap.get(bmp) || ''; } catch (e) {}
          try { if (bmp && typeof bmp.isReady === 'function') ready = !!bmp.isReady(); } catch (e) {}
          try { if (bmp && typeof bmp.isError === 'function') errored = !!bmp.isError(); } catch (e) {}
          try {
            if (bmp && bmp._image) {
              w = bmp._image.naturalWidth || bmp.width || 0;
              h = bmp._image.naturalHeight || bmp.height || 0;
              if (!errored && bmp._image.complete && bmp._image.naturalWidth === 0) errored = true;
              if (!ready && bmp._image.complete && bmp._image.naturalWidth > 0) ready = true;
            }
          } catch (e) {}
          try { if (!w && bmp && bmp.width) w = bmp.width; if (!h && bmp && bmp.height) h = bmp.height; } catch (e) {}
          return { ready: ready, errored: errored, w: w, h: h, url: url };
        }

        function choiceTexts(win) {
          var texts = [];
          try {
            if (win && typeof win.maxItems === 'function') {
              for (var i = 0; i < win.maxItems(); i++) {
                var t = '';
                try { t = win.commandName ? win.commandName(i) : ''; } catch (e) {}
                if (!t && window.$gameMessage && $gameMessage.choices) {
                  try { t = $gameMessage.choices()[i] || ''; } catch (e2) {}
                }
                texts.push(t);
              }
            }
          } catch (e) {}
          return texts;
        }

        function drillGroup() {
          try {
            var scene = window.SceneManager && SceneManager._scene;
            if (!scene || !scene._drill_DCBu_sprite) return null;
            return { scene: scene, btn: scene._drill_DCBu_sprite, layer: scene._drill_DCBu_sprite._drill_layerSprite || null };
          } catch (e) { return null; }
        }

        // One inspection of the group right now. rendering counts
        // buttons that are actually on screen; allResolved is true
        // once every bitmap has loaded or errored (no more waiting
        // will change the picture); allErrored is true when every
        // bitmap failed - no ramp-in can save those.
        function describeGroup(g, gw, gh) {
          var out = { total: 0, rendering: 0, allResolved: true, allErrored: false, allOutOfBounds: false, detail: '' };
          if (!g || !g.layer) {
            out.detail = 'no Drill layer sprite (group not built yet)';
            out.allResolved = false;
            return out;
          }
          var tank = g.layer._drill_button_spriteTank || [];
          var ctx = g.layer._drill_contextLayer;
          var cx = ctx ? ctx.x : 0, cy = ctx ? ctx.y : 0;
          var parts = [];
          var outCount = 0, errCount = 0;
          for (var i = 0; i < tank.length; i++) {
            var s = tank[i];
            if (!s) continue;
            out.total++;
            var st = bitmapState(s.bitmap);
            var ax = cx + (s.x || 0), ay = cy + (s.y || 0);
            var inBounds = gw > 0 && ax >= 0 && ay >= 0 && ax < gw && ay < gh;
            if (!inBounds) outCount++;
            if (st.errored) errCount++;
            var rendering = !!s.visible && (s.opacity || 0) > 0 && st.ready && inBounds;
            if (rendering) out.rendering++;
            if (!st.ready && !st.errored) out.allResolved = false;
            parts.push('[' + i + '] (' + Math.round(ax) + ',' + Math.round(ay) + ') ' + st.w + 'x' + st.h +
              ' vis=' + !!s.visible + ' op=' + (s.opacity || 0) + ' ready=' + st.ready + ' err=' + st.errored +
              ' inBounds=' + inBounds + ' ' + st.url);
          }
          out.allErrored = out.total > 0 && errCount === out.total;
          out.allOutOfBounds = out.total > 0 && outCount === out.total;
          out.detail = 'group at (' + cx + ',' + cy + ') layerVis=' + !!g.layer.visible +
            ' btnVis=' + !!g.btn.visible + ' | ' + parts.join(' ; ');
          return out;
        }

        function onChoiceStart(win) {
          // A previous choice's fallback may have been left armed if
          // the player left mid-choice - restore Drill first so
          // this choice is evaluated fresh.
          try {
            if (fallbackArmed && window.$gameSystem) { $gameSystem._drill_DCBu_enable = true; fallbackArmed = false; }
          } catch (e) {}
          if (evaluating) return;
          evaluating = true;
          var texts = choiceTexts(win);
          var style = -1, sx = 0, sy = 0, folder = '', defImg = '', seq = '';
          try { style = $gameSystem._drill_DCBu_curStyle; } catch (e) {}
          try {
            var d = window.DrillUp && DrillUp.g_DCBu_data && DrillUp.g_DCBu_data[style - 1];
            if (d) {
              sx = d.x || 0; sy = d.y || 0; folder = d.btn_src_file || ''; defImg = d.btn_src_default || '';
              if (d.btn_src && d.btn_src.length) seq = ' seq=[' + d.btn_src.join(',') + ']';
            }
          } catch (e) {}
          var gw = 0, gh = 0, cw = 0, ch = 0, iw = 0, ih = 0;
          try { gw = Graphics.width; gh = Graphics.height; } catch (e) {}
          try { if (Graphics._canvas) { cw = Graphics._canvas.width; ch = Graphics._canvas.height; } } catch (e) {}
          try { iw = window.innerWidth; ih = window.innerHeight; } catch (e) {}
          var enabled = false;
          try { enabled = !!$gameSystem._drill_DCBu_enable; } catch (e) {}
          send('choice opened: ' + texts.length + ' options [' + texts.join(' | ') + '] drillStyle=' + style +
            ' at (' + sx + ',' + sy + ') img=' + folder + defImg + seq + ' drillEnabled=' + enabled +
            ' Graphics=' + gw + 'x' + gh + ' canvas=' + cw + 'x' + ch + ' inner=' + iw + 'x' + ih);

          var frame = 0;
          var decided = false;
          var clamped = false;
          function tick() {
            if (decided) return;
            frame++;
            var g = drillGroup();
            var report = describeGroup(g, gw, gh);
            // Drill OK: at least one button is actually rendering.
            if (report.rendering > 0) {
              decided = true; evaluating = false;
              send('choice drill ok: ' + report.rendering + '/' + report.total + ' buttons rendering - ' + report.detail);
              return;
            }
            // Decide when to stop waiting. Healthy buttons ramp
            // their opacity in over ~15 frames after their bitmaps
            // resolve, so a resolved-but-still-invisible group gets
            // 45 frames before it counts as broken - deciding on
            // frame 1 would false-positive on every healthy choice.
            // All bitmaps errored can never ramp in, so that decides
            // at once. A group that never builds gets 90 frames.
            var failNow = false;
            var failReason = '';
            if (report.allErrored) { failNow = true; failReason = 'all button images failed to load'; }
            else if (report.total === 0 && frame >= 90) { failNow = true; failReason = 'no button group built'; }
            else if (report.allResolved && frame >= 45) { failNow = true; failReason = 'buttons never became visible'; }
            else if (frame >= 90) { failNow = true; failReason = 'button images never resolved'; }
            if (!failNow) { requestAnimationFrame(tick); return; }
            // Every button is outside the game area but its image
            // is fine: pull the group back on screen once, through
            // the core's own setPosition (the frame update
            // re-applies data x/y, so writing the context layer
            // directly would be overwritten). Then re-evaluate.
            if (report.allOutOfBounds && !clamped && g && g.layer) {
              try {
                var ctx = g.layer._drill_contextLayer;
                var data = g.layer._drill_data;
                if (ctx && data && typeof g.layer.drill_COSB_setPosition === 'function') {
                  var minX = 0, minY = 0, maxX = 0, maxY = 0, first = true;
                  var tank = g.layer._drill_button_spriteTank || [];
                  for (var i = 0; i < tank.length; i++) {
                    var s = tank[i]; if (!s) continue;
                    var st = bitmapState(s.bitmap);
                    var hw = (st.w || 100) / 2, hh = (st.h || 100) / 2;
                    var x0 = ctx.x + (s.x || 0) - hw, x1 = ctx.x + (s.x || 0) + hw;
                    var y0 = ctx.y + (s.y || 0) - hh, y1 = ctx.y + (s.y || 0) + hh;
                    if (first) { minX = x0; maxX = x1; minY = y0; maxY = y1; first = false; }
                    else { minX = Math.min(minX, x0); maxX = Math.max(maxX, x1); minY = Math.min(minY, y0); maxY = Math.max(maxY, y1); }
                  }
                  var dx = 0, dy = 0;
                  if (minX < 0) dx = -minX; else if (maxX > gw) dx = gw - maxX;
                  if (minY < 0) dy = -minY; else if (maxY > gh) dy = gh - maxY;
                  if (dx !== 0 || dy !== 0) {
                    clamped = true;
                    g.layer.drill_COSB_setPosition(ctx.x + dx, ctx.y + dy);
                    send('choice clamp: group was out of bounds, moved by (' + dx + ',' + dy + ') - re-checking');
                    frame = 0;
                    requestAnimationFrame(tick);
                    return;
                  }
                }
              } catch (e) {}
            }
            decided = true; evaluating = false;
            if (report.total === 0) {
              send('choice drill missing: no button group/buttons found after ' + frame + ' frames - ' + report.detail);
            } else {
              send('choice drill not rendering after ' + frame + ' frames (' + failReason + '): ' + report.detail);
            }
            fallbackToStandardWindow(win);
          }
          requestAnimationFrame(tick);
        }

        function fallbackToStandardWindow(win) {
          // 1. Hide the Drill group for this choice.
          try {
            var g = drillGroup();
            if (g && g.btn) {
              g.btn.visible = false;
              if (g.layer) {
                try { g.layer.drill_COSB_destroy(); } catch (e) {}
                g.btn._drill_layerSprite = null;
              }
            }
          } catch (e) {}
          // 2. Flip Drill off so the standard window's visibility
          //    check (drill_DCBo_isVisible) passes, then refresh it
          //    visible. The window was already started and is
          //    active - that is why blind taps worked - so it only
          //    needs to be shown, not re-created.
          var wasEnabled = true;
          try { wasEnabled = !!$gameSystem._drill_DCBu_enable; $gameSystem._drill_DCBu_enable = false; } catch (e) {}
          fallbackArmed = wasEnabled;
          try {
            if (win.drill_DCBo_refreshVisible) win.drill_DCBo_refreshVisible();
            else win.refresh();
          } catch (e) { try { win.refresh(); } catch (e2) {} }
          try { win.visible = true; win.open(); win.activate(); } catch (e) {}
          send('choice fallback: standard text window shown (Drill group hidden, drillEnabled restored on close)');
        }

        function onChoiceEnd() {
          if (!fallbackArmed) return;
          fallbackArmed = false;
          try { if (window.$gameSystem) $gameSystem._drill_DCBu_enable = true; } catch (e) {}
        }

        try {
          var origStart = Window_ChoiceList.prototype.start;
          Window_ChoiceList.prototype.start = function () {
            var r = origStart.apply(this, arguments);
            try { onChoiceStart(this); } catch (e) {}
            return r;
          };
        } catch (e) {}
        try {
          var origClose = Window_ChoiceList.prototype.close;
          Window_ChoiceList.prototype.close = function () {
            try { onChoiceEnd(); } catch (e) {}
            return origClose.apply(this, arguments);
          };
        } catch (e) {}
        try {
          if (window.Game_Message && Game_Message.prototype.clear) {
            var origClear = Game_Message.prototype.clear;
            Game_Message.prototype.clear = function () {
              try { onChoiceEnd(); } catch (e) {}
              return origClear.apply(this, arguments);
            };
          }
        } catch (e) {}
        send('choice fallback: Drill choice watchdog installed');
      }
    })();
    """
}
