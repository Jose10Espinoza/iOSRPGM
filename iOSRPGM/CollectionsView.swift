import SwiftUI

/// A named group of games, for filtering the library.
/// Stored in UserDefaults as JSON via AppSettings (build 81).
/// A collection holds folder names — the stable game identity —
/// so a renamed title does not break it. Folders of games that
/// no longer exist are dropped when a collection is saved.
struct GameCollection: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var folders: [String]

    init(id: UUID = UUID(), name: String, folders: [String] = []) {
        self.id = id
        self.name = name
        self.folders = folders
    }

    var gameCount: Int { folders.count }
}

/// Collections: the list of the user's collections, with create,
/// rename, edit (which games belong) and delete. Reached from the
/// library ⋯ menu ("New Collection", build 81) — the menu opens
/// this screen, and the New Collection button here opens the
/// create sheet. The library shows the collections as chips under
/// the search bar (see LibraryView.collectionChips); tapping a
/// chip filters the library to that collection's games.
struct CollectionsView: View {
    let games: [GameInfo]

    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss

    @State private var editing: GameCollection?
    @State private var creating = false
    @State private var pendingDelete: GameCollection?

    var body: some View {
        NavigationStack {
            List {
                if settings.collections.isEmpty {
                    Text("No collections yet — tap New Collection to group games together, then filter the library with the chips under search.")
                        .foregroundStyle(.secondary)
                }
                ForEach(settings.collections) { collection in
                    Button { editing = collection } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(collection.name)
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                Text(collection.gameCount == 1 ? "1 game" : "\(collection.gameCount) games")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            pendingDelete = collection
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
            .navigationTitle("Collections")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { creating = true } label: {
                        Label("New Collection", systemImage: "plus")
                    }
                }
            }
            .sheet(isPresented: $creating) {
                CollectionEditView(games: games, existing: nil)
            }
            .sheet(item: $editing) { collection in
                CollectionEditView(games: games, existing: collection)
            }
            .confirmationDialog(
                "Delete this collection?",
                isPresented: Binding(
                    get: { pendingDelete != nil },
                    set: { if !$0 { pendingDelete = nil } }
                ),
                presenting: pendingDelete
            ) { collection in
                Button("Delete Collection", role: .destructive) {
                    settings.removeCollection(collection)
                    pendingDelete = nil
                }
                Button("Keep It", role: .cancel) { pendingDelete = nil }
            } message: { collection in
                Text("“\(collection.name)” will be removed. The games in it are not deleted — only the collection itself.")
            }
        }
    }
}

/// Create a collection, or rename one and pick which games belong.
/// On save, folders of games that no longer exist are dropped.
private struct CollectionEditView: View {
    let games: [GameInfo]
    let existing: GameCollection?

    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var selected: Set<String>

    init(games: [GameInfo], existing: GameCollection?) {
        self.games = games
        self.existing = existing
        _name = State(initialValue: existing?.name ?? "")
        _selected = State(initialValue: Set(existing?.folders ?? []))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Collection name", text: $name)
                        .autocorrectionDisabled()
                }
                Section {
                    ForEach(games) { game in
                        Button {
                            if selected.contains(game.folderName) {
                                selected.remove(game.folderName)
                            } else {
                                selected.insert(game.folderName)
                            }
                        } label: {
                            HStack {
                                Text(game.title)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if selected.contains(game.folderName) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(Color.accentColor)
                                } else {
                                    Image(systemName: "circle")
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("Games")
                } footer: {
                    Text("Only the games you pick show up when this collection's chip is tapped in the library.")
                }
            }
            .navigationTitle(existing == nil ? "New Collection" : "Edit Collection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        save()
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func save() {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Keep the library's order; drop folders of games that
        // no longer exist.
        let folders = games
            .filter { selected.contains($0.folderName) }
            .map(\.folderName)
        if let existing {
            settings.updateCollection(id: existing.id, name: cleanName, folders: folders)
        } else {
            settings.addCollection(name: cleanName, folders: folders)
        }
    }
}
