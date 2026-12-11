import SwiftUI

/// The visual controller editor (build 28):
/// drag buttons around, add/delete them, customize each button's
/// look and key, all while the game keeps running underneath.
///
/// Edit mode is entered from the floating ball menu ("Edit
/// Controls"). While it is on, the interactive pad is replaced by
/// this overlay: the same buttons, with dashed outlines, draggable
/// to any position; tapping one opens its Edit Button sheet; a
/// green + adds a button, an orange Reset restores the default
/// layout, Done exits. Positions persist per game (PadLayoutStore).
///
/// The editor edits the SAME data as the list editor (build 26):
/// what a button sends lives in KeyBindings, the layout only adds
/// position + appearance. A change made here shows up in the list
/// editor and vice versa — a button mapped to "S" here appears as
/// custom key S there, and deleting a custom key there removes its
/// pad buttons here (via the layout sync in PlayerView).
struct PadEditOverlay: View {
    @Binding var layout: PadLayout
    var bindings: KeyBindings
    var scale: CGFloat
    var onEditButton: (UUID) -> Void
    var onAdd: () -> Void
    var onReset: () -> Void
    var onDone: () -> Void
    var onChanged: () -> Void
    /// Build 100: the game canvas rect in player-view points,
    /// so edit mode shows the controls where the live pad puts
    /// them (letterbox bars included), not where the stored
    /// fractions would put them.
    var gameCanvasRect: CGRect? = nil

    @State private var draggingId: UUID?
    @State private var dragTranslation = CGSize.zero
    @State private var showResetConfirm = false

    var body: some View {
        GeometryReader { geo in
            // Build 100: the same resolution the live pad uses —
            // edit mode shows exactly where the controls will be
            // in the game, bars included. Drags are based on the
            // resolved centres.
            let display = PadLayoutStore.resolved(layout, scale: scale, viewSize: geo.size, gameCanvasRect: gameCanvasRect)
            ZStack {
                // Dim the game so edit mode reads as a mode, not
                // as the game itself.
                Color.black.opacity(0.25).ignoresSafeArea()
                ForEach(display.buttons) { entry in
                    editItem(entry, in: geo.size)
                }
                VStack {
                    toolbar
                    // Build 100: pick the movement control — the
                    // classic cross D-pad or an analog joystick —
                    // for this game. The choice is per game and
                    // applies as soon as edit mode closes.
                    Picker("Movement control", selection: Binding(
                        get: { layout.controlStyle },
                        set: { style in layout.controlStyle = style; onChanged() }
                    )) {
                        Text("D-pad").tag(PadControlStyle.dPad)
                        Text("Joystick").tag(PadControlStyle.joystick)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    Text("Drag buttons to move them — tap one to edit it.")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.top, 4)
                    Spacer()
                }
            }
        }
        .confirmationDialog("Reset the controller layout?", isPresented: $showResetConfirm) {
            Button("Reset to Defaults", role: .destructive) { onReset() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This puts the D-pad and every button back in their default spots, with the default look. Your key mappings stay as they are.")
        }
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        HStack(spacing: 10) {
            Text("Edit Controls")
                .font(.headline)
                .foregroundStyle(.white)
            Spacer()
            Button("Reset") { showResetConfirm = true }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
            Button {
                onAdd()
            } label: {
                Image(systemName: "plus")
                    .font(.body.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(Color.green, in: Circle())
            }
            .accessibilityLabel("Add a button")
            Button("Done") { onDone() }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22))
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    // MARK: - One draggable button

    /// One layout item in edit mode: the same visual as the live
    /// pad, with a dashed outline, draggable by one finger. A
    /// drag that barely moves is a tap — it opens the Edit Button
    /// sheet — exactly like the ball's own drag-vs-tap gesture.
    private func editItem(_ entry: PadButtonLayout, in size: CGSize) -> some View {
        let center = CGPoint(x: size.width * entry.x, y: size.height * entry.y)
        let offset = draggingId == entry.id ? dragTranslation : .zero
        let diameter = entry.style.size * scale
        return ZStack {
            if entry.isDPad {
                dPadEditVisual(entry: entry, diameter: diameter)
            } else if let action = bindings.action(id: entry.actionId) {
                PadButtonVisual(
                    size: diameter, style: entry.style,
                    label: PadLayout.padLabel(for: action)
                )
                .overlay(dashedOutline(size: diameter, shape: entry.style.shape))
            }
        }
        .frame(width: diameter, height: diameter)
        .position(x: center.x + offset.width, y: center.y + offset.height)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    draggingId = entry.id
                    // Build 83: clamp the LIVE drag too, so the
                    // button can never even look partially
                    // off-screen while it is being dragged — the
                    // clamp is radius-aware (centre at least
                    // radius + 8pt from every edge).
                    let diameter = entry.style.size * scale
                    let proposed = CGPoint(
                        x: entry.x + value.translation.width / size.width,
                        y: entry.y + value.translation.height / size.height
                    )
                    let clamped = PadLayoutStore.clamped(proposed, radius: diameter / 2, viewSize: size)
                    dragTranslation = CGSize(
                        width: (clamped.x - entry.x) * size.width,
                        height: (clamped.y - entry.y) * size.height
                    )
                }
                .onEnded { value in
                    let moved = abs(value.translation.width) > 10 || abs(value.translation.height) > 10
                    draggingId = nil
                    dragTranslation = .zero
                    if moved {
                        let diameter = entry.style.size * scale
                        let next = PadLayoutStore.clamped(CGPoint(
                            x: entry.x + value.translation.width / size.width,
                            y: entry.y + value.translation.height / size.height
                        ), radius: diameter / 2, viewSize: size)
                        if let index = layout.buttons.firstIndex(where: { $0.id == entry.id }) {
                            layout.buttons[index].x = next.x
                            layout.buttons[index].y = next.y
                            // Build 101: the user deliberately put
                            // this button here — mark it so the
                            // letterbox pass never auto-moves it
                            // back, even onto the canvas.
                            layout.buttons[index].userPlaced = true
                            onChanged()
                        }
                    } else {
                        onEditButton(entry.id)
                    }
                }
        )
    }

