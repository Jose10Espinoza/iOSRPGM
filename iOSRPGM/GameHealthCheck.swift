import Foundation

/// Import health check (build 93).
///
/// Jose asked how to stop future games hitting the same problems
/// the last four did (audio decrypt "Header is wrong", the
/// plugin checker auto-disabling a shared library, a freeze from
/// missing picture files, missing audio files) — and then pushed
/// back, correctly: games will always have different plugins and
/// different images/movies. So this check does NOT depend on
/// knowing specific plugin names or file names. There is no
/// blacklist of plugin names, no per-file list to interpret, and
/// no new plugin-name pattern matching. The check is STRUCTURAL
/// and BEHAVIOURAL: it measures the game against what the engine
/// needs, not against a list of known-bad content.
///
/// What it checks (all general, no content-specific lists):
///   1. Engine + boot structure: MV vs MZ (rpg_core.js vs
///      rmmz_core.js), index.html found, data/ and the core js
///      present. If it cannot boot, it says so plainly.
///   2. Missing referenced files (a game's class): the
///      picture and audio names the game's own data references
///      (System.json, data/Map*.json, data/CommonEvents.json —
///      Show Picture, Play BGM/BGS/ME/SE, map BGM/BGS, parallax,
///      battlebacks, title images/sounds) counted against what's
///      on disk. Reported as a COUNT, not a wall of filenames;
///      the full list goes in the debug log. Plugin parameters
///      are out of scope for v1 (too varied).
///   3. Audio encryption: how many encrypted audio files are on
///      disk vs System.json's hasEncryptedAudio flag. A mismatch
///      is reported (build 91 made the engine tolerant, but the
///      check still names it).
///   4. Movies: every file under movies/ with its format; VP9
///      WebM converts to mp4 at import (build 94 — the app
///      plays mp4, and VP8/VP9 WebM via the vendored decoder
///      + converter). The codec is read from the WebM
///      header; when it cannot be determined the movie is
///      "unknown codec", never guessed.
///   5. OOM risk: the action-sequence frame count under
///      img/Special__actionSeq/ plus total image count/size.
///      A very large frame count warns that long sessions may
///      hit the memory limit. A count heuristic, not a plugin
///      check.
///   6. Plugins: total plugins ON and how many the existing
///      compatibility checker flagged, as COUNTS only — it
///      surfaces the checker's existing verdicts and adds no new
///      plugin-name matching, and it does not change the
///      checker's behaviour.
///
/// It WARNS; it never blocks an import and never auto-disables
/// anything. It runs automatically after import (and after an
/// update) and on demand from the game detail page, and its
/// result is stored per game (GameHealthStore) so the detail
/// page shows it without re-scanning every time.
enum GameHealthCheck {
    /// The action-sequence frame count at and above which a game
    /// is flagged as an OOM risk for long sessions. One named
    /// constant, not a magic number — a count heuristic, not a
    /// plugin check. (For scale: the game that drove the OOM work
    /// has ~45,000 frames under img/Special__actionSeq/.)
    static let actionSeqFrameWarningThreshold = 10_000

    /// Picture extensions the engine can load for one name, in
    /// the order the engine tries them. Same forms as
    /// GameBootCheck — an encrypted game that hasn't been
    /// decrypted yet doesn't false-positive.
    private static let pictureExtensions = ["png", "png_"]
    private static let audioExtensions = ["ogg", "m4a", "ogg_", "m4a_"]
    /// How many missing names the stored report keeps as a sample
    /// for the detail row; the full list goes in the debug log.
    private static let sampleLimit = 5
    /// How many missing names the debug log names; the rest is a
    /// count, so a game missing hundreds of files doesn't flood it.
    private static let logLimit = 20
    /// How much of a WebM file to read when looking for its codec
    /// string (the Tracks header is at the front of the file).
    private static let webmHeaderBytes = 64 * 1024

