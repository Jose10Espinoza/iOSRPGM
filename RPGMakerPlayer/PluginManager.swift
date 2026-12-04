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
                index: index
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
