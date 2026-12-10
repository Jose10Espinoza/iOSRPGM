import SwiftUI

/// Optional on-screen gamepad, toggled from the ball menu.
/// Native touch still works underneath (MV/MZ accept touch input
/// directly); this pad exists for games that play better with buttons,
/// and for moments when tapping the screen is awkward.
///
/// Look (build 26, revised build 100): the clean translucent
/// Apple-style virtual controller — frosted-glass buttons, soft
/// borders and shadows, thumb-sized, sitting over the game without
/// hiding it. Build 100 replaces the D-pad's four separate round
/// buttons in a disc with ONE classic plus/cross D-pad, and adds
/// a joystick option (same slot, picked per game in Settings or
/// the controller editor).
///
/// Layout (build 28): the pad renders from a PadLayout — every
/// button sits at its stored position, with its stored size and
/// style — instead of the fixed HStack from builds 15–26. Build
/// 100 resolves the stored layout for the CURRENT view size at
/// render time (PadLayoutStore.resolved): the stored fractions
/// were derived for landscape, and in portrait they put the
/// D-pad off the left edge and X on top of Enter. The stored
/// layout is never rewritten by the resolution — it only affects
/// what is drawn.
///
/// Every button is press-and-hold, not a tap: touch-down sends
/// "pressed", lift-off sends "released". A tap-only button would leave
/// a held direction stuck in the game.
///
/// Build 100 — why the press felt broken (Jose 2026-12-10): a
/// press "didn't register until I let go or slid my finger off".
/// Two defects, both proven from the code. (1) Dead zones: the
/// old D-pad was four 54pt circles inside a 190pt disc — only
/// about a third of the disc was live. The centre, the gaps and
/// the corners were dead, and the full-screen clear layer above
/// the web view swallowed touches there, so the game got nothing.
/// A thumb press lands on dead space far more often than on a
/// 54pt circle. (2) No slide-to-change-direction: each direction
/// was a separate DragGesture that owned its touch, so rolling
/// the thumb from one direction to another could never change
/// direction — you had to lift and re-press. (3) The 100 ms
/// minimum-press rule kept the key down for up to 100 ms after
/// the finger lifted, so the control felt tied to the release
/// and the character kept walking after lift. The fix: ONE
/// control with ONE continuous gesture over the whole cross
/// (the entire cross is live, sliding changes direction without
/// lifting), and a ONE-FRAME minimum visibility (1/60 s — all
/// the engine needs, since it polls Input once per frame)
/// instead of 100 ms, so the release is effectively immediate.
///
/// Custom keys: one button per custom letter key the user has
/// chosen to show on the pad (KeyBindings — e.g. T for the
/// phone). They send the key's native code through `__rpgKey`, the
/// same as pressing the letter on a keyboard.
struct GamepadOverlay: View {
    /// (action, pressed) — the same channel physical controllers use.
    let send: (GameAction, Bool) -> Void
    /// Where every button sits and how it looks (build 28).
    var layout: PadLayout
    /// What each button sends (build 26 bindings).
    var bindings: KeyBindings
    /// From Settings: pad size multiplier (0.8–1.4), opacity
    /// (0.3–1.0), haptics on press. Defaults match build 15.
    var scale: CGFloat = 1.0
    var opacity: Double = 1.0
    var hapticsEnabled: Bool = true
    /// Build 100: the game canvas rect in player-view points
    /// (nil = not measured yet). When set and the game is
    /// letterboxed, controls that would overlap the canvas move
    /// into the black bars instead. The caller passes nil when
    /// scaling is Fill (Fill has no bars).
    var gameCanvasRect: CGRect? = nil