    /// Run all six checks against a game folder. Never throws and
    /// never touches a game file — it only reads. Runs on the
    /// caller's thread, so call it off the main thread for big
    /// games (the import already runs on a background task).
    static func check(game: GameInfo) -> GameHealthReport {
        let fm = FileManager.default
        let root = game.rootURL

        // 1. Engine + boot structure.
        let indexFound = GameLibrary.gameRoot(for: game.folderURL) != nil
        let engine = GameLibrary.engine(for: game.folderURL)
        let bootMissing = GameBootCheck.check(gameRoot: root).missing

        // System.json once, reused by checks 2 and 3.
        let systemJSON = loadSystemJSON(root: root)

        // 2. Missing referenced files.
        let (refs, sites) = extractReferences(systemJSON: systemJSON, root: root)
        let missingPictures = missingNames(refs.pictures, dir: "img", extensions: pictureExtensions, root: root)
        let missingAudio = missingNames(refs.audio, dir: "audio", extensions: audioExtensions, root: root)
        // Build 146: the full missing lists (the report used to
        // keep only a 5-name sample) + per-name affects — which
        // scenes reference each missing file, so the Health
        // panel and the missing-asset substitution can name
        // the impact. Sites are keyed by display path
        // ("img/parallax/Foo", "audio/bgm/Bar"), capped at 8
        // sites per name.
        let missingPictureList = missingPictures.sorted()
        let missingAudioList = missingAudio.sorted()
        var missingAffects: [String: [String]] = [:]
        for path in missingPictureList + missingAudioList {
            if let s = sites[path], !s.isEmpty {
                missingAffects[path] = Array(s.sorted().prefix(8))
            }
        }

        // 3. Audio encryption: encrypted files on disk vs the flag.
        let encryptedAudioCount = countEncryptedAudio(in: root)
        let flag = systemJSON?["hasEncryptedAudio"] as? Bool
        let mismatch = audioEncryptionMismatch(flag: flag, encryptedCount: encryptedAudioCount)

        // 4. Movies.
        let movies = listMovies(in: root)

        // 5. OOM risk: action-sequence frames + total images.
        let actionSeqFrames = countFiles(under: root.appendingPathComponent("img/Special__actionSeq"))
        let (totalImages, totalImageBytes) = countImages(under: root.appendingPathComponent("img"))
        let oomRisk = actionSeqFrames >= actionSeqFrameWarningThreshold

        // 6. Plugins, as counts only — the checker's existing
        // verdicts, surfaced, not re-decided.
        var pluginsTotal = 0
        var pluginsOn = 0
        if case .loaded(let entries) = PluginManager.load(game: game) {
            pluginsTotal = entries.count
            pluginsOn = entries.filter { $0.status }.count
        }
        let compatRecords = PluginCompatibilityStore.records(for: game)
        let pluginsAutoDisabled = compatRecords.values.filter { $0.autoDisabled }.count
        let pluginsFlagged = compatRecords.count

        let report = GameHealthReport(
            status: deriveStatus(
                indexFound: indexFound,
                engineKnown: engine != .unknown,
                bootMissing: bootMissing,
                missingPictures: missingPictures.count,
                missingAudio: missingAudio.count,
                audioEncryptionMismatch: mismatch,
                unplayableMovies: movies.filter { !$0.playable && $0.format != .unknown }.count,
                unknownMovies: movies.filter { $0.format == .unknown }.count,
                oomRisk: oomRisk,
                pluginsFlagged: pluginsFlagged
            ),
            checkedAt: Date(),
            engine: engine.displayName,
            indexFound: indexFound,
            bootMissing: bootMissing,
            referencedPictures: refs.pictures.count,
            missingPictures: missingPictures.count,
            missingPictureSample: Array(missingPictures.sorted().prefix(sampleLimit)),
            missingPictureList: missingPictureList,
            referencedAudio: refs.audio.count,
            missingAudio: missingAudio.count,
            missingAudioSample: Array(missingAudio.sorted().prefix(sampleLimit)),
            missingAudioList: missingAudioList,
            missingAffects: missingAffects,
            encryptedAudioCount: encryptedAudioCount,
            hasEncryptedAudioFlag: flag,
            audioEncryptionMismatch: mismatch,
            movies: movies,
            actionSeqFrames: actionSeqFrames,
            totalImages: totalImages,
            totalImageBytes: totalImageBytes,
            oomRisk: oomRisk,
            pluginsTotal: pluginsTotal,
            pluginsOn: pluginsOn,
            pluginsFlagged: pluginsFlagged,
            pluginsAutoDisabled: pluginsAutoDisabled
        )

        // One summary line plus the full missing lists (capped),
        // so the debug log proves the check ran and names what
        // is missing without flooding it.
        let log = "health game=\"\(game.folderName)\" status=\(report.status.rawValue)"
            + " engine=\(report.engine) index=\(indexFound ? "found" : "MISSING")"
            + " bootMissing=\(bootMissing.count)"
            + " pictures=\(refs.pictures.count) missing=\(missingPictures.count)"
            + " audio=\(refs.audio.count) missing=\(missingAudio.count)"
            + " encryptedAudio=\(encryptedAudioCount) flag=\(flag.map(String.init) ?? "absent") mismatch=\(mismatch)"
            + " movies=\(movies.count) unplayable=\(movies.filter { !$0.playable }.count)"
            + " actionSeqFrames=\(actionSeqFrames) images=\(totalImages)"
            + " plugins=\(pluginsOn)/\(pluginsTotal) flagged=\(pluginsFlagged) autoOff=\(pluginsAutoDisabled)"
        DebugLog.log(log)
        if !missingPictures.isEmpty {
            let shown = missingPictures.sorted().prefix(logLimit).joined(separator: ", ")
            let more = missingPictures.count > logLimit ? " (+\(missingPictures.count - logLimit) more)" : ""
            DebugLog.log("health game=\"\(game.folderName)\" missing pictures: \(shown)\(more)")
        }
        if !missingAudio.isEmpty {
            let shown = missingAudio.sorted().prefix(logLimit).joined(separator: ", ")
            let more = missingAudio.count > logLimit ? " (+\(missingAudio.count - logLimit) more)" : ""
            DebugLog.log("health game=\"\(game.folderName)\" missing audio: \(shown)\(more)")
        }
        return report
    }

