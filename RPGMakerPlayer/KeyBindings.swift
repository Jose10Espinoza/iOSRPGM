import Foundation

/// One thing the game can do when a button or key is pressed.
/// Standard RPG Maker actions go through `__rpgInput` (the same
/// bridge the pad and controllers already use — synthetic key event
/// plus the `Input._currentState` write); custom letter keys go
/// through `__rpgKey` (raw keydown/keyup only, because letters are
/// not RPG Maker Input buttons — the game listens for the key
/// itself, e.g. a game's plugins listen for T to open the phone).
enum GameAction: Hashable {
    case button(GameInputButton)
    case key(Int)

    /// The keyCode the game itself listens for. Standard actions:
    /// the RPG Maker default keyMapper code. Custom keys: the
    /// letter's own code (T = 84).
    var nativeKeyCode: Int {
        switch self {
        case .button(let b): return b.keyCode
        case .key(let code): return code
        }
    }
}

/// One physical button on a paired controller that can be bound to
/// an action. The D-pad and sticks are NOT here on purpose: they
/// are fixed to the directions (see GameControllerManager), the
/// same as on every console — rebinding "up" to a face button
/// would leave the D-pad doing nothing.
enum ControllerButton: String, CaseIterable, Codable {
    case buttonA, buttonB, buttonX, buttonY
    case leftShoulder, rightShoulder, leftTrigger, rightTrigger
    case menu
    case leftThumbstickButton, rightThumbstickButton

    var displayName: String {
        switch self {
        case .buttonA: return "A"
        case .buttonB: return "B"
        case .buttonX: return "X"
        case .buttonY: return "Y"
        case .leftShoulder: return "L1"
        case .rightShoulder: return "R1"
        case .leftTrigger: return "L2"
        case .rightTrigger: return "R2"
        case .menu: return "Menu"
        case .leftThumbstickButton: return "Left Stick"
        case .rightThumbstickButton: return "Right Stick"
        }
    }
}

/// One row in the keybind editor: a game action the user can bind
/// a keyboard key and/or a controller button to. Standard actions
/// are the RPG Maker defaults; custom actions are letter keys a
/// game listens for directly (e.g. A auto-dialogue, W skip
/// dialogue, P toggle UI, T phone — and any other letter, added
/// from the editor).
struct BindableAction: Identifiable, Equatable {
    /// "ok", "cancel", "key_84", …
    let id: String
    let title: String
    let subtitle: String
    /// What the game listens for (Enter for OK, T for the phone).
    let nativeKeyCode: Int
    /// What is sent when the action fires.
    let gameAction: GameAction
    let isCustom: Bool

    static func standard(_ button: GameInputButton) -> BindableAction {
        let title: String
        let subtitle: String
        switch button {
        case .up: title = "Up"; subtitle = "Move up"
        case .down: title = "Down"; subtitle = "Move down"
        case .left: title = "Left"; subtitle = "Move left"
        case .right: title = "Right"; subtitle = "Move right"
        case .ok: title = "OK / Confirm"; subtitle = "Enter — confirm, talk, advance text"
        case .cancel: title = "Cancel / Back"; subtitle = "X — cancel, open the menu"
        case .menu: title = "Menu"; subtitle = "Esc — open the game menu"
        case .shift: title = "Dash"; subtitle = "Shift — run while held"
        case .pageUp: title = "Page Up"; subtitle = "Previous page / tab"
        case .pageDown: title = "Page Down"; subtitle = "Next page / tab"
        }
        return BindableAction(
            id: button.rawValue, title: title, subtitle: subtitle,
            nativeKeyCode: button.keyCode, gameAction: .button(button), isCustom: false
        )
    }

    static func customKey(_ code: Int) -> BindableAction {
        BindableAction(
            id: "key_\(code)", title: "Key \(KeyBindings.keyLabel(for: code))",
            subtitle: "Letter key the game listens for directly",
            nativeKeyCode: code, gameAction: .key(code), isCustom: true
        )
    }
}

/// One custom letter key the user added (or the detector found).
struct CustomKey: Codable, Equatable, Identifiable {
    var keyCode: Int
    /// Show a button for this key on the on-screen pad.
    var showOnPad: Bool
    /// The plugin this key was auto-detected from (build 85); nil
    /// means added by hand. The editor shows an "Auto" badge for
    /// these. (Build 87 removed the four hardcoded defaults, so
    /// nil no longer also means "one of the defaults".)
    var sourcePlugin: String?

