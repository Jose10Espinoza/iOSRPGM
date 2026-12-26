import Foundation

/// Build 147 — import-time game translation.
///
/// The extractor and the per-game store. This file is iOS-17-safe: it
/// never touches the Translation framework (that lives in
/// GameTranslationJob.swift, iOS 18+ only). Everything here is pure
/// JSON work over the game's own data files, so the harness can mirror
/// the rules exactly.
///
/// Layout: translated files live beside the originals in
/// `<gameRoot>/data-en/<same name>` (e.g. `data-en/Map001.json`).
/// Originals are NEVER written. The `data-en/` folder is inside the
/// game folder, so deleting the game deletes its translation, and an
/// update's folder swap discards it (the new version's data is
/// different — the scan re-runs after an update).
///
/// What is translated (same in MV and MZ):
///   - Event text: Show Text (101/401), Show Choices (102), Scrolling
///     Text (105/405), Change Name/Nickname/Profile (320/321/322).
///     Map events, common events, and troop battle-event pages all
///     use the same walker. Map displayName too.
///   - Database names/descriptions: Actors (name, nickname, profile),
///     Classes (name), Skills (name, description, message1, message2),
///     Items/Weapons/Armors (name, description), Enemies (name),
///     States (name, message1–4), Troops (name + battle-event lists),
///     System (gameTitle, terms.commands/basic/params/messages,
///     skillTypes, weaponTypes, armorTypes, elements, equipTypes),
///     MapInfos (name).
/// NOT translated: comments (108), script (355), plugin commands
/// (356), picture/audio names (231, 241, 245, 249, 250), plugin
/// params/notetags, images, audio.
///
/// Escape codes: a line with no escape codes is one translation unit
/// (the whole line, so context survives). A line WITH escapes is
/// split into literal/escape segments; only the literal segments are
/// translated and the escapes (`\V[1]`, `\C[2]`, `\N[1]`, `\G`, `\.`,
/// `\|`, `\!`, `\>`, `\<`, `\^`, `\\`, `\n<name>`) are kept verbatim,
/// then the line is reassembled. A literal segment only counts as
/// translatable when it contains CJK — English-only text is left
/// exactly as-is, never sent to the translator.
///
/// Dedupe: identical literal segments are translated once, globally,
/// and the same translation is applied to every occurrence — faster,
/// and a name always comes out the same way everywhere.
enum GameTranslationExtractor {

    // MARK: - JSON paths

    /// One step in a path into a parsed data file: a dictionary key
    /// or an array index. The extractor records the path of every
    /// string it collects, so the job can write the translation back
    /// to exactly the same place.
    enum JSONKey: Hashable {
        case key(String)
        case index(Int)
    }

    /// One string occurrence: the file (relative to the game root,
    /// e.g. "data/Map001.json"), its path inside that file, and the
    /// original text.
    struct CollectedString {
        let file: String
        let path: [JSONKey]
        let text: String
    }

    /// The read-only scan, run at import (and re-run after an
    /// update): how much translatable text this game has, in how
    /// many files, and what language it looks like. stringCount is
    /// the number of UNIQUE translatable segments — the same number
    /// the job uses as its progress total, so the count the import
    /// summary quotes is the count the Translate sheet works through.
    struct Scan {
        let stringCount: Int
        let fileCount: Int
        let detectedLanguage: String?
        var isNonEnglish: Bool { stringCount > 0 }
    }

    /// The translation plan: the unique translatable segments (in a
    /// stable sorted order, so a run is deterministic), the
    /// occurrences grouped by file, the files with translatable
    /// content, and the detected language. Built once by the scan
    /// and once by the job, from the same collect.
    struct Plan {
        /// Unique translatable segments, sorted.
        let pieces: [String]
        /// Occurrences grouped by file, in file order.
        let occurrencesByFile: [String: [CollectedString]]
        /// Files holding translatable text, sorted.
        let files: [String]
        let detectedLanguage: String?
    }

    /// One piece of a text line: a literal run (translatable when
    /// it contains CJK) or an escape code (never translated, kept
    /// verbatim).
    struct Segment {
        let text: String
        let isTranslatable: Bool
    }

    // MARK: - Collect