    /// Good / Warnings / Problems, from the check results only.
    /// Problems means the game cannot start at all (no
    /// index.html, no core js, or no data/System.json).
    /// Anything else off is a warning — the game still runs,
    /// with something missing, silent, unplayable, or at risk.
    /// Pure, so the harness can mirror it exactly.
    static func deriveStatus(
        indexFound: Bool,
        engineKnown: Bool,
        bootMissing: [String],
        missingPictures: Int,
        missingAudio: Int,
        audioEncryptionMismatch: Bool,
        unplayableMovies: Int,
        unknownMovies: Int,
        oomRisk: Bool,
        pluginsFlagged: Int
    ) -> GameHealthReport.Status {
        if !indexFound || !engineKnown || bootMissing.contains("data/System.json") {
            return .problems
        }
        if !bootMissing.isEmpty || missingPictures > 0 || missingAudio > 0
            || audioEncryptionMismatch || unplayableMovies > 0 || unknownMovies > 0
            || oomRisk || pluginsFlagged > 0 {
            return .warnings
        }
        return .good
    }

    /// Build 146: the missing audio/picture name sets ONLY
    /// (same reference extraction + existence rules as
    /// check(), but no file counts, movies, or plugin
    /// verdicts), for the missing-asset substitution
    /// injected at game launch. Cheap enough to run at
    /// player creation when no stored Health report exists
    /// yet (a game imported before build 93, or dropped in
    /// by hand). Never throws; empty sets on any failure
    /// (the wraps then pass everything through, as before).
    static func missingSets(game: GameInfo) -> (pictures: [String], audio: [String]) {
        let root = game.rootURL
        let systemJSON = loadSystemJSON(root: root)
        let (refs, _) = extractReferences(systemJSON: systemJSON, root: root)
        let missingPictures = missingNames(refs.pictures, dir: "img", extensions: pictureExtensions, root: root)
        let missingAudio = missingNames(refs.audio, dir: "audio", extensions: audioExtensions, root: root)
        return (missingPictures.sorted(), missingAudio.sorted())
    }

    /// Build 146: the missing sets for the substitution wraps,
    /// with their provenance. Prefers the stored Health report
    /// (run at import, refreshed from the detail page) when it
    /// carries the full lists (build 146+) or proves nothing is
    /// missing (both counts are 0); a pre-146 report (a count
    /// above 0 but an empty list) is stale, so the sets are
    /// recomputed with missingSets(). The source string goes
    /// in the log line.
    static func missingSetsForSubstitution(game: GameInfo) -> (audio: [String], pictures: [String], source: String) {
        if let stored = GameHealthStore.load(game: game) {
            let listsPresent = !stored.missingAudioList.isEmpty || !stored.missingPictureList.isEmpty
            let nothingMissing = stored.missingAudio == 0 && stored.missingPictures == 0
            if listsPresent || nothingMissing {
                return (stored.missingAudioList, stored.missingPictureList, "health-report")
            }
        }
        let computed = missingSets(game: game)
        return (computed.audio, computed.pictures, "computed")
    }

