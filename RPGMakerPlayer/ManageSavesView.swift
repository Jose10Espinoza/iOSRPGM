import SwiftUI
import UniformTypeIdentifiers

/// Manage Saves for one game: the save FILES in the active profile
/// (one file per save slot, with date and size, newest first and a
/// "Newest" badge), a profile picker, and Backup / Import / Share /
/// Delete. Saves are real files now (SaveStore), not a
/// browser-storage blob — so this screen lists what's actually on
/// disk, and deleting a file here really deletes that save.
///
/// Local Saves only. RPGPlayer also has an iCloud Saves tab; that
/// is out of scope for this build, so no dead tab is shown.
struct ManageSavesView: View {
    let game: GameInfo

    @Environment(\.dismiss) private var dismiss

    @State private var profile: String
    @State private var profiles: [String]
    @State private var files: [SaveStore.SaveFile] = []
    @State private var selection: Set<String> = []
    @State private var selectMode = false
    @State private var message: String?
    @State private var showDeleteConfirm = false
    @State private var showImporter = false
    @State private var showShare = false
    @State private var shareURLs: [URL] = []
    @State private var showNewProfile = false
    @State private var showDeleteProfileConfirm = false
    @State private var newProfileName = ""
    @State private var isWorking = false

    init(game: GameInfo) {
        self.game = game
        _profile = State(initialValue: SaveStore.activeProfile(for: game))
        _profiles = State(initialValue: SaveStore.profiles(for: game))
    }

    private var selectedFiles: [SaveStore.SaveFile] {
        files.filter { selection.contains($0.key) }
    }