    var id: Int { keyCode }

    init(keyCode: Int, showOnPad: Bool, sourcePlugin: String? = nil) {
        self.keyCode = keyCode
        self.showOnPad = showOnPad
        self.sourcePlugin = sourcePlugin
    }

    private enum CodingKeys: String, CodingKey {
        case keyCode, showOnPad, sourcePlugin
    }

    /// Custom decode: `sourcePlugin` is new in build 85, and
    /// bindings saved by older builds don't have it — a missing
    /// key must decode as nil, not fail the whole KeyBindings
    /// blob (a failed decode would throw the user's saved
    /// bindings away and reset them to defaults).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        keyCode = try container.decode(Int.self, forKey: .keyCode)
        showOnPad = try container.decode(Bool.self, forKey: .showOnPad)
        sourcePlugin = try container.decodeIfPresent(String.self, forKey: .sourcePlugin)
    }
}

/// The per-game keybinds: for every action, which keyboard key
/// triggers it and which controller button triggers it. Stored as
/// JSON in UserDefaults, keyed by game folder name, so bindings
/// survive restarts and are separate per game.
///
/// Semantics: the keyboard key is the *trigger* — pressing it
/// sends the action's *native* key to the game (a JS remap table
/// in the page does the translation, so hardware keyboards work
/// too — see GameInput.bridgeScript). When the trigger equals the
/// native key there is nothing to remap. The controller button
/// sends the action directly, with no translation.
struct KeyBindings: Codable, Equatable {
    /// Action id → keyCode that triggers it. Defaults to the
    /// action's native key (Enter for OK, T for the phone key).
    var keyboardKeys: [String: Int]
    /// Action id → controller button that triggers it. Absent
    /// means unbound (no button). Defaults: A→OK, B→Cancel,
    /// X→Dash, Menu→Menu, L1→Page Up, R1→Page Down.
    var controllerButtons: [String: String]
    /// Custom letter keys, in editor order.
    var customKeys: [CustomKey]

    /// The standard RPG Maker action set, in editor order.
    static let standardButtons: [GameInputButton] = [
        .up, .down, .left, .right, .ok, .cancel, .menu, .shift, .pageUp, .pageDown
    ]

    /// Default controller button per standard action (nil = none).
    static func defaultControllerButton(for button: GameInputButton) -> ControllerButton? {
        switch button {
        case .ok: return .buttonA
        case .cancel: return .buttonB
        case .menu: return .menu
        case .shift: return .buttonX
        case .pageUp: return .leftShoulder
        case .pageDown: return .rightShoulder
        default: return nil
        }
    }

    /// No hardcoded custom keys. Build 87: the four defaults
    /// (A/W/P/T — the letters one game uses) used to be merged into
    /// EVERY game's bindings, so every game showed those keys on
    /// the pad. A game's custom keys now come only from its own
    /// plugins (the build-85 detector, saved at import and by the
    /// one-time migration) or from the user adding them by hand.
    /// A game with no custom keys shows only the engine-default
    /// pad (D-pad, OK, Cancel, Menu).
    static func defaults() -> KeyBindings {
        var keyboardKeys: [String: Int] = [:]
        var controllerButtons: [String: String] = [:]
        for button in standardButtons {
            keyboardKeys[button.rawValue] = button.keyCode
            if let controller = defaultControllerButton(for: button) {
                controllerButtons[button.rawValue] = controller.rawValue
            }
        }
        return KeyBindings(
            keyboardKeys: keyboardKeys,
            controllerButtons: controllerButtons,
            customKeys: []
        )
    }

    /// Every action the editor lists: the standard set, then the
    /// custom keys in order.
    func allActions() -> [BindableAction] {
        Self.standardButtons.map(BindableAction.standard)
            + customKeys.map { BindableAction.customKey($0.keyCode) }
    }

    func action(id: String) -> BindableAction? {
        allActions().first { $0.id == id }
    }

    /// The keyboard key that triggers this action (its native key
    /// when never customized).
    func keyboardKey(for action: BindableAction) -> Int {
        keyboardKeys[action.id] ?? action.nativeKeyCode
    }

    func controllerButton(for action: BindableAction) -> ControllerButton? {
        guard let raw = controllerButtons[action.id] else { return nil }
        return ControllerButton(rawValue: raw)
    }