    /// data/System.json parsed once, shared by check() and
    /// missingSets(). Nil when the file is missing or
    /// unparseable (check() treats that as a boot problem).
    private static func loadSystemJSON(root: URL) -> [String: Any]? {
        let systemURL = root.appendingPathComponent("data/System.json")
        guard let data = try? Data(contentsOf: systemURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json
    }

    // MARK: - Referenced files (check 2)

    /// A referenced file, as "dir/name" — the dir disambiguates
    /// names that exist in more than one folder (e.g. a picture
    /// and a system image sharing a name).
    struct References {
        var pictures: Set<String> = []
        var audio: Set<String> = []
    }

    /// Every picture and audio name the game's own data
    /// references, from System.json + data/Map*.json +
    /// data/CommonEvents.json. Plugin parameters are out of scope
    /// for v1 (too varied). Empty names are ignored — an empty
    /// name means "no file" in the engine, not a missing file.
    /// Build 146: also returns the SITES for each reference —
    /// display path ("img/parallax/Foo", "audio/bgm/Bar") ->
    /// set of "Map 395 BGM" / "Map 411 Show Picture" /
    /// "Common Event 89 Play SE" / "System title BGM" strings
    /// — so the Health panel can say which scenes a missing
    /// file affects.
    static func extractReferences(systemJSON: [String: Any]?, root: URL) -> (refs: References, sites: [String: Set<String>]) {
        var refs = References()
        var sites: [String: Set<String>] = [:]
        func note(_ displayPath: String, _ site: String) {
            sites[displayPath, default: []].insert(site)
        }

        // System.json: title images, system sounds, title/battle
        // BGM, victory/defeat ME, vehicle BGM. The names come
        // from the game's own file, not a hardcoded list.
        if let system = systemJSON {
            if let name = system["title1Name"] as? String, !name.isEmpty {
                refs.pictures.insert("titles1/\(name)")
                note("img/titles1/\(name)", "System title image")
            }
            if let name = system["title2Name"] as? String, !name.isEmpty {
                refs.pictures.insert("titles2/\(name)")
                note("img/titles2/\(name)", "System title image")
            }
            if let sounds = system["sounds"] as? [String: Any] {
                for key in ["cursor", "decision", "cancel", "buzzer"] {
                    if let entry = sounds[key] as? [String: Any],
                       let name = entry["name"] as? String, !name.isEmpty {
                        refs.audio.insert("se/\(name)")
                        note("audio/se/\(name)", "System sound (\(key))")
                    }
                }
            }
            // (json key, audio dir) for the named BGM/ME slots.
            for (key, dir) in [("titleBgm", "bgm"), ("battleBgm", "bgm"),
                               ("victoryMe", "me"), ("defeatMe", "me")] {
                if let entry = system[key] as? [String: Any],
                   let name = entry["name"] as? String, !name.isEmpty {
                    refs.audio.insert("\(dir)/\(name)")
                    note("audio/\(dir)/\(name)", "System \(key)")
                }
            }
            // Vehicle BGM (boat / ship / airship).
            for vehicle in ["boat", "ship", "airship"] {
                if let entry = system[vehicle] as? [String: Any],
                   let bgm = entry["bgm"] as? [String: Any],
                   let name = bgm["name"] as? String, !name.isEmpty {
                    refs.audio.insert("bgm/\(name)")
                    note("audio/bgm/\(name)", "System \(vehicle) BGM")
                }
            }
        }

        // Map files + common events: the event commands that
        // name a picture or a sound. Codes are the same in MV
        // and MZ: 231 Show Picture, 241 Play BGM, 245 Play BGS,
        // 249 Play ME, 250 Play SE.
        let fm = FileManager.default
        let dataDir = root.appendingPathComponent("data")
        if let maps = try? fm.contentsOfDirectory(
            at: dataDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) {
            for url in maps where url.lastPathComponent.hasPrefix("Map") && url.pathExtension == "json" {
                guard let data = try? Data(contentsOf: url),
                      let map = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { continue }
                let mapId = Int(url.deletingPathExtension().lastPathComponent.dropFirst(3)) ?? -1
                collectFromMap(map, mapId: mapId, into: &refs, sites: &sites)
            }
        }
        let commonURL = dataDir.appendingPathComponent("CommonEvents.json")
        if let data = try? Data(contentsOf: commonURL),
           let commons = try? JSONSerialization.jsonObject(with: data) as? [Any] {
            // The array is sparse (null entries) — cast each
            // element on its own, so one null doesn't drop the
            // whole file. The array index IS the common-event id.
            for (idx, entry) in commons.enumerated() {
                guard let dict = entry as? [String: Any],
                      let list = dict["list"] as? [[String: Any]] else { continue }
                collectFromCommands(list, sitePrefix: "Common Event \(idx)", into: &refs, sites: &sites)
            }
        }
        return (refs, sites)
    }

    /// Map-level references: map BGM/BGS, parallax, battlebacks,
    /// then every event page's command list.
    private static func collectFromMap(_ map: [String: Any], mapId: Int, into refs: inout References, sites: inout [String: Set<String>]) {
        let displayName = (map["displayName"] as? String) ?? ""
        let label = "Map \(mapId)" + (displayName.isEmpty ? "" : " \(displayName)")
        func note(_ displayPath: String, _ site: String) {
            sites[displayPath, default: []].insert(site)
        }
        if let bgm = map["bgm"] as? [String: Any],
           let name = bgm["name"] as? String, !name.isEmpty {
            refs.audio.insert("bgm/\(name)")
            note("audio/bgm/\(name)", "\(label) BGM")
        }
        if let bgs = map["bgs"] as? [String: Any],
           let name = bgs["name"] as? String, !name.isEmpty {
            refs.audio.insert("bgs/\(name)")
            note("audio/bgs/\(name)", "\(label) BGS")
        }
        if let name = map["parallaxName"] as? String, !name.isEmpty {
            refs.pictures.insert("parallax/\(name)")
            note("img/parallax/\(name)", "\(label) parallax")
        }
        if let name = map["battleback1Name"] as? String, !name.isEmpty {
            refs.pictures.insert("battlebacks1/\(name)")
            note("img/battlebacks1/\(name)", "\(label) battleback")
        }
        if let name = map["battleback2Name"] as? String, !name.isEmpty {
            refs.pictures.insert("battlebacks2/\(name)")
            note("img/battlebacks2/\(name)", "\(label) battleback")
        }
        // The events array is sparse (null entries) — cast each
        // element on its own, so one null doesn't drop the map.
        guard let events = map["events"] as? [Any] else { return }
        for event in events {
            guard let event = event as? [String: Any],
                  let pages = event["pages"] as? [[String: Any]] else { continue }
            for page in pages {
                guard let list = page["list"] as? [[String: Any]] else { continue }
                collectFromCommands(list, sitePrefix: label, into: &refs, sites: &sites)
            }
        }
    }

    /// One event command list. Only the codes that name a
    /// picture or a sound are read; everything else is skipped.
    private static func collectFromCommands(_ list: [[String: Any]], sitePrefix: String, into refs: inout References, sites: inout [String: Set<String>]) {
        for command in list {
            guard let code = command["code"] as? Int,
                  let params = command["parameters"] as? [Any] else { continue }
            switch code {
            case 231: // Show Picture: params[1] is the picture name.
                if params.count > 1, let name = params[1] as? String, !name.isEmpty {
                    refs.pictures.insert("pictures/\(name)")
                    sites["img/pictures/\(name)", default: []].insert("\(sitePrefix) Show Picture")
                }
            case 241, 245, 249, 250: // Play BGM / BGS / ME / SE.
                let dir = code == 241 ? "bgm" : code == 245 ? "bgs" : code == 249 ? "me" : "se"
                let kind = code == 241 ? "Play BGM" : code == 245 ? "Play BGS" : code == 249 ? "Play ME" : "Play SE"
                if let entry = params.first as? [String: Any],
                   let name = entry["name"] as? String, !name.isEmpty {
                    refs.audio.insert("\(dir)/\(name)")
                    sites["audio/\(dir)/\(name)", default: []].insert("\(sitePrefix) \(kind)")
                }
            default:
                continue
            }
        }
    }

    /// The referenced names (as "dir/name") with no file on disk
    /// under any loadable extension. Returned as display paths
    /// ("img/pictures/Foo") so the detail row can name the
    /// sample without guessing an extension.
    private static func missingNames(
        _ refs: Set<String>, dir: String, extensions: [String], root: URL
    ) -> Set<String> {
        let fm = FileManager.default
        var missing: Set<String> = []
        for ref in refs {
            var found = false
            for ext in extensions {
                let url = root
                    .appendingPathComponent(dir)
                    .appendingPathComponent(ref)
                    .appendingPathExtension(ext)
                if fm.fileExists(atPath: url.path) { found = true; break }
            }
            if !found { missing.insert("\(dir)/\(ref)") }
        }
        return missing
    }

    // MARK: - Audio encryption (check 3)

    /// Encrypted audio files still on disk under audio/:
    /// .rpgmvo (MV) and .ogg_ / .m4a_ (MZ). Pure count — the
    /// flag comparison is the mismatch check below.
    private static func countEncryptedAudio(in root: URL) -> Int {
        let fm = FileManager.default
        let audioDir = root.appendingPathComponent("audio")
        guard let enumerator = fm.enumerator(
            at: audioDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return 0 }
        var count = 0
        for case let url as URL in enumerator {
            let ext = url.pathExtension.lowercased()
            if ext == "rpgmvo" || ext == "ogg_" || ext == "m4a_" { count += 1 }
        }
        return count
    }

    /// Mismatch is either direction: the flag says encrypted
    /// but no encrypted audio is on disk (plain audio flagged
    /// encrypted — the "Header is wrong" class; the engine is
    /// tolerant since build 91, but it is still reported), or
    /// encrypted audio is on disk while the flag is off or
    /// absent (the engine would never decrypt it). Pure, so the
    /// harness can mirror it exactly.
    static func audioEncryptionMismatch(flag: Bool?, encryptedCount: Int) -> Bool {
        if flag == true { return encryptedCount == 0 }
        return encryptedCount > 0
    }

    // MARK: - Movies (check 4)

    /// Every file under movies/, with its format. mp4 plays;
    /// VP8 and VP9 WebM convert to mp4 at import (build 94 —
    /// VP9 used to be unplayable, now the converter handles
    /// it); anything else is "unknown codec" — never guessed.
    /// The list is small (a game has a handful of movies at
    /// most), so the report keeps it whole.
    private static func listMovies(in root: URL) -> [GameHealthReport.Movie] {
        let fm = FileManager.default
        let moviesDir = root.appendingPathComponent("movies")
        guard let files = try? fm.contentsOfDirectory(
            at: moviesDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return [] }
        var result: [GameHealthReport.Movie] = []
        for url in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            let ext = url.pathExtension.lowercased()
            let format: GameHealthReport.MovieFormat
            switch ext {
            case "mp4", "m4v":
                format = .mp4
            case "webm":
                format = webmCodec(of: url)
            default:
                format = .unknown
            }
            result.append(GameHealthReport.Movie(name: url.lastPathComponent, format: format))
        }
        return result
    }

