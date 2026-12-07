import Foundation
import WebKit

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

/// Forwards the game's own JavaScript errors to Swift so they land in
/// the debug log. The log could already see native events (navigation,
/// web-process termination, HTTP 404s) but was blind to what the game
/// itself throws — e.g. the MOG_AnimatedText crash this game is known
/// for in other players. Injected at document start, BEFORE the input
/// bridge script.
///
/// Uses addEventListener (never assigns window.onerror) so a game
/// script that later sets window.onerror of its own does not clobber
/// the capture, and vice versa. console.error/warn are wrapped but
/// the originals still run, so the game's own console behaviour is
/// unchanged. Everything is guarded: if the message handler is ever
/// missing, the game plays on exactly as before.
enum GameConsole {
    static let script = """
    (function () {
      function send(kind, msg, source, line) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: kind, message: String(msg), source: source || '', line: line || 0
          });
        } catch (e) {}
      }
      window.addEventListener('error', function (ev) {
        var msg = ev.message || 'unknown error';
        if (ev.error && ev.error.stack) {
          msg += ' | ' + String(ev.error.stack).split('\\n')[0];
        }
        send('error', msg, ev.filename || '', ev.lineno || 0);
      });
      window.addEventListener('unhandledrejection', function (ev) {
        var reason = ev.reason;
        var msg = 'unhandled promise rejection: ';
        try { msg += (typeof reason === 'string') ? reason : JSON.stringify(reason); }
        catch (e) { msg += String(reason); }
        send('error', msg, '', 0);
      });
      function wrap(name, kind) {
        var orig = console[name];
        console[name] = function () {
          try {
            var parts = [];
            for (var i = 0; i < arguments.length; i++) {
              var a = arguments[i];
              try { parts.push(typeof a === 'string' ? a : JSON.stringify(a)); }
              catch (e) { parts.push(String(a)); }
            }
            send(kind, parts.join(' '), '', 0);
          } catch (e) {}
          orig.apply(console, arguments);
        };
      }
      wrap('error', 'console.error');
      wrap('warn', 'console.warn');
      // Video: a title movie's play() promise rejects when WebKit
      // can't decode the codec (e.g. .webm/VP8 on iOS) — the
      // game's own inline-video library swallows it, so the only
      // trace was an "unhandled promise rejection" with no file
      // name. Report the failing video's src + error name, and
      // capture-phase media load errors (a <video>/<audio> load
      // error doesn't bubble to window, so the listener above
      // never sees it).
      try {
        var _play = HTMLMediaElement.prototype.play;
        HTMLMediaElement.prototype.play = function () {
          var el = this;
          var p = _play.call(this);
          if (p && p.catch) {
            p.catch(function (e) {
              send('error', 'media play() rejected for ' + (el.currentSrc || el.src || '(no src)') + ': ' + (e && e.name ? e.name : String(e)), '', 0);
            });
          }
          return p;
        };
      } catch (e) {}
      window.addEventListener('error', function (ev) {
        var t = ev.target;
        if (t && (t.tagName === 'VIDEO' || t.tagName === 'AUDIO' || t.tagName === 'SOURCE')) {
          send('error', 'media failed to load: ' + (t.currentSrc || t.src || ''), '', 0);
        }
      }, true);
    })();
    """

    /// The Swift side of the "rpgConsole" message handler. Only logs
    /// to DebugLog — it never touches the game. Capped at 50 forwarded
    /// messages per player session so a chatty game cannot flood the
    /// (200-line) log; when the cap is hit it says so once and then
    /// stays silent.
    static let maxMessagesPerSession = 50
}

final class RPGConsoleHandler: NSObject, WKScriptMessageHandler {
    private var forwarded = 0
    private var capLogged = false
    /// Identical JS messages already logged once this session, with
    /// the log line they produced and how many times each repeated.
    /// A game can throw the same error every frame — without this,
    /// repeats ate the 50-message cap and drowned the log. Repeats
    /// are counted, not re-logged; totals are flushed in
    /// flushRepeatSummary() when the player closes.
    private var seen: [String: (count: Int, line: String)] = [:]

    /// Log one summary line per repeated JS message, so the counts
    /// aren't lost. Called when the player closes.
    func flushRepeatSummary() {
        for (_, entry) in seen where entry.count > 1 {
            DebugLog.log("\(entry.line) (x\(entry.count) total — repeats suppressed)")
        }
        seen.removeAll()
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "rpgConsole" else { return }
        guard let body = message.body as? [String: Any] else { return }
        let kind = body["kind"] as? String ?? "error"
        let text = body["message"] as? String ?? ""
        let source = body["source"] as? String ?? ""
        let line = body["line"] as? Int ?? 0
        var location = ""
        if !source.isEmpty {
            location = " (\(source)" + (line > 0 ? ":\(line)" : "") + ")"
        }
        let logLine = "js \(kind): \(text)\(location)"
        // Dedupe on kind + location + the start of the message, so
        // repeats don't consume the cap or flood the log.
        let key = "\(kind)|\(source)|\(line)|\(text.prefix(120))"
        if var entry = seen[key] {
            entry.count += 1
            seen[key] = entry
            return
        }
        seen[key] = (count: 1, line: logLine)
        if forwarded >= GameConsole.maxMessagesPerSession {
            if !capLogged {
                capLogged = true
                DebugLog.log("js log cap reached (\(GameConsole.maxMessagesPerSession)) — further JS messages dropped")
            }
            return
        }
        forwarded += 1
        DebugLog.log(logLine)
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
      // Raw keystrokes from the on-screen keyboard (PlayerOverlay):
      // a letter/digit/space/backspace/return the game listens for
      // directly (e.g. name entry). No Input._currentState write —
      // letters are not game buttons, only keydown/keyup events.
      window.__rpgKey = function (code, down) {
        try {
          var type = down ? 'keydown' : 'keyup';
          var ev = new KeyboardEvent(type, { bubbles: true, cancelable: true });
          try { Object.defineProperty(ev, 'keyCode', { value: code }); } catch (e) {}
          try { Object.defineProperty(ev, 'which', { value: code }); } catch (e) {}
          window.dispatchEvent(ev);
          document.dispatchEvent(ev);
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
