import Foundation

/// One key a game's plugins bind, found by static text search
/// (build 85).
///
/// The gamepad buttons come from the keybinds the user sets by
/// hand; the extra keys a game uses (A/W/P/T in one game) are defined
/// in its plugins, so this detector reads them and the app adds
/// them as custom keys with showOnPad = true — the first time the
/// user turns on the gamepad the game's keys are already there.
struct DetectedKey: Equatable {
    let keyCode: Int
    /// What the key does — the keyMapper action name, or the key
    /// itself for a parameter-derived key.
    let actionName: String
    /// The plugin the key came from.
    let pluginName: String
    enum Source {
        /// From a plugin parameter (e.g. YEP_ButtonCommonEvents
        /// "Key A" = common-event id).
        case parameter
        /// From an `Input.keyMapper[code] = 'name'` assignment.
        case code
    }
    let source: Source
}

/// What one detection run found. `detected` is every key the
/// game's plugins bind; `added` is the subset that was newly put
/// on the pad (the rest were already custom keys).
struct KeybindDetectionReport {
    let detected: [DetectedKey]
    let added: [DetectedKey]
    let alreadyOnPad: [DetectedKey]
    let scannedPlugins: Int

    static let empty = KeybindDetectionReport(
        detected: [], added: [], alreadyOnPad: [], scannedPlugins: 0
    )

    var isEmpty: Bool { detected.isEmpty }
}

/// Auto-detect a game's key binds from its plugins (build 85).
///
/// Two sources, both static text — the detector never runs game
/// code, so anything bound inside obfuscated or dynamically
/// generated plugin code is missed (honest limit, stated in the
/// keybind editor as well as here):
///
///   1. Plugin parameters (authoritative). A parameter whose name
///      is "Key X" (e.g. YEP_ButtonCommonEvents "Key A") names the
///      key in the NAME and the value says whether it is bound
///      (a common-event id; 0 means unbound). A parameter named
///      just "Key" / "keyCode" / "Button" names the key in the
///      VALUE (a letter, a digit, or a key-code number).
///   2. `Input.keyMapper[code] = 'name'` assignments in plugin
///      code. Kept only when the assignment is unconditional (no
///      `if` before it on the same line) AND the action name is
///      confirmed by a literal `Input.isTriggered('name')` /
///      `Input.isPressed('name')` check somewhere in the game's
///      enabled plugins. Both guards matter: YEP_ButtonCommonEvents
///      alone writes ~70 conditional assignments (`if
///      (Yanfly.Param.BCEList['w'] !== 0) Input.keyMapper[87] =
///      'w'`) — without the guards the detector would add every
///      letter, digit, numpad key and punctuation mark; and the
///      confirmation guard is what the brief asks for (a mapped
///      name nothing ever listens for is dead config).
///
/// Engine defaults are never detected — arrows, Z/Enter (OK),
/// X/Escape (Cancel), Shift, Ctrl, Space, PageUp/PageDown,
/// Escape (Menu) are already on the pad as the D-pad, OK, Cancel
/// and Menu. Only the extra keys get buttons. First plugin wins
/// per key code; a key already among the user's custom keys is
/// never added twice.
enum KeybindDetector {

    /// Key codes the engine already maps — already on the pad.
    private static let defaultKeyCodes: Set<Int> = [
        37, 38, 39, 40, // arrows
        13, 90,         // Enter, Z (OK)
        88, 27,         // X, Esc (Cancel / Menu)
        16, 17,         // Shift, Ctrl
        32,             // Space (OK)
        33, 34          // PageUp, PageDown
    ]

    /// Action names the engine already maps — a plugin mapping
    /// one of these is remapping a default, not adding a key.
    private static let defaultActionNames: Set<String> = [
        "ok", "cancel", "shift", "menu", "pageup", "pagedown",
        "up", "down", "left", "right", "tab", "escape", "control",
        "debug", "enter", "space", "keyshift",
        "dirleft", "dirup", "dirright", "dirdown"
    ]

    /// Key codes a bare number is allowed to mean. A parameter
    /// value of "270" is a common-event id, not a key — a number
    /// outside this set is never a key.
    private static let plausibleKeyCodes: Set<Int> = {
        var set: Set<Int> = [8, 9, 13, 16, 17, 18, 19, 20, 27, 32, 33, 34, 35, 36, 37, 38, 39, 40, 45, 46, 144]
        set.formUnion(48...57)   // digits
        set.formUnion(65...90)   // letters
        set.formUnion(96...123)  // numpad + F1–F12
        set.formUnion([186, 187, 188, 189, 190, 191, 192, 219, 220, 221, 222])
        return set
    }()

