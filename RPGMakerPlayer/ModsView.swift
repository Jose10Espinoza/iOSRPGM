import SwiftUI
import UniformTypeIdentifiers

/// Mods screen (build 79): per-game mods for one game, plus the
/// Global Mods screen. Opened from the "Mods" button on the game
/// detail page. A mod is a folder of replacement files under
/// Documents/Mods/<game>/ (or Documents/Mods/Global/<engine>/ for
/// global mods) — the server serves a mod's file in place of the
/// game's own file at the same relative path, so the game folder
/// is never modified. Folders dropped in via the Files app just
/// appear; "+ Add Mod" copies a picked folder in.
struct ModsView: View {
    let game: GameInfo
    @Environment(\.dismiss) private var dismiss

    @State private var mods: [ModStore.Mod] = []
    @State private var useGlobalMods = true
    @State private var showFolderPicker = false
    @State private var isAdding = false
    @State private var message: String?
    @State private var modToRemove: ModStore.Mod?

    /// Build 74 dark grey (#3A3A3C), the app's main colour.
    private var accentGrey: Color { Color(red: 0.227, green: 0.227, blue: 0.235) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("Use Global Mods", isOn: $useGlobalMods)
                        .onChange(of: useGlobalMods) { _, value in
                            ModStore.setUseGlobalMods(value, for: game)
                        }
                    NavigationLink {
                        GlobalModsView()
                    } label: {
                        Label("Manage Global Mods", systemImage: "globe")
                    }
                } footer: {
                    Text("Changes here affect only this game. Game-specific mods take priority over global mods.")
                }

                Section("Mods") {
                    if mods.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "square.dashed")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                            Text("No mods added")
                                .font(.headline)
                            Text("Put mod folders in Mods/\(game.folderName) using the Files app, or tap Add Mod.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button { showFolderPicker = true } label: {
                                Label("Add Mod", systemImage: "plus")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(accentGrey, in: RoundedRectangle(cornerRadius: 10))
                                    .foregroundStyle(.white)
                            }
                            .buttonStyle(.plain)
                            .disabled(isAdding)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .listRowBackground(Color.clear)
                    } else {
                        ForEach(mods) { mod in
                            ModRow(mod: mod, onToggle: { enabled in
                                ModStore.setEnabled(mod, enabled: enabled)
                                refresh()
                            }, onRemove: {
                                modToRemove = mod
                            })
                        }
                        Button { showFolderPicker = true } label: {
                            Label("Add Mod", systemImage: "plus")
                        }
                        .disabled(isAdding)
                    }
                }

                if let message {
                    Section {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Mods")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear { refresh() }
            .fileImporter(
                isPresented: $showFolderPicker,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first { addMod(from: url) }
                case .failure:
                    break
                }
            }
            .alert("Remove this mod?", isPresented: Binding(
                get: { modToRemove != nil },
                set: { if !$0 { modToRemove = nil } }
            )) {
                Button("Remove", role: .destructive) {
                    if let mod = modToRemove { remove(mod) }
                    modToRemove = nil
                }
                Button("Cancel", role: .cancel) { modToRemove = nil }
            } message: {
                Text("“\(modToRemove?.name ?? "")” will be deleted. The game itself is untouched.")
            }
        }
    }

    private func refresh() {
        useGlobalMods = ModStore.useGlobalMods(for: game)
        mods = ModStore.mods(for: game)
    }

    /// Copy a picked folder into this game's mods folder. The copy
    /// runs off the main thread; security-scoped access is held
    /// for the whole copy.
    private func addMod(from url: URL) {
        isAdding = true
        message = nil
        Task {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let name = try ModStore.addMod(from: url, to: ModStore.gameModsRoot(for: game))
                await MainActor.run {
                    isAdding = false
                    message = "Added “\(name)” — it applies the next time the game loads."
                    refresh()
                }
            } catch {
                await MainActor.run {
                    isAdding = false
                    message = "Couldn't add that folder (\(error.localizedDescription))."
                }
            }
        }
    }

    private func remove(_ mod: ModStore.Mod) {
        do {
            try ModStore.removeMod(mod)
            message = "Removed “\(mod.name)”."
        } catch {
            message = "Couldn't remove “\(mod.name)” (\(error.localizedDescription))."
        }
        refresh()
    }
}

