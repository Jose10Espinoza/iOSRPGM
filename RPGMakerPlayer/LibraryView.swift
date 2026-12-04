import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The library: every imported game, tap to play, swipe to delete.
struct LibraryView: View {
    @ObservedObject var library: GameLibrary

    @State private var showZipImporter = false
    @State private var showFolderImporter = false
    @State private var selectedGame: GameInfo?
    @State private var gamePendingDelete: GameInfo?
    @State private var showDebugLog = false
    @State private var debugLogText = ""
    @State private var optionsGame: GameInfo?

    var body: some View {
        NavigationStack {
            Group {
                if library.games.isEmpty {
                    ContentUnavailableView(
                        "No games yet",
                        systemImage: "gamecontroller",
                        description: Text("Import a ZIP of an RPG Maker MV or MZ game, import a folder you already extracted, or drop a game folder into Games in the Files app.")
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
                            .contextMenu {
                                Button {
                                    optionsGame = game
                                } label: {
                                    Label("Plugins & Settings", systemImage: "slider.horizontal.3")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("iOSRPGM")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        debugLogText = DebugLog.read()
                        showDebugLog = true
                    } label: {
                        Label("Debug Log", systemImage: "doc.text")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { showZipImporter = true } label: {
                            Label("Import ZIP…", systemImage: "archivebox")
                        }
                        Button { showFolderImporter = true } label: {
                            Label("Import Folder…", systemImage: "folder")
                        }
                    } label: {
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
                        Text("A large game can take several minutes — this is normal, don't force-quit.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(24)
                    .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .fileImporter(
                isPresented: $showZipImporter,
                allowedContentTypes: [.zip],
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
            .sheet(item: $optionsGame) { game in
                GameOptionsSheet(game: game)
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
            .onAppear { library.refresh() }
        }
    }

    // MARK: - Import errors

    /// Never show a bare localizedDescription again: the last import
    /// failed with just "couldn't be opened", which says nothing about
    /// why. Include the underlying NSError domain/code plus what we
    /// could see about the file (exists? size? ZIP magic? iCloud
    /// download state?) so the next failure is diagnosable from the
    /// screenshot alone.
    private func detailedError(_ error: Error, sourceURL: URL?, fileInfo: String) -> String {
        let nsError = error as NSError
        var parts = [error.localizedDescription]
        parts.append("(\(nsError.domain) \(nsError.code))")
        if let sourceURL {
            parts.append("File: “\(sourceURL.lastPathComponent)”")
        }
        if !fileInfo.isEmpty { parts.append(fileInfo) }
        return parts.joined(separator: " ")
    }

    /// What the picked ZIP looks like, gathered while we still hold
    /// security-scoped access: size, whether it starts with the "PK"
    /// ZIP magic, and whether it's an iCloud file that hasn't finished
    /// downloading yet (a common reason a copy fails with "couldn't be
    /// opened" — the file isn't actually on the device yet).
    private func zipFileInfo(for url: URL) -> String {
        let fm = FileManager.default
        var info: [String] = []
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber {
            info.append("size \(size.intValue) bytes")
        } else {
            info.append("size unknown (file may not exist at that path)")
        }
        if let handle = try? FileHandle(forReadingFrom: url),
           let header = try? handle.read(upToCount: 2) {
            try? handle.close()
            info.append(header == Data([0x50, 0x4B]) ? "starts with PK (looks like a ZIP)" : "does NOT start with PK (not a ZIP file)")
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

    private func folderInfo(for url: URL) -> String {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return "that path isn't a folder on disk."
        }
        let hasRootIndex = fm.fileExists(atPath: url.appendingPathComponent("index.html").path)
        let hasWwwIndex = fm.fileExists(atPath: url.appendingPathComponent("www/index.html").path)
        return "index.html at root: \(hasRootIndex ? "yes" : "no"); in www/: \(hasWwwIndex ? "yes" : "no")."
    }

    // MARK: - ZIP import

    /// Import the picked ZIP directly from its security-scoped URL —
    /// no temp copy. A game ZIP can be ~9 GB, so copying it first
    /// would double the disk use and the old in-memory extractor
    /// couldn't open it at all; the streaming extractor reads it
    /// in place while security-scoped access is held for the whole
    /// extraction (a big game can take several minutes to unpack).
    private func importPickedFile(_ url: URL) {
        library.isImporting = true
        library.importError = nil
        Task.detached(priority: .userInitiated) {
            var fileInfo = ""
            do {
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                guard accessing else {
                    throw NSError(
                        domain: "RPGMakerPlayer", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Couldn't access that file."]
                    )
                }
                fileInfo = zipFileInfo(for: url)
                _ = try GameImporter.importArchive(at: url)
                await MainActor.run {
                    library.isImporting = false
                    library.refresh()
                }
            } catch {
                let message = detailedError(error, sourceURL: url, fileInfo: fileInfo)
                await MainActor.run {
                    library.isImporting = false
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
        Task.detached(priority: .userInitiated) {
            var fileInfo = ""
            do {
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                guard accessing else {
                    throw NSError(
                        domain: "RPGMakerPlayer", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Couldn't access that folder."]
                    )
                }
                fileInfo = folderInfo(for: url)
                _ = try GameImporter.importFolder(at: url)
                await MainActor.run {
                    library.isImporting = false
                    library.refresh()
                }
            } catch {
                let message = detailedError(error, sourceURL: url, fileInfo: fileInfo)
                await MainActor.run {
                    library.isImporting = false
                    library.importError = message
                }
            }
        }
    }
}
