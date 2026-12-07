import SwiftUI

/// Game detail page: tapping a library card opens this instead of
/// launching straight into the game — big cover art, title, engine
/// badge, the active Save Profile card (name, save count,
/// last-modified), a New Profile button, a big Play button, and
/// Manage Saves + Plugins & Settings buttons. Top bar: close (X)
/// and a settings gear.
///
/// RPGPlayer's detail page also has Gallery / Mods / Report Issue /
/// Favorite — all out of scope for this build; this page is covers,
/// saves, and play.
struct GameDetailView: View {
    let game: GameInfo
    var onPlay: () -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var profile: String = ""
    @State private var profiles: [String] = []
    @State private var saveCount = 0
    @State private var lastModified: Date?
    @State private var showSaves = false
    @State private var showOptions = false
    @State private var showSettings = false
    @State private var showNewProfile = false
    @State private var newProfileName = ""
    @State private var message: String?

    private var dateFormatter: DateFormatter {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    CoverImage(game: game)
                        .clipShape(RoundedRectangle(cornerRadius: 16))

                    Text(game.title)
                        .font(.title2.weight(.bold))
                        .lineLimit(3)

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

                    Button { onPlay() } label: {
                        Label("Play", systemImage: "play.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color(red: 0.55, green: 0.36, blue: 1.0), in: RoundedRectangle(cornerRadius: 12))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)

                    HStack(spacing: 12) {
                        Button { showSaves = true } label: {
                            Label("Manage Saves", systemImage: "square.and.arrow.down")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                        Button { showOptions = true } label: {
                            Label("Plugins & Settings", systemImage: "slider.horizontal.3")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                    }

                    if let message {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(16)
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
            .sheet(isPresented: $showOptions) {
                GameOptionsSheet(game: game)
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(settings: AppSettings.shared)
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

    private func refresh() {
        profile = SaveStore.activeProfile(for: game)
        profiles = SaveStore.profiles(for: game)
        let summary = SaveStore.profileSummary(for: game, profile: profile)
        saveCount = summary.count
        lastModified = summary.modified
    }

    private func switchProfile(to name: String) {
        SaveStore.setActiveProfile(name, for: game)
        refresh()
    }
}