    /// Every string at a translatable path in the game's data
    /// files, including English-only ones (the plan filters to
    /// CJK pieces). Read-only. The data files are small (the maps
    /// are kilobytes each) — this is the same order of work as the
    /// health check's reference extraction over the same files.
    static func collect(from root: URL) -> [CollectedString] {
        var out: [CollectedString] = []
        let fm = FileManager.default
        let dataDir = root.appendingPathComponent("data")
        guard let entries = try? fm.contentsOfDirectory(
            at: dataDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return out }
        for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard url.pathExtension == "json" else { continue }
            let name = url.lastPathComponent
            guard name.hasPrefix("Map") || fixedDatabaseFiles.contains(name) else { continue }
            guard let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data, options: [.mutableContainers])
            else { continue }
            let file = "data/\(name)"
            if name.hasPrefix("Map") {
                guard let map = json as? [String: Any] else { continue }
                collectFromMap(map, file: file, into: &out)
            } else if name == "System.json" {
                guard let system = json as? [String: Any] else { continue }
                collectFromSystem(system, file: file, into: &out)
            } else if name == "CommonEvents.json" {
                guard let commons = json as? [Any] else { continue }
                for (i, entry) in commons.enumerated() {
                    guard let dict = entry as? [String: Any],
                          let list = dict["list"] as? [[String: Any]] else { continue }
                    collectFromCommands(list, file: file,
                                        base: [.index(i), .key("list")], into: &out)
                }
            } else if name == "Troops.json" {
                guard let troops = json as? [Any] else { continue }
                for (i, entry) in troops.enumerated() {
                    guard let troop = entry as? [String: Any] else { continue }
                    addString(troop, key: "name", file: file, base: [.index(i)], into: &out)
                    guard let pages = troop["pages"] as? [[String: Any]] else { continue }
                    for (pi, page) in pages.enumerated() {
                        guard let list = page["list"] as? [[String: Any]] else { continue }
                        collectFromCommands(list, file: file,
                                            base: [.index(i), .key("pages"), .index(pi), .key("list")],
                                            into: &out)
                    }
                }
            } else if let array = json as? [Any] {
                // Actors / Classes / Skills / Items / Weapons /
                // Armors / Enemies / States / MapInfos: arrays of
                // records. The field set depends on the file.
                let fields = databaseFields[name] ?? ["name"]
                for (i, entry) in array.enumerated() {
                    guard let record = entry as? [String: Any] else { continue }
                    for field in fields {
                        addString(record, key: field, file: file, base: [.index(i)], into: &out)
                    }
                }
            }
        }
        return out
    }

    /// Database files handled by the array branch above, and the
    /// fields translated in each. MapInfos only has a name; the
    /// rest are the display strings the player actually sees.
    private static let fixedDatabaseFiles: Set<String> = [
        "CommonEvents.json", "Actors.json", "Classes.json", "Skills.json",
        "Items.json", "Weapons.json", "Armors.json", "Enemies.json",
        "States.json", "Troops.json", "System.json", "MapInfos.json",
    ]

    private static let databaseFields: [String: [String]] = [
        "Actors.json": ["name", "nickname", "profile"],
        "Classes.json": ["name"],
        "Skills.json": ["name", "description", "message1", "message2"],
        "Items.json": ["name", "description"],
        "Weapons.json": ["name", "description"],
        "Armors.json": ["name", "description"],
        "Enemies.json": ["name"],
        "States.json": ["name", "message1", "message2", "message3", "message4"],
        "MapInfos.json": ["name"],
    ]

    /// Map displayName + every event page's command list. The
    /// events array is sparse (null entries) — each element is
    /// cast on its own, so one null never drops the map (same
    /// pattern as the health check).
    private static func collectFromMap(_ map: [String: Any], file: String, into out: inout [CollectedString]) {
        addString(map, key: "displayName", file: file, base: [], into: &out)
        guard let events = map["events"] as? [Any] else { return }
        for (ei, event) in events.enumerated() {
            guard let event = event as? [String: Any],
                  let pages = event["pages"] as? [[String: Any]] else { continue }
            for (pi, page) in pages.enumerated() {
                guard let list = page["list"] as? [[String: Any]] else { continue }
                collectFromCommands(list, file: file,
                                    base: [.key("events"), .index(ei), .key("pages"), .index(pi), .key("list")],
                                    into: &out)
            }
        }
    }

    /// System.json: the title, the menu terms, and the type/element
    /// name lists. currencyUnit is a symbol, not text — skipped.
    private static func collectFromSystem(_ system: [String: Any], file: String, into out: inout [CollectedString]) {
        addString(system, key: "gameTitle", file: file, base: [], into: &out)
        if let terms = system["terms"] as? [String: Any] {
            if let commands = terms["commands"] as? [String: Any] {
                for key in commands.keys.sorted() {
                    addString(commands, key: key, file: file,
                              base: [.key("terms"), .key("commands")], into: &out)
                }
            }
            if let messages = terms["messages"] as? [String: Any] {
                for key in messages.keys.sorted() {
                    addString(messages, key: key, file: file,
                              base: [.key("terms"), .key("messages")], into: &out)
                }
            }
            for listKey in ["basic", "params"] {
                if let list = terms[listKey] as? [Any] {
                    addStringArray(list, file: file,
                                   base: [.key("terms"), .key(listKey)], into: &out)
                }
            }
        }
        for listKey in ["skillTypes", "weaponTypes", "armorTypes", "elements", "equipTypes"] {
            if let list = system[listKey] as? [Any] {
                addStringArray(list, file: file, base: [.key(listKey)], into: &out)
            }
        }
    }

    /// One event command list. Only the codes that carry player-visible
    /// text are read; everything else (comments, script, plugin
    /// commands, picture/audio names, movement, transfers) is skipped.
    /// Codes are the same in MV and MZ.
    private static func collectFromCommands(_ list: [[String: Any]], file: String, base: [JSONKey], into out: inout [CollectedString]) {
        for (ci, command) in list.enumerated() {
            guard let code = command["code"] as? Int,
                  let params = command["parameters"] as? [Any] else { continue }
            let paramBase = base + [.index(ci), .key("parameters")]
            switch code {
            case 401, 405: // Show Text / Scrolling Text line.
                if let text = params.first as? String {
                    addText(file, path: paramBase + [.index(0)], text: text, into: &out)
                }
            case 102: // Show Choices: params[0] is the choices array.
                if let choices = params.first as? [Any] {
                    for (i, choice) in choices.enumerated() {
                        if let text = choice as? String {
                            addText(file, path: paramBase + [.index(0), .index(i)], text: text, into: &out)
                        }
                    }
                }
            case 320, 321, 322: // Change Name / Nickname / Profile.
                if params.count > 1, let text = params[1] as? String {
                    addText(file, path: paramBase + [.index(1)], text: text, into: &out)
                }
            default:
                continue
            }
        }
    }

    /// Record one string occurrence, at its exact path. Empty
    /// strings carry nothing to translate.
    private static func addText(_ file: String, path: [JSONKey], text: String, into out: inout [CollectedString]) {
        guard !text.isEmpty else { return }
        out.append(CollectedString(file: file, path: path, text: text))
    }

    private static func addString(_ dict: [String: Any], key: String, file: String, base: [JSONKey], into out: inout [CollectedString]) {
        guard let text = dict[key] as? String, !text.isEmpty else { return }
        out.append(CollectedString(file: file, path: base + [.key(key)], text: text))
    }

    private static func addStringArray(_ array: [Any], file: String, base: [JSONKey], into out: inout [CollectedString]) {
        for (i, item) in array.enumerated() {
            guard let text = item as? String, !text.isEmpty else { continue }
            out.append(CollectedString(file: file, path: base + [.index(i)], text: text))
        }
    }

    // MARK: - Segments (escape codes + CJK)

    /// Split a text line into literal/escape segments. The escape
    /// pattern matches a bracketed code first (`\V[1]`, `\C[2]`,
    /// `\N[1]`, `\I[5]`), then any backslash + one character
    /// (`\G`, `\.`, `\|`, `\!`, `\>`, `\<`, `\^`, `\\`, `\n`,
    /// `\{`, `\}`). Everything between matches is a literal run.
    /// A literal run is translatable only when it contains CJK.
    static func segment(_ line: String) -> [Segment] {
        let pattern = #"\\[A-Za-z]\[[^\]]*\]|\\."#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return [Segment(text: line, isTranslatable: containsCJK(line))]
        }
        let ns = line as NSString
        let matches = regex.matches(in: line, range: NSRange(location: 0, length: ns.length))
        var segments: [Segment] = []
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                let literal = ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                segments.append(Segment(text: literal, isTranslatable: containsCJK(literal)))
            }
            segments.append(Segment(text: ns.substring(with: match.range), isTranslatable: false))
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            let literal = ns.substring(from: cursor)
            segments.append(Segment(text: literal, isTranslatable: containsCJK(literal)))
        }
        if segments.isEmpty { segments.append(Segment(text: line, isTranslatable: containsCJK(line))) }
        return segments
    }

    /// Reassemble a line from its segments, replacing each
    /// translatable segment with its translation (falling back to
    /// the original segment when no translation is available, so
    /// text is never blanked out).
    static func reassemble(_ line: String, with translations: [String: String]) -> String {
        segment(line).map { segment in
            segment.isTranslatable ? (translations[segment.text] ?? segment.text) : segment.text
        }.joined()
    }

    /// True when the string contains CJK: Hiragana, Katakana,
    /// CJK ideographs (unified + Ext A + compatibility),
    /// Hangul (jamo + syllables), or fullwidth forms (a string of
    /// fullwidth Latin is still Japanese-formatted text).
    static func containsCJK(_ s: String) -> Bool {
        s.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x3040...0x309F).contains(v) // Hiragana
                || (0x30A0...0x30FF).contains(v) // Katakana
                || (0x3400...0x4DBF).contains(v) // CJK Ext A
                || (0x4E00...0x9FFF).contains(v) // CJK Unified
                || (0xF900...0xFAFF).contains(v) // CJK Compat Ideographs
                || (0x1100...0x11FF).contains(v) // Hangul Jamo
                || (0xAC00...0xD7AF).contains(v) // Hangul Syllables
                || (0xFF00...0xFFEF).contains(v) // Fullwidth forms
        }
    }

    /// The detected language, display-only. Kana only exists in
    /// Japanese, so any kana decides Japanese; else Hangul decides
    /// Korean; else Han decides Chinese. Nil when no CJK was found
    /// at all. The label is shown in the UI; the framework gets the
    /// BCP-47 identifier from `languageIdentifier(for:)` instead.
    static func detectedLanguageLabel(for collected: [CollectedString]) -> String? {
        var kana = 0, hangul = 0, han = 0
        for occurrence in collected {
            for scalar in occurrence.text.unicodeScalars {
                let v = scalar.value
                if (0x3040...0x309F).contains(v) || (0x30A0...0x30FF).contains(v) { kana += 1 }
                else if (0x1100...0x11FF).contains(v) || (0xAC00...0xD7AF).contains(v) { hangul += 1 }
                else if (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v) || (0xF900...0xFAFF).contains(v) { han += 1 }
            }
        }
        if kana > 0 { return "Japanese" }
        if hangul > 0 { return "Korean" }
        if han > 0 { return "Chinese" }
        return nil
    }

    /// The BCP-47 identifier for a detected-language label
    /// ("Japanese" → "ja", "Korean" → "ko", "Chinese" → "zh").
    /// Build 148: the Translation framework's prepareTranslation()
    /// cannot auto-detect from a nil source — it has no sample text
    /// and throws unableToIdentifyLanguage — so the configuration
    /// needs this concrete source. Nil for anything else (including
    /// a nil label); the caller falls back to a nil source in that
    /// case and the precise prepare error will name it.
    static func languageIdentifier(for label: String?) -> String? {
        switch label {
        case "Japanese": return "ja"
        case "Korean": return "ko"
        case "Chinese": return "zh"
        default: return nil
        }
    }

    // MARK: - Plan + scan

    /// Build the translation plan from the collected occurrences:
    /// the unique translatable segments (sorted, for a deterministic
    /// run), the occurrences grouped by file, the files holding
    /// translatable text, and the detected language.
    static func plan(from collected: [CollectedString]) -> Plan {
        var pieces = Set<String>()
        var filesWithText = Set<String>()
        var byFile: [String: [CollectedString]] = [:]
        for occurrence in collected {
            var hasTranslatable = false
            for segment in segment(occurrence.text) where segment.isTranslatable {
                pieces.insert(segment.text)
                hasTranslatable = true
            }
            if hasTranslatable {
                filesWithText.insert(occurrence.file)
                byFile[occurrence.file, default: []].append(occurrence)
            }
        }
        return Plan(
            pieces: pieces.sorted(),
            occurrencesByFile: byFile,
            files: filesWithText.sorted(),
            detectedLanguage: detectedLanguageLabel(for: collected)
        )
    }

    /// The import-time scan: collect, plan, and count. Read-only.
    static func scan(game: GameInfo) -> Scan {
        let collected = collect(from: game.rootURL)
        let plan = plan(from: collected)
        return Scan(stringCount: plan.pieces.count, fileCount: plan.files.count,
                    detectedLanguage: plan.detectedLanguage)
    }

    // MARK: - Write-back

    /// Load a data file as a mutable JSON structure (all nested
    /// containers mutable, so setValue can write into it). Nil
    /// when the file is missing or unparseable — the job treats
    /// that as a failed run, never a silent skip.
    static func loadMutableJSON(file: String, root: URL) -> Any? {
        let url = root.appendingPathComponent(file)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.mutableContainers])
    }

    /// Write a JSON structure back to a file, deterministically
    /// (sorted keys, pretty printed). Key order is irrelevant to
    /// the engine. Atomic, so a crash mid-write never leaves a
    /// half-written translated file.
    static func writeJSON(_ json: Any, to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic])
    }

    /// Set a string value at a path inside a mutable JSON
    /// structure (from loadMutableJSON). Returns false when the
    /// path does not resolve — the job treats that as a failed
    /// run, never a silent skip.
    static func setValue(_ value: String, at path: [JSONKey], in container: Any) -> Bool {
        guard let first = path.first else { return false }
        if path.count == 1 {
            switch first {
            case .key(let k):
                guard let dict = container as? NSMutableDictionary else { return false }
                dict[k] = value
                return true
            case .index(let i):
                guard let arr = container as? NSMutableArray, i < arr.count else { return false }
                arr[i] = value
                return true
            }
        }
        let rest = Array(path.dropFirst())
        switch first {
        case .key(let k):
            guard let dict = container as? NSMutableDictionary, let child = dict[k] else { return false }
            return setValue(value, at: rest, in: child)
        case .index(let i):
            guard let arr = container as? NSMutableArray, i < arr.count else { return false }
            return setValue(value, at: rest, in: arr[i])
        }
    }
}

