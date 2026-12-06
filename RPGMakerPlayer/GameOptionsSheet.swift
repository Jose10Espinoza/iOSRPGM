import SwiftUI
import UIKit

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
    @State private var isConvertingAudio = false
    @State private var convertFile = ""
    @State private var convertDone = 0
    @State private var convertTotal = 0
    @State private var convertDetail = ""
    @State private var convertResult: String?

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
            }
            Section {
                Button(role: .destructive) {
                    if PluginManager.restoreBackup(game: game) {
                        backupExists = false
                        errorMessage = nil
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
                Button {
                    convertAudio()
                } label: {
                    Label("Convert audio to M4A", systemImage: "waveform")
                }
                .disabled(isConvertingAudio)
                if isConvertingAudio {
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
                Text("Audio")
            } footer: {
                Text("For a game imported before audio conversion existed (or imported with conversion off): decodes every .ogg in the game to a playable .m4a next to it, so the game plays audio natively. The original .ogg files are kept. A big game takes a while — keep the app open. Files that fail to convert are skipped and the game falls back to the built-in decoder for those.")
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

    // MARK: - State

    /// Convert this game's .ogg audio to .m4a in place (same
    /// conversion a fresh import runs). Progress shows live; failed
    /// files are listed, never fatal.
    private func convertAudio() {
        isConvertingAudio = true
        convertResult = nil
        convertFile = ""
        convertDone = 0
        convertTotal = 0
        convertDetail = ""
        Task {
            let failed = await AudioConverter.convertGameAudio(gameRoot: game.rootURL) { _, file, done, total, detail in
                Task { @MainActor in
                    convertFile = file
                    convertDone = done
                    convertTotal = total
                    convertDetail = detail
                }
            }
            await MainActor.run {
                isConvertingAudio = false
                if convertTotal == 0 {
                    convertResult = "No .ogg audio found that needed converting — this game may already be converted."
                } else if failed.isEmpty {
                    convertResult = "Done — \(convertTotal) audio files converted to M4A."
                } else {
                    convertResult = "Done — \(convertTotal - failed.count) of \(convertTotal) converted. \(failed.count) failed and will use the built-in decoder: \(failed.prefix(3).joined(separator: ", "))"
                }
                DebugLog.log("audio convert game=\"\(game.title)\" total=\(convertTotal) failed=\(failed.count)")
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
                } else {
                    errorMessage = "Couldn't save that change — plugins.js was not modified."
                }
            }
        )
    }
}
