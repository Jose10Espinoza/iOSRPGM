import Foundation
import GameController

/// Physical controllers (Xbox / PS5 / MFi), mapped onto the same
/// `GameInputButton` channel as the on-screen pad.
///
/// Setup the user does once, in iOS Settings: pair the controller over
/// Bluetooth (Settings → Bluetooth). This manager only watches
/// controllers iOS already knows about — it does not run its own
/// discovery/pairing flow.
///
/// Mapping:
///   D-pad / left stick  → up/down/left/right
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

    /// (button, pressed) — set by PlayerView to the web view's sender.
    var onInput: ((GameInputButton, Bool) -> Void)?

    private var observers: [NSObjectProtocol] = []
    private var held: Set<GameInputButton> = []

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
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }

    /// Release every button currently held down. Called on controller
    /// disconnect and when leaving the player.
    func releaseAll() {
        for button in held { onInput?(button, false) }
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

    private func attach(to controller: GCController) {
        if let pad = controller.extendedGamepad {
            pad.dpad.valueChangedHandler = { [weak self] _, x, y in
                self?.updateDirections(x: x, y: y)
            }
            pad.leftThumbstick.valueChangedHandler = { [weak self] _, x, y in
                self?.updateDirections(x: x, y: y)
            }
            watch(pad.buttonA, mapsTo: .ok)
            watch(pad.buttonB, mapsTo: .cancel)
            watch(pad.buttonX, mapsTo: .shift)
            watch(pad.buttonMenu, mapsTo: .menu)
            watch(pad.leftShoulder, mapsTo: .pageUp)
            watch(pad.rightShoulder, mapsTo: .pageDown)
        } else if let pad = controller.microGamepad {
            pad.dpad.valueChangedHandler = { [weak self] _, x, y in
                self?.updateDirections(x: x, y: y)
            }
            watch(pad.buttonA, mapsTo: .ok)
            // GCMicroGamepad (Siri Remote etc.) has no buttonB: its second
            // face button is buttonX, mapped to cancel here (no dash).
            watch(pad.buttonX, mapsTo: .cancel)
            watch(pad.buttonMenu, mapsTo: .menu)
        }
    }

    private func watch(_ input: GCControllerButtonInput?, mapsTo button: GameInputButton) {
        input?.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { self?.press(button) } else { self?.release(button) }
        }
    }

    // MARK: - State

    private func updateDirections(x: Float, y: Float) {
        var wanted: Set<GameInputButton> = []
        if x > 0.5 { wanted.insert(.right) }
        if x < -0.5 { wanted.insert(.left) }
        if y > 0.5 { wanted.insert(.up) }
        if y < -0.5 { wanted.insert(.down) }
        let directions: Set<GameInputButton> = [.up, .down, .left, .right]
        for button in directions.subtracting(wanted) where held.contains(button) {
            release(button)
        }
        for button in wanted where !held.contains(button) {
            press(button)
        }
    }

    private func press(_ button: GameInputButton) {
        held.insert(button)
        onInput?(button, true)
    }

    private func release(_ button: GameInputButton) {
        held.remove(button)
        onInput?(button, false)
    }
}
