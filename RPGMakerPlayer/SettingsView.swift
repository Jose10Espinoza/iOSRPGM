import SwiftUI

/// App settings, reachable from the library ⋯ menu, the game
/// detail page gear, and the ball menu while playing.
///
/// Build 82: a card layout that is iOSRPGM's own — each area is a
/// rounded card with a clear title and a one-line description of
/// what it does, grouped by what the setting DOES (Playing,
/// Library, Storage, About) instead of a plain grouped list.
/// Nothing was removed: every control from the old layout is
/// here, reachable in at most two taps from where it was.
///
/// Every control here is wired to AppSettings and actually applied
/// — there are no dead toggles. Sections are cut to what this app
/// can really do: no Face ID lock, no iCloud sync, no translation,
/// no RTP manager.
struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    /// Games in the library, for the Keybinds picker (bindings
    /// are per game). Empty when the caller doesn't have a list.
    var games: [GameInfo] = []
    /// The game that's open, when Settings is shown mid-game — its
    /// keybinds open directly, with no picker.
    var currentGame: GameInfo? = nil
    @Environment(\.dismiss) private var dismiss

    @State private var showResetConfirm = false
    @State private var searchText = ""
    /// Memory readout (About card): the current headroom before
    /// the jetsam limit. Recomputed every time Settings appears
    /// (see refreshMemoryReadout). There is deliberately no
    /// Increased Memory Limit On/Off row: the SecCode API that would
    /// read the entitlement from the app's own signature
    /// (SecCodeCopySelf / SecCodeCopySigningInformation) is macOS-only
    /// and is not in the iOS SDK — the build failed to compile with
    /// "cannot find type 'SecCode' in scope" — so the check cannot be
    /// implemented that way. The headroom number is the indicator
    /// instead (see GOAL.md Build 70).
    @State private var memoryAvailableText: String = "Unknown"

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if cardMatches("playing gamepad rotate scaling auto-rotate screen fit fill keyboard keybinds haptics touch") {
                        playingCard
                    }
                    if cardMatches("library dark mode layout grid list appearance") {
                        libraryCard
                    }
                    if cardMatches("storage import backup convert media saves") {
                        storageCard
                    }
                    if cardMatches("about app version platform memory libraries reset defaults build") {
                        aboutCard
                    }
                    if !anyCardMatches {
                        Text("No settings match \"\(searchText)\".")
                            .foregroundStyle(.secondary)
                            .padding(.top, 8)
                    }
                }
                .padding(16)
            }
            // Build 84: near-black screen so the cards stand out.
            .scrollContentBackground(.hidden)
            .background(SettingsScreenBackground())
            .searchable(text: $searchText, prompt: "Search settings")
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { refreshMemoryReadout() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog("Reset all settings?", isPresented: $showResetConfirm) {
                Button("Reset to Defaults", role: .destructive) { settings.resetToDefaults() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This restores the library layout, gamepad, gameplay, import and backup settings to their defaults. It doesn't touch your games or saves.")
            }
        }
    }

    /// True when the search query is empty or matches this card's
    /// keywords (title, description, and row labels).
    private func cardMatches(_ keywords: String) -> Bool {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return keywords.lowercased().contains(query.lowercased())
    }

    private var anyCardMatches: Bool {
        cardMatches("playing gamepad rotate scaling auto-rotate screen fit fill keyboard keybinds haptics touch")
            || cardMatches("library dark mode layout grid list appearance")
            || cardMatches("storage import backup convert media saves")
            || cardMatches("about app version platform memory libraries reset defaults build")
    }

    /// One settings card: a title, a one-line description of what
    /// the card does, and the controls. The shared style lives in
    /// SettingsCard.swift (build 84) — the card, not a plain
    /// grouped list, is what makes this layout iOSRPGM's own.
    private func card<Content: View>(title: String, description: String, @ViewBuilder content: @escaping () -> Content) -> some View {
        SettingsCard(title: title, description: description, content: content)
    }

    // MARK: - Playing

    private var playingCard: some View {
        card(title: "Playing", description: "How the game plays and how the on-screen controls feel.") {
            Toggle("Auto-rotate in games", isOn: $settings.autoRotate)
            SettingsCardDivider()
            VStack(alignment: .leading, spacing: 4) {
                Text("Screen scaling")
                    .font(.subheadline)
                Picker("Screen scaling", selection: $settings.scaling) {
                    Text("Fit").tag(AppSettings.Scaling.fit)
                    Text("Fill").tag(AppSettings.Scaling.fill)
                }
                .pickerStyle(.segmented)
                Text("Fit shows the whole game with bars on the sides. Fill zooms in until the screen is covered, cropping the edges. Turning off auto-rotate locks games to landscape.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            SettingsCardDivider()
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("Gamepad size", value: String(format: "%.1fx", settings.padSize))
                Slider(value: $settings.padSize, in: 0.8...1.4, step: 0.05)
            }
            SettingsCardDivider()
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("Gamepad opacity", value: "\(Int(settings.padOpacity * 100))%")
                Slider(value: $settings.padOpacity, in: 0.3...1.0, step: 0.05)
            }
            Text("Gamepad size and opacity apply the next time you open a game.")
                .font(.caption)
                .foregroundStyle(.secondary)
            SettingsCardDivider()
            Toggle("Auto-activate gamepad", isOn: $settings.autoActivatePad)
            SettingsCardDivider()
            Toggle("Haptics on pad press", isOn: $settings.hapticsEnabled)
            SettingsCardDivider()
            Toggle("Touch game while pad is open", isOn: $settings.touchWithPad)
            Text("Turning off \"Touch game while pad is open\" makes the pad take over the screen — only its buttons work until you close it.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let currentGame {
                SettingsCardDivider()
                // Build 100: the movement control for THIS game —
                // the classic cross D-pad or an analog joystick.
                // Per game, stored on the game's pad layout; the
                // pad picks it up when the layout is next read.
                VStack(alignment: .leading, spacing: 4) {
                    Text("Movement control")
                        .font(.subheadline)
                    Picker("Movement control", selection: Binding(
                        get: {
                            PadLayoutStore.controlStyle(
                                for: currentGame.folderName,
                                bindings: KeyBindingsStore.bindings(for: currentGame.folderName)
                            )
                        },
                        set: { style in
                            PadLayoutStore.setControlStyle(
                                style, for: currentGame.folderName,
                                bindings: KeyBindingsStore.bindings(for: currentGame.folderName)
                            )
                        }
                    )) {
                        Text("D-pad").tag(PadControlStyle.dPad)
                        Text("Joystick").tag(PadControlStyle.joystick)
                    }
                    .pickerStyle(.segmented)
                    Text("The joystick is an analog stick that springs back to centre. It moves the same way as the D-pad — tilt to walk, release to stop.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                SettingsCardDivider()
                NavigationLink {
                    KeybindsView(game: currentGame)
                } label: {
                    Label("Keybinds", systemImage: "key.fill")
                }
            } else if games.count == 1, let game = games.first {
                SettingsCardDivider()
                NavigationLink {
                    KeybindsView(game: game)
                } label: {
                    Label("Keybinds", systemImage: "key.fill")
                }
            } else if !games.isEmpty {
                SettingsCardDivider()
                NavigationLink {
                    KeybindsGamePickerView(games: games)
                } label: {
                    Label("Keybinds", systemImage: "key.fill")
                }
            }
            if !games.isEmpty || currentGame != nil {
                Text("Keybinds are per game: bind any action to a keyboard key or a controller button. The keybind editor is also in the ball menu while playing.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Library

    private var libraryCard: some View {
        card(title: "Library", description: "How your game collection looks.") {
            Toggle("Dark mode", isOn: $settings.darkMode)
            SettingsCardDivider()
            VStack(alignment: .leading, spacing: 4) {
                Text("Library layout")
                    .font(.subheadline)
                Picker("Library layout", selection: $settings.libraryLayoutGrid) {
                    Text("Grid").tag(true)
                    Text("List").tag(false)
                }
                .pickerStyle(.segmented)
            }
            Text("Dark mode is the dark grey theme. Turn it off to follow the system appearance.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Storage

    private var storageCard: some View {
        card(title: "Storage", description: "What the app does with your files when games arrive and saves happen.") {
            Toggle("Convert media at import", isOn: $settings.convertMediaAtImport)
            SettingsCardDivider()
            Toggle("Auto backup saves", isOn: $settings.autoBackupSaves)
            Text("Converting media at import makes each game's audio and movies playable files on disk — .ogg audio becomes .m4a and .webm movies become .mp4, both converted on the phone in one pass — so they play natively. When it's off, imports skip conversion and the game relies on the built-in decoder for audio while playing, and its title movies won't play at all. Auto backup saves a copy of your save data to Files (Documents/Saves) every time a game starts.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - About

    private var aboutCard: some View {
        card(title: "About", description: "This app, its memory, and a way back to defaults.") {
            LabeledContent("App", value: "iOSRPGM")
            SettingsCardDivider()
            LabeledContent("Version", value: AppBuildInfo.displayedBuildLabel)
            SettingsCardDivider()
            LabeledContent("Platform", value: "iPhone")
            SettingsCardDivider()
            LabeledContent("Memory available", value: memoryAvailableText)
            SettingsCardDivider()
            LabeledContent("Open source libraries", value: "ZIPFoundation, libogg, libvorbis, libvpx, libnestegg, BZip2, Zstd, LZMA SDK, ogg-vorbis-decoder, lz-string")
            Text("Memory available is the headroom before iOS closes the app for using too much RAM, refreshed each time Settings opens.")
                .font(.caption)
                .foregroundStyle(.secondary)
            SettingsCardDivider()
            Button(role: .destructive) {
                showResetConfirm = true
            } label: {
                Label("Reset to Defaults", systemImage: "arrow.uturn.backward")
            }
            SettingsCardDivider()
            LabeledContent("Build", value: "\(AppBuildInfo.displayedBuildNumber)")
            Text("The build installed on this phone. Check this number to confirm which build you are testing.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Memory readout

    /// Recompute the Memory readout. Called every time Settings
    /// appears: the headroom changes as the process allocates, so a
    /// launch-time value would go stale.
    private func refreshMemoryReadout() {
        let bytes = os_proc_available_memory()
        memoryAvailableText = bytes > 0
            ? String(format: "%.1f GB", Double(bytes) / 1_073_741_824)
            : "Unknown"
    }
}
