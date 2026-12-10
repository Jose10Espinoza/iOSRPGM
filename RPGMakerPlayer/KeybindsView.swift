import SwiftUI
import GameController

/// The keybind editor (build 26): every bindable game action, with
/// no fixed limit — the standard RPG Maker set plus the game's
/// custom letter keys (SAO: A/W/P/T, and any other letter, added
/// here). Tap an action, then press a keyboard key or a controller
/// button: that becomes the binding. A key or button already bound
/// to another action moves to the new one — one input, one action.
///
/// Two ways in: the app Settings screen (pick a game first) and
/// mid-game from the floating ball menu. Editing
/// mid-game never reloads or restarts the game: the editor is a
/// sheet over the running player, and every change is applied live
/// (the web view's remap table and the controller manager are
/// refreshed by the caller's `onChanged`).
///
/// Capture: keyboard keys come through the same hidden-text-field
/// key sink the in-game keyboard uses (GameKeyboardBridge), so the
/// on-screen keyboard and a hardware keyboard both work;
/// controller buttons come through the GameControllerManager's
/// capture mode, which reports the next press instead of sending
/// it to the game.
final class KeybindsModel: ObservableObject {
    let game: GameInfo
    var onChanged: () -> Void

    @Published var bindings: KeyBindings
    @Published var listeningFor: String?
    @Published var addingCustomKey = false
    @Published var controllerConnected = false
    /// Result of the last "Detect game keys" run, shown under the
    /// button (build 85). Nil until the user runs it.
    @Published var detectionMessage: String?

    /// The live manager when editing mid-game, or a temporary one
    /// the model owns when editing from Settings (no player open).
    private var manager: GameControllerManager?
    private var ownsManager = false

    init(game: GameInfo, controllerManager: GameControllerManager?, onChanged: @escaping () -> Void) {
        self.game = game
        self.onChanged = onChanged
        self.bindings = KeyBindingsStore.bindings(for: game.folderName)
        self.manager = controllerManager
        refreshControllerPresence()
        if manager == nil {
            let temp = GameControllerManager()
            temp.start()
            manager = temp
            ownsManager = true
        }
    }

    deinit {
        if ownsManager { manager?.stop() }
    }

    var isListening: Bool { listeningFor != nil || addingCustomKey }

    func refreshControllerPresence() {
        controllerConnected = GCController.controllers().first != nil
    }

    func startListening(for action: BindableAction) {
        refreshControllerPresence()
        listeningFor = action.id
        addingCustomKey = false
        manager?.beginCapture { [weak self] button in
            self?.captureController(button)
        }
    }

    func startAddingCustomKey() {
        listeningFor = nil
        addingCustomKey = true
        // No controller capture: a controller button cannot be a
        // letter key — only the keyboard is listened to here.
    }

    func stopListening() {
        listeningFor = nil
        addingCustomKey = false
        manager?.cancelCapture()
    }

    /// A key typed while listening. Letters, digits and space only
    /// — backspace/return are ignored (they are not bindable keys).
    func captureKeyboard(_ code: Int) {
        guard isListening else { return }
        guard (65...90).contains(code) || (48...57).contains(code) || code == 32 else { return }
        if addingCustomKey {
            if !bindings.customKeys.contains(where: { $0.keyCode == code }) {
                bindings.addCustomKey(code)
                save()
            }
        } else if let id = listeningFor, let action = bindings.action(id: id) {
            bindings.setKeyboardKey(code, for: action)
            save()
        }
        stopListening()
    }

    func captureController(_ button: ControllerButton) {
        guard let id = listeningFor, let action = bindings.action(id: id) else { return }
        bindings.setControllerButton(button, for: action)
        save()
        stopListening()
    }

    func reset(action: BindableAction) {
        bindings.reset(action: action)
        save()
    }

    func resetAll() {
        bindings = .defaults()
        save()
    }

    func removeCustomKey(_ code: Int) {
        bindings.removeCustomKey(code)
        save()
    }

    func setShowOnPad(_ show: Bool, for code: Int) {
        if let index = bindings.customKeys.firstIndex(where: { $0.keyCode == code }) {
            bindings.customKeys[index].showOnPad = show
            save()
        }
    }

