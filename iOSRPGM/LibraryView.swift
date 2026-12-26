import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Archive types the import picker accepts (build 41): ZIP, 7z
/// and APK alongside each other. There is no system 7z, RAR or APK
/// type, so all three are declared from their extension — 7z and
/// RAR conform to .archive, APK conforms to .zip because an APK is
/// a ZIP. Build 95: RAR was importable since build 94 but was
/// missing from the picker, so a normally-named .rar was greyed
/// out and unpickable — only a misnamed ".rar.apk" could be
/// picked at all. Not private: UpdateGameView.swift (build 78)
/// uses the same types for its "Choose New Version" picker.
extension UTType {
    static let sevenZip: UTType = UTType(filenameExtension: "7z", conformingTo: .archive) ?? .data
    static let rar: UTType = UTType(filenameExtension: "rar", conformingTo: .archive) ?? .data
    static let apk: UTType = UTType(filenameExtension: "apk", conformingTo: .zip) ?? .zip
}

/// The library: every imported game, tap a card for its detail
/// page (cover, save profile, Play), swipe to delete.
///
/// Build 16: dark theme, grid of cover-art cards (or the old
/// list, from Settings), library search, a "Continue Playing" row
/// with accumulated play time, a prominent Add Game button, and a
/// ⋯ menu (Settings, Storage Manager, Backup All Game Saves). The
/// long-press per-game menu still works.
///
/// Build 75: no large title (the games start right under the top
/// bar); search is the first row at the top; Add Game is pinned
/// to a bottom bar; no in-app log viewer — the debug and errors
/// logs are written to Documents as before and read in the Files
/// app.
struct LibraryView: View {
    @ObservedObject var library: GameLibrary
    @EnvironmentObject var settings: AppSettings
    @Environment(\.colorScheme) private var colorScheme
    /// Build 90: the rotation-reliable orientation signal for
    /// the grid column count (same as the detail page).
    /// verticalSizeClass is .regular in portrait and .compact
    /// in landscape on iPhone, and it updates on rotation on
    /// all models including Max. This is NOT horizontalSizeClass.
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var showArchiveImporter = false
    @State private var showFolderImporter = false
    /// The game whose detail page is open (tap a card). Play is
    /// launched from the detail page itself — the player is
    /// presented by GameDetailView, never from here after the
    /// detail sheet is dismissed (build 23 did that and the
    /// sheet's dismissal tore the player down ~26 ms after it
    /// appeared; see GameDetailView).
    @State private var detailGame: GameInfo?
    /// The game whose Manage Saves sheet is open (long-press menu
    /// or the detail page).
    @State private var savesGame: GameInfo?
    /// The game whose Update Game sheet is open (long-press menu,
    /// build 78).
    @State private var updateGame: GameInfo?
    /// The game whose Lock Game sheet is open (long-press menu,
    /// build 80).
    @State private var lockGame: GameInfo?
    /// Update failure message (its own alert — not the import
    /// alert, which says "Couldn't import that game").
    @State private var updateError: String?
    @State private var gamePendingDelete: GameInfo?
    /// The game pending a FULL delete from the long-press menu
    /// (folder + saves + backups) — distinct from
    /// gamePendingDelete, which is the folder-only delete from
    /// swipe / Storage Manager.
    @State private var gamePendingFullDelete: GameInfo?
    /// The game whose Media Browser is open, and which tab it
    /// starts on (Gallery starts on Videos).
    @State private var mediaBrowserTarget: MediaBrowserTarget?
    /// The game whose Plugins sheet is open (long-press menu,
    /// build 82) and the game whose Game Settings sheet is open
    /// (long-press menu, build 82) — the old combined
    /// "Plugins & Settings" sheet is split in two.
    @State private var pluginsGame: GameInfo?
    @State private var settingsGame: GameInfo?
    @State private var searchText = ""
    /// Build 81: the selected collection chip (nil = All). A
    /// selected collection that no longer exists is treated as
    /// All (see filteredGames).
    @State private var selectedCollectionID: UUID?
    @State private var showCollections = false
    @State private var showHelp = false
    @State private var showSettings = false
    @State private var showStorageManager = false
    @State private var backupMessage: String?
    /// Build 27: what the import-time plugin check found. Shown as
    /// an alert after a successful import, with an action that
    /// opens the game's Plugins manager to the reasons.
    @State private var importSummary: String?
    @State private var importSummaryGame: GameInfo?
    /// Build 147: whether the import summary carries a translation
    /// offer — the alert then shows a Translate… button that opens
    /// Game Settings for the game.
    @State private var importSummaryOffersTranslation = false

    /// Deep grey-black, the dark theme. In light
    /// mode (dark mode off in Settings) the system background is
    /// used instead.
    private var themeBackground: Color {
        colorScheme == .dark ? Color(red: 0.11, green: 0.11, blue: 0.118) : Color(.systemGroupedBackground)
    }
    /// Build 74: the main accent is dark grey (#3A3A3C), replacing
    /// the old accent, which belonged to the reference app.
    private var accentGrey: Color { Color(red: 0.227, green: 0.227, blue: 0.235) }

