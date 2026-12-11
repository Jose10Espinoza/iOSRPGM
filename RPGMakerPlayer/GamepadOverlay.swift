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
                // Build 102: the miss logger is the bottom layer —
                // the controls above it claim their own touches
                // first, and a touch that falls through here
                // missed every control. It always returns nil
                // from hitTest, so it never swallows a touch.
                PadMissView(rects: missRects(for: display, in: geo.size), opacity: opacity)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        // Build 102: NO .opacity() on this container. The old
        // container opacity faded the whole overlay — and at 0.3
        // the controls were nearly invisible, so taps landed
        // outside the small shape-exact hit areas and the pad
        // "stopped working". The opacity now lives on the drawing
        // only (the Visuals below), so the touch layer is always
        // full alpha and the controls stay aimable.
    }

    /// The control frames (centre + size) for the miss logger,
    /// in overlay points.
    private func missRects(for display: PadLayout, in size: CGSize) -> [(rect: CGRect, label: String)] {
        display.buttons.map { entry in
            let d = entry.style.size * scale
            return (
                rect: CGRect(x: size.width * entry.x - d / 2, y: size.height * entry.y - d / 2, width: d, height: d),
                label: entry.isDPad ? (layout.controlStyle == .joystick ? "joystick" : "dpad") : entry.actionId
            )
        }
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
                JoystickPad(entry: entry, scale: scale, hapticsEnabled: hapticsEnabled, opacity: opacity) { sendAndLog($0, $1) }
            } else {
                CrossDPad(entry: entry, scale: scale, hapticsEnabled: hapticsEnabled, opacity: opacity) { sendAndLog($0, $1) }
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
            hapticsEnabled: hapticsEnabled, opacity: opacity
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
/// Build 101 restores this to 100 ms (from build 100's one
/// frame), because a tap must reliably move the character ONE
/// step, and one frame is too short for that through the async
/// bridge. The derivation:
///  - The game's move speed defaults to 4, so a step takes
///    `256 / 2^4 = 16` frames (~267 ms). A hold shorter than
///    one step moves exactly one tile and stops: the key is up
///    before the step completes, so no second step can start.
///  - The send path is asynchronous (`evaluateJavaScript`
///    with a nil completion handler) and the game polls
///    `Input._currentState` once per frame, so a down-window
///    of one frame (~16 ms) is marginal — the down and the up
///    can land between polls, or be reordered by bridge
///    latency, and the game sees nothing. 100 ms (~6 frames)
///    guarantees several polls see the key down, so the tap
///    reliably starts one step.
///  - The hold only extends presses SHORTER than 100 ms. A
///    hold longer than 100 ms releases immediately on lift
///    (elapsed > interval, so the remaining delay is <= 0),
///    so a held key never feels delayed on release.
///  - The "tied to the release" feeling in build 100 was
///    caused by the missing touch-down (a stationary tap never
///    fired onChanged, so nothing happened until the finger
///    moved or lifted), not by the hold duration. Now that
///    touch-down is guaranteed (TouchDownView), the character
///    starts moving on press, and the 100 ms tail is invisible:
///    the character is mid-step while the key is still down.
private let minimumPressInterval: TimeInterval = 0.1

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
///
/// Build 102: `opacity` fades the DRAWING only (fill, tint,
/// gradient, highlight, chevrons) — the touch layer is the
/// TouchDownView overlay on the control, never part of this
/// view, so it stays full alpha. The outline is NOT faded: it
/// is the aiming cue at low opacity, and an extra white stroke
/// grows as the opacity drops (0 at full opacity, 0.35 at the
/// 0.3 minimum) so the plus stays visible when the fill is
/// nearly transparent. At opacity 1.0 this renders exactly as
/// before.
struct CrossDPadVisual: View {
    var size: CGFloat
    var style: PadButtonStyle
    var active: Set<GameInputButton> = []
    var opacity: Double = 1.0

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
            Group {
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
            .opacity(opacity)
            // The outline, never faded — the aiming cue.
            PlusShape().stroke(style.color.border, lineWidth: 1)
            PlusShape().stroke(.white, lineWidth: 1.5).opacity(0.5 * (1.0 - opacity))
        }
        .foregroundStyle(.white)
        .frame(width: size, height: size)
        .shadow(color: .black.opacity((style.threeD ? 0.45 : 0.3) * opacity), radius: style.threeD ? 8 : 5, y: 2)
    }
}

