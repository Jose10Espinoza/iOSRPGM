import SwiftUI
import AVKit
import AVFoundation
import UIKit

/// The Gallery / Media Browser (build 77): the game's own media,
/// grouped into tabs — Videos, Pictures, Portraits, Battlers,
/// Backgrounds, Animations (action-sequence frames), Music, Sound
/// FX — each with a real count from the game folder. Images load
/// lazily, with decryption for hand-dropped (never imported) games;
/// audio and video prefer the converted .m4a/.mp4 sibling the
/// importer writes, and a track with no converted file is listed
/// but not playable (the game itself plays it through the WASM
/// Vorbis decoder in the web view).
enum MediaCategory: String, CaseIterable, Identifiable {
    case videos, pictures, portraits, battlers, backgrounds, animations, music, soundFX

    var id: String { rawValue }

    var name: String {
        switch self {
        case .videos: return "Videos"
        case .pictures: return "Pictures"
        case .portraits: return "Portraits"
        case .battlers: return "Battlers"
        case .backgrounds: return "Backgrounds"
        case .animations: return "Animations"
        case .music: return "Music"
        case .soundFX: return "Sound FX"
        }
    }

    var systemImage: String {
        switch self {
        case .videos: return "film"
        case .pictures: return "photo"
        case .portraits: return "person.crop.square"
        case .battlers: return "figure.stand"
        case .backgrounds: return "photo.on.rectangle"
        case .animations: return "film.stack"
        case .music: return "music.note"
        case .soundFX: return "waveform"
        }
    }
}

/// One media file in the browser. `url` is the file on disk (it
/// may be an encrypted .rpgmvp/.rpgmvo/.rpgmvm); `playURL` is the
/// file to actually play — the converted .m4a/.mp4 sibling when
/// one exists, else `url` itself when it is natively playable.
/// `playable` is false when there is nothing native to play (an
/// .ogg with no .m4a sibling, a .webm with no .mp4 sibling).
struct MediaItem: Identifiable, Hashable {
    let url: URL
    let playURL: URL?
    let name: String

    var id: URL { url }
    var playable: Bool { playURL != nil }
}

/// One action sequence: the frames of img/Special__actionSeq/
/// sharing a name prefix ("Name (01).png", "Name (02).png", …).
/// The files sit flat in the folder — there are no per-sequence
/// subfolders — so the grouping is by filename prefix.
struct MediaSequence: Identifiable, Hashable {
    let name: String
    let frames: [URL]

    var id: String { name }
    var frameCount: Int { frames.count }
}

/// Which game the Media Browser opens for, and which tab it
/// starts on. Passed as the sheet item from the library.
struct MediaBrowserTarget: Identifiable {
    let game: GameInfo
    let initialTab: MediaCategory

    var id: String { game.folderName }
}

/// The scanned media of one game, grouped by tab. Built off the
/// main thread — a game can hold ~56,000 action-sequence frames.
struct MediaScan {
    var videos: [MediaItem] = []
    var pictures: [MediaItem] = []
    var portraits: [MediaItem] = []
    var battlers: [MediaItem] = []
    var backgrounds: [MediaItem] = []
    var animations: [MediaSequence] = []
    var music: [MediaItem] = []
    var soundFX: [MediaItem] = []

    func items(for category: MediaCategory) -> [MediaItem] {
        switch category {
        case .videos: return videos
        case .pictures: return pictures
        case .portraits: return portraits
        case .battlers: return battlers
        case .backgrounds: return backgrounds
        case .music: return music
        case .soundFX: return soundFX
        case .animations: return []
        }
    }

    func count(for category: MediaCategory) -> Int {
        category == .animations ? animations.count : items(for: category).count
    }