/// One mod row: folder name, enabled toggle, swipe-to-delete.
/// Shared by the per-game screen and the Global Mods screen.
struct ModRow: View {
    let mod: ModStore.Mod
    var onToggle: (Bool) -> Void
    var onRemove: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "folder")
                .foregroundStyle(.secondary)
            Text(mod.name)
                .lineLimit(2)
            Spacer()
            Toggle("", isOn: Binding(
                get: { mod.isEnabled },
                set: { onToggle($0) }
            ))
            .labelsHidden()
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) { onRemove() } label: {
                Label("Remove", systemImage: "trash")
            }
        }
    }
}

/// Global Mods screen (build 79): mods that apply to every game
/// using an engine. Opened from "Manage Global Mods" on a game's
/// Mods screen. Global mods live in Documents/Mods/Global/<engine>/.
struct GlobalModsView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var engines: [GameEngine] = []
    @State private var modsByEngine: [GameEngine: [ModStore.Mod]] = [:]
    @State private var showFolderPicker = false
    @State private var pickerEngine: GameEngine = .mv
    @State private var isAdding = false
    @State private var message: String?
    @State private var modToRemove: ModStore.Mod?

    /// Build 74 dark grey (#3A3A3C), the app's main colour.
    private var accentGrey: Color { Color(red: 0.227, green: 0.227, blue: 0.235) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Enabled mods apply to every game using this engine, including games added later.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                ForEach(engines, id: \.self) { engine in
                    Section(engine == .unknown ? "Unknown engine" : "RPG Maker \(engine.displayName)") {
                        let mods = modsByEngine[engine] ?? []
                        if mods.isEmpty {
                            VStack(spacing: 10) {
                                Image(systemName: "square.dashed")
                                    .font(.largeTitle)
                                    .foregroundStyle(.secondary)
                                Text("No mods added")
                                    .font(.headline)
                                Text("Put mod folders in Mods/Global/\(engine.rawValue) using the Files app, or tap Add Mod.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .listRowBackground(Color.clear)
                        } else {
                            ForEach(mods) { mod in
                                ModRow(mod: mod, onToggle: { enabled in
                                    ModStore.setEnabled(mod, enabled: enabled)
                                    refresh()
                                }, onRemove: {
                                    modToRemove = mod
                                })
                            }
                        }
                        Button {
                            pickerEngine = engine
                            showFolderPicker = true
                        } label: {
                            Label("Add Mod", systemImage: "plus")
                        }
                        .disabled(isAdding)
                    }
                }

                if let message {
                    Section {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Global Mods")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear { refresh() }
            .fileImporter(
                isPresented: $showFolderPicker,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first { addMod(from: url, engine: pickerEngine) }
                case .failure:
                    break
                }
            }
            .alert("Remove this mod?", isPresented: Binding(
                get: { modToRemove != nil },
                set: { if !$0 { modToRemove = nil } }
            )) {
                Button("Remove", role: .destructive) {
                    if let mod = modToRemove { remove(mod) }
                    modToRemove = nil
                }
                Button("Cancel", role: .cancel) { modToRemove = nil }
            } message: {
                Text("“\(modToRemove?.name ?? "")” will be deleted from every game using this engine. The games themselves are untouched.")
            }
        }
    }

    private func refresh() {
        engines = ModStore.enginesWithGlobalMods()
        var byEngine: [GameEngine: [ModStore.Mod]] = [:]
        for engine in engines { byEngine[engine] = ModStore.globalMods(engine: engine) }
        modsByEngine = byEngine
    }

    private func addMod(from url: URL, engine: GameEngine) {
        isAdding = true
        message = nil
        Task {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let name = try ModStore.addMod(from: url, to: ModStore.globalModsRoot(engine: engine))
                await MainActor.run {
                    isAdding = false
                    message = "Added “\(name)” for \(engine == .unknown ? "unknown-engine games" : "RPG Maker \(engine.displayName)") — it applies the next time a game using this engine loads."
                    refresh()
                }
            } catch {
                await MainActor.run {
                    isAdding = false
                    message = "Couldn't add that folder (\(error.localizedDescription))."
                }
            }
        }
    }

    private func remove(_ mod: ModStore.Mod) {
        do {
            try ModStore.removeMod(mod)
            message = "Removed “\(mod.name)”."
        } catch {
            message = "Couldn't remove “\(mod.name)” (\(error.localizedDescription))."
        }
        refresh()
    }
}
