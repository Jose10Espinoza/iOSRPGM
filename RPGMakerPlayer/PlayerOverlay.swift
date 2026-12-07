import SwiftUI
import UIKit

/// The in-game floating ball menu (RPGPlayer-style): the ONLY UI
/// over the game besides the game itself. A small circular button
/// (the app's mark) sits in a corner, draggable to any screen edge;
/// tapping it opens a vertical pill of actions. The old top bar
/// (back / reload / gamepad toggle / controller name) is gone from
/// the player — everything it did lives in this menu now.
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

    // MARK: - The side menu

    /// A vertical pill of icon buttons, placed on the open side of
    /// the ball (right when the ball is on the left edge, and vice
    /// versa). Tapping a row runs its action and closes the menu.
    /// The menu's height is clamped to the screen so it never runs
    /// off the bottom when the ball is dragged low.
    private func sideMenu(geometry geo: GeometryProxy) -> some View {
        let onLeft = (offset.width + ballSize / 2) < geo.size.width / 2
        let menuX = onLeft
            ? offset.width + ballSize + 10
            : offset.width - 10 - 56
        // 9 rows of 44pt + spacing + padding, plus the controller
        // name line when a controller is connected.
        let menuHeight: CGFloat = controllerName == nil ? 444 : 468
        let menuY = min(offset.height, max(8, geo.size.height - menuHeight - 8))
        return VStack(spacing: 4) {
            menuButton("Gamepad", systemImage: showPad ? "gamecontroller.fill" : "gamecontroller") {
                showPad.toggle()
            }
            menuButton("Keyboard", systemImage: keyboardOn ? "keyboard.fill" : "keyboard") {
                keyboardOn.toggle()
            }
            menuButton("Trainer", systemImage: "wand.and.stars") {
                onTrainer()
            }
            menuButton("Keybinds", systemImage: "key.fill") {
                onKeybinds()
            }
            menuButton("Edit Controls", systemImage: "move") {
                onEditControls()
            }
            menuButton("Settings", systemImage: "gear") {
                onSettings()
            }
            menuButton("View Logs", systemImage: "doc.text") {
                onViewLogs()
            }
            menuButton("Reload", systemImage: "arrow.clockwise") {
                onReload()
            }
            menuButton("Exit", systemImage: "chevron.left") {
                onExit()
            }
            if let controllerName {
                Text(controllerName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.top, 2)
            }
        }
        .padding(.vertical, 8)
        .frame(width: 56)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28))
        .offset(x: menuX, y: menuY)
    }

    private func menuButton(_ label: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button {
            menuOpen = false
            action()
        } label: {
            VStack(spacing: 2) {
                Image(systemName: systemImage)
                    .font(.body)
                Text(label)
                    .font(.caption2)
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .frame(width: 56, height: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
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
