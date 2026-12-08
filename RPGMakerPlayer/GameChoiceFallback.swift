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
/// Build 33 — the standard window is the invisible one (read from
/// the 2026-12-08T04:47:14Z log, not assumed):
/// - Every choice in that session reads
///   `drillEnabled=undefined group=missing buttons=0
///   win[vis=true active=true closed]` and the shim logs
///   `choice: standard window in use (Drill not enabled,
///   flag=undefined) - nothing to watch` — then does nothing.
///   Drill is NOT the renderer for these choices; the standard
///   MV text window is. Jose still cannot see the options.
/// - The "closed" in that one snapshot is openness at open-time
///   (the window animates 0 -> 255 over ~8 frames), so a single
///   snapshot cannot say whether the window opens, stays shut,
///   or sits off-screen. The shim therefore now watches the
///   standard window OVER TIME (open / +500 ms / +2 s): openness,
///   x/y/width/height, whether update() runs at all, the skin it
///   uses, and the canvas/viewport geometry (canvas CSS rect vs
///   inner size vs visualViewport — the game is 1440x1008 in a
///   980-wide layout viewport, so a window placed at the right
///   edge of the game area can sit outside the visible page).
/// - Two rescues, applied only while a standard-window choice is
///   open and only when the data says they are needed: (a) if
///   openness is still < 255 after ~500 ms, force it open
///   (openness 255, opacity 255, backOpacity 255, visible,
///   activate); (b) if the window rect lies outside the visible
///   game-coordinate range, clamp its position into view,
///   re-applied while the choice is open in case
///   updatePlacement moves it back. The Drill path is untouched.
/// - Verified on the VM (not just compiled): the shim passes a
///   Node mock-DOM harness against the shipped script text —
///   the build 30-32 cases plus build 33's stuck-openness
///   force-open, healthy-window untouched, and off-screen clamp
///   (21 checks, all passing). Device proof is still Jose's step.
///
/// Build 34 — the double UI (read from the
/// 2026-12-08T05:13:28Z log + Jose's 3 screenshots, not assumed):
/// - The clamp works: every choice opens at y=2016 (exactly 2x
///   the 1008 game height, off the bottom of the screen) and is
///   clamped into view (y=724/772/868), openness recovering to
///   255 on its own. The force-open was never needed — it stays
///   only as a safety net.
/// - Screenshot 1 (volume selection) shows BOTH the Drill image
///   buttons (dark bars, top-center) AND the clamped standard
///   window (purple hex box below). Screenshots 2 (Yes/No) and 3
///   (Asuna question) show ONLY the standard window — correct.
///   So the shim must tell Drill choices from standard choices
///   per choice, and it could not: every "choice opened" line
///   reads `drillEnabled=undefined group=missing buttons=0`.
/// - Root cause, read from Drill's own public source
///   (DrillUp/drill_plugins): the game runs
///   Drill_DialogChoiceButton v1.2 (2023-01-15, commit 1d8a79d),
///   which uses the OLD `DCB` naming — the shim read the v1.4
///   `DCBu` names, which do not exist in this game, so every
///   lookup returned undefined/missing. The real v1.2 paths:
///   `$gameSystem._drill_DCB_enable`, `$gameSystem._drill_DCB_curStyle`,
///   `DrillUp.g_DCB_data`, `scene._drill_DCB_sprite`
///   (`Drill_DCB_BtnLayerSprite`), its child
///   `._drill_layer_sprite` (v1.4: `_drill_layerSprite`), and the
///   COSB v1.7 button tank `._drill_button_spriteTank` on it.
///   (COSB v1.7 has no `_drill_contextLayer` — that is v1.8;
///   the context layer is `._layer_context` there.) The build
///   32 report's "real field names" were the v1.4 ones.
/// - The y=2016 itself is Drill's own hiding: v1.2's
///   `Window_ChoiceList.updatePlacement` alias sets
///   `this.y = Graphics.boxHeight * 2` when the group is
///   enabled. For a Drill choice the standard window is MEANT
///   to sit off-screen; clamping it into view is what doubled
///   the UI. Build 33 also made it worse structurally:
///   `onChoiceStart` calls `watchStandard(...)` and then
///   `return`s, so the Drill evaluation below it is dead code
///   that can never run.
/// - Build 34 therefore restructures `onChoiceStart` into one
///   branch per choice: Drill candidate (flag true, or the
///   button layer / buttons exist) -> the Drill evaluation
///   over ~2 s, standard window untouched; otherwise -> the
///   standard watch (clamp / force-open safety net). The
///   standard watch re-checks Drill for the first 500 ms in
///   case the group appears late, and if it does it switches
///   to the Drill evaluation and returns an already-clamped
///   window to y = boxHeight*2. A Drill fallback (buttons
///   never render) still shows the standard window — and now
///   hands it to the standard watch so it gets clamped into
///   view instead of sitting at y=2016. All Drill reads check
///   the v1.2 `DCB` names first with the v1.4 `DCBu` names as
///   fallback, so a future plugin update does not re-break
///   detection. Verified in the Node harness: Drill rendering
///   -> standard window untouched; Drill absent -> clamped;
///   Drill appearing late -> switched, window returned
///   off-screen; Drill never rendering -> fallback + clamped.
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

        // Count Window_ChoiceList.update() calls per choice
        // (build 33): the standard window animates its openness
        // in update(), so a window whose update never runs stays
        // at openness 0 forever. The counter is reset at choice
        // start and read by the standard-window watcher. The
        // wrapper only counts and calls through — it changes no
        // engine behaviour.
        try {
          if (Window_ChoiceList.prototype && typeof Window_ChoiceList.prototype.update === 'function' &&
              !Window_ChoiceList.prototype.__iosrpgm_updateCounted) {
            Window_ChoiceList.prototype.__iosrpgm_updateCounted = true;
            var origUpdate = Window_ChoiceList.prototype.update;
            Window_ChoiceList.prototype.update = function () {
              try { this.__iosrpgm_updateCount = (this.__iosrpgm_updateCount || 0) + 1; } catch (e) {}
              return origUpdate.apply(this, arguments);
            };
          }
        } catch (e) {}
        var evaluating = false;
        // Stops the in-flight evaluation (set while a choice is
        // being watched); called when the choice closes so a
        // fallback can never reopen a window already answered.
        var stopEval = null;
        // A fallback that flipped Drill off for one choice, and
        // which flag name it flipped (build 34: v1.2 DCB vs v1.4
        // DCBu — the restore must write the same field).
        var fallbackArmed = false;
        var fallbackFlagName = null;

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
        //
        // Build 34 — the name matters: this game runs Drill
        // v1.2, whose flag is `_drill_DCB_enable`; v1.4 renamed
        // it `_drill_DCBu_enable`. Builds 30-33 read only the
        // v1.4 name, which does not exist in this game, so the
        // flag read `undefined` for every choice — including the
        // volume selection whose Drill buttons visibly rendered.
        // Read the game's (v1.2) name first, v1.4 as fallback.
        function drillFlag() {
          try {
            if (typeof window.$gameSystem === 'undefined' || !window.$gameSystem) {
              return { present: false, value: 'no $gameSystem', ver: 'none', name: null };
            }
            if (typeof window.$gameSystem._drill_DCB_enable !== 'undefined') {
              return { present: true, value: !!window.$gameSystem._drill_DCB_enable, ver: 'DCB', name: '_drill_DCB_enable' };
            }
            if (typeof window.$gameSystem._drill_DCBu_enable !== 'undefined') {
              return { present: true, value: !!window.$gameSystem._drill_DCBu_enable, ver: 'DCBu', name: '_drill_DCBu_enable' };
            }
            return { present: false, value: 'undefined', ver: 'none', name: null };
          } catch (e) {
            return { present: false, value: 'error', ver: 'none', name: null };
          }
        }

        // Current Drill style index, same v1.2-first naming.
        function drillCurStyle() {
          try {
            if (window.$gameSystem && typeof window.$gameSystem._drill_DCB_curStyle !== 'undefined') {
              return window.$gameSystem._drill_DCB_curStyle;
            }
          } catch (e) {}
          try {
            if (window.$gameSystem && typeof window.$gameSystem._drill_DCBu_curStyle !== 'undefined') {
              return window.$gameSystem._drill_DCBu_curStyle;
            }
          } catch (e) {}
          return -1;
        }

        // Style data for a style index: v1.2 `g_DCB_data` first,
        // v1.4 `g_DCBu_data` as fallback.
        function drillStyleData(style) {
          try {
            var d = window.DrillUp && DrillUp.g_DCB_data && DrillUp.g_DCB_data[style - 1];
            if (d) return d;
            return window.DrillUp && DrillUp.g_DCBu_data && DrillUp.g_DCBu_data[style - 1];
          } catch (e) { return null; }
        }

        function winState(win) {
          var vis = '?', act = '?', opn = '?';
          try { vis = !!win.visible; } catch (e) {}
          try { act = !!win.active; } catch (e) {}
          try { if (win && typeof win.isOpen === 'function') opn = win.isOpen() ? 'open' : 'closed'; } catch (e) {}
          return 'vis=' + vis + ' active=' + act + ' ' + opn;
        }

        // The Drill button-group sprite on the current scene.
        // Build 34: v1.2 stores it as `scene._drill_DCB_sprite`
        // (a Drill_DCB_BtnLayerSprite, created in
        // Scene_Map.createAllWindows); v1.4 renamed it
        // `_drill_DCBu_sprite`. Its child layer sprite is
        // `._drill_layer_sprite` in v1.2 (v1.4:
        // `_drill_layerSprite`). The BtnLayerSprite itself exists
        // on every map scene — it is the LAYER child that only
        // exists once Drill builds the buttons, so 'built' vs
        // 'sprite-no-layer' is the meaningful distinction.
        function drillGroup() {
          try {
            var scene = window.SceneManager && SceneManager._scene;
            if (!scene) return null;
            var btn = scene._drill_DCB_sprite || scene._drill_DCBu_sprite || null;
            if (!btn) return null;
            var layer = btn._drill_layer_sprite || btn._drill_layerSprite || null;
            return { scene: scene, btn: btn, layer: layer };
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
          // Button positions are relative to the COSB content
          // layer: `._layer_context` in COSB v1.7 (this game),
          // `._drill_contextLayer` in v1.8. Its x/y are the
          // style's group position (720,336 for style 1). The
          // layer sprite's and BtnLayerSprite's own offsets are
          // normally 0 for the picture layer, but included so a
          // moved group is measured where it really is.
          var ctx = g.layer._layer_context || g.layer._drill_contextLayer || null;
          var cx = ctx ? ctx.x : 0, cy = ctx ? ctx.y : 0;
          try { cx += (g.layer.x || 0) + (g.btn.x || 0); cy += (g.layer.y || 0) + (g.btn.y || 0); } catch (e) {}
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
          // this choice is evaluated fresh. Restores the same
          // flag name the fallback flipped (build 34).
          try {
            if (fallbackArmed && window.$gameSystem) {
              var rfn = fallbackFlagName || '_drill_DCB_enable';
              $gameSystem[rfn] = true; fallbackArmed = false; fallbackFlagName = null;
            }
          } catch (e) {}
          if (evaluating) return;
          evaluating = true;
          var texts = choiceTexts(win);
          var style = -1, sx = 0, sy = 0, folder = '', defImg = '', seq = '';
          try { style = drillCurStyle(); } catch (e) {}
          try {
            var d = drillStyleData(style);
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
            ' drillVer=' + flag.ver +
            ' group=' + groupDesc + ' buttons=' + buttonCount(g0) + ' win[' + winState(win) + ']' +
            ' Graphics=' + gw + 'x' + gh + ' canvas=' + cw + 'x' + ch + ' inner=' + iw + 'x' + ih);

          // Branch on the REAL Drill state (build 34). Drill is
          // the renderer for this choice when its flag is true,
          // or the button layer / buttons already exist — the
          // group is built on the first frame after the flag
          // flips true, which is before the choice opens (the
          // enabling plugin command runs before Show Choices),
          // so a Drill choice already has its layer at start.
          // For a Drill choice, evaluate Drill over ~2 s and
          // leave the standard window EXACTLY as the game left
          // it: Drill hides it itself at y = boxHeight*2, and
          // clamping it into view is the double UI build 33
          // created. Only when Drill is NOT the renderer does
          // the standard window get watched (and clamped):
          // the 2026-12-08T04:47:14Z log proves it can be
          // invisible too (every choice in that session is a
          // standard-window choice Jose could not see).
          // Build 33's bug was structural as well as
          // diagnostic: it called watchStandard() and then
          // `return`ed, so the Drill evaluation below was dead
          // code that could never run. There is no early return
          // here anymore — exactly one evaluation starts.
          var drillCandidate = false;
          try {
            drillCandidate = (flag.value === true) || (g0 && !!g0.layer) || buttonCount(g0) > 0;
          } catch (e) {}
          if (drillCandidate) {
            evaluateDrill(win, gw, gh, texts, null);
          } else {
            try { watchStandard(win, flag, texts, gw, gh); }
            catch (e) { evaluating = false; }
          }
          return;
        }

        // ---- Drill evaluation (build 32, fixed in build 34) ----
        // Runs when Drill is the renderer for this choice. One
        // decision within ~2 s: buttons rendering -> log and
        // touch nothing (the standard window stays where Drill
        // put it, off-screen); buttons never rendering ->
        // fall back to the standard window (which is then handed
        // to the standard watch so it gets clamped into view).
        // `restoreStandard`, when given, undoes a standard-watch
        // clamp that already happened before Drill was detected
        // (late-appearing group) — it returns the window to
        // Drill's own hiding spot, y = boxHeight*2.
        function evaluateDrill(win, gw, gh, texts, restoreStandard) {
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
              try { if (restoreStandard) restoreStandard(); } catch (e) {}
              finish();
              send('choice drill ok: ' + report.rendering + '/' + report.total + ' buttons rendering - standard window left as the game left it - ' + report.detail);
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
            fallbackToStandardWindow(win, failReason, gw, gh, texts);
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

        // ---- Standard-window watch (build 33) ----
        // Runs when Drill is NOT the renderer: the standard MV
        // text window is the choice UI, and the 2026-12-08 log
        // proves it can be invisible (visible=true, active=true
        // at open, options never seen). A single snapshot cannot
        // tell an opening window from a stuck or off-screen one,
        // so poll openness / position / geometry at open, +500 ms
        // and +2 s, and rescue when the data says so:
        //  (a) openness stuck < 255 -> force open (openness 255,
        //      opacity 255, backOpacity 255, visible, activate);
        //  (b) window rect outside the visible game-coordinate
        //      range -> clamp x/y into view, re-applied while the
        //      choice is open in case updatePlacement moves it.
        // Stops the moment the choice closes (stopEval) or after
        // ~3 s. Never touches a healthy window: if openness
        // animates to 255 and the rect is in view, it only logs.
        function winGeom(win) {
          var g = { x: 0, y: 0, w: 0, h: 0, opn: -1, opac: -1, backOpac: -1, skin: '', updates: 0 };
          try { g.x = win.x || 0; g.y = win.y || 0; } catch (e) {}
          try { g.w = win.width || 0; g.h = win.height || 0; } catch (e) {}
          try { g.opn = (typeof win.openness === 'number') ? win.openness : -1; } catch (e) {}
          try { g.opac = (typeof win.opacity === 'number') ? win.opacity : -1; } catch (e) {}
          try { g.backOpac = (typeof win.backOpacity === 'number') ? win.backOpacity : -1; } catch (e) {}
          try { if (win._windowSkin && urlByBitmap) g.skin = urlByBitmap.get(win._windowSkin) || ''; } catch (e) {}
          try { g.updates = win.__iosrpgm_updateCount || 0; } catch (e) {}
          return g;
        }

        // Canvas CSS rect + viewport, mapped back to game
        // coordinates: the game is 1440x1008 in a 980-wide layout
        // viewport, so a window at the right edge of the game area
        // can sit outside the visible page even though its game
        // coordinates look fine. Returns the visible game-coord
        // ranges plus the raw numbers for the log.
        function viewGeom(gw, gh) {
          var v = { scale: 0, rectL: 0, rectT: 0, rectW: 0, rectH: 0, vw: 0, vh: 0, scrollX: 0, scrollY: 0, dpr: 0,
                    visX0: 0, visX1: 0, visY0: 0, visY1: 0 };
          try {
            var c = document.querySelector ? document.querySelector('canvas') : null;
            if (c && c.getBoundingClientRect) {
              var r = c.getBoundingClientRect();
              v.rectL = r.left || 0; v.rectT = r.top || 0; v.rectW = r.width || 0; v.rectH = r.height || 0;
            }
          } catch (e) {}
          try { v.vw = window.innerWidth || 0; v.vh = window.innerHeight || 0; } catch (e) {}
          try {
            if (window.visualViewport) {
              v.vw = window.visualViewport.width || v.vw;
              v.vh = window.visualViewport.height || v.vh;
            }
          } catch (e) {}
          try { v.scrollX = window.scrollX || 0; v.scrollY = window.scrollY || 0; } catch (e) {}
          try { v.dpr = window.devicePixelRatio || 0; } catch (e) {}
          try {
            if (v.rectW > 0 && gw > 0) {
              v.scale = v.rectW / gw;
              v.visX0 = (0 - v.rectL) / v.scale;
              v.visX1 = (v.vw - v.rectL) / v.scale;
              v.visY0 = (0 - v.rectT) / v.scale;
              v.visY1 = (v.vh - v.rectT) / v.scale;
            }
          } catch (e) {}
          return v;
        }

        function watchStandard(win, flag, texts, gw, gh) {
          evaluating = true;
          try { win.__iosrpgm_updateCount = 0; } catch (e) {}
          var startMs = Date.now();
          var stopped = false;
          var forcedOpen = false;
          var clamped = false;
          send('choice: standard window in use (Drill not enabled, flag=' + flag.value + ') - watching openness/geometry');

          function snapshot(tag) {
            var g = winGeom(win);
            var v = viewGeom(gw, gh);
            return tag + ': t=' + (Date.now() - startMs) + 'ms openness=' + g.opn + '/255 x=' + Math.round(g.x) + ' y=' + Math.round(g.y) +
              ' ' + Math.round(g.w) + 'x' + Math.round(g.h) + ' win[' + winState(win) + '] updates=' + g.updates +
              ' opacity=' + g.opac + ' backOpacity=' + g.backOpac + ' skin=' + (g.skin || '(default)') +
              ' | canvasRect=(' + Math.round(v.rectL) + ',' + Math.round(v.rectT) + ',' + Math.round(v.rectW) + 'x' + Math.round(v.rectH) +
              ') scale=' + (v.scale ? v.scale.toFixed(3) : '?') + ' viewport=' + Math.round(v.vw) + 'x' + Math.round(v.vh) +
              ' scroll=(' + v.scrollX + ',' + v.scrollY + ') dpr=' + v.dpr +
              ' visibleGameX=[' + Math.round(v.visX0) + ',' + Math.round(v.visX1) + '] visibleGameY=[' + Math.round(v.visY0) + ',' + Math.round(v.visY1) + ']';
          }

          function rescue() {
            if (stopped) return;
            var g = winGeom(win);
            var v = viewGeom(gw, gh);
            var t = Date.now() - startMs;
            // (a) Openness stuck: the window animates 0 -> 255
            // over ~8 frames in update(). Still < 255 after
            // 500 ms while the choice is open means the animation
            // never runs (update() not called) or is held at 0 —
            // force it open. Re-asserted each poll: a per-frame
            // hook that resets openness loses to this.
            if (t >= 500 && g.opn >= 0 && g.opn < 255) {
              try {
                win.openness = 255;
                try { if (typeof win.opacity === 'number') win.opacity = 255; } catch (e2) {}
                try { if (typeof win.backOpacity === 'number') win.backOpacity = 255; } catch (e2) {}
                win.visible = true;
                try { win.open(); } catch (e2) {}
                try { win.activate(); } catch (e2) {}
              } catch (e) {}
              if (!forcedOpen) {
                forcedOpen = true;
                send('choice standard forced open: openness was ' + g.opn + ' at t=' + t + 'ms (updates=' + g.updates + ', skin=' + (g.skin || '(default)') + ') -> 255');
              }
            }
            // (b) Off-screen: the window rect lies outside the
            // visible game-coordinate range (e.g. right-aligned
            // at the 1440-wide game edge while only the left
            // ~980 CSS px of the canvas are on screen). Clamp
            // into view with an 8 px margin; re-applied each poll
            // because updatePlacement can move it back.
            if (v.scale > 0 && g.w > 0 && g.h > 0) {
              var nx = g.x, ny = g.y;
              var m = 8;
              if (g.x < v.visX0 + m) nx = v.visX0 + m;
              if (g.x + g.w > v.visX1 - m) nx = v.visX1 - m - g.w;
              if (nx < v.visX0 + m) nx = v.visX0 + m;
              if (g.y < v.visY0 + m) ny = v.visY0 + m;
              if (g.y + g.h > v.visY1 - m) ny = v.visY1 - m - g.h;
              if (ny < v.visY0 + m) ny = v.visY0 + m;
              if (nx !== g.x || ny !== g.y) {
                try { win.x = nx; win.y = ny; } catch (e) {}
                clamped = true;
                send('choice standard clamped: (' + Math.round(g.x) + ',' + Math.round(g.y) + ') -> (' + Math.round(nx) + ',' + Math.round(ny) +
                  ') visibleGameX=[' + Math.round(v.visX0) + ',' + Math.round(v.visX1) + '] visibleGameY=[' + Math.round(v.visY0) + ',' + Math.round(v.visY1) + ']');
              }
            }
          }

          function stop() {
            stopped = true;
            evaluating = false;
            stopEval = null;
            try { clearInterval(pollTimer); } catch (e) {}
          }
          stopEval = stop;
          var pollTimer = null;
          send(snapshot('choice standard state'));
          pollTimer = setInterval(function () {
            if (stopped) return;
            try {
              var t = Date.now() - startMs;
              // Choice answered while watching: the window is
              // closed/inactive — stop, never reopen it.
              var stillOpen = false;
              try { stillOpen = !!win.visible && !!win.active; } catch (e) {}
              if (!stillOpen && t > 200) { stop(); return; }
              // Drill appeared after start (flag flipped / layer
              // built late — e.g. the group was still building
              // when the choice opened): stop the standard watch
              // and evaluate Drill instead. If this watch already
              // clamped the window, the drill-ok path returns it
              // to Drill's own hiding spot (y = boxHeight*2) so
              // no doubled UI is left behind. Only checked in
              // the first 500 ms: a Drill group is built within
              // a frame or two of the flag flipping true, which
              // happens before a choice opens — later than that
              // it is a standard choice, full stop.
              if (t < 500) {
                var dg = drillGroup();
                var df = drillFlag();
                if (df.value === true || (dg && dg.layer) || buttonCount(dg) > 0) {
                  var wasClamped = clamped;
                  stop();
                  evaluating = true;
                  evaluateDrill(win, gw, gh, texts, wasClamped ? function () {
                    try {
                      var by = 2016;
                      try { if (window.Graphics && Graphics.boxHeight) by = Graphics.boxHeight * 2; } catch (e2) {}
                      win.y = by;
                      send('choice drill ok: standard window returned off-screen (y=' + Math.round(by) + ') after standard watch had clamped it');
                    } catch (e) {}
                  } : null);
                  return;
                }
              }
              if (t >= 3000) {
                send(snapshot('choice standard final'));
                stop();
                return;
              }
              rescue();
              if (t === 500 || (t >= 500 && t < 650) || (t >= 1900 && t < 2100)) send(snapshot('choice standard state'));
            } catch (e) { stop(); }
          }, 100);
        }

        function fallbackToStandardWindow(win, reason, gw, gh, texts) {
          // 1. Hide the Drill group for this choice.
          try {
            var g = drillGroup();
            if (g && g.btn) {
              g.btn.visible = false;
              if (g.layer) {
                try { g.layer.drill_COSB_destroy(); } catch (e) {}
                try { if ('_drill_layer_sprite' in g.btn) g.btn._drill_layer_sprite = null; } catch (e) {}
                try { if ('_drill_layerSprite' in g.btn) g.btn._drill_layerSprite = null; } catch (e) {}
              }
            }
          } catch (e) {}
          // 2. Flip Drill off so the standard window's visibility
          //    check (drill_DCBo_isVisible) passes, then refresh it
          //    visible. The window was already started and is
          //    active - that is why blind taps worked - so it only
          //    needs to be shown, not re-created. Flips the flag
          //    name the game actually uses (build 34: v1.2 DCB).
          var wasEnabled = true;
          var flagName = null;
          try {
            var f = drillFlag();
            if (f.name) {
              flagName = f.name; wasEnabled = !!$gameSystem[f.name]; $gameSystem[f.name] = false;
            } else if (window.$gameSystem) {
              flagName = '_drill_DCB_enable'; $gameSystem[flagName] = false;
            }
          } catch (e) {}
          fallbackArmed = wasEnabled;
          fallbackFlagName = flagName;
          try {
            if (win.drill_DCBo_refreshVisible) win.drill_DCBo_refreshVisible();
            else win.refresh();
          } catch (e) { try { win.refresh(); } catch (e2) {} }
          try { win.visible = true; win.open(); win.activate(); } catch (e) {}
          send('choice fallback: standard text window shown (' + reason + ') win[' + winState(win) + '] (Drill group hidden, drillEnabled restored on close)');
          // 3. The window sits where Drill left it (y =
          //    boxHeight*2, off-screen) — hand it to the standard
          //    watch so it gets clamped into view like any
          //    standard choice, instead of showing nothing.
          //    The watch's Drill re-check sees the flag off and
          //    the layer destroyed, so it stays a standard watch.
          try { watchStandard(win, { value: false }, texts || [], gw || 0, gh || 0); }
          catch (e) { evaluating = false; }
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
