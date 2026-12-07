import SwiftUI

/// Optional on-screen gamepad, toggled from the ball menu.
/// Native touch still works underneath (MV/MZ accept touch input
/// directly); this pad exists for games that play better with buttons,
/// and for moments when tapping the screen is awkward.
///
/// Look (build 26): the clean translucent Apple-style virtual
/// controller — frosted-glass buttons on a frosted D-pad plate,
/// soft borders and shadows, thumb-sized, sitting over the game
/// without hiding it. The old look was the same layout in bare
/// material; the behaviour is unchanged.
///
/// Every button is press-and-hold, not a tap: touch-down sends
/// "pressed", lift-off sends "released". A tap-only button would leave
/// a held direction stuck in the game.
///
/// Custom keys: one small button per custom letter key the user
/// has chosen to show on the pad (KeyBindings — e.g. T for the
/// phone). They send the key's native code through `__rpgKey`, the
/// same as pressing the letter on a keyboard.
struct GamepadOverlay: View {
    /// (action, pressed) — the same channel physical controllers use.
    let send: (GameAction, Bool) -> Void
    /// Custom letter keys to show as extra buttons (from the
    /// game's keybinds, only those with "show on gamepad" on).
    var customKeys: [CustomKey] = []
    /// From Settings: pad size multiplier (0.8–1.4), opacity
    /// (0.3–1.0), haptics on press. Defaults match build 15.
    var scale: CGFloat = 1.0
    var opacity: Double = 1.0
    var hapticsEnabled: Bool = true

    var body: some View {
        HStack(alignment: .bottom) {
            dPad
            Spacer()
            actionButtons
        }
        .padding(.horizontal, 20)
        .opacity(opacity)
    }

    // MARK: - D-pad (cross layout on a frosted plate)

    private var dPad: some View {
        ZStack {
            // One frosted disc behind the whole cross — this is
            // what makes it read as a controller instead of four
            // loose buttons. Sized to contain the cross's corner
            // buttons (their outer corners sit ~91pt from the
            // centre at scale 1).
            Circle()
                .fill(.ultraThinMaterial)
                .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 1))
                .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
                .frame(width: 190 * scale, height: 190 * scale)
            VStack(spacing: 6) {
                // Centred over the three-button row below: one button (54)
                // plus one gap (6) of leading offset.
                padButton(.button(.up), systemImage: "chevron.up")
                    .padding(.leading, 60)
                HStack(spacing: 6) {
                    padButton(.button(.left), systemImage: "chevron.left")
                    padButton(.button(.down), systemImage: "chevron.down")
                    padButton(.button(.right), systemImage: "chevron.right")
                }
            }
        }
    }

    // MARK: - Action buttons

    private var actionButtons: some View {
        VStack(alignment: .trailing, spacing: 10) {
            padButton(.button(.menu), systemImage: "line.3.horizontal", size: 44)
            if !customKeys.isEmpty {
                HStack(spacing: 8) {
                    ForEach(customKeys) { custom in
                        padButton(
                            .key(custom.keyCode),
                            label: KeyBindings.keyLabel(for: custom.keyCode),
                            size: 40
                        )
                    }
                }
            }
            HStack(spacing: 12) {
                padButton(.button(.cancel), label: "B", size: 56)
                padButton(.button(.ok), label: "A", size: 68)
            }
        }
    }

    // MARK: - One press-and-hold button

    private func padButton(
        _ action: GameAction, systemImage: String? = nil, label: String? = nil, size: CGFloat = 54
    ) -> some View {
        PadButton(size: size * scale, systemImage: systemImage, label: label, hapticsEnabled: hapticsEnabled) { pressed in
            send(action, pressed)
        }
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

    var body: some View {
        ZStack {
            Circle()
                .fill(.ultraThinMaterial)
                .overlay(Circle().stroke(.white.opacity(0.3), lineWidth: 1))
                .shadow(color: .black.opacity(0.3), radius: 5, y: 2)
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: size * 0.38, weight: .semibold))
            } else if let label {
                Text(label)
                    .font(.system(size: size * 0.4, weight: .semibold))
            }
        }
        .foregroundStyle(.white)
        .frame(width: size, height: size)
        .opacity(isPressed ? 0.55 : 1)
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