    /// VP8 vs VP9 from the WebM header: the Tracks header at the
    /// front of the file carries the CodecID string ("V_VP8" or
    /// "V_VP9"). A plain byte search of the first 64 KB is
    /// enough — the string is short ASCII in the header, and
    /// the first occurrence wins. Neither string found means
    /// the codec cannot be determined: .unknown, never a guess.
    /// Pure on the bytes, so the harness can mirror it exactly.
    static func webmCodec(of url: URL) -> GameHealthReport.MovieFormat {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .unknown }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: webmHeaderBytes), !data.isEmpty else { return .unknown }
        return webmCodec(of: data)
    }

    static func webmCodec(of data: Data) -> GameHealthReport.MovieFormat {
        let vp8 = Data("V_VP8".utf8)
        let vp9 = Data("V_VP9".utf8)
        let i8 = data.range(of: vp8)
        let i9 = data.range(of: vp9)
        switch (i8, i9) {
        case (.some(let a), .some(let b)):
            return a.lowerBound <= b.lowerBound ? .vp8 : .vp9
        case (.some, .none):
            return .vp8
        case (.none, .some):
            return .vp9
        case (.none, .none):
            return .unknown
        }
    }

    // MARK: - Image counts (check 5)

    /// How many files are under a folder, recursively. 0 when
    /// the folder doesn't exist.
    private static func countFiles(under url: URL) -> Int {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return 0 }
        var count = 0
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: [.isDirectoryKey]),
                  values.isDirectory != true else { continue }
            count += 1
        }
        return count
    }

    /// Total image files and bytes under img/, recursively.
    private static func countImages(under url: URL) -> (count: Int, bytes: UInt64) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return (0, 0) }
        var count = 0
        var bytes: UInt64 = 0
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]),
                  values.isDirectory != true,
                  let size = values.fileSize else { continue }
            count += 1
            bytes += UInt64(size)
        }
        return (count, bytes)
    }
}

