import Foundation
import SwiftUI

/// The visual layout of the on-screen gamepad (build 28): where
/// every button sits, how big it is, and what it looks like.
///
/// This is deliberately SEPARATE from KeyBindings. The bindings
/// say what a button SENDS (the action — shared by the list
/// editor in KeybindsView and the visual editor here, so the two
/// editors can never disagree about what a button does); the
/// layout only says where the button IS and how it LOOKS. A layout
/// entry points at an action by its BindableAction id ("ok",
/// "cancel", "menu", "shift", "pageUp", "pageDown", "key_84", …)
/// and has its own UUID, so several buttons may send the same
/// action — exactly like RPGPlayer, where you can add two buttons
/// mapped to the same key.
///
/// Positions are fractions of the player view (0...1), so a layout
/// survives rotation and different screen sizes. The D-pad is one
/// layout item ("dpad") — the whole plate drags as a unit, and it
/// can be restyled but never deleted (it always sends the arrow
/// keys).
enum PadButtonColor: String, CaseIterable, Codable {
    case `default`, red, orange, yellow, green, blue, purple, pink

    var name: String {
        switch self {
        case .default: return "Default"
        case .red: return "Red"
        case .orange: return "Orange"
        case .yellow: return "Yellow"
        case .green: return "Green"
        case .blue: return "Blue"
        case .purple: return "Purple"
        case .pink: return "Pink"
        }
    }

    /// The tint laid over the frosted glass. Default keeps build
    /// 26's plain frosted look (no tint at all).
    var tint: Color {
        switch self {
        case .default: return .clear
        case .red: return .red
        case .orange: return .orange
        case .yellow: return .yellow
        case .green: return .green
        case .blue: return .blue
        case .purple: return .purple
        case .pink: return .pink
        }
    }

    /// Border colour for the tinted look; default keeps the plain
    /// white border from build 26.
    var border: Color {
        switch self {
        case .default: return .white.opacity(0.3)
        default: return tint.opacity(0.65)
        }
    }
}

enum PadButtonShape: String, CaseIterable, Codable {
    case circle, square

    var name: String {
        switch self {
        case .circle: return "Circle"
        case .square: return "Square"
        }
    }
}

/// How one button looks. The frosted Apple-style glass from build
/// 26 is the base; colour tints it, shape rounds it, 3D raises it.
struct PadButtonStyle: Codable, Equatable {
    var color: PadButtonColor = .default
    var shape: PadButtonShape = .circle
    /// A raised look: a white top gradient and a stronger shadow.
    var threeD: Bool = false
    /// Button diameter in points, before the pad-size setting.
    var size: CGFloat = 56
}

/// One button on the pad: what it sends (actionId) + where it is
/// + how it looks. `id` is a UUID so the same action can appear
/// on several buttons; `actionId` is the BindableAction id.
struct PadButtonLayout: Codable, Equatable, Identifiable {
    var id: UUID
    /// "dpad", "ok", "cancel", "menu", "shift", "pageUp",
    /// "pageDown", or "key_<code>".
    var actionId: String
    /// Centre position, as a fraction of the player view.
    var x: CGFloat
    var y: CGFloat
    var style: PadButtonStyle

    var isDPad: Bool { actionId == "dpad" }
}

struct PadLayout: Codable, Equatable {
    var buttons: [PadButtonLayout]

    func entry(id: UUID) -> PadButtonLayout? {
        buttons.first { $0.id == id }
    }

    func entries(for actionId: String) -> [PadButtonLayout] {
        buttons.filter { $0.actionId == actionId }
    }

    /// The label a pad button shows: the key it sends, in the
    /// RPGPlayer style — "Enter", "Escape", "Shift", "S" — not
    /// the action name ("OK"). The D-pad shows chevrons, not a
    /// label, so it has no label here.
    static func padLabel(for action: BindableAction) -> String {
        switch action.nativeKeyCode {
        case 13: return "Enter"
        case 27: return "Escape"
        case 16: return "Shift"
        case 32: return "Space"
        case 9: return "Tab"
        case 8: return "⌫"
        case 33: return "PgUp"
        case 34: return "PgDn"
        case 37: return "←"
        case 38: return "↑"
        case 39: return "→"
        case 40: return "↓"
        default: return KeyBindings.keyLabel(for: action.nativeKeyCode)
        }
    }
}

/// Per-game persistence for PadLayout. One JSON blob per game
/// folder in UserDefaults — the same per-game keying KeyBindings
/// uses. A game with no saved blob gets the default layout, which
/// reproduces build 26's pad exactly (D-pad bottom-left, Menu /
/// custom keys / Cancel / OK bottom-right), so nothing moves for
/// existing users until they open the visual editor.
enum PadLayoutStore {
    private static func key(for folderName: String) -> String {
        "padlayout.v1.\(folderName)"
    }

