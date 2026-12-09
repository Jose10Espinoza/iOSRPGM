import SwiftUI
import Security

/// App settings, reachable from the library ⋯ menu.
///
/// Every control here is wired to AppSettings and actually applied
/// — there are no dead toggles. Sections mirror what Jose asked for
/// from RPGPlayer's settings, cut to what this app can really do:
/// no Face ID lock, no iCloud sync, no translation, no RTP manager.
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
    /// Memory readout (About section): whether the installed app
    /// carries the Increased Memory Limit entitlement, and the
    /// current headroom before the jetsam limit. Recomputed every
    /// time Settings appears (see refreshMemoryReadout).
    @State private var memoryLimitOn: Bool? = nil
    @State private var memoryAvailableText: String = "Unknown"

    var body: some View {
        NavigationStack {
            List {
                appearanceSection
                controlsSection
                gameplaySection
                importBackupSection
                aboutSection
                buildSection
            }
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

    // MARK: - Appearance

    private var appearanceSection: some View {
        Section {
            Toggle("Dark mode", isOn: $settings.darkMode)
            Picker("Library layout", selection: $settings.libraryLayoutGrid) {
                Text("Grid").tag(true)
                Text("List").tag(false)
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Appearance")
        } footer: {
            Text("Dark mode is the purple dark theme. Turn it off to follow the system appearance.")
        }
    }

    // MARK: - Controls

    private var controlsSection: some View {
        Section {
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
            Text("Controls")
        } footer: {
            Text("Gamepad size and opacity apply the next time you open a game. Turning off \"Touch game while pad is open\" makes the pad take over the screen — only its buttons work until you close it. Keybinds are per game: bind any action to a keyboard key or a controller button. The keybind editor is also in the ball menu while playing.")
        }
    }

    // MARK: - Gameplay

    private var gameplaySection: some View {
        Section {
            Toggle("Auto-rotate in games", isOn: $settings.autoRotate)
            Picker("Screen scaling", selection: $settings.scaling) {
                Text("Fit").tag(AppSettings.Scaling.fit)
                Text("Fill").tag(AppSettings.Scaling.fill)
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Gameplay")
        } footer: {
            Text("Fit shows the whole game with bars on the sides, as today. Fill zooms in until the screen is covered, cropping the edges. Turning off auto-rotate locks games to landscape.")
        }
    }

    // MARK: - Import & Backup

    private var importBackupSection: some View {
        Section {
            Toggle("Convert media at import", isOn: $settings.convertMediaAtImport)
            Toggle("Auto backup saves", isOn: $settings.autoBackupSaves)
        } header: {
            Text("Import & Backup")
        } footer: {
            Text("Converting media at import makes each game's audio and movies playable files on disk — .ogg audio becomes .m4a and .webm movies become .mp4, both converted on the phone in one pass — so they play natively. When it's off, imports skip conversion and the game relies on the built-in decoder for audio while playing, and its title movies won't play at all. Auto backup saves a copy of your save data to Files (Documents/Saves) every time a game starts.")
        }
    }

    // MARK: - About

    private var aboutSection: some View {
        Section {
            LabeledContent("App", value: "iOSRPGM")
            LabeledContent("Version", value: AppBuildInfo.displayedBuildLabel)
            LabeledContent("Platform", value: "iPhone")
            LabeledContent("Increased Memory Limit", value: memoryLimitText)
            LabeledContent("Memory available", value: memoryAvailableText)
            Button(role: .destructive) {
                showResetConfirm = true
            } label: {
                Label("Reset to Defaults", systemImage: "arrow.uturn.backward")
            }
        } header: {
            Text("About")
        } footer: {
            Text("Increased Memory Limit shows whether the installed app carries Apple's increased-memory-limit entitlement — On means iOS lets it use more RAM before closing it. Memory available is the headroom before that limit, refreshed each time Settings opens.")
        }
    }

    // MARK: - Build

    /// The build installed on this phone, as the very last row of
    /// Settings. Display-only — Jose checks this number to confirm
    /// which build he is testing. The number comes from the bundle
    /// (stamped at build time from AppBuildInfo), falling back to
    /// the AppBuildInfo constant when the bundle is unstamped.
    private var buildSection: some View {
        Section {
            LabeledContent("Build", value: "\(AppBuildInfo.displayedBuildNumber)")
        } footer: {
            Text("The build installed on this phone. Check this number to confirm which build you are testing.")
        }
    }

    // MARK: - Memory readout

    /// "On" / "Off" / "Unknown" for the Increased Memory Limit row.
    /// "Unknown" means the signing information could not be read —
    /// a failure of the check, never evidence the entitlement is
    /// absent, so it is never shown as "Off".
    private var memoryLimitText: String {
        switch memoryLimitOn {
        case true: return "On"
        case false: return "Off"
        case nil: return "Unknown"
        }
    }

    /// Recompute the Memory readout. Called every time Settings
    /// appears: the headroom changes as the process allocates, so a
    /// launch-time value would go stale.
    private func refreshMemoryReadout() {
        memoryLimitOn = MemoryReadout.increasedMemoryLimitOn()
        let bytes = os_proc_available_memory()
        memoryAvailableText = bytes > 0
            ? String(format: "%.1f GB", Double(bytes) / 1_073_741_824)
            : "Unknown"
    }
}

/// Runtime memory readout for the Settings About section.
private enum MemoryReadout {
    /// Whether com.apple.developer.kernel.increased-memory-limit
    /// is present in the app's own code signature.
    /// - true: the installed app carries the entitlement (On).
    /// - false: the signature's entitlements dictionary is present
    ///   but does not contain the entitlement (Off).
    /// - nil: the signing information could not be read at all
    ///   (Unknown) — a failure of the check, not evidence the
    ///   entitlement is absent. Callers must display "Unknown",
    ///   never "Off", for nil.
    ///
    /// Uses the Security framework (SecCodeCopySelf +
    /// SecCodeCopySigningInformation) and reads the entitlements
    /// dictionary from the returned signing information. This is the
    /// definitive check of whether the installed app carries the
    /// entitlement — it reads what iOS actually signed, not what the
    /// IPA asked for.
    static func increasedMemoryLimitOn() -> Bool? {
        var code: SecCode?
        guard SecCodeCopySelf(kSecCSDefaultFlags, &code) == errSecSuccess,
              let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, kSecCSSigningInformation, &info) == errSecSuccess,
              let info else { return nil }
        guard let entitlements = (info as NSDictionary)[kSecCodeInfoEntitlements as String] as? NSDictionary else {
            return nil
        }
        // The entitlement key is present-and-true only when the
        // installed app was signed with it. Absent (or false) means
        // the app does not carry it.
        return (entitlements["com.apple.developer.kernel.increased-memory-limit"] as? Bool) == true
    }
}
