import Foundation

/// Pause-menu diagnostic + fast-forward entrance (build 53).
///
/// The symptom (Jose, 2026-12-08): the Pause Menu's items appear
/// one at a time instead of together. Three possible causes, and
/// the old log could not tell them apart:
/// - Drill entrance stagger: the menu buttons are Drill button
///   sprites (Drill_WindowMenuButton) with a COSB-style fade-in
///   (foldTime ramp + per-button stagger), so they fade in one
///   after another — the same mechanism as the choice buttons.
/// - Per-item image loading: each item's button image loads on
///   demand and the item only draws once its image arrives.
/// - Window opening animation: the standard command window's
///   openness ramps 0 -> 255 and its items draw as it opens.
///
/// The diagnostic distinguishes them in one 1 s watch after
/// Scene_Menu starts: Window_MenuCommand.drawItem is wrapped to
/// timestamp every item draw (all at once = window animation or
/// Drill, spread over time = image loading), the command window's
/// openness/contentsOpacity is polled, and the Drill menu button
/// sprites (found by scanning the scene for sprites whose bitmap
/// image src contains "menu") have their opacity polled per tick.
///
/// The fix (same principle as the choice rescue): fast-forward the
/// entrance — set each Drill menu button's opacity to 255 and push
/// any fold-time counter past its end (field names tried:
/// _drill_foldTime, foldTime, _foldTime, drill_foldTime,
/// _drill_COSB_foldTime), so Drill's own update computes full
/// opacity from here on. Re-asserted on every 100 ms tick for the
/// 1 s watch. Setting foldTime high is permanent for the button's
/// lifetime (it only ever increases), so this is a one-time
/// correction, not a fight with the engine. If the diagnostic
/// instead proves image loading (drawItem spread), the fix is a
/// preload in a later build — this one only fast-forwards.
enum GameMenuDiagnostics {
    /// Injected at document start, after the choice script. It waits
    /// for Scene_Menu to exist before installing, so it never runs
    /// before the engine it wraps is loaded.
    static let script = """
    (function () {
      function send(msg) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: 'menu', message: String(msg), source: '', line: 0
          });
        } catch (e) {}
      }

      var installed = false;
      var bootTimer = setInterval(function () {
        try {
          if (typeof window.Scene_Menu !== 'undefined' &&
              Scene_Menu.prototype &&
              typeof Scene_Menu.prototype.start === 'function') {
            clearInterval(bootTimer);
            if (!installed) { installed = true; install(); }
          }
        } catch (e) {}
      }, 100);

      function install() {
        var drawLog = []; // {index, t} - Window_MenuCommand.drawItem calls
        var menuStartMs = 0;
        var menuActive = false;
        var fastForwarded = 0;
        var foldSet = 0;
        var pollTimer = null;

        // Timestamp every command-window item draw (build 53).
        // refresh() draws all items in one loop when the images
        // are ready; a spread over time means per-item image
        // loading. Only recorded while a menu watch is active.
        try {
          if (window.Window_MenuCommand && Window_MenuCommand.prototype &&
              typeof Window_MenuCommand.prototype.drawItem === 'function' &&
              !Window_MenuCommand.prototype.__iosrpgm_drawTimed) {
            Window_MenuCommand.prototype.__iosrpgm_drawTimed = true;
            var origDraw = Window_MenuCommand.prototype.drawItem;
            Window_MenuCommand.prototype.drawItem = function (index) {
              try { if (menuActive) drawLog.push({ index: index, t: Date.now() - menuStartMs }); } catch (e) {}
              return origDraw.apply(this, arguments);
            };
          }
        } catch (e) {}

        // Find the Drill menu button sprites on the current scene:
        // sprites whose bitmap image src contains "menu" (the
        // Drill menu button images live under img/Menu__ui_*).
        function findMenuButtons() {
          var out = [];
          try {
            var scene = SceneManager._scene;
            if (!scene) return out;
            var stack = [scene];
            var seen = 0;
            while (stack.length && seen < 200) {
              var node = stack.pop(); seen++;
              try {
                if (node && node.bitmap) {
                  var src = '';
                  try { if (node.bitmap._image && node.bitmap._image.src) src = String(node.bitmap._image.src); } catch (e) {}
                  if (src && /menu/i.test(src)) out.push(node);
                }
              } catch (e) {}
              try {
                var kids = node && node.children;
                if (kids && kids.length) { for (var i = 0; i < kids.length; i++) stack.push(kids[i]); }
              } catch (e) {}
            }
          } catch (e) {}
          return out;
        }

        function onMenuStart() {
          drawLog = [];
          menuStartMs = Date.now();
          menuActive = true;
          fastForwarded = 0;
          foldSet = 0;
          var ticks = 0;
          try { if (pollTimer) clearInterval(pollTimer); } catch (e) {}
          send('menu opened: watching item draws + Drill menu buttons for 1s');
          pollTimer = setInterval(function () {
            try {
              ticks++;
              var t = Date.now() - menuStartMs;
              // Command window state (the standard path).
              var cwState = 'none';
              try {
                var sc = SceneManager._scene;
                var cw = sc ? (sc._commandWindow || null) : null;
                if (cw) cwState = 'openness=' + cw.openness + ' contentsOpacity=' + cw.contentsOpacity + ' visible=' + !!cw.visible;
              } catch (e) {}
              // Drill menu buttons: read opacity first (the true
              // state), then fast-forward the entrance.
              var btns = findMenuButtons();
              var ops = [];
              for (var i = 0; i < btns.length; i++) {
                var b = btns[i];
                try { ops.push(Math.round(b.opacity || 0)); } catch (e) { ops.push('?'); }
                try {
                  if (!b.__iosrpgm_menuFF) {
                    b.__iosrpgm_menuFF = true;
                    if (typeof b.opacity === 'number' && b.opacity < 255) { b.opacity = 255; fastForwarded++; }
                    var fields = ['_drill_foldTime', 'foldTime', '_foldTime', 'drill_foldTime', '_drill_COSB_foldTime'];
                    for (var f = 0; f < fields.length; f++) {
                      if (typeof b[fields[f]] === 'number' && b[fields[f]] < 9999) { b[fields[f]] = 9999; foldSet++; }
                    }
                  } else if (typeof b.opacity === 'number' && b.opacity < 255) {
                    b.opacity = 255; // re-assert if something lowered it again
                  }
                } catch (e) {}
              }
              if (ticks === 1 || ticks === 5 || ticks === 10) {
                send('menu tick: t=' + t + 'ms cmdWin[' + cwState + '] drawItem=' + drawLog.length + ' drillBtns=' + btns.length + ' ops=[' + ops.join(',') + ']');
              }
              if (t >= 1000) {
                try { clearInterval(pollTimer); pollTimer = null; } catch (e) {}
                menuActive = false;
                var times = [];
                for (var j = 0; j < drawLog.length; j++) times.push(drawLog[j].index + '@' + drawLog[j].t + 'ms');
                var spread = 'n/a';
                try {
                  if (drawLog.length > 1) {
                    spread = (drawLog[drawLog.length - 1].t - drawLog[0].t) + 'ms';
                  } else if (drawLog.length === 1) {
                    spread = '0ms (1 item)';
                  }
                } catch (e) {}
                send('menu summary: drawItem calls=[' + times.join(',') + '] spread=' + spread + ' cmdWin[' + cwState + '] drillBtns=' + btns.length + ' finalOps=[' + ops.join(',') + '] fastForwarded=' + fastForwarded + ' foldTimeSet=' + foldSet);
              }
            } catch (e) {}
          }, 100);
        }

        try {
          if (window.Scene_Menu && Scene_Menu.prototype &&
              typeof Scene_Menu.prototype.start === 'function' &&
              !Scene_Menu.prototype.__iosrpgm_menuWatched) {
            Scene_Menu.prototype.__iosrpgm_menuWatched = true;
            var origStart = Scene_Menu.prototype.start;
            Scene_Menu.prototype.start = function () {
              var r = origStart.apply(this, arguments);
              try { onMenuStart(); } catch (e) {}
              return r;
            };
          }
        } catch (e) {}
        send('menu diagnostics: installed');
      }
    })();
    """
}