    var body: some View {
        GeometryReader { geo in
            // Build 100: resolve the stored layout for THIS size
            // (clamp on-screen, de-overlap, letterbox bars) —
            // the stored fractions are landscape-derived and
            // are wrong in portrait.
            let display = PadLayoutStore.resolved(layout, scale: scale, viewSize: geo.size, gameCanvasRect: gameCanvasRect)
            ZStack {
                ForEach(display.buttons) { entry in
                    if entry.isDPad {
                        movementControl(entry: entry, in: geo.size)
                    } else if let action = bindings.action(id: entry.actionId) {
                        padButton(action, entry: entry, in: geo.size)
                    }
                    // A stale entry (a custom key deleted since the
                    // layout was saved) renders nothing — the sync
                    // prunes it on the next load.
                }
            }
        }
        .opacity(opacity)
    }

    /// Build 100: every pad press/release is logged (one line per
    /// transition) so the debug log proves when the Swift side
    /// sent a key — the diagnosis build 100 needed and did not
    /// have. Bounded by user actions, never per frame.
    private func sendAndLog(_ action: GameAction, _ down: Bool) {
        DebugLog.log("pad send \(action) down=\(down)")
        send(action, down)
    }

    // MARK: - Movement control (D-pad or joystick, build 100)

    private func movementControl(entry: PadButtonLayout, in size: CGSize) -> some View {
        let diameter = entry.style.size * scale
        return ZStack {
            if layout.controlStyle == .joystick {
                JoystickPad(entry: entry, scale: scale, hapticsEnabled: hapticsEnabled) { sendAndLog($0, $1) }
            } else {
                CrossDPad(entry: entry, scale: scale, hapticsEnabled: hapticsEnabled) { sendAndLog($0, $1) }
            }
        }
        .frame(width: diameter, height: diameter)
        .position(x: size.width * entry.x, y: size.height * entry.y)
    }

    // MARK: - Action buttons

    private func padButton(_ action: BindableAction, entry: PadButtonLayout, in size: CGSize) -> some View {
        PadButton(
            size: entry.style.size * scale, style: entry.style,
            label: PadLayout.padLabel(for: action),
            hapticsEnabled: hapticsEnabled
        ) { pressed in
            sendAndLog(action.gameAction, pressed)
        }
        .position(x: size.width * entry.x, y: size.height * entry.y)
    }
}

// MARK: - Direction mapping (build 100)

/// Pure direction mapping shared by the cross D-pad and the
/// joystick. `offset` is the finger's displacement from the
/// control's centre, `radius` the control's half-size (D-pad)
/// or max nub travel (joystick). Returns the directions held:
/// one for a cardinal, two for a diagonal, none inside the
/// centre dead zone. The angle sectors are 45 degrees wide,
/// centred on the 8 directions; y is down-positive (SwiftUI),
/// so down is +90 degrees. A diagonal sends BOTH directions at
/// once — the engine's dir8 reads it as a diagonal, and a
/// 4-way game reads it as one cardinal (its dir4), so sending
/// both is correct and safe either way.
enum DirectionalInput {
    static func directions(for offset: CGPoint, radius: CGFloat, deadZone: CGFloat = 0.26) -> Set<GameInputButton> {
        guard radius > 0 else { return [] }
        let dx = offset.x / radius
        let dy = offset.y / radius
        let m = (dx * dx + dy * dy).squareRoot()
        guard m >= deadZone else { return [] }
        let angle = (atan2(dy, dx) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
        let sector = Int((angle + 22.5) / 45) % 8
        switch sector {
        case 0: return [.right]
        case 1: return [.down, .right]
        case 2: return [.down]
        case 3: return [.down, .left]
        case 4: return [.left]
        case 5: return [.up, .left]
        case 6: return [.up]
        default: return [.up, .right]
        }
    }
}

/// A press must be visible to the game for at least this long.
/// Build 100: ONE FRAME (1/60 s), not the old 100 ms. The
/// engine polls Input._currentState once per frame, so a press
/// shorter than one frame can fall between two polls and never
/// be seen — one frame of visibility is all it needs. The old
/// 100 ms kept the key down for ~6 frames after the finger
/// lifted, which made the control feel tied to the release.
private let minimumPressInterval: TimeInterval = 1.0 / 60.0

// MARK: - Cross D-pad visuals (build 100)

/// The plus/cross outline: a 12-point polygon, arm width one
/// third of the overall size. Used as the D-pad's fill shape
/// AND as its contentShape, so only touches inside the cross
/// register — the corners of the square frame are dead, by
/// design, and never steal a touch.
struct PlusShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height)
        let a = s / 6
        let h = s / 2
        let cx = rect.midX, cy = rect.midY
        let pts: [CGPoint] = [
            CGPoint(x: cx - a, y: cy - h), CGPoint(x: cx + a, y: cy - h),
            CGPoint(x: cx + a, y: cy - a), CGPoint(x: cx + h, y: cy - a),
            CGPoint(x: cx + h, y: cy + a), CGPoint(x: cx + a, y: cy + a),
            CGPoint(x: cx + a, y: cy + h), CGPoint(x: cx - a, y: cy + h),
            CGPoint(x: cx - a, y: cy + a), CGPoint(x: cx - h, y: cy + a),
            CGPoint(x: cx - h, y: cy - a), CGPoint(x: cx - a, y: cy - a),
        ]
        var path = Path()
        path.move(to: pts[0])
        for p in pts.dropFirst() { path.addLine(to: p) }
        path.closeSubpath()
        return path
    }
}