/// One health check's result, stored per game so the detail page
/// shows it without re-scanning. Small: counts and a 5-name
/// sample, never a wall of filenames.
struct GameHealthReport: Codable, Equatable {
    enum Status: String, Codable {
        case good
        case warnings
        case problems
    }

    enum MovieFormat: String, Codable {
        case mp4
        case vp8
        case vp9
        case unknown
    }

    struct Movie: Codable, Equatable {
        let name: String
        let format: MovieFormat
        /// mp4, VP8 WebM and VP9 WebM play — VP9 converts to
        /// mp4 at import (build 94); unknown does not.
        var playable: Bool { format == .mp4 || format == .vp8 || format == .vp9 }
    }

    var status: Status
    var checkedAt: Date
    // 1. Engine + boot.
    var engine: String
    var indexFound: Bool
    var bootMissing: [String]
    // 2. Missing referenced files (counts + 5-name sample).
    var referencedPictures: Int
    var missingPictures: Int
    var missingPictureSample: [String]
    /// Build 146: the FULL missing lists (the sample above is
    /// what the detail row shows) + per-name affects
    /// ("img/parallax/Foo" -> ["Map 386 parallax", ...]).
    /// Defaults keep old stored reports decodable.
    var missingPictureList: [String] = []
    var referencedAudio: Int
    var missingAudio: Int
    var missingAudioSample: [String]
    var missingAudioList: [String] = []
    var missingAffects: [String: [String]] = [:]
    // 3. Audio encryption.
    var encryptedAudioCount: Int
    var hasEncryptedAudioFlag: Bool?
    var audioEncryptionMismatch: Bool
    // 4. Movies.
    var movies: [Movie]
    // 5. OOM risk.
    var actionSeqFrames: Int
    var totalImages: Int
    var totalImageBytes: UInt64
    var oomRisk: Bool
    // 6. Plugins (counts only).
    var pluginsTotal: Int
    var pluginsOn: Int
    var pluginsFlagged: Int
    var pluginsAutoDisabled: Int

