import Foundation

/// Reads and edits a game's js/plugins.js so the user can turn
/// individual plugins on/off per game — without touching any other
/// game file.
///
/// plugins.js is JS, not JSON: `var $plugins = [ {...}, ... ];`.
/// The parser finds the array, splits it into top-level objects
/// (brace counting that respects string literals), and reads each
/// entry's name/description/status. A toggle is applied as a
/// surgical text edit — only the `"status": true/false` token inside
/// that one entry changes — so every other entry, its parameters,
/// its formatting and the file's order survive byte-for-byte.
///
/// Safety: nothing is written unless the user flips a toggle. On the
/// first edit for a game, the original file is saved as
/// js/plugins.js.bak (an existing backup is never overwritten).
/// Restoring the backup puts the original file back and deletes it.
struct PluginEntry: Identifiable {
    let id = UUID()
    let name: String
    let description: String
    var status: Bool
    /// Position of this entry's object in the $plugins array — used
    /// to find the same entry again when writing.
    let index: Int
    /// The entry's "parameters" object as string values (build 85:
    /// the keybind detector reads key parameters from here). [:]
    /// when the entry has no parameters or they can't be read —
    /// the name/status parsing above never depends on this.
    /// (No default here: the memberwise initializer does not
    /// accept a defaulted property passed explicitly.)
    let parameters: [String: String]
}

enum PluginLoadResult {
    case loaded([PluginEntry])
    case missing
    case unparseable
}

enum PluginManager {
    static let backupName = "plugins.js.bak"

    static func pluginsURL(for game: GameInfo) -> URL {
        game.rootURL.appendingPathComponent("js/plugins.js")
    }

    static func backupURL(for game: GameInfo) -> URL {
        game.rootURL.appendingPathComponent("js/\(backupName)")
    }

    static func backupExists(game: GameInfo) -> Bool {
        FileManager.default.fileExists(atPath: backupURL(for: game).path)
    }

    /// Load the plugin list. Missing file or unparseable content is
    /// reported, never a crash — the sheet shows "No plugins found".
    static func load(game: GameInfo) -> PluginLoadResult {
        guard let text = try? String(contentsOf: pluginsURL(for: game), encoding: .utf8) else {
            return .missing
        }
        guard let entries = parse(text) else { return .unparseable }
        return .loaded(entries)
    }

    /// Flip one plugin's status and write plugins.js back. Returns
    /// false (and writes nothing) if the file changed under us or
    /// the entry can't be found any more.
    static func setStatus(game: GameInfo, entry: PluginEntry, enabled: Bool) -> Bool {
        let url = pluginsURL(for: game)
        guard var text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        guard let array = arrayRange(in: text) else { return false }
        let objects = objectRanges(in: text, within: array)
        guard entry.index < objects.count else { return false }
        let objRange = objects[entry.index]
        let objText = String(text[objRange])
        // Sanity: the object at that index must still be the plugin
        // we think it is, or the file changed and we must not write.
        guard stringField("name", in: objText) == entry.name else { return false }
        let pattern = "\"status\"\\s*:\\s*(true|false)"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: objText, range: NSRange(objText.startIndex..., in: objText)),
              let valueRange = Range(match.range(at: 1), in: objText)
        else { return false }
        // Map the matched value back into the full file text.
        let offset = objText.distance(from: objText.startIndex, to: valueRange.lowerBound)
        let length = objText.distance(from: valueRange.lowerBound, to: valueRange.upperBound)
        let fullStart = text.index(objRange.lowerBound, offsetBy: offset)
        let fullEnd = text.index(fullStart, offsetBy: length)
        text.replaceSubrange(fullStart..<fullEnd, with: enabled ? "true" : "false")

