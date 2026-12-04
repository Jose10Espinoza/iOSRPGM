import Foundation

/// The one shared vocabulary for "press a game button", used by both the
/// on-screen gamepad and physical controllers, so the two can never drift
/// apart.
///
/// How a button reaches the game — two channels, because neither alone
/// is reliable for every MV/MZ build:
///   1. A synthetic KeyboardEvent (keydown/keyup) dispatched on window
///      and document, with the keyCode RPG Maker expects. The game's own
///      listeners see this exactly like a real key press.
///   2. A direct write to `Input._currentState[name]` when the game's
///      Input object exists. This covers builds whose listeners miss
///      synthetic events (keyCode on a constructed KeyboardEvent is
///      read-only in some engines), and it is also what makes a *held*
///      direction keep working: Input.update() sees the transition from
///      false to true and treats it as a fresh press, then as held.
///
/// Mapping (RPG Maker MV/MZ default keyMapper — same in both engines):
///   up/down/left/right  = arrow keys 38/40/37/39
///   ok (A)              = Enter 13   (also Space/Z in-game)
///   cancel (B)          = X 88       (the "escape" action)
///   menu                = Esc 27     (also "escape", opens the menu)
///   shift (dash)        = Shift 16
///   pageUp / pageDown   = PgUp 33 / PgDn 34
///
/// Note A and B/Menu all funnel into RPG Maker's `ok` / `escape`
/// actions — that is how the engine itself defines them, not a
/// simplification in this app.
enum GameInputButton: String, CaseIterable {
    case up, down, left, right
    case ok, cancel, menu, shift
    case pageUp, pageDown

    var keyCode: Int {
        switch self {
        case .up: return 38
        case .down: return 40
        case .left: return 37
        case .right: return 39
        case .ok: return 13
        case .cancel: return 88
        case .menu: return 27
        case .shift: return 16
        case .pageUp: return 33
        case .pageDown: return 34
        }
    }
}

enum GameInput {
    /// Injected once, at document start, into every game page. Defines
    /// `window.__rpgInput(name, down)`; the Swift side calls it through
    /// `evaluateJavaScript` with the button's own name (`ok`, `cancel`,
    /// `menu`, …) — not the RPG Maker Input name, because Cancel and
    /// Menu both feed the engine's `escape` action yet need different
    /// keyCodes (X 88 vs Esc 27). Safe to call before the game has
    /// booted: the Input write is guarded, and the event dispatch is
    /// harmless.
    static let bridgeScript = """
    (function () {
      var codes = { up: 38, down: 40, left: 37, right: 39, ok: 13, cancel: 88, menu: 27, shift: 16, pageUp: 33, pageDown: 34 };
      var inputNames = { cancel: 'escape', menu: 'escape', pageUp: 'pageup', pageDown: 'pagedown' };
      window.__rpgInput = function (name, down) {
        var code = codes[name];
        if (!code) return;
        try {
          var type = down ? 'keydown' : 'keyup';
          var ev = new KeyboardEvent(type, { bubbles: true, cancelable: true });
          try { Object.defineProperty(ev, 'keyCode', { value: code }); } catch (e) {}
          try { Object.defineProperty(ev, 'which', { value: code }); } catch (e) {}
          window.dispatchEvent(ev);
          document.dispatchEvent(ev);
        } catch (e) {}
        try {
          if (window.Input && window.Input._currentState) {
            window.Input._currentState[inputNames[name] || name] = !!down;
          }
        } catch (e) {}
      };
    })();
    """

    /// One call the Swift side makes per press/release. `down: true` on
    /// touch-down / button-down, `down: false` on release — never a
    /// fire-and-forget tap, or a held direction would stick forever.
    static func javaScript(for button: GameInputButton, pressed down: Bool) -> String {
        "__rpgInput('\(button.rawValue)', \(down ? "true" : "false"))"
    }
}