    static func scan(game: GameInfo) -> MediaScan {
        let root = game.rootURL
        let img = root.appendingPathComponent("img")
        var scan = MediaScan()
        scan.videos = dedupedMediaItems(
            files(in: [root.appendingPathComponent("movies")],
                  extensions: ["webm", "mp4", "mov", "m4v", "rpgmvm"]),
            playableExtensions: ["mp4", "mov", "m4v"])
        scan.pictures = imageItems(in: [img.appendingPathComponent("pictures")])
        scan.portraits = imageItems(in: [img.appendingPathComponent("faces")])
        scan.battlers = imageItems(in: [
            img.appendingPathComponent("sv_actors"),
            img.appendingPathComponent("sv_enemies"),
            img.appendingPathComponent("enemies"),
        ])
        scan.backgrounds = imageItems(in: [
            img.appendingPathComponent("parallaxes"),
            img.appendingPathComponent("battlebacks1"),
            img.appendingPathComponent("battlebacks2"),
            img.appendingPathComponent("titles1"),
            img.appendingPathComponent("titles2"),
        ])
        scan.animations = sequences(in: img.appendingPathComponent("Special__actionSeq"))
        scan.music = dedupedMediaItems(
            files(in: [root.appendingPathComponent("audio/bgm")],
                  extensions: ["ogg", "m4a", "mp3", "wav", "rpgmvo", "ogg_"]),
            playableExtensions: ["m4a", "mp3", "wav"])
        scan.soundFX = dedupedMediaItems(
            files(in: [root.appendingPathComponent("audio/se")],
                  extensions: ["ogg", "m4a", "mp3", "wav", "rpgmvo", "ogg_"]),
            playableExtensions: ["m4a", "mp3", "wav"])
        return scan
    }