/// The look of the joystick, without any press handling —
/// shared by the live pad and the visual editor. A frosted
/// base ring with a thumb nub that follows the finger and
/// springs back to centre on release. Build 102: same opacity
/// split as CrossDPadVisual — the drawing fades, the outline
/// never does, with the same low-opacity boost.
struct JoystickVisual: View {
    var size: CGFloat
    var style: PadButtonStyle
    var nubOffset: CGSize = .zero
    var opacity: Double = 1.0

    var body: some View {
        ZStack {
            Group {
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
                Circle()
                    .fill(.ultraThinMaterial)
                    .overlay(Circle().stroke(.white.opacity(0.45), lineWidth: 1))
                    .frame(width: size * 0.42, height: size * 0.42)
                    .shadow(color: .black.opacity(0.35 * opacity), radius: 4, y: 2)
                    .offset(nubOffset)
            }
            .opacity(opacity)
            // The outline, never faded — the aiming cue.
            Circle().stroke(style.color.border, lineWidth: 1)
            Circle().stroke(.white, lineWidth: 1.5).opacity(0.5 * (1.0 - opacity))
        }
        .foregroundStyle(.white)
        .frame(width: size, height: size)
        .shadow(color: .black.opacity((style.threeD ? 0.45 : 0.3) * opacity), radius: style.threeD ? 8 : 5, y: 2)
    }
}

// MARK: - Cross D-pad control (build 100)

/// ONE classic plus/cross D-pad: a single control with a single
/// continuous touch over the whole cross. Touch-down inside the
/// cross sends the direction's key-down immediately; sliding
/// across the cross changes the held direction without lifting
/// (the touch handler tracks the finger and re-computes the
/// direction from its position); lifting sends key-up. The whole
/// cross is live — there are no dead gaps between buttons any
/// more — and the hit area is the plus itself, so a touch in the
/// square's corners (outside the cross) never registers.
///
/// The touch handling is TouchDownView (build 101), not a
/// DragGesture: a DragGesture's onChanged only fires when the
/// finger MOVES, so a pure tap never started the gesture at all
/// and Jose had to slide before anything registered. UIKit
/// touchesBegan fires on every touch-down, movement or not,
/// so a stationary tap now sends key-down the moment the finger
/// lands.
///
/// Direction changes during a press release the dropped
/// direction(s) and press the new one(s) immediately. The
/// 100 ms minimum applies only to the final lift: a press
/// shorter than 100 ms holds its release until 100 ms after
/// touch-down, so the engine (which polls once per frame over
/// an asynchronous bridge) always sees it — and because a step
/// takes ~267 ms, that tap still moves exactly one tile.
private struct CrossDPad: View {
    let entry: PadButtonLayout
    let scale: CGFloat
    let hapticsEnabled: Bool
    let opacity: Double
    let send: (GameAction, Bool) -> Void

    @State private var held: Set<GameInputButton> = []
    @State private var pressStartedAt: Date?
    @State private var pendingRelease: DispatchWorkItem?
    /// Counts presses, so the haptic fires once per press (not on
    /// release) — sensoryFeedback fires on any trigger change.
    @State private var hapticTrigger = 0

