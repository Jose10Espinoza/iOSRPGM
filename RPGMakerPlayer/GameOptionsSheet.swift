import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Per-game options, opened by long-pressing a game in the library.
///
/// Two tabs: Plugins (the main content — an on/off toggle per plugin
/// in js/plugins.js) and Settings (game info, restore the plugins.js
/// backup, view the debug log). Changes take effect the next time the
/// game is opened — nothing here touches a running game.
struct GameOptionsSheet: View {
    let game: GameInfo

    @Environment(\.dismiss) private var dismiss

    @State private var selectedTab = 0 // 0 = Plugins, 1 = Settings
    @State private var entries: [PluginEntry] = []
    @State private var searchText = ""
    @State private var loadFailed = false
    @State private var backupExists = false
    @State private var errorMessage: String?
    @State private var showDebugLog = false
    @State private var debugLogText = ""
    @State private var isConvertingMedia = false
    @State private var convertFile = ""
    @State private var convertDone = 0
    @State private var convertTotal = 0
    @State private var convertDetail = ""
    @State private var convertResult: String?
    @State private var coverSource: GameCover.Source = .title
    @State private var showFileCoverPicker = false
    @State private var showPhotoCoverPicker = false
    @State private var showFolderCoverBrowser = false
    @State private var coverMessage: String?
    /// Build 27: compatibility records for this game, keyed by
    /// plugin name (Documents/PluginStatus/<folder>.json). Drives
    /// the per-plugin status lines in the Plugins tab.
    @State private var compatRecords: [String: PluginCompatRecord] = [:]
    @State private var isCheckingCompat = false
    @State private var compatResult: String?

    /// Plugins matching the search, by name or description
    /// (case-insensitive substring). Empty search shows the full list.
    private var filteredEntries: [PluginEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return entries }
        let needle = query.lowercased()
        return entries.filter {
            $0.name.lowercased().contains(needle)
                || $0.description.lowercased().contains(needle)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Section", selection: $selectedTab) {
                    Text("Plugins").tag(0)
                    Text("Settings").tag(1)
                }
                .pickerStyle(.segmented)
                .padding()

