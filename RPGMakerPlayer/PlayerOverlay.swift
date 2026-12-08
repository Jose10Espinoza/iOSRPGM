import SwiftUI
import UIKit

/// The in-game floating ball menu (RPGPlayer-style): the ONLY UI
/// over the game besides the game itself. A small circular button
/// (the app's mark) sits in a corner, draggable to any screen edge;
/// tapping it opens a horizontal pill of icon-only actions. The old
/// top bar (back / reload / gamepad toggle / controller name) is gone
/// from the player — everything it did lives in this menu now.
///
/// Drag vs tap: one DragGesture with minimumDistance 0 does both —
/// a drag moves the ball (snapping to the nearest edge on release),
/// a tap (a drag that barely moved) opens the menu.
struct FloatingBallMenu: View {
    @Binding var showPad: Bool
    @Binding var keyboardOn: Bool
    var controllerName: String?
    var onSettings: () -> Void
    var onViewLogs: () -> Void
    var onTrainer: () -> Void
    var onKeybinds: () -> Void
    var onEditControls: () -> Void
    var onReload: () -> Void
    var onExit: () -> Void

    @State private var offset = CGSize(width: 16, height: 90)
    @State private var dragOffset = CGSize.zero
    @State private var menuOpen = false

    private let ballSize: CGFloat = 56
    private let buttonSize: CGFloat = 44
    private let buttonSpacing: CGFloat = 8
    private let pillPadding: CGFloat = 8

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                if menuOpen {
                    sideMenu(geometry: geo)
                }
                ball(geometry: geo)
            }
        }
    }

    // MARK: - The ball

    private func ball(geometry geo: GeometryProxy) -> some View {
        ZStack {
            Circle()
                .fill(Color(red: 0.55, green: 0.36, blue: 1.0))
                .shadow(radius: 6)
            Image(systemName: "gamecontroller.fill")
                .font(.title3)
                .foregroundStyle(.white)
        }
        .frame(width: ballSize, height: ballSize)
        .opacity(menuOpen ? 0.85 : 1)
        .offset(x: offset.width + dragOffset.width, y: offset.height + dragOffset.height)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    dragOffset = value.translation
                }
                .onEnded { value in
                    if abs(value.translation.width) < 10 && abs(value.translation.height) < 10 {
                        // A tap, not a drag: open/close the menu.
                        dragOffset = .zero
                        menuOpen.toggle()
                    } else {
                        // A drag: commit the move, then snap the ball
                        // to the nearest screen edge (left or right)
                        // and clamp it inside the screen.
                        var next = CGSize(
                            width: offset.width + value.translation.width,
                            height: offset.height + value.translation.height
                        )
                        let midX = geo.size.width / 2
                        let leftEdge: CGFloat = 12
                        let rightEdge = geo.size.width - ballSize - 12
                        next.width = (next.width + ballSize / 2) < midX ? leftEdge : rightEdge
                        next.height = min(max(next.height, 60), geo.size.height - ballSize - 60)
                        offset = next
                        dragOffset = .zero
                    }
                }
        )
        .accessibilityLabel("Game menu")
    }

    // MARK: - The horizontal menu

    /// A horizontal pill of circular icon buttons — no text names —
    /// opening from the ball to the open side (right when the ball
    /// is on the left edge, and vice versa), like RPGPlayer's ball
    /// menu. The pill is vertically centred on the ball and clamped
    /// inside the screen so it never runs off an edge when the ball
    /// is dragged low or near a side. The buttons follow RPGPlayer's
    /// icon language and order: red X to close, keyboard, purple
    /// gamepad, brown terminal for the Trainer, gear, reload arrow;
    /// the iOSRPGM-only actions (Keybinds, Edit Controls, View
    /// Logs, Exit) follow in the same row. Tapping a button runs
    /// its action and closes the menu; the X just closes it. Every
    /// button carries an accessibility label so VoiceOver still
    /// names the action. When a controller is connected, a
    /// gamepad icon with a green dot rides at the end of the pill
    /// (not a button) with the controller's name as its label.
    private func sideMenu(geometry geo: GeometryProxy) -> some View {
        // 10 action buttons, plus the controller indicator when a
        // controller is connected.
        let count = controllerName == nil ? 10 : 11
        let pillWidth = CGFloat(count) * buttonSize
            + CGFloat(count - 1) * buttonSpacing
            + pillPadding * 2
        let pillHeight = buttonSize + pillPadding * 2
        let onLeft = (offset.width + ballSize / 2) < geo.size.width / 2
        var menuX = onLeft
            ? offset.width + ballSize + 10
            : offset.width - 10 - pillWidth
        menuX = min(max(menuX, 8), max(8, geo.size.width - pillWidth - 8))
        let menuY = min(
            max(offset.height + ballSize / 2 - pillHeight / 2, 8),
            max(8, geo.size.height - pillHeight - 8)
        )
        return HStack(spacing: buttonSpacing) {
            menuButton("Close menu", systemImage: "xmark", tint: Color(red: 0.55, green: 0.16, blue: 0.18)) {
                // Closes the menu only — menuOpen is already set
                // false by menuButton before the action runs.
            }
            menuButton("Keyboard", systemImage: keyboardOn ? "keyboard.fill" : "keyboard", tint: .gray) {
                keyboardOn.toggle()
            }
            menuButton("Gamepad", systemImage: showPad ? "gamecontroller.fill" : "gamecontroller", tint: Color(red: 0.55, green: 0.36, blue: 1.0)) {
                showPad.toggle()
            }
            menuButton("Trainer", systemImage: "terminal", tint: Color(red: 0.5, green: 0.35, blue: 0.15)) {
                onTrainer()
            }
            menuButton("Keybinds", systemImage: "key.fill", tint: .gray) {
                onKeybinds()
            }
            menuButton("Edit Controls", systemImage: "move", tint: .gray) {
                onEditControls()
            }
            menuButton("Settings", systemImage: "gear", tint: .gray) {
                onSettings()
            }
            menuButton("View Logs", systemImage: "doc.text", tint: .gray) {
                onViewLogs()
            }
            menuButton("Reload", systemImage: "arrow.clockwise", tint: .gray) {
                onReload()
            }
            menuButton("Exit", systemImage: "door.left.hand.open", tint: .gray) {
                onExit()
            }
            if controllerName != nil {
                controllerIndicator
            }
        }
        .padding(.horizontal, pillPadding)
        .padding(.vertical, pillPadding)
        .background(.ultraThinMaterial, in: Capsule())
        .frame(width: pillWidth, height: pillHeight)
        .offset(x: menuX, y: menuY)
    }

    /// One circular icon button in the pill. `label` is the
    /// accessibility label only — no visible text. Tapping closes
    /// the menu, then runs the action.
    private func menuButton(_ label: String, systemImage: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button {
            menuOpen = false
            action()
        } label: {
            Image(systemName: systemImage)
                .font(.body)
                .foregroundStyle(.white)
                .frame(width: buttonSize, height: buttonSize)
                .background(tint, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// Connected-controller indicator at the end of the pill: a
    /// gamepad icon with a green dot. Not a button — it shows the
    /// controller's name through VoiceOver only.
    private var controllerIndicator: some View {
        ZStack(alignment: .bottomTrailing) {
            Image(systemName: "gamecontroller.fill")
                .font(.body)
                .foregroundStyle(.white)
                .frame(width: buttonSize, height: buttonSize)
                .background(Color(white: 0.32), in: Circle())
            Circle()
                .fill(.green)
                .frame(width: 10, height: 10)
                .overlay(Circle().stroke(Color.black.opacity(0.4), lineWidth: 1))
                .offset(x: 2, y: 2)
        }
        .accessibilityLabel("Connected controller: \(controllerName ?? "")")
    }
}

// MARK: - On-screen keyboard

/// A UITextField used purely as a key sink: when the keyboard is
/// on, it becomes first responder so the iOS keyboard appears, and
/// every character typed is forwarded to the game as a key press
/// (keydown + keyup) via `onKey`. The field itself never keeps
/// text — shouldChangeCharacters returns false — so nothing is
/// stored, and the bar above the keyboard just echoes what was
/// typed for feedback.
///
/// Key codes are the browser-style codes RPG Maker listens for:
/// A–Z → 65–90, 0–9 → 48–57, space → 32, backspace → 8,
/// return → 13. Characters outside that range are skipped.
struct GameKeyboardBridge: UIViewRepresentable {
    var active: Bool
    var onKey: (Int) -> Void
    var onText: (String) -> Void

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.delegate = context.coordinator
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.returnKeyType = .done
        return field
    }

    func updateUIView(_ uiView: UITextField, context: Context) {
        if active && !uiView.isFirstResponder {
            // The first attempt can fail if the field isn't in a
            // window yet — retry on the next runloop so the
            // keyboard still appears.
            if !uiView.becomeFirstResponder() {
                DispatchQueue.main.async { _ = uiView.becomeFirstResponder() }
            }
        } else if !active && uiView.isFirstResponder {
            uiView.resignFirstResponder()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onKey: onKey, onText: onText)
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        let onKey: (Int) -> Void
        let onText: (String) -> Void

        init(onKey: @escaping (Int) -> Void, onText: @escaping (String) -> Void) {
            self.onKey = onKey
            self.onText = onText
        }

        func textField(
            _ textField: UITextField,
            shouldChangeCharactersIn range: NSRange,
            replacementString string: String
        ) -> Bool {
            if string.isEmpty && range.length == 1 {
                // Backspace.
                onKey(8)
                onText("⌫")
                return false
            }
            for scalar in string.unicodeScalars {
                if let code = keyCode(for: scalar) {
                    onKey(code)
                }
            }
            onText(string)
            return false
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            onKey(13)
            onText("⏎")
            return false
        }

        private func keyCode(for scalar: Unicode.Scalar) -> Int? {
            let value = scalar.value
            switch value {
            case 0x20: return 32
            case 0x30...0x39: return Int(value)
            case 0x41...0x5A: return Int(value)
            case 0x61...0x7A: return Int(value - 32)
            default: return nil
            }
        }
    }
}