    private func dashedOutline(size: CGFloat, shape: PadButtonShape) -> some View {
        RoundedRectangle(cornerRadius: shape == .circle ? size / 2 : size * 0.28)
            .stroke(.white, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
    }

    /// The movement control in edit mode: the shared cross or
    /// joystick visual from GamepadOverlay (build 100), so edit
    /// mode shows exactly what the game will show, but static
    /// (the control drags as a unit instead of pressing) with a
    /// dashed outline of its footprint.
    private func dPadEditVisual(entry: PadButtonLayout, diameter: CGFloat) -> some View {
        ZStack {
            if layout.controlStyle == .joystick {
                JoystickVisual(size: diameter, style: entry.style)
                Circle()
                    .stroke(.white, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            } else {
                CrossDPadVisual(size: diameter, style: entry.style)
                PlusShape()
                    .stroke(.white, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            }
        }
        .frame(width: diameter, height: diameter)
    }
}

// MARK: - Edit Button sheet

/// What one pad button does when picked in the key picker: a raw
/// key code, or list scrolling (which is Page Up / Page Down in
/// RPG Maker — the engine has no wheel input of its own).
enum PadKeyChoice: Hashable {
    case key(Int)
    case scrollUp
    case scrollDown

    var label: String {
        switch self {
        case .key(let code): return PadLayout.padLabel(for: BindableAction.customKey(code))
        case .scrollUp: return "Scroll Up"
        case .scrollDown: return "Scroll Down"
        }
    }
}

/// The per-button sheet: Appearance (colour, shape, 3D effect,
/// size) and Key Mapping (a key picker: letters A–Z, numbers 0–9,
/// special keys, Scroll Up/Down), plus Delete. The D-pad gets
/// Appearance only — it always sends the arrow keys and can never
/// be deleted.
struct PadButtonEditorView: View {
    let game: GameInfo
    let buttonId: UUID
    @Binding var layout: PadLayout
    var onChanged: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showDeleteConfirm = false

    private var entryIndex: Int? {
        layout.buttons.firstIndex { $0.id == buttonId }
    }

    private var entry: PadButtonLayout? {
        entryIndex.map { layout.buttons[$0] }
    }

    private var isDPad: Bool { entry?.isDPad ?? false }

    /// What this button currently sends, as a picker choice, so
    /// the picker can highlight it.
    private var currentChoice: PadKeyChoice? {
        guard let entry else { return nil }
        switch entry.actionId {
        case "ok": return .key(13)
        case "menu": return .key(27)
        case "shift": return .key(16)
        case "pageUp": return .scrollUp
        case "pageDown": return .scrollDown
        default:
            if entry.actionId.hasPrefix("key_"),
               let code = Int(entry.actionId.dropFirst(4)) {
                return .key(code)
            }
            return nil
        }
    }

    private var sendsDescription: String {
        guard let entry else { return "" }
        if entry.isDPad { return "Sends the arrow keys (Up / Down / Left / Right)." }
        let bindings = KeyBindingsStore.bindings(for: game.folderName)
        guard let action = bindings.action(id: entry.actionId) else { return "" }
        if action.isCustom {
            return "Sends the \(PadLayout.padLabel(for: action)) key to the game."
        }
        return "Sends \(action.title) (\(PadLayout.padLabel(for: action)))."
    }

    var body: some View {
        NavigationStack {
            List {
                if let entry {
                    previewSection(entry)
                    appearanceSection(entry)
                    if !isDPad {
                        keyMappingSection(entry)
                        deleteSection
                    }
                }
            }
            .navigationTitle(isDPad ? "Edit D-pad" : "Edit Button")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog("Delete this button?", isPresented: $showDeleteConfirm) {
                Button("Delete Button", role: .destructive) { deleteButton() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The button is removed from the gamepad. Its key mapping stays in the keybinds list — add the button back from the + button any time.")
            }
        }
    }

    // MARK: - Preview

    private func previewSection(_ entry: PadButtonLayout) -> some View {
        Section {
            HStack(spacing: 16) {
                if isDPad {
                    // Build 100: the shared movement-control
                    // visual, so the preview shows the cross or
                    // the joystick exactly as the game will.
                    if layout.controlStyle == .joystick {
                        JoystickVisual(size: 72, style: entry.style)
                    } else {
                        CrossDPadVisual(size: 72, style: entry.style)
                    }
                } else if let action = KeyBindingsStore.bindings(for: game.folderName).action(id: entry.actionId) {
                    PadButtonVisual(size: 72, style: entry.style, label: PadLayout.padLabel(for: action))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(isDPad ? "D-pad" : "Button")
                        .font(.headline)
                    Text(sendsDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Appearance

    private func appearanceSection(_ entry: PadButtonLayout) -> some View {
        Section {
            // Colour swatches.
            HStack(spacing: 12) {
                ForEach(PadButtonColor.allCases, id: \.self) { color in
                    Button {
                        setStyle { $0.color = color }
                    } label: {
                        Circle()
                            .fill(color == .default ? Color.white.opacity(0.25) : color.tint)
                            .overlay(Circle().stroke(.white.opacity(0.4), lineWidth: 1))
                            .overlay(
                                Circle()
                                    .stroke(.white, lineWidth: 2)
                                    .opacity(entry.style.color == color ? 1 : 0)
                            )
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(color.name)
                }
            }
            if !isDPad {
                Picker("Shape", selection: Binding(
                    get: { entry.style.shape },
                    set: { newShape in setStyle { $0.shape = newShape } }
                )) {
                    ForEach(PadButtonShape.allCases, id: \.self) { shape in
                        Text(shape.name).tag(shape)
                    }
                }
                .pickerStyle(.segmented)
            }
            Toggle("3D Effect", isOn: Binding(
                get: { entry.style.threeD },
                set: { newValue in setStyle { $0.threeD = newValue } }
            ))
            HStack {
                Text("Size")
                Slider(
                    value: Binding(
                        get: { entry.style.size },
                        set: { newSize in setStyle { $0.size = newSize } }
                    ),
                    in: isDPad ? 140...240 : 32...96,
                    step: 1
                )
                Text("\(Int(entry.style.size))")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .frame(width: 28, alignment: .trailing)
            }
        } header: {
            Text("Button Appearance")
        } footer: {
            Text(isDPad ? "Colour and size apply to the whole movement control (D-pad or joystick, whichever is picked for this game)." : "Colour tints the frosted glass; 3D adds a raised look. Size is the button's diameter in points.")
        }
    }

    // MARK: - Key mapping

    private func keyMappingSection(_ entry: PadButtonLayout) -> some View {
        Section {
            NavigationLink {
                PadKeyPickerView(current: currentChoice) { choice in
                    applyKeyChoice(choice)
                }
            } label: {
                HStack {
                    Text("Select Key")
                    Spacer()
                    Text(currentChoice?.label ?? "—")
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Key Mapping")
        } footer: {
            Text("What this button sends when pressed. Picking a letter makes it a key button (it appears as a custom key in the keybinds list too); picking Enter, Escape or Shift makes it that game action; Scroll Up / Down page through lists.")
        }
    }

    // MARK: - Delete

    private var deleteSection: some View {
        Section {
            Button(role: .destructive) {
                showDeleteConfirm = true
            } label: {
                Label("Delete Button", systemImage: "trash")
            }
        }
    }

    // MARK: - Mutations

    private func setStyle(_ change: (inout PadButtonStyle) -> Void) {
        guard let index = entryIndex else { return }
        change(&layout.buttons[index].style)
        onChanged()
    }

    /// Apply a key-picker choice to this button. The button's
    /// action changes — and because the action lives in
    /// KeyBindings, the list editor sees the same change.
    private func applyKeyChoice(_ choice: PadKeyChoice) {
        switch choice {
        case .key(let code):
            if code == 13 { setActionId("ok") }
            else if code == 27 { setActionId("menu") }
            else if code == 16 { setActionId("shift") }
            else { setCustomKey(code) }
        case .scrollUp: setActionId("pageUp")
        case .scrollDown: setActionId("pageDown")
        }
    }

    /// Point this button at a standard action. If it used to send
    /// a custom key that no other button sends, that key stops
    /// showing on the pad (its binding stays in the keybinds list
    /// — the sync would otherwise put a button back for it).
    private func setActionId(_ actionId: String) {
        guard let index = entryIndex else { return }
        hideOrphanedCustomKey()
        layout.buttons[index].actionId = actionId
        onChanged()
    }

    /// Point this button at a letter/digit/space/tab key: the key
    /// is added to the game's custom keys (shown on the pad) when
    /// it isn't there already.
    private func setCustomKey(_ code: Int) {
        guard let index = entryIndex else { return }
        hideOrphanedCustomKey()
        var bindings = KeyBindingsStore.bindings(for: game.folderName)
        if !bindings.customKeys.contains(where: { $0.keyCode == code }) {
            bindings.addCustomKey(code)
        } else if let i = bindings.customKeys.firstIndex(where: { $0.keyCode == code }) {
            bindings.customKeys[i].showOnPad = true
        }
        KeyBindingsStore.save(bindings, for: game.folderName)
        layout.buttons[index].actionId = "key_\(code)"
        onChanged()
    }

    /// Before this button stops sending its current custom key:
    /// when no other pad button sends that key, turn its "show on
    /// pad" off — otherwise the layout sync would immediately add
    /// a fresh button for it and the edit would look undone.
    private func hideOrphanedCustomKey() {
        guard let entry, entry.actionId.hasPrefix("key_"),
              let code = Int(entry.actionId.dropFirst(4)) else { return }
        let othersUseIt = layout.buttons.contains { $0.id != entry.id && $0.actionId == entry.actionId }
        guard !othersUseIt else { return }
        var bindings = KeyBindingsStore.bindings(for: game.folderName)
        if let i = bindings.customKeys.firstIndex(where: { $0.keyCode == code }) {
            bindings.customKeys[i].showOnPad = false
            KeyBindingsStore.save(bindings, for: game.folderName)
        }
    }

    private func deleteButton() {
        guard let index = entryIndex else { return }
        hideOrphanedCustomKey()
        layout.buttons.remove(at: index)
        onChanged()
        dismiss()
    }
}

// MARK: - Key picker

/// The key picker: Letters A–Z, Numbers 0–9,
/// and special keys — Enter, Escape, Shift, Space, Tab, Scroll
/// Up, Scroll Down. Tapping one applies it to the button being
/// edited and pops back to the Edit Button sheet.
struct PadKeyPickerView: View {
    var current: PadKeyChoice?
    var onPick: (PadKeyChoice) -> Void

    @Environment(\.dismiss) private var dismiss

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 7)

    var body: some View {
        List {
            Section {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(65...90, id: \.self) { code in
                        keyCell(.key(code), label: String(UnicodeScalar(UInt8(code))))
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("Letters")
            }
            Section {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(48...57, id: \.self) { code in
                        keyCell(.key(code), label: String(UnicodeScalar(UInt8(code))))
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("Numbers")
            }
            Section {
                LazyVGrid(columns: columns, spacing: 8) {
                    keyCell(.key(13), label: "Enter")
                    keyCell(.key(27), label: "Esc")
                    keyCell(.key(16), label: "Shift")
                    keyCell(.key(32), label: "Space")
                    keyCell(.key(9), label: "Tab")
                    keyCell(.scrollUp, label: "Scroll ↑")
                    keyCell(.scrollDown, label: "Scroll ↓")
                }
                .padding(.vertical, 4)
            } header: {
                Text("Special keys")
            }
        }
        .navigationTitle("Select Key")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func keyCell(_ choice: PadKeyChoice, label: String) -> some View {
        Button {
            onPick(choice)
            dismiss()
        } label: {
            Text(label)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(current == choice ? Color.accentColor : .primary)
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(current == choice ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.12))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(current == choice ? Color.accentColor : .clear, lineWidth: 1.5)
                )
        }
        .buttonStyle(.plain)
    }
}