    var unplayableMovies: Int { movies.filter { !$0.playable && $0.format != .unknown }.count }
    var unknownMovies: Int { movies.filter { $0.format == .unknown }.count }
}

/// Per-game health sidecar, same pattern as
/// PluginCompatibilityStore: Documents/GameHealth/<folder>.json,
/// Codable, atomic write, never throws. A failure here must never
/// break the game or the detail page — load returns nil and the
/// page shows "Not checked yet".
enum GameHealthStore {
    private static var directory: URL {
        GameLibrary.documentsDirectory.appendingPathComponent("GameHealth")
    }

    private static func fileURL(for game: GameInfo) -> URL {
        directory.appendingPathComponent("\(game.folderName).json")
    }

    /// The stored report, if any. Nil when the game has never
    /// been checked (imported before build 93, or dropped in by
    /// hand) or the file can't be read.
    static func load(game: GameInfo) -> GameHealthReport? {
        guard let data = try? Data(contentsOf: fileURL(for: game)),
              let decoded = try? JSONDecoder().decode(GameHealthReport.self, from: data)
        else { return nil }
        return decoded
    }

    static func save(_ report: GameHealthReport, for game: GameInfo) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(report)
            try data.write(to: fileURL(for: game), options: .atomic)
        } catch {
            DebugLog.log("health: couldn't save report for \"\(game.folderName)\": \(error.localizedDescription)")
        }
    }

    /// Deleting a game clears its report too.
    static func clear(game: GameInfo) {
        try? FileManager.default.removeItem(at: fileURL(for: game))
    }
}