/// The look of the cross D-pad, without any press handling —
/// shared by the live pad and the visual editor, so edit mode
/// shows exactly what the game will show. Frosted glass cross
/// in the app's dark-grey theme, chevrons on the four arms, the
/// held arm(s) highlighted.
struct CrossDPadVisual: View {
    var size: CGFloat
    var style: PadButtonStyle
    var active: Set<GameInputButton> = []

    /// The arm's rect inside the size×size frame, for the
    /// held-arm highlight.
    static func armRect(_ button: GameInputButton, size: CGFloat) -> CGRect {
        let third = size / 3
        switch button {
        case .up: return CGRect(x: third, y: 0, width: third, height: third)
        case .down: return CGRect(x: third, y: third * 2, width: third, height: third)
        case .left: return CGRect(x: 0, y: third, width: third, height: third)
        case .right: return CGRect(x: third * 2, y: third, width: third, height: third)
        default: return .zero
        }
    }

    /// The centre of an arm, for its chevron.
    static func armCentre(_ button: GameInputButton, size: CGFloat) -> CGPoint {
        let r = armRect(button, size: size)
        return CGPoint(x: r.midX, y: r.midY)
    }

    var body: some View {
        ZStack {
            PlusShape()
                .fill(.ultraThinMaterial)
            if style.color != .default {
                PlusShape().fill(style.color.tint.opacity(0.32))
            }
            if style.threeD {
                PlusShape().fill(LinearGradient(
                    colors: [.white.opacity(0.35), .white.opacity(0.05), .black.opacity(0.12)],
                    startPoint: .top, endPoint: .bottom
                ))
            }
            PlusShape().stroke(style.color.border, lineWidth: 1)
            // Held-arm highlight.
            ForEach([GameInputButton.up, .down, .left, .right], id: \.self) { button in
                if active.contains(button) {
                    RoundedRectangle(cornerRadius: size * 0.06)
                        .fill(Color.white.opacity(0.28))
                        .frame(width: size / 3, height: size / 3)
                        .position(Self.armCentre(button, size: size))
                }
            }
            // Chevrons on the four arms.
            ForEach([GameInputButton.up, .down, .left, .right], id: \.self) { button in
                Image(systemName: "chevron." + (button == .up ? "up" : button == .down ? "down" : button == .left ? "left" : "right"))
                    .font(.system(size: size * 0.13, weight: .semibold))
                    .foregroundStyle(active.contains(button) ? .white : .white.opacity(0.9))
                    .position(Self.armCentre(button, size: size))
            }
        }
        .foregroundStyle(.white)
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(style.threeD ? 0.45 : 0.3), radius: style.threeD ? 8 : 5, y: 2)
    }
}

