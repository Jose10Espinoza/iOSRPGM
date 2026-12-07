import SwiftUI

/// Optional on-screen gamepad, toggled from the ball menu.
/// Native touch still works underneath (MV/MZ accept touch input
/// directly); this pad exists for games that play better with buttons,
/// and for moments when tapping the screen is awkward.
///
/// Look (build 26): the clean translucent Apple-style virtual
/// controller — frosted-glass buttons on a frosted D-pad plate,
/// soft borders and shadows, thumb-sized, sitting over the game
/// without hiding it.
///
/// Layout (build 28): the pad renders from a PadLayout — every
/// button sits at its stored position, with its stored size and
/// style — instead of the fixed HStack from builds 15–26. The
/// default layout reproduces the old fixed layout exactly (D-pad
/// bottom-left, Menu / custom keys / Cancel / OK bottom-right), so
/// nothing moves until the user opens the visual editor. Buttons
/// show the key they send ("Enter", "Escape", "Shift", "S").
///
/// Every button is press-and-hold, not a tap: touch-down sends
/// "pressed", lift-off sends "released". A tap-only button would leave
/// a held direction stuck in the game.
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

    var body: some View {
        GeometryReader { geo in
            ZStack {
                ForEach(layout.buttons) { entry in
                    if entry.isDPad {
                        dPad(entry: entry, in: geo.size)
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

    // MARK: - D-pad (cross layout on a frosted plate)

    private func dPad(entry: PadButtonLayout, in size: CGSize) -> some View {
        let diameter = entry.style.size * scale
        let unit = diameter / 190
        return ZStack {
            // One frosted disc behind the whole cross — this is
            // what makes it read as a controller instead of four
            // loose buttons.
            Circle()
                .fill(.ultraThinMaterial)
                .overlay(Circle().fill(entry.style.color.tint.opacity(entry.style.color == .default ? 0 : 0.3)))
                .overlay(Circle().stroke(entry.style.color.border, lineWidth: 1))
                .overlay {
                    if entry.style.threeD {
                        Circle().fill(LinearGradient(
                            colors: [.white.opacity(0.3), .white.opacity(0.05), .black.opacity(0.1)],
                            startPoint: .top, endPoint: .bottom
                        ))
                    }
                }
                .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
            VStack(spacing: 6 * unit) {
                // Centred over the three-button row below: one button (54)
                // plus one gap (6) of leading offset.
                padButton(.button(.up), systemImage: "chevron.up", size: 54 * unit)
                    .padding(.leading, 60 * unit)
                HStack(spacing: 6 * unit) {
                    padButton(.button(.left), systemImage: "chevron.left", size: 54 * unit)
                    padButton(.button(.down), systemImage: "chevron.down", size: 54 * unit)
                    padButton(.button(.right), systemImage: "chevron.right", size: 54 * unit)
                }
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
            send(action.gameAction, pressed)
        }
        .position(x: size.width * entry.x, y: size.height * entry.y)
    }

    private func padButton(
        _ action: GameAction, systemImage: String? = nil, size: CGFloat
    ) -> some View {
        PadButton(size: size, style: PadButtonStyle(), systemImage: systemImage, hapticsEnabled: hapticsEnabled) { pressed in
            send(action, pressed)
        }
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
/// Minimum press: RPG Maker polls Input._currentState once per
/// frame (~60 fps), so a quick tap that lasts less than one frame
/// is never seen by the game — the user had to long-hold a button
/// for it to register. When the finger lifts before 100 ms have
/// passed since touch-down, the release is delayed until 100 ms
/// from touch-down, so the game always sees at least a few frames
/// of the press. A hold past 100 ms releases immediately on lift,
/// as before. A fresh press cancels any pending delayed release.
private struct PadButton: View {
    let size: CGFloat
    let style: PadButtonStyle
    let systemImage: String?
    let label: String?
    let hapticsEnabled: Bool
    let onPressChanged: (Bool) -> Void

    /// A press must be visible to the game for at least this long.
    private static let minimumPressInterval: TimeInterval = 0.1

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
                    let remaining = Self.minimumPressInterval - elapsed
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
