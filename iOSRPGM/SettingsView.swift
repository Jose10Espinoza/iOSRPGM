import SwiftUI

/// App settings, reachable from the library ⋯ menu, the game
/// detail page gear, and the ball menu while playing.
///
/// Build 102: a native grouped List with real titled Sections
/// (Playing, Appearance, Import & Saves, About) — the build 82
/// card layout read as one grey blob per box and the Dark Mode
/// toggle sat under "Library" where it didn't belong. Long
/// explanations now live in section footers instead of inline
/// captions between controls. Nothing was removed: every control
/// from the old layout is here, in the same order, reachable in
/// at most two taps from where it was. (The card style in
/// SettingsCard.swift stays — the per-game Game Settings sheet
/// still uses it.)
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
    /// Memory readout (About section): the current headroom before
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
            List {
                if sectionMatches("playing gamepad rotate scaling auto-rotate screen fit fill keyboard keybinds haptics touch") {
                    playingSection
                }
                if sectionMatches("appearance dark light system mode layout grid list") {
                    appearanceSection
                }
                if sectionMatches("import saves backup convert media storage") {
                    importSavesSection
                }
                if sectionMatches("bisect debug animation black screen reserve lookahead guard eviction pass-through cache") {
                    bisectSection
                }
                if sectionMatches("known game fixes route watchdog story repair soft-lock dinner restroom") {
                    gameFixesSection
                }
                if sectionMatches("about app version platform memory libraries reset defaults build") {
                    aboutSection
                }
                if !anySectionMatches {
                    Text("No settings match \"\(searchText)\".")
                        .foregroundStyle(.secondary)
                }
            }
            .listStyle(.insetGrouped)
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
        // Build 103: the Appearance picker must stick in this
        // sheet too, not just the Library. A sheet does not
        // reliably inherit the presenter's preferredColorScheme,
        // so the modifier goes on this sheet's own root as well.
        .preferredColorScheme(settings.appearance.colorScheme)
    }

    /// True when the search query is empty or matches this
    /// section's keywords (title and row labels).
    private func sectionMatches(_ keywords: String) -> Bool {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return keywords.lowercased().contains(query.lowercased())
    }

    private var anySectionMatches: Bool {
        sectionMatches("playing gamepad rotate scaling auto-rotate screen fit fill keyboard keybinds haptics touch")
            || sectionMatches("appearance dark light system mode layout grid list")
            || sectionMatches("import saves backup convert media storage")
            || sectionMatches("bisect debug animation black screen reserve lookahead guard eviction pass-through cache")
            || sectionMatches("known game fixes route watchdog story repair soft-lock dinner restroom")
            || sectionMatches("about app version platform memory libraries reset defaults build")
    }

    // MARK: - Playing

    private var playingSection: some View {
        Section {
            Toggle("Auto-rotate in games", isOn: $settings.autoRotate)
            VStack(alignment: .leading, spacing: 4) {
                Text("Screen scaling")
                    .font(.subheadline)
                Picker("Screen scaling", selection: $settings.scaling) {
                    Text("Fit").tag(AppSettings.Scaling.fit)
                    Text("Fill").tag(AppSettings.Scaling.fill)
                }
                .pickerStyle(.segmented)
            }
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("Gamepad size", value: String(format: "%.1fx", settings.padSize))
                Slider(value: $settings.padSize, in: 0.8...1.4, step: 0.05)
            }
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("Gamepad opacity", value: "\(Int(settings.padOpacity * 100))%")
                Slider(value: $settings.padOpacity, in: 0.3...1.0, step: 0.05)
            }
            Toggle("Auto-activate gamepad", isOn: $settings.autoActivatePad)
            Toggle("Haptics on pad press", isOn: $settings.hapticsEnabled)
            Toggle("Touch game while pad is open", isOn: $settings.touchWithPad)
            if let currentGame {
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
                }
                NavigationLink {
                    KeybindsView(game: currentGame)
                } label: {
                    Label("Keybinds", systemImage: "key.fill")
                }
            } else if games.count == 1, let game = games.first {
                NavigationLink {
                    KeybindsView(game: game)
                } label: {
                    Label("Keybinds", systemImage: "key.fill")
                }
            } else if !games.isEmpty {
                NavigationLink {
                    KeybindsGamePickerView(games: games)
                } label: {
                    Label("Keybinds", systemImage: "key.fill")
                }
            }
        } header: {
            Text("Playing")
        } footer: {
            Text("Fit shows the whole game with bars on the sides. Fill zooms in until the screen is covered, cropping the edges. Turning off auto-rotate locks games to landscape. Gamepad size and opacity apply the next time you open a game. Turning off \"Touch game while pad is open\" makes the pad take over the screen — only its buttons work until you close it. The joystick is an analog stick that springs back to centre; it moves the same way as the D-pad — tilt to walk, release to stop. Keybinds are per game: bind any action to a keyboard key or a controller button. The keybind editor is also in the ball menu while playing.")
        }
    }

    // MARK: - Appearance

    private var appearanceSection: some View {
        Section {
            // Build 102: Dark / Light / System. The old Dark Mode
            // toggle was a Bool that could only force Dark or
            // follow the system — with the phone in system Dark
            // Mode, OFF still showed dark, so Light was
            // unreachable and the toggle looked dead. The picker
            // switches immediately on tap (ContentView reads the
            // same setting through preferredColorScheme).
            Picker("Appearance", selection: $settings.appearance) {
                ForEach(AppSettings.Appearance.allCases, id: \.self) { mode in
                    Text(mode.name).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            VStack(alignment: .leading, spacing: 4) {
                Text("Library layout")
                    .font(.subheadline)
                Picker("Library layout", selection: $settings.libraryLayoutGrid) {
                    Text("Grid").tag(true)
                    Text("List").tag(false)
                }
                .pickerStyle(.segmented)
            }
        } header: {
            Text("Appearance")
        } footer: {
            Text("System follows the phone's appearance. Dark is the dark grey theme; Light is the light theme.")
        }
    }

    // MARK: - Import & Saves

    private var importSavesSection: some View {
        Section {
            Toggle("Convert media at import", isOn: $settings.convertMediaAtImport)
            Toggle("Auto backup saves", isOn: $settings.autoBackupSaves)
        } header: {
            Text("Import & Saves")
        } footer: {
            Text("Converting media at import makes each game's audio and movies playable files on disk — .ogg audio becomes .m4a and .webm movies become .mp4, both converted on the phone in one pass — so they play natively. When it's off, imports skip conversion and the game relies on the built-in decoder for audio while playing, and its title movies won't play at all. Auto backup saves a copy of your save data to Files (Documents/Saves) every time a game starts.")
        }
    }

    // MARK: - Animation bisect (build 109)

    /// Claude's bisect: one switch per suspect part of the
    /// image-cache layer. All off = build 107 behaviour. Each
    /// change is logged and applies at the next game launch.
    private var bisectSection: some View {
        Section {
            Toggle("A: Reserve deferral OFF", isOn: $settings.bisectReserveDeferralOff)
            Toggle("B: Lookahead OFF", isOn: $settings.bisectLookaheadOff)
            Toggle("C: DrawImage guard OFF", isOn: $settings.bisectDrawImageGuardOff)
            Toggle("D: Sequence eviction OFF", isOn: $settings.bisectSequenceEvictionOff)
            Toggle("E: Cache pass-through", isOn: $settings.bisectCachePassThrough)
            Toggle("F: Purge-state fix", isOn: $settings.bisectPurgeStateFix)
            Toggle("G: Sequence ring OFF", isOn: $settings.bisectSequenceRingOff)
            Toggle("H: Menu art resident", isOn: $settings.bisectMenuResident)
            Toggle("I: Sweep cap 40", isOn: $settings.bisectSweepCap)
            Toggle("J: COAS window loading", isOn: $settings.bisectCoasWindow)
            Toggle("K: No actionSeq reserve", isOn: $settings.bisectNoSeqReserve)
        } header: {
            Text("Animation Bisect (Debug)")
        } footer: {
            Text("For the black-screen animation test. All switches off is the normal behaviour. Turn ONE on, reopen the game, run the scene about 60 seconds, and note black or not — the switch state is written to the debug log at launch and on every change. D and E leave memory unbounded, so keep those runs short or iOS may kill the game. C can bring back the drawImage crash. F is the purge-state fix: cleared frames are marked purged so the engine reloads them instead of drawing them black. G turns off the build 113 sequence ring (on by default): sequence frames live in a bounded ring exempt from general eviction. H keeps menu art (Menu__* / system) resident for the whole session instead of re-fetching ~900 frames on every menu open. I caps each registry sweep at 40 clears, spreading a bulk release over several ticks. J loads a sequence sprite's frames only in a ±6 window around the current frame (the rest are placeholders, resolved as the animation plays) instead of all frames at creation. K makes action-sequence reserves register intent only, creating no Bitmaps at reserve time. Changes apply when the game is next opened.")
        }
    }

    // MARK: - Known game fixes (build 152)

    /// Player-side workarounds for game-data bugs proven from a
    /// game's own event data (Claude's Dec 29 review + the desktop
    /// playthrough). Both default ON: they only fire on a proven
    /// wedge / soft-lock, and both write a line to the diagnostics
    /// log when they fire. Changes apply when the game is next
    /// opened. Turning a fix off leaves the game's original
    /// behaviour in place — including the bug.
    private var gameFixesSection: some View {
        Section {
            Toggle("Route watchdog", isOn: $settings.gameFixRouteWatchdog)
            Toggle("Story repair", isOn: $settings.gameFixStoryRepair)
        } header: {
            Text("Known game fixes")
        } footer: {
            Text("Route watchdog: if a character is ordered down a move route it can never finish (a blocked tile, non-skippable route) and hasn't moved for about 3 seconds, the route is skipped so the scene can continue — the same skip the restroom fix uses, for any event. Story repair: stops one game's family dinner from advancing the story twice and skipping its send-off (which strands the player with nowhere to go), and repairs a save already stranded there by moving the story back one step so the send-off plays. Both fixes are logged in the diagnostics file when they fire.")
        }
    }

    // MARK: - About

    private var aboutSection: some View {
        Section {
            LabeledContent("App", value: "iOSRPGM")
            LabeledContent("Version", value: AppBuildInfo.displayedBuildLabel)
            LabeledContent("Platform", value: "iPhone")
            LabeledContent("Memory available", value: memoryAvailableText)
            LabeledContent("Open source libraries", value: "ZIPFoundation, libogg, libvorbis, libvpx, libnestegg, BZip2, Zstd, LZMA SDK, ogg-vorbis-decoder, lz-string")
            Button(role: .destructive) {
                showResetConfirm = true
            } label: {
                Label("Reset to Defaults", systemImage: "arrow.uturn.backward")
            }
            LabeledContent("Build", value: "\(AppBuildInfo.displayedBuildNumber)")
        } header: {
            Text("About")
        } footer: {
            Text("Memory available is the headroom before iOS closes the app for using too much RAM, refreshed each time Settings opens. The build installed on this phone — check this number to confirm which build you are testing.")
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
