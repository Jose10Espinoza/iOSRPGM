import Foundation

/// Invisible Drill choice buttons (build 30; hole fixed in build 32).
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
/// Build 32 — why build 30's fallback never fired (read from the
/// shipped code + the 2026-12-08T04:26:48Z log, not assumed):
/// - The log's `choice fallback: Drill choice buttons not detected
///   after 30s - standard window untouched` is the shim's BOOT
///   timer, not the per-choice watchdog. The boot gate required
///   `Window_ChoiceList` AND a truthy `$gameSystem` AND a defined
///   `$gameSystem._drill_DCBu_enable` — game state that only exists
///   after a save loads — with a hard 300-try (30 s) budget, and a
///   `catch (e) { clearInterval(bootTimer); }` that silently kills
///   the whole shim on any exception. If the budget expired first,
///   `install()` never ran, so the per-choice watchdog (45/90
///   frames) never existed. The "not detected" branch then logged
///   and did nothing — exactly the invisible-choice case.
/// - The per-choice fallback itself DID handle the never-built
///   case (it called `fallbackToStandardWindow` for total === 0);
///   it just never got installed. The hole was the boot gate, not
///   the choice logic. Verified against Drill's own source
///   (DrillUp/drill_plugins): `_drill_DCBu_enable` is set in the
///   `Game_System.prototype.initialize` alias (line 816-820) and in
///   save data on load, `scene._drill_DCBu_sprite` /
///   `_drill_layerSprite` / `_drill_button_spriteTank` /
///   `_drill_contextLayer` are the real field names, and the COSB
///   core's update early-returns while any bitmap is not ready
///   (line 1697, `drill_COSB_isReady`) with buttons starting at
///   opacity 0 and ramping in (line 1740, 2585).
///
/// Build 32 therefore changes the shim in four ways:
/// 1. Install gate: only `Window_ChoiceList` existing (a class
///    defined at script load, before any game object exists). No
///    `$gameSystem` requirement, no Drill-flag requirement, NO
///    try cap and NO silent kill — the timer keeps polling until
///    the class exists. Every Drill-state read is defensive at
///    choice time instead. A double-wrap guard marks the
///    prototype so a second install can never wrap `start` twice.
/// 2. The hole is closed: "not detected" now TRIGGERS the
///    fallback instead of logging and doing nothing. When a
///    choice is open and no Drill buttons are rendering — never
///    built, bitmaps errored, or resolved-but-invisible — the shim
///    hides the Drill group (if any), flips the Drill enable flag
///    off so the standard window's visibility check passes, and
///    shows the standard text window. The standard window is the
///    known-good renderer (question text renders fine), so showing
///    it is always safe. Only exception: if Drill is not the
///    renderer for this choice (flag false/undefined/absent), the
///    standard window is already in use and the shim does nothing.
/// 3. Decision within ~2 s: the watchdog is driven by
///    requestAnimationFrame AND a 100 ms wall-clock interval, so
///    the 2 s deadline fires even if rAF stalls (throttled
///    webview). All-errored bitmaps still decide at once; a
///    resolved-but-invisible group still decides at 45 frames.
///    Evaluation also stops the moment the choice closes, so a
///    fallback can never reopen a window the player already
///    answered.
/// 4. Diagnostics that explain the miss: at choice open and at
///    fallback time the log now records the Drill enable flag
///    value (including `undefined` / `no $gameSystem`), whether
///    the Drill button-group object exists, how many button
///    sprites exist with their visible/opacity/bitmap state, and
///    the standard window's visible/active/open state. After a
///    fallback the shim re-asserts the standard window visible
///    for a few frames, in case a per-frame visibility hook races
///    it. Drill is re-enabled when the choice closes, so the next
///    choice is evaluated fresh. When Drill renders fine the shim
///    logs `choice drill ok` and touches nothing.
///
/// Verified on the VM (not just compiled): the shim passes a
/// Node mock-DOM harness against the shipped script text
/// (install with the Drill flag undefined, install when the class
/// appears late, healthy ramp-up with no early fallback,
/// never-built fallback within 2 s, errored bitmaps immediate
/// fallback, resolved-but-invisible fallback, fallback with rAF
/// stalled, Drill-disabled choice untouched, restore on close).
/// Device proof is still Jose's step.
enum GameChoiceFallback {
    /// Injected at document start, after the input bridge. It waits
    /// for the choice-window class to exist before installing, so it
    /// never runs before the engine it wraps is loaded.
    static let script = """
    (function () {
      function send(msg) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: 'choice', message: String(msg), source: '', line: 0
          });
        } catch (e) {}
      }

      // Install as soon as the choice-window class exists. Gate
      // ONLY on that: it is defined at script load, before any game
      // object exists. Never gate on $gameSystem or the Drill flag
      // (they only exist after a save loads), and never give up —
      // build 30's 300-try/30 s expiry is exactly how the watchdog
      // never ran on Jose's phone. A catch that clears the timer
      // would silently kill the shim the same way, so a transient
      // error here just retries on the next tick.
      var installed = false;
      var bootTimer = setInterval(function () {
        try {
          if (typeof window.Window_ChoiceList !== 'undefined' &&
              Window_ChoiceList.prototype &&
              typeof Window_ChoiceList.prototype.start === 'function') {
            clearInterval(bootTimer);
            if (!installed) { installed = true; install(); }
          }
        } catch (e) {}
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
        // Stops the in-flight evaluation (set while a choice is
        // being watched); called when the choice closes so a
        // fallback can never reopen a window already answered.
        var stopEval = null;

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

        // The Drill enable flag, read defensively: it is set in
        // Game_System.initialize on New Game and carried in save
        // data on Continue, so it can legitimately be undefined
        // (no $gameSystem yet) or absent (old save shape). The
        // value is logged, never assumed.
        function drillFlag() {
          try {
            if (typeof window.$gameSystem === 'undefined' || !window.$gameSystem) {
              return { present: false, value: 'no $gameSystem' };
            }
            var v = window.$gameSystem._drill_DCBu_enable;
            if (typeof v === 'undefined') return { present: false, value: 'undefined' };
            return { present: true, value: !!v };
          } catch (e) {
            return { present: false, value: 'error' };
          }
        }

        function winState(win) {
          var vis = '?', act = '?', opn = '?';
          try { vis = !!win.visible; } catch (e) {}
          try { act = !!win.active; } catch (e) {}
          try { if (win && typeof win.isOpen === 'function') opn = win.isOpen() ? 'open' : 'closed'; } catch (e) {}
          return 'vis=' + vis + ' active=' + act + ' ' + opn;
        }

        function drillGroup() {
          try {
            var scene = window.SceneManager && SceneManager._scene;
            if (!scene || !scene._drill_DCBu_sprite) return null;
            return { scene: scene, btn: scene._drill_DCBu_sprite, layer: scene._drill_DCBu_sprite._drill_layerSprite || null };
          } catch (e) { return null; }
        }

        function buttonCount(g) {
          try {
            if (g && g.layer && g.layer._drill_button_spriteTank) return g.layer._drill_button_spriteTank.length;
          } catch (e) {}
          return 0;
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
          var flag = drillFlag();
          var g0 = drillGroup();
          var groupDesc = g0 ? (g0.layer ? 'built' : 'sprite-no-layer') : 'missing';
          send('choice opened: ' + texts.length + ' options [' + texts.join(' | ') + '] drillStyle=' + style +
            ' at (' + sx + ',' + sy + ') img=' + folder + defImg + seq + ' drillEnabled=' + flag.value +
            ' group=' + groupDesc + ' buttons=' + buttonCount(g0) + ' win[' + winState(win) + ']' +
            ' Graphics=' + gw + 'x' + gh + ' canvas=' + cw + 'x' + ch + ' inner=' + iw + 'x' + ih);

          // Only evaluate when Drill is actually the renderer for
          // this choice. If the flag is false, undefined, or there
          // is no $gameSystem, the standard window is already the
          // renderer (Drill's own isVisible returns true) - there
          // is nothing to fall back to, so leave it alone.
          if (flag.value !== true) {
            evaluating = false;
            send('choice: standard window in use (Drill not enabled, flag=' + flag.value + ') - nothing to watch');
            return;
          }

          var frame = 0;
          var decided = false;
          var clamped = false;
          var startMs = Date.now();
          var deadlineMs = startMs + 2000;
          var deadlineTimer = null;

          function stopTimers() {
            try { if (deadlineTimer) { clearInterval(deadlineTimer); deadlineTimer = null; } } catch (e) {}
          }
          function finish() {
            decided = true; evaluating = false; stopTimers(); stopEval = null;
          }
          stopEval = finish;

          function evaluate() {
            if (decided) return;
            var g = drillGroup();
            var report = describeGroup(g, gw, gh);
            // Drill OK: at least one button is actually rendering.
            if (report.rendering > 0) {
              finish();
              send('choice drill ok: ' + report.rendering + '/' + report.total + ' buttons rendering - ' + report.detail);
              return;
            }
            // Decide when to stop waiting. Healthy buttons ramp
            // their opacity in over ~15 frames after their bitmaps
            // resolve, so a resolved-but-still-invisible group gets
            // 45 frames before it counts as broken - deciding on
            // frame 1 would false-positive on every healthy choice.
            // All bitmaps errored can never ramp in, so that decides
            // at once. A group that never builds, and anything
            // still undecided at the 2 s wall-clock deadline,
            // decides then: the deadline is what closes the hole
            // build 30 left, where "not detected" logged and did
            // nothing. Never-built is a fallback, not a log line.
            var now = Date.now();
            var failNow = false;
            var failReason = '';
            if (report.allErrored) { failNow = true; failReason = 'all button images failed to load'; }
            else if (report.allResolved && frame >= 45) { failNow = true; failReason = 'buttons never became visible'; }
            else if (frame >= 90) { failNow = true; failReason = 'button images never resolved'; }
            else if (now >= deadlineMs) { failNow = true; failReason = 'no rendering buttons within 2s'; }
            if (!failNow) return;
            // Every button is outside the game area but its image
            // is fine: pull the group back on screen once, through
            // the core's own setPosition (the frame update
            // re-applies data x/y, so writing the context layer
            // directly would be overwritten). Then re-evaluate
            // against the same deadline.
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
                    return;
                  }
                }
              } catch (e) {}
            }
            var flag2 = drillFlag();
            var g2 = drillGroup();
            var snapshot = 'drillEnabled=' + flag2.value + ' group=' + (g2 ? (g2.layer ? 'built' : 'sprite-no-layer') : 'missing') +
              ' buttons=' + buttonCount(g2) + ' win[' + winState(win) + ']';
            finish();
            if (report.total === 0) {
              send('choice drill missing: no button group/buttons found after ' + frame + ' frames (' + failReason + ') ' + snapshot + ' - ' + report.detail);
            } else {
              send('choice drill not rendering after ' + frame + ' frames (' + failReason + '): ' + snapshot + ' - ' + report.detail);
            }
            fallbackToStandardWindow(win, failReason);
          }

          function rafTick() {
            if (decided) return;
            frame++;
            evaluate();
            if (!decided) requestAnimationFrame(rafTick);
          }
          // Wall-clock enforcement: if requestAnimationFrame stalls
          // (throttled webview), the interval still drives the
          // 2 s deadline decision. Both paths call the same
          // evaluate(); the decided flag makes them idempotent.
          deadlineTimer = setInterval(function () { evaluate(); }, 100);
          requestAnimationFrame(rafTick);
        }

        function fallbackToStandardWindow(win, reason) {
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
          send('choice fallback: standard text window shown (' + reason + ') win[' + winState(win) + '] (Drill group hidden, drillEnabled restored on close)');
          // Re-assert for a few frames in case a per-frame
          // visibility hook races the one-time show; stops the
          // moment the choice closes (fallbackArmed clears).
          var reassert = 0;
          function reassertTick() {
            if (!fallbackArmed) return;
            if (reassert++ >= 30) return;
            try {
              if (win && win.visible !== true) win.visible = true;
              try { if (win && typeof win.isOpen === 'function' && !win.isOpen()) win.open(); } catch (e2) {}
              try { if (win) win.activate(); } catch (e3) {}
            } catch (e) {}
            requestAnimationFrame(reassertTick);
          }
          requestAnimationFrame(reassertTick);
        }

        function onChoiceEnd() {
          // Stop any in-flight evaluation first: the choice is
          // answered, so a fallback now would reopen a closed
          // window.
          try { if (stopEval) { var s = stopEval; stopEval = null; s(); } } catch (e) {}
          if (!fallbackArmed) return;
          fallbackArmed = false;
          try { if (window.$gameSystem) $gameSystem._drill_DCBu_enable = true; } catch (e) {}
        }

        try {
          if (!Window_ChoiceList.prototype.__iosrpgm_choiceWrapped) {
            Window_ChoiceList.prototype.__iosrpgm_choiceWrapped = true;
            var origStart = Window_ChoiceList.prototype.start;
            Window_ChoiceList.prototype.start = function () {
              var r = origStart.apply(this, arguments);
              try { onChoiceStart(this); } catch (e) {}
              return r;
            };
            var origClose = Window_ChoiceList.prototype.close;
            Window_ChoiceList.prototype.close = function () {
              try { onChoiceEnd(); } catch (e) {}
              return origClose.apply(this, arguments);
            };
          }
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