    private var filteredGames: [GameInfo] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        var base = library.games
        // Build 81: a collection chip filters the library to
        // that collection's games. A selected collection that no
        // longer exists (deleted) is treated as All.
        if let id = selectedCollectionID,
           let collection = settings.collection(withId: id) {
            let folders = Set(collection.folders)
            base = base.filter { folders.contains($0.folderName) }
        }
        if !query.isEmpty {
            let needle = query.lowercased()
            base = base.filter {
                $0.title.lowercased().contains(needle)
                    || $0.folderName.lowercased().contains(needle)
            }
        }
        // Build 77: favorites sort to the top of the library,
        // then title order within each group.
        return base.sorted { a, b in
            let aFav = settings.isFavorite(a.folderName)
            let bFav = settings.isFavorite(b.folderName)
            if aFav != bFav { return aFav }
            return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
        }
    }

    /// The most recently played game, if it is still in the library.
    private var continuePlayingGame: GameInfo? {
        guard let folder = AppSettings.lastPlayedFolder else { return nil }
        return library.games.first { $0.folderName == folder }
    }

    var body: some View {
        NavigationStack {
            libraryContent
        }
        .confirmationDialog(
            "Delete this game?",
            isPresented: Binding(
                get: { gamePendingDelete != nil },
                set: { if !$0 { gamePendingDelete = nil } }
            ),
            presenting: gamePendingDelete
        ) { game in
            Button("Delete Game", role: .destructive) {
                library.delete(game)
                gamePendingDelete = nil
            }
            Button("Keep It", role: .cancel) { gamePendingDelete = nil }
        } message: { game in
            // Saves now live as files under Documents/Saves/
            // <game>/, not in the game folder and not in the web
            // view's storage, so deleting the folder does not
            // delete saves — but a re-imported copy of the same
            // game would pick those old saves back up.
            Text("“\(game.title)” will be removed from this iPhone. Its save files are kept in Files → iOSRPGM → Saves, so re-importing the game later brings them back.")
        }
        .confirmationDialog(
            "Delete this game?",
            isPresented: Binding(
                get: { gamePendingFullDelete != nil },
                set: { if !$0 { gamePendingFullDelete = nil } }
            ),
            presenting: gamePendingFullDelete
        ) { game in
            Button("Delete Game", role: .destructive) {
                library.deleteCompletely(game)
                gamePendingFullDelete = nil
            }
            Button("Keep It", role: .cancel) { gamePendingFullDelete = nil }
        } message: { game in
            // Unlike the folder-only delete above, this one
            // takes the saves and backups with it — the
            // warning has to say so.
            Text("“\(game.title)” will be removed from this iPhone, along with its save files and backups. This cannot be undone.")
        }
        .sheet(item: $detailGame) { game in
            GameDetailView(game: game)
        }
        .sheet(item: $mediaBrowserTarget) { target in
            MediaBrowserView(game: target.game, initialTab: target.initialTab)
        }
        .sheet(item: $savesGame) { game in
            ManageSavesView(game: game)
        }
        .sheet(item: $updateGame) { game in
            UpdateGameView(game: game) { url, _ in
                updatePicked(url, for: game)
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(settings: settings, games: library.games)
        }
        .sheet(isPresented: $showStorageManager) {
            StorageManagerView(library: library)
        }
        .onAppear { library.refresh() }
    }

    /// The library content with the top bar, the import
    /// overlay, the bottom bar, the import pickers and the
    /// alerts. The sheets and delete dialogs live on `body`
    /// (see above) so no single expression grows past what
    /// the type-checker can handle — build 78: the extra
    /// sheet + alert for Update Game pushed `body` over the
    /// limit ("unable to type-check this expression in
    /// reasonable time").
    private var libraryContent: some View {
        Group {
            if library.games.isEmpty {
                emptyView
            } else if settings.libraryLayoutGrid {
                gridContent
            } else {
                listContent
            }
        }
        // Build 75: no large title — the games start right
        // under the top bar, which holds only the ⋯ menu.
        // The debug-log button is gone: logs are Files-only
        // now (the files are still written, see DebugLog).
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button { showCollections = true } label: {
                        Label("New Collection", systemImage: "folder.badge.plus")
                    }
                    Button { showSettings = true } label: {
                        Label("Settings", systemImage: "gear")
                    }
                    Button { showStorageManager = true } label: {
                        Label("Storage Manager", systemImage: "internaldrive")
                    }
                    // Build 81: renamed from "Backup All Saves"
                    // to the mockup's wording. Same action as
                    // before — SaveBackupManager.backupAll zips
                    // the whole Saves tree to Documents/
                    // Saves-All-<timestamp>.zip.
                    Button { backupAllSaves() } label: {
                        Label("Backup All Game Saves", systemImage: "arrow.down.doc")
                    }
                    Button { showHelp = true } label: {
                        Label("Help & Support", systemImage: "questionmark.circle")
                    }
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
                .disabled(library.isImporting)
            }
        }
        .overlay {
            if library.isImporting {
                importOverlay
            }
        }
        // Build 75: Add Game is pinned to a bottom bar in all
        // three states (empty, grid, list). The import menu
        // opens upward from it.
        .safeAreaInset(edge: .bottom) {
            bottomBar
        }
        .fileImporter(
            isPresented: $showArchiveImporter,
            allowedContentTypes: [.zip, .sevenZip, .rar, .apk],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { importPickedFile(url) }
            case .failure(let error):
                library.importError = detailedError(error, sourceURL: nil, fileInfo: "The Files picker itself failed.")
            }
        }
        .fileImporter(
            isPresented: $showFolderImporter,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { importPickedFolder(url) }
            case .failure(let error):
                library.importError = detailedError(error, sourceURL: nil, fileInfo: "The Files picker itself failed.")
            }
        }
        .alert(
            "Couldn't import that game",
            isPresented: Binding(
                get: { library.importError != nil },
                set: { if !$0 { library.importError = nil } }
            )
        ) {
            Button("OK") { library.importError = nil }
        } message: {
            Text(library.importError ?? "")
        }
        .alert(
            "Couldn't update that game",
            isPresented: Binding(
                get: { updateError != nil },
                set: { if !$0 { updateError = nil } }
            )
        ) {
            Button("OK") { updateError = nil }
        } message: {
            Text(updateError ?? "")
        }
        .alert(
            "Backup All Game Saves",
            isPresented: Binding(
                get: { backupMessage != nil },
                set: { if !$0 { backupMessage = nil } }
            )
        ) {
            Button("OK") { backupMessage = nil }
        } message: {
            Text(backupMessage ?? "")
        }
        .alert(
            "Plugin compatibility",
            isPresented: Binding(
                get: { importSummary != nil },
                set: { if !$0 { importSummary = nil; importSummaryOffersTranslation = false } }
            )
        ) {
            Button("Open Plugins") {
                if let game = importSummaryGame { pluginsGame = game }
                importSummary = nil
                importSummaryOffersTranslation = false
            }
            // Build 147: when the import found non-English text,
            // offer the Translate sheet (in Game Settings) directly.
            if importSummaryOffersTranslation {
                Button("Translate…") {
                    if let game = importSummaryGame { settingsGame = game }
                    importSummary = nil
                    importSummaryOffersTranslation = false
                }
            }
            Button("OK", role: .cancel) {
                importSummary = nil
                importSummaryOffersTranslation = false
            }
        } message: {
            Text(importSummary ?? "")
        }
        // Build 80: the Lock Game sheet lives here, not on `body`
        // — build 78 proved `body` is already at the type-checker's
        // limit (7 sheets + 2 dialogs). Refresh on dismiss so the
        // lock icon appears/disappears on the card right away.
        .sheet(item: $lockGame, onDismiss: { library.refresh() }) { game in
            LockGameView(game: game)
        }
        // Build 81: the Collections and Help & Support sheets live
        // here too, for the same type-checker reason.
        .sheet(isPresented: $showCollections) {
            CollectionsView(games: library.games)
        }
        .sheet(isPresented: $showHelp) {
            HelpSupportView()
        }
        // Build 82: the Plugins and Game Settings sheets live
        // here too — the split of the old combined sheet adds a
        // second sheet, and `body` is already at the type-checker's
        // limit.
        .sheet(item: $pluginsGame) { game in
            PluginsSheet(game: game)
        }
        .sheet(item: $settingsGame) { game in
            GameSettingsSheet(game: game)
        }
    }


    // MARK: - Empty state

    private var emptyView: some View {
        VStack(spacing: 20) {
            ContentUnavailableView(
                "No games yet",
                systemImage: "gamecontroller",
                description: Text("Import a ZIP, 7z or APK of an RPG Maker MV or MZ game, import a folder you already extracted, or drop a game folder into Games in the Files app.")
            )
            // Build 75: no Add Game button here any more — it is
            // pinned to the bottom bar for all three states.
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(themeBackground)
    }

    /// Build 75: the bottom bar that pins Add Game to the bottom
    /// of the library in every state. The import menu opens
    /// upward from it.
    private var bottomBar: some View {
        addGameButton
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
    }

    // MARK: - Grid layout

    private var gridContent: some View {
        // Build 90: 3 columns in landscape, 2 in portrait, driven
        // by verticalSizeClass (see the property above) — the
        // build 89 GeometryReader width > height check is gone;
        // it switched the count but a stale geometry could leave
        // the cards sized for the wrong orientation. The grid is
        // keyed by orientation with .id(), so it is recreated
        // with fresh card widths on every flip. The search field,
        // chips, and Continue Playing row sit outside the keyed
        // grid, so typing and focus are not lost on a rotation.
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Build 75: search is the first row, at the top;
                // Add Game is pinned to the bottom bar instead.
                searchField

                // Build 81: collection chips under search (hidden
                // when there are no collections).
                collectionChips

                if let game = continuePlayingGame {
                    continuePlayingRow(game)
                }

                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: verticalSizeClass == .compact ? 3 : 2),
                    spacing: 16
                ) {
                    ForEach(filteredGames) { game in
                        gameCard(game)
                    }
                }
                .id(verticalSizeClass == .compact)

                if filteredGames.isEmpty {
                    Text("No games match \"\(searchText)\".")
                        .foregroundStyle(.secondary)
                        .padding(.top, 8)
                }
            }
            .padding(16)
        }
        .background(themeBackground)
    }

    /// Build 17: the search field lives in the scroll content,
    /// at the top of the library (build 75) — `.searchable` put
    /// it at the bottom of the screen on this phone, so it is not
    /// used here.
    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search games", text: $searchText)
                .autocorrectionDisabled(true)
                .textInputAutocapitalization(.never)
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }

    /// Build 81: collection chips under the search bar — "All"
    /// plus one chip per collection. Tapping a chip filters the
    /// library to that collection's games; "All" clears it.
    /// Hidden when there are no collections.
    private var collectionChips: some View {
        Group {
            if !settings.collections.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        collectionChip(title: "All", selected: selectedCollectionID == nil) {
                            selectedCollectionID = nil
                        }
                        ForEach(settings.collections) { collection in
                            collectionChip(title: collection.name, selected: selectedCollectionID == collection.id) {
                                selectedCollectionID = collection.id
                            }
                        }
                    }
                }
            }
        }
    }

    private func collectionChip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .foregroundStyle(selected ? .white : .primary)
                // A ternary can't mix accentGrey (a Color) with
                // .quaternary (a ShapeStyle) in one
                // .background(_:in:) call — the compiler rejects
                // it ("instance member 'quaternary' cannot be
                // used on type 'Color'"). Branch the fill instead.
                .background {
                    if selected {
                        Capsule().fill(accentGrey)
                    } else {
                        Capsule().fill(.quaternary)
                    }
                }
        }
        .buttonStyle(.plain)
    }

    private var addGameButton: some View {
        Menu {
            Button { showArchiveImporter = true } label: {
                Label("Import Archive…", systemImage: "archivebox")
            }
            Button { showFolderImporter = true } label: {
                Label("Import Folder…", systemImage: "folder")
            }
        } label: {
            Label("Add Game", systemImage: "plus")
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(accentGrey, in: RoundedRectangle(cornerRadius: 12))
                .foregroundStyle(.white)
        }
        .disabled(library.isImporting)
    }

    /// Build 75: the "Continue Playing" label sits INSIDE the
    /// card, as a small caption at the top of the card, instead
    /// of a headline above it.
    private func continuePlayingRow(_ game: GameInfo) -> some View {
        Button { detailGame = game } label: {
            VStack(alignment: .leading, spacing: 8) {
                Text("Continue Playing")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    CoverImage(game: game)
                        .frame(width: 96, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(game.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Text(AppSettings.formattedPlayTime(for: game.folderName))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    // Build 90: the title takes the remaining width
                    // after the cover and wraps to its 2-line limit
                    // inside the card. Without this the title sized
                    // to its unwrapped intrinsic width (one long
                    // line) once the play button and its Spacer
                    // were removed in build 86, so it ran off the
                    // card's right edge and was clipped — the card
                    // was not symmetrical. No play button is
                    // re-added; the cover stays 96x72.
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Build 86: the small play button is gone — the
                    // whole card is already a button that opens the
                    // game, so the icon was redundant. The Spacer
                    // that pushed it to the edge goes with it; the
                    // title and play time stay left-aligned.
                }
            }
            .padding(10)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private func gameCard(_ game: GameInfo) -> some View {
        Button { detailGame = game } label: {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .topTrailing) {
                    // Build 86: no .frame(maxWidth: .infinity) here —
                    // it proposed an unbounded width to CoverImage,
                    // which let a wide title image size the cover
                    // wider than its grid cell so cards overlapped.
                    // CoverImage now sizes itself from the cell
                    // width (GeometryReader), so it fills the cell
                    // exactly with no extra frame.
                    CoverImage(game: game)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    if settings.isFavorite(game.folderName) {
                        Image(systemName: "star.fill")
                            .font(.caption)
                            .foregroundStyle(.yellow)
                            .padding(6)
                            .background(.ultraThinMaterial, in: Circle())
                            .padding(6)
                    }
                }
                Text(game.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    // Build 88: reserve 2 lines for every title,
                    // so a 1-line title occupies the same height
                    // as a 2-line title and the row below starts
                    // at the same y in both cards.
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
                HStack(spacing: 6) {
                    // Build 80: a locked game shows a lock next
                    // to its engine badge.
                    if GameLockStore.isLocked(game) {
                        Image(systemName: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(game.engine.displayName)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.quaternary, in: Capsule())
                    Text(AppSettings.formattedPlayTime(for: game.folderName))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                // Build 88: pin the card's content to the top of
                // its row cell. A row is as tall as its tallest
                // card; without this the shorter card is centred
                // in the row, so its cover sits off level with the
                // taller card's cover. Together with the title
                // reserving 2 lines, every cover in a row now
                // starts at the same y.
                Spacer()
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        // Plain style: the default button style tints the whole
        // label with the accent color, which turned the game title
        // blue. With .plain the label renders its own colors
        // (white title, secondary play time).
        .buttonStyle(.plain)
        .contextMenu { gameContextMenu(game) }
    }

    /// Build 77: the long-press menu on a library game card —
    /// Game Settings, Plugins (build 82), Favorite, Gallery,
    /// Manage Saves, Update Game (build 78), Lock Game (build 80),
    /// Delete Game. No dead items: View Logs is deliberately
    /// absent (logs are Files-only per build 75); Ask Siri is a
    /// system item, not an app feature; Screenshots is gone
    /// (build 82 — it only opened the Gallery on Pictures).
    /// Shared by the grid card and the list row.
    @ViewBuilder
    private func gameContextMenu(_ game: GameInfo) -> some View {
        Button {
            settingsGame = game
        } label: {
            Label("Game Settings", systemImage: "slider.horizontal.3")
        }
        Button {
            pluginsGame = game
        } label: {
            Label("Plugins", systemImage: "puzzlepiece")
        }
        Button {
            settings.toggleFavorite(game.folderName)
        } label: {
            if settings.isFavorite(game.folderName) {
                Label("Remove Favorite", systemImage: "star.slash")
            } else {
                Label("Favorite", systemImage: "star")
            }
        }
        Button {
            mediaBrowserTarget = MediaBrowserTarget(game: game, initialTab: .videos)
        } label: {
            Label("Gallery", systemImage: "photo.on.rectangle")
        }
        Button {
            savesGame = game
        } label: {
            Label("Manage Saves", systemImage: "square.and.arrow.down")
        }
        Button {
            updateGame = game
        } label: {
            Label("Update Game", systemImage: "arrow.down.circle")
        }
        Button {
            lockGame = game
        } label: {
            if GameLockStore.isLocked(game) {
                Label("Lock Game", systemImage: "lock.fill")
            } else {
                Label("Lock Game", systemImage: "lock")
            }
        }
        Button(role: .destructive) {
            gamePendingFullDelete = game
        } label: {
            Label("Delete Game", systemImage: "trash")
        }
    }

    // MARK: - List layout (Settings → List)

    private var listContent: some View {
        List {
            Section {
                searchField
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
            }
            // Build 81: collection chips under search, same as
            // the grid layout.
            if !settings.collections.isEmpty {
                Section {
                    collectionChips
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                }
            }
            // Build 75: no Add Game section here — it is pinned
            // to the bottom bar. The "Continue Playing" label
            // sits inside the row, not as a section header above
            // it.
            if let game = continuePlayingGame {
                Section {
                    Button { detailGame = game } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Continue Playing")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(game.title)
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    Text(AppSettings.formattedPlayTime(for: game.folderName))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                // Build 90: same bound as the grid
                                // card — the title takes the row
                                // width and wraps instead of sizing
                                // to its unwrapped intrinsic width
                                // and clipping at the right edge.
                                .frame(maxWidth: .infinity, alignment: .leading)
                                // Build 86: the small play button is
                                // gone here too (same as the grid
                                // layout's Continue Playing card) —
                                // the whole row is already a button
                                // that opens the game.
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            Section {
                ForEach(filteredGames) { game in
                    Button { detailGame = game } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(game.title)
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                Text(game.folderName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if GameLockStore.isLocked(game) {
                                Image(systemName: "lock.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if settings.isFavorite(game.folderName) {
                                Image(systemName: "star.fill")
                                    .font(.caption)
                                    .foregroundStyle(.yellow)
                            }
                            Text(game.engine.displayName)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(.quaternary, in: Capsule())
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            gamePendingDelete = game
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                    .contextMenu { gameContextMenu(game) }
                }
                if filteredGames.isEmpty {
                    Text("No games match \"\(searchText)\".")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(themeBackground)
    }

    // MARK: - Import overlay

    private var importOverlay: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(library.importPhase.isEmpty ? "Importing game…" : library.importPhase)
                .font(.subheadline)
            if !library.importFile.isEmpty {
                Text(library.importFile)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if library.importTotal > 0 {
                Text("\(library.importDone) of \(library.importTotal)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !library.importDetail.isEmpty {
                Text(library.importDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("A large game can take several minutes — this is normal, don't force-quit.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Backup All Game Saves

    private func backupAllSaves() {
        Task {
            do {
                let file = try await SaveBackupManager.backupAll()
                backupMessage = "Backup saved to Files → iOSRPGM → \(file.lastPathComponent)"
            } catch {
                backupMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Import errors

    /// Never show a bare localizedDescription again: the last import
    /// failed with just "couldn't be opened", which says nothing about
    /// why. Include the underlying NSError domain/code plus what we
    /// could see about the file (exists? size? ZIP magic? iCloud
    /// download state?) so the next failure is diagnosable from the
    /// screenshot alone.
    /// Nonisolated (pure function of its arguments) so the
    /// background import task can call it from Task.detached.
    nonisolated private func detailedError(_ error: Error, sourceURL: URL?, fileInfo: String) -> String {
        let nsError = error as NSError
        var parts = [error.localizedDescription]
        parts.append("(\(nsError.domain) \(nsError.code))")
        if let sourceURL {
            parts.append("File: “\(sourceURL.lastPathComponent)”")
        }
        if !fileInfo.isEmpty { parts.append(fileInfo) }
        return parts.joined(separator: " ")
    }

    /// What the picked archive looks like, gathered while we still
    /// hold security-scoped access: size, whether it starts with
    /// the "PK" ZIP/APK magic or the 7z magic, and whether it's an
    /// iCloud file that hasn't finished downloading yet (a common
    /// reason a copy fails with "couldn't be opened" — the file
    /// isn't actually on the device yet).
    /// Nonisolated (pure function of its argument) so the
    /// background import task can call it from Task.detached.
    nonisolated private func archiveFileInfo(for url: URL) -> String {
        let fm = FileManager.default
        var info: [String] = []
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber {
            info.append("size \(size.intValue) bytes")
        } else {
            info.append("size unknown (file may not exist at that path)")
        }
        if let handle = try? FileHandle(forReadingFrom: url),
           let header = try? handle.read(upToCount: 6) {
            try? handle.close()
            if header.starts(with: Data([0x50, 0x4B])) {
                info.append("starts with PK (looks like a ZIP or APK)")
            } else if header.starts(with: Data([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C])) {
                info.append("starts with the 7z magic (looks like a 7z archive)")
            } else {
                info.append("does NOT start with PK or the 7z magic (not a ZIP, 7z or APK file)")
            }
        } else {
            info.append("couldn't read the first bytes")
        }
        if let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
           values.isUbiquitousItem == true,
           values.ubiquitousItemDownloadingStatus != .current {
            info.append("still downloading from iCloud — open the file in Files and wait for it to finish downloading, then try again")
        }
        return info.joined(separator: "; ")
    }

    /// Nonisolated (pure function of its argument) so the
    /// background import task can call it from Task.detached.
    nonisolated private func folderInfo(for url: URL) -> String {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return "that path isn't a folder on disk."
        }
        let hasRootIndex = fm.fileExists(atPath: url.appendingPathComponent("index.html").path)
        let hasWwwIndex = fm.fileExists(atPath: url.appendingPathComponent("www/index.html").path)
        return "index.html at root: \(hasRootIndex ? "yes" : "no"); in www/: \(hasWwwIndex ? "yes" : "no")."
    }

    // MARK: - Import progress plumbing

    /// Forwards the importer's progress to the library (a reference
    /// type, so the background import task can update it and the
    /// overlay re-renders). The importer calls this off the main
    /// thread, so hop to MainActor here.
    /// Called on the main actor BEFORE the detached import task
    /// starts (see importPickedFile/importPickedFolder) — the task
    /// only receives the finished closure, never this method.
    private func importProgress() -> MediaConverter.ImportProgress {
        { phase, file, done, total, detail in
            Task { @MainActor in
                library.importPhase = phase
                library.importFile = file
                library.importDone = done
                library.importTotal = total
                library.importDetail = detail
            }
        }
    }

    // MARK: - Archive import (ZIP / 7z / RAR / APK)

    /// Import the picked archive directly from its security-scoped
    /// URL — no temp copy. A game archive can be ~9 GB, so copying
    /// it first would double the disk use and the old in-memory
    /// extractor couldn't open it at all; the streaming extractors
    /// read it in place while security-scoped access is held for
    /// the whole extraction (a big game can take several minutes
    /// to unpack). GameImporter dispatches on the file's magic
    /// bytes (build 95), not its name — a misnamed archive still
    /// imports with the right extractor.
    private func importPickedFile(_ url: URL) {
        library.isImporting = true
        library.importError = nil
        library.resetImportProgress()
        // Build the progress closure here, on the main actor — the
        // detached task below only receives it, never the method.
        let progress = importProgress()
        Task.detached(priority: .userInitiated) {
            var fileInfo = ""
            do {
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                guard accessing else {
                    throw NSError(
                        domain: "iOSRPGM", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Couldn't access that file."]
                    )
                }
                fileInfo = archiveFileInfo(for: url)
                let result = try await GameImporter.importArchive(at: url, progress: progress)
                await MainActor.run {
                    library.isImporting = false
                    library.resetImportProgress()
                    library.refresh()
                    if let summary = result.summaryText {
                        importSummaryGame = library.games.first { $0.folderName == result.folderName }
                        importSummaryOffersTranslation = result.translationScan?.isNonEnglish == true
                        importSummary = summary
                    }
                }
            } catch {
                let message = detailedError(error, sourceURL: url, fileInfo: fileInfo)
                await MainActor.run {
                    library.isImporting = false
                    library.resetImportProgress()
                    library.importError = message
                }
            }
        }
    }

    // MARK: - Folder import

    /// Import an already-extracted game folder: the manual path that
    /// bypasses ZIP unpacking entirely (useful when a ZIP won't open).
    /// The copy happens inside the security-scoped access block, since
    /// GameImporter copies the folder recursively.
    private func importPickedFolder(_ url: URL) {
        library.isImporting = true
        library.importError = nil
        library.resetImportProgress()
        // Build the progress closure here, on the main actor — the
        // detached task below only receives it, never the method.
        let progress = importProgress()
        Task.detached(priority: .userInitiated) {
            var fileInfo = ""
            do {
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                guard accessing else {
                    throw NSError(
                        domain: "iOSRPGM", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Couldn't access that folder."]
                    )
                }
                fileInfo = folderInfo(for: url)
                let result = try await GameImporter.importFolder(at: url, progress: progress)
                await MainActor.run {
                    library.isImporting = false
                    library.resetImportProgress()
                    library.refresh()
                    if let summary = result.summaryText {
                        importSummaryGame = library.games.first { $0.folderName == result.folderName }
                        importSummaryOffersTranslation = result.translationScan?.isNonEnglish == true
                        importSummary = summary
                    }
                }
            } catch {
                let message = detailedError(error, sourceURL: url, fileInfo: fileInfo)
                await MainActor.run {
                    library.isImporting = false
                    library.resetImportProgress()
                    library.importError = message
                }
            }
        }
    }
    // MARK: - Game update (build 78)

    /// Update a game from a picked archive or folder: same
    /// security-scoped + detached-task shape as the import
    /// functions, but the update swaps the new version into the
    /// existing folder (same folder name) instead of creating a
    /// new one, so saves, favorites, the custom cover and plugin
    /// records survive. GameImporter.updateGame dispatches on
    /// whether the URL is a folder, so one function covers both
    /// pickers. A failed/invalid update leaves the existing game
    /// untouched and shows the "Couldn't update that game" alert
    /// (not the import alert). The import progress overlay is
    /// reused, with its phase seeded to "Updating game…" so the
    /// overlay title is honest while the real phases load.
    private func updatePicked(_ url: URL, for game: GameInfo) {
        library.isImporting = true
        library.importError = nil
        library.resetImportProgress()
        library.importPhase = "Updating game…"
        // Build the progress closure here, on the main actor — the
        // detached task below only receives it, never the method.
        let progress = importProgress()
        Task.detached(priority: .userInitiated) {
            var fileInfo = ""
            do {
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                guard accessing else {
                    throw NSError(
                        domain: "iOSRPGM", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Couldn't access that file."]
                    )
                }
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                fileInfo = isDir ? folderInfo(for: url) : archiveFileInfo(for: url)
                let result = try await GameImporter.updateGame(game, from: url, progress: progress)
                await MainActor.run {
                    library.isImporting = false
                    library.resetImportProgress()
                    library.refresh()
                    if let summary = result.summaryText {
                        importSummaryGame = library.games.first { $0.folderName == result.folderName }
                        importSummaryOffersTranslation = result.translationScan?.isNonEnglish == true
                        importSummary = summary
                    }
                }
            } catch {
                let message = detailedError(error, sourceURL: url, fileInfo: fileInfo)
                await MainActor.run {
                    library.isImporting = false
                    library.resetImportProgress()
                    updateError = message
                }
            }
        }
    }
}

// MARK: - Cover art

/// A game's cover thumbnail, resolved by GameCover: a custom pick
/// first, then the title screen (System.json title1Name), then the
/// game's own icon (when it is not the stock default), then the
/// first title image (img/titles1, then img/titles2, then
/// img/pictures), else a plain grey placeholder with the game's
/// initials. Never crashes on a missing image; loads off the main
/// thread and caches, so scrolling the grid stays smooth. Reloads
/// when the game's cover changes (GameCover.didChangeNotification).
///
/// Build 17: the whole image is always shown, never cropped.
/// The old version used scaledToFill with no fixed frame, so a
/// full-screen title image blew up to a zoomed-in slice ("NTIN")
/// and the card grew to fill the screen. Now the image is
/// scaledToFit inside a fixed 4:3 frame (the game's title images
/// are 4:3) on a dark backdrop, so it letterboxes instead of
/// cropping — and the frame's height is always derived from its
/// width, so a card can never grow unbounded. Large images are
/// also downsampled on load (max 1024px) so a huge source file
/// cannot push the layout around.
struct CoverImage: View {
    let game: GameInfo

    @State private var image: UIImage?

    private static var cache = NSCache<NSString, UIImage>()

    /// Drop one game's cached thumbnail (called when its cover
    /// changes). The view reloads via the notification below.
    static func invalidateCache(for folderName: String) {
        cache.removeObject(forKey: folderName as NSString)
    }

    var body: some View {
        // Build 86: the cover's size is driven by its CONTAINER's
        // width, never by the image's intrinsic size. The old
        // ZStack + .aspectRatio let a wide title image size the
        // cover wider than its grid cell / the screen — the image
        // drew at its own aspect ratio instead of 4:3 — so library
        // cards overlapped each other and the detail page was cut
        // off on both sides. A GeometryReader reads the width the
        // parent actually offers and the frame is set explicitly
        // from it; the outer .aspectRatio bounds the
        // GeometryReader's height to width x 3/4.
        GeometryReader { geo in
            ZStack {
                // Dark backdrop behind the image (visible only while
                // it loads) and behind the initials placeholder.
                Color(red: 0.11, green: 0.11, blue: 0.118)
                if let image {
                    // Build 83: aspect-FILL into the fixed 4:3 frame,
                    // clipped — every card is the same size. The old
                    // scaledToFit letterboxed each image at its own
                    // aspect ratio, so a wide banner was short and a
                    // tall portrait was tall, and the cards were
                    // different heights.
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    LinearGradient(
                        colors: [Color(red: 0.35, green: 0.35, blue: 0.36), Color(red: 0.15, green: 0.15, blue: 0.16)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                    Text(initials)
                        .font(.title.weight(.bold))
                        .foregroundStyle(.white.opacity(0.9))
                }
            }
            .frame(width: geo.size.width, height: geo.size.width * 3 / 4)
            .clipped()
        }
        .aspectRatio(4 / 3, contentMode: .fit)
        .onAppear { load() }
        .onReceive(NotificationCenter.default.publisher(for: GameCover.didChangeNotification)) { note in
            guard let folder = note.object as? String, folder == game.folderName else { return }
            Self.cache.removeObject(forKey: game.folderName as NSString)
            image = nil
            load()
        }
    }

    private var initials: String {
        let words = game.title.split(separator: " ").filter { !$0.isEmpty }
        let letters = words.prefix(2).compactMap { $0.first }
        let result = String(letters)
        return result.isEmpty ? "?" : result.uppercased()
    }

    private func load() {
        let key = game.folderName as NSString
        if let cached = Self.cache.object(forKey: key) {
            image = cached
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            // Custom pick → title screen → non-stock icon →
            // first title image (GameCover's order, build 82).
            // Decrypted through AssetDecrypter so a still-encrypted
            // title screen (.png_ / .rpgmvp, hand-dropped game)
            // decodes; plain files pass through untouched.
            guard let url = GameCover.resolvedCoverURL(for: game),
                  let data = AssetDecrypter.decryptedData(for: url, gameRoot: game.rootURL),
                  let loaded = UIImage(data: data) else { return }
            let thumb = downsampled(loaded, maxDimension: 1024)
            Self.cache.setObject(thumb, forKey: key)
            DispatchQueue.main.async { image = thumb }
        }
    }

    /// Shrink a large image to a thumbnail-sized one so the layout
    /// only ever sees a bounded image. Small images pass through
    /// untouched.
    private func downsampled(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension else { return image }
        let scale = maxDimension / longest
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

}

// MARK: - Storage Manager

/// Every game with its on-disk size and a Delete option, plus (build
/// 76) an Overview of what is taking the space and a System Cleanup
/// that deletes only the app's cache. Sizes are computed off the main
/// thread on appear (a 9 GB game takes a moment to walk) — the
/// Overview shows "Calculating…" until the scan finishes.
private struct StorageManagerView: View {
    @ObservedObject var library: GameLibrary
    @Environment(\.dismiss) private var dismiss

    @State private var sizes: [String: UInt64] = [:]
    @State private var gamePendingDelete: GameInfo?
    /// Nil while the storage scan is still running.
    @State private var overview: StorageOverview?
    @State private var showCleanConfirm = false
    /// Bumped after a game is deleted so the scan re-runs and the
    /// Overview totals stay correct.
    @State private var scanNonce = 0

    private var totalSize: UInt64 { sizes.values.reduce(0, +) }
    private var cacheBytes: UInt64 { overview?.bytes[.cache] ?? 0 }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let overview {
                        LabeledContent("Total", value: GameLibrary.formattedSize(overview.total))
                        segmentedBar(overview)
                        ForEach(StorageCategory.allCases, id: \.self) { category in
                            let bytes = overview.bytes[category] ?? 0
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(category.color)
                                    .frame(width: 10, height: 10)
                                Text(category.name)
                                Spacer()
                                Text(GameLibrary.formattedSize(bytes))
                                    .foregroundStyle(.secondary)
                                Text(overview.percent(for: category))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 44, alignment: .trailing)
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Calculating…")
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Overview")
                } footer: {
                    Text("Real sizes, computed by scanning the app's storage. Empty categories are listed as 0.")
                }

                Section {
                    HStack {
                        Label("Cache", systemImage: "trash")
                        Spacer()
                        if overview == nil {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text(GameLibrary.formattedSize(cacheBytes))
                                .foregroundStyle(.secondary)
                        }
                        Button("Clean") { showCleanConfirm = true }
                            .buttonStyle(.bordered)
                            .disabled(overview == nil || cacheBytes == 0)
                    }
                } header: {
                    Text("System Cleanup")
                } footer: {
                    Text("Removes only the app's cache and temporary files. Games, saves, backups, and logs are never touched.")
                }

                Section {
                    LabeledContent("Games total", value: GameLibrary.formattedSize(totalSize))
                    LabeledContent("Games", value: "\(library.games.count)")
                }
                Section {
                    ForEach(library.games) { game in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(game.title)
                                    .font(.headline)
                                Text(game.folderName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let size = sizes[game.folderName] {
                                Text(GameLibrary.formattedSize(size))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            } else {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Button(role: .destructive) {
                                gamePendingDelete = game
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                } header: {
                    Text("Games")
                } footer: {
                    Text("Deleting a game removes its folder only — its save data is stored separately by the player and is not deleted with the game.")
                }
            }
            .navigationTitle("Storage Manager")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog(
                "Delete this game?",
                isPresented: Binding(
                    get: { gamePendingDelete != nil },
                    set: { if !$0 { gamePendingDelete = nil } }
                ),
                presenting: gamePendingDelete
            ) { game in
                Button("Delete Game", role: .destructive) {
                    library.delete(game)
                    sizes.removeValue(forKey: game.folderName)
                    gamePendingDelete = nil
                    // The Overview totals include this game — rescan.
                    overview = nil
                    scanNonce += 1
                }
                Button("Keep It", role: .cancel) { gamePendingDelete = nil }
            } message: { game in
                Text("“\(game.title)” will be removed from this iPhone.")
            }
            .confirmationDialog(
                "Clean cache?",
                isPresented: $showCleanConfirm,
                titleVisibility: .visible
            ) {
                Button("Clean Cache", role: .destructive) {
                    Task {
                        let newCache = await Task.detached(priority: .utility) {
                            Self.cleanCache()
                        }.value
                        // Only the cache changed — update it in place
                        // instead of re-walking every game folder.
                        if var current = overview {
                            current.bytes[.cache] = newCache
                            overview = current
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Deletes the app's cache and temporary files (about \(GameLibrary.formattedSize(cacheBytes))). Games, saves, backups, and logs are not touched.")
            }
            .task(id: scanNonce) {
                // One walk per game folder, classifying every file
                // once — that gives both the per-game sizes and the
                // image/audio/movie/other Overview categories.
                var cats: [StorageCategory: UInt64] = [:]
                for game in library.games {
                    // A delete bumps scanNonce, which cancels this
                    // task — stop so a stale scan can't overwrite
                    // the fresh one with the deleted game included.
                    guard !Task.isCancelled else { return }
                    let result = await Task.detached(priority: .utility) {
                        Self.classifyGameFolder(game)
                    }.value
                    sizes[game.folderName] = result.total
                    for (category, bytes) in result.categories {
                        cats[category, default: 0] += bytes
                    }
                }
                guard !Task.isCancelled else { return }
                let rest = await Task.detached(priority: .utility) {
                    Self.scanNonGameStorage()
                }.value
                for (category, bytes) in rest {
                    cats[category, default: 0] += bytes
                }
                guard !Task.isCancelled else { return }
                overview = StorageOverview(bytes: cats)
            }
        }
    }

    /// The segmented bar: one segment per non-empty category, width
    /// proportional to its share of the total. A 2pt minimum keeps a
    /// tiny-but-nonzero category visible.
    private func segmentedBar(_ overview: StorageOverview) -> some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                ForEach(StorageCategory.allCases, id: \.self) { category in
                    let bytes = overview.bytes[category] ?? 0
                    if overview.total > 0, bytes > 0 {
                        Rectangle()
                            .fill(category.color)
                            .frame(width: max(geo.size.width * CGFloat(bytes) / CGFloat(overview.total), 2))
                    }
                }
            }
        }
        .frame(height: 12)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    /// Walk one game folder, returning its total size and its files
    /// split into the Overview's image/audio/movie/other categories.
    /// Runs off the main thread.
    private static func classifyGameFolder(_ game: GameInfo) -> (total: UInt64, categories: [StorageCategory: UInt64]) {
        var total: UInt64 = 0
        var cats: [StorageCategory: UInt64] = [:]
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: game.folderURL,
            includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
            options: []
        ) else { return (0, cats) }
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]),
                  values.isDirectory != true,
                  let size = values.fileSize else { continue }
            let bytes = UInt64(size)
            total += bytes
            cats[classifyExtension(file.pathExtension), default: 0] += bytes
        }
        return (total, cats)
    }

    /// Images, audio, and movies by file extension. RPG Maker's
    /// encrypted files keep their media kind: .rpgmvp is a picture,
    /// .rpgmvo is audio, .rpgmvm is a movie. Everything else in a
    /// game folder is "other game files".
    private static func classifyExtension(_ ext: String) -> StorageCategory {
        switch ext.lowercased() {
        case "png", "jpg", "jpeg", "gif", "webp", "bmp", "rpgmvp": return .images
        case "ogg", "m4a", "mp3", "wav", "mid", "midi", "aac", "flac", "rpgmvo": return .audio
        case "webm", "mp4", "mov", "m4v", "avi", "mkv", "rpgmvm": return .movies
        default: return .otherGameFiles
        }
    }

    /// Everything outside the game folders: saves & backups
    /// (Documents/Saves plus the Saves-All-*.zip files in Documents),
    /// the two log files, the cache, and the app bundle itself.
    /// Runs off the main thread.
    private static func scanNonGameStorage() -> [StorageCategory: UInt64] {
        var cats: [StorageCategory: UInt64] = [:]
        let docs = GameLibrary.documentsDirectory
        let fm = FileManager.default

        var saves: UInt64 = GameLibrary.sizeOfDirectory(at: docs.appendingPathComponent("Saves"))
        if let rootFiles = try? fm.contentsOfDirectory(at: docs, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey]) {
            for file in rootFiles where file.lastPathComponent.hasPrefix("Saves-All-") && file.pathExtension == "zip" {
                saves += GameLibrary.fileSize(at: file)
            }
        }
        cats[.savesBackups] = saves

        cats[.logs] = GameLibrary.fileSize(at: DebugLog.url) + GameLibrary.fileSize(at: DebugLog.errorURL)
        cats[.cache] = Self.cacheSize()
        cats[.app] = GameLibrary.sizeOfDirectory(at: Bundle.main.bundleURL)
        return cats
    }

    /// Caches + temporary directories. This is what the Clean button
    /// measures — and what it deletes. Never games, saves, or logs.
    /// (The web view's persistent website data is NOT in here: it
    /// lives in the shared data store and is never cleared — see
    /// PlayerView — so cleaning cannot lose saves or settings.)
    private static func cacheSize() -> UInt64 {
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return GameLibrary.sizeOfDirectory(at: caches)
            + GameLibrary.sizeOfDirectory(at: fm.temporaryDirectory)
    }

    /// Delete the contents (never the directories themselves) of the
    /// caches and temporary directories, and return the cache size
    /// afterwards (normally 0). Runs off the main thread. Only
    /// cache/temp files: an import's staging folder is a UUID
    /// subfolder of tmp, and the web view's network cache lives
    /// under Caches — both are rebuildable, and no import can be
    /// running while Storage Manager is open.
    private static func cleanCache() -> UInt64 {
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        for dir in [caches, fm.temporaryDirectory] {
            guard let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for child in children {
                try? fm.removeItem(at: child)
            }
        }
        return cacheSize()
    }
}

/// One slice of the Storage Manager Overview. Colors are all
/// distinct and none is purple (build 74 made dark grey the app's
/// main color).
private enum StorageCategory: CaseIterable {
    case images, audio, movies, otherGameFiles, savesBackups, cache, logs, app

    var name: String {
        switch self {
        case .images: return "Game images"
        case .audio: return "Audio"
        case .movies: return "Movies"
        case .otherGameFiles: return "Other game files"
        case .savesBackups: return "Saves & backups"
        case .cache: return "Cache"
        case .logs: return "Logs"
        case .app: return "App"
        }
    }

    var color: Color {
        switch self {
        case .images: return .blue
        case .audio: return .green
        case .movies: return .orange
        case .otherGameFiles: return .gray
        case .savesBackups: return .yellow
        case .cache: return .cyan
        case .logs: return .mint
        case .app: return .brown
        }
    }
}

/// The Overview's numbers: bytes per category, with the total and a
/// "12.3%" share string derived from them. Empty categories stay in
/// the map as 0 (or absent, which reads as 0) and are still listed.
private struct StorageOverview {
    var bytes: [StorageCategory: UInt64]

    var total: UInt64 { bytes.values.reduce(0, +) }

    func percent(for category: StorageCategory) -> String {
        guard total > 0 else { return "0%" }
        let share = Double(bytes[category] ?? 0) / Double(total) * 100
        return String(format: "%.1f%%", share)
    }
}
