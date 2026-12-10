import SwiftUI

/// Game detail page: tapping a library card opens this instead of
/// launching straight into the game — big cover art, title, engine
/// badge, the active Save Profile card (name, save count,
/// last-modified), a New Profile button, a big Play button, and
/// Manage Saves + Plugins + Game Settings buttons, plus Gallery and
/// Mods (builds 77/79) and Favorite + Report Issue (build 81).
/// Top bar: close (X) and a settings gear.
///
/// Play presents the player from THIS page (a fullScreenCover
/// owned by the detail view). Build 23 did it the other way —
/// dismiss the detail sheet, then present the player from the
/// library on the next runloop — and the sheet's dismissal tore
/// the player down ~26 ms after it appeared (the log: "player
/// disappeared" before any navigation, server stopped, then the
/// preload load failed -1004). The player must never be presented
/// while its presenter is being dismissed, so the detail sheet
/// stays up underneath the player now; exiting the player returns
/// here, and X goes back to the library.
///
/// The Favorite button toggles the same flag the long-press menu
/// uses (build 77) — same stored flag, same star, same sort to
/// the top of the library.
struct GameDetailView: View {
    let game: GameInfo

    @Environment(\.dismiss) private var dismiss
    /// Build 90: the rotation-reliable orientation signal.
    /// On iPhone verticalSizeClass is .regular in portrait and
    /// .compact in landscape, and it updates on rotation on all
    /// models including Max. This is NOT horizontalSizeClass —
    /// that is the unreliable one build 89 avoided. GeometryReader
    /// width > height is also not a reliable rotation signal
    /// (build 89): it let the layout switch but the CoverImage
    /// kept a stale landscape frame when rotating back.
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// Build 81: observed so the Favorite button re-renders when
    /// the flag changes (here or from the long-press menu).
    @ObservedObject private var settings = AppSettings.shared

    @State private var profile: String = ""
    @State private var profiles: [String] = []
    @State private var saveCount = 0
    @State private var lastModified: Date?
    @State private var showSaves = false
    /// Build 82: Plugins and Game Settings are separate screens
    /// now (the old combined "Plugins & Settings" sheet is split).
    @State private var showPlugins = false
    @State private var showGameSettings = false
    @State private var showSettings = false
    @State private var showGallery = false
    @State private var showMods = false
    /// Build 81: the Report Issue sheet.
    @State private var showReportIssue = false
    @State private var showNewProfile = false
    @State private var newProfileName = ""
    @State private var message: String?
    /// The player is presented from this page (see above) — never
    /// via the library after dismissing this sheet.
    @State private var showPlayer = false
    /// Build 80: a locked game asks for its passcode before Play
    /// opens it. unlockSucceeded is set by the prompt's onUnlock
    /// and read in the sheet's onDismiss, so the player is only
    /// presented after the prompt sheet is fully gone (presenting
    /// from a sheet being dismissed is the build 23 trap).
    @State private var showPasscodePrompt = false
    @State private var unlockSucceeded = false
    /// Build 80: whether this game is locked, refreshed with the
    /// rest of the page state.
    @State private var isLocked = false
    /// Build 93: the stored health report for this game (nil
    /// when never checked), whether a Re-check is running, and
    /// which health row is expanded for its detail. The state
    /// lives on this view, outside the orientation-keyed
    /// content, so it survives rotation like the rest.
    @State private var health: GameHealthReport?
    @State private var healthChecking = false
    @State private var expandedHealthRow: String?

    private var dateFormatter: DateFormatter {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }

    var body: some View {
        NavigationStack {
            // Build 90: orientation comes from verticalSizeClass
            // (see the property above), not from the GeometryReader
            // — the GeometryReader now only supplies the width the
            // landscape left column needs. The content is keyed by
            // orientation with .id(), so SwiftUI destroys and
            // recreates it — including the CoverImage and its
            // internal GeometryReader — on every flip, and the
            // cover re-computes its frame for the new width
            // instead of keeping a stale landscape size when
            // rotating back to portrait. The @State (profile,
            // sheets, passcode) lives on this view, outside the
            // keyed content, so nothing is lost on a flip.
            GeometryReader { geo in
                detailContent(isLandscape: verticalSizeClass == .compact, width: geo.size.width)
                    .id(verticalSizeClass == .compact)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { showSettings = true } label: {
                        Image(systemName: "gear")
                    }
                }
            }
            .onAppear { refresh() }
            .sheet(isPresented: $showSaves, onDismiss: refresh) {
                ManageSavesView(game: game)
            }
            .sheet(isPresented: $showGallery) {
                MediaBrowserView(game: game)
            }
            .sheet(isPresented: $showMods) {
                ModsView(game: game)
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(settings: AppSettings.shared, games: [game], currentGame: game)
            }
            .fullScreenCover(isPresented: $showPlayer) {
                PlayerView(game: game) { showPlayer = false }
            }
            // Build 80: the passcode prompt. On a correct
            // passcode, unlockSucceeded is set and the sheet
            // dismisses; onDismiss then presents the player, so
            // the player never launches while the prompt sheet
            // is still going away.
            .sheet(isPresented: $showPasscodePrompt, onDismiss: {
                if unlockSucceeded {
                    unlockSucceeded = false
                    showPlayer = true
                }
            }) {
                PasscodeUnlockView(game: game) {
                    unlockSucceeded = true
                    showPasscodePrompt = false
                } onCancel: {
                    showPasscodePrompt = false
                }
            }
            .alert("New Profile", isPresented: $showNewProfile) {
                TextField("Profile name", text: $newProfileName)
                    .autocorrectionDisabled()
                Button("Create") {
                    let name = newProfileName.trimmingCharacters(in: .whitespacesAndNewlines)
                    newProfileName = ""
                    guard !name.isEmpty else { return }
                    if SaveStore.createProfile(named: name, for: game) {
                        switchProfile(to: name)
                        message = "Created “\(name)” — the game will start with no saves until you save in it."
                    } else {
                        message = "Couldn't create a profile with that name."
                    }
                }
                Button("Cancel", role: .cancel) { newProfileName = "" }
            } message: {
                Text("A new profile starts empty — the game will load with no saves until you save in it.")
            }
        }
    }

    /// Build 89: the page content. The portrait branch is the
    /// same VStack as build 88 — same order, same 16pt padding,
    /// same containerRelativeFrame. The landscape branch puts the
    /// same pieces side by side: cover + title + meta on the left
    /// (~40% of the width), Save Profile + Play + buttons on the
    /// right. The whole page still scrolls when the right column
    /// is taller than the screen.
    private func detailContent(isLandscape: Bool, width: CGFloat) -> some View {
        ScrollView {
            if isLandscape {
                HStack(alignment: .top, spacing: 16) {
                    detailHeader
                        .frame(width: (width - 32) * 0.4)
                    detailActions
                        .frame(maxWidth: .infinity, alignment: .top)
                }
                .padding(16)
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    detailHeader
                    detailActions
                }
                .padding(16)
                // Build 86: pin the page to the ScrollView's width.
                // Without this the VStack sized to its widest child
                // (a long title / folder name / the cover at its
                // intrinsic size), so the whole page was wider than
                // the screen and cut off on both sides. The explicit
                // width makes every row wrap or truncate inside the
                // screen with the 16pt padding visible.
                .containerRelativeFrame(.horizontal)
            }
        }
    }

    /// Build 89: cover + title + engine badge / folder name /
    /// play time. The top of the portrait VStack; the left column
    /// in landscape, where the cover is capped at the column
    /// width (about 40% of the width, ~360pt on this phone) and
    /// is never ~900pt wide. Portrait keeps its current
    /// full-width behaviour. The 4:3 shape and the build 82
    /// cover source order are unchanged.
    private var detailHeader: some View {
        VStack(alignment: .leading, spacing: 16) {
            CoverImage(game: game)
                .clipShape(RoundedRectangle(cornerRadius: 16))

            HStack(spacing: 8) {
                Text(game.title)
                    .font(.title2.weight(.bold))
                    .lineLimit(3)
                // Build 80: a locked game shows a lock
                // next to its title.
                if isLocked {
                    Image(systemName: "lock.fill")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Text(game.engine.displayName)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.quaternary, in: Capsule())
                Text(game.folderName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(AppSettings.formattedPlayTime(for: game.folderName))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Build 89: Save Profile card + Play + the three 2-button
    /// rows + Report Issue (+ the message line). The rest of the
    /// portrait VStack, in the same order; the right column in
    /// landscape. No button, card or row is removed, reordered
    /// or relabelled — the row-level sheets travel with their
    /// rows, as before (build 78's type-checker lesson).
    private var detailActions: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Save Profile card
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Save Profile")
                        .font(.headline)
                    Spacer()
                    Menu {
                        ForEach(profiles, id: \.self) { name in
                            Button {
                                switchProfile(to: name)
                            } label: {
                                Label(name, systemImage: name == profile ? "checkmark" : "person.crop.circle")
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(profile)
                                .font(.subheadline.weight(.semibold))
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption)
                        }
                    }
                }
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(saveCount)")
                            .font(.title3.weight(.bold))
                        Text(saveCount == 1 ? "save" : "saves")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(lastModified.map { dateFormatter.string(from: $0) } ?? "—")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text("last save")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                Button("New Profile") { showNewProfile = true }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(14)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))

            // Build 93: the import health check, between the
            // Save Profile card and Play so it's visible without
            // scrolling.
            healthSection

            // Build 80: a locked game asks for its
            // passcode first; a correct passcode opens the
            // game for this session only (the game stays
            // locked and asks again next time).
            Button {
                if isLocked {
                    showPasscodePrompt = true
                } else {
                    showPlayer = true
                }
            } label: {
                Label("Play", systemImage: "play.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(Color(red: 0.227, green: 0.227, blue: 0.235), in: RoundedRectangle(cornerRadius: 12))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)

            // Build 82: Plugins and Game Settings are two
            // separate buttons now (the old combined sheet
            // is split). The Plugins sheet is attached to
            // this row, not the NavigationStack, so the big
            // body expression does not grow (build 78's
            // type-checker lesson).
            HStack(spacing: 12) {
                Button { showSaves = true } label: {
                    Label("Manage Saves", systemImage: "square.and.arrow.down")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                Button { showPlugins = true } label: {
                    Label("Plugins", systemImage: "puzzlepiece")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
            }
            .sheet(isPresented: $showPlugins) {
                PluginsSheet(game: game)
            }

            HStack(spacing: 12) {
                Button { showGameSettings = true } label: {
                    Label("Game Settings", systemImage: "slider.horizontal.3")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                Button { showGallery = true } label: {
                    Label("Gallery", systemImage: "photo.on.rectangle")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
            }
            .sheet(isPresented: $showGameSettings) {
                GameSettingsSheet(game: game)
            }

            HStack(spacing: 12) {
                Button { showMods = true } label: {
                    Label("Mods", systemImage: "puzzlepiece.extension")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                Button { settings.toggleFavorite(game.folderName) } label: {
                    Label(
                        settings.isFavorite(game.folderName) ? "Favorited" : "Favorite",
                        systemImage: settings.isFavorite(game.folderName) ? "star.fill" : "star"
                    )
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
            }

            // Build 81: Report Issue opens the report sheet.
            // The sheet is attached to this row, not the
            // NavigationStack, so the big body expression
            // does not grow (build 78's type-checker lesson).
            Button { showReportIssue = true } label: {
                Label("Report Issue", systemImage: "exclamationmark.bubble")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $showReportIssue) {
                ReportIssueView(game: game)
            }

            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func refresh() {
        profile = SaveStore.activeProfile(for: game)
        profiles = SaveStore.profiles(for: game)
        let summary = SaveStore.profileSummary(for: game, profile: profile)
        saveCount = summary.count
        lastModified = summary.modified
        // Build 80: the lock can change while this page is open
        // (lock set from the library menu, then the page reopens).
        isLocked = GameLockStore.isLocked(game)
        // Build 93: the stored health report, if the game has
        // ever been checked (imported on build 93+, or
        // Re-checked). Nil means "Not checked yet" — the page
        // never scans on its own; the check runs at import or
        // on demand.
        health = GameHealthStore.load(game: game)
    }

    private func switchProfile(to name: String) {
        SaveStore.setActiveProfile(name, for: game)
        refresh()
    }

    // MARK: - Health (build 93)

    /// The Health section: the import health check's result for
    /// this game, as a status pill plus one row per check.
    /// Tapping a row expands its detail. It never blocks
    /// anything and never auto-disables anything — it only
    /// warns. "Re-check" re-runs the scan on demand (off the
    /// main thread); a game imported before build 93 has no
    /// stored report and shows "Not checked yet" with a
    /// Check now button instead.
    private var healthSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Health")
                    .font(.headline)
                Spacer()
                Text(healthStatusLabel)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(healthStatusColor, in: Capsule())
                    .foregroundStyle(.white)
                Button(health == nil ? "Check now" : "Re-check") { recheckHealth() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(healthChecking)
            }
            if healthChecking {
                Text("Checking…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if let health {
                healthRow(id: "boot", title: "Start-up", value: bootValue(health), detail: bootDetail(health))
                healthRow(id: "pictures", title: "Pictures", value: picturesValue(health), detail: picturesDetail(health))
                healthRow(id: "audio", title: "Audio", value: audioValue(health), detail: audioDetail(health))
                healthRow(id: "movies", title: "Movies", value: moviesValue(health), detail: moviesDetail(health))
                healthRow(id: "memory", title: "Memory", value: memoryValue(health), detail: memoryDetail(health))
                healthRow(id: "plugins", title: "Plugins", value: pluginsValue(health), detail: pluginsDetail(health))
            } else {
                Text("Not checked yet — run a check to see whether this game is missing files, has unplayable movies, or may hit the memory limit in long sessions.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }

    private var healthStatusLabel: String {
        guard let health else { return "Not checked" }
        switch health.status {
        case .good: return "Good"
        case .warnings: return "Warnings"
        case .problems: return "Problems"
        }
    }

    /// Semantic status colours for the pill only — the card
    /// itself keeps the app's dark-grey palette.
    private var healthStatusColor: Color {
        guard let health else { return .gray }
        switch health.status {
        case .good: return .green
        case .warnings: return .orange
        case .problems: return .red
        }
    }

    /// One health row: title + short value, tap to expand its
    /// detail. Counts only, never a wall of filenames.
    private func healthRow(id: String, title: String, value: String, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                expandedHealthRow = expandedHealthRow == id ? nil : id
            } label: {
                HStack {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(value)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                    Image(systemName: expandedHealthRow == id ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            if expandedHealthRow == id, let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func bootValue(_ h: GameHealthReport) -> String {
        if !h.indexFound { return "Can't start" }
        if h.bootMissing.isEmpty { return "Ready to start" }
        return "\(h.bootMissing.count) missing"
    }

    private func bootDetail(_ h: GameHealthReport) -> String {
        if !h.indexFound {
            return "No index.html found at the root or in a www/ folder — the game can't start."
        }
        if h.bootMissing.isEmpty {
            return "The files the engine needs to show the title are all present."
        }
        return "Missing files the game needs to start: \(h.bootMissing.joined(separator: ", "))."
    }

    private func picturesValue(_ h: GameHealthReport) -> String {
        if h.missingPictures == 0 { return "All present" }
        return "\(h.missingPictures) of \(h.referencedPictures) missing"
    }

    private func picturesDetail(_ h: GameHealthReport) -> String {
        if h.missingPictures == 0 {
            return "Every picture the game references is on disk."
        }
        var text = "The game references \(h.referencedPictures) pictures and \(h.missingPictures) aren't on disk — those pictures will show blank."
        if !h.missingPictureSample.isEmpty {
            text += " E.g. \(h.missingPictureSample.joined(separator: ", "))."
        }
        text += " The full list is in the debug log."
        return text
    }

    private func audioValue(_ h: GameHealthReport) -> String {
        var parts: [String] = []
        if h.missingAudio > 0 {
            parts.append("\(h.missingAudio) of \(h.referencedAudio) missing")
        }
        if h.audioEncryptionMismatch {
            parts.append("encryption mismatch")
        }
        return parts.isEmpty ? "All present" : parts.joined(separator: " · ")
    }

    private func audioDetail(_ h: GameHealthReport) -> String {
        var parts: [String] = []
        if h.missingAudio == 0 {
            parts.append("Every sound the game references is on disk.")
        } else {
            var text = "The game references \(h.referencedAudio) sounds and \(h.missingAudio) aren't on disk — those sounds will be silent."
            if !h.missingAudioSample.isEmpty {
                text += " E.g. \(h.missingAudioSample.joined(separator: ", "))."
            }
            text += " The full list is in the debug log."
            parts.append(text)
        }
        if h.audioEncryptionMismatch {
            if h.encryptedAudioCount == 0 {
                parts.append("System.json says the audio is encrypted, but no encrypted audio is on disk — plain audio flagged encrypted. The game still plays (the engine passes plain audio through), but the flag is wrong.")
            } else {
                parts.append("\(h.encryptedAudioCount) encrypted audio file\(h.encryptedAudioCount == 1 ? " is" : "s are") on disk while the flag says the audio isn't encrypted — the engine won't decrypt \(h.encryptedAudioCount == 1 ? "it" : "them"), so \(h.encryptedAudioCount == 1 ? "it" : "they") will fail to play.")
            }
        }
        return parts.joined(separator: " ")
    }

    private func moviesValue(_ h: GameHealthReport) -> String {
        if h.movies.isEmpty { return "None" }
        var parts: [String] = []
        if h.unplayableMovies > 0 { parts.append("\(h.unplayableMovies) unplayable") }
        if h.unknownMovies > 0 { parts.append("\(h.unknownMovies) unknown codec") }
        let playable = h.movies.count - h.unplayableMovies - h.unknownMovies
        if parts.isEmpty { return "\(h.movies.count) playable" }
        if playable > 0 { parts.append("\(playable) playable") }
        return parts.joined(separator: " · ")
    }

    private func moviesDetail(_ h: GameHealthReport) -> String {
        if h.movies.isEmpty { return "This game has no movies." }
        return h.movies.map { movie in
            switch movie.format {
            case .mp4: return "\(movie.name) — MP4, plays."
            case .vp8: return "\(movie.name) — VP8, plays."
            case .vp9: return "\(movie.name) — VP9, won't play (no VP9 decoder)."
            case .unknown: return "\(movie.name) — unknown codec, may not play."
            }
        }.joined(separator: " ")
    }

    private func memoryValue(_ h: GameHealthReport) -> String {
        if h.actionSeqFrames == 0 { return "No action frames" }
        return h.oomRisk ? "\(h.actionSeqFrames) frames — at risk" : "\(h.actionSeqFrames) frames"
    }

    private func memoryDetail(_ h: GameHealthReport) -> String {
        var text = "\(h.actionSeqFrames) action-sequence frames, \(h.totalImages) images (\(GameLibrary.formattedSize(h.totalImageBytes))) in total."
        if h.oomRisk {
            text += " Very large frame counts can hit the memory limit in long sessions — save often."
        }
        return text
    }

    private func pluginsValue(_ h: GameHealthReport) -> String {
        if h.pluginsTotal == 0 { return "None" }
        if h.pluginsFlagged == 0 { return "\(h.pluginsOn) on" }
        return "\(h.pluginsOn) on, \(h.pluginsFlagged) flagged"
    }

    private func pluginsDetail(_ h: GameHealthReport) -> String {
        if h.pluginsTotal == 0 { return "This game has no plugins." }
        var text = "\(h.pluginsOn) of \(h.pluginsTotal) plugins are on."
        if h.pluginsFlagged > 0 {
            text += " The compatibility check flagged \(h.pluginsFlagged) (\(h.pluginsAutoDisabled) turned off by the app). See Plugins for the reasons."
        }
        return text
    }

    /// Re-run the health scan on demand, off the main thread (a
    /// big game takes a moment), and store the result. The scan
    /// only reads — it never touches a game file.
    private func recheckHealth() {
        guard !healthChecking else { return }
        healthChecking = true
        let target = game
        Task.detached {
            let report = GameHealthCheck.check(game: target)
            GameHealthStore.save(report, for: target)
            await MainActor.run {
                health = report
                healthChecking = false
            }
        }
    }
}