    /// Files (non-recursive) in the given directories with one of
    /// the extensions, sorted by name. A missing folder just
    /// yields no files — never an error.
    private static func files(in directories: [URL], extensions: Set<String>) -> [URL] {
        let fm = FileManager.default
        var found: [URL] = []
        for dir in directories {
            guard let urls = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]) else { continue }
            for url in urls {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { continue }
                if extensions.contains(url.pathExtension.lowercased()) { found.append(url) }
            }
        }
        return found.sorted {
            $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "rpgmvp", "png_"]

    private static func imageItems(in directories: [URL]) -> [MediaItem] {
        files(in: directories, extensions: imageExtensions).map {
            MediaItem(url: $0, playURL: $0, name: $0.deletingPathExtension().lastPathComponent)
        }
    }

    /// Group files by base name; prefer a natively playable file
    /// (.m4a/.mp4/.mp3/.wav) as the play URL. A file with no
    /// playable sibling is listed with playURL nil — shown with a
    /// "needs conversion" note, never as a broken play button.
    /// The import converter writes the .m4a/.mp4 sibling next to
    /// the original, so a normally imported game plays everything.
    private static func dedupedMediaItems(_ urls: [URL], playableExtensions: Set<String>) -> [MediaItem] {
        var byBase: [String: [URL]] = [:]
        for url in urls {
            byBase[url.deletingPathExtension().lastPathComponent, default: []].append(url)
        }
        var items: [MediaItem] = []
        for (base, group) in byBase {
            let playable = group.first { playableExtensions.contains($0.pathExtension.lowercased()) }
            let display = playable ?? group.sorted { $0.lastPathComponent < $1.lastPathComponent }.first!
            items.append(MediaItem(url: display, playURL: playable, name: base))
        }
        return items.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    /// Group the flat action-sequence frames into sequences by
    /// filename prefix: "Name (01).png", "Name (02).png", … form
    /// one sequence named "Name", frames in numeric order. A file
    /// with no " (NN)" suffix is its own one-frame sequence.
    private static func sequences(in directory: URL) -> [MediaSequence] {
        let urls = files(in: [directory], extensions: imageExtensions)
        let regex = try? NSRegularExpression(pattern: #"^(.*) \((\d+)\)$"#)
        var groups: [String: [(number: Int, url: URL)]] = [:]
        for url in urls {
            let base = url.deletingPathExtension().lastPathComponent
            var name = base
            var number = 0
            if let regex,
               let match = regex.firstMatch(in: base, range: NSRange(base.startIndex..., in: base)),
               let nameRange = Range(match.range(at: 1), in: base),
               let numRange = Range(match.range(at: 2), in: base),
               let n = Int(base[numRange]) {
                name = String(base[nameRange])
                number = n
            }
            groups[name, default: []].append((number, url))
        }
        return groups.map { name, frames in
            MediaSequence(name: name, frames: frames.sorted { $0.number < $1.number }.map { $0.url })
        }.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }
}

// MARK: - Media Browser

struct MediaBrowserView: View {
    let game: GameInfo
    let initialTab: MediaCategory

    @Environment(\.dismiss) private var dismiss
    @State private var scan: MediaScan?
    @State private var selectedTab: MediaCategory
    @State private var searchText = ""
    @State private var isSelecting = false
    @State private var selection = Set<MediaItem>()
    @State private var videoItem: MediaItem?
    @State private var playingSequence: MediaSequence?
    /// Build 83: the full-screen image viewer — a snapshot of the
    /// current tab's filtered items plus the index being viewed.
    /// The snapshot is taken when the viewer opens, so a search
    /// change behind it cannot shift the list under the viewer.
    @State private var viewerItems: [MediaItem] = []
    @State private var viewerIndex: Int?
    @State private var shareURLs: [URL]?
    @StateObject private var audio = MediaAudioPlayer()

    /// Build 74: the main accent is dark grey (#3A3A3C).
    private var accentGrey: Color { Color(red: 0.227, green: 0.227, blue: 0.235) }

    init(game: GameInfo, initialTab: MediaCategory = .videos) {
        self.game = game
        self.initialTab = initialTab
        _selectedTab = State(initialValue: initialTab)
    }

    private var filteredItems: [MediaItem] {
        guard let scan else { return [] }
        let items = scan.items(for: selectedTab)
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return items }
        let needle = query.lowercased()
        return items.filter { $0.name.lowercased().contains(needle) }
    }

    private var filteredSequences: [MediaSequence] {
        guard let scan else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return scan.animations }
        let needle = query.lowercased()
        return scan.animations.filter { $0.name.lowercased().contains(needle) }
    }

    private var isImageTab: Bool {
        switch selectedTab {
        case .pictures, .portraits, .battlers, .backgrounds: return true
        default: return false
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchField
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                categoryGrid
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                Divider()
                if scan == nil {
                    Spacer()
                    ProgressView("Scanning media…")
                        .foregroundStyle(.secondary)
                    Spacer()
                } else if selectedTab == .animations {
                    sequenceList
                } else if isImageTab {
                    imageGrid
                } else {
                    mediaList
                }
            }
            .navigationTitle("Media Browser")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    if isSelecting {
                        if selection.isEmpty {
                            Button("Cancel") { isSelecting = false }
                        } else {
                            Button("Share") { shareURLs = shareableURLs(for: Array(selection)) }
                        }
                    } else {
                        Button("Select") { isSelecting = true }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let name = audio.playingName {
                    nowPlayingBar(name: name)
                }
            }
            .fullScreenCover(item: $videoItem) { item in
                VideoPlayerSheet(url: item.playURL ?? item.url, title: item.name)
            }
            // Build 83: tap an image to view it full-screen.
            .fullScreenCover(isPresented: Binding(
                get: { viewerIndex != nil },
                set: { if !$0 { viewerIndex = nil } }
            )) {
                if let viewerIndex {
                    ImageViewerView(items: viewerItems, startIndex: viewerIndex, gameRoot: game.rootURL)
                }
            }
            .sheet(item: $playingSequence) { sequence in
                SequencePlayerView(sequence: sequence, gameRoot: game.rootURL)
            }
            .sheet(isPresented: Binding(
                get: { shareURLs != nil },
                set: { if !$0 { shareURLs = nil } }
            )) {
                if let shareURLs {
                    ShareSheet(urls: shareURLs)
                }
            }
            .onDisappear { audio.stop() }
            .task {
                let result = await Task.detached(priority: .userInitiated) {
                    MediaScan.scan(game: game)
                }.value
                guard !Task.isCancelled else { return }
                scan = result
            }
        }
    }

    // MARK: - Search + categories

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search \(selectedTab.name.lowercased())", text: $searchText)
                .autocorrectionDisabled(true)
                .textInputAutocapitalization(.never)
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }

    /// The compact 4-by-2 category grid from the mockup: equal
    /// tiles, icon on top, name centered underneath, count below.
    private var categoryGrid: some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4),
            spacing: 8
        ) {
            ForEach(MediaCategory.allCases) { category in
                let count = scan?.count(for: category) ?? 0
                let selected = category == selectedTab
                Button {
                    selectedTab = category
                    selection.removeAll()
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: category.systemImage)
                            .font(.system(size: 17))
                        Text(category.name)
                            .font(.system(size: 10))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Text("\(count)")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 54)
                    .background(
                        selected ? accentGrey.opacity(0.25) : Color(.quaternarySystemFill),
                        in: RoundedRectangle(cornerRadius: 8)
                    )
                    .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Content

    /// Build 82: every tile is the SAME fixed size — the tile
    /// side is computed once from the available width (3 columns,
    /// 8px spacing, 16px side padding), and each image is
    /// aspect-filled and clipped to exactly that square, so a
    /// wide banner, a tall portrait, and a square image can never
    /// stagger the rows or spill over a neighbour (Jose's
    /// Backgrounds screenshot). Tiles are sorted by name
    /// (alphabetical, case-insensitive) — MediaScan.files already
    /// sorts that way; the grid only fixes the sizing.
    private var imageGrid: some View {
        GeometryReader { geo in
            let tile = max(80, (geo.size.width - 32 - 16) / 3)
            ScrollView {
                if filteredItems.isEmpty {
                    emptyState("No \(selectedTab.name.lowercased()) in this game")
                } else {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.fixed(tile), spacing: 8), count: 3),
                        spacing: 8
                    ) {
                        ForEach(filteredItems) { item in
                            imageCell(item, size: tile)
                        }
                    }
                    .padding(16)
                }
            }
        }
    }

    private func imageCell(_ item: MediaItem, size: CGFloat) -> some View {
        ZStack(alignment: .topTrailing) {
            MediaThumb(url: item.url, gameRoot: game.rootURL)
                .frame(width: size, height: size)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 8))
            if isSelecting {
                Image(systemName: selection.contains(item) ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selection.contains(item) ? accentGrey : .white)
                    .background(.ultraThinMaterial, in: Circle())
                    .padding(6)
            }
        }
        .frame(width: size, height: size)
        .onTapGesture {
            if isSelecting {
                if selection.contains(item) { selection.remove(item) } else { selection.insert(item) }
            } else {
                // Build 83: tapping an image (outside Select mode)
                // opens it full-screen. Select mode still toggles
                // selection, as before.
                viewerItems = filteredItems
                viewerIndex = filteredItems.firstIndex(of: item)
            }
        }
    }

    private var mediaList: some View {
        List {
            if filteredItems.isEmpty {
                emptyState("No \(selectedTab.name.lowercased()) in this game")
                    .listRowBackground(Color.clear)
            } else {
                ForEach(filteredItems) { item in
                    mediaRow(item)
                }
            }
        }
        .listStyle(.plain)
    }

    private func mediaRow(_ item: MediaItem) -> some View {
        HStack(spacing: 12) {
            if isSelecting {
                Image(systemName: selection.contains(item) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selection.contains(item) ? accentGrey : .secondary)
            }
            Image(systemName: selectedTab.systemImage)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .lineLimit(1)
                if !item.playable {
                    Text("Needs conversion — play it in the game")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if item.playable {
                // Plain icon, not a Button: the row's own tap
                // handler does the toggling, and a Button here
                // would fire on top of it (toggling twice).
                Image(systemName: selectedTab == .videos
                      ? "play.circle.fill"
                      : (audio.playingName == item.name && audio.isPlaying
                         ? "pause.circle.fill" : "play.circle.fill"))
                    .font(.title3)
                    .foregroundStyle(accentGrey)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if isSelecting {
                if selection.contains(item) { selection.remove(item) } else { selection.insert(item) }
            } else if selectedTab == .videos, item.playable {
                videoItem = item
            } else if item.playable {
                audio.toggle(url: item.playURL!, name: item.name)
            }
        }
    }

    private var sequenceList: some View {
        List {
            if filteredSequences.isEmpty {
                emptyState("No animations in this game")
                    .listRowBackground(Color.clear)
            } else {
                ForEach(filteredSequences) { sequence in
                    Button {
                        playingSequence = sequence
                    } label: {
                        HStack(spacing: 12) {
                            MediaThumb(url: sequence.frames[0], gameRoot: game.rootURL)
                                .frame(width: 72, height: 54)
                                .clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(sequence.name)
                                    .lineLimit(2)
                                Text("\(sequence.frameCount) frames · 12 fps")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "play.circle.fill")
                                .font(.title3)
                                .foregroundStyle(accentGrey)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .listStyle(.plain)
    }

    private func emptyState(_ text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: selectedTab.systemImage)
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(text)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    // MARK: - Now playing + share

    private func nowPlayingBar(name: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "music.note")
                .foregroundStyle(.secondary)
            Text(name)
                .lineLimit(1)
            Spacer()
            Button {
                audio.isPlaying ? audio.pause() : audio.resume()
            } label: {
                Image(systemName: audio.isPlaying ? "pause.fill" : "play.fill")
            }
            Button {
                audio.stop()
            } label: {
                Image(systemName: "xmark")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    /// File URLs to hand to the share sheet. An encrypted file is
    /// shared as a decrypted temp copy (a raw .rpgmvp is useless
    /// to the recipient); everything else is shared as-is.
    private func shareableURLs(for items: [MediaItem]) -> [URL] {
        items.compactMap { item in
            let source = item.playURL ?? item.url
            return AssetDecrypter.shareableURL(for: source, gameRoot: game.rootURL)
        }
    }
}

// MARK: - Thumbnail

/// One media image, loaded off the main thread and cached, with
/// decryption for hand-dropped games. A file that can't be read
/// or decoded stays a plain placeholder — never a crash, never
/// a broken-image icon in the grid.
struct MediaThumb: View {
    let url: URL
    let gameRoot: URL

    @State private var image: UIImage?

    private static var cache = NSCache<NSString, UIImage>()

    var body: some View {
        ZStack {
            Color(.quaternarySystemFill)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            }
        }
        .onAppear { load() }
    }

    private func load() {
        let key = url.path as NSString
        if let cached = Self.cache.object(forKey: key) {
            image = cached
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            guard let data = AssetDecrypter.decryptedData(for: url, gameRoot: gameRoot),
                  let loaded = UIImage(data: data) else { return }
            let thumb = downsampled(loaded, maxDimension: 400)
            Self.cache.setObject(thumb, forKey: key)
            DispatchQueue.main.async { image = thumb }
        }
    }

    private func downsampled(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension else { return image }
        let scale = maxDimension / longest
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

// MARK: - Audio player

/// One track at a time, via AVAudioPlayer (native .m4a/.mp3/.wav
/// only — .ogg has no native decoder, which is why the browser
/// only offers a play button when a converted sibling exists).
final class MediaAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playingName: String?
    @Published private(set) var isPlaying = false

    private var player: AVAudioPlayer?

    func toggle(url: URL, name: String) {
        if playingName == name {
            isPlaying ? pause() : resume()
            return
        }
        play(url: url, name: name)
    }

    private func play(url: URL, name: String) {
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.prepareToPlay()
            p.play()
            player = p
            playingName = name
            isPlaying = true
        } catch {
            playingName = nil
            isPlaying = false
        }
    }

    func pause() {
        player?.pause()
        isPlaying = false
    }

    func resume() {
        player?.play()
        isPlaying = true
    }

    func stop() {
        player?.stop()
        player = nil
        playingName = nil
        isPlaying = false
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        playingName = nil
        isPlaying = false
    }
}

// MARK: - Video player

/// A video on its own full screen: AVKit's VideoPlayer carries
/// play/pause, seek, and fullscreen, so nothing custom is needed.
private struct VideoPlayerSheet: View {
    let url: URL
    let title: String

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let player {
                    VideoPlayer(player: player)
                        .ignoresSafeArea()
                        .onAppear { player.play() }
                        .onDisappear { player.pause() }
                } else {
                    ProgressView()
                        .tint(.white)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                player = AVPlayer(url: url)
            }
        }
    }
}

// MARK: - Sequence player

/// Plays one action sequence: its frames in order at 12 fps, with
/// play/pause and a frame counter. Frames load on demand (one at a
/// time, downsampled by MediaThumb's cache where the card already
/// loaded the first frame) — the whole sequence is never held in
/// memory at once.
private struct SequencePlayerView: View {
    let sequence: MediaSequence
    let gameRoot: URL

    @Environment(\.dismiss) private var dismiss
    @State private var index = 0
    @State private var playing = true
    @State private var image: UIImage?

    private let timer = Timer.publish(every: 1.0 / 12.0, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                ZStack {
                    Color(.quaternarySystemFill)
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                    }
                }
                .aspectRatio(4 / 3, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                Text(sequence.name)
                    .font(.headline)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text("Frame \(index + 1) of \(sequence.frameCount) · 12 fps")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 24) {
                    Button {
                        index = 0
                        load()
                    } label: {
                        Image(systemName: "gobackward")
                            .font(.title3)
                    }
                    Button {
                        playing.toggle()
                    } label: {
                        Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill")
                            .font(.largeTitle)
                    }
                }
                Spacer()
            }
            .padding(16)
            .navigationTitle("Animation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onReceive(timer) { _ in
                guard playing, sequence.frameCount > 1 else { return }
                index = (index + 1) % sequence.frameCount
                load()
            }
            .onAppear { load() }
        }
    }

    private func load() {
        let url = sequence.frames[index]
        DispatchQueue.global(qos: .userInitiated).async {
            guard let data = AssetDecrypter.decryptedData(for: url, gameRoot: gameRoot),
                  let loaded = UIImage(data: data) else { return }
            DispatchQueue.main.async { image = loaded }
        }
    }
}

