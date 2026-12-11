import SwiftUI

/// Update Game screen (build 78): pick a new version of a game
/// and replace its files while keeping saves, plugin settings,
/// the favorite flag, and the custom cover. Opened from the
/// long-press menu. The Files picker offers an archive (ZIP/7z/
/// APK) or an already-extracted folder — the same formats as
/// import. The actual update runs in LibraryView (security-scoped
/// access + the import progress overlay); this view only picks
/// the file and reports it back, then dismisses.
struct UpdateGameView: View {
    let game: GameInfo
    /// Called with the picked source URL and whether it is a
    /// folder (true) or an archive (false). The caller dismisses
    /// this sheet and runs the update.
    var onPick: (URL, Bool) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var showArchivePicker = false
    @State private var showFolderPicker = false

    /// Build 74 dark grey (#3A3A3C), the app's main colour.
    private var accentGrey: Color { Color(red: 0.227, green: 0.227, blue: 0.235) }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 20) {
                Text(game.title)
                    .font(.title2.weight(.bold))
                    .lineLimit(3)
                Text("Select the new version of this game. Your saves, progress and settings will be kept.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                // What is kept, spelled out so the promise is
                // checkable. No "notes" — the app has no notes
                // feature, so the screen does not claim they are kept.
                VStack(alignment: .leading, spacing: 6) {
                    keptRow("Save files — profiles and backups")
                    keptRow("Plugin on/off choices")
                    keptRow("Favorite flag")
                    keptRow("Custom cover")
                }
                .font(.subheadline)
                Menu {
                    Button { showArchivePicker = true } label: {
                        Label("Choose Archive…", systemImage: "archivebox")
                    }
                    Button { showFolderPicker = true } label: {
                        Label("Choose Folder…", systemImage: "folder")
                    }
                } label: {
                    Label("Choose New Version", systemImage: "square.and.arrow.down")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(accentGrey, in: RoundedRectangle(cornerRadius: 12))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                Spacer()
            }
            .padding(20)
            .navigationTitle("Update Game")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $showArchivePicker,
                allowedContentTypes: [.zip, .sevenZip, .rar, .apk],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first {
                        dismiss()
                        onPick(url, false)
                    }
                case .failure:
                    break
                }
            }
            .fileImporter(
                isPresented: $showFolderPicker,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first {
                        dismiss()
                        onPick(url, true)
                    }
                case .failure:
                    break
                }
            }
        }
    }

    private func keptRow(_ text: String) -> some View {
        Label(text, systemImage: "checkmark.circle.fill")
            .foregroundStyle(.secondary)
    }
}