/// The look of the joystick, without any press handling —
/// shared by the live pad and the visual editor. A frosted
/// base ring with a thumb nub that follows the finger and
/// springs back to centre on release.
struct JoystickVisual: View {
    var size: CGFloat
    var style: PadButtonStyle
    var nubOffset: CGSize = .zero

    var body: some View {
        ZStack {
            Circle()
                .fill(.ultraThinMaterial)
            if style.color != .default {
                Circle().fill(style.color.tint.opacity(0.32))
            }
            if style.threeD {
                Circle().fill(LinearGradient(
                    colors: [.white.opacity(0.35), .white.opacity(0.05), .black.opacity(0.12)],
                    startPoint: .top, endPoint: .bottom
                ))
            }
            Circle().stroke(style.color.border, lineWidth: 1)
            Circle()
                .fill(.ultraThinMaterial)
                .overlay(Circle().stroke(.white.opacity(0.45), lineWidth: 1))
                .frame(width: size * 0.42, height: size * 0.42)
                .shadow(color: .black.opacity(0.35), radius: 4, y: 2)
                .offset(nubOffset)
        }
        .foregroundStyle(.white)
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(style.threeD ? 0.45 : 0.3), radius: style.threeD ? 8 : 5, y: 2)
    }
}

// MARK: - Cross D-pad control (build 100)

/// ONE classic plus/cross D-pad: a single control with a single
/// continuous gesture over the whole cross. Touch-down inside
/// the cross sends the direction's key-down immediately; sliding
/// across the cross changes the held direction without lifting
/// (the gesture tracks the finger and re-computes the direction
/// from its position); lifting sends key-up. The whole cross is
/// live — there are no dead gaps between buttons any more — and
/// the contentShape is the plus itself, so a touch in the
/// square's corners (outside the cross) never registers.
///
/// Direction changes during a drag release the dropped
/// direction(s) and press the new one(s) immediately. The
/// one-frame minimum applies only to the final lift: a press
/// shorter than one frame holds its release until one frame
/// after touch-down, so the engine (which polls once per frame)
/// always sees it.
private struct CrossDPad: View {
    let entry: PadButtonLayout
    let scale: CGFloat
    let hapticsEnabled: Bool
    let send: (GameAction, Bool) -> Void

    @State private var held: Set<GameInputButton> = []
    @State private var pressStartedAt: Date?
    @State private var pendingRelease: DispatchWorkItem?
    /// Counts presses, so the haptic fires once per press (not on
    /// release) — sensoryFeedback fires on any trigger change.
    @State private var hapticTrigger = 0

    var body: some View {
        let size = entry.style.size * scale
        CrossDPadVisual(size: size, style: entry.style, active: held)
            .contentShape(PlusShape())
            .sensoryFeedback(.impact(weight: .light), trigger: hapticTrigger)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let offset = CGPoint(x: value.location.x - size / 2, y: value.location.y - size / 2)
                        updateHeld(to: DirectionalInput.directions(for: offset, radius: size / 2), now: Date())
                    }
                    .onEnded { _ in endPress(now: Date()) }
            )
    }

    private func updateHeld(to newHeld: Set<GameInputButton>, now: Date) {
        guard newHeld != held else { return }
        // A re-press before a delayed release fired: cancel the
        // release, the button stays down.
        pendingRelease?.cancel()
        pendingRelease = nil
        for button in held.subtracting(newHeld) { send(.button(button), false) }
        for button in newHeld.subtracting(held) { send(.button(button), true) }
        if !newHeld.isEmpty && held.isEmpty {
            pressStartedAt = now
            if hapticsEnabled { hapticTrigger += 1 }
        }
        held = newHeld
        if held.isEmpty { pressStartedAt = nil }
    }

    private func endPress(now: Date) {
        guard !held.isEmpty else { return }
        let elapsed = pressStartedAt.map { now.timeIntervalSince($0) } ?? .infinity
        let remaining = minimumPressInterval - elapsed
        if remaining <= 0 {
            releaseNow()
        } else {
            let work = DispatchWorkItem { releaseNow() }
            pendingRelease = work
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
        }
    }

    private func releaseNow() {
        pendingRelease = nil
        pressStartedAt = nil
        for button in held { send(.button(button), false) }
        held = []
    }
}

