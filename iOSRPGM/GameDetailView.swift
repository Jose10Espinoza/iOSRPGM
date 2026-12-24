import SwiftUI

/// Game detail page: tapping a library card opens this instead of
/// launching straight into the game — cover art, title, engine
/// badge, the active Save Profile (name, save count,
/// last-modified), a New Profile button, a big Play button, and
/// Manage Saves + Plugins + Game Settings buttons, plus Gallery and
/// Mods (builds 77/79) and Favorite + Report Issue (build 81).
/// Top bar: close (X) and a settings gear.
///
/// Build 105 (Jose approved the mockup): bigger action icons
/// (27pt grid, 20pt Report Issue), Play above the Health card,
/// the Save Profile row in one card matching Health, and even
/// 14pt spacing between every section. Layout only — same
/// buttons, sheets, actions and labels.
///
/// Build 108: the sheet is a fitted-height card and the stack
/// is top-anchored under the X/gear row. Build 105 centred the
/// stack in a full-height sheet, which split the slack into
/// huge empty bands above and below on device (the mockup's
/// content nearly filled the phone screen, so centring looked
/// even there). The detent is sized from the measured content
/// height plus the toolbar chrome, with a large detent as
/// fallback when the content exceeds the screen.
///
/// Build 110 (Jose, with the mockup screenshot: "make it look
/// the mock up in the screenshot"): match the reference — a
/// full-height sheet with no library peek, taller Profile /
/// Health cards and grid tiles, two-line grid labels (Manage
/// Saves, Game Settings), Report Issue near the bottom with a
/// small margin, and the leftover height distributed into even
/// gaps so the content fills the screen. This supersedes build
/// 108's fitted-height card detent and build 105's centred
/// stack. Card heights scale with the available height (see
/// metrics) and even Spacers absorb the rest; a ScrollView is
/// only a fallback when large text / a small phone makes the
/// content taller than the screen. Landscape keeps shape B
/// and fills the height the same way. Layout only.
///
/// Build 101: the page is STATIC — it fits on one screen with NO
/// scrolling, in portrait AND landscape on the smallest iPhone
/// (SE, 375x667 / 667x375). The cover is a compact thumbnail in
/// a horizontal header row (not full-width 4:3), the Save Profile
/// is one compact row, Health is a 3x2 chip grid whose detail
/// opens in a sheet (never inline expansion, so the page height
/// stays fixed), the actions are a 3-column grid (2 rows of 6)
/// plus Report Issue full-width, and the spacing is 10pt with
/// 12pt padding. Nothing is dropped or hidden — every button,
/// card and row from before is still here, just compacted. The
/// library GRID itself may still scroll; this page does not.
/// The height is verified in the build 101 harness against the
/// SE screen in both orientations, not eyeballed.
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
    /// Build 102: the theme background adapts to Light mode too
    /// (dark grey in dark mode, the system grouped background
    /// in light mode) — the page no longer shows pure black.
    @Environment(\.colorScheme) private var colorScheme

    private var themeBackground: Color {
        colorScheme == .dark ? Color(red: 0.11, green: 0.11, blue: 0.118) : Color(.systemGroupedBackground)
    }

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
    /// Build 101: the health detail sheet. Tapping a health chip
    /// sets this (id + title + detail for that check); the sheet
    /// shows it. The detail is NEVER expanded inline any more —
    /// inline expansion changed the page height and pushed
    /// content off-screen, which is what made the page scroll.
    /// The old expandedHealthRow state is gone.
    @State private var healthDetailSheet: HealthDetailSheet?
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
                detailContent(isLandscape: verticalSizeClass == .compact, width: geo.size.width, height: geo.size.height)
                    .id(verticalSizeClass == .compact)
            }
            // Build 102: the app's dark-grey theme background, not
            // pure black — the page had no background of its own,
            // so the sheet showed the system background (black in
            // dark mode). On the GeometryReader so it covers the
            // whole sheet, including the strip below the content
            // in landscape where the page is shorter than the
            // screen.
            .background(themeBackground)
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
        // Build 103: the Appearance picker must stick in this
        // sheet too, not just the Library. A sheet does not
        // reliably inherit the presenter's preferredColorScheme,
        // so the modifier goes on this sheet's own root as well.
        .preferredColorScheme(settings.appearance.colorScheme)
        // Build 110: full-height sheet like the mockup — no
        // fitted detent, no library peek. The content fills
        // the height (see detailContent / metrics).
        .presentationDetents([.large])
        .presentationDragIndicator(.hidden)
    }

    /// Build 110: layout metrics scaled to the available
    /// height so the mockup proportions fill any phone.
    /// Portrait base heights (scale 1, iPhone 17 Pro Max):
    /// header 104 + Profile 84 + Play 72 + Health ~208 +
    /// grid 174 (two 80pt tile rows + 14) + Report 72 = 714,
    /// plus a 24pt top gap, five 14pt section gaps and a 16pt
    /// bottom margin = 824. The scale shrinks the cards on
    /// shorter phones; even Spacers then absorb whatever
    /// height remains, so gaps stay even and Report Issue
    /// sits near the bottom. Landscape base: header 76 +
    /// Play 56 + columns 288 (Profile 72 + 14 + Health ~202)
    /// = 420, plus 12pt gaps / bottom margin.
    private struct DetailMetrics {
        let scale: CGFloat
        let cover: CGFloat
        let titleSize: CGFloat
        let metaSize: CGFloat
        let profileHeight: CGFloat
        let profileTitleSize: CGFloat
        let captionSize: CGFloat
        let playHeight: CGFloat
        let playFontSize: CGFloat
        let healthTitleSize: CGFloat
        let chipHeight: CGFloat
        let chipTitleSize: CGFloat
        let chipValueSize: CGFloat
        let tileHeight: CGFloat
        let gridIconSize: CGFloat
        let gridLabelSize: CGFloat
        let reportHeight: CGFloat
        let reportFontSize: CGFloat
        let cardPadding: CGFloat
        let columnHeight: CGFloat
    }

    private func metrics(isLandscape: Bool, height: CGFloat) -> DetailMetrics {
        // Font sizes scale more gently than card heights so
        // text stays readable on small phones.
        func font(_ base: CGFloat, _ scale: CGFloat) -> CGFloat {
            base * min(1, max(0.78, scale))
        }
        if isLandscape {
            let scale = min(1, max(0.58, (height - 48) / 420))
            return DetailMetrics(
                scale: scale, cover: 76 * scale, titleSize: font(24, scale),
                metaSize: font(13, scale), profileHeight: 72 * scale,
                profileTitleSize: font(16, scale), captionSize: font(13, scale),
                playHeight: 56 * scale, playFontSize: font(17, scale),
                healthTitleSize: font(18, scale), chipHeight: 52 * scale,
                chipTitleSize: font(13, scale), chipValueSize: font(14, scale),
                tileHeight: 68 * scale, gridIconSize: font(24, scale),
                gridLabelSize: font(14, scale), reportHeight: 60 * scale,
                reportFontSize: font(15, scale), cardPadding: 14 * scale,
                columnHeight: 288 * scale)
        }
        let scale = min(1.02, max(0.60, (height - 110) / 714))
        return DetailMetrics(
            scale: scale, cover: 104 * scale, titleSize: font(30, scale),
            metaSize: font(14, scale), profileHeight: 84 * scale,
            profileTitleSize: font(18, scale), captionSize: font(14, scale),
            playHeight: 72 * scale, playFontSize: font(19, scale),
            healthTitleSize: font(21, scale), chipHeight: 58 * scale,
            chipTitleSize: font(14, scale), chipValueSize: font(15, scale),
            tileHeight: 80 * scale, gridIconSize: font(25, scale),
            gridLabelSize: font(14, scale), reportHeight: 72 * scale,
            reportFontSize: font(16, scale), cardPadding: 16 * scale,
            columnHeight: 0)
    }

    /// Build 110: portrait order is header, Profile card,
    /// Play, Health, action grid, Report Issue (build 105),
    /// filling the full-height sheet: a generous gap under
    /// the X/gear row, then even Spacers between sections
    /// distribute the leftover height, and Report Issue ends
    /// a small margin above the bottom — the mockup. No
    /// centring, no fitted detent, no empty band. The
    /// ScrollView only actually scrolls when the content is
    /// taller than the screen (small phone / large text);
    /// otherwise the stack's minHeight is the full height
    /// and the Spacers do the filling.
    ///
    /// Landscape shape B: header full-width, Play full-width
    /// under it, then Profile + Health left and grid +
    /// Report Issue right, filling the height the same way
    /// (the right column's Spacer drops Report Issue to the
    /// bottom, level with Health).
    private func detailContent(isLandscape: Bool, width: CGFloat, height: CGFloat) -> some View {
        let m = metrics(isLandscape: isLandscape, height: height)
        return Group {
            if isLandscape {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Spacer(minLength: 12)
                        detailHeader(m)
                        Spacer(minLength: 12)
                        playButton(m)
                        Spacer(minLength: 12)
                        HStack(alignment: .top, spacing: 14) {
                            VStack(alignment: .leading, spacing: 14) {
                                profileCard(m)
                                healthSection(m)
                            }
                            .frame(maxWidth: .infinity, alignment: .top)
                            VStack(alignment: .leading, spacing: 0) {
                                actionGrid(m)
                                Spacer(minLength: 14)
                                reportIssueButton(m)
                            }
                            .frame(maxWidth: .infinity, alignment: .top)
                        }
                        .frame(height: m.columnHeight)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                    .frame(minHeight: height)
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Spacer(minLength: 24)
                        detailHeader(m)
                        Spacer(minLength: 14)
                        profileCard(m)
                        Spacer(minLength: 14)
                        playButton(m)
                        Spacer(minLength: 14)
                        healthSection(m)
                        Spacer(minLength: 14)
                        actionGrid(m)
                        Spacer(minLength: 14)
                        reportIssueButton(m)
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
                    .frame(minHeight: height)
                }
            }
        }
        .sheet(item: $healthDetailSheet) { sheet in
            NavigationStack {
                ScrollView {
                    Text(sheet.detail)
                        .font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
                .navigationTitle(sheet.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { healthDetailSheet = nil }
                    }
                }
            }
        }
    }

    /// Build 110: header like the mockup — a large square
    /// cover beside a big bold title, with the engine pill,
    /// folder name and play time on the line below. Sizes
    /// come from DetailMetrics so the row scales with the
    /// available height.
    private func detailHeader(_ m: DetailMetrics) -> some View {
        HStack(alignment: .center, spacing: 14) {
            CoverImage(game: game)
                .frame(width: m.cover, height: m.cover)
                .clipShape(RoundedRectangle(cornerRadius: 16))

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(game.title)
                        .font(.system(size: m.titleSize, weight: .bold))
                        .lineLimit(2)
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
                        .font(.system(size: m.metaSize, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(.quaternary, in: Capsule())
                    Text(game.folderName)
                        .font(.system(size: m.metaSize))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text(AppSettings.formattedPlayTime(for: game.folderName))
                        .font(.system(size: m.metaSize))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    /// Build 110: the Profile card at mockup height — bold
    /// profile name + chevron and the saves line on the left,
    /// the New Profile pill vertically centred on the right,
    /// in one rounded card matching Health. A message (e.g.
    /// after creating a profile) replaces the caption line,
    /// one line, so the card height never changes.
    private func profileCard(_ m: DetailMetrics) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Menu {
                    ForEach(profiles, id: \.self) { name in
                        Button {
                            switchProfile(to: name)
                        } label: {
                            Label(name, systemImage: name == profile ? "checkmark" : "person.crop.circle")
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(profile)
                            .font(.system(size: m.profileTitleSize, weight: .bold))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption)
                    }
                }
                Text(message ?? "\(saveCount) \(saveCount == 1 ? "save" : "saves") · last saved \(lastModified.map { dateFormatter.string(from: $0) } ?? "—")")
                    .font(.system(size: m.captionSize))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button { showNewProfile = true } label: {
                Text("New Profile")
                    .font(.system(size: m.captionSize, weight: .semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(.tertiary, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, m.cardPadding)
        .frame(minHeight: m.profileHeight)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 18))
    }

    /// Build 110: Play at mockup height, above the Health
    /// card (build 105 order). The passcode flow and the
    /// fullScreenCover player presentation travel with the
    /// button unchanged: a locked game asks for its passcode
    /// first, and a correct passcode opens the game for this
    /// session only (the game stays locked and asks again
    /// next time).
    private func playButton(_ m: DetailMetrics) -> some View {
        Button {
            if isLocked {
                showPasscodePrompt = true
            } else {
                showPlayer = true
            }
        } label: {
            Label("Play", systemImage: "play.fill")
                .font(.system(size: m.playFontSize, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: m.playHeight)
                .background(Color(red: 0.227, green: 0.227, blue: 0.235), in: RoundedRectangle(cornerRadius: 18))
                .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
    }

    /// The six actions in a 3-column grid (2 rows), same six
    /// buttons, same order. Build 82: Plugins and Game
    /// Settings are two separate buttons now. The sheets are
    /// attached to the grid, not the NavigationStack, so the
    /// big body expression does not grow (build 78's
    /// type-checker lesson). Build 110: taller tiles at
    /// mockup height with 14pt row/column spacing.
    private func actionGrid(_ m: DetailMetrics) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 3), spacing: 14) {
            gridButton(m, title: "Manage\nSaves", systemImage: "square.and.arrow.down") { showSaves = true }
            gridButton(m, title: "Plugins", systemImage: "puzzlepiece") { showPlugins = true }
            gridButton(m, title: "Game\nSettings", systemImage: "slider.horizontal.3") { showGameSettings = true }
            gridButton(m, title: "Gallery", systemImage: "photo.on.rectangle") { showGallery = true }
            gridButton(m, title: "Mods", systemImage: "puzzlepiece.extension") { showMods = true }
            gridButton(
                m,
                title: settings.isFavorite(game.folderName) ? "Favorited" : "Favorite",
                systemImage: settings.isFavorite(game.folderName) ? "star.fill" : "star"
            ) { settings.toggleFavorite(game.folderName) }
        }
        .sheet(isPresented: $showPlugins) {
            PluginsSheet(game: game)
        }
        .sheet(isPresented: $showGameSettings) {
            GameSettingsSheet(game: game)
        }
    }

    /// Build 81: Report Issue opens the report sheet. The
    /// sheet is attached to this button, not the
    /// NavigationStack, so the big body expression does not
    /// grow (build 78's type-checker lesson). Build 110:
    /// mockup height, near the bottom of the filled stack.
    private func reportIssueButton(_ m: DetailMetrics) -> some View {
        Button { showReportIssue = true } label: {
            Label {
                Text("Report Issue")
                    .font(.system(size: m.reportFontSize, weight: .semibold))
            } icon: {
                Image(systemName: "exclamationmark.bubble")
                    .font(.system(size: 20))
            }
            .frame(maxWidth: .infinity, minHeight: m.reportHeight)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showReportIssue) {
            ReportIssueView(game: game)
        }
    }

    /// One button in the 3-column action grid. Build 110:
    /// taller mockup tile, icon left, and the label wraps to
    /// two lines where needed (Manage / Saves, Game /
    /// Settings) instead of shrinking to one line; the
    /// single-word labels stay on one line. Fixed tile
    /// height keeps both rows even.
    ///
    /// Build 112: labels broke mid-word / truncated on
    /// device (Plugi/ns, Game Setti..., Galler/y,
    /// Favorit/e) because the label space beside the icon
    /// (~60pt on Pro Max) was narrower than the longest
    /// word at 15pt. Icon 27->25, label 15->14, tighter
    /// padding/spacing widen the label space to ~69pt;
    /// two-word titles carry an explicit newline so they
    /// wrap whole-word, and minimumScaleFactor 0.75 lets
    /// a long single word (Favorited) shrink slightly
    /// instead of breaking or truncating.
    private func gridButton(_ m: DetailMetrics, title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: m.gridIconSize))
                Text(title)
                    .font(.system(size: m.gridLabelSize, weight: .semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .minimumScaleFactor(0.75)
                    .allowsTightening(true)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: m.tileHeight, maxHeight: m.tileHeight)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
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

    /// The Health section: the import health check's result
    /// for this game, as a status pill plus a 3x2 grid of
    /// chips — one per check, title + short value. Tapping
    /// a chip opens its detail in a sheet. It never blocks
    /// anything and never auto-disables anything — it only
    /// warns. "Re-check" re-runs the scan on demand (off
    /// the main thread); a game imported before build 93
    /// has no stored report and shows "Not checked yet"
    /// with a Check now button instead.
    ///
    /// Build 101: the detail is in a sheet, never expanded
    /// inline. Build 110: taller mockup card — bigger title
    /// and pills, taller lighter-grey chips with a grey
    /// label and bold white value.
    private func healthSection(_ m: DetailMetrics) -> some View {
        VStack(alignment: .leading, spacing: 12 * m.scale) {
            HStack(spacing: 10) {
                Text("Health")
                    .font(.system(size: m.healthTitleSize, weight: .bold))
                Spacer()
                Text(healthStatusLabel)
                    .font(.system(size: m.captionSize, weight: .semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(healthStatusColor, in: Capsule())
                    .foregroundStyle(.white)
                Button(health == nil ? "Check now" : "Re-check") { recheckHealth() }
                    .font(.system(size: m.captionSize, weight: .semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(.tertiary, in: Capsule())
                    .buttonStyle(.plain)
                    .disabled(healthChecking)
                    .opacity(healthChecking ? 0.5 : 1)
            }
            if healthChecking {
                Text("Checking…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if let health {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                    healthChip(m, id: "boot", title: "Start-up", value: bootValue(health), detail: bootDetail(health))
                    healthChip(m, id: "pictures", title: "Pictures", value: picturesValue(health), detail: picturesDetail(health))
                    healthChip(m, id: "audio", title: "Audio", value: audioValue(health), detail: audioDetail(health))
                    healthChip(m, id: "movies", title: "Movies", value: moviesValue(health), detail: moviesDetail(health))
                    healthChip(m, id: "memory", title: "Memory", value: memoryValue(health), detail: memoryDetail(health))
                    healthChip(m, id: "plugins", title: "Plugins", value: pluginsValue(health), detail: pluginsDetail(health))
                }
            } else {
                Text("Not checked yet — run a check to see whether this game is missing files, has unplayable movies, or may hit the memory limit in long sessions.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(m.cardPadding)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 18))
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

    /// One health chip: title + short value, tap to open
    /// its detail in a sheet. Counts only, never a wall of
    /// filenames. Build 110: taller mockup chip — grey
    /// label over a bold value on a lighter-grey ground.
    private func healthChip(_ m: DetailMetrics, id: String, title: String, value: String, detail: String?) -> some View {
        Button {
            healthDetailSheet = HealthDetailSheet(id: id, title: title, detail: detail ?? "")
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: m.chipTitleSize, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(value)
                    .font(.system(size: m.chipValueSize, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity, minHeight: m.chipHeight, alignment: .leading)
            .padding(.horizontal, 10)
            .background(.tertiary, in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    /// Build 101: the chip values are CONCISE — one short
    /// headline per check, so they fit in a ~100pt chip without
    /// truncating. The full text (counts, samples, explanations)
    /// lives in the detail functions below and is shown in the
    /// sheet when the chip is tapped. Nothing is lost; the chip
    /// is the headline, the sheet is the detail.
    private func bootValue(_ h: GameHealthReport) -> String {
        if !h.indexFound { return "Can't start" }
        if h.bootMissing.isEmpty { return "Ready" }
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
        return "\(h.missingPictures) missing"
    }

    private func picturesDetail(_ h: GameHealthReport) -> String {
        if h.missingPictures == 0 {
            return "Every picture the game references is on disk."
        }
        var text = "The game references \(h.referencedPictures) pictures and \(h.missingPictures) aren't on disk — those pictures will show blank."
        if !h.missingPictureSample.isEmpty {
            text += " E.g. \(h.missingPictureSample.joined(separator: ", "))."
        }
        // Build 146: which scenes each sampled missing picture
        // affects, so the impact is visible (not just a count).
        let affects = h.missingPictureSample.compactMap { name -> String? in
            guard let sites = h.missingAffects[name], !sites.isEmpty else { return nil }
            return "\(name) (\(sites.joined(separator: "; ")))"
        }
        if !affects.isEmpty {
            text += " Affects: \(affects.joined(separator: "; "))."
        }
        text += " The full list is in the debug log."
        return text
    }

    private func audioValue(_ h: GameHealthReport) -> String {
        // One headline only — the first problem. The full
        // counts (and the mismatch explanation) are in the
        // detail sheet.
        if h.missingAudio > 0 { return "\(h.missingAudio) missing" }
        if h.audioEncryptionMismatch { return "mismatch" }
        return "All present"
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
            // Build 146: which scenes each sampled missing sound
            // affects (same as pictures above).
            let affects = h.missingAudioSample.compactMap { name -> String? in
                guard let sites = h.missingAffects[name], !sites.isEmpty else { return nil }
                return "\(name) (\(sites.joined(separator: "; ")))"
            }
            if !affects.isEmpty {
                text += " Affects: \(affects.joined(separator: "; "))."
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
        // One headline only — the first problem. The full
        // per-movie list is in the detail sheet.
        if h.unplayableMovies > 0 { return "\(h.unplayableMovies) unplayable" }
        if h.unknownMovies > 0 { return "\(h.unknownMovies) unknown" }
        return "\(h.movies.count) playable"
    }

    private func moviesDetail(_ h: GameHealthReport) -> String {
        if h.movies.isEmpty { return "This game has no movies." }
        return h.movies.map { movie in
            switch movie.format {
            case .mp4: return "\(movie.name) — MP4, plays."
            case .vp8: return "\(movie.name) — VP8, plays."
            case .vp9: return "\(movie.name) — VP9, converts and plays."
            case .unknown: return "\(movie.name) — unknown codec, may not play."
            }
        }.joined(separator: " ")
    }

    private func memoryValue(_ h: GameHealthReport) -> String {
        // The frame count alone — the chip title is "Memory",
        // so the number is the headline. The risk warning and
        // the totals are in the detail sheet.
        if h.actionSeqFrames == 0 { return "None" }
        return "\(h.actionSeqFrames)"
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
        // The flagged count is the headline when there are
        // flags; otherwise the on-count. The full counts are
        // in the detail sheet.
        if h.pluginsFlagged > 0 { return "\(h.pluginsFlagged) flagged" }
        return "\(h.pluginsOn) on"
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

/// Build 101: one health check's detail, shown in a sheet when
/// its chip is tapped. Identifiable so the sheet can be driven
/// by a single optional binding.
private struct HealthDetailSheet: Identifiable {
    let id: String
    let title: String
    let detail: String
}

