import Foundation
import GameController

/// Physical controllers (Xbox / PS5 / MFi), mapped onto the game's
/// actions through the user's keybinds (KeyBindings.swift) — the
/// same actions the on-screen pad sends, so the two can never drift
/// apart.
///
/// Setup the user does once, in iOS Settings: pair the controller over
/// Bluetooth (Settings → Bluetooth). This manager only watches
/// controllers iOS already knows about — it does not run its own
/// discovery/pairing flow.
///
/// Default mapping (used until the user customizes a game's binds):
///   D-pad / left stick  → up/down/left/right (fixed — the D-pad is
///                         never rebindable, same as on a console)
///   A                   → ok
///   B                   → cancel
///   X                   → shift (dash)
///   Menu (Start/Options)→ menu
///   L1 / R1             → pageUp / pageDown
///
/// Every input is tracked in `held` so a disconnect (or leaving the
/// game) releases everything — a button must never stay stuck down in
/// the game after the controller goes away.
///
/// Device-test note: the D-pad axis sign (up = +y) follows the
/// GameController convention for thumbsticks and D-pads, but if up/down
/// feel inverted on the first real-controller test, flip the y
/// comparison in `updateDirections` — that one line is the only place
/// the sign lives.
final class GameControllerManager: ObservableObject {
    @Published var controllerName: String?

    /// The current game's bindings. Set by PlayerView when a game
    /// opens (and again whenever the keybind editor saves). Nil
    /// means "defaults" — the mapping above. Resolution happens at
    /// press time, so changing bindings needs no re-attach.
    var bindings: KeyBindings?

    /// (action, pressed) — set by PlayerView to the web view's
    /// sender. The old (GameInputButton, Bool) channel is gone:
    /// custom letter keys are actions too, and they travel through
    /// `__rpgKey`, not `__rpgInput`.
    var onAction: ((GameAction, Bool) -> Void)?

    /// While set, button presses are captured for the keybind
    /// editor instead of reaching the game: the next face/shoulder/
    /// trigger/menu press reports its physical button and the game
    /// hears nothing. The D-pad and sticks are not capturable —
    /// they are fixed to the directions.
    var captureHandler: ((ControllerButton) -> Void)?

    /// Start capturing controller buttons for the keybind editor.
    /// The first press wins; call `cancelCapture()` (or capture
    /// again) to stop. While capturing, no input reaches the game.
    func beginCapture(_ handler: @escaping (ControllerButton) -> Void) {
        captureHandler = handler
    }

    func cancelCapture() {
        captureHandler = nil
    }

    private var observers: [NSObjectProtocol] = []
    private var held: Set<GameAction> = []

    func start() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(
                forName: .GCControllerDidConnect, object: nil, queue: .main
            ) { [weak self] _ in self?.refresh() },
            center.addObserver(
                forName: .GCControllerDidDisconnect, object: nil, queue: .main
            ) { [weak self] _ in
                self?.releaseAll()
                self?.refresh()
            },
        ]
        refresh()
    }

    func stop() {
        cancelCapture()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }

    /// Release every button currently held down. Called on controller
    /// disconnect and when leaving the player.
    func releaseAll() {
        for action in held { onAction?(action, false) }
        held = []
    }

    // MARK: - Wiring

    private func refresh() {
        guard let controller = GCController.controllers().first else {
            controllerName = nil
            return
        }
        controllerName = controller.vendorName
        attach(to: controller)
    }

    /// Re-attach the handlers to the current controller. Used
    /// after a capture session replaced them (the editor's capture
    /// does not replace handlers — it goes through this manager —
    /// but a reconnect while capturing needs a fresh attach).
    func reattach() {
        refresh()
    }

    private func attach(to controller: GCController) {
        if let pad = controller.extendedGamepad {
            pad.dpad.valueChangedHandler = { [weak self] _, x, y in
                self?.updateDirections(x: x, y: y)
            }
            pad.leftThumbstick.valueChangedHandler = { [weak self] _, x, y in
                self?.updateDirections(x: x, y: y)
            }
            watch(pad.buttonA, button: .buttonA)
            watch(pad.buttonB, button: .buttonB)
            watch(pad.buttonX, button: .buttonX)
            watch(pad.buttonY, button: .buttonY)
            watch(pad.leftShoulder, button: .leftShoulder)
            watch(pad.rightShoulder, button: .rightShoulder)
            watch(pad.leftTrigger, button: .leftTrigger)
            watch(pad.rightTrigger, button: .rightTrigger)
            watch(pad.buttonMenu, button: .menu)
            watch(pad.leftThumbstickButton, button: .leftThumbstickButton)
            watch(pad.rightThumbstickButton, button: .rightThumbstickButton)
        } else if let pad = controller.microGamepad {
            pad.dpad.valueChangedHandler = { [weak self] _, x, y in
                self?.updateDirections(x: x, y: y)
            }
            // GCMicroGamepad (Siri Remote etc.) has no buttonB: its
            // second face button is buttonX, mapped to cancel here
            // (no dash) — the same as before keybinds; micro pads
            // bypass the bindings store.
            watchMicro(pad.buttonA, mapsTo: .button(.ok))
            watchMicro(pad.buttonX, mapsTo: .button(.cancel))
            watchMicro(pad.buttonMenu, mapsTo: .button(.menu))
        }
    }

    private func watch(_ input: GCControllerButtonInput?, button: ControllerButton) {
        input?.pressedChangedHandler = { [weak self] _, _, pressed in
            guard let self else { return }
            if let capture = captureHandler {
                // Capture only the press, not the release — and
                // only once per capture session.
                if pressed {
                    captureHandler = nil
                    capture(button)
                }
                return
            }
            guard let action = action(for: button) else { return }
            if pressed { self.press(action) } else { self.release(action) }
        }
    }

    /// Micro gamepads keep their hardcoded mapping (no B button,
    /// no bindings store) — exactly as before build 26.
    private func watchMicro(_ input: GCControllerButtonInput?, mapsTo action: GameAction) {
        input?.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { self?.press(action) } else { self?.release(action) }
        }
    }

    /// Which action a physical button triggers right now: the
    /// user's binding for this game, or the default mapping when
    /// the button is unbound (Y, L2, R2 and the stick buttons have
    /// no default — they do nothing until bound).
    private func action(for button: ControllerButton) -> GameAction? {
        if let bindings, let action = bindings.action(for: button) {
            return action
        }
        switch button {
        case .buttonA: return .button(.ok)
        case .buttonB: return .button(.cancel)
        case .buttonX: return .button(.shift)
        case .menu: return .button(.menu)
        case .leftShoulder: return .button(.pageUp)
        case .rightShoulder: return .button(.pageDown)
        default: return nil
        }
    }

    // MARK: - State

    private func updateDirections(x: Float, y: Float) {
        var wanted: Set<GameAction> = []
        if x > 0.5 { wanted.insert(.button(.right)) }
        if x < -0.5 { wanted.insert(.button(.left)) }
        if y > 0.5 { wanted.insert(.button(.up)) }
        if y < -0.5 { wanted.insert(.button(.down)) }
        let directions: Set<GameAction> = [.button(.up), .button(.down), .button(.left), .button(.right)]
        for action in directions.subtracting(wanted) where held.contains(action) {
            release(action)
        }
        for action in wanted where !held.contains(action) {
            press(action)
        }
    }

    private func press(_ action: GameAction) {
        held.insert(action)
        onAction?(action, true)
    }

    private func release(_ action: GameAction) {
        held.remove(action)
        onAction?(action, false)
    }
}