    var body: some View {
        let size = entry.style.size * scale
        CrossDPadVisual(size: size, style: entry.style, active: held, opacity: opacity)
            .sensoryFeedback(.impact(weight: .light), trigger: hapticTrigger)
            .overlay(
                TouchDownView(
                    shape: .plus,
                    label: "dpad",
                    onDown: { location in
                        let offset = CGPoint(x: location.x - size / 2, y: location.y - size / 2)
                        updateHeld(to: DirectionalInput.directions(for: offset, radius: size / 2), now: Date())
                    },
                    onMove: { location in
                        let offset = CGPoint(x: location.x - size / 2, y: location.y - size / 2)
                        updateHeld(to: DirectionalInput.directions(for: offset, radius: size / 2), now: Date())
                    },
                    onUp: { _ in endPress(now: Date()) },
                    onCancel: { releaseNow() }
                )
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
    let opacity: Double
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
        JoystickVisual(size: size, style: entry.style, nubOffset: nubOffset, opacity: opacity)
            .sensoryFeedback(.impact(weight: .light), trigger: hapticTrigger)
            .overlay(
                TouchDownView(
                    shape: .circle,
                    label: "joystick",
                    onDown: { location in
                        let offset = clampedOffset(for: location, size: size, maxTravel: maxTravel)
                        nubOffset = offset
                        updateHeld(to: DirectionalInput.directions(
                            for: CGPoint(x: offset.width, y: offset.height),
                            radius: maxTravel, deadZone: 0.22
                        ), now: Date())
                    },
                    onMove: { location in
                        let offset = clampedOffset(for: location, size: size, maxTravel: maxTravel)
                        nubOffset = offset
                        updateHeld(to: DirectionalInput.directions(
                            for: CGPoint(x: offset.width, y: offset.height),
                            radius: maxTravel, deadZone: 0.22
                        ), now: Date())
                    },
                    onUp: { _ in
                        withAnimation(.spring(response: 0.18, dampingFraction: 0.7)) {
                            nubOffset = .zero
                        }
                        endPress(now: Date())
                    },
                    onCancel: {
                        nubOffset = .zero
                        releaseNow()
                    }
                )
            )
    }

    /// The nub's offset for a touch at the given location,
    /// clamped so the nub stays inside the ring.
    private func clampedOffset(for location: CGPoint, size: CGFloat, maxTravel: CGFloat) -> CGSize {
        var offset = CGSize(
            width: location.x - size / 2,
            height: location.y - size / 2
        )
        let m = (offset.width * offset.width + offset.height * offset.height).squareRoot()
        if m > maxTravel {
            offset.width *= maxTravel / m
            offset.height *= maxTravel / m
        }
        return offset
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
/// Build 102: same opacity split as CrossDPadVisual — the
/// drawing fades (including the pressed dim), the outline never
/// does, with the same low-opacity boost.
struct PadButtonVisual: View {
    var size: CGFloat
    var style: PadButtonStyle
    var systemImage: String? = nil
    var label: String? = nil
    var isPressed: Bool = false
    var opacity: Double = 1.0

    private var cornerRadius: CGFloat {
        style.shape == .circle ? size / 2 : size * 0.28
    }

    var body: some View {
        ZStack {
            Group {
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
            .opacity(opacity * (isPressed ? 0.55 : 1))
            // The outline, never faded — the aiming cue.
            RoundedRectangle(cornerRadius: cornerRadius)
                .stroke(style.color.border, lineWidth: 1)
            RoundedRectangle(cornerRadius: cornerRadius)
                .stroke(.white, lineWidth: 1.5).opacity(0.5 * (1.0 - opacity))
        }
        .foregroundStyle(.white)
        .frame(width: size, height: size)
        .shadow(color: .black.opacity((style.threeD ? 0.45 : 0.3) * opacity), radius: style.threeD ? 8 : 5, y: 2)
    }
}

/// A single round button that reports touch-down and lift-off.
/// The touch handling is TouchDownView (build 101), not a
/// DragGesture: a DragGesture's onChanged only fires when the
/// finger MOVES, so a pure tap never started the gesture and
/// the button only fired when the finger slid off it. UIKit
/// touchesBegan fires on every touch-down, movement or not, so
/// a tap fires the button the moment the finger lands.
///
/// Minimum press (build 101): 100 ms, restored from build
/// 100's one frame. The game polls Input._currentState once
/// per frame over an asynchronous bridge, so a one-frame
/// down-window is marginal — the down and the up can land
/// between polls and the game sees nothing. 100 ms (~6 frames)
/// guarantees several polls see the key down, and because a
/// step takes ~267 ms it still moves exactly one tile. A hold
/// past 100 ms releases immediately on lift, as before. A
/// fresh press cancels any pending delayed release.
private struct PadButton: View {
    let size: CGFloat
    let style: PadButtonStyle
    let systemImage: String?
    let label: String?
    let hapticsEnabled: Bool
    let opacity: Double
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
        hapticsEnabled: Bool, opacity: Double = 1.0, onPressChanged: @escaping (Bool) -> Void
    ) {
        self.size = size
        self.style = style
        self.systemImage = systemImage
        self.label = label
        self.hapticsEnabled = hapticsEnabled
        self.opacity = opacity
        self.onPressChanged = onPressChanged
    }

    /// The button's name in the debug log ("ok", "cancel",
    /// "menu", ...).
    private var logLabel: String {
        if let label { return label }
        if let systemImage { return systemImage }
        return "button"
    }

    var body: some View {
        PadButtonVisual(
            size: size, style: style, systemImage: systemImage,
            label: label, isPressed: isPressed, opacity: opacity
        )
        .sensoryFeedback(.impact(weight: .light), trigger: hapticTrigger)
        .overlay(
            TouchDownView(
                shape: .frame,
                label: logLabel,
                onDown: { _ in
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
                },
                onMove: { _ in },
                onUp: { _ in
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
                },
                onCancel: { releaseNow() }
            )
        )
    }

    private func releaseNow() {
        pendingRelease = nil
        pressStartedAt = nil
        isPressed = false
        onPressChanged(false)
    }
}

// MARK: - Pad miss logger (build 102)

/// A transparent full-overlay layer that logs a touch that
/// missed every control — the diagnosis for the low-opacity
/// report ("controls stop working at low opacity"). It sits at
/// the BOTTOM of the overlay ZStack, so the controls above it
/// claim their own touches first; a touch that reaches this
/// layer fell through every TouchDownView (outside the live
/// shape — the D-pad's dead corners, or just off a small
/// button). It logs only when the touch is near a control
/// (inside a control's frame inflated by ~48pt, about a thumb
/// width), so ordinary game taps elsewhere stay silent, and it
/// ALWAYS returns nil from hitTest, so it never swallows a
/// touch — the game still gets it.
///
/// What the log proves: "pad touch miss" lines with no
/// matching "pad touch down" lines at low opacity = the taps
/// are landing outside the live shapes (aiming/visibility),
/// not a broken touch path. No miss lines at all = the
/// touches never reached the overlay.
struct PadMissView: UIViewRepresentable {
    /// (control frame, label) in overlay points.
    var rects: [(rect: CGRect, label: String)]
    /// The opacity setting, for the log line (a miss at 0.3
    /// means something different from a miss at 1.0).
    var opacity: Double = 1.0
    /// How far outside a control's frame still counts as a
    /// near-miss (about a thumb width).
    var inflation: CGFloat = 48

    func makeUIView(context: Context) -> PadMissUIView {
        let view = PadMissUIView()
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: PadMissUIView, context: Context) {
        uiView.rects = rects
        uiView.opacity = opacity
        uiView.inflation = inflation
    }

    final class PadMissUIView: UIView {
        var rects: [(rect: CGRect, label: String)] = []
        var opacity: Double = 1.0
        var inflation: CGFloat = 48

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            // The nearest control, if the touch is near one.
            var nearest: (label: String, distance: CGFloat)?
            for (rect, label) in rects {
                let inflated = rect.insetBy(dx: -inflation, dy: -inflation)
                guard inflated.contains(point) else { continue }
                // Distance outside the (uninflated) frame.
                let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
                let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
                let distance = (dx * dx + dy * dy).squareRoot()
                if nearest == nil || distance < nearest!.distance {
                    nearest = (label, distance)
                }
            }
            if let nearest {
                DebugLog.log("pad touch miss at (\(Int(point.x)),\(Int(point.y))) near \(nearest.label) (opacity \(Int(opacity * 100))%)")
            }
            // Never claim the touch — it falls through to the game.
            return nil
        }
    }
}