    /// Which action a physical controller button triggers, if any.
    func action(for button: ControllerButton) -> GameAction? {
        guard let id = controllerButtons.first(where: { $0.value == button.rawValue })?.key,
              let action = action(id: id) else { return nil }
        return action.gameAction
    }

    /// The JS remap table: trigger key → native key, only for
    /// actions whose trigger differs from their native key.
    /// Evaluated into the page as `window.__rpgSetKeyRemap({...})`.
    var remapMap: [Int: Int] {
        var map: [Int: Int] = [:]
        for action in allActions() {
            let trigger = keyboardKey(for: action)
            if trigger != action.nativeKeyCode {
                map[trigger] = action.nativeKeyCode
            }
        }
        return map
    }

    /// Bind a keyboard key to an action. The key is stolen from
    /// any other action that had it (that action falls back to its
    /// native key) — one key, one action, no ambiguity.
    mutating func setKeyboardKey(_ code: Int, for action: BindableAction) {
        // Collect first: removing/replacing entries while
        // iterating the dictionary would trap.
        let stolen = keyboardKeys.keys.filter {
            keyboardKeys[$0] == code && $0 != action.id
        }
        for id in stolen {
            if let other = self.action(id: id) {
                keyboardKeys[id] = other.nativeKeyCode
            }
        }
        keyboardKeys[action.id] = code
    }

    /// Bind a controller button to an action (nil = unbind). The
    /// button is stolen from any other action that had it.
    mutating func setControllerButton(_ button: ControllerButton?, for action: BindableAction) {
        if let button {
            let stolen = controllerButtons.keys.filter {
                controllerButtons[$0] == button.rawValue && $0 != action.id
            }
            for id in stolen { controllerButtons.removeValue(forKey: id) }
            controllerButtons[action.id] = button.rawValue
        } else {
            controllerButtons.removeValue(forKey: action.id)
        }
    }

    /// Reset one action to its defaults (native key, default
    /// controller button or none).
    mutating func reset(action: BindableAction) {
        keyboardKeys[action.id] = action.nativeKeyCode
        if let button = action.gameAction.button,
           let controller = Self.defaultControllerButton(for: button) {
            controllerButtons[action.id] = controller.rawValue
        } else {
            controllerButtons.removeValue(forKey: action.id)
        }
    }

    mutating func addCustomKey(_ code: Int) {
        guard !customKeys.contains(where: { $0.keyCode == code }) else { return }
        customKeys.append(CustomKey(keyCode: code, showOnPad: true))
        keyboardKeys["key_\(code)"] = code
    }

    /// Add a key the build-85 detector found in the game's plugins,
    /// marked with the plugin it came from. A key already present
    /// is never added twice and never re-marked — a hand-added key
    /// stays hand-added.
    mutating func addAutoDetectedKey(_ code: Int, plugin: String) {
        guard !customKeys.contains(where: { $0.keyCode == code }) else { return }
        customKeys.append(CustomKey(keyCode: code, showOnPad: true, sourcePlugin: plugin))
        keyboardKeys["key_\(code)"] = code
    }

    mutating func removeCustomKey(_ code: Int) {
        customKeys.removeAll { $0.keyCode == code }
        keyboardKeys.removeValue(forKey: "key_\(code)")
        controllerButtons.removeValue(forKey: "key_\(code)")
    }

    // MARK: - Display

    /// "A", "T", "Space", "Return", "Esc", "↑", "PgUp", …
    static func keyLabel(for code: Int) -> String {
        switch code {
        case 32: return "Space"
        case 13: return "Return"
        case 27: return "Esc"
        case 16: return "Shift"
        case 37: return "←"
        case 38: return "↑"
        case 39: return "→"
        case 40: return "↓"
        case 33: return "PgUp"
        case 34: return "PgDn"
        case 8: return "⌫"
        case 48...57, 65...90:
            return String(UnicodeScalar(UInt8(code)))
        default:
            return "Key \(code)"
        }
    }
}

private extension GameAction {
    /// The standard button this action is, if it is one.
    var button: GameInputButton? {
        if case .button(let b) = self { return b }
        return nil
    }
}

/// Per-game persistence for KeyBindings. One JSON blob per game
/// folder in UserDefaults — the same per-game keying the play-time
/// counter uses. A game with no saved blob gets defaults.
enum KeyBindingsStore {
    private static func key(for folderName: String) -> String {
        "keybindings.v1.\(folderName)"
    }