// MARK: - Image viewer

/// One image full-screen (build 83): the image aspect-fit on a
/// black background, pinch-to-zoom (double-tap toggles), the
/// filename up top, swipe left/right or the chevrons to move
/// through the tab's items, Done to close, Share to hand the
/// image to the share sheet. Images load on demand, one at a
/// time, decrypted the same way the grid thumbnails are — a
/// still-encrypted file decodes with the key from System.json.
private struct ImageViewerView: View {
    let items: [MediaItem]
    let startIndex: Int
    let gameRoot: URL

    @Environment(\.dismiss) private var dismiss
    @State private var index: Int
    @State private var image: UIImage?
    @State private var loadFailed = false
    /// Build 86: true while the current image is loading. The
    /// previous image stays visible under a spinner overlay until
    /// the new one is ready — a swipe must never blank the screen.
    @State private var isLoading = false
    /// Build 86: bumped on every load(). A completion only applies
    /// when its generation is still current, so a slow load from
    /// an image the user already swiped past can never overwrite
    /// the image on screen or fail the wrong image.
    @State private var loadGeneration = 0
    @State private var zoomScale: CGFloat = 1
    @State private var shareURLs: [URL]?

    init(items: [MediaItem], startIndex: Int, gameRoot: URL) {
        self.items = items
        self.startIndex = startIndex
        self.gameRoot = gameRoot
        _index = State(initialValue: startIndex)
    }

