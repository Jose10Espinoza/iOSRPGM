import Foundation
import PhotosUI
import SwiftUI
import UIKit

/// Per-game cover images: automatic icon detection, manual picks,
/// and the title-image fallback.
///
/// Resolution order (first match wins):
/// 1. Custom cover — a copy the user picked (Files / Gallery / Game
///    Folder), stored in Documents/Covers/<folder>.png. Survives
///    re-imports; deleted with the game.
/// 2. Auto-detected game icon — the game's own icon/icon.png (or
///    icon.png / www variants / any .png in an icon folder).
/// 3. Title image — img/titles1, img/titles2, img/pictures (as before).
/// 4. None — the initials placeholder.
///
/// Detection is lazy: the cover is resolved when it is first needed
/// (library card, Continue Playing row, options sheet), so games
/// imported before this feature existed get their icon automatically
/// with no import-time step and no migration.
enum GameCover {
    /// Posted (object = the game's folderName) whenever a game's
    /// cover changes, so CoverImage views reload.
    static let didChangeNotification = Notification.Name("GameCoverDidChange")

    // MARK: - Sources

    enum Source: Equatable {
        case custom
        case icon
        case title
        case none

        var label: String {
            switch self {
            case .custom: return "Custom"
            case .icon: return "Icon"
            case .title: return "Default"
            case .none: return "None"
            }
        }

        var detail: String {
            switch self {
            case .custom:
                return "Picked by you — overrides the game's own icon."
            case .icon:
                return "Auto-detected from the game's icon file."
            case .title:
                return "Using the game's title image."
            case .none:
                return "No cover image found — showing initials."
            }
        }
    }

    static func source(for game: GameInfo) -> Source {
        if hasCustomCover(for: game) { return .custom }
        if iconURL(for: game) != nil { return .icon }
        if titleImageURL(for: game) != nil { return .title }
        return .none
    }

    /// The image the library should show for this game, or nil for
    /// the initials placeholder.
    static func resolvedCoverURL(for game: GameInfo) -> URL? {
        customCoverURL(for: game).isFile
            ? customCoverURL(for: game)
            : iconURL(for: game) ?? titleImageURL(for: game)
    }

    // MARK: - Custom covers (Documents/Covers/)

    /// Custom covers live outside the game folder, so re-importing
    /// the game (which replaces the folder) keeps the cover, and the
    /// game itself never sees an extra file in its own folder.
    static var coversDirectory: URL {
        GameLibrary.documentsDirectory.appendingPathComponent("Covers")
    }

    static func customCoverURL(for game: GameInfo) -> URL {
        coversDirectory.appendingPathComponent(safeFileName(game.folderName) + ".png")
    }

    static func hasCustomCover(for game: GameInfo) -> Bool {
        customCoverURL(for: game).isFile
    }

    /// Store an in-memory image (e.g. from the photo picker) as this
    /// game's custom cover. Downsampled to a bounded size and saved
    /// as PNG. Returns false when the image could not be written.
    @discardableResult
    static func setCustomCover(image: UIImage, for game: GameInfo) -> Bool {
        guard let data = pngData(for: image) else { return false }
        return writeCustomCover(data, for: game)
    }

    /// Store a file (e.g. from the Files picker or the game folder)
    /// as this game's custom cover. The file is copied and converted
    /// to PNG, never referenced in place — the original may move or
    /// be deleted later. Returns false when it could not be read or
    /// written.
    @discardableResult
    static func setCustomCover(from url: URL, for game: GameInfo) -> Bool {
        guard let image = UIImage(contentsOfFile: url.path),
              let data = pngData(for: image) else { return false }
        return writeCustomCover(data, for: game)
    }

    /// "Default": forget the custom pick. The cover falls back to
    /// the auto-detected icon when one exists, else the title image.
    static func removeCustomCover(for game: GameInfo) {
        try? FileManager.default.removeItem(at: customCoverURL(for: game))
        CoverImage.invalidateCache(for: game.folderName)
        NotificationCenter.default.post(name: didChangeNotification, object: game.folderName)
    }