    /// Parameter values that mean "not bound" (a common-event id
    /// of 0, an empty value, an explicit off). A value of "0"
    /// never means the digit-zero key — that key is named in the
    /// parameter name ("Key 0"), never as a bare value.
    private static let unboundValues: Set<String> = ["", "0", "false", "none", "off", "no"]

    /// Parameter names whose VALUE is the key (a letter, a digit,
    /// or a key-code number). Deliberately tight: a name like
    /// "buttonWidth" or "nBackLogButtonDown" contains "button"
    /// but is a dimension / an index, not a key.
    private static let genericKeyParamNames: Set<String> = [
        "key", "keycode", "key_code", "button", "hotkey",
        "shortcut", "shortcutkey"
    ]

    private static let keyMapperPattern = try? NSRegularExpression(
        pattern: #"Input\.keyMapper\s*\[\s*(\d+)\s*\]\s*=\s*['"]([^'"]+)['"]"#,
        options: []
    )
    private static let isTriggeredPattern = try? NSRegularExpression(
        pattern: #"Input\.is(?:Triggered|Pressed)\s*\(\s*['"]([^'"]+)['"]\s*\)"#,
        options: []
    )
    private static let keyParamNamePattern = try? NSRegularExpression(
        pattern: #"^key\s+(.+)$"#,
        options: [.caseInsensitive]
    )
    private static let ifPattern = try? NSRegularExpression(
        pattern: #"\bif\b"#,
        options: []
    )

    // MARK: - Detect

    /// Scan the game's enabled plugins and return the extra keys
    /// they bind. Never throws and never fails an import: on any
    /// failure it logs and returns an empty report.
    static func detect(game: GameInfo) -> KeybindDetectionReport {
        guard case .loaded(let entries) = PluginManager.load(game: game) else {
            DebugLog.log("keybind detect game=\"\(game.folderName)\": no plugins.js — nothing to detect")
            return .empty
        }
        let enabled = entries.filter { $0.status }

        // Pass 1: strip every enabled plugin once (comments out,
        // strings kept — the compat checker's own strip, so a
        // keyMapper assignment mentioned in a comment or help text
        // never counts) and collect the action names something in
        // the game actually listens for.
        var stripped: [String: String] = [:]
        var confirmed: Set<String> = []
        var scanned = 0
        for entry in enabled {
            guard let source = PluginCompatibilityChecker.pluginSource(for: entry.name, game: game) else {
                continue
            }
            scanned += 1
            let text = PluginCompatibilityChecker.strip(source, keepStrings: true)
            stripped[entry.name] = text
            if let regex = isTriggeredPattern {
                let range = NSRange(text.startIndex..., in: text)
                for match in regex.matches(in: text, range: range) where match.numberOfRanges > 1 {
                    if let nameRange = Range(match.range(at: 1), in: text) {
                        confirmed.insert(String(text[nameRange]).lowercased())
                    }
                }
            }
        }

        // Pass 2a: parameters (authoritative — a bound "Key X"
        // parameter IS the binding, no confirmation needed).
        var found: [Int: DetectedKey] = [:]
        for entry in enabled {
            for (name, value) in entry.parameters {
                guard let key = keyFromParameter(name: name, value: value) else { continue }
                guard !defaultKeyCodes.contains(key.keyCode) else { continue }
                if found[key.keyCode] == nil {
                    found[key.keyCode] = DetectedKey(
                        keyCode: key.keyCode, actionName: key.actionName,
                        pluginName: entry.name, source: .parameter
                    )
                }
            }
        }

        // Pass 2b: keyMapper assignments in code — unconditional
        // AND confirmed only (see the header: both guards kill
        // the YEP_ButtonCommonEvents conditional flood).
        if let regex = keyMapperPattern {
            for entry in enabled {
                guard let text = stripped[entry.name] else { continue }
                let range = NSRange(text.startIndex..., in: text)
                for match in regex.matches(in: text, range: range) where match.numberOfRanges > 2 {
                    guard let codeRange = Range(match.range(at: 1), in: text),
                          let nameRange = Range(match.range(at: 2), in: text),
                          let code = Int(String(text[codeRange])) else { continue }
                    let actionName = String(text[nameRange])
                    guard !defaultKeyCodes.contains(code),
                          !defaultActionNames.contains(actionName.lowercased()),
                          confirmed.contains(actionName.lowercased()),
                          isUnconditional(text, matchStart: match.range.location) else { continue }
                    if found[code] == nil {
                        found[code] = DetectedKey(
                            keyCode: code, actionName: actionName,
                            pluginName: entry.name, source: .code
                        )
                    }
                }
            }
        }

        let detected = found.values.sorted { $0.keyCode < $1.keyCode }
        if detected.isEmpty {
            DebugLog.log("keybind detect game=\"\(game.folderName)\": scanned \(scanned) plugin(s), no extra keys found")
        } else {
            let list = detected.map {
                "\(KeyBindings.keyLabel(for: $0.keyCode)) '\($0.actionName)' from \($0.pluginName)"
            }.joined(separator: ", ")
            DebugLog.log("keybind detect game=\"\(game.folderName)\": scanned \(scanned) plugin(s), found \(detected.count) key(s): \(list)")
        }
        return KeybindDetectionReport(
            detected: detected, added: [], alreadyOnPad: [], scannedPlugins: scanned
        )
    }

