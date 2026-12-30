import Foundation
import SwiftUI

/// App-wide settings, stored in UserDefaults and actually applied
/// (build 16). Rule: never ship a dead toggle — every setting here
/// is wired to something real (see SettingsView + the views that
/// read these values). Defaults match the build 15 behaviour, so
/// updating the app changes nothing until Jose flips a switch.
///
/// Play time is also tracked here (per game folder, in seconds) —
/// the library's "Continue Playing" row reads it.
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private enum Key {
        static let layoutGrid = "settings.libraryLayoutGrid"
        static let appearance = "settings.appearance"
        // Old dark-mode Bool (builds 16–101), kept only so the
        // first launch after build 102 can migrate it — see init.
        static let darkMode = "settings.darkMode"
        static let padSize = "settings.padSize"
        static let padOpacity = "settings.padOpacity"
        static let autoActivatePad = "settings.autoActivatePad"
        static let haptics = "settings.haptics"
        static let touchWithPad = "settings.touchWithPad"
        static let autoRotate = "settings.autoRotate"
        static let scaling = "settings.scaling"
        static let convertMedia = "settings.convertMediaAtImport"
        // Old split keys (builds 16–28), kept only so the first
        // launch after build 29 can migrate them — see init.
        static let convertOgg = "settings.convertOggAtImport"
        static let convertWebm = "settings.convertWebmAtImport"
        static let autoBackup = "settings.autoBackupSaves"
        // Build 109 animation bisect kill switches (Claude design).
        static let bisectReserveOff = "settings.bisect.reserveDeferralOff"
        static let bisectLookaheadOff = "settings.bisect.lookaheadOff"
        static let bisectGuardOff = "settings.bisect.drawImageGuardOff"
        static let bisectSeqEvictOff = "settings.bisect.sequenceEvictionOff"
        static let bisectPassThrough = "settings.bisect.cachePassThrough"
        static let bisectPurgeFix = "settings.bisect.purgeStateFix"
        static let bisectRingOff = "settings.bisect.sequenceRingOff"
        // Build 133 switches H/I (Claude build-136 handoff,
        // mitigation experiments): H keeps Menu__* resident
        // for the whole session; I caps registry sweeps at
        // 40 clears per sweep. Both default OFF.
        static let bisectMenuResident = "settings.bisect.menuResident"
        static let bisectSweepCap = "settings.bisect.sweepCap"
        // Build 139 switches J/K (Claude build-142 handoff,
        // Drill-level loading bounds): J loads COAS frames
        // only in a ±6 window around the current frame; K
        // registers actionSeq reserves as intent only (no
        // Bitmaps). Both default OFF.
        static let bisectCoasWindow = "settings.bisect.coasWindow"
        static let bisectNoSeqReserve = "settings.bisect.noSeqReserve"
        // Build 152 known game fixes (Claude Dec 29 review):
        // the route-wait watchdog and the CE87 / 388 story
        // repair. Both default ON (the fixes only fire on a
        // proven game-data wedge / soft-lock, and both log).
        static let gameFixRouteWatchdog = "settings.gameFixes.routeWatchdog"
        static let gameFixStoryRepair = "settings.gameFixes.storyRepair"
        static let lastPlayed = "playtime.lastPlayedFolder"
        static let favorites = "favorites.folders"
        static let collections = "collections.list"
        static func playTime(_ folder: String) -> String { "playtime.seconds.\(folder)" }
        static func fillScreen(_ folder: String) -> String { "settings.fillScreen.\(folder)" }
    }

    enum Scaling: String {
        case fit
        case fill
    }

    /// Build 102: Dark / Light / System. The old Bool could only
    /// force Dark or follow the system — with Jose's iPhone in
    /// system Dark Mode, OFF still showed dark, so there was no
    /// way to force Light at all. System = follow the phone.
    enum Appearance: String, CaseIterable {
        case system
        case dark
        case light

        var name: String {
            switch self {
            case .system: return "System"
            case .dark: return "Dark"
            case .light: return "Light"
            }
        }

        var colorScheme: ColorScheme? {
            switch self {
            case .system: return nil
            case .dark: return .dark
            case .light: return .light
            }
        }
    }

    // MARK: - Appearance

    @Published var libraryLayoutGrid: Bool {
        didSet { UserDefaults.standard.set(libraryLayoutGrid, forKey: Key.layoutGrid) }
    }
    @Published var appearance: Appearance {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: Key.appearance) }
    }

    // MARK: - Controls

    /// Gamepad scale multiplier, 0.8–1.4.
    @Published var padSize: Double {
        didSet { UserDefaults.standard.set(padSize, forKey: Key.padSize) }
    }
    /// Gamepad opacity, 0.3–1.0.
    @Published var padOpacity: Double {
        didSet { UserDefaults.standard.set(padOpacity, forKey: Key.padOpacity) }
    }
    /// Show the on-screen pad automatically when a game opens.
    @Published var autoActivatePad: Bool {
        didSet { UserDefaults.standard.set(autoActivatePad, forKey: Key.autoActivatePad) }
    }
    /// Vibrate briefly on pad presses.
    @Published var hapticsEnabled: Bool {
        didSet { UserDefaults.standard.set(hapticsEnabled, forKey: Key.haptics) }
    }
    /// When on (default), taps outside the pad buttons still reach
    /// the game while the pad is visible. When off, the pad takes
    /// over the screen and only its buttons work.
    @Published var touchWithPad: Bool {
        didSet { UserDefaults.standard.set(touchWithPad, forKey: Key.touchWithPad) }
    }

    // MARK: - Gameplay

    /// When on (default), games rotate freely. When off, the player
    /// locks to landscape while a game is open.
    @Published var autoRotate: Bool {
        didSet { UserDefaults.standard.set(autoRotate, forKey: Key.autoRotate) }
    }
    /// Fit = letterboxed as today; Fill = zoomed to fill the screen
    /// (crops the edges).
    @Published var scaling: Scaling {
        didSet { UserDefaults.standard.set(scaling.rawValue, forKey: Key.scaling) }
    }

    // MARK: - Import & Backup

    /// Convert media at import (default on): the one converter
    /// (build 29) turns .ogg audio into .m4a and .webm movies
    /// into .mp4 in a single import pass, both decoded on the
    /// phone. When off, imports skip conversion and unconverted
    /// games rely on the runtime WASM decoder shim for audio —
    /// and their title movies simply won't play, since WebKit
    /// cannot decode VP8/VP9 at all.
    @Published var convertMediaAtImport: Bool {
        didSet { UserDefaults.standard.set(convertMediaAtImport, forKey: Key.convertMedia) }
    }
    /// Back up the player save data (localStorage) to
    /// Documents/Saves/ when a game starts.
    @Published var autoBackupSaves: Bool {
        didSet { UserDefaults.standard.set(autoBackupSaves, forKey: Key.autoBackup) }
    }

    // MARK: - Animation bisect (build 109)

    /// Claude's bisect design: five kill switches, each default
    /// OFF meaning the feature stays ON exactly as build 107.
    /// Turning one ON disables that one part of the image-cache
    /// layer for the next game launch (the flags are injected at
    /// document start, so a change needs the game reopened).
    /// A: reserve deferral off. B: lookahead off. C: drawImage
    /// guard off. D: all eviction off for the sequence folder.
    /// E: whole cache layer pass-through (observation only).
    /// D and E leave memory unbounded — short scene runs only.
    /// Every change is logged so one debug log can cover
    /// several bisect runs.
    @Published var bisectReserveDeferralOff: Bool {
        didSet {
            UserDefaults.standard.set(bisectReserveDeferralOff, forKey: Key.bisectReserveOff)
            DebugLog.log("bisect switch A reserve deferral: \(bisectReserveDeferralOff ? "OFF" : "on") (applies next game launch)")
        }
    }
    @Published var bisectLookaheadOff: Bool {
        didSet {
            UserDefaults.standard.set(bisectLookaheadOff, forKey: Key.bisectLookaheadOff)
            DebugLog.log("bisect switch B lookahead: \(bisectLookaheadOff ? "OFF" : "on") (applies next game launch)")
        }
    }
    @Published var bisectDrawImageGuardOff: Bool {
        didSet {
            UserDefaults.standard.set(bisectDrawImageGuardOff, forKey: Key.bisectGuardOff)
            DebugLog.log("bisect switch C drawImage guard: \(bisectDrawImageGuardOff ? "OFF" : "on") (applies next game launch)")
        }
    }
    @Published var bisectSequenceEvictionOff: Bool {
        didSet {
            UserDefaults.standard.set(bisectSequenceEvictionOff, forKey: Key.bisectSeqEvictOff)
            DebugLog.log("bisect switch D sequence eviction: \(bisectSequenceEvictionOff ? "OFF — memory unbounded for sequence frames, short runs only" : "on") (applies next game launch)")
        }
    }
    @Published var bisectCachePassThrough: Bool {
        didSet {
            UserDefaults.standard.set(bisectCachePassThrough, forKey: Key.bisectPassThrough)
            DebugLog.log("bisect switch E cache pass-through: \(bisectCachePassThrough ? "ON — cache layer observation only, memory unbounded, short runs only" : "off") (applies next game launch)")
        }
    }

    /// Build 111 switch F (Claude purge-state finding):
    /// default OFF = current behaviour. ON sets
    /// _loadingState='purged' before clearing a loaded
    /// bitmap's image, so the engine re-requests it on next
    /// loadBitmap/decode instead of drawing a dead element
    /// from a poisoned 'loaded' cache entry.
    @Published var bisectPurgeStateFix: Bool {
        didSet {
            UserDefaults.standard.set(bisectPurgeStateFix, forKey: Key.bisectPurgeFix)
            DebugLog.log("bisect switch F purge-state fix: \(bisectPurgeStateFix ? "ON" : "off") (applies next game launch)")
        }
    }

    /// Build 113 switch G (Claude sequence-ring design):
    /// default OFF = ring ON. The ring owns action-sequence
    /// frames in a bounded K=32 set exempt from general
    /// eviction/purge; turning G ON disables the ring so F
    /// and the ring can be isolated on device.
    @Published var bisectSequenceRingOff: Bool {
        didSet {
            UserDefaults.standard.set(bisectSequenceRingOff, forKey: Key.bisectRingOff)
            DebugLog.log("bisect switch G sequence ring: \(bisectSequenceRingOff ? "OFF" : "on") (applies next game launch)")
        }
    }

    /// Build 133 switch H (Claude build-136 handoff,
    /// mitigation experiment): default OFF = current
    /// behaviour (menu art exempt only while a menu scene
    /// is current or within 30 s of one). ON keeps
    /// img/Menu__* and img/system/ resident for the whole
    /// session once loaded — no re-fetch of ~900 GIF frames
    /// on every menu open, at the cost of their resident
    /// decoded memory.
    @Published var bisectMenuResident: Bool {
        didSet {
            UserDefaults.standard.set(bisectMenuResident, forKey: Key.bisectMenuResident)
            DebugLog.log("bisect switch H menu resident: \(bisectMenuResident ? "ON — menu art exempt from eviction for the whole session" : "off") (applies next game launch)")
        }
    }

    /// Build 133 switch I (Claude build-136 handoff,
    /// mitigation experiment): default OFF = current
    /// behaviour (a registry sweep clears as many victims
    /// as the cap needs). ON caps a registry sweep at 40
    /// clears, spreading a bulk release over several ticks.
    @Published var bisectSweepCap: Bool {
        didSet {
            UserDefaults.standard.set(bisectSweepCap, forKey: Key.bisectSweepCap)
            DebugLog.log("bisect switch I sweep cap 40: \(bisectSweepCap ? "ON — at most 40 registry clears per sweep" : "off") (applies next game launch)")
        }
    }

    /// Build 139 switch J (Claude build-142 handoff,
    /// option 2): COAS window loading. Default OFF =
    /// current behaviour (a sequence sprite loads every
    /// frame of every state/act at creation). ON loads
    /// Bitmaps only for the current frame ±6, URL
    /// placeholders elsewhere, resolved on demand at frame
    /// change — the displayed frame is never deferred.
    @Published var bisectCoasWindow: Bool {
        didSet {
            UserDefaults.standard.set(bisectCoasWindow, forKey: Key.bisectCoasWindow)
            DebugLog.log("bisect switch J COAS window: \(bisectCoasWindow ? "ON — sequence sprites load only the current frame ±6" : "off") (applies next game launch)")
        }
    }

    /// Build 139 switch K (Claude build-142 handoff,
    /// option 1): no actionSeq reserve. Default OFF =
    /// current behaviour (switch A already defers the
    /// reserve, returning one shared placeholder Bitmap).
    /// ON registers the reserve as intent only — a plain
    /// object, zero Bitmaps created at reserve time.
    @Published var bisectNoSeqReserve: Bool {
        didSet {
            UserDefaults.standard.set(bisectNoSeqReserve, forKey: Key.bisectNoSeqReserve)
            DebugLog.log("bisect switch K no actionSeq reserve: \(bisectNoSeqReserve ? "ON — reserves register intent only, no Bitmaps" : "off") (applies next game launch)")
        }
    }

    // MARK: - Known game fixes (build 152)

    /// Player-side workarounds for proven game-data bugs
    /// (Claude Dec 29 review + the desktop playthrough).
    /// Both default ON: they only fire on a proven wedge /
    /// soft-lock, and both log when they fire. Changes apply
    /// when the game is next opened.
    /// Route watchdog: a non-skippable move route whose
    /// forcing character has not moved for >= 180 frames is
    /// skipped past the wedged 205/505 block (the build-150
    /// skip, generalised). Fixes the 411 restroom wedge and
    /// any similar blocked route.
    @Published var gameFixRouteWatchdog: Bool {
        didSet {
            UserDefaults.standard.set(gameFixRouteWatchdog, forKey: Key.gameFixRouteWatchdog)
            DebugLog.log("known game fix route watchdog: \(gameFixRouteWatchdog ? "ON" : "off") (applies next game launch)")
        }
    }
    /// Story repair: (a) patch $dataCommonEvents[87] at
    /// database load, removing the CE89 call from the
    /// var211==4 branch so the 1277 dinner no longer
    /// double-advances var100 past the Map388 send-off
    /// gate; (b) a one-shot repair for a player already on
    /// Map388 at var100=1279/var211=4 — set var100 to 1278
    /// so the send-off fires. Both halves are logged.
    @Published var gameFixStoryRepair: Bool {
        didSet {
            UserDefaults.standard.set(gameFixStoryRepair, forKey: Key.gameFixStoryRepair)
            DebugLog.log("known game fix story repair: \(gameFixStoryRepair ? "ON" : "off") (applies next game launch)")
        }
    }

    /// One-line switch state for the launch log: feature state,
    /// so "A:on" means reserve deferral active (107 behaviour).
    var bisectStateText: String {
        "A reserveDeferral=\(bisectReserveDeferralOff ? "OFF" : "on")"
            + " B lookahead=\(bisectLookaheadOff ? "OFF" : "on")"
            + " C drawImageGuard=\(bisectDrawImageGuardOff ? "OFF" : "on")"
            + " D sequenceEviction=\(bisectSequenceEvictionOff ? "OFF" : "on")"
            + " E passThrough=\(bisectCachePassThrough ? "ON" : "off")"
            + " F purgeFix=\(bisectPurgeStateFix ? "ON" : "off")"
            + " G sequenceRing=\(bisectSequenceRingOff ? "OFF" : "on")"
            + " H menuResident=\(bisectMenuResident ? "ON" : "off")"
            + " I sweepCap=\(bisectSweepCap ? "ON" : "off")"
            + " J coasWindow=\(bisectCoasWindow ? "ON" : "off")"
            + " K noSeqReserve=\(bisectNoSeqReserve ? "ON" : "off")"
    }

    init() {
        let d = UserDefaults.standard
        self.libraryLayoutGrid = d.object(forKey: Key.layoutGrid) as? Bool ?? true
        // Build 102 migration: the old darkMode Bool becomes the
        // Appearance picker. A stored picker value wins; otherwise
        // the old Bool migrates (ON -> Dark, OFF -> System, which
        // preserves exactly what the user was seeing), and a fresh
        // install defaults to Dark like the old Bool did.
        self.appearance = {
            if let raw = d.string(forKey: Key.appearance), let value = Appearance(rawValue: raw) {
                return value
            }
            if let old = d.object(forKey: Key.darkMode) as? Bool {
                return old ? .dark : .system
            }
            return .dark
        }()
        self.padSize = d.object(forKey: Key.padSize) as? Double ?? 1.0
        self.padOpacity = d.object(forKey: Key.padOpacity) as? Double ?? 1.0
        self.autoActivatePad = d.object(forKey: Key.autoActivatePad) as? Bool ?? false
        self.hapticsEnabled = d.object(forKey: Key.haptics) as? Bool ?? true
        self.touchWithPad = d.object(forKey: Key.touchWithPad) as? Bool ?? true
        self.autoRotate = d.object(forKey: Key.autoRotate) as? Bool ?? true
        self.scaling = Scaling(rawValue: d.string(forKey: Key.scaling) ?? "fit") ?? .fit
        // Build 29 migration: the old split settings become the
        // one media toggle. If the user had turned either off,
        // stay off (conservative — never re-enable something they
        // disabled); otherwise default on.
        let mediaDefault: Bool = {
            if d.object(forKey: Key.convertMedia) != nil {
                return d.object(forKey: Key.convertMedia) as? Bool ?? true
            }
            let ogg = d.object(forKey: Key.convertOgg) as? Bool ?? true
            let webm = d.object(forKey: Key.convertWebm) as? Bool ?? true
            return ogg && webm
        }()
        self.convertMediaAtImport = mediaDefault
        self.autoBackupSaves = d.object(forKey: Key.autoBackup) as? Bool ?? true
        self.bisectReserveDeferralOff = d.object(forKey: Key.bisectReserveOff) as? Bool ?? false
        self.bisectLookaheadOff = d.object(forKey: Key.bisectLookaheadOff) as? Bool ?? false
        self.bisectDrawImageGuardOff = d.object(forKey: Key.bisectGuardOff) as? Bool ?? false
        self.bisectSequenceEvictionOff = d.object(forKey: Key.bisectSeqEvictOff) as? Bool ?? false
        self.bisectCachePassThrough = d.object(forKey: Key.bisectPassThrough) as? Bool ?? false
        self.bisectPurgeStateFix = d.object(forKey: Key.bisectPurgeFix) as? Bool ?? false
        self.bisectSequenceRingOff = d.object(forKey: Key.bisectRingOff) as? Bool ?? false
        self.bisectMenuResident = d.object(forKey: Key.bisectMenuResident) as? Bool ?? false
        self.bisectSweepCap = d.object(forKey: Key.bisectSweepCap) as? Bool ?? false
        self.bisectCoasWindow = d.object(forKey: Key.bisectCoasWindow) as? Bool ?? false
        self.bisectNoSeqReserve = d.object(forKey: Key.bisectNoSeqReserve) as? Bool ?? false
        // Build 152: known game fixes default ON.
        self.gameFixRouteWatchdog = d.object(forKey: Key.gameFixRouteWatchdog) as? Bool ?? true
        self.gameFixStoryRepair = d.object(forKey: Key.gameFixStoryRepair) as? Bool ?? true
        self.favoriteFolders = Set(d.object(forKey: Key.favorites) as? [String] ?? [])
        // Build 81: collections are JSON in UserDefaults (see
        // GameCollection in CollectionsView.swift). An unreadable
        // value starts empty rather than crashing.
        if let data = d.data(forKey: Key.collections),
           let decoded = try? JSONDecoder().decode([GameCollection].self, from: data) {
            self.collections = decoded
        } else {
            self.collections = []
        }
    }

    func resetToDefaults() {
        libraryLayoutGrid = true
        appearance = .dark
        padSize = 1.0
        padOpacity = 1.0
        autoActivatePad = false
        hapticsEnabled = true
        touchWithPad = true
        autoRotate = true
        scaling = .fit
        convertMediaAtImport = true
        autoBackupSaves = true
        bisectReserveDeferralOff = false
        bisectLookaheadOff = false
        bisectDrawImageGuardOff = false
        bisectSequenceEvictionOff = false
        bisectCachePassThrough = false
        bisectPurgeStateFix = false
        bisectSequenceRingOff = false
        bisectMenuResident = false
        bisectSweepCap = false
        bisectCoasWindow = false
        bisectNoSeqReserve = false
        gameFixRouteWatchdog = true
        gameFixStoryRepair = true
    }

    // MARK: - Favorites (build 77)

    /// Folder names the user starred in the long-press menu.
    /// Favorites sort to the top of the library and show a star
    /// on their card. Stored as a plain string array in
    /// UserDefaults (a game folder is the stable identity).
    @Published var favoriteFolders: Set<String> {
        didSet { UserDefaults.standard.set(Array(favoriteFolders), forKey: Key.favorites) }
    }

    func isFavorite(_ folderName: String) -> Bool {
        favoriteFolders.contains(folderName)
    }

    func toggleFavorite(_ folderName: String) {
        if favoriteFolders.contains(folderName) {
            favoriteFolders.remove(folderName)
        } else {
            favoriteFolders.insert(folderName)
        }
    }

    func removeFavorite(_ folderName: String) {
        favoriteFolders.remove(folderName)
    }

    // MARK: - Collections (build 81)

    /// Named groups of games, for filtering the library. Stored
    /// as JSON in UserDefaults; a collection holds folder names
    /// (the stable game identity). The library chips (see
    /// LibraryView.collectionChips) read this list.
    @Published var collections: [GameCollection] {
        didSet {
            if let data = try? JSONEncoder().encode(collections) {
                UserDefaults.standard.set(data, forKey: Key.collections)
            }
        }
    }

    func addCollection(name: String, folders: [String]) {
        collections.append(GameCollection(name: name, folders: folders))
    }

    func updateCollection(id: UUID, name: String, folders: [String]) {
        guard let index = collections.firstIndex(where: { $0.id == id }) else { return }
        collections[index].name = name
        collections[index].folders = folders
    }

    func removeCollection(_ collection: GameCollection) {
        collections.removeAll { $0.id == collection.id }
    }

    func collection(withId id: UUID) -> GameCollection? {
        collections.first { $0.id == id }
    }

    // MARK: - Play time

    /// Accumulated seconds played for one game folder.
    static func playTime(for folderName: String) -> TimeInterval {
        UserDefaults.standard.double(forKey: Key.playTime(folderName))
    }

    static func addPlayTime(_ seconds: TimeInterval, for folderName: String) {
        guard seconds > 0 else { return }
        let d = UserDefaults.standard
        d.set(playTime(for: folderName) + seconds, forKey: Key.playTime(folderName))
        d.set(folderName, forKey: Key.lastPlayed)
    }

    /// Folder name of the most recently played game, if any.
    static var lastPlayedFolder: String? {
        UserDefaults.standard.string(forKey: Key.lastPlayed)
    }

    /// "2m", "1h 5m", "3h 12m" — for the Continue Playing row.
    static func formattedPlayTime(for folderName: String) -> String {
        let total = Int(playTime(for: folderName))
        guard total > 0 else { return "Not played yet" }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        if hours > 0 { return "Play time: \(hours)h \(minutes)m" }
        if minutes > 0 { return "Play time: \(minutes)m" }
        return "Play time: under a minute"
    }

    // MARK: - Fill screen (build 44)

    /// Per-game "Fill screen" (engine resize to the device
    /// aspect), default OFF. Default OFF is deliberate: the
    /// title background does not scale (Scene_Title draws
    /// title1/title2 with no scaling, so a wider box leaves
    /// a black bar), full-height pictures clip in a narrow
    /// portrait box, and the reference player fits rather
    /// than resizes. See GameFitFix.swift. Takes effect when
    /// the game is next opened - never mid-game, because MZ
    /// never re-lays a scene out on Graphics.resize.
    static func fillScreen(for folderName: String) -> Bool {
        UserDefaults.standard.bool(forKey: Key.fillScreen(folderName))
    }

    static func setFillScreen(_ value: Bool, for folderName: String) {
        UserDefaults.standard.set(value, forKey: Key.fillScreen(folderName))
    }
}