    private static func writeCustomCover(_ data: Data, for game: GameInfo) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: coversDirectory, withIntermediateDirectories: true)
            try data.write(to: customCoverURL(for: game), options: [.atomic])
        } catch {
            DebugLog.log("cover: couldn't save custom cover for \(game.folderName): \(error.localizedDescription)")
            return false
        }
        CoverImage.invalidateCache(for: game.folderName)
        NotificationCenter.default.post(name: didChangeNotification, object: game.folderName)
        return true
    }

    /// Downsampled PNG bytes for storage: a phone photo can be
    /// several MB, but a cover thumbnail never needs more than
    /// 1024px on its longest side.
    private static func pngData(for image: UIImage) -> Data? {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > 1024 else { return image.pngData() }
        let scale = 1024 / longest
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        let thumb = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return thumb.pngData()
    }

    /// A folder name is a directory name from disk, so it should
    /// already be file-safe — sanitize anyway so a weird name can
    /// never escape the Covers folder.
    private static func safeFileName(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:").union(.controlCharacters)
        let cleaned = name.components(separatedBy: bad).joined(separator: "_")
        return cleaned.isEmpty ? "game" : cleaned
    }

    // MARK: - Auto-detected game icon

    /// The game's own icon, first match in this order:
    /// icon/icon.png, icon.png, www/icon/icon.png, www/icon.png,
    /// then any .png inside an icon folder. Checked against both the
    /// game folder and the run root (index.html's folder), so a
    /// hand-dropped www/ layout works too.
    static func iconURL(for game: GameInfo) -> URL? {
        let fm = FileManager.default
        let bases = [game.folderURL, game.rootURL]
        for base in bases {
            for relative in ["icon/icon.png", "icon.png", "www/icon/icon.png", "www/icon.png"] {
                let url = base.appendingPathComponent(relative)
                if url.isFile { return url }
            }
        }
        for base in bases {
            for iconDir in [base.appendingPathComponent("icon"),
                            base.appendingPathComponent("www/icon")] {
                guard let files = try? fm.contentsOfDirectory(
                    at: iconDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
                ) else { continue }
                let pngs = files
                    .filter { $0.pathExtension.lowercased() == "png" && $0.isFile }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                if let first = pngs.first { return first }
            }
        }
        return nil
    }

    // MARK: - Title image (the old default)

    /// First image in img/titles1, img/titles2, then img/pictures —
    /// the cover the library used before custom covers existed.
    static func titleImageURL(for game: GameInfo) -> URL? {
        let fm = FileManager.default
        let root = game.rootURL
        for dir in ["img/titles1", "img/titles2", "img/pictures"] {
            let folder = root.appendingPathComponent(dir)
            guard let files = try? fm.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ) else { continue }
            let images = files
                .filter { ["png", "jpg", "jpeg"].contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            if let first = images.first { return first }
        }
        return nil
    }
}

private extension URL {
    /// True when this URL is an existing regular file (not a
    /// directory, not missing).
    var isFile: Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return false }
        return !isDir.boolValue
    }
}

// MARK: - In-app game-folder browser (From Game Folder)

/// Browse the game's own folder for an image to use as its cover:
/// folders first, then image files; tap an image to preview it
/// full-screen with its filename and size, then "Set as Cover".
struct GameFolderCoverBrowser: View {
    let game: GameInfo

    @Environment(\.dismiss) private var dismiss

    @State private var path: [URL] = []
    @State private var preview: CoverPreviewItem?
    @State private var errorMessage: String?

    private var currentURL: URL { path.last ?? game.folderURL }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                Section {
                    ForEach(entries, id: \.url) { entry in
                        if entry.isDirectory {
                            NavigationLink(value: entry.url) {
                                Label(entry.url.lastPathComponent, systemImage: "folder")
                            }
                        } else {
                            Button {
                                preview = CoverPreviewItem(url: entry.url)
                            } label: {
                                HStack {
                                    Label(entry.url.lastPathComponent, systemImage: "photo")
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                    Text(GameLibrary.formattedSize(entry.size))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if entries.isEmpty {
                        Text("No folders or images here.")
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("Only image files are shown. Pick one to preview it, then set it as this game's cover.")
                }
            }
            .navigationTitle(currentURL == game.folderURL ? game.folderName : currentURL.lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .navigationDestination(for: URL.self) { folder in
                // The same list, one level deeper — the path drives
                // currentURL, so this is just a title change.
                GameFolderCoverLevel(game: game, folder: folder, path: $path, preview: $preview)
            }
            .sheet(item: $preview) { item in
                CoverPreviewView(item: item) {
                    if GameCover.setCustomCover(from: item.url, for: game) {
                        preview = nil
                        dismiss()
                    } else {
                        errorMessage = "Couldn't use that image as a cover."
                        preview = nil
                    }
                }
            }
        }
    }

    /// Folders first, then images, each alphabetical. Only .png /
    /// .jpg / .jpeg files are shown; everything else is hidden.
    private var entries: [CoverBrowserEntry] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: currentURL, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var out: [CoverBrowserEntry] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]) else { continue }
            if values.isDirectory == true {
                out.append(CoverBrowserEntry(url: url, isDirectory: true, size: 0))
            } else if ["png", "jpg", "jpeg"].contains(url.pathExtension.lowercased()) {
                out.append(CoverBrowserEntry(
                    url: url, isDirectory: false, size: UInt64(values.fileSize ?? 0)
                ))
            }
        }
        return out.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.url.lastPathComponent.localizedCaseInsensitiveCompare($1.url.lastPathComponent) == .orderedAscending
        }
    }
}