/// Per-game translation state, same pattern as GameHealthStore:
/// Documents/GameTranslation/<folder>.json, Codable, atomic write,
/// never throws. A failure here must never break the game — load
/// returns nil and the game is treated as never scanned.
struct GameTranslationState: Codable {
    enum Status: String, Codable {
        case notScanned
        case scanned
        case translating
        case translated
        case failed
    }

    var status: Status = .notScanned
    /// Display label ("Japanese", "Korean", "Chinese"). Build 148:
    /// also the source for the Translation configuration, via
    /// `GameTranslationExtractor.languageIdentifier(for:)` — the
    /// framework's prepareTranslation() needs a concrete source.
    var detectedLanguage: String?
    /// Unique translatable segments found by the scan.
    var stringCount: Int = 0
    /// Files holding translatable text.
    var fileCount: Int = 0
    /// Segments actually translated (== stringCount on success).
    var translatedStrings: Int = 0
    /// The per-game toggle: play in English when a translation exists.
    var enabled: Bool = false
    var translatedAt: Date?
    var errorMessage: String?

    static let empty = GameTranslationState()
}

enum GameTranslationStore {
    private static var directory: URL {
        GameLibrary.documentsDirectory.appendingPathComponent("GameTranslation")
    }

    private static func fileURL(for game: GameInfo) -> URL {
        directory.appendingPathComponent("\(game.folderName).json")
    }

