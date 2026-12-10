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
/// action — you can add two buttons
/// mapped to the same key.
///
/// Positions are fractions of the player view (0...1), so a layout
/// survives rotation and different screen sizes. The D-pad is one
/// layout item ("dpad") — the whole plate drags as a unit, and it
/// can be restyled but never deleted (it always sends the arrow
/// keys).
enum PadButtonColor: String, CaseIterable, Codable {
    case `default`, red, orange, yellow, green, blue, grey, pink

    var name: String {
        switch self {
        case .default: return "Default"
        case .red: return "Red"
        case .orange: return "Orange"
        case .yellow: return "Yellow"
        case .green: return "Green"
        case .blue: return "Blue"
        case .grey: return "Grey"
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
        case .grey: return Color(red: 0.227, green: 0.227, blue: 0.235)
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

    /// The label a pad button shows: the key it sends, by key
    /// name — "Enter", "Escape", "Shift", "S" — not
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
///
/// Build 83: positions are derived from the buttons' REAL
/// diameters (style.size × the pad-size scale), not from fixed
/// fractions — the old fixed 0.055 spacing let the A/W/P/T keys
/// overlap once the scale grew, and the D-pad (190pt) hung off
/// the left edge at scale 1.4. Every position below is computed
/// in points at a view size and then stored as a fraction, so a
/// layout stays correct at any scale and on any screen.
enum PadLayoutStore {
    private static func key(for folderName: String) -> String {
        "padlayout.v1.\(folderName)"
    }

    /// Reference player-view size used when the real size is not
    /// known yet (PlayerView init / Reset). The real landscape
    /// phone is wider and taller than this, so fractions derived
    /// here stay on-screen there: point distances only grow with
    /// a wider/taller view.
    static let referenceViewSize = CGSize(width: 800, height: 400)

    /// Gap kept between neighbouring buttons, and between a
    /// button and a screen edge, in the default layout.
    private static let layoutGap: CGFloat = 8

    /// The default layout for a game's bindings: the D-pad, Menu,
    /// Cancel and OK in build 26's spots, plus one button per
    /// custom key the user chose to show on the pad, in a row
    /// above the A/B cluster. Shift / Page Up / Page Down have no
    /// pad button by default (build 26 didn't show them either) —
    /// they can be added from the visual editor's + button.
    ///
    /// Positions come from `repositioned`, so they are derived
    /// from the real button diameters at `scale`: at scale 1.0
    /// this reproduces the old spots; at 1.4 the D-pad, the
    /// custom-key row and the Cancel/OK pair are all re-spaced
    /// and still fully on-screen with gaps.
    static func defaults(for bindings: KeyBindings, scale: CGFloat = 1.0, viewSize: CGSize = referenceViewSize) -> PadLayout {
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
        for custom in bindings.customKeys.filter({ $0.showOnPad }) {
            buttons.append(PadButtonLayout(
                id: UUID(), actionId: "key_\(custom.keyCode)", x: 0.88, y: 0.70,
                style: PadButtonStyle(size: 40)
            ))
        }
        // The x/y above are placeholders — repositioned derives
        // the real positions from the diameters.
        return repositioned(buttons, scale: scale, viewSize: viewSize)
    }

    /// Load the layout, synced to the current bindings: standard
    /// buttons that are missing are restored, buttons for custom
    /// keys that are gone or hidden are dropped. A layout that was
    /// saved before this build (there is none — layouts are new
    /// in build 28) would fall back to defaults.
    ///
    /// Build 83: a saved layout that overlaps or hangs off-screen
    /// (Jose's current one does both — A/W/P/T merged, X/Enter
    /// merged, D-pad cut off) is re-derived on load instead of
    /// silently kept: positions only, each button keeps its style
    /// and action.
    static func layout(for folderName: String, bindings: KeyBindings, scale: CGFloat = 1.0, viewSize: CGSize = referenceViewSize) -> PadLayout {
        let d = UserDefaults.standard
        guard let data = d.data(forKey: key(for: folderName)),
              let decoded = try? JSONDecoder().decode(PadLayout.self, from: data) else {
            return defaults(for: bindings, scale: scale, viewSize: viewSize)
        }
        return repaired(synced(decoded, with: bindings, scale: scale, viewSize: viewSize), scale: scale, viewSize: viewSize)
    }

    static func save(_ layout: PadLayout, for folderName: String) {
        if let data = try? JSONEncoder().encode(layout) {
            UserDefaults.standard.set(data, forKey: key(for: folderName))
        }
    }

    static func reset(for folderName: String) {
        UserDefaults.standard.removeObject(forKey: key(for: folderName))
    }

    /// Return the layout unchanged when it is already fine; when
    /// a button overlaps another or hangs off-screen, re-derive
    /// the positions (styles and actions are kept).
    static func repaired(_ layout: PadLayout, scale: CGFloat, viewSize: CGSize = referenceViewSize) -> PadLayout {
        hasOverlapOrOffScreen(layout, scale: scale, viewSize: viewSize)
            ? repositioned(layout.buttons, scale: scale, viewSize: viewSize)
            : layout
    }

    /// True when any button overlaps another (centre distance
    /// less than the two radii) or hangs off-screen (any part
    /// outside the view). The trigger is actual overlap /
    /// off-screen, not the 8pt gap — a layout the user dragged
    /// tight but valid is left alone.
    static func hasOverlapOrOffScreen(_ layout: PadLayout, scale: CGFloat, viewSize: CGSize) -> Bool {
        let w = viewSize.width, h = viewSize.height
        let discs = layout.buttons.map { entry in
            (x: entry.x * w, y: entry.y * h, r: entry.style.size * scale / 2)
        }
        for disc in discs {
            if disc.x < disc.r || disc.x > w - disc.r
                || disc.y < disc.r || disc.y > h - disc.r {
                return true
            }
        }
        for i in discs.indices {
            for j in (i + 1)..<discs.count {
                let dx = discs[i].x - discs[j].x
                let dy = discs[i].y - discs[j].y
                if (dx * dx + dy * dy).squareRoot() < discs[i].r + discs[j].r {
                    return true
                }
            }
        }
        return false
    }

    /// Assign corrected positions to a button set, by role, from
    /// the buttons' real diameters (style.size × scale) at the
    /// given view size. Every button ends up fully on-screen with
    /// at least an 8pt gap to its neighbours. Styles, actionIds
    /// and ids are kept — only positions change. Used by
    /// `defaults` and by the load-time repair.
    ///
    /// - D-pad: bottom-left, centre at least (radius + 8pt) from
    ///   the left and bottom edges.
    /// - OK: bottom-right, same margin. Cancel: left of OK on the
    ///   same baseline, centres at least (cancel radius + OK
    ///   radius + 8pt) apart.
    /// - Menu: build 26's spot (0.93, 0.60), radius-clamped.
    /// - Everything else (custom keys, duplicates): a row above
    ///   the OK/Cancel baseline, right-to-left, centre-to-centre
    ///   spacing = the two diameters / 2 + 8pt, ending left of
    ///   the menu; it wraps to a row above when it would reach
    ///   the D-pad.
    static func repositioned(_ buttons: [PadButtonLayout], scale: CGFloat, viewSize: CGSize) -> PadLayout {
        let w = viewSize.width, h = viewSize.height
        let gap: CGFloat = 8
        func radius(_ entry: PadButtonLayout) -> CGFloat { entry.style.size * scale / 2 }
        var placed = buttons
        func setPosition(_ entry: PadButtonLayout, _ centre: CGPoint) {
            guard let i = placed.firstIndex(where: { $0.id == entry.id }) else { return }
            placed[i].x = centre.x / w
            placed[i].y = centre.y / h
        }
        // First occurrence of each standard action takes the
        // standard spot; any extra copies join the custom row.
        var dpad: PadButtonLayout?
        var ok: PadButtonLayout?
        var cancel: PadButtonLayout?
        var menu: PadButtonLayout?
        var row: [PadButtonLayout] = []
        for entry in buttons {
            switch entry.actionId {
            case "dpad" where dpad == nil: dpad = entry
            case "ok" where ok == nil: ok = entry
            case "cancel" where cancel == nil: cancel = entry
            case "menu" where menu == nil: menu = entry
            default: row.append(entry)
            }
        }
        // D-pad: bottom-left, fully on-screen.
        var dpadRightEdge: CGFloat = 0
        if let dpad {
            let r = radius(dpad)
            let centre = CGPoint(x: r + gap, y: h - (r + gap))
            setPosition(dpad, centre)
            dpadRightEdge = centre.x + r
        }
        // OK: bottom-right, fully on-screen.
        var okCentre = CGPoint(x: w - gap, y: h - gap)
        var okR: CGFloat = 0
        if let ok {
            okR = radius(ok)
            okCentre = CGPoint(x: w - (okR + gap), y: h - (okR + gap))
            setPosition(ok, okCentre)
        }
        // Cancel: left of OK on the same baseline. When OK is
        // missing, Cancel takes the bottom-right corner itself.
        var anchorY = h
        var anchorR: CGFloat = 0
        if let cancel {
            let r = radius(cancel)
            let centre: CGPoint
            if ok != nil {
                centre = CGPoint(x: okCentre.x - (r + okR + gap), y: okCentre.y)
            } else {
                centre = CGPoint(x: w - (r + gap), y: h - (r + gap))
            }
            setPosition(cancel, centre)
            anchorY = centre.y
            anchorR = max(anchorR, r)
        }
        if ok != nil {
            anchorY = okCentre.y
            anchorR = max(anchorR, okR)
        }
        // Menu: build 26's spot, radius-clamped inside the view.
        var menuCentre = CGPoint(x: 0.93 * w, y: 0.60 * h)
        var menuR: CGFloat = 0
        if let menu {
            menuR = radius(menu)
            menuCentre = CGPoint(
                x: min(max(0.93 * w, menuR + gap), w - (menuR + gap)),
                y: min(max(0.60 * h, menuR + gap), h - (menuR + gap))
            )
            setPosition(menu, menuCentre)
        }
        // Custom row: right-to-left above the OK/Cancel baseline,
        // ending left of the menu, wrapping above when it would
        // reach the D-pad.
        if !row.isEmpty {
            let maxKeyR = row.map(radius).max() ?? 0
            var rowY: CGFloat
            if ok != nil || cancel != nil {
                rowY = anchorY - (anchorR + maxKeyR + 12)
            } else {
                rowY = h - (maxKeyR + gap)
            }
            rowY = max(rowY, maxKeyR + gap)
            let rightEdge: CGFloat = menu != nil
                ? menuCentre.x - (menuR + gap)
                : w - gap
            var cursorX = rightEdge
            for entry in row {
                let r = radius(entry)
                var centreX = cursorX - r
                let leftBound = dpadRightEdge + r + gap
                if centreX < leftBound {
                    // Wrap to a row above and start again at the
                    // right edge.
                    rowY = max(rowY - (maxKeyR * 2 + 12), maxKeyR + gap)
                    cursorX = rightEdge
                    centreX = max(cursorX - r, leftBound)
                }
                setPosition(entry, CGPoint(x: centreX, y: rowY))
                cursorX = centreX - r - gap
            }
        }
        return PadLayout(buttons: placed)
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
    static func synced(_ layout: PadLayout, with bindings: KeyBindings, scale: CGFloat = 1.0, viewSize: CGSize = referenceViewSize) -> PadLayout {
        var buttons = layout.buttons
        for custom in bindings.customKeys where custom.showOnPad {
            let actionId = "key_\(custom.keyCode)"
            if !buttons.contains(where: { $0.actionId == actionId }) {
                let spot = freeSpot(in: PadLayout(buttons: buttons), preferred: CGPoint(x: 0.88, y: 0.70), newRadius: 20 * scale, scale: scale, viewSize: viewSize)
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
    /// takes the first whose centre is at least (existing radius
    /// + new radius + 8pt) from every existing button's centre
    /// (at the given view size and scale). The returned spot is
    /// radius-clamped, so the new button is fully on-screen.
    /// Falls back to the preferred spot when the screen is
    /// crowded.
    static func freeSpot(in layout: PadLayout, preferred: CGPoint, newRadius: CGFloat, scale: CGFloat, viewSize: CGSize = referenceViewSize) -> CGPoint {
        func isFree(_ point: CGPoint) -> Bool {
            layout.buttons.allSatisfy { entry in
                let r = entry.style.size * scale / 2
                let dx = (entry.x - point.x) * viewSize.width
                let dy = (entry.y - point.y) * viewSize.height
                return (dx * dx + dy * dy).squareRoot() >= r + newRadius + 8
            }
        }
        let clampedPreferred = clamped(preferred, radius: newRadius, viewSize: viewSize)
        if isFree(clampedPreferred) { return clampedPreferred }
        // Candidates: a coarse grid over the lower two-thirds.
        for y in stride(from: 0.55, through: 0.9, by: 0.1) {
            for x in stride(from: 0.5, through: 0.95, by: 0.05) {
                let candidate = clamped(CGPoint(x: x, y: y), radius: newRadius, viewSize: viewSize)
                if isFree(candidate) { return candidate }
            }
        }
        for y in stride(from: 0.2, through: 0.9, by: 0.1) {
            for x in stride(from: 0.1, through: 0.95, by: 0.05) {
                let candidate = clamped(CGPoint(x: x, y: y), radius: newRadius, viewSize: viewSize)
                if isFree(candidate) { return candidate }
            }
        }
        return clampedPreferred
    }

    /// Clamp a dragged position so the WHOLE button stays on
    /// screen: the centre must sit at least (radius + 8pt) from
    /// every edge. Fractions, so it works at any view size. The
    /// old centre-only clamp (x 0.04–0.96) let a large button
    /// hang off the screen; this one cannot.
    static func clamped(_ point: CGPoint, radius: CGFloat, viewSize: CGSize) -> CGPoint {
        let mx = min((radius + 8) / viewSize.width, 0.5)
        let my = min((radius + 8) / viewSize.height, 0.5)
        return CGPoint(x: min(max(point.x, mx), 1 - mx), y: min(max(point.y, my), 1 - my))
    }
}