/// One deeper level of the folder browser. A separate view because
/// NavigationStack destinations need their own body — it reads the
/// shared path/preview bindings from the parent.
private struct GameFolderCoverLevel: View {
    let game: GameInfo
    let folder: URL
    @Binding var path: [URL]
    @Binding var preview: CoverPreviewItem?

    var body: some View {
        List {
            ForEach(entries, id: \.url) { entry in
                if entry.isDirectory {
                    NavigationLink(value: entry.url) {
                        Label(entry.url.lastPathComponent, systemImage: "folder")
                    }
                } else {
                    Button {
                        preview = CoverPreviewItem(url: entry.url)
                    } label: {
                        HStack {
                            Label(entry.url.lastPathComponent, systemImage: "photo")
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(GameLibrary.formattedSize(entry.size))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            if entries.isEmpty {
                Text("No folders or images here.")
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle(folder.lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var entries: [CoverBrowserEntry] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var out: [CoverBrowserEntry] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]) else { continue }
            if values.isDirectory == true {
                out.append(CoverBrowserEntry(url: url, isDirectory: true, size: 0))
            } else if ["png", "jpg", "jpeg"].contains(url.pathExtension.lowercased()) {
                out.append(CoverBrowserEntry(
                    url: url, isDirectory: false, size: UInt64(values.fileSize ?? 0)
                ))
            }
        }
        return out.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.url.lastPathComponent.localizedCaseInsensitiveCompare($1.url.lastPathComponent) == .orderedAscending
        }
    }
}

private struct CoverBrowserEntry {
    let url: URL
    let isDirectory: Bool
    let size: UInt64
}

private struct CoverPreviewItem: Identifiable {
    let url: URL
    var id: URL { url }
}

/// Full-screen preview of one candidate cover: the image, its
/// filename and size, and a "Set as Cover" button.
private struct CoverPreviewView: View {
    let item: CoverPreviewItem
    let onSetAsCover: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                ZStack {
                    Color(red: 0.11, green: 0.11, blue: 0.118)
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                    } else {
                        ProgressView()
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
                VStack(spacing: 4) {
                    Text(item.url.lastPathComponent)
                        .font(.headline)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    if let size = fileSize {
                        Text(size)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Button {
                    onSetAsCover()
                } label: {
                    Label("Set as Cover", systemImage: "photo.badge.checkmark")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color(red: 0.227, green: 0.227, blue: 0.235), in: RoundedRectangle(cornerRadius: 12))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                Spacer()
            }
            .padding()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear {
                DispatchQueue.global(qos: .userInitiated).async {
                    let loaded = UIImage(contentsOfFile: item.url.path)
                    DispatchQueue.main.async { image = loaded }
                }
            }
        }
    }

    private var fileSize: String? {
        guard let values = try? item.url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize else { return nil }
        return GameLibrary.formattedSize(UInt64(size))
    }
}

// MARK: - System photo picker (From Gallery)

/// One image from the photo library. PHPicker needs no photo-library
/// permission — the user picks exactly one image, and only that
/// image is handed to the app.
struct PhotoCoverPicker: UIViewControllerRepresentable {
    var onPick: (UIImage) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onPick: (UIImage) -> Void

        init(onPick: @escaping (UIImage) -> Void) {
            self.onPick = onPick
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard let provider = results.first?.itemProvider,
                  provider.canLoadObject(ofClass: UIImage.self) else { return }
            provider.loadObject(ofClass: UIImage.self) { [onPick] image, _ in
                guard let image = image as? UIImage else { return }
                Task { @MainActor in onPick(image) }
            }
        }
    }
}
