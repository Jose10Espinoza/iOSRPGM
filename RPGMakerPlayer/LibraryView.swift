import SwiftUI
import UniformTypeIdentifiers

/// The library: every imported game, tap to play, swipe to delete.
struct LibraryView: View {
    @ObservedObject var library: GameLibrary

    @State private var showImporter = false
    @State private var selectedGame: GameInfo?
    @State private var gamePendingDelete: GameInfo?

    var body: some View {
        NavigationStack {
            Group {
                if library.games.isEmpty {
                    ContentUnavailableView(
                        "No games yet",
                        systemImage: "gamecontroller",
                        description: Text("Import a ZIP of an RPG Maker MV or MZ game from the Files app to start playing.")
                    )
                } else {
                    List {
                        ForEach(library.games) { game in
                            Button { selectedGame = game } label: {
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
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    gamePendingDelete = game
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("RPG Maker Player")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { showImporter = true } label: {
                        Label("Import Game", systemImage: "plus")
                    }
                    .disabled(library.isImporting)
                }
            }
            .overlay {
                if library.isImporting {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Importing game…")
                            .font(.subheadline)
                    }
                    .padding(24)
                    .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.zip],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first { importPickedFile(url) }
                case .failure(let error):
                    library.importError = error.localizedDescription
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
                // Saves live in the web view's storage, not in the game
                // folder, so deleting the folder does not delete saves —
                // but a re-imported copy of the same game would pick
                // those old saves back up.
                Text("“\(game.title)” will be removed from this iPhone. Its save data is stored separately by the player and is not deleted with the game.")
            }
            .fullScreenCover(item: $selectedGame) { game in
                PlayerView(game: game) { selectedGame = nil }
            }
            .onAppear { library.refresh() }
        }
    }

    // MARK: - Import

    /// The picker hands us a security-scoped URL that can go away, so
    /// copy the ZIP to a temp file first, then import on a background
    /// task (a big game ZIP can take a few seconds to unpack).
    private func importPickedFile(_ url: URL) {
        library.isImporting = true
        library.importError = nil
        Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let tempCopy = fm.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("zip")
            do {
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                guard accessing else {
                    throw NSError(
                        domain: "RPGMakerPlayer", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Couldn't access that file."]
                    )
                }
                try fm.copyItem(at: url, to: tempCopy)
                _ = try GameImporter.importArchive(at: tempCopy)
                try? fm.removeItem(at: tempCopy)
                await MainActor.run {
                    library.isImporting = false
                    library.refresh()
                }
            } catch {
                try? fm.removeItem(at: tempCopy)
                await MainActor.run {
                    library.isImporting = false
                    library.importError = error.localizedDescription
                }
            }
        }
    }
}