        // Backup the original on first edit only.
        let backup = backupURL(for: game)
        if !FileManager.default.fileExists(atPath: backup.path) {
            try? FileManager.default.copyItem(at: url, to: backup)
        }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            return false
        }
        DebugLog.log("plugin \"\(entry.name)\" set to \(enabled ? "on" : "off") game=\"\(game.title)\"")
        return true
    }

    /// Flip several plugins' statuses in one read / one backup /
    /// one write (build 27: the compatibility scan can turn off
    /// several plugins at once). Each entry gets the same name
    /// sanity check as setStatus; one that fails it is skipped and
    /// the rest still flip. Returns the names that actually flipped.
    static func setStatuses(game: GameInfo, entries: [PluginEntry], enabled: Bool) -> [String] {
        let url = pluginsURL(for: game)
        guard var text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        guard let array = arrayRange(in: text) else { return [] }
        let objects = objectRanges(in: text, within: array)
        // Collect (range, replacement) pairs first, then apply them
        // from the end of the file backwards so earlier offsets
        // stay valid — "true"/"false" are different lengths.
        var edits: [(range: Range<String.Index>, text: String)] = []
        var flipped: [String] = []
        let pattern = "\"status\"\\s*:\\s*(true|false)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        for entry in entries {
            guard entry.index < objects.count else { continue }
            let objRange = objects[entry.index]
            let objText = String(text[objRange])
            guard stringField("name", in: objText) == entry.name else { continue }
            guard let match = regex.firstMatch(in: objText, range: NSRange(objText.startIndex..., in: objText)),
                  let valueRange = Range(match.range(at: 1), in: objText)
            else { continue }
            let offset = objText.distance(from: objText.startIndex, to: valueRange.lowerBound)
            let length = objText.distance(from: valueRange.lowerBound, to: valueRange.upperBound)
            let fullStart = text.index(objRange.lowerBound, offsetBy: offset)
            let fullEnd = text.index(fullStart, offsetBy: length)
            edits.append((range: fullStart..<fullEnd, text: enabled ? "true" : "false"))
            flipped.append(entry.name)
        }
        guard !edits.isEmpty else { return [] }
        for edit in edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            text.replaceSubrange(edit.range, with: edit.text)
        }

        // Backup the original on first edit only.
        let backup = backupURL(for: game)
        if !FileManager.default.fileExists(atPath: backup.path) {
            try? FileManager.default.copyItem(at: url, to: backup)
        }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            return []
        }
        for name in flipped {
            DebugLog.log("plugin \"\(name)\" set to \(enabled ? "on" : "off") game=\"\(game.title)\"")
        }
        return flipped
    }

    /// Restore plugins.js from the backup and delete the backup.
    /// Returns false when there is no backup.
    static func restoreBackup(game: GameInfo) -> Bool {
        let url = pluginsURL(for: game)
        let backup = backupURL(for: game)
        guard FileManager.default.fileExists(atPath: backup.path) else { return false }
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            try FileManager.default.copyItem(at: backup, to: url)
            try FileManager.default.removeItem(at: backup)
        } catch {
            return false
        }
        DebugLog.log("plugins.js restored from backup game=\"\(game.title)\"")
        return true
    }

    // MARK: - Parsing

    /// All entries in the $plugins array, in file order. Nil when
    /// the array can't be found at all.
    private static func parse(_ text: String) -> [PluginEntry]? {
        guard let array = arrayRange(in: text) else { return nil }
        var entries: [PluginEntry] = []
        for (index, objRange) in objectRanges(in: text, within: array).enumerated() {
            let obj = String(text[objRange])
            guard let name = stringField("name", in: obj), !name.isEmpty else { continue }
            entries.append(PluginEntry(
                name: name,
                description: stringField("description", in: obj) ?? "",
                status: boolField("status", in: obj) ?? true,
                index: index,
                parameters: parametersField(in: obj)
            ))
        }
        return entries
    }

    /// The `[...]` of `var $plugins = [...]`, string-aware so a
    /// bracket inside a string can't end the scan early.
    private static func arrayRange(in text: String) -> Range<String.Index>? {
        guard let marker = text.range(of: "var $plugins") else { return nil }
        guard let open = text[marker.upperBound...].firstIndex(of: "[") else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var i = open
        while i < text.endIndex {
            let ch = text[i]
            if inString {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inString = false }
            } else if ch == "\"" {
                inString = true
            } else if ch == "[" {
                depth += 1
            } else if ch == "]" {
                depth -= 1
                if depth == 0 { return open..<text.index(after: i) }
            }
            i = text.index(after: i)
        }
        return nil
    }

    /// Ranges of the top-level `{...}` objects inside `range`,
    /// string-aware so braces inside strings don't count.
    private static func objectRanges(in text: String, within range: Range<String.Index>) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var depth = 0
        var inString = false
        var escaped = false
        var start: String.Index?
        var i = range.lowerBound
        while i < range.upperBound {
            let ch = text[i]
            if inString {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inString = false }
            } else if ch == "\"" {
                inString = true
            } else if ch == "{" {
                if depth == 0 { start = i }
                depth += 1
            } else if ch == "}" {
                depth -= 1
                if depth == 0, let s = start {
                    ranges.append(s..<text.index(after: i))
                    start = nil
                }
            }
            i = text.index(after: i)
        }
        return ranges
    }

    /// `"key": "value"` — JSON-unescaped, so \" and \uXXXX in a
    /// description come back as real characters.
    private static func stringField(_ key: String, in object: String) -> String? {
        let pattern = "\"\(key)\"\\s*:\\s*\"((?:\\\\.|[^\"\\\\])*)\""
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: object, range: NSRange(object.startIndex..., in: object)),
              let valueRange = Range(match.range(at: 1), in: object)
        else { return nil }
        return jsonUnescape(String(object[valueRange]))
    }

    /// The entry's "parameters" object as string values (build 85).
    /// Only the parameters object itself is JSON-parsed — the rest
    /// of the entry is never touched — so a game whose entry text
    /// isn't valid JSON still yields its name/status, and the
    /// keybind detector just sees no parameters for that plugin.
    /// Values that aren't strings (a hand-edited number) come back
    /// as their plain text; nested objects are skipped — plugin
    /// parameters are strings in plugins.js, struct values included
    /// (they arrive JSON-encoded inside the string).
    private static func parametersField(in object: String) -> [String: String] {
        // The value after "parameters": must be an object — a
        // missing or non-object value means no parameters, not a
        // scan into the next entry's braces.
        guard let keyRange = object.range(of: "\"parameters\""),
              let colon = object[keyRange.upperBound...].firstIndex(of: ":") else {
            return [:]
        }
        var open = object.index(after: colon)
        while open < object.endIndex,
              object[open] == " " || object[open] == "\t" || object[open] == "\n" || object[open] == "\r" {
            open = object.index(after: open)
        }
        guard open < object.endIndex, object[open] == "{" else { return [:] }
        var depth = 0
        var inString = false
        var escaped = false
        var i = open
        var close: String.Index?
        while i < object.endIndex {
            let ch = object[i]
            if inString {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inString = false }
            } else if ch == "\"" {
                inString = true
            } else if ch == "{" {
                depth += 1
            } else if ch == "}" {
                depth -= 1
                if depth == 0 { close = i; break }
            }
            i = object.index(after: i)
        }
        guard let end = close,
              let data = String(object[open...end]).data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        var out: [String: String] = [:]
        for (key, value) in json {
            if let string = value as? String {
                out[key] = string
            } else if let number = value as? NSNumber {
                out[key] = number.stringValue
            }
        }
        return out
    }

    private static func boolField(_ key: String, in object: String) -> Bool? {
        let pattern = "\"\(key)\"\\s*:\\s*(true|false)"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: object, range: NSRange(object.startIndex..., in: object)),
              let valueRange = Range(match.range(at: 1), in: object)
        else { return nil }
        return object[valueRange] == "true"
    }

    private static func jsonUnescape(_ raw: String) -> String {
        let quoted = "\"" + raw + "\""
        if let data = quoted.data(using: .utf8),
           let value = try? JSONSerialization.jsonObject(with: data) as? String {
            return value
        }
        return raw
    }
}