    private var item: MediaItem { items[index] }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let image {
                    // Build 88: the container size is a real input
                    // to the representable (see ZoomableImageView),
                    // so the first layout pass already knows the
                    // full size instead of reading a scroll view
                    // whose bounds are still .zero.
                    GeometryReader { geo in
                        ZoomableImageView(image: image, size: geo.size, zoomScale: $zoomScale)
                    }
                    .ignoresSafeArea()
                    // Build 86: while the next image loads, the
                    // previous one stays visible under a spinner —
                    // never a black frame mid-swipe.
                    if isLoading {
                        ProgressView()
                            .tint(.white)
                            .padding(10)
                            .background(.black.opacity(0.45), in: Circle())
                    }
                } else if loadFailed {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.largeTitle)
                        Text("Couldn't load this image")
                            .font(.headline)
                        // Build 86: retry in place — the user no
                        // longer has to close and reopen the viewer
                        // to get past a failed image.
                        Button("Try again") { load() }
                            .buttonStyle(.bordered)
                            .tint(.white)
                    }
                    .foregroundStyle(.white)
                } else {
                    ProgressView()
                        .tint(.white)
                }
                // Bottom bar: previous / position / next.
                VStack {
                    Spacer()
                    HStack(spacing: 32) {
                        Button { step(-1) } label: {
                            Image(systemName: "chevron.left.circle.fill")
                                .font(.largeTitle)
                        }
                        .disabled(index == 0)
                        Text("\(index + 1) of \(items.count)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .monospacedDigit()
                        Button { step(1) } label: {
                            Image(systemName: "chevron.right.circle.fill")
                                .font(.largeTitle)
                        }
                        .disabled(index == items.count - 1)
                    }
                    .foregroundStyle(.white)
                    .padding(.bottom, 12)
                }
            }
            .navigationTitle(item.url.lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        shareURLs = [AssetDecrypter.shareableURL(for: item.playURL ?? item.url, gameRoot: gameRoot)].compactMap { $0 }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("Share")
                }
            }
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarBackground(Color.black, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            // Swipe to the next/previous image — only when zoomed
            // right out, so a drag while zoomed in pans the image
            // instead of changing it.
            .gesture(
                DragGesture(minimumDistance: 20)
                    .onEnded { value in
                        guard zoomScale <= 1.01,
                              abs(value.translation.width) > 60,
                              abs(value.translation.height) < 40 else { return }
                        step(value.translation.width < 0 ? 1 : -1)
                    }
            )
            .onAppear { load() }
            .onChange(of: index) { _, _ in
                zoomScale = 1
                load()
            }
            .sheet(isPresented: Binding(
                get: { shareURLs != nil },
                set: { if !$0 { shareURLs = nil } }
            )) {
                if let shareURLs {
                    ShareSheet(urls: shareURLs)
                }
            }
        }
    }

    private func step(_ direction: Int) {
        let next = index + direction
        guard next >= 0, next < items.count else { return }
        index = next
    }

    /// Load the current image at full resolution (bounded to
    /// 2048px on the long side), decrypted when needed.
    /// Build 86: the previous image stays on screen while the new
    /// one loads (no `image = nil` up front), and every completion
    /// is tagged with the load's generation — a stale load from an
    /// image the user already swiped past is ignored entirely, so
    /// it can neither overwrite the image on screen nor fail the
    /// wrong image.
    private func load() {
        loadGeneration += 1
        let generation = loadGeneration
        let index = self.index
        let url = item.url
        isLoading = true
        loadFailed = false
        DispatchQueue.global(qos: .userInitiated).async {
            guard let data = AssetDecrypter.decryptedData(for: url, gameRoot: gameRoot),
                  let loaded = UIImage(data: data) else {
                DispatchQueue.main.async {
                    guard generation == self.loadGeneration, index == self.index else { return }
                    self.isLoading = false
                    self.loadFailed = true
                    self.image = nil
                }
                return
            }
            let full = downsampled(loaded, maxDimension: 2048)
            DispatchQueue.main.async {
                guard generation == self.loadGeneration, index == self.index else { return }
                self.image = full
                self.isLoading = false
            }
        }
    }

    private func downsampled(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension else { return image }
        let scale = maxDimension / longest
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

/// Pinch-to-zoom image in a UIScrollView (build 83). The scroll
/// view is the reliable way to get pinch zoom + pan: SwiftUI's
/// MagnificationGesture fights the viewer's swipe gesture.
/// The coordinator only re-lays-out when the IMAGE changes —
/// resetting the zoom on every zoom-scale change would snap the
/// image back to 1x mid-pinch.
private struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage?
    /// Build 88: the container size, from the GeometryReader
    /// wrapping this view. It is a real input, so a size change
    /// forces updateUIView to run — unlike scroll.bounds, which
    /// is still .zero on the first updateUIView after the view is
    /// created (the scroll view has not been laid out yet).
    let size: CGSize
    @Binding var zoomScale: CGFloat

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.delegate = context.coordinator
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 4
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.backgroundColor = .black
        scroll.bouncesZoom = true
        let imageView = UIImageView()
        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        scroll.addSubview(imageView)
        context.coordinator.imageView = imageView
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)
        return scroll
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {
        // Only re-layout when the image itself changed or the
        // view rotated (size changed); a zoom change flows back
        // through the binding and must NOT reset the scroll view.
        // Build 88: lay out from the GeometryReader size, not
        // scroll.bounds. On the first updateUIView after the view
        // is created the scroll view has not been laid out yet,
        // so its bounds are still .zero even though the SwiftUI
        // size is already the full screen — and the size is a
        // real input, so a size change forces updateUIView to
        // run, which a bounds change alone does not guarantee.
        // Fall back to the bounds only if the passed size is
        // somehow zero.
        let layoutSize = size.width > 0 && size.height > 0 ? size : scroll.bounds.size
        let imageChanged = context.coordinator.currentImage !== image
        let boundsChanged = context.coordinator.layoutSize != layoutSize
        guard imageChanged || boundsChanged else { return }
        guard let image else {
            context.coordinator.imageView?.image = nil
            context.coordinator.imageView?.frame = .zero
            scroll.contentSize = .zero
            context.coordinator.currentImage = nil
            context.coordinator.layoutSize = layoutSize
            context.coordinator.layoutRetryAttempts = 0
            return
        }
        // Build 88: if there is still no real size, do NOT
        // record anything — and do NOT just wait for another
        // updateUIView, because SwiftUI gives no guarantee one
        // will come once the bounds settle. That is what left
        // the first image black on build 86: the zero-bounds
        // pass recorded nothing and no retry pass ever came.
        // Schedule one main-queue retry that lays the image out
        // directly from the scroll view's settled bounds.
        guard layoutSize.width > 0, layoutSize.height > 0 else {
            scheduleLayoutRetry(for: image, scroll: scroll, context: context)
            return
        }
        layout(image: image, in: scroll, size: layoutSize)
    }

    /// Shared layout path: set the image, fit it to the given
    /// size, and record it as laid out. Used by updateUIView and
    /// by the build-88 zero-size retry.
    private func layout(image: UIImage, in scroll: UIScrollView, size: CGSize) {
        let coordinator = scroll.delegate as? Coordinator
        let imageView = coordinator?.imageView
        imageView?.image = image
        let fit = AVMakeRect(aspectRatio: image.size, insideRect: CGRect(origin: .zero, size: size))
        imageView?.frame = fit
        scroll.contentSize = fit.size
        scroll.zoomScale = 1
        centreImage(in: scroll, size: size)
        coordinator?.currentImage = image
        coordinator?.layoutSize = size
        coordinator?.layoutRetryAttempts = 0
    }

    /// Build 88: schedule a main-queue retry for an image that
    /// could not be laid out yet because there was no real size.
    /// The retry only lays out if nothing has been laid out
    /// since — a swipe may already have put a newer image on
    /// screen, and this stale retry must not overwrite it. At
    /// most two attempts, so a view that never gets a real size
    /// cannot spin forever.
    private func scheduleLayoutRetry(for image: UIImage, scroll: UIScrollView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.layoutRetryAttempts < 2 else { return }
        coordinator.layoutRetryAttempts += 1
        DispatchQueue.main.async { [weak scroll] in
            guard let scroll else { return }
            guard coordinator.currentImage == nil else { return }
            let bounds = scroll.bounds.size
            guard bounds.width > 0, bounds.height > 0 else {
                self.scheduleLayoutRetry(for: image, scroll: scroll, context: context)
                return
            }
            self.layout(image: image, in: scroll, size: bounds)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(zoomScale: $zoomScale)
    }

    private func centreImage(in scroll: UIScrollView, size: CGSize) {
        guard let imageView = (scroll.delegate as? Coordinator)?.imageView else { return }
        let frame = imageView.frame
        let x = frame.width < size.width ? (size.width - frame.width) / 2 : 0
        let y = frame.height < size.height ? (size.height - frame.height) / 2 : 0
        imageView.center = CGPoint(x: frame.width / 2 + x, y: frame.height / 2 + y)
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        var imageView: UIImageView?
        var currentImage: UIImage?
        var layoutSize: CGSize = .zero
        /// Build 88: how many zero-size layout retries have been
        /// scheduled for the current image (capped at 2).
        var layoutRetryAttempts = 0
        var zoomScale: Binding<CGFloat>

        init(zoomScale: Binding<CGFloat>) {
            self.zoomScale = zoomScale
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            zoomScale.wrappedValue = scrollView.zoomScale
            // Keep the image centred when it is smaller than the
            // scroll view (zoomed right out).
            guard let imageView else { return }
            let bounds = scrollView.bounds.size
            let frame = imageView.frame
            let x = frame.width < bounds.width ? (bounds.width - frame.width) / 2 : 0
            let y = frame.height < bounds.height ? (bounds.height - frame.height) / 2 : 0
            imageView.center = CGPoint(x: frame.width / 2 + x, y: frame.height / 2 + y)
        }

        /// Double-tap toggles between fit and 2.5x, centred on
        /// the tap point.
        @objc func doubleTapped(_ recognizer: UITapGestureRecognizer) {
            guard let scroll = recognizer.view as? UIScrollView else { return }
            if scroll.zoomScale > 1.01 {
                scroll.setZoomScale(1, animated: true)
            } else {
                let point = recognizer.location(in: scroll)
                let zoomRect = CGRect(
                    x: point.x - scroll.bounds.width / 5,
                    y: point.y - scroll.bounds.height / 5,
                    width: scroll.bounds.width / 2.5,
                    height: scroll.bounds.height / 2.5
                )
                scroll.zoom(to: zoomRect, animated: true)
            }
        }
    }
}

// ShareSheet lives in ManageSavesView.swift (same signature:
// urls: [URL]) — the Media Browser reuses it rather than
// declaring a second one.