// MARK: - Joystick control (build 100)

/// A virtual analog joystick: a base ring with a thumb nub that
/// follows the finger within the ring and springs back to centre
/// on release. Tilt direction maps to movement with the same
/// direction mapping as the D-pad (cardinals + diagonals); the
/// nub's displacement is clamped to the ring, so the direction
/// is the tilt, not the absolute position. Same fluid semantics
/// as the cross: tilt sends key-down immediately, returning to
/// centre sends key-up. The centre dead zone is a little
/// smaller than the D-pad's — the nub's physical travel makes a
/// small dead zone feel right.
private struct JoystickPad: View {
    let entry: PadButtonLayout
    let scale: CGFloat
    let hapticsEnabled: Bool
    let send: (GameAction, Bool) -> Void

    @State private var held: Set<GameInputButton> = []
    @State private var pressStartedAt: Date?
    @State private var pendingRelease: DispatchWorkItem?
    @State private var nubOffset: CGSize = .zero
    @State private var hapticTrigger = 0

    var body: some View {
        let size = entry.style.size * scale
        // Max nub travel: the nub (0.42× the base) stays inside
        // the ring.
        let maxTravel = size / 2 - size * 0.21
        JoystickVisual(size: size, style: entry.style, nubOffset: nubOffset)
            .contentShape(Circle())
            .sensoryFeedback(.impact(weight: .light), trigger: hapticTrigger)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        var offset = CGSize(
                            width: value.location.x - size / 2,
                            height: value.location.y - size / 2
                        )
                        let m = (offset.width * offset.width + offset.height * offset.height).squareRoot()
                        if m > maxTravel {
                            offset.width *= maxTravel / m
                            offset.height *= maxTravel / m
                        }
                        nubOffset = offset
                        updateHeld(to: DirectionalInput.directions(
                            for: CGPoint(x: offset.width, y: offset.height),
                            radius: maxTravel, deadZone: 0.22
                        ), now: Date())
                    }
                    .onEnded { _ in
                        withAnimation(.spring(response: 0.18, dampingFraction: 0.7)) {
                            nubOffset = .zero
                        }
                        endPress(now: Date())
                    }
            )
    }

    private func updateHeld(to newHeld: Set<GameInputButton>, now: Date) {
        guard newHeld != held else { return }
        pendingRelease?.cancel()
        pendingRelease = nil
        for button in held.subtracting(newHeld) { send(.button(button), false) }
        for button in newHeld.subtracting(held) { send(.button(button), true) }
        if !newHeld.isEmpty && held.isEmpty {
            pressStartedAt = now
            if hapticsEnabled { hapticTrigger += 1 }
        }
        held = newHeld
        if held.isEmpty { pressStartedAt = nil }
    }

    private func endPress(now: Date) {
        guard !held.isEmpty else { return }
        let elapsed = pressStartedAt.map { now.timeIntervalSince($0) } ?? .infinity
        let remaining = minimumPressInterval - elapsed
        if remaining <= 0 {
            releaseNow()
        } else {
            let work = DispatchWorkItem { releaseNow() }
            pendingRelease = work
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
        }
    }

    private func releaseNow() {
        pendingRelease = nil
        pressStartedAt = nil
        for button in held { send(.button(button), false) }
        held = []
    }
}

/// The look of one pad button, without any press handling — shared
/// by the live pad (PadButton below) and the visual editor
/// (PadEditOverlay), so edit mode shows exactly what the game
/// will show. Frosted glass, the button's colour as a tint, the
/// button's shape, and the raised 3D gradient when that is on.
struct PadButtonVisual: View {
    var size: CGFloat
    var style: PadButtonStyle
    var systemImage: String? = nil
    var label: String? = nil
    var isPressed: Bool = false