    /// Re-run the build-85 key detector for this game (for when
    /// plugins changed after import) and add any newly found keys
    /// without duplicating the ones already there. Runs on a
    /// background task — a game with hundreds of plugins takes a
    /// moment to scan — and reports the result in
    /// `detectionMessage`.
    func detectGameKeys() {
        detectionMessage = "Detecting game keys…"
        let game = self.game
        Task.detached {
            let report = KeybindDetector.detectAndApply(game: game)
            await MainActor.run { [weak self] in
                guard let self else { return }
                // The detector saved to the store; reload so the
                // new keys (marked with their plugin) show here.
                self.bindings = KeyBindingsStore.bindings(for: game.folderName)
                if !report.added.isEmpty {
                    let keys = report.added.map { KeyBindings.keyLabel(for: $0.keyCode) }.joined(separator: ", ")
                    self.detectionMessage = "Found \(report.added.count) game key\(report.added.count == 1 ? "" : "s"): \(keys)."
                } else if !report.detected.isEmpty {
                    self.detectionMessage = "No new keys — the game's keys are already on the pad."
                } else {
                    self.detectionMessage = "No extra keys found in this game's plugins."
                }
                self.onChanged()
            }
        }
    }

    private func save() {
        KeyBindingsStore.save(bindings, for: game.folderName)
        onChanged()
    }
}

struct KeybindsView: View {
    @StateObject private var model: KeybindsModel
    @Environment(\.dismiss) private var dismiss
    @State private var showResetAllConfirm = false

    init(game: GameInfo, controllerManager: GameControllerManager? = nil, onChanged: @escaping () -> Void = {}) {
        _model = StateObject(wrappedValue: KeybindsModel(
            game: game, controllerManager: controllerManager, onChanged: onChanged
        ))
    }