    /// The default layout for a game's bindings: the D-pad, Menu,
    /// Cancel and OK in build 26's spots, plus one button per
    /// custom key the user chose to show on the pad, in a row
    /// above the A/B cluster. Shift / Page Up / Page Down have no
    /// pad button by default (build 26 didn't show them either) —
    /// they can be added from the visual editor's + button.
    static func defaults(for bindings: KeyBindings) -> PadLayout {
        var buttons: [PadButtonLayout] = [
            PadButtonLayout(id: UUID(), actionId: "dpad", x: 0.13, y: 0.74,
                            style: PadButtonStyle(size: 190)),
            PadButtonLayout(id: UUID(), actionId: "menu", x: 0.93, y: 0.60,
                            style: PadButtonStyle(size: 44)),
            PadButtonLayout(id: UUID(), actionId: "cancel", x: 0.845, y: 0.85,
                            style: PadButtonStyle(size: 56)),
            PadButtonLayout(id: UUID(), actionId: "ok", x: 0.925, y: 0.85,
                            style: PadButtonStyle(size: 68)),
        ]
        let shown = bindings.customKeys.filter { $0.showOnPad }
        for (index, custom) in shown.enumerated() {
            // A row above the A/B cluster, right-aligned, ~48pt
            // apart (about 0.055 of a landscape phone's width).
            let x = 0.88 - CGFloat(shown.count - 1 - index) * 0.055
            buttons.append(PadButtonLayout(
                id: UUID(), actionId: "key_\(custom.keyCode)", x: x, y: 0.70,
                style: PadButtonStyle(size: 40)
            ))
        }
        return PadLayout(buttons: buttons)
    }

    /// Load the layout, synced to the current bindings: standard
    /// buttons that are missing are restored, buttons for custom
    /// keys that are gone or hidden are dropped. A layout that was
    /// saved before this build (there is none — layouts are new
    /// in build 28) would fall back to defaults.
    static func layout(for folderName: String, bindings: KeyBindings) -> PadLayout {
        let d = UserDefaults.standard
        guard let data = d.data(forKey: key(for: folderName)),
              let decoded = try? JSONDecoder().decode(PadLayout.self, from: data) else {
            return defaults(for: bindings)
        }
        return synced(decoded, with: bindings)
    }

    static func save(_ layout: PadLayout, for folderName: String) {
        if let data = try? JSONEncoder().encode(layout) {
            UserDefaults.standard.set(data, forKey: key(for: folderName))
        }
    }

    static func reset(for folderName: String) {
        UserDefaults.standard.removeObject(forKey: key(for: folderName))
    }

    /// Bring a layout in line with the current bindings — called
    /// when the list editor changes which custom keys exist or
    /// show on the pad, and when the player opens (so a Settings
    /// edit made with no game open still lands).
    ///
    /// - One button is added for each custom key with showOnPad
    ///   that has none, at a free spot near the custom row.
    /// - Buttons for custom keys that no longer exist, or whose
    ///   showOnPad was turned off, are removed.
    /// - Standard buttons and the D-pad are never touched by the
    ///   sync: a button the user deleted in the visual editor
    ///   stays deleted until they add it back (or Reset the
    ///   layout) — restoring it here would make Delete look
    ///   broken. Fresh layouts get the standard buttons from
    ///   `defaults`, and Reset restores them.
    static func synced(_ layout: PadLayout, with bindings: KeyBindings) -> PadLayout {
        var buttons = layout.buttons
        for custom in bindings.customKeys where custom.showOnPad {
            let actionId = "key_\(custom.keyCode)"
            if !buttons.contains(where: { $0.actionId == actionId }) {
                let spot = freeSpot(in: PadLayout(buttons: buttons), preferred: CGPoint(x: 0.88, y: 0.70))
                buttons.append(PadButtonLayout(
                    id: UUID(), actionId: actionId, x: spot.x, y: spot.y,
                    style: PadButtonStyle(size: 40)
                ))
            }
        }
        buttons.removeAll { entry in
            guard entry.actionId.hasPrefix("key_"),
                  let code = Int(entry.actionId.dropFirst(4)) else { return false }
            guard let custom = bindings.customKeys.first(where: { $0.keyCode == code }) else { return true }
            return !custom.showOnPad
        }
        return PadLayout(buttons: buttons)
    }

    /// A free spot for a new button, near `preferred` (fractions
    /// of the player view). Tries the preferred spot, then a grid
    /// of candidates across the lower half of the screen, and
    /// takes the first whose centre is at least 80pt from every
    /// existing button's centre (at the given view size). Falls
    /// back to the preferred spot when the screen is crowded.
    static func freeSpot(in layout: PadLayout, preferred: CGPoint, viewSize: CGSize = CGSize(width: 800, height: 400)) -> CGPoint {
        let minDistance: CGFloat = 80
        func isFree(_ point: CGPoint) -> Bool {
            layout.buttons.allSatisfy { entry in
                let dx = (entry.x - point.x) * viewSize.width
                let dy = (entry.y - point.y) * viewSize.height
                return (dx * dx + dy * dy).squareRoot() >= minDistance
            }
        }
        if isFree(preferred) { return preferred }
        // Candidates: a coarse grid over the lower two-thirds.
        for y in stride(from: 0.55, through: 0.9, by: 0.1) {
            for x in stride(from: 0.5, through: 0.95, by: 0.05) {
                let candidate = CGPoint(x: x, y: y)
                if isFree(candidate) { return candidate }
            }
        }
        for y in stride(from: 0.2, through: 0.9, by: 0.1) {
            for x in stride(from: 0.1, through: 0.95, by: 0.05) {
                let candidate = CGPoint(x: x, y: y)
                if isFree(candidate) { return candidate }
            }
        }
        return preferred
    }

    /// Clamp a dragged position so the button stays on screen.
    static func clamped(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, 0.04), 0.96), y: min(max(point.y, 0.08), 0.95))
    }
}