    private var cornerRadius: CGFloat {
        style.shape == .circle ? size / 2 : size * 0.28
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius)
                .fill(.ultraThinMaterial)
            if style.color != .default {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(style.color.tint.opacity(0.32))
            }
            if style.threeD {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(LinearGradient(
                        colors: [.white.opacity(0.35), .white.opacity(0.05), .black.opacity(0.12)],
                        startPoint: .top, endPoint: .bottom
                    ))
            }
            RoundedRectangle(cornerRadius: cornerRadius)
                .stroke(style.color.border, lineWidth: 1)
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: size * 0.38, weight: .semibold))
            } else if let label {
                Text(label)
                    .font(.system(size: size * 0.4, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .padding(.horizontal, 2)
            }
        }
        .foregroundStyle(.white)
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(style.threeD ? 0.45 : 0.3), radius: style.threeD ? 8 : 5, y: 2)
        .opacity(isPressed ? 0.55 : 1)
    }
}

/// A single round button that reports touch-down and lift-off.
/// The DragGesture with minimumDistance 0 is what makes this a
/// hold-button instead of a tap: onChanged fires the moment the
/// finger lands, onEnded fires when it lifts (or the touch is
/// cancelled, e.g. by an incoming call).
///
/// Minimum press (build 100): one frame (1/60 s), not the old
/// 100 ms. RPG Maker polls Input._currentState once per frame
/// (~60 fps), so a quick tap that lasts less than one frame is
/// never seen by the game — the press must be visible for at
/// least one frame. The old 100 ms kept the key down for ~6
/// frames after the finger lifted, which made the button feel
/// tied to the release. A hold past one frame releases
/// immediately on lift, as before. A fresh press cancels any
/// pending delayed release.
private struct PadButton: View {
    let size: CGFloat
    let style: PadButtonStyle
    let systemImage: String?
    let label: String?
    let hapticsEnabled: Bool
    let onPressChanged: (Bool) -> Void

    @State private var isPressed = false
    @State private var pressStartedAt: Date?
    @State private var pendingRelease: DispatchWorkItem?
    /// Counts presses, so the haptic fires once per press (not on
    /// release) — sensoryFeedback fires on any trigger change.
    @State private var hapticTrigger = 0

    init(
        size: CGFloat, style: PadButtonStyle = PadButtonStyle(),
        systemImage: String? = nil, label: String? = nil,
        hapticsEnabled: Bool, onPressChanged: @escaping (Bool) -> Void
    ) {
        self.size = size
        self.style = style
        self.systemImage = systemImage
        self.label = label
        self.hapticsEnabled = hapticsEnabled
        self.onPressChanged = onPressChanged
    }

    var body: some View {
        PadButtonVisual(
            size: size, style: style, systemImage: systemImage,
            label: label, isPressed: isPressed
        )
        .sensoryFeedback(.impact(weight: .light), trigger: hapticTrigger)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if !isPressed {
                        // A re-press before a delayed release fired:
                        // cancel the release, the button stays down.
                        pendingRelease?.cancel()
                        pendingRelease = nil
                        isPressed = true
                        pressStartedAt = Date()
                        if hapticsEnabled { hapticTrigger += 1 }
                        onPressChanged(true)
                    }
                }
                .onEnded { _ in
                    guard isPressed else { return }
                    let elapsed = pressStartedAt.map { Date().timeIntervalSince($0) } ?? .infinity
                    let remaining = minimumPressInterval - elapsed
                    if remaining <= 0 {
                        releaseNow()
                    } else {
                        let work = DispatchWorkItem { releaseNow() }
                        pendingRelease = work
                        DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
                    }
                }
        )
    }

    private func releaseNow() {
        pendingRelease = nil
        pressStartedAt = nil
        isPressed = false
        onPressChanged(false)
    }
}
