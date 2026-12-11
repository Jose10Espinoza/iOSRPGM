import CryptoKit
import Foundation
import PhotosUI
import SwiftUI
import UIKit

/// Per-game cover images: automatic icon detection, manual picks,
/// and the title-image fallback.
///
/// Resolution order (first match wins, build 82):
/// 1. Custom cover — a copy the user picked (Files / Gallery / Game
///    Folder), stored in Documents/Covers/<folder>.png. Survives
///    re-imports; deleted with the game.
/// 2. Title screen — the game's actual title art: data/System.json
///    title1Name (then title2Name) in img/titles1 / img/titles2.
///    This is the "right picture" the reference app shows; the old
///    first-alphabetically fallback picked whatever sorted first
///    (a menu button image, not the title screen).
/// 3. Auto-detected game icon — the game's own icon/icon.png (or
///    icon.png / www variants / any .png in an icon folder), but
///    ONLY when it is not the stock RPG Maker default icon (see
///    stockDefaultIconSHA256). A game shipping the stock icon
///    falls through to the title image instead of showing the
///    generic icon.
/// 4. Title image — first image in img/titles1, img/titles2, then
///    img/pictures (as before).
/// 5. None — the initials placeholder.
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
        case titleScreen
        case icon
        case title
        case none

        var label: String {
            switch self {
            case .custom: return "Custom"
            case .titleScreen: return "Title"
            case .icon: return "Icon"
            case .title: return "Default"
            case .none: return "None"
            }
        }

        var detail: String {
            switch self {
            case .custom:
                return "Picked by you — overrides the game's own icon."
            case .titleScreen:
                return "Using the game's title screen from System.json."
            case .icon:
                return "Auto-detected from the game's icon file."
            case .title:
                return "Using the game's title image."
            case .none:
                return "No cover image found — showing initials."
            }
        }
    }

    /// The stock RPG Maker default icon: the white sword on a blue
    /// rounded square that ships with every fresh MV/MZ project
    /// (128×128, 4,931 bytes). Verified 2026-12-09: byte-identical
    /// in two unrelated games on the VM, so it is the stock file,
    /// not a game's own art. A game whose icon/icon.png matches
    /// this hash has no custom icon — the title art is the cover
    /// instead of the generic icon.
    static let stockDefaultIconSHA256 = "ac4d25acfcba2b56e9ad8512f601ba46069ef47dc96fcfa9a782a5bf7de4dd10"

    static func source(for game: GameInfo) -> Source {
        if hasCustomCover(for: game) { return .custom }
        if titleScreenURL(for: game) != nil { return .titleScreen }
        if iconURL(for: game) != nil { return .icon }
        if titleImageURL(for: game) != nil { return .title }
        return .none
    }

    /// The image the library should show for this game, or nil for
    /// the initials placeholder. The chosen source is logged (once
    /// per resolve — the caller caches the thumbnail) so a wrong
    /// cover is diagnosable from the debug log in Files.
    static func resolvedCoverURL(for game: GameInfo) -> URL? {
        if customCoverURL(for: game).isFile {
            return customCoverURL(for: game)
        }
        if let title = titleScreenURL(for: game) {
            DebugLog.log("cover: \(game.folderName) title screen \(title.lastPathComponent)")
            return title
        }
        if let icon = iconURL(for: game) {
            DebugLog.log("cover: \(game.folderName) icon \(icon.lastPathComponent)")
            return icon
        }
        if let title = titleImageURL(for: game) {
            DebugLog.log("cover: \(game.folderName) title image \(title.lastPathComponent)")
            return title
        }
        DebugLog.log("cover: \(game.folderName) no cover — initials")
        return nil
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
    /// the title screen, then the game's own icon (when it is not
    /// the stock default), then the first title image.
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

    // MARK: - Title screen (the game's real title art)

    /// The game's actual title screen, from its own
    /// data/System.json (title1Name, then title2Name) —
    /// img/titles1/<title1Name>, then img/titles2/<title2Name>.
    /// An empty name means the game shows no title picture (a
    /// plain colour), which is fine — nil, not an error. The
    /// root is where index.html lives, so a www/ layout works
    /// too. The file may still be encrypted (.png_ / .rpgmvp —
    /// a hand-dropped game was never imported, so its files were
    /// never decrypted in place); the cover loader decrypts
    /// through AssetDecrypter, so an encrypted title screen
    /// still works as a cover.
    static func titleScreenURL(for game: GameInfo) -> URL? {
        let systemURL = game.rootURL.appendingPathComponent("data/System.json")
        guard let data = try? Data(contentsOf: systemURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        for (dir, key) in [("img/titles1", "title1Name"), ("img/titles2", "title2Name")] {
            guard let name = json[key] as? String, !name.isEmpty else { continue }
            for ext in ["png", "jpg", "jpeg", "png_", "rpgmvp"] {
                let url = game.rootURL
                    .appendingPathComponent(dir)
                    .appendingPathComponent(name)
                    .appendingPathExtension(ext)
                if url.isFile { return url }
            }
        }
        return nil
    }

    // MARK: - Auto-detected game icon

    /// True when the file at this URL is the stock RPG Maker
    /// default icon (SHA-256 of its bytes matches the known stock
    /// file). A missing or unreadable file is not the stock icon.
    /// The hash is computed on the file's bytes, so a re-encoded
    /// copy of the stock image would not match — but the title
    /// screen outranks the icon anyway, so a stock icon that
    /// slips through still loses to the game's title art.
    private static func isStockDefaultIcon(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined() == stockDefaultIconSHA256
    }

    /// The game's own icon, first NON-STOCK match in this order:
    /// icon/icon.png, icon.png, www/icon/icon.png, www/icon.png,
    /// then any .png inside an icon folder. A candidate whose
    /// bytes are the stock default icon is skipped, and the
    /// search keeps going — a game shipping only the stock icon
    /// has no icon here at all, so the cover falls through to
    /// the title image. Checked against both the game folder and
    /// the run root (index.html's folder), so a hand-dropped www/
    /// layout works too.
    static func iconURL(for game: GameInfo) -> URL? {
        let fm = FileManager.default
        let bases = [game.folderURL, game.rootURL]
        for base in bases {
            for relative in ["icon/icon.png", "icon.png", "www/icon/icon.png", "www/icon.png"] {
                let url = base.appendingPathComponent(relative)
                if url.isFile, !isStockDefaultIcon(url) { return url }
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
                if let first = pngs.first(where: { !isStockDefaultIcon($0) }) { return first }
            }
        }
        return nil
    }

    // MARK: - Title image (the old default)

    /// First image in img/titles1, img/titles2, then img/pictures —
    /// the cover the library used before custom covers existed.
    /// Still-encrypted files (.png_ / .rpgmvp, a hand-dropped game)
    /// count too — the cover loader decrypts through
    /// AssetDecrypter.
    static func titleImageURL(for game: GameInfo) -> URL? {
        let fm = FileManager.default
        let root = game.rootURL
        for dir in ["img/titles1", "img/titles2", "img/pictures"] {
            let folder = root.appendingPathComponent(dir)
            guard let files = try? fm.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ) else { continue }
            let images = files
                .filter { ["png", "jpg", "jpeg", "png_", "rpgmvp"].contains($0.pathExtension.lowercased()) }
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