    private var dateFormatter: DateFormatter {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Text("Save Profile")
                            .font(.subheadline.weight(.semibold))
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
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption)
                            }
                        }
                        Button("New") { showNewProfile = true }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Button("Delete", role: .destructive) { showDeleteProfileConfirm = true }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    LabeledContent("Saves", value: "\(files.count)")
                    if let newest = files.first {
                        LabeledContent("Newest", value: dateFormatter.string(from: newest.modified))
                    }
                } header: {
                    Text("Profile")
                } footer: {
                    Text("Switching profiles changes which saves the game loads next time. The saves you leave behind are already stored as files in the old profile — switching never deletes anything.")
                }

                Section {
                    if files.isEmpty {
                        Text("No saves in this profile yet — save at a save point in the game, then come back here.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(files) { file in
                        HStack(spacing: 12) {
                            if selectMode {
                                Image(systemName: selection.contains(file.key)
                                      ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selection.contains(file.key) ? Color.accentColor : .secondary)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(file.name)
                                        .font(.headline)
                                    if file.key == files.first?.key {
                                        Text("Newest")
                                            .font(.caption.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.accentColor, in: Capsule())
                                            .foregroundStyle(.white)
                                    }
                                }
                                Text("\(dateFormatter.string(from: file.modified)) · \(GameLibrary.formattedSize(file.size))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if selectMode {
                                if selection.contains(file.key) {
                                    selection.remove(file.key)
                                } else {
                                    selection.insert(file.key)
                                }
                            }
                        }
                    }
                } header: {
                    Text("Local Saves")
                }

                if let message {
                    Section {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Manage Saves")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { selectMode.toggle() } label: {
                            Label(selectMode ? "Done" : "Select", systemImage: "checkmark.circle")
                        }
                        Button { selectAll() } label: {
                            Label("Select All", systemImage: "checkmark.circle.fill")
                        }
                        .disabled(files.isEmpty)
                        Button { backupProfile() } label: {
                            Label("Backup", systemImage: "arrow.down.doc")
                        }
                        .disabled(files.isEmpty || isWorking)
                        Button { showImporter = true } label: {
                            Label("Import", systemImage: "square.and.arrow.down")
                        }
                        .disabled(isWorking)
                        Button { shareSelected() } label: {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                        .disabled(selection.isEmpty)
                        Button(role: .destructive) { showDeleteConfirm = true } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        .disabled(selection.isEmpty)
                    } label: {
                        Label("Actions", systemImage: "ellipsis.circle")
                    }
                }
            }
            .onAppear { refresh() }
            .alert("New Profile", isPresented: $showNewProfile) {
                TextField("Profile name", text: $newProfileName)
                    .autocorrectionDisabled()
                Button("Create") {
                    let name = newProfileName.trimmingCharacters(in: .whitespacesAndNewlines)
                    newProfileName = ""
                    guard !name.isEmpty else { return }
                    if SaveStore.createProfile(named: name, for: game) {
                        profiles = SaveStore.profiles(for: game)
                        switchProfile(to: name)
                    } else {
                        message = "Couldn't create a profile with that name."
                    }
                }
                Button("Cancel", role: .cancel) { newProfileName = "" }
            } message: {
                Text("A new profile starts empty — the game will load with no saves until you save in it.")
            }
            .confirmationDialog(
                "Delete \(selection.count) save(s)?",
                isPresented: $showDeleteConfirm
            ) {
                Button("Delete", role: .destructive) {
                    SaveStore.deleteSaveFiles(selectedFiles)
                    selection.removeAll()
                    selectMode = false
                    refresh()
                    message = "Deleted."
                }
                Button("Keep Them", role: .cancel) {}
            } message: {
                Text("This deletes the save files from this profile. It can't be undone from here — back up first if these saves matter.")
            }
            .confirmationDialog(
                "Delete profile \"\(profile)\"?",
                isPresented: $showDeleteProfileConfirm
            ) {
                Button("Delete", role: .destructive) {
                    deleteCurrentProfile()
                }
                Button("Keep It", role: .cancel) {}
            } message: {
                let count = SaveStore.profileSummary(for: game, profile: profile).count
                var text = "This deletes all \(count) save(s) in this profile. It can't be undone from here — back up first if these saves matter."
                if profile == SaveStore.defaultProfile {
                    text += " Profile 1 will remain as an empty default profile."
                }
                return Text(text)
            }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.json, .zip, .data],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first { importPickedFile(url) }
                case .failure(let error):
                    DebugLog.log("saves: import picker failed: \(error.localizedDescription)")
                    message = "Couldn't open that file: \(error.localizedDescription)"
                }
            }
            .sheet(isPresented: $showShare) {
                ShareSheet(urls: shareURLs)
            }
        }
    }

    // MARK: - State

    private func refresh() {
        profiles = SaveStore.profiles(for: game)
        files = SaveStore.saveFiles(for: game, profile: profile)
        selection = selection.intersection(files.map(\.key))
    }

    private func switchProfile(to name: String) {
        guard name != profile else { return }
        SaveStore.setActiveProfile(name, for: game)
        profile = name
        selection.removeAll()
        selectMode = false
        refresh()
        message = "Now using “\(name)”."
    }

    /// Delete the profile shown in the picker. If it was the
    /// active profile, the active profile switches to Profile 1
    /// so the next launch loads Profile 1's saves; deleting a
    /// non-active profile leaves the active one unchanged.
    /// Deleting Profile 1 removes its folder and saves, but the
    /// name stays in the picker as an empty default (profiles
    /// always lists it). Deleting an empty profile is a harmless
    /// no-op. Other profiles, game data, and backups are never
    /// touched — backups live outside profiles/.
    private func deleteCurrentProfile() {
        let deleted = profile
        let wasActive = SaveStore.activeProfile(for: game) == deleted
        if SaveStore.deleteProfile(named: deleted, for: game) {
            if wasActive {
                SaveStore.setActiveProfile(SaveStore.defaultProfile, for: game)
                profile = SaveStore.defaultProfile
            }
            selection.removeAll()
            selectMode = false
            refresh()
            if deleted == SaveStore.defaultProfile {
                message = "Deleted profile “\(deleted)”. It remains as an empty default profile."
            } else {
                message = "Deleted profile “\(deleted)”."
            }
        } else {
            message = "Couldn't delete profile “\(deleted)”."
        }
    }

    private func selectAll() {
        selectMode = true
        selection = Set(files.map(\.key))
    }

    private func backupProfile() {
        isWorking = true
        do {
            let zip = try SaveStore.backupProfileZip(game: game, profile: profile)
            message = "Backup saved to Files → iOSRPGM → Saves → \(game.folderName) → backups → \(zip.lastPathComponent)"
            shareURLs = [zip]
            showShare = true
        } catch {
            message = error.localizedDescription
        }
        isWorking = false
    }

    private func shareSelected() {
        guard !selectedFiles.isEmpty else { return }
        shareURLs = selectedFiles.map(\.url)
        showShare = true
    }

    private func importPickedFile(_ url: URL) {
        isWorking = true
        // Files-app picks are security-scoped; start access when
        // they are, but don't fail the import when they aren't (a
        // file already inside the app's own container has no scope
        // to start, yet is still readable).
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            let count = try SaveStore.importSaveFile(url, game: game, profile: profile)
            refresh()
            message = "Imported \(count) save file(s) into “\(profile)”."
        } catch {
            message = error.localizedDescription
        }
        isWorking = false
    }
}

/// System share sheet for save files / backup zips.
struct ShareSheet: UIViewControllerRepresentable {
    let urls: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: urls, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