    // MARK: - Detect + apply

    /// Detect and put any new keys on the gamepad as custom keys
    /// with showOnPad = true, marked with the plugin they came
    /// from. A key already among the user's custom keys is left
    /// exactly as it is — never added twice, never re-marked.
    @discardableResult
    static func detectAndApply(game: GameInfo) -> KeybindDetectionReport {
        let report = detect(game: game)
        // Build 87: detection has run for this game now, even when
        // it found nothing — record that, so the one-time migration
        // does not re-scan a game with no extra keys on every load.
        // (The manual "Detect game keys" button calls this directly,
        // so it still re-runs on demand; the import path calls it
        // too, so a freshly imported game never re-runs the
        // migration either.)
        KeyBindingsStore.markDetectionDone(for: game.folderName)
        guard !report.detected.isEmpty else { return report }
        var bindings = KeyBindingsStore.bindings(for: game.folderName)
        var added: [DetectedKey] = []
        var already: [DetectedKey] = []
        // Build 87: compare against the SAVED custom keys only —
        // never against merged defaults. Under build 85 the merge
        // made every detected key look already present, so keys
        // were never saved for games like this one.
        let savedCodes = KeyBindingsStore.savedCustomKeyCodes(for: game.folderName)
        for key in report.detected {
            if savedCodes.contains(key.keyCode) {
                already.append(key)
            } else {
                bindings.addAutoDetectedKey(key.keyCode, plugin: key.pluginName)
                added.append(key)
            }
        }
        if !added.isEmpty {
            KeyBindingsStore.save(bindings, for: game.folderName)
            let list = added.map { KeyBindings.keyLabel(for: $0.keyCode) }.joined(separator: ", ")
            DebugLog.log("keybind detect game=\"\(game.folderName)\": added \(added.count) key(s) to the gamepad: \(list)")
        }
        if !already.isEmpty {
            let list = already.map { KeyBindings.keyLabel(for: $0.keyCode) }.joined(separator: ", ")
            DebugLog.log("keybind detect game=\"\(game.folderName)\": \(already.count) key(s) already on the pad: \(list)")
        }
        return KeybindDetectionReport(
            detected: report.detected, added: added,
            alreadyOnPad: already, scannedPlugins: report.scannedPlugins
        )
    }

    // MARK: - Parameters

