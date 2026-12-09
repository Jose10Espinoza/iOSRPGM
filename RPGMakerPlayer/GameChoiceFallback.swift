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
/// Build 37 — the fade is frame-driven and slow, and the
/// "rendering" bar was too low (read from Jose's
/// 2026-12-08T06:10:09Z log, iOSRPGM-debug-5d1c0985.log, + Drill's
/// own source, DrillUp/drill_plugins — not guessed):
/// - The volume choice decided "drill ok" 530 ms after open with
///   button [0] at opacity 6/255 and the rest at 0 — opacity 6 is
///   invisible to the eye, yet it counted as "rendering", so the
///   standard window stayed hidden (y=2016) and Jose saw nothing.
///   The Yes/No choice did the same (1/2, op=6/0) and Jose waited
///   ~11 s before answering; the Asuna questions repeat it.
/// - The fade code (Drill_CoreOfSelectableButton.js,
///   drill_sprite_updateButtonStartMove): each frame while the
///   window is open-and-active, foldTime += 1; the button's
///   opacity is recomputed as selected_opacity_default *
///   clamp(foldTime - delay, 0, slideTime) / slideTime. The game's
///   style (DCB style 1 -> COSB style 12, "对话选项-简单按钮"):
///   slideTime = 20 frames, per-button stagger 5 frames
///   (button i's delay = i*5), unselected target = 120
///   (selected_opacity_default), selected button ramps 120 -> 255
///   over 20 frames. So a button reaches full opacity after 20
///   frames (button 0) to 40 frames (button 4) — and the log's
///   op=6 at 530 ms / op=114 at 2.15 s is consistent with the game
///   running at roughly 12-15 fps on the phone, i.e. a full fade
///   takes ~1.5-3.5 s of wall clock, LONGER than the shim's 2 s
///   deadline. Deciding "ok" on the first frame with opacity > 0
///   is deciding on a button that has barely started fading.
/// - The fix, therefore: a button counts as rendering only when
///   its opacity is actually visible — >= 60, half the style's
///   120 unselected target (NOT 128: unselected buttons max out
///   at 120, so 128 could never be reached by them; only the
///   selected button reaches 255) — AND the layer and button-group
///   opacities are also >= 60. Drill counts as OK only when EVERY
///   button is visibly rendering (all options must be seen, not
///   just one). No early decision: wait until all-visible OR the
///   ~2 s deadline; at the deadline, SHOW the standard window
///   (build 33 behaviour — invisible choices are a functional
///   break, double UI is cosmetic, so visibility wins) and KEEP
///   watching Drill until ~6 s; if Drill later becomes fully
///   visible, hide the standard window again and restore Drill.
///   Opacity is logged over time per choice (0 / 500 ms / 1 s /
///   2 s / 3 s) so the next log proves whether the fade completes
///   or stalls. The fallback now HIDES the group instead of
///   destroying it — Drill's own rebuild
///   (drill_sprite_rebuild) destroys the old layer before
///   building a fresh one per choice, so hiding is safe and lets
///   the hidden buttons keep fading for the late switch.
///
/// Build 53 — two failure modes, both from Jose's 2026-12-08 logs:
/// - Mode A (log e452fde4, Yes/No, drillEnabled=false): the
///   standard window opened on its own (openness 0 -> 255 by
///   514 ms) but opacity stayed 0 for the full 3 s — the build
///   34/37 rescue only restores opacity when openness < 255,
///   which never happened here, so nothing ever fired. Fix: a
///   third rescue (c) asserts opacity AND contentsOpacity to 255
///   on every poll while the window is open, and the snapshot now
///   logs contentsOpacity (it was missing). A one-time fetch of
///   Drill_DialogChoiceButton.js scans for the lines that assign
///   opacity/contentsOpacity to 0, so the next build can name the
///   culprit instead of fighting it every poll.
/// - Mode B (log iOSRPGM-debug_1.log, session 00:20:54-00:21:41Z,
///   four choices, all drillEnabled=true): the buttons report
///   drawn but Jose sees only the question text and a black
///   screen. Fix: a pixel check ~1 s after open — per-button
///   worldVisible/worldAlpha, texture validity, the ancestor
///   chain, scene z-order, a CPU bitmap-canvas sample, GL state,
///   and a readPixels sample at the first button's center vs
///   outside the buttons (run via a one-shot Graphics.render
///   wrap, same task as a render). If it proves nothing is
///   drawn, the standard window takes over and pixelFailed
///   blocks any late switch on the lying sprite properties.
/// - Stale group: the tank at open holds the PREVIOUS choice's
///   buttons (Drill rebuilds a frame or two after start), so
///   buttons=5 for 4 options and buttons=4 for 2 options in the
///   Mode B log. "Ok" now requires button count == option count;
///   a mismatch logs "stale" and waits for the rebuild (the
///   deadline fallback covers a rebuild that never comes).
/// - onChoiceEnd now logs when it stops an in-flight watch: the
///   last Mode B choice logged one fade line and never "ok"
///   because the watcher died here when the choice closed, and
///   the log showed nothing.
///
/// Build 59 — the pixel check never ran, and its evidence never
/// survived (read from Jose's 2026-12-08 build 58 log,
/// iOSRPGM-debug-746fb2cc.log + iOSRPGM-errors-42e3c379.log):
/// - The build 58 session has NO 'choice' lines at all, and no
///   'choice pixels' line in any log so far — yet the buttons
///   still do not draw. Two causes, both in this file's contract
///   with the native logger, not in the buttons:
///   (a) The 150-message JS cap (RPGConsoleHandler) was hit at
///   07:27:06 — "js log cap reached (150) — further JS messages
///   dropped" — and the choice opened after it, so every choice
///   line was dropped before reaching the log. The pixel result
///   now also rides the errors ring (native: kind 'choice'
///   lines starting 'choice pixels:' are written to
///   iOSRPGM-errors.log before the cap), so the verdict cannot
///   be dropped or evicted. Each pixel line names the choice
///   (option count + first option text) so the ring holds one
///   verdict per choice and the native dedupe cannot collapse
///   two choices into one.
///   (b) An ok-before-pixel race: evaluate() could declare
///   "drill ok" at ~500 ms on the lying sprite properties,
///   before the pixel check's 1 s trigger — and finish()
///   stopped the evaluation, so the pixel check never ran at
///   all. The ok decision is now gated on the pixel verdict
///   having landed (pixelChecked && !pixelPending); a pending
///   verdict falls through to the deadline/give-up checks, so
///   a frozen render still hits the 2 s fallback. When the
///   verdict is NOTHING DRAWN the fallback in pixelCheck fires
///   and pixelFailed blocks any later ok; when it is drawn, ok
///   proceeds.
/// - The fallback re-assert was 30 frames (~0.5 s at 60 fps,
///   ~2-3 s at this phone's ~12-15 fps) — a choice Jose sits on
///   for 11 s outlived it. It now runs for the whole choice
///   (until fallbackArmed clears on close, 1800-frame runaway
///   guard) and also re-asserts opacity/contentsOpacity to 255,
///   because the standard watch (and its per-frame opacity
///   assert) stops after 3 s while a per-frame opacity hook
///   would keep zeroing it.
///
/// Build 60 — the watcher itself never fired (read from Jose's
/// 2026-12-08 build 59 log, iOSRPGM-debug-7e7c8757.log +
/// iOSRPGM-errors-41c35940.log, and a game-file study of the
/// two invisible choices):
/// - The two invisible choices are standard ShowChoices (event
///   code 102) rendered by the Drill button group, style 1, in
///   CommonEvents 199 and 194 — identical in mechanism to the
///   choices that DID log before (same plugin, same style,
///   same scene). The game data does not distinguish invisible
///   from logged choices: not a game bug, not a plugin-order
///   problem. The buttons are correctly configured and the
///   choice is live (blind taps advance the game) — yet
///   nothing draws. A rendering failure, not a logic failure.
/// - Why there is NO evidence: the debug log hit the
///   150-message JS cap ("js log cap reached (150) — further
///   JS messages dropped") BEFORE either choice opened, so
///   every JS diagnostic after that was dropped. And the
///   errors ring has NO 'choice pixels:' line even though
///   build 59's bypass is correct (written before the cap,
///   dedupe cannot drop a first occurrence) — so the pixel
///   check NEVER RAN, i.e. the watcher never detected the
///   choice opening. The watcher detects a choice ONLY by
///   wrapping Window_ChoiceList.prototype.start, so a missed
///   install, a replaced wrapper, or a timing gap silences
///   all evidence and the fallback with it. That is the
///   single point of failure this build removes:
///   (a) A ~100 ms poll watches for the choice window
///   becoming open/active directly (current scene's message
///   window _choiceWindow, window-layer scan as fallback)
///   and triggers onChoiceStart on the closed→open
///   transition. The start() wrapper stays as the fast path;
///   onChoiceStart is idempotent per choice (the `evaluating`
///   guard), so a poll trigger after the wrapper's is a
///   no-op. The poll ONLY starts evaluations, never ends
///   them — it deliberately does not call onChoiceEnd on the
///   open→closed edge, because a per-frame hook that
///   deactivates the window mid-choice would read as
///   "closed" and kill the in-flight evaluation and
///   fallback. Ending is left to the close wrapper,
///   Game_Message.clear, and evaluate()'s own still-open
///   check, which finish when the window closes. A trigger
///   requires real options, and the poll does not latch
///   while the list is still empty, so a late list cannot
///   be missed. The per-choice identity is
///   $gameMessage._choices (setChoices assigns it once per
///   choice, clear() assigns a fresh [] when the choice
///   ends, refresh() never touches it — verified in the
///   game's rpg_objects.js), NOT the window _list: the
///   fallback's own win.refresh() rebuilds _list, so _list
///   identity re-triggers onChoiceStart for the SAME
///   still-open choice once its evaluation finishes
///   (give-up) and undoes the fallback via its restore
///   block. The handled key is forgotten only when
///   _choices goes empty (the choice is really over), so a
///   mid-choice flicker — which leaves _choices intact —
///   cannot re-trigger, while a re-run of the same event
///   (same _choices array) still counts as a new choice.
///   (b) The shim install line now rides the errors ring
///   (native: kind 'choice' lines starting 'choice
///   install:' are written before the cap, and do not count
///   as errors), so a future log proves whether the watcher
///   was installed even when the debug log is capped.
/// - The fallback itself is already driven from the JS pixel
///   verdict (pixelCheck calls fallbackToStandardWindow
///   directly, no native round-trip); it never ran only
///   because the watcher never started the evaluation. Once
///   the watcher fires, the pixel check decides and the
///   fallback must actually run on NOTHING DRAWN.
///
/// Build 62 — the cause is SOLVED (Claude's answer, 2026-12-09,
/// verified against the game's own files): it is OCCLUSION, not
/// a draw failure and not memory. The Drill button group for
/// style 1 sits on the Spriteset picture layer
/// (`_drill_mapPicArea`, created in `createPictures`), which is
/// UNDER `_fadeSprite` (added last in `createScreenSprites`,
/// opacity = 255 - brightness). Both failing choices run right
/// after a Fadeout Screen (CE 186 [0] and CE 194 [0], both
/// calling CE 199) with NO Fadein before them, so brightness is
/// 0 and the fade sprite is fully black over the buttons; the
/// message window is Scene-level, so the question text shows
/// over black and input works. The Map002 working choices have
/// no Fadeout on their path. The fix itself is NOT in this file
/// — it is the in-memory plugins.js layer repair
/// (PluginLayerRepair, build 62): styles 1, 3, 4 move from
/// 图片层 to 最顶层 (`Scene_Map._drill_SenceTopArea`, above the
/// Spriteset). This file only gains the one-run discriminator
/// ('choice fade:' in onChoiceStart: brightness, fade opacity,
/// picture-area and fade display-list indices, riding the
/// errors ring) that proves the mechanism on device. The
/// `__iosrpgm_choiceWrapped` guard was verified sound in build
/// 62: install() is only called after the boot gate proves
/// Window_ChoiceList exists with a start function, and the
/// flag assignment sits inside a try/catch that reads the
/// prototype first — an undefined Window_ChoiceList throws
/// BEFORE the assignment, so the flag can never be set while
/// the class is missing. No fix was needed; the missing
/// 'choice install:' line in the latest logs means the
/// installed build was older than 60 (build 61's Settings
/// build number settles which on device).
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
        // Build 53: the wrapper ALSO re-asserts the opacity of
        // the window the standard watcher is currently watching
        // (standardWatchWin, set by watchStandard). Mode A proved
        // a hook zeroes opacity every frame (or once — the log
        // cannot tell); a 100 ms poll alone would only win some
        // frames against a per-frame hook, so the per-frame assert
        // here is what actually holds the window visible. It
        // writes only when opacity/contentsOpacity is below 255,
        // so it never fights the open/close animation (those move
        // openness, not opacity).
        try {
          if (Window_ChoiceList.prototype && typeof Window_ChoiceList.prototype.update === 'function' &&
              !Window_ChoiceList.prototype.__iosrpgm_updateCounted) {
            Window_ChoiceList.prototype.__iosrpgm_updateCounted = true;
            var origUpdate = Window_ChoiceList.prototype.update;
            Window_ChoiceList.prototype.update = function () {
              try { this.__iosrpgm_updateCount = (this.__iosrpgm_updateCount || 0) + 1; } catch (e) {}
              var r = origUpdate.apply(this, arguments);
              try {
                if (standardWatchWin && this === standardWatchWin) {
                  if ((typeof this.opacity === 'number' && this.opacity < 255) ||
                      (typeof this.contentsOpacity === 'number' && this.contentsOpacity < 255)) {
                    restoreStandardOpacity(this, 'per-frame');
                  }
                }
              } catch (e) {}
              return r;
            };
          }
        } catch (e) {}
        var evaluating = false;
        // Poll shared state (build 60): whether the poll has
        // seen the choice window open, and the _list of the
        // choice currently being evaluated (recorded by
        // onChoiceStart, whichever path started it). Declared
        // here, next to `evaluating`, so both the wrapper path
        // and the poll read the same state.
        var pollWasOpen = false;
        // Per-choice identity (build 60): the _list identity
        // does NOT work — the fallback's own win.refresh()
        // rebuilds _list (a NEW array), so after the first
        // evaluation finishes (give-up) the poll sees a "new"
        // list for the SAME still-open choice, re-triggers
        // onChoiceStart, and its restore block undoes the
        // fallback. $gameMessage._choices is the game's own
        // choice list and is the stable key: setChoices assigns
        // it once per choice, clear() assigns a fresh [] when
        // the choice ends, and refresh() never touches it
        // (verified in the game's rpg_objects.js). A mid-choice
        // flicker leaves _choices intact, so it does not reset
        // the key; only an empty _choices (the choice is really
        // over) does, which also lets a re-run of the same
        // event — same _choices array — count as a new choice.
        // Falls back to the window _list when the game message
        // object is not reachable.
        var pollHandledChoices = null;
        function pollChoiceKey(cw) {
          try {
            if (window.$gameMessage && $gameMessage._choices) return $gameMessage._choices;
          } catch (e) {}
          try { return cw ? (cw._list || null) : null; } catch (e) { return null; }
        }
        // The window the standard watcher is currently watching
        // (build 53): the update wrapper re-asserts its opacity
        // every frame. Set by watchStandard, cleared by its
        // stopWatch; null when no standard watch is running.
        var standardWatchWin = null;
        // First-restoration log flag (build 53): the per-frame
        // assert and the poll rescue share one log line + one
        // source scan, so the log shows the first restore once,
        // whichever path fired first.
        var opacityRestoreLogged = false;
        function restoreStandardOpacity(win, where) {
          var wasOp = win.opacity, wasCo = win.contentsOpacity;
          try { if (typeof win.opacity === 'number' && win.opacity < 255) win.opacity = 255; } catch (e) {}
          try { if (typeof win.contentsOpacity === 'number' && win.contentsOpacity < 255) win.contentsOpacity = 255; } catch (e) {}
          if (!opacityRestoreLogged) {
            opacityRestoreLogged = true;
            send('choice standard opacity restored (' + where + '): opacity was ' + wasOp + ' contentsOpacity was ' + wasCo + ' -> 255');
            try { findOpacityZeroing(); } catch (e) {}
          }
        }
        // Stops the in-flight evaluation (set while a choice is
        // being watched); called when the choice closes so a
        // fallback can never reopen a window already answered.
        var stopEval = null;
        // Stop for the standard-window watch started by a Drill
        // fallback (subordinate to the Drill evaluation — the
        // Drill finish() calls it). Null when no such watch runs.
        var stopStandardWatch = null;
        // Build 37 — the visibility bar, grounded in Drill's own
        // source (see the header): the game's COSB style 12 fades
        // unselected buttons to 120 over 20 frames with a 5-frame
        // per-button stagger, and the selected button to 255.
        // 60 is half the unselected target: a button at 60 is
        // unmistakably visible, a button at 6 (the old bar, any
        // opacity > 0) is not. 128 would be wrong for this game —
        // unselected buttons max out at 120 and could never reach
        // it. The same bar applies to the layer and button-group
        // opacities (they sit at 255 — no ramp in COSB — but the
        // check is the safety net if Drill ever fades them).
        var VIS_OP = 60;
        // Phase-1 deadline: show the standard window if Drill is
        // not fully visible by now. Phase-2 bound: stop watching
        // for a late Drill appearance after this long.
        var DRILL_DEADLINE_MS = 2000;
        var DRILL_GIVEUP_MS = 6000;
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

        // One-time scan for the code that zeroes the standard
        // window's opacity (Mode A): fetch Drill_DialogChoiceButton.js
        // from the running game and report the lines that assign
        // opacity/contentsOpacity to 0, so the next build can name
        // the culprit instead of fighting it every poll. Runs once
        // per session; a failed fetch logs and never retries.
        var opacityScanDone = false;
        function findOpacityZeroing() {
          if (opacityScanDone) return;
          opacityScanDone = true;
          try {
            if (typeof fetch !== 'function') { send('choice drill hide scan: no fetch'); return; }
            fetch('js/plugins/Drill_DialogChoiceButton.js').then(function (r) {
              if (!r.ok) throw new Error('HTTP ' + r.status);
              return r.text();
            }).then(function (text) {
              var lines = text.split('\\n');
              var hits = [];
              for (var i = 0; i < lines.length; i++) {
                var L = lines[i];
                if (/opacity\\s*=\\s*0/.test(L) || /contentsOpacity\\s*=\\s*0/.test(L)) {
                  hits.push((i + 1) + ': ' + L.trim().slice(0, 120));
                  if (hits.length >= 5) break;
                }
              }
              send('choice drill hide scan: Drill_DialogChoiceButton.js opacity=0 assignments: ' + (hits.length ? hits.join(' || ') : 'none found'));
            }).catch(function (e) {
              send('choice drill hide scan: fetch failed (' + e + ')');
            });
          } catch (e) {}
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
        // buttons that are actually VISIBLE on screen (build 37:
        // opacity >= VIS_OP, not merely > 0 — the old bar decided
        // "drill ok" on a button at opacity 6, invisible to the
        // eye, 530 ms after open); allVisible is true only when
        // EVERY button is visibly rendering, so a choice with one
        // faded-in option and four invisible ones still falls
        // back. allResolved is true once every bitmap has loaded
        // or errored (no more waiting will change the picture);
        // allErrored is true when every bitmap failed - no ramp-in
        // can save those. layerOp/btnOp are the layer and
        // button-group opacities (255 when Drill does not fade
        // them); a button only counts when they are visible too.
        function describeGroup(g, gw, gh) {
          var out = { total: 0, rendering: 0, allResolved: true, allErrored: false, allOutOfBounds: false,
                      allVisible: false, layerOp: 255, btnOp: 255, ops: '', detail: '' };
          if (!g || !g.layer) {
            out.detail = 'no Drill layer sprite (group not built yet)';
            out.allResolved = false;
            return out;
          }
          try { if (typeof g.layer.opacity === 'number') out.layerOp = g.layer.opacity; } catch (e) {}
          try { if (g.btn && typeof g.btn.opacity === 'number') out.btnOp = g.btn.opacity; } catch (e) {}
          var layerVisible = out.layerOp >= VIS_OP && out.btnOp >= VIS_OP;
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
          var opsArr = [];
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
            var op = (typeof s.opacity === 'number') ? s.opacity : 0;
            opsArr.push(Math.round(op));
            var rendering = !!s.visible && op >= VIS_OP && st.ready && inBounds && layerVisible;
            if (rendering) out.rendering++;
            if (!st.ready && !st.errored) out.allResolved = false;
            parts.push('[' + i + '] (' + Math.round(ax) + ',' + Math.round(ay) + ') ' + st.w + 'x' + st.h +
              ' vis=' + !!s.visible + ' op=' + (s.opacity || 0) + ' ready=' + st.ready + ' err=' + st.errored +
              ' inBounds=' + inBounds + ' ' + st.url);
          }
          out.allErrored = out.total > 0 && errCount === out.total;
          out.allOutOfBounds = out.total > 0 && outCount === out.total;
          out.allVisible = out.total > 0 && out.rendering === out.total;
          out.ops = opsArr.join(',');
          out.detail = 'group at (' + cx + ',' + cy + ') layerVis=' + !!g.layer.visible +
            ' btnVis=' + !!g.btn.visible + ' layerOp=' + Math.round(out.layerOp) + ' btnOp=' + Math.round(out.btnOp) +
            ' | ' + parts.join(' ; ');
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
          // Build 60: record the key of the choice being
          // evaluated, whichever path started it (wrapper or
          // poll). The poll compares against this, so it cannot
          // re-trigger onChoiceStart for the same still-open
          // choice once this evaluation finishes (give-up).
          try { pollHandledChoices = pollChoiceKey(win); } catch (e) {}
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
          // Build 62 — one-run discriminator for the fade-sprite
          // occlusion theory (Claude §3). At choice open, log the
          // screen brightness, the Spriteset fade sprite's
          // opacity, and the display-list indices of the Drill
          // picture area and the fade sprite, in one line to the
          // errors ring ('choice fade:' rides the ring, like
          // 'choice pixels:' and 'choice install:'). Prediction
          // for the failing choices (both run right after a
          // Fadeout Screen, brightness still 0): brightness=0,
          // fadeOpacity=255, picAreaIdx below fadeIdx. For the
          // Map002 choices (no Fadeout on that path): brightness
          // 255, fadeOpacity 0. -1 means the value was not
          // reachable (no $gameScreen / no spriteset / sprite
          // not a child). The line proves the pre-fix screen
          // state on device even though this build also applies
          // the layer fix.
          try {
            var br = -1, fo = -1, pa = -1, fa = -1;
            try { if (window.$gameScreen && typeof $gameScreen.brightness === 'function') br = $gameScreen.brightness(); } catch (e) {}
            try {
              var sc62 = window.SceneManager && SceneManager._scene;
              var ss62 = sc62 && sc62._spriteset;
              if (ss62) {
                try { if (ss62._fadeSprite && typeof ss62._fadeSprite.opacity === 'number') fo = ss62._fadeSprite.opacity; } catch (e) {}
                try { if (ss62.children && ss62._drill_mapPicArea) pa = ss62.children.indexOf(ss62._drill_mapPicArea); } catch (e) {}
                try { if (ss62.children && ss62._fadeSprite) fa = ss62.children.indexOf(ss62._fadeSprite); } catch (e) {}
              }
            } catch (e) {}
            send('choice fade: brightness=' + br + ' fadeOpacity=' + fo + ' picAreaIdx=' + pa + ' fadeIdx=' + fa);
          } catch (e) {}
          // Stale tank at open (build 53): the group at start holds
          // the PREVIOUS choice's buttons — Drill rebuilds a frame
          // or two after start — so a count mismatch here is
          // expected, not a bug; the stale guard in evaluateDrill
          // refuses to declare ok until the rebuild lands.
          try {
            var bc0 = buttonCount(g0);
            if (bc0 > 0 && bc0 !== texts.length) {
              send('choice drill stale at open: ' + bc0 + ' buttons for ' + texts.length + ' options (previous choice\'s group — rebuild pending)');
            }
          } catch (e) {}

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
            try { stopEval = watchStandard(win, flag, texts, gw, gh, false, function () { evaluating = false; }); }
            catch (e) { evaluating = false; }
          }
          return;
        }

        // ---- Drill evaluation (build 32, fixed in build 34, reworked in build 37) ----
        // Runs when Drill is the renderer for this choice. Two phases:
        // Phase 1 (until the ~2 s deadline): wait for EVERY button to
        // become visibly rendering (opacity >= VIS_OP + layer visible).
        // All-visible -> log 'choice drill ok' and touch nothing.
        // Phase 2 (deadline -> ~6 s): the standard window was shown at
        // the deadline — invisible choices are a functional break,
        // double UI is cosmetic, so visibility wins — and the shim
        // KEEPS watching Drill; if it becomes fully visible, restore
        // it (un-hide the group, flag back on, standard window back
        // off-screen) and stop. All bitmaps errored decides at once
        // in either phase (no ramp-in can save those). Nothing else
        // decides early: the fade is frame-driven and slow on this
        // phone (~12-15 fps, 20-frame slide + 5-frame stagger, so a
        // full fade takes ~1.5-3.5 s), so a resolved-but-still-fading
        // group is healthy, not broken. Opacity is logged over time
        // (0 / 500 ms / 1 s / 2 s / 3 s) so the next log proves
        // whether the fade completes or stalls.
        // `restoreStandard`, when given, undoes a standard-watch
        // clamp that already happened before Drill was detected
        // (late-appearing group) — it returns the window to
        // Drill's own hiding spot, y = boxHeight*2.
        function evaluateDrill(win, gw, gh, texts, restoreStandard) {
          var frame = 0;
          var drillDone = false;
          var clamped = false;
          var phase = 1;
          var startMs = Date.now();
          var deadlineMs = startMs + DRILL_DEADLINE_MS;
          var giveUpMs = startMs + DRILL_GIVEUP_MS;
          var deadlineTimer = null;
          var fadeMarks = [0, 500, 1000, 2000, 3000];
          var nextFadeMark = 0;
          var pixelChecked = false;
          var pixelFailed = false;
          var pixelPending = false;
          var staleLogged = false;

          function stopDrillTimers() {
            drillDone = true;
            try { if (deadlineTimer) { clearInterval(deadlineTimer); deadlineTimer = null; } } catch (e) {}
          }
          // Full cleanup: Drill timers + the subordinate standard
          // watch (if a fallback started one) + the evaluating
          // flag. This is the stopEval slot, so the choice-close
          // path stops everything.
          function finish() {
            stopDrillTimers();
            evaluating = false;
            try { if (stopStandardWatch) { var s = stopStandardWatch; stopStandardWatch = null; s(); } } catch (e) {}
            if (stopEval === finish) stopEval = null;
          }
          stopEval = finish;

          function logFade(report) {
            try {
              send('choice drill fade: t=' + (Date.now() - startMs) + 'ms phase=' + phase +
                ' layerOp=' + Math.round(report.layerOp) + ' btnOp=' + Math.round(report.btnOp) +
                ' ops=[' + report.ops + '] rendering=' + report.rendering + '/' + report.total);
            } catch (e) {}
          }

          function flagAndGroupSnapshot() {
            var flag2 = drillFlag();
            var g2 = drillGroup();
            return 'drillEnabled=' + flag2.value + ' group=' + (g2 ? (g2.layer ? 'built' : 'sprite-no-layer') : 'missing') +
              ' buttons=' + buttonCount(g2) + ' win[' + winState(win) + ']';
          }

          // Mode B pixel check (build 53): per-button render truth
          // (worldVisible/worldAlpha, texture validity), the
          // ancestor visibility/alpha chain, the scene z-order, a
          // CPU-side bitmap-canvas sample, GL state, and a
          // readPixels sample at the first button's center vs a
          // point outside the buttons. The readPixels runs via a
          // one-shot Graphics.render wrap so the read happens
          // synchronously right after a render, in the same task.
          // If it proves nothing is drawn, the standard window
          // takes over (visibility wins) and pixelFailed blocks
          // any later late-switch on the lying sprite properties.
          function pixelCheck(win, gw, gh, texts) {
            var g = drillGroup();
            if (!g || !g.layer) { send('choice pixels: no Drill layer at pixel check'); return; }
            var tank = g.layer._drill_button_spriteTank || [];
            if (!tank.length) { send('choice pixels: no buttons at pixel check'); return; }
            // Build 59: name the choice in every pixel line
            // (option count + first option text). The native
            // handler dedupes identical message prefixes, and
            // the errors ring must hold one verdict per choice —
            // without the identity, two choices with the same
            // rgba would collapse into one line. The tag sits at
            // the front so it is inside the dedupe prefix.
            var tag = texts.length + ' options, first="' + (texts[0] || '') + '"';
            var parts = [];
            for (var i = 0; i < tank.length; i++) {
              var s = tank[i]; if (!s) continue;
              var wv = '?', wa = '?';
              try { wv = !!s.worldVisible; } catch (e) {}
              try { wa = (typeof s.worldAlpha === 'number') ? Math.round(s.worldAlpha * 100) / 100 : '?'; } catch (e) {}
              var tv = '?', tl = '?', tw = 0, th = 0;
              try {
                var bt = s.texture && s.texture.baseTexture;
                if (bt) { tv = !!bt.valid; tl = !!bt.hasLoaded; tw = bt.width || 0; th = bt.height || 0; }
              } catch (e) {}
              parts.push('[' + i + '] worldVis=' + wv + ' worldAlpha=' + wa + ' texValid=' + tv + ' texLoaded=' + tl + ' tex=' + tw + 'x' + th + ' vis=' + !!s.visible + ' op=' + (s.opacity || 0));
            }
            // Ancestor chain of button 0 (visibility/alpha at every level).
            var chain = [];
            try {
              var p = tank[0].parent, depth = 0;
              while (p && depth < 8) {
                var nm = '?';
                try { nm = p.constructor ? p.constructor.name : 'obj'; } catch (e) {}
                var pa = '?';
                try { pa = (typeof p.alpha === 'number') ? p.alpha : '?'; } catch (e) {}
                chain.push(nm + '(vis=' + !!p.visible + ',alpha=' + pa + ')');
                p = p.parent; depth++;
              }
            } catch (e) {}
            // Scene z-order: the button layer's top ancestor vs the
            // window layer (higher index = drawn on top).
            var zinfo = '';
            try {
              var scene = SceneManager._scene;
              if (scene && scene.children) {
                var names = [];
                for (var ci = 0; ci < scene.children.length; ci++) {
                  var ch = scene.children[ci];
                  var cn = '?';
                  try { cn = ch.constructor ? ch.constructor.name : 'obj'; } catch (e) {}
                  names.push(ci + ':' + cn);
                }
                zinfo = ' sceneChildren=[' + names.join(',') + ']';
              }
            } catch (e) {}
            // CPU-side bitmap canvas sample: does button 0's bitmap
            // hold pixels at all? Center + 4 corners + top-middle
            // alpha; 0 everywhere = the image/text never drew into
            // the bitmap — a different failure from a texture that
            // drew but never uploaded.
            var canvasSample = '';
            try {
              var bmp = tank[0].bitmap;
              if (bmp && bmp._canvas && bmp._canvas.getContext) {
                var ctx2d = bmp._canvas.getContext('2d');
                var W = bmp._canvas.width || 0, H = bmp._canvas.height || 0;
                if (ctx2d && W > 0 && H > 0) {
                  var pts = [[Math.floor(W / 2), Math.floor(H / 2)], [4, 4], [W - 5, 4], [4, H - 5], [W - 5, H - 5], [Math.floor(W / 2), 4]];
                  var alphas = [];
                  for (var pi = 0; pi < pts.length; pi++) {
                    var d = ctx2d.getImageData(pts[pi][0], pts[pi][1], 1, 1).data;
                    alphas.push(d[3]);
                  }
                  canvasSample = ' bmpCanvas=' + W + 'x' + H + ' alpha@[center,4corners,topmid]=[' + alphas.join(',') + ']';
                } else {
                  canvasSample = ' bmpCanvas unavailable (no 2d context or 0 size)';
                }
              } else {
                canvasSample = ' bmpCanvas unavailable (no _canvas)';
              }
            } catch (e) { canvasSample = ' bmpCanvas sample failed (' + e + ')'; }
            // GL state.
            var glInfo = '';
            var gl = null;
            try { gl = Graphics._renderer && Graphics._renderer.gl; } catch (e) {}
            if (gl) {
              try { glInfo = ' ctxLost=' + gl.isContextLost() + ' err=' + gl.getError(); } catch (e) { glInfo = ' gl query failed (' + e + ')'; }
            } else {
              glInfo = ' no WebGL context';
            }
            send('choice pixels: [' + tag + '] ' + parts.join(' ; ') + ' | ancestors[0]=' + (chain.length ? chain.join(' < ') : 'none') + zinfo + canvasSample + glInfo);
            // readPixels: button 0's center vs a point outside the
            // buttons (top-center, y=100). Button 0 is the most
            // faded-in (smallest stagger), so at ~1 s its opacity
            // is high enough to read. Equality (within 3/255) means
            // nothing is drawn at the button. Runs on the next
            // Graphics.render so the read is in the same task as a
            // render; if no render happens in 1 s the wrap is
            // removed without a sample. pixelPending blocks the ok
            // decision until the sample lands (see evaluate).
            if (!gl) return;
            try {
              var ctx = g.layer._layer_context || g.layer._drill_contextLayer || null;
              var cx = ctx ? ctx.x : 0, cy = ctx ? ctx.y : 0;
              try { cx += (g.layer.x || 0) + (g.btn.x || 0); cy += (g.layer.y || 0) + (g.btn.y || 0); } catch (e) {}
              var bw = 0, bh = 0;
              try { var bs = bitmapState(tank[0].bitmap); bw = bs.w; bh = bs.h; } catch (e) {}
              var ccx = cx + (tank[0].x || 0) + bw / 2;
              var ccy = cy + (tank[0].y || 0) + bh / 2;
              var origRender = Graphics.render;
              var sampled = false;
              var restore = function () { try { Graphics.render = origRender; } catch (e2) {} };
              var safety = null;
              try {
                safety = setTimeout(function () {
                  if (!sampled) { sampled = true; pixelPending = false; restore(); send('choice pixels: [' + tag + '] no render observed within 1s — readPixels skipped'); }
                }, 1000);
              } catch (e2) {}
              pixelPending = true;
              Graphics.render = function () {
                var r = origRender.apply(this, arguments);
                if (!sampled) {
                  sampled = true;
                  pixelPending = false;
                  try { if (safety) clearTimeout(safety); } catch (e2) {}
                  try {
                    var stillOpen = false;
                    try { stillOpen = !!win.visible && !!win.active; } catch (e3) {}
                    if (!stillOpen) { restore(); return r; }
                    var cw = 0, ch = 0;
                    try { cw = Graphics._canvas.width; ch = Graphics._canvas.height; } catch (e3) {}
                    if (!cw || !ch) { restore(); return r; }
                    var px = new Uint8Array(16), ox = new Uint8Array(16);
                    var gx = Math.max(0, Math.min(cw - 4, Math.round(ccx - 2)));
                    var gy = Math.max(0, Math.min(ch - 4, Math.round(ch - ccy - 2)));
                    var ogx = Math.max(0, Math.min(cw - 4, 718));
                    var ogy = Math.max(0, Math.min(ch - 4, Math.round(ch - 100 - 2)));
                    gl.readPixels(gx, gy, 4, 4, gl.RGBA, gl.UNSIGNED_BYTE, px);
                    gl.readPixels(ogx, ogy, 4, 4, gl.RGBA, gl.UNSIGNED_BYTE, ox);
                    var same = true;
                    for (var k = 0; k < 16; k++) { if (Math.abs(px[k] - ox[k]) > 3) { same = false; break; } }
                    send('choice pixels: [' + tag + '] readPixels buttonCenter rgba=[' + px[0] + ',' + px[1] + ',' + px[2] + ',' + px[3] + '] outside rgba=[' + ox[0] + ',' + ox[1] + ',' + ox[2] + ',' + ox[3] + '] ' + (same ? 'NOTHING DRAWN' : 'drawn'));
                    if (same) {
                      pixelFailed = true;
                      phase = 2;
                      send('choice pixels: buttons report rendering but draw nothing — falling back to standard window');
                      fallbackToStandardWindow(win, 'pixel check: nothing drawn', gw, gh, texts);
                    }
                  } catch (e3) { send('choice pixels: readPixels failed (' + e3 + ')'); }
                  restore();
                }
                return r;
              };
            } catch (e) { send('choice pixels: render wrap failed (' + e + ')'); }
          }

          function evaluate() {
            if (drillDone) return;
            // Answered while watching: stop silently — a fallback
            // now would reopen a closed window. The 200 ms grace
            // covers the open transient (the window starts closed).
            var stillOpen = false;
            try { stillOpen = !!win.visible && !!win.active; } catch (e) {}
            if (!stillOpen && (Date.now() - startMs) > 200) { finish(); return; }
            var g = drillGroup();
            var report = describeGroup(g, gw, gh);
            var now = Date.now();
            var el = now - startMs;
            if (nextFadeMark < fadeMarks.length && el >= fadeMarks[nextFadeMark]) {
              logFade(report);
              nextFadeMark++;
            }
            // Pixel check (build 53, Mode B): ~1 s after open,
            // prove whether the buttons actually DRAW. Sprite
            // properties can all look fine (visible, opacity,
            // bitmap ready) while nothing reaches the canvas — a
            // silent texture failure. Runs once per choice; if it
            // proves nothing drawn it falls back to the standard
            // window (same visibility-wins rule as the deadline).
            if (!pixelChecked && el >= 1000) {
              pixelChecked = true;
              try { pixelCheck(win, gw, gh, texts); } catch (e) {}
              if (drillDone) return;
            }
            // Stale-group guard (build 53): the tank at open holds
            // the PREVIOUS choice's buttons — Drill rebuilds a
            // frame or two after Window_ChoiceList.start — so
            // allVisible on a mismatched count would declare ok
            // on the wrong buttons. Only declare ok when the count
            // matches this choice's options; otherwise log once
            // and keep waiting for the rebuild (the deadline
            // fallback covers a rebuild that never comes).
            if (report.allVisible && report.total !== texts.length && !staleLogged) {
              staleLogged = true;
              send('choice drill stale: ' + report.total + ' buttons for ' + texts.length + ' options — not declaring ok, waiting for rebuild');
            }
            // Drill fully visible: EVERY button actually rendering.
            if (report.allVisible && report.total === texts.length) {
              // Pixel verdict outstanding (build 59): the sprite
              // properties can all look fine while nothing draws
              // (Mode B), and the 1 s pixel check is the ground
              // truth — so do NOT declare ok until it has run
              // and its verdict has landed. Before build 59 the
              // ok below could fire at ~500 ms, before the pixel
              // check's 1 s trigger, and finish() stopped the
              // evaluation — the pixel check never ran at all,
              // which is why no build 58 log has a 'choice
              // pixels' line even though the buttons "rendered".
              // A pending verdict does NOT block the deadline /
              // give-up below: this block falls through to them,
              // so a frozen render still hits the 2 s fallback
              // (and the 1 s readPixels safety timeout unblocks
              // the verdict anyway). When the verdict lands as
              // NOTHING DRAWN the fallback in pixelCheck has
              // already fired and pixelFailed blocks this ok;
              // when it lands as drawn, ok proceeds here.
              if (pixelChecked && !pixelPending) {
              if (phase === 2) {
                if (pixelFailed) {
                  // Pixels proved the buttons draw nothing; their
                  // sprite properties lie (they report rendering).
                  // Never late-switch on those properties — the
                  // standard window stays. Still bound by give-up.
                  if (now >= giveUpMs) {
                    finish();
                    send('choice drill: pixel check proved nothing drawn and Drill never drew within ' + DRILL_GIVEUP_MS + 'ms - standard window stays - ' + report.detail);
                  }
                  return;
                }
                // Late switch: Drill faded in after the standard
                // window was shown. Restore it — un-hide the group,
                // flag back on, standard window back off-screen.
                // finish() (below) stops the standard watch, so it
                // cannot clamp the window back into view.
                try {
                  var g2 = drillGroup();
                  if (g2 && g2.btn) g2.btn.visible = true;
                } catch (e) {}
                try {
                  var f2 = drillFlag();
                  if (f2.name && window.$gameSystem) $gameSystem[f2.name] = true;
                } catch (e) {}
                fallbackArmed = false; fallbackFlagName = null;
                try {
                  var by = 2016;
                  try { if (window.Graphics && Graphics.boxHeight) by = Graphics.boxHeight * 2; } catch (e2) {}
                  win.y = by;
                } catch (e) {}
                finish();
                send('choice drill late: Drill became fully visible at t=' + el + 'ms - standard window hidden again, Drill restored - ' + report.detail);
                return;
              }
              try { if (restoreStandard) restoreStandard(); } catch (e) {}
              finish();
              send('choice drill ok: ' + report.rendering + '/' + report.total + ' buttons rendering - standard window left as the game left it - ' + report.detail);
              return;
              }
              // Pixel verdict pending: no ok this tick. Fall
              // through to the allErrored / deadline / give-up
              // checks below.
            }
            // All bitmaps errored: no ramp-in can save these. In
            // phase 1 the standard window takes over (Drill eval
            // ends, standard watch runs on); in phase 2 the
            // standard window simply stays.
            if (report.allErrored) {
              if (phase === 1) {
                stopDrillTimers();
                send('choice drill not rendering after ' + frame + ' frames (all button images failed to load): ' + flagAndGroupSnapshot() + ' - ' + report.detail);
                fallbackToStandardWindow(win, 'all button images failed to load', gw, gh, texts);
              } else {
                finish();
                send('choice drill late: bitmaps errored, standard window stays - ' + report.detail);
              }
              return;
            }
            if (phase === 1) {
              // Every button is outside the game area but its image
              // is fine: pull the group back on screen once, through
              // the core's own setPosition (the frame update
              // re-applies data x/y, so writing the context layer
              // directly would be overwritten). Then re-evaluate
              // against the same deadline — the fade does not
              // restart, only the position changed.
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
                      return;
                    }
                  }
                } catch (e) {}
              }
              // Deadline: not fully visible yet. Show the standard
              // window (visibility wins over double UI) and keep
              // watching Drill in phase 2 — do NOT finish.
              if (now >= deadlineMs) {
                phase = 2;
                send('choice drill deadline: not fully visible after ' + DRILL_DEADLINE_MS + 'ms (' + report.rendering + '/' + report.total + ' rendering) - showing standard window, still watching Drill - ' + report.detail);
                fallbackToStandardWindow(win, 'not fully visible within 2s', gw, gh, texts);
                return;
              }
              return;
            }
            // Phase 2: keep watching until the give-up bound.
            if (now >= giveUpMs) {
              finish();
              send('choice drill: Drill never became fully visible within ' + DRILL_GIVEUP_MS + 'ms - standard window stays - ' + report.detail);
              return;
            }
          }

          function rafTick() {
            if (drillDone) return;
            frame++;
            evaluate();
            if (!drillDone) requestAnimationFrame(rafTick);
          }
          // Wall-clock enforcement: if requestAnimationFrame stalls
          // (throttled webview), the interval still drives the
          // deadline decisions. Both paths call the same
          // evaluate(); the drillDone flag makes them idempotent.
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
          var g = { x: 0, y: 0, w: 0, h: 0, opn: -1, opac: -1, backOpac: -1, contentsOpac: -1, skin: '', updates: 0 };
          try { g.x = win.x || 0; g.y = win.y || 0; } catch (e) {}
          try { g.w = win.width || 0; g.h = win.height || 0; } catch (e) {}
          try { g.opn = (typeof win.openness === 'number') ? win.openness : -1; } catch (e) {}
          try { g.opac = (typeof win.opacity === 'number') ? win.opacity : -1; } catch (e) {}
          try { g.backOpac = (typeof win.backOpacity === 'number') ? win.backOpacity : -1; } catch (e) {}
          try { g.contentsOpac = (typeof win.contentsOpacity === 'number') ? win.contentsOpacity : -1; } catch (e) {}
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

        // Returns its stop function: the CALLER owns the choice
        // lifetime (evaluating / stopEval) — this watch is a
        // subordinate that only stops its own timer and calls
        // onStop. `skipDrillRecheck` is true when the watch was
        // started by a Drill fallback (build 37): the Drill
        // evaluation is already watching for a late Drill
        // appearance in phase 2, and this watch must not fight it
        // by switching back to a fresh Drill evaluation.
        function watchStandard(win, flag, texts, gw, gh, skipDrillRecheck, onStop) {
          try { win.__iosrpgm_updateCount = 0; } catch (e) {}
          var startMs = Date.now();
          var stopped = false;
          var forcedOpen = false;
          var clamped = false;
          standardWatchWin = win;
          send('choice: standard window in use (Drill not enabled, flag=' + flag.value + ') - watching openness/geometry');

          function snapshot(tag) {
            var g = winGeom(win);
            var v = viewGeom(gw, gh);
            return tag + ': t=' + (Date.now() - startMs) + 'ms openness=' + g.opn + '/255 x=' + Math.round(g.x) + ' y=' + Math.round(g.y) +
              ' ' + Math.round(g.w) + 'x' + Math.round(g.h) + ' win[' + winState(win) + '] updates=' + g.updates +
              ' opacity=' + g.opac + ' backOpacity=' + g.backOpac + ' contentsOpacity=' + g.contentsOpac + ' skin=' + (g.skin || '(default)') +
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
                try { if (typeof win.contentsOpacity === 'number') win.contentsOpacity = 255; } catch (e2) {}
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
            // (c) Opacity zeroed but window fully open (Mode A,
            // 2026-12-08 log e452fde4): the standard Yes/No choice
            // had openness 0 -> 255 on its own by 514 ms, so (a)
            // never fired, yet opacity stayed 0 for the full 3 s
            // and Drill's buttons never appeared. Something zeroes
            // opacity (and/or contentsOpacity) — a Drill hide hook
            // that outlives the disabled flag. The per-frame
            // assert in the update wrapper is the primary defense
            // (it wins every frame against a per-frame hook); this
            // poll is the backstop for a hook that runs outside
            // update(). Both share restoreStandardOpacity: one log
            // line + one source scan, whichever fires first.
            if (g.opn >= 255) {
              var needOp = (typeof win.opacity === 'number' && win.opacity < 255);
              var needCo = (typeof win.contentsOpacity === 'number' && win.contentsOpacity < 255);
              if (needOp || needCo) {
                // Shared with the per-frame assert in the update
                // wrapper (build 53): one log line + one scan,
                // whichever path fires first.
                try { restoreStandardOpacity(win, 'poll'); } catch (e2) {}
              }
            }
          }

          function stopWatch() {
            if (stopped) return;
            stopped = true;
            try { if (standardWatchWin === win) standardWatchWin = null; } catch (e) {}
            try { clearInterval(pollTimer); } catch (e) {}
            if (onStop) { try { onStop(); } catch (e) {} }
          }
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
              if (!stillOpen && t > 200) { stopWatch(); return; }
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
              // it is a standard choice, full stop. Skipped when
              // this watch was started by a Drill fallback: the
              // phase-2 Drill watch owns the late switch there.
              if (!skipDrillRecheck && t < 500) {
                var dg = drillGroup();
                var df = drillFlag();
                if (df.value === true || (dg && dg.layer) || buttonCount(dg) > 0) {
                  var wasClamped = clamped;
                  stopWatch();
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
                stopWatch();
                return;
              }
              rescue();
              if (t === 500 || (t >= 500 && t < 650) || (t >= 1900 && t < 2100)) send(snapshot('choice standard state'));
            } catch (e) { stopWatch(); }
          }, 100);
          return stopWatch;
        }

        function fallbackToStandardWindow(win, reason, gw, gh, texts) {
          // 1. Hide the Drill group for this choice — hide ONLY,
          //    do not destroy it (build 37). The hidden buttons
          //    keep fading underneath (MV updates children
          //    regardless of visibility, and the foldTime gate is
          //    the window being open-and-active, which the shown
          //    standard window is), so the phase-2 watch can still
          //    see Drill become fully visible and switch back.
          //    Drill's own rebuild (drill_sprite_rebuild) destroys
          //    the old layer before building a fresh one per
          //    choice, so leaving it in place cannot leak a stale
          //    layer into the next choice.
          try {
            var g = drillGroup();
            if (g && g.btn) g.btn.visible = false;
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
          //    standard choice, instead of showing nothing. The
          //    watch is subordinate to the Drill evaluation (its
          //    stop is kept in stopStandardWatch for the Drill
          //    finish / late switch), and its Drill re-check is
          //    skipped — the phase-2 Drill watch owns the late
          //    switch, and this watch must not start a second
          //    Drill evaluation.
          try { stopStandardWatch = watchStandard(win, { value: false }, texts || [], gw || 0, gh || 0, true, null); }
          catch (e) { evaluating = false; }
          // Re-assert for the whole choice in case a per-frame
          // visibility hook races the one-time show; stops the
          // moment the choice closes (fallbackArmed clears).
          // Build 59: was 30 frames (~0.5 s at 60 fps, ~2-3 s
          // at this phone's ~12-15 fps) — a choice Jose sits on
          // for 11 s outlived it, and Drill's updatePlacement
          // re-parks the window every frame it runs, so the
          // re-assert must live as long as the choice does. The
          // 1800-frame bound (~30 s) is only a runaway guard;
          // fallbackArmed clearing on close is the real stop.
          var reassert = 0;
          function reassertTick() {
            if (!fallbackArmed) return;
            if (reassert++ >= 1800) return;
            try {
              if (win && win.visible !== true) win.visible = true;
              try { if (win && typeof win.isOpen === 'function' && !win.isOpen()) win.open(); } catch (e2) {}
              try { if (win) win.activate(); } catch (e3) {}
              // Build 59: also re-assert opacity. The standard
              // watch (and its per-frame opacity assert) stops
              // after 3 s, but a per-frame hook that zeroes
              // opacity (Mode A) would then win for the rest of
              // the choice — so the re-assert holds opacity and
              // contentsOpacity at 255 too, for the whole choice.
              try { if (win && typeof win.opacity === 'number' && win.opacity < 255) win.opacity = 255; } catch (e2) {}
              try { if (win && typeof win.contentsOpacity === 'number' && win.contentsOpacity < 255) win.contentsOpacity = 255; } catch (e2) {}
            } catch (e) {}
            requestAnimationFrame(reassertTick);
          }
          requestAnimationFrame(reassertTick);
        }

        function onChoiceEnd() {
          // Stop any in-flight evaluation first: the choice is
          // answered, so a fallback now would reopen a closed
          // window. Log the stop when a watch was actually running
          // (build 53): in the 2026-12-08 Mode B log the last
          // choice logged only one fade line and never "ok" — the
          // watcher died here when the choice closed, and the log
          // showed nothing. This line makes that visible.
          try {
            if (stopEval) {
              var s = stopEval; stopEval = null;
              send('choice closed: evaluation stopped');
              s();
            }
          } catch (e) {}
          if (!fallbackArmed) return;
          fallbackArmed = false;
          // Restore the SAME flag name the fallback flipped
          // (build 37: the old code hardcoded the v1.4 name
          // `_drill_DCBu_enable`, which does not exist in this
          // game — the game runs v1.2 `_drill_DCB_enable` — so
          // the restore was a no-op and only the next choice's
          // start restored it).
          try {
            if (window.$gameSystem) {
              var rfn2 = fallbackFlagName || '_drill_DCB_enable';
              $gameSystem[rfn2] = true;
              fallbackFlagName = null;
            }
          } catch (e) {}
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
        // Build 60 — poll safety net for the choice watcher. The
        // start() wrapper above is the fast path, but the build
        // 59 session proved a choice can open without
        // onChoiceStart ever firing (no 'choice pixels:' line in
        // the errors ring even though the ring bypass is
        // correct), which silences ALL evidence and the fallback
        // with it. So poll every ~100 ms for the choice window
        // becoming open/active directly and trigger onChoiceStart
        // on the closed→open transition. onChoiceStart is
        // idempotent per choice (the `evaluating` guard returns
        // early while a choice is being watched), so a poll
        // trigger landing after the wrapper's trigger is a no-op.
        // The poll ONLY starts evaluations, never ends them: it
        // deliberately does NOT call onChoiceEnd on the
        // open→closed edge, because a per-frame hook that
        // deactivates the window mid-choice (the build 59 P3
        // hostile hook sets active=false every tick) would read
        // as "closed" and kill the in-flight evaluation and
        // fallback. Ending is left to the existing paths — the
        // close wrapper, Game_Message.clear, and evaluate()'s
        // own still-open check, which finish when the window
        // closes — and onChoiceStart restores a stale fallback
        // flag at the next choice. The window is found through
        // the current scene's message window (MV creates the
        // choice window as the message window's _choiceWindow),
        // with a window-layer scan as fallback. A trigger
        // requires real options (choiceTexts non-empty) so an
        // open window with no choices cannot start a spurious
        // evaluation, and the poll does not latch while the
        // list is still empty, so a late list cannot be missed.
        // (pollWasOpen / pollHandledChoices are declared next
        // to `evaluating` above, so the wrapper path and the
        // poll share them.)
        function findChoiceWindow() {
          try {
            var scene = window.SceneManager && SceneManager._scene;
            if (!scene) return null;
            var mw = scene._messageWindow;
            if (mw && mw._choiceWindow) return mw._choiceWindow;
            var wl = scene._windowLayer;
            if (wl && wl.children) {
              for (var i = 0; i < wl.children.length; i++) {
                var c = wl.children[i];
                if (c && window.Window_ChoiceList && c instanceof Window_ChoiceList) return c;
              }
            }
          } catch (e) {}
          return null;
        }
        function choiceWindowIsOpen(win) {
          try {
            if (!win) return false;
            if (typeof win.isOpenAndActive === 'function') return !!win.isOpenAndActive();
            if (typeof win.isOpen === 'function') return !!win.isOpen() && !!win.active;
            return !!win.active && win.openness >= 255;
          } catch (e) { return false; }
        }
        setInterval(function () {
          try {
            var cw = findChoiceWindow();
            var open = choiceWindowIsOpen(cw);
            // The game says the choice is over: _choices is
            // empty (or gone). Forget the handled key so a
            // re-run of the same event — which reuses the same
            // _choices array — counts as a new choice. A
            // mid-choice flicker leaves _choices intact, so it
            // does NOT reset here.
            var choicesLive = false;
            try { choicesLive = !!(window.$gameMessage && $gameMessage._choices && $gameMessage._choices.length > 0); } catch (e) {}
            if (!choicesLive) pollHandledChoices = null;
            if (open) {
              // No options yet: do not latch — retry next tick.
              // (start() builds the list before opening, so an
              // empty list here is only a transient; latching
              // would miss the choice entirely.)
              var hasOptions = false;
              try { hasOptions = choiceTexts(cw).length > 0; } catch (e) {}
              // The handled key is the per-choice identity
              // ($gameMessage._choices, falling back to the
              // window _list): the SAME still-open choice has
              // the same key even after the fallback's refresh
              // and even after its evaluation finished, so it
              // cannot re-trigger; a NEW choice has a different
              // key. No evaluation running: if one is, the
              // wrapper already started it for this choice and
              // the poll has nothing to add — and calling
              // onChoiceStart now would run its restore block
              // and undo an in-flight fallback (the build 34
              // case 4 shape: fallback fired, poll ticks, flag
              // flipped back).
              var key = pollChoiceKey(cw);
              if (hasOptions && !evaluating && key !== pollHandledChoices) {
                pollHandledChoices = key;
                try { onChoiceStart(cw); } catch (e) {}
              }
              try { if (hasOptions) pollWasOpen = true; } catch (e) {}
            } else if (pollWasOpen) {
              pollWasOpen = false;
            }
          } catch (e) {}
        }, 100);
        // Build 60: the install line rides the errors ring
        // (native: kind 'choice' lines starting 'choice
        // install:' are written to iOSRPGM-errors.log before
        // the 150-message cap), so a future log proves whether
        // the watcher was installed even when the debug log is
        // capped or evicted. The 'watchdog installed' substring
        // is kept so the existing harness assertions still match.
        send('choice install: Drill choice watchdog installed (poll active)');
      }
    })();
    """
}