                if selectedTab == 0 {
                    pluginsView
                } else {
                    settingsView
                }
            }
            .navigationTitle(game.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .onAppear {
                reload()
                backupExists = PluginManager.backupExists(game: game)
                coverSource = GameCover.source(for: game)
            }
            .fileImporter(
                isPresented: $showFileCoverPicker,
                allowedContentTypes: [UTType.png, UTType.jpeg],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first { setCoverFromFile(url) }
                case .failure(let error):
                    coverMessage = "Couldn't open that file: \(error.localizedDescription)"
                }
            }
            .sheet(isPresented: $showPhotoCoverPicker) {
                PhotoCoverPicker { image in
                    setCoverFromImage(image)
                }
            }
            .sheet(isPresented: $showFolderCoverBrowser) {
                GameFolderCoverBrowser(game: game)
            }
            .sheet(isPresented: $showDebugLog) {
                NavigationStack {
                    ScrollView {
                        Text(debugLogText)
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                    .navigationTitle("Debug Log")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { showDebugLog = false }
                        }
                        ToolbarItem(placement: .primaryAction) {
                            Button("Copy") { UIPasteboard.general.string = debugLogText }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Plugins tab

    private var pluginsView: some View {
        Group {
            if loadFailed {
                ContentUnavailableView(
                    "No plugins found for this game",
                    systemImage: "puzzlepiece",
                    description: Text("This game has no js/plugins.js, or it couldn't be read. Nothing was changed.")
                )
            } else {
                List {
                    Section {
                        TextField("Search plugins", text: $searchText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    Section {
                        if filteredEntries.isEmpty {
                            Text("No plugins match \"\(searchText)\".")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(filteredEntries) { entry in
                            Toggle(isOn: binding(for: entry)) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.name)
                                        .font(.headline)
                                    if !entry.description.isEmpty {
                                        Text(entry.description)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(3)
                                    }
                                    if let note = compatNote(for: entry) {
                                        Text(note.text)
                                            .font(.caption)
                                            .foregroundStyle(note.color)
                                            .lineLimit(3)
                                    }
                                }
                            }
                        }
                    } footer: {
                        Text("Takes effect next time you open the game. Turning a plugin off removes its menus and features — they only come back if the plugin is turned on again. Turning off a plugin that other plugins depend on can break the game — if it does, restore the backup from Settings.")
                    }
                    if let errorMessage {
                        Section {
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Settings tab

    private var settingsView: some View {
        List {
            Section("Game") {
                LabeledContent("Engine", value: game.engine.displayName)
                LabeledContent("Folder", value: game.folderName)
                LabeledContent("Plugins", value: loadFailed ? "—" : "\(entries.count)")
                LabeledContent("Plugins backup", value: backupExists ? "Saved" : "None yet")
                if !compatRecords.isEmpty {
                    let offCount = compatRecords.values.filter { $0.autoDisabled }.count
                    if offCount > 0 {
                        LabeledContent("Turned off by the check", value: "\(offCount)")
                    }
                }
            }
            Section {
                Button {
                    checkCompatibility()
                } label: {
                    Label("Check plugin compatibility", systemImage: "checkmark.shield")
                }
                .disabled(isCheckingCompat)
                if isCheckingCompat {
                    ProgressView()
                }
                if let compatResult {
                    Text(compatResult)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Compatibility")
            } footer: {
                Text("Scans every plugin for desktop-only code (Node.js, NW.js, Steamworks, Discord) and turns off the ones that can't run on this iPhone, with the reason shown under each plugin. Anything uncertain is only flagged, never turned off. Plugins that crashed the last time the game loaded are turned off the same way, with the real error shown. Turning one back on is always your call — the check won't turn it off again.")
            }
            Section {
                Toggle("Fill screen", isOn: Binding(
                    get: { AppSettings.fillScreen(for: game.folderName) },
                    set: { AppSettings.setFillScreen($0, for: game.folderName) }
                ))
            } header: {
                Text("Display")
            } footer: {
                Text("Off (default): the game is fitted to the screen with bars on the sides, like the reference player — nothing is cropped. On: the game is resized to fill the whole screen edge to edge, so more of the map shows instead of black bars. Takes effect when the game is next opened. On some games the title picture or a full-height portrait can be cropped at the edges when it is on.")
            }
            Section {
                Button(role: .destructive) {
                    if PluginManager.restoreBackup(game: game) {
                        backupExists = false
                        errorMessage = nil
                        // The original plugins.js is back, so the
                        // auto-off state is meaningless — clear it.
                        PluginCompatibilityStore.clear(game: game)
                        compatRecords = [:]
                        reload()
                    } else {
                        errorMessage = "Couldn't restore the backup."
                    }
                } label: {
                    Label("Restore plugins.js from backup", systemImage: "arrow.uturn.backward")
                }
                .disabled(!backupExists)
                Button {
                    debugLogText = DebugLog.read()
                    showDebugLog = true
                } label: {
                    Label("View Debug Log", systemImage: "doc.text")
                }
            } footer: {
                Text("Restoring puts back the original plugins.js from before your first change, and deletes the backup. Audio: this build decodes the game's .ogg files in the player (built-in Vorbis decoder) — if you still hear nothing, check the debug log for an 'ogg' line.")
            }
            Section {
                HStack(spacing: 12) {
                    CoverImage(game: game)
                        .frame(width: 96, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Cover: \(coverSource.label)")
                            .font(.subheadline.weight(.semibold))
                        Text(coverSource.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Button { showFileCoverPicker = true } label: {
                    Label("From Files", systemImage: "folder")
                }
                Button { showPhotoCoverPicker = true } label: {
                    Label("From Gallery", systemImage: "photo")
                }
                Button { showFolderCoverBrowser = true } label: {
                    Label("From Game Folder", systemImage: "folder.badge.plus")
                }
                Button {
                    GameCover.removeCustomCover(for: game)
                    coverSource = GameCover.source(for: game)
                    coverMessage = "Cover reset to the default."
                } label: {
                    Label("Default", systemImage: "arrow.uturn.backward")
                }
                .disabled(coverSource != .custom)
                if let coverMessage {
                    Text(coverMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Cover Image")
            } footer: {
                Text("Choose a cover from device files, your photo library, or this game's own folder without leaving the app. Without a custom pick, the game's own icon is used when it has one, otherwise its title image.")
            }
            Section {
                Button {
                    convertMedia()
                } label: {
                    Label("Convert media", systemImage: "film")
                }
                .disabled(isConvertingMedia)
                if isConvertingMedia {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView()
                        if !convertFile.isEmpty {
                            Text(convertFile)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        if convertTotal > 0 {
                            Text("\(convertDone) of \(convertTotal)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if !convertDetail.isEmpty {
                            Text(convertDetail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if let convertResult {
                    Text(convertResult)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Media")
            } footer: {
                Text("For a game imported before media conversion existed (or imported with conversion off): decodes every .ogg audio file to a playable .m4a and every .webm movie to a playable H.264 .mp4 next to it, in one pass, so the game plays audio and movies natively. The original .ogg and .webm files are kept. A big game takes a while — keep the app open. Files that fail to convert are skipped: failed audio falls back to the built-in decoder, and a movie that can't be decoded on this iPhone (VP9, or a corrupt file) is named in the debug log with the PC ffmpeg fallback.")
            }
            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    // MARK: - Cover image

    /// From Files: copy the picked image into Covers/ as this
    /// game's custom cover. The picker URL is security-scoped, so
    /// access it while copying.
    private func setCoverFromFile(_ url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard accessing else {
            coverMessage = "Couldn't access that file."
            return
        }
        if GameCover.setCustomCover(from: url, for: game) {
            coverSource = .custom
            coverMessage = "Cover set from \(url.lastPathComponent)."
        } else {
            coverMessage = "That file couldn't be used as a cover — it may not be a readable image."
        }
    }

    /// From Gallery: store the picked photo as this game's custom
    /// cover.
    private func setCoverFromImage(_ image: UIImage) {
        if GameCover.setCustomCover(image: image, for: game) {
            coverSource = .custom
            coverMessage = "Cover set from your photo library."
        } else {
            coverMessage = "That photo couldn't be used as a cover."
        }
    }

    // MARK: - State

    /// Convert this game's media in place (same single pass a
    /// fresh import runs): .ogg audio to .m4a and .webm movies to
    /// .mp4. Progress shows live; failed files are listed, never
    /// fatal. A movie that can't be decoded on this iPhone (VP9,
    /// or a corrupt file) stays unconverted — the result text
    /// says so and points at the debug log for the ffmpeg
    /// fallback.
    private func convertMedia() {
        isConvertingMedia = true
        convertResult = nil
        convertFile = ""
        convertDone = 0
        convertTotal = 0
        convertDetail = ""
        Task {
            let result = await MediaConverter.convertGameMedia(gameRoot: game.rootURL) { _, file, done, total, detail in
                Task { @MainActor in
                    convertFile = file
                    convertDone = done
                    convertTotal = total
                    convertDetail = detail
                }
            }
            await MainActor.run {
                isConvertingMedia = false
                if result.totalFiles == 0 {
                    convertResult = "No audio or movies found that needed converting — this game may already be converted."
                } else if result.totalFailed.isEmpty {
                    // "0 converted" with no failures means every
                    // file already had a converted copy — say so,
                    // instead of looking like the run did nothing
                    // (build 33: Jose's run converted 0 of 2183
                    // because 2181 were already converted).
                    if result.totalConverted == 0 {
                        convertResult = "Already converted — \(result.totalSkipped) file(s) already had a converted copy, nothing new to do."
                    } else {
                        convertResult = "Done — \(result.totalConverted) file(s) converted (\(result.audioConverted) audio, \(result.videoConverted) video)."
                    }
                } else {
                    // Name each kind's failures separately, and
                    // only blame the PC ffmpeg step when a VIDEO
                    // actually failed (build 33): the old text
                    // said "video needs the PC ffmpeg step" for
                    // every failure, including runs where the only
                    // failures were audio files — the two known
                    // non-Vorbis files, which no video step would
                    // fix. Audio failures fall back to the
                    // built-in decoder trying the original file at
                    // runtime; the debug log names the exact stage
                    // per file.
                    var parts: [String] = []
                    if !result.audioFailed.isEmpty {
                        let names = result.audioFailed.prefix(3).joined(separator: ", ")
                        let more = result.audioFailed.count > 3 ? " (+\(result.audioFailed.count - 3) more)" : ""
                        parts.append("\(names)\(more) (audio — the built-in decoder will try the original file at runtime)")
                    }
                    if !result.videoFailed.isEmpty {
                        let names = result.videoFailed.prefix(3).joined(separator: ", ")
                        let more = result.videoFailed.count > 3 ? " (+\(result.videoFailed.count - 3) more)" : ""
                        parts.append("\(names)\(more) (video — needs the PC ffmpeg step, see the debug log)")
                    }
                    convertResult = "Done — \(result.totalConverted) of \(result.totalFiles) converted (\(result.totalSkipped) already converted). \(result.totalFailed.count) failed: \(parts.joined(separator: "; "))"
                }
                DebugLog.log("media convert game=\"\(game.title)\" total=\(result.totalFiles) converted=\(result.totalConverted) skipped=\(result.totalSkipped) audioFailed=\(result.audioFailed) videoFailed=\(result.videoFailed)")
            }
        }
    }

    private func reload() {
        switch PluginManager.load(game: game) {
        case .loaded(let loaded):
            entries = loaded
            loadFailed = false
        case .missing, .unparseable:
            entries = []
            loadFailed = true
        }
        compatRecords = PluginCompatibilityStore.records(for: game)
    }

    /// The status line under a plugin row, from its compatibility
    /// record and its current toggle state. Plain "Off" (no record)
    /// means the user turned it off by hand — that is never
    /// re-labelled. A record only ever describes what the CHECK
    /// found, so a broken config is shown with its real error, not
    /// as "incompatible with iOS".
    private func compatNote(for entry: PluginEntry) -> (text: String, color: Color)? {
        guard let record = compatRecords[entry.name] else { return nil }
        if !entry.status {
            switch record.kind {
            case .incompatible:
                return ("Off — incompatible with iOS: \(record.reason)", .orange)
            case .crashed:
                return ("Off — crashed at load: \(record.reason)", .orange)
            case .review:
                return nil
            }
        }
        // The plugin is ON.
        if record.userOverridden {
            switch record.kind {
            case .incompatible:
                return ("Flagged as incompatible with iOS: \(record.reason) — you turned it back on", .orange)
            case .crashed:
                return ("Crashed at load before: \(record.reason) — you turned it back on", .orange)
            case .review:
                return ("Review: \(record.reason) — you turned it back on", .secondary)
            }
        }
        if record.kind == .review {
            return ("Review: \(record.reason)", .secondary)
        }
        return nil
    }

    /// Run the compatibility scan on this already-imported game
    /// (same scan a fresh import runs). Off the main thread — a
    /// 278-plugin game reads megabytes of JS.
    private func checkCompatibility() {
        isCheckingCompat = true
        compatResult = nil
        Task.detached(priority: .userInitiated) {
            let report = PluginCompatibilityChecker.scanAndApply(game: game)
            await MainActor.run {
                isCheckingCompat = false
                compatResult = report.summaryText
                reload()
            }
        }
    }

    private func binding(for entry: PluginEntry) -> Binding<Bool> {
        Binding(
            get: { entry.status },
            set: { newValue in
                if PluginManager.setStatus(game: game, entry: entry, enabled: newValue) {
                    if let i = entries.firstIndex(where: { $0.index == entry.index }) {
                        entries[i].status = newValue
                    }
                    backupExists = PluginManager.backupExists(game: game)
                    errorMessage = nil
                    if newValue {
                        // Turned back on by hand after an auto-off:
                        // the finding stays visible, but the check
                        // must never turn it off again.
                        PluginCompatibilityStore.markUserOverridden(game: game, plugin: entry.name)
                    } else {
                        // Turned off by hand: plain "Off by you" —
                        // the auto-off record goes away with it.
                        PluginCompatibilityStore.removeRecord(game: game, plugin: entry.name)
                    }
                    compatRecords = PluginCompatibilityStore.records(for: game)
                } else {
                    errorMessage = "Couldn't save that change — plugins.js was not modified."
                }
            }
        )
    }
}