    /// The key a plugin parameter binds, or nil when it binds
    /// none. Two shapes:
    ///   - Name-based: "Key X" — the key is in the NAME ("Key A",
    ///     "Key P", "Key Space (OK)", "Key NumPad 0"), the value
    ///     only says whether it is bound (a common-event id; 0
    ///     means unbound). A parenthetical suffix ("(OK)",
    ///     "(PageDown)") is part of the editor's label, not the
    ///     key — it is stripped before the name is mapped.
    ///   - Value-based: a parameter named just "Key" / "keyCode" /
    ///     "Button" (or ending in "_key" / " key") — the key is in
    ///     the VALUE (a letter, a digit, or a key-code number).
    private static func keyFromParameter(name: String, value: String) -> (keyCode: Int, actionName: String)? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerName = trimmedName.lowercased()
        // Name-based: "Key X".
        if let regex = keyParamNamePattern,
           let match = regex.firstMatch(in: lowerName, range: NSRange(lowerName.startIndex..., in: lowerName)),
           match.numberOfRanges > 1,
           let keyRange = Range(match.range(at: 1), in: lowerName) {
            // The regex ran on the lowercased name, so the key
            // part is lowercased too — the name map below is
            // case-insensitive, so that is fine.
            var keyPart = String(lowerName[keyRange])
            if let paren = keyPart.firstIndex(of: "(") {
                keyPart = String(keyPart[..<paren]).trimmingCharacters(in: .whitespaces)
            }
            guard let code = code(forKeyName: keyPart),
                  !unboundValues.contains(value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
                return nil
            }
            return (code, keyPart)
        }
        // Value-based: a generic key parameter.
        guard genericKeyParamNames.contains(lowerName)
              || lowerName.hasSuffix("_key") || lowerName.hasSuffix(" key") else {
            return nil
        }
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if unboundValues.contains(trimmedValue.lowercased()) { return nil }
        if trimmedValue.count == 1, let scalar = trimmedValue.unicodeScalars.first {
            if scalar.value >= 65 && scalar.value <= 90 { return (Int(scalar.value), trimmedValue) }
            if scalar.value >= 97 && scalar.value <= 122 { return (Int(scalar.value) - 32, trimmedValue) }
            if scalar.value >= 48 && scalar.value <= 57 { return (Int(scalar.value), trimmedValue) }
            return nil
        }
        if let number = Int(trimmedValue), plausibleKeyCodes.contains(number) {
            return (number, trimmedValue)
        }
        if let code = code(forKeyName: trimmedValue) {
            return (code, trimmedValue)
        }
        return nil
    }

    /// A key name ("A", "Space", "NumPad 0", "Tilde") to its
    /// keyCode, or nil when it is not a key the pad can send.
    /// Single letters and digits are handled here too (the
    /// parameter name map is case-insensitive).
    private static func code(forKeyName name: String) -> Int? {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.count == 1, let scalar = lower.unicodeScalars.first {
            if scalar.value >= 97 && scalar.value <= 122 { return Int(scalar.value) - 32 }
            if scalar.value >= 48 && scalar.value <= 57 { return Int(scalar.value) }
            return nil
        }
        switch lower {
        case "space": return 32
        case "enter": return 13
        case "shift": return 16
        case "ctrl", "control": return 17
        case "alt": return 18
        case "esc", "escape": return 27
        case "tab": return 9
        case "backspace": return 8
        case "delete", "del": return 46
        case "insert", "ins": return 45
        case "home": return 36
        case "end": return 35
        case "page up", "pageup": return 33
        case "page down", "pagedown": return 34
        case "up": return 38
        case "down": return 40
        case "left": return 37
        case "right": return 39
        case "tilde", "~": return 192
        case "minus", "-": return 189
        case "equal", "=": return 187
        case "semicolon", ";": return 186
        case "quote", "'": return 222
        case "comma", ",": return 188
        case "period", ".": return 190
        case "slash", "/": return 191
        case "backslash", "\\": return 220
        case "forebrack", "[": return 219
        case "backbrack", "]": return 221
        case "foreslash": return 191
        case "num0", "numpad 0": return 96
        case "num1", "numpad 1": return 97
        case "num2", "numpad 2": return 98
        case "num3", "numpad 3": return 99
        case "num4", "numpad 4": return 100
        case "num5", "numpad 5": return 101
        case "num6", "numpad 6": return 102
        case "num7", "numpad 7": return 103
        case "num8", "numpad 8": return 104
        case "num9", "numpad 9": return 105
        case "numtimes", "numpad *": return 106
        case "numplus", "numpad +": return 107
        case "numminus", "numpad -": return 109
        case "numperiod", "numpad .": return 110
        case "numdivide", "numpad /": return 111
        default: return nil
        }
    }

    // MARK: - Code scan

    /// True when the keyMapper assignment at `matchStart` (a UTF-16
    /// offset into `text`) is unconditional — nothing on the same
    /// line before it is an `if`. `if (param !== 0)
    /// Input.keyMapper[87] = 'w'` is conditional (the key only
    /// exists when the parameter is set); a bare
    /// `Input.keyMapper[65] = 'a';` at line start is not.
    private static func isUnconditional(_ text: String, matchStart: Int) -> Bool {
        guard let regex = ifPattern else { return true }
        let nsText = text as NSString
        let searchLength = min(matchStart, nsText.length)
        let newline = nsText.range(of: "\n", options: .backwards, range: NSRange(location: 0, length: searchLength))
        let lineStart = newline.location == NSNotFound ? 0 : newline.location + 1
        let beforeRange = NSRange(location: lineStart, length: max(0, matchStart - lineStart))
        return regex.firstMatch(in: text, range: beforeRange) == nil
    }
}