    var body: some View {
        VStack(spacing: 0) {
            List {
                if model.isListening {
                    listeningSection
                }
                actionsSection
                customKeysSection
                resetSection
            }
            // Hidden key sink: when listening, it becomes first
            // responder so the iOS keyboard appears (and a hardware
            // keyboard's keys flow through it), and every key typed
            // is captured as the binding. Invisible and inert
            // otherwise.
            GameKeyboardBridge(
                active: model.isListening,
                onKey: { model.captureKeyboard($0) },
                onText: { _ in }
            )
            .frame(height: 1)
        }
        .navigationTitle("Keybinds")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") { dismiss() }
            }
        }
        .onDisappear { model.stopListening() }
        .confirmationDialog("Reset all keybinds?", isPresented: $showResetAllConfirm) {
            Button("Reset to Defaults", role: .destructive) { model.resetAll() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This restores every action for “\(model.game.title)” to the RPG Maker defaults. Custom keys you added are removed.")
        }
    }

    // MARK: - Listening banner

    private var listeningSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(listeningTitle)
                    .font(.headline)
                    .foregroundStyle(Color.accentColor)
                if model.addingCustomKey {
                    Text("Press a letter, digit or space on the keyboard — that letter becomes a new custom key you can bind.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Press a keyboard key or a controller button — that becomes this action's binding.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !model.controllerConnected {
                        Text("No controller connected — pair one in iOS Settings → Bluetooth to bind controller buttons.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Button("Cancel") { model.stopListening() }
                    .font(.caption.weight(.semibold))
            }
        }
    }

    private var listeningTitle: String {
        if model.addingCustomKey {
            return "Listening — press a key for a new custom key"
        }
        if let id = model.listeningFor,
           let action = model.bindings.action(id: id) {
            return "Listening — press a key for “\(action.title)”"
        }
        return "Listening…"
    }

    // MARK: - Standard actions

    private var actionsSection: some View {
        Section {
            ForEach(KeyBindings.standardButtons.map(BindableAction.standard)) { action in
                actionRow(action)
            }
        } header: {
            Text("Game actions — \(model.game.title)")
        } footer: {
            Text("Tap an action, then press a keyboard key or a controller button. A key or button already bound to another action moves to the new one. Bindings apply immediately if you're editing mid-game, or the next time the game opens.")
        }
    }

    // MARK: - Custom keys

    private var customKeysSection: some View {
        Section {
            ForEach(model.bindings.customKeys) { custom in
                customKeyRow(BindableAction.customKey(custom.keyCode), showOnPad: custom.showOnPad, sourcePlugin: custom.sourcePlugin)
            }
            .onDelete { indexSet in
                for index in indexSet {
                    model.removeCustomKey(model.bindings.customKeys[index].keyCode)
                }
            }
            Button {
                model.startAddingCustomKey()
            } label: {
                Label("Add a custom key", systemImage: "plus")
            }
            Button {
                model.detectGameKeys()
            } label: {
                Label("Detect game keys", systemImage: "magnifyingglass")
            }
            if let message = model.detectionMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Custom keys")
        } footer: {
            Text(customKeysFooter)
        }
    }

    /// The footer for the Custom keys section. When the game has
    /// auto-detected keys it says so in one line — and states the
    /// honest limits in the UI, not just the log: a key used in
    /// only one scene still gets a button, and keys hidden inside
    /// obfuscated plugin code can't be found (add those by hand).
    private var customKeysFooter: String {
        var text = "Custom keys send a letter key to the game — what each does depends on the game. In SAO, A is auto-dialogue, W skips dialogue, P toggles the UI, and T opens the phone. Turn “Pad” on to show a button for the key on the on-screen gamepad. Swipe a key to delete it."
        if model.bindings.customKeys.contains(where: { $0.sourcePlugin != nil }) {
            text += "\n\nKeys found in this game's plugins — edit or remove them here. A key used in only one scene still gets a button, and keys hidden in obfuscated plugin code can't be found — add those by hand."
        }
        return text
    }

    // MARK: - Reset

    private var resetSection: some View {
        Section {
            Button(role: .destructive) {
                showResetAllConfirm = true
            } label: {
                Label("Reset All to Defaults", systemImage: "arrow.uturn.backward")
            }
        }
    }

    // MARK: - Rows

    private func actionRow(_ action: BindableAction) -> some View {
        HStack {
            Button {
                model.startListening(for: action)
            } label: {
                actionLabel(action)
            }
            .buttonStyle(.plain)
            if isCustomized(action) {
                Button("Reset") { model.reset(action: action) }
                    .font(.caption.weight(.semibold))
            }
        }
    }

    private func customKeyRow(_ action: BindableAction, showOnPad: Bool, sourcePlugin: String?) -> some View {
        HStack {
            Button {
                model.startListening(for: action)
            } label: {
                actionLabel(
                    action,
                    subtitle: sourcePlugin.map { "Auto-detected from \($0)" },
                    autoBadge: sourcePlugin != nil
                )
            }
            .buttonStyle(.plain)
            Toggle("Pad", isOn: Binding(
                get: { showOnPad },
                set: { model.setShowOnPad($0, for: action.nativeKeyCode) }
            ))
            .labelsHidden()
            if isCustomized(action) {
                Button("Reset") { model.reset(action: action) }
                    .font(.caption.weight(.semibold))
            }
        }
    }

    private func actionLabel(_ action: BindableAction, subtitle: String? = nil, autoBadge: Bool = false) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(action.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    if autoBadge {
                        Text("Auto")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.2), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }
                }
                Text(subtitle ?? action.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                if model.listeningFor == action.id {
                    Text("Listening…")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                } else {
                    Text("Key: \(KeyBindings.keyLabel(for: model.bindings.keyboardKey(for: action)))")
                        .font(.caption.weight(.semibold))
                    if let controller = model.bindings.controllerButton(for: action) {
                        Text("Controller: \(controller.displayName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Controller: —")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .contentShape(Rectangle())
    }

    /// True when this action differs from its defaults (a
    /// different keyboard key, or a different controller button
    /// than the default — including a bound button where the
    /// default is none).
    private func isCustomized(_ action: BindableAction) -> Bool {
        if model.bindings.keyboardKey(for: action) != action.nativeKeyCode {
            return true
        }
        let current = model.bindings.controllerButton(for: action)
        if case .button(let button) = action.gameAction {
            return current != KeyBindings.defaultControllerButton(for: button)
        }
        return current != nil
    }
}

/// Game picker for the Settings route: bindings are per game, so
/// the library Settings asks which game's keybinds to edit. The
/// in-game route (ball menu) skips this — it edits the game
/// that's open.
struct KeybindsGamePickerView: View {
    let games: [GameInfo]

    var body: some View {
        List(games) { game in
            NavigationLink {
                KeybindsView(game: game)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(game.title)
                        .font(.headline)
                    Text("RPG Maker \(game.engine.displayName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Keybinds")
        .navigationBarTitleDisplayMode(.inline)
    }
}