    static func bindings(for folderName: String) -> KeyBindings {
        let d = UserDefaults.standard
        let result: KeyBindings
        if let data = d.data(forKey: key(for: folderName)),
           let decoded = try? JSONDecoder().decode(KeyBindings.self, from: data) {
            // Fill in anything a newer build added (new standard
            // actions) instead of dropping the user's saved
            // bindings. Build 87: custom keys are NOT merged in —
            // the old merge appended the four hardcoded defaults
            // (A/W/P/T) to every game, so every game showed those
            // keys. A game's custom keys are exactly its saved
            // ones (detected from its own plugins, or added by
            // hand).
            var merged = decoded
            let defaults = KeyBindings.defaults()
            for (id, code) in defaults.keyboardKeys where merged.keyboardKeys[id] == nil {
                merged.keyboardKeys[id] = code
            }
            for (id, button) in defaults.controllerButtons where merged.controllerButtons[id] == nil {
                merged.controllerButtons[id] = button
            }
            result = merged
        } else {
            result = .defaults()
        }
        // Build 87: one-time per-game migration — the first time a
        // game's keybinds load, run the detector in the background
        // and save the keys that game's own plugins bind, so games
        // imported before build 87 get their own keys instead of
        // the old four defaults. The flag (set by detectAndApply
        // when it runs) means a game with no extra keys is not
        // re-scanned on every load; the in-flight set means the
        // background run is scheduled once even though bindings()
        // is called from several places. The run is async — a game
        // with hundreds of plugins takes a moment to scan — so the
        // keys appear on the next load, not this one. Detection
        // needs a GameInfo, and only rootURL (from the folder name)
        // and folderName are read on that path; title and engine
        // are unused there, so a minimal one is built here.
        scheduleDetectionIfNeeded(for: folderName)
        return result
    }

    /// The custom key codes actually saved for this game (empty
    /// when there is no saved blob). Build 87: the detector
    /// compares against these — never against the merged view —
    /// so a detected key is saved even when an old default used
    /// to make it look already present.
    static func savedCustomKeyCodes(for folderName: String) -> Set<Int> {
        guard let data = UserDefaults.standard.data(forKey: key(for: folderName)),
              let decoded = try? JSONDecoder().decode(KeyBindings.self, from: data) else {
            return []
        }
        return Set(decoded.customKeys.map { $0.keyCode })
    }

    /// Build 87: whether the key detector has run-and-saved for
    /// this game. Stored alongside the keybinds blob (a separate
    /// UserDefaults key, not inside the blob, so an old blob
    /// decodes exactly as before). A game with no extra keys
    /// still gets the flag, so it is not re-scanned on every
    /// load. The manual "Detect game keys" button calls
    /// detectAndApply directly, so it still re-runs on demand
    /// even when the flag is set.
    private static func detectionKey(for folderName: String) -> String {
        "keybindings.detected.v1.\(folderName)"
    }

    static func isDetectionDone(for folderName: String) -> Bool {
        UserDefaults.standard.bool(forKey: detectionKey(for: folderName))
    }

    static func markDetectionDone(for folderName: String) {
        UserDefaults.standard.set(true, forKey: detectionKey(for: folderName))
    }

    /// Serial queue guarding detectionInFlight, so the background
    /// run is scheduled once per game even though bindings() is
    /// called from several places (and from any thread).
    private static let detectionQueue = DispatchQueue(label: "keybindings.detection")
    private static var detectionInFlight: Set<String> = []

    private static func scheduleDetectionIfNeeded(for folderName: String) {
        guard !isDetectionDone(for: folderName) else { return }
        detectionQueue.sync {
            guard !detectionInFlight.contains(folderName) else { return }
            detectionInFlight.insert(folderName)
            let game = GameInfo(folderName: folderName, title: folderName, engine: .unknown)
            Task.detached {
                KeybindDetector.detectAndApply(game: game)
                detectionQueue.async {
                    detectionInFlight.remove(folderName)
                }
            }
        }
    }

    static func save(_ bindings: KeyBindings, for folderName: String) {
        if let data = try? JSONEncoder().encode(bindings) {
            UserDefaults.standard.set(data, forKey: key(for: folderName))
        }
    }

    static func reset(for folderName: String) {
        UserDefaults.standard.removeObject(forKey: key(for: folderName))
    }
}