    /// The stored state, if any. Nil when the game has never been
    /// scanned (imported before build 147, or dropped in by hand)
    /// or the file can't be read.
    static func load(game: GameInfo) -> GameTranslationState? {
        guard let data = try? Data(contentsOf: fileURL(for: game)),
              let decoded = try? JSONDecoder().decode(GameTranslationState.self, from: data)
        else { return nil }
        return decoded
    }

    static func save(_ state: GameTranslationState, for game: GameInfo) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(state)
            try data.write(to: fileURL(for: game), options: .atomic)
        } catch {
            DebugLog.log("translation: couldn't save state for \"\(game.folderName)\": \(error.localizedDescription)")
        }
    }

    /// Deleting a game clears its translation state too (the
    /// data-en/ folder goes away with the game folder itself).
    static func clear(game: GameInfo) {
        try? FileManager.default.removeItem(at: fileURL(for: game))
    }

    /// The folder holding this game's translated data files.
    static func translationDirectory(for game: GameInfo) -> URL {
        game.rootURL.appendingPathComponent("data-en")
    }

    /// The translated file for a requested data/ path, if the
    /// request is a data file at all. The caller checks the file
    /// exists — a missing translated file means "serve the
    /// original", never an error.
    static func translatedURL(for relativePath: String, game: GameInfo) -> URL? {
        guard relativePath.hasPrefix("data/") else { return nil }
        let rest = String(relativePath.dropFirst("data/".count))
        guard !rest.isEmpty, !rest.contains("..") else { return nil }
        return translationDirectory(for: game).appendingPathComponent(rest)
    }

    /// Whether the English translation is switched on for this
    /// game: the toggle is on, the run completed, and the
    /// translated folder is actually on disk. Anything else
    /// means the originals play.
    static func isEnabled(for game: GameInfo) -> Bool {
        guard let state = load(game: game),
              state.enabled, state.status == .translated
        else { return false }
        return FileManager.default.fileExists(atPath: translationDirectory(for: game).path)
    }

    /// Set the per-game toggle. Only takes effect when a
    /// translation exists; the server reads it when the game
    /// next loads.
    static func setEnabled(_ enabled: Bool, for game: GameInfo) {
        var state = load(game: game) ?? .empty
        state.enabled = enabled
        save(state, for: game)
    }
}
