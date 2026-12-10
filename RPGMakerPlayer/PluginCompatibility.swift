import Foundation

/// Automatic plugin-compatibility check (build 27).
///
/// Two layers, both ending in auto-off WITH a report — never silent:
///
///   1. Import-time static scan (`PluginCompatibilityChecker.scanAndApply`):
///      reads every enabled plugin's JS source and flags desktop-only
///      APIs that cannot exist in the WebKit web view on iOS — Node.js
///      `require()` / `process` / `fs` / `os` / `path`, the NW.js `nw.*`
///      API, Greenworks/Steamworks, Discord Rich Presence, native
///      `.node` modules. A flagged plugin is turned off (the same
///      `status` flip the manual toggles use, with the same
///      `plugins.js.bak` safety backup) and the reason is stored, so
///      the Plugins manager can show it. Anything the scan is unsure
///      about is a "Review" finding instead: shown, left ON.
///   2. First-launch runtime detection (`PluginCrashRecorder` +
///      `applyCrashOffs`): the JS error capture already attributes
///      errors to their file (GameConsole / RPGConsoleHandler). An
///      error thrown by a plugin file DURING LOAD (while the page is
///      still loading, or within 5 s after it finished) is recorded;
///      when the session ends, that plugin is turned off and the
///      record keeps the REAL error text — so a broken plugin config
///      is labelled "crashed at load: <error>", never "incompatible
///      with iOS". (The SAO case: the four plugins Jose turned off
///      in build 14 throw JSON Parse errors because they JSON.parse
///      plain text — dead on PC too, not an iOS problem.)
///
/// The user can turn any auto-off plugin back on from the Plugins
/// manager. Doing so marks it `userOverridden`, and no later scan or
/// crash-off will turn it off again — the finding stays visible as
/// "you turned it back on", but the app respects the choice.
///
/// Build 37 — the scan FALSE-POSITIVELY flagged Yanfly plugins
/// (read from the evidence, not guessed): Yanfly's shared
/// `Yanfly.Util.displayError` helper — copy-pasted into
/// YEP_BattleAICore, YEP_BattleEngineCore and most other Yanfly
/// plugins — calls `require('nw.gui')` to open the dev tools, but
/// ONLY inside `if (Utils.isNwjs() && Utils.isOptionValid('test'))`.
/// On iOS that branch is unreachable dead code: the game never runs
/// under NW.js, so the require can never execute, throw, or break
/// boot. The scan flagged it anyway (the bare-`require(` rule —
/// the named-module rule can never fire on a real call, because
/// stripping removes the string literal) and at 05:15:24Z on
/// 2026-12-08 turned off 21 plugins, including YEP_BattleAICore
/// and YEP_BattleEngineCore; JB's boot code then called
/// `DataManager.processCoreAINotetags1`, which BattleAICore
/// defines, and the game died at boot. Turning BattleAICore back
/// on fixed the boot (Jose, 2026-12-07). The fix is in
/// `blankEnvironmentGuardedBlocks` below: code that can only run
/// under NW.js / Node is blanked before the rules see it, so a
/// guarded require no longer flags, while an unguarded one still
/// does. A fresh scan that finds nothing also clears a stale
/// incompatible/review record, so a plugin the fixed scan now
/// passes stops showing the old label.
///
/// Records live in Documents/PluginStatus/<folder>.json — outside the
/// game folder, next to Covers/ and Saves/. Restoring plugins.js from
/// backup clears them (the file is back to its original state).
/// Deleting a game clears them too. The scan never edits plugin code,
/// never deletes anything, and never fails an import: on any error it
/// logs and returns an empty report.

// MARK: - Records

enum CompatKind: String, Codable {
    /// Static scan found a desktop-only API. Auto-off.
    case incompatible
    /// The plugin's file threw an error during load. Auto-off.
    case crashed
    /// Uncertain — shown, left ON.
    case review
}

/// One plugin's compatibility state, keyed by plugin name in the
/// sidecar file.
struct PluginCompatRecord: Codable, Equatable {
    var kind: CompatKind
    /// The specific reason (desktop API used) or the real error text.
    var reason: String
    /// True when the app turned this plugin off (scan or crash).
    var autoDisabled: Bool
    /// True when the user turned it back on after an auto-off. The
    /// app never auto-offs it again.
    var userOverridden: Bool
    var updatedAt: Date
}

enum PluginCompatibilityStore {
    private static var directory: URL {
        GameLibrary.documentsDirectory.appendingPathComponent("PluginStatus")
    }

    private static func fileURL(for game: GameInfo) -> URL {
        directory.appendingPathComponent("\(game.folderName).json")
    }

    /// All stored records for a game, keyed by plugin name. Empty
    /// when the game has never been scanned or crashed.
    static func records(for game: GameInfo) -> [String: PluginCompatRecord] {
        guard let data = try? Data(contentsOf: fileURL(for: game)),
              let decoded = try? JSONDecoder().decode([String: PluginCompatRecord].self, from: data)
        else { return [:] }
        return decoded
    }

    /// Store one record (nil removes it). Never throws — a failure
    /// here must never break the game or the Plugins sheet.
    static func setRecord(_ record: PluginCompatRecord?, for plugin: String, game: GameInfo) {
        var all = records(for: game)
        if let record {
            all[plugin] = record
        } else {
            all.removeValue(forKey: plugin)
        }
        save(all, for: game)
    }

    /// The user turned a plugin back on after an auto-off: keep the
    /// finding visible, but never auto-off it again.
    static func markUserOverridden(game: GameInfo, plugin: String) {
        var all = records(for: game)
        guard var record = all[plugin] else { return }
        record.userOverridden = true
        record.autoDisabled = false
        record.updatedAt = Date()
        all[plugin] = record
        save(all, for: game)
    }

    /// The user turned a plugin off by hand: it is now plain "Off by
    /// you" — the auto-off record goes away with it.
    static func removeRecord(game: GameInfo, plugin: String) {
        setRecord(nil, for: plugin, game: game)
    }

    /// Restoring plugins.js puts the original file back, so the
    /// auto-off state is meaningless — clear it all.
    static func clear(game: GameInfo) {
        try? FileManager.default.removeItem(at: fileURL(for: game))
    }

    private static func save(_ records: [String: PluginCompatRecord], for game: GameInfo) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(records)
            try data.write(to: fileURL(for: game), options: .atomic)
        } catch {
            DebugLog.log("plugin compat: couldn't save records for \"\(game.folderName)\": \(error.localizedDescription)")
        }
    }
}

// MARK: - Scan report

struct PluginCompatFinding {
    let name: String
    let kind: CompatKind
    let reason: String
}

struct PluginCompatReport {
    /// Incompatible plugins that were ON and are now OFF.
    let disabled: [PluginCompatFinding]
    /// Left ON, but worth a look.
    let review: [PluginCompatFinding]

    var isEmpty: Bool { disabled.isEmpty && review.isEmpty }

    /// One short summary for the import alert, e.g.
    /// "2 plugins turned off (incompatible with iOS): Greenworks,
    /// Discord RPC. 1 to review: Network Plugin."
    var summaryText: String {
        var parts: [String] = []
        if !disabled.isEmpty {
            let names = disabled.map { $0.name }.joined(separator: ", ")
            parts.append("\(disabled.count) plugin\(disabled.count == 1 ? "" : "s") turned off (incompatible with iOS): \(names)")
        }
        if !review.isEmpty {
            let names = review.map { $0.name }.joined(separator: ", ")
            parts.append("\(review.count) to review: \(names)")
        }
        if parts.isEmpty { return "All plugins look compatible with iOS." }
        return "Plugin check: " + parts.joined(separator: ". ") + ". See Plugins for the reasons."
    }
}

// MARK: - Static scan

enum PluginCompatibilityChecker {

    // MARK: Rules

    /// One desktop-only pattern. `{1}` in the reason is replaced by
    /// regex capture group 1 when the pattern has one. Rules are
    /// tried in order — the first match is the reason shown, so the
    /// most specific rules come first.
    private struct IncompatibleRule {
        let pattern: String
        let options: NSRegularExpression.Options
        let reason: String
        /// True for the bare require() rule only: it must not fire
        /// on a plugin that defines its own require().
        let skipWhenOwnRequire: Bool
    }

    private static let incompatibleRules: [IncompatibleRule] = [
        // A native binary module — can only ever load on desktop.
        IncompatibleRule(
            pattern: #"require\s*\(\s*['"][^'"]*\.node['"]"#,
            options: [],
            reason: "Loads a native .node binary module — desktop only",
            skipWhenOwnRequire: false
        ),
        // Named desktop modules, loaded by name.
        IncompatibleRule(
            pattern: #"require\s*\(\s*['"](nw\.gui|electron|greenworks|discord-rpc)['"]"#,
            options: [],
            reason: "Loads the desktop '{1}' module — desktop only",
            skipWhenOwnRequire: false
        ),
        // Any Node.js require() call. Guarded below: a plugin that
        // defines its own require() is not flagged by this rule.
        IncompatibleRule(
            pattern: #"(?<![A-Za-z0-9_$.])require\s*\("#,
            options: [],
            reason: "Uses Node.js require() to load modules — desktop only",
            skipWhenOwnRequire: true
        ),
        IncompatibleRule(
            pattern: #"window\s*\.\s*require\b"#,
            options: [],
            reason: "Uses window.require — Node.js, desktop only",
            skipWhenOwnRequire: false
        ),
        IncompatibleRule(
            pattern: #"(?<![A-Za-z0-9_$.])process\s*\.\s*(env|platform|argv|exit|versions|cwd|execPath|version)\b"#,
            options: [],
            reason: "Uses the Node.js process global — desktop only",
            skipWhenOwnRequire: false
        ),
        IncompatibleRule(
            pattern: #"(?<![A-Za-z0-9_$.])nw\s*\.\s*(Window|App|gui|Menu|Shell|Clipboard|Screen)\b"#,
            options: [],
            reason: "Uses the NW.js API (nw.{1}) — desktop only",
            skipWhenOwnRequire: false
        ),
        IncompatibleRule(
            pattern: #"\bgreenworks\b"#,
            options: [.caseInsensitive],
            reason: "Uses Steamworks (Greenworks) — desktop only",
            skipWhenOwnRequire: false
        ),
        IncompatibleRule(
            pattern: #"\bsteamworks\b"#,
            options: [.caseInsensitive],
            reason: "Uses Steamworks — desktop only",
            skipWhenOwnRequire: false
        ),
        IncompatibleRule(
            pattern: #"discord-rpc|\bDiscordRPC\b"#,
            options: [],
            reason: "Uses Discord Rich Presence — desktop only",
            skipWhenOwnRequire: false
        ),
        IncompatibleRule(
            pattern: #"(?<![A-Za-z0-9_$.])child_process\b"#,
            options: [],
            reason: "Uses Node.js child processes — desktop only",
            skipWhenOwnRequire: false
        ),
        IncompatibleRule(
            pattern: #"(?<![A-Za-z0-9_$.])fs\s*\.\s*(readFile|writeFile|readFileSync|writeFileSync|existsSync|readdir|readdirSync|mkdir|mkdirSync|unlink|stat|statSync|createReadStream|createWriteStream|appendFile|appendFileSync|exists)\b"#,
            options: [],
            reason: "Uses Node.js file access (fs.{1}) — desktop only",
            skipWhenOwnRequire: false
        ),
        IncompatibleRule(
            pattern: #"(?<![A-Za-z0-9_$.])os\s*\.\s*(platform|homedir|tmpdir|userInfo|release|type|arch|cpus|freemem|totalmem)\b"#,
            options: [],
            reason: "Uses the Node.js os module — desktop only",
            skipWhenOwnRequire: false
        ),
        IncompatibleRule(
            pattern: #"(?<![A-Za-z0-9_$.])path\s*\.\s*(join|resolve|dirname|basename|extname)\b"#,
            options: [],
            reason: "Uses the Node.js path module — desktop only",
            skipWhenOwnRequire: false
        ),
        IncompatibleRule(
            pattern: #"(?<![A-Za-z0-9_$.])Buffer\s*\.\s*(from|alloc|concat)\b"#,
            options: [],
            reason: "Uses the Node.js Buffer API — desktop only",
            skipWhenOwnRequire: false
        ),
        IncompatibleRule(
            pattern: #"(?<![A-Za-z0-9_$.])__(dirname|filename)\b"#,
            options: [],
            reason: "Uses Node.js __{1} — desktop only",
            skipWhenOwnRequire: false
        ),
    ]

    /// A plugin that defines its own require() (a local function or
    /// variable) is not a Node plugin — the require rule must not
    /// fire on it. Checked against the stripped source.
    private static let localRequirePattern = try? NSRegularExpression(
        pattern: #"\b(function|var|let|const)\s+require\b|(?<![A-Za-z0-9_$.])require\s*=\s*function"#,
        options: []
    )

    private static let windowOpenPattern = try? NSRegularExpression(
        pattern: #"window\s*\.\s*open\s*\("#,
        options: []
    )

    private static let externalURLPattern = try? NSRegularExpression(
        pattern: #"https?://([A-Za-z0-9.\-]+)"#,
        options: []
    )

    private static let compiledRules: [(regex: NSRegularExpression, reason: String, skipWhenOwnRequire: Bool)] = {
        incompatibleRules.compactMap { rule in
            guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: rule.options) else {
                return nil
            }
            return (regex, rule.reason, rule.skipWhenOwnRequire)
        }
    }()

    // MARK: Source stripping

    /// Strip // and /* */ comments and '...' "..." `...` string
    /// literals, replacing each stripped character with a space (so
    /// token boundaries survive). A plugin that merely MENTIONS
    /// require('fs') in a comment or its help text must not be
    /// flagged — only code that actually calls it. With
    /// `keepStrings` the string contents survive (used for the
    /// external-URL review rule, which needs to see the URL).
    /// Template literals are treated as one string, including any
    /// ${...} inside them — a require() hidden in there is missed,
    /// which is the safe direction (a false negative, never a false
    /// positive). A regex literal containing /* is the same trade:
    /// the scan may stop early on that file, never mis-flag.
    private enum StripState {
        case code, lineComment, blockComment, single, double, template
    }

    static func strip(_ source: String, keepStrings: Bool) -> String {
        var out = ""
        out.reserveCapacity(source.count)
        var state: StripState = .code
        var i = source.startIndex
        while i < source.endIndex {
            let ch = source[i]
            let next = source.index(after: i) < source.endIndex ? source[source.index(after: i)] : nil
            switch state {
            case .code:
                if ch == "/" && next == "/" {
                    state = .lineComment
                    out.append("  ")
                    i = source.index(after: i)
                } else if ch == "/" && next == "*" {
                    state = .blockComment
                    out.append("  ")
                    i = source.index(after: i)
                } else if ch == "'" {
                    state = .single
                    out.append(keepStrings ? ch : " ")
                } else if ch == "\"" {
                    state = .double
                    out.append(keepStrings ? ch : " ")
                } else if ch == "`" {
                    state = .template
                    out.append(keepStrings ? ch : " ")
                } else {
                    out.append(ch)
                }
            case .lineComment:
                if ch == "\n" {
                    state = .code
                    out.append(ch)
                } else {
                    out.append(" ")
                }
            case .blockComment:
                if ch == "*" && next == "/" {
                    state = .code
                    out.append("  ")
                    i = source.index(after: i)
                } else if ch == "\n" {
                    out.append(ch)
                } else {
                    out.append(" ")
                }
            case .single:
                if ch == "\\" {
                    out.append(keepStrings ? ch : " ")
                    let j = source.index(after: i)
                    if j < source.endIndex {
                        out.append(keepStrings ? source[j] : " ")
                        i = j
                    }
                } else if ch == "'" {
                    state = .code
                    out.append(keepStrings ? ch : " ")
                } else if ch == "\n" {
                    // Unterminated string — bail back to code.
                    state = .code
                    out.append(ch)
                } else {
                    out.append(keepStrings ? ch : " ")
                }
            case .double:
                if ch == "\\" {
                    out.append(keepStrings ? ch : " ")
                    let j = source.index(after: i)
                    if j < source.endIndex {
                        out.append(keepStrings ? source[j] : " ")
                        i = j
                    }
                } else if ch == "\"" {
                    state = .code
                    out.append(keepStrings ? ch : " ")
                } else if ch == "\n" {
                    state = .code
                    out.append(ch)
                } else {
                    out.append(keepStrings ? ch : " ")
                }
            case .template:
                if ch == "\\" {
                    out.append(keepStrings ? ch : " ")
                    let j = source.index(after: i)
                    if j < source.endIndex {
                        out.append(keepStrings ? source[j] : " ")
                        i = j
                    }
                } else if ch == "`" {
                    state = .code
                    out.append(keepStrings ? ch : " ")
                } else if ch == "\n" {
                    out.append(ch)
                } else {
                    out.append(keepStrings ? ch : " ")
                }
            }
            i = source.index(after: i)
        }
        return out
    }

    // MARK: NW.js / Node-guarded blocks (build 37)

    /// Blank the bodies of `if` blocks whose condition can only be
    /// true under NW.js / Node — code that can never execute in the
    /// iOS web view — before the incompatible rules see it. The
    /// false positive that broke the game (see the header): Yanfly's
    /// `require('nw.gui')` dev-tools call, guarded by
    /// `Utils.isNwjs() && Utils.isOptionValid('test')`.
    ///
    /// A block is blanked when its condition contains `isNwjs`,
    /// `typeof require`, or `typeof nw`. Only the BODY is blanked,
    /// never the condition itself (a require in the condition still
    /// executes on iOS and still flags) and never an `else` branch
    /// (it runs precisely when the guard is false). Blanked
    /// characters become spaces, newlines kept, so line numbers for
    /// other matches survive. If the block cannot be parsed cleanly
    /// (unbalanced braces, no closing paren/semicolon within the
    /// bound), it is left alone — the safe direction: a possible
    /// false positive, never a false negative. Runs on the
    /// already-stripped code, so strings/comments cannot fake a
    /// guard (their contents are spaces by then).
    static func blankEnvironmentGuardedBlocks(_ code: String) -> String {
        var chars = Array(code)
        let n = chars.count
        func isIdentChar(_ c: Character) -> Bool {
            c.isLetter || c.isNumber || c == "_" || c == "$"
        }
        func isSpace(_ c: Character) -> Bool {
            c == " " || c == "\t" || c == "\n" || c == "\r"
        }
        var i = 0
        while i < n {
            guard chars[i] == "i", i + 1 < n, chars[i + 1] == "f" else { i += 1; continue }
            let beforeOK = i == 0 || !isIdentChar(chars[i - 1])
            let afterOK = i + 2 >= n || !isIdentChar(chars[i + 2])
            guard beforeOK && afterOK else { i += 1; continue }
            var j = i + 2
            while j < n && isSpace(chars[j]) { j += 1 }
            guard j < n, chars[j] == "(" else { i += 1; continue }
            var depth = 0
            var k = j
            var condEnd = -1
            while k < n && k - j < 1000 {
                if chars[k] == "(" { depth += 1 }
                else if chars[k] == ")" {
                    depth -= 1
                    if depth == 0 { condEnd = k; break }
                }
                k += 1
            }
            guard condEnd > 0 else { i += 1; continue }
            let cond = String(chars[(j + 1)..<condEnd])
            let guarded = cond.contains("isNwjs") || cond.contains("typeof require") || cond.contains("typeof nw")
            guard guarded else { i = condEnd + 1; continue }
            var m = condEnd + 1
            while m < n && isSpace(chars[m]) { m += 1 }
            if m < n && chars[m] == "{" {
                var bdepth = 0
                var p = m
                var blockEnd = -1
                while p < n {
                    if chars[p] == "{" { bdepth += 1 }
                    else if chars[p] == "}" {
                        bdepth -= 1
                        if bdepth == 0 { blockEnd = p; break }
                    }
                    p += 1
                }
                guard blockEnd > 0 else { i = m + 1; continue }
                for q in (m + 1)..<blockEnd where chars[q] != "\n" && chars[q] != "\r" {
                    chars[q] = " "
                }
                i = blockEnd + 1
            } else {
                var p = m
                var semi = -1
                while p < n && p - m < 500 {
                    if chars[p] == ";" { semi = p; break }
                    p += 1
                }
                guard semi > 0 else { i = m + 1; continue }
                for q in m...semi where chars[q] != "\n" && chars[q] != "\r" {
                    chars[q] = " "
                }
                i = semi + 1
            }
        }
        return String(chars)
    }

    // MARK: Findings for one plugin file

    /// The findings for one plugin's source: at most one
    /// incompatible reason (first matching rule wins) plus any
    /// review findings. Empty when the plugin looks clean.
    ///
    /// Build 37: the incompatible rules run on the code AFTER
    /// NW.js/Node-guarded blocks are blanked (see
    /// `blankEnvironmentGuardedBlocks`) — a require that can only
    /// execute on desktop is dead code on iOS and must not flag.
    /// Note the named-module rule above can only match a module
    /// name that survives stripping: a real `require('nw.gui')`
    /// call has its string literal stripped, so the bare-require
    /// rule is the one that fires on it — the blanking is what
    /// keeps a guarded call from reaching that rule.
    static func findings(for source: String, pluginName: String) -> [PluginCompatFinding] {
        let code = blankEnvironmentGuardedBlocks(strip(source, keepStrings: false))
        let range = NSRange(code.startIndex..., in: code)
        // The require() rule must not fire on a plugin that defines
        // its own require().
        let definesOwnRequire: Bool = {
            guard let regex = localRequirePattern else { return false }
            return regex.firstMatch(in: code, range: range) != nil
        }()
        for rule in compiledRules {
            // The bare require() rule must not fire on a plugin
            // that defines its own require().
            if rule.skipWhenOwnRequire && definesOwnRequire { continue }
            guard let match = rule.regex.firstMatch(in: code, range: range) else { continue }
            var reason = rule.reason
            if reason.contains("{1}"), match.numberOfRanges > 1,
               let groupRange = Range(match.range(at: 1), in: code) {
                reason = reason.replacingOccurrences(of: "{1}", with: String(code[groupRange]))
            }
            return [PluginCompatFinding(name: pluginName, kind: .incompatible, reason: reason)]
        }
        // No incompatible pattern — look for review-level notes.
        var findings: [PluginCompatFinding] = []
        let textWithStrings = strip(source, keepStrings: true)
        let textRange = NSRange(textWithStrings.startIndex..., in: textWithStrings)
        if let urlRegex = externalURLPattern {
            let matches = urlRegex.matches(in: textWithStrings, range: textRange)
            var hosts: [String] = []
            for match in matches where match.numberOfRanges > 1 {
                if let hostRange = Range(match.range(at: 1), in: textWithStrings) {
                    let host = String(textWithStrings[hostRange]).lowercased()
                    if host != "127.0.0.1" && host != "localhost" && !hosts.contains(host) {
                        hosts.append(host)
                    }
                }
            }
            if !hosts.isEmpty {
                let shown = hosts.prefix(3).joined(separator: ", ")
                findings.append(PluginCompatFinding(
                    name: pluginName, kind: .review,
                    reason: "Contacts \(shown) over the network — needs internet; the game still runs offline otherwise"
                ))
            }
        }
        if let openRegex = windowOpenPattern,
           openRegex.firstMatch(in: code, range: range) != nil {
            findings.append(PluginCompatFinding(
                name: pluginName, kind: .review,
                reason: "Opens pages with window.open — they open in Safari instead of in the game"
            ))
        }
        return findings
    }

    // MARK: Scan + apply

    /// Plugins among `candidates` whose code references `name` as
    /// a whole identifier — i.e. plugins that depend on the plugin
    /// called `name`. A plugin never depends on itself. Uses the
    /// code-only strip (comments and strings removed) so a mention
    /// in help text or a comment does not count, and a whole-
    /// identifier match so `TRP_CORE2` does not match `TRP_CORE`.
    /// The plugin file name is the dependency token: library
    /// plugins are referenced by their file name in dependent
    /// code (TRP_MapFilter calls `TRP_CORE.remove(...)`, YEP
    /// plugins call `Yanfly.*` — the token is the name as it
    /// appears in the dependent's source).
    private static func dependents(of name: String, among candidates: [(name: String, source: String)]) -> [String] {
        let escaped = NSRegularExpression.escapedPattern(for: name)
        guard let regex = try? NSRegularExpression(
            pattern: "(?<![A-Za-z0-9_$])" + escaped + "(?![A-Za-z0-9_$])",
            options: []
        ) else { return [] }
        return candidates.compactMap { candidate in
            guard candidate.name != name else { return nil }
            let code = strip(candidate.source, keepStrings: false)
            let range = NSRange(code.startIndex..., in: code)
            return regex.firstMatch(in: code, range: range) != nil ? candidate.name : nil
        }
    }

    /// Scan every ON plugin in a game and auto-off the incompatible
    /// ones. Only ON plugins are considered — one that is already
    /// off (by the user, or by an earlier scan) is left exactly as
    /// it is, so the SAO four Jose turned off in build 14 are never
    /// re-labelled by the scan. A plugin the user turned back on
    /// after an auto-off (`userOverridden`) is never turned off
    /// again; its finding is refreshed in place so the Plugins
    /// sheet still shows it. Never throws: on any failure it logs
    /// and returns an empty report, so the scan can never fail an
    /// import.
    static func scanAndApply(game: GameInfo) -> PluginCompatReport {
        let started = Date()
        guard case .loaded(let entries) = PluginManager.load(game: game) else {
            DebugLog.log("plugin compat: no plugins.js for \"\(game.folderName)\" — scan skipped")
            return PluginCompatReport(disabled: [], review: [])
        }
        let records = PluginCompatibilityStore.records(for: game)
        var toDisable: [PluginEntry] = []
        var disabledFindings: [PluginCompatFinding] = []
        var reviewFindings: [PluginCompatFinding] = []
        var checked = 0
        // Build 91: the sources of the ON plugins, kept for the
        // dependency protection below (a flagged plugin must not
        // be disabled out from under a plugin staying enabled
        // that references it).
        var sources: [String: String] = [:]
        for entry in entries where entry.status {
            guard let source = pluginSource(for: entry.name, game: game) else { continue }
            checked += 1
            sources[entry.name] = source
            let findings = findings(for: source, pluginName: entry.name)
            if findings.isEmpty,
               let existing = records[entry.name],
               existing.kind != .crashed {
                // Build 37: the fresh scan finds nothing, so a
                // scan-owned label (incompatible/review) is stale
                // — e.g. YEP_BattleAICore after the guarded-require
                // fix. Drop it so the Plugins sheet stops showing
                // the old reason. A crash record is never touched
                // by the scan: it is load history, not a scan
                // verdict.
                PluginCompatibilityStore.removeRecord(game: game, plugin: entry.name)
            }
            for finding in findings {
                switch finding.kind {
                case .incompatible:
                    if records[entry.name]?.userOverridden == true {
                        // Respect the user's choice — refresh the
                        // finding so the sheet still shows it, but
                        // never turn it off again.
                        PluginCompatibilityStore.setRecord(
                            PluginCompatRecord(
                                kind: .incompatible, reason: finding.reason,
                                autoDisabled: false, userOverridden: true, updatedAt: Date()
                            ),
                            for: entry.name, game: game
                        )
                    } else {
                        toDisable.append(entry)
                        disabledFindings.append(finding)
                    }
                case .review:
                    reviewFindings.append(finding)
                    PluginCompatibilityStore.setRecord(
                        PluginCompatRecord(
                            kind: .review, reason: finding.reason,
                            autoDisabled: false, userOverridden: false, updatedAt: Date()
                        ),
                        for: entry.name, game: game
                    )
                case .crashed:
                    break // The scan never writes crash records.
                }
            }
        }
        // Build 91: dependency protection. A flagged plugin that
        // a plugin STAYING enabled depends on must not be
        // disabled alone. The proven case: the scan auto-disabled
        // TRP_CORE (a shared library) while TRP_MapFilter,
        // TRP_SkitMZ and the rest of the TRP family stayed
        // enabled — TRP_MapFilter then threw
        // "TRP_CORE.remove is not a function" on the first scene
        // change, because the library never loaded. A dependency
        // is protected when any plugin that will remain enabled
        // references its name in code (whole identifier, code
        // only — a mention in help text does not count). If a
        // flagged plugin's dependents are ALL flagged too, they
        // are disabled together and the invariant still holds:
        // no dependent is ever left enabled with its dependency
        // off. A protected plugin is kept enabled with no record
        // (the next scan re-derives the same protection).
        if !toDisable.isEmpty {
            let remainingEnabled = entries.filter { entry in
                entry.status && !toDisable.contains(where: { $0.name == entry.name })
            }
            let remainingSources: [(name: String, source: String)] = remainingEnabled.compactMap { entry in
                guard let source = sources[entry.name] else { return nil }
                return (name: entry.name, source: source)
            }
            var protectedNames: [String] = []
            toDisable = toDisable.filter { entry in
                let deps = dependents(of: entry.name, among: remainingSources)
                guard !deps.isEmpty else { return true }
                let reason = disabledFindings.first(where: { $0.name == entry.name })?.reason ?? "incompatible with iOS"
                protectedNames.append(entry.name)
                DebugLog.log("plugin compat: \"\(entry.name)\" kept enabled — dependency of \(deps.joined(separator: ", ")) (would have been disabled: \(reason))")
                return false
            }
            if !protectedNames.isEmpty {
                disabledFindings = disabledFindings.filter { !protectedNames.contains($0.name) }
            }
        }
        // Build 91: repair already-broken dependencies. A plugin
        // the checker auto-disabled (record autoDisabled) whose
        // dependents are now enabled must be re-enabled —
        // otherwise the game crashes when a dependent calls into
        // the missing global. This repairs a game whose library
        // was auto-disabled before this build (TRP_CORE, with
        // TRP_MapFilter re-enabled afterwards), or whose
        // dependent was re-enabled after the scan. Only
        // checker-disabled plugins are re-enabled, never one the
        // user turned off (no autoDisabled record, or
        // userOverridden). The re-enabled plugin keeps no record
        // — the protection above keeps it enabled in future
        // scans, and if it genuinely crashes at load the
        // crash-off (with its dependency cascade) turns it and
        // its dependents off again.
        do {
            let onSources: [(name: String, source: String)] = sources.map { (name: $0.key, source: $0.value) }
            var toReEnable: [PluginEntry] = []
            for entry in entries where !entry.status {
                guard let record = records[entry.name], record.autoDisabled == true,
                      record.userOverridden != true else { continue }
                guard !dependents(of: entry.name, among: onSources).isEmpty else { continue }
                toReEnable.append(entry)
            }
            if !toReEnable.isEmpty {
                let reEnabled = PluginManager.setStatuses(game: game, entries: toReEnable, enabled: true)
                for entry in toReEnable where reEnabled.contains(entry.name) {
                    PluginCompatibilityStore.removeRecord(game: game, plugin: entry.name)
                    DebugLog.log("plugin compat: \"\(entry.name)\" re-enabled — a plugin staying enabled depends on it (it was auto-disabled before)")
                }
            }
        }
        // One batch flip: one read, one backup, one write.
        if !toDisable.isEmpty {
            let flipped = PluginManager.setStatuses(game: game, entries: toDisable, enabled: false)
            for finding in disabledFindings where flipped.contains(finding.name) {
                PluginCompatibilityStore.setRecord(
                    PluginCompatRecord(
                        kind: .incompatible, reason: finding.reason,
                        autoDisabled: true, userOverridden: false, updatedAt: Date()
                    ),
                    for: finding.name, game: game
                )
            }
            disabledFindings = disabledFindings.filter { flipped.contains($0.name) }
        }
        let seconds = String(format: "%.2f", Date().timeIntervalSince(started))
        DebugLog.log(
            "plugin compat scan game=\"\(game.folderName)\" checked=\(checked)"
            + " disabled=\(disabledFindings.count) review=\(reviewFindings.count) in \(seconds)s"
        )
        return PluginCompatReport(disabled: disabledFindings, review: reviewFindings)
    }

    /// Resolve a plugin entry's file: js/plugins/<name>.js, with a
    /// case-insensitive fallback for games whose files differ in
    /// case from the plugins.js entry. Also used by the build-85
    /// keybind detector (same resolution, one path).
    static func pluginSource(for name: String, game: GameInfo) -> String? {
        let pluginsDir = game.rootURL.appendingPathComponent("js/plugins")
        let base = name.hasSuffix(".js") ? String(name.dropLast(3)) : name
        let direct = pluginsDir.appendingPathComponent("\(base).js")
        if let text = try? String(contentsOf: direct, encoding: .utf8) {
            return text
        }
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: pluginsDir.path) else {
            return nil
        }
        for file in files where file.lowercased() == "\(base.lowercased()).js" {
            if let text = try? String(contentsOf: pluginsDir.appendingPathComponent(file), encoding: .utf8) {
                return text
            }
        }
        return nil
    }

    // MARK: Runtime crash-offs

    /// Turn off the plugins whose files threw during load, at the
    /// end of a session. Called from the player's onDisappear (never
    /// while the game is running — the game page is already gone).
    /// Only plugins that were ON are flipped; one that was already
    /// off, or one the user turned back on after an earlier
    /// auto-off, is left alone (the record's reason is still
    /// refreshed with the fresh error, so the sheet shows it).
    /// The record keeps the REAL error text — a broken config is
    /// labelled "crashed at load", never "incompatible with iOS".
    static func applyCrashOffs(game: GameInfo, crashes: [(file: String, message: String)]) {
        guard !crashes.isEmpty else { return }
        guard case .loaded(let entries) = PluginManager.load(game: game) else { return }
        let records = PluginCompatibilityStore.records(for: game)
        var toDisable: [(entry: PluginEntry, reason: String)] = []
        for crash in crashes {
            let name = crash.file.hasSuffix(".js") ? String(crash.file.dropLast(3)) : crash.file
            guard let entry = entries.first(where: {
                $0.name == name || $0.name.lowercased() == name.lowercased()
            }) else {
                DebugLog.log("plugin crash-off: no plugin named \"\(name)\" in plugins.js — skipped")
                continue
            }
            let reason = String(crash.message.prefix(200))
            if records[entry.name]?.userOverridden == true {
                PluginCompatibilityStore.setRecord(
                    PluginCompatRecord(
                        kind: .crashed, reason: reason,
                        autoDisabled: false, userOverridden: true, updatedAt: Date()
                    ),
                    for: entry.name, game: game
                )
                DebugLog.log("plugin crash-off: \"\(entry.name)\" crashed at load but was turned back on by the user — left on: \(reason)")
                continue
            }
            guard entry.status else { continue }
            toDisable.append((entry: entry, reason: reason))
        }
        guard !toDisable.isEmpty else { return }
        // Build 91: dependency cascade. A crashed plugin that
        // other enabled plugins depend on must not be disabled
        // alone — leaving a dependent enabled with its dependency
        // off guarantees a crash when the dependent calls into
        // the missing global (the TRP_CORE / TRP_MapFilter case:
        // TRP_MapFilter calls TRP_CORE.remove on scene change).
        // A crashed plugin genuinely must go off, so unlike the
        // scan (which KEEPS a flagged dependency) the dependents
        // go off WITH it. User-overridden dependents are
        // respected and never flipped by the checker.
        do {
            let disabledNames = Set(toDisable.map { $0.entry.name })
            let remainingSources: [(name: String, source: String)] = entries.compactMap { entry in
                guard entry.status, !disabledNames.contains(entry.name),
                      records[entry.name]?.userOverridden != true,
                      let source = pluginSource(for: entry.name, game: game) else { return nil }
                return (name: entry.name, source: source)
            }
            var cascade: [(entry: PluginEntry, reason: String)] = []
            for item in toDisable {
                for depName in dependents(of: item.entry.name, among: remainingSources) {
                    guard let depEntry = entries.first(where: { $0.name == depName }),
                          !toDisable.contains(where: { $0.entry.name == depName }),
                          !cascade.contains(where: { $0.entry.name == depName }) else { continue }
                    cascade.append((entry: depEntry, reason: "Depends on \"\(item.entry.name)\", which crashed at load and was turned off — it cannot run without it"))
                }
            }
            for item in cascade {
                toDisable.append(item)
                DebugLog.log("plugin crash-off: \"\(item.entry.name)\" turned off with its dependency: \(item.reason)")
            }
        }
        // Flip first, then record only what actually flipped — a
        // record must never claim a plugin is off when it is on.
        let flipped = PluginManager.setStatuses(game: game, entries: toDisable.map { $0.entry }, enabled: false)
        for item in toDisable where flipped.contains(item.entry.name) {
            PluginCompatibilityStore.setRecord(
                PluginCompatRecord(
                    kind: .crashed, reason: item.reason,
                    autoDisabled: true, userOverridden: false, updatedAt: Date()
                ),
                for: item.entry.name, game: game
            )
            DebugLog.log("plugin crash-off: \"\(item.entry.name)\" turned off after crashing at load: \(item.reason)")
        }
    }
}

// MARK: - Served plugins.js script repair (build 49)

/// Repair malformed script values in the SERVED `js/plugins.js`
/// (build 49, Issue 4). The game's own file is never touched —
/// the repair happens in memory, on the bytes the localhost
/// server hands the web view (see LocalGameServer).
///
/// The proven case: the game's Drill_WindowMenuButton custom
/// button "读档" (Load), parameter `菜单按钮-1`, stores its
/// script as `SceneManager.push(Scene_Load);"` — missing its
/// opening quote (the older backup has the correct
/// `"SceneManager.push(Scene_Load);"`). The plugin JSON.parses
/// the script string on click (Drill_WindowMenuButton.js:872),
/// and the unbalanced string throws a SyntaxError, so clicking
/// Load shows the red error screen instead of Scene_Load. The
/// live file's other 125 `执行的脚本` values are all valid JSON
/// strings — this is the only malformed one.
///
/// Repair rule (general, not one-button): inside a struct
/// parameter (a parameter value that parses as a JSON object),
/// any string value under a key containing "脚本" (script) that
/// is NOT already a valid JSON value gets one repair attempt —
/// prepend a quote, append a quote, or wrap in quotes, first
/// one that parses as a JSON string wins. A value that is
/// already valid JSON is never touched, and a value no repair
/// makes valid is left exactly as it is, so plain text can
/// never be corrupted by a repair. The re-serialised file is
/// `var $plugins = [...];` with the same plugins and statuses;
/// key order inside objects may change (JSONSerialization does
/// not preserve it) — the engine and the app's PluginManager
/// both read by key, so that is safe.
enum PluginScriptRepair {

    /// Repair the served plugins.js text. Returns the (possibly
    /// unchanged) text and a human-readable list of repairs
    /// made, e.g. `Drill_WindowMenuButton 菜单按钮-1 执行的脚本`.
    /// Never throws: on any failure the original text is
    /// returned with no repairs, so the game is never left
    /// without its plugins file.
    static func repair(pluginsJS: String) -> (text: String, repairs: [String]) {
        guard let arrayRange = pluginsArrayRange(in: pluginsJS) else {
            return (pluginsJS, [])
        }
        let arrayText = String(pluginsJS[arrayRange])
        guard let data = arrayText.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data),
              var plugins = parsed as? [[String: Any]] else {
            return (pluginsJS, [])
        }
        var repairs: [String] = []
        for pi in plugins.indices {
            guard var params = plugins[pi]["parameters"] as? [String: Any] else { continue }
            let pluginName = (plugins[pi]["name"] as? String) ?? "?"
            var changed = false
            for key in params.keys {
                guard let value = params[key] as? String,
                      let structData = value.data(using: .utf8),
                      let structParsed = try? JSONSerialization.jsonObject(with: structData),
                      var structDict = structParsed as? [String: Any] else { continue }
                var structChanged = false
                for skey in structDict.keys where skey.contains("脚本") {
                    guard let svalue = structDict[skey] as? String,
                          let fixed = repairedScriptValue(svalue) else { continue }
                    structDict[skey] = fixed
                    structChanged = true
                    repairs.append("\(pluginName) \(key) \(skey)")
                }
                guard structChanged,
                      let newStructData = try? JSONSerialization.data(withJSONObject: structDict),
                      let newStruct = String(data: newStructData, encoding: .utf8) else { continue }
                params[key] = newStruct
                changed = true
            }
            if changed { plugins[pi]["parameters"] = params }
        }
        guard !repairs.isEmpty,
              let outData = try? JSONSerialization.data(withJSONObject: plugins),
              var outText = String(data: outData, encoding: .utf8) else {
            return (pluginsJS, [])
        }
        // JSON is a subset of JS except for U+2028/U+2029 in
        // string literals — escape them so the served file is
        // valid JS even if a plugin name or parameter contains
        // one.
        outText = outText
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        let head = String(pluginsJS[..<arrayRange.lowerBound])
        let tail = String(pluginsJS[arrayRange.upperBound...])
        return (head + outText + tail, repairs)
    }

    /// The repair for one script value, or nil when it needs
    /// none / none is valid. Already-valid JSON is never
    /// touched; otherwise prepend, append, or wrap in quotes —
    /// first candidate that parses as a JSON string wins.
    static func repairedScriptValue(_ value: String) -> String? {
        if let data = value.data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: data, options: [.allowFragments])) != nil {
            return nil
        }
        for candidate in ["\"" + value, value + "\"", "\"" + value + "\""] {
            guard let data = candidate.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data, options: [.allowFragments]),
                  parsed is String else { continue }
            return candidate
        }
        return nil
    }
}

/// Build 62 — in-memory `plugins.js` param repair for the Drill
/// choice-button layer (Claude's fade-sprite occlusion fix).
/// The game's Drill_DialogChoiceButton styles 1, 3 and 4 put the
/// button group on the picture layer (`地图层级 = 图片层`), which
/// is created inside `Spriteset_Map.createPictures` — BEFORE
/// `createScreenSprites` adds `_fadeSprite` as the top child of
/// the Spriteset. After a Fadeout Screen (`$gameScreen.brightness()
/// == 0`) the fade sprite is fully black (opacity 255) and covers
/// the buttons, so the player sees only the question text (the
/// message window is Scene-level, above the Spriteset) and a black
/// screen. The fix moves the group to the top layer (`最顶层`):
/// `Scene_Map._drill_SenceTopArea`, a Scene-level child added after
/// `createAllWindows`, above the Spriteset entirely — above the
/// fade sprite and above the windows. Same technique as the
/// Load-button quote repair (build 49): the game's files on disk
/// are never touched; the repair happens on the served bytes only,
/// at the same point the server already patches plugins.js.
/// Only the three styles that use the picture layer are changed
/// (1, 3, 4); style 2 and style 10 are already on the upper layer
/// (or empty) and are left alone, as is every other parameter
/// (战斗层级, 图片层级, button images) and every other plugin.
/// Accepted side effect (per Claude): buttons draw above the
/// message window. Style 1 sits at screen centre (720,336), the
/// message window at the bottom, so overlap should be minimal.
/// Never throws: on any failure the original text is returned
/// with no repairs, so the game is never left without its
/// plugins file.
enum PluginLayerRepair {

    /// The Drill choice-button styles whose map layer is repaired.
    static let repairedStyleKeys = ["对话选项样式-1", "对话选项样式-3", "对话选项样式-4"]

    /// The layer the buttons are moved to (Scene-level top area).
    static let topLayer = "最顶层"

    /// The layer the buttons are moved from (Spriteset picture area).
    static let pictureLayer = "图片层"

    /// Repair the served plugins.js text. Returns the (possibly
    /// unchanged) text and a human-readable list of repairs made,
    /// e.g. `Drill_DialogChoiceButton 对话选项样式-1 地图层级 图片层→最顶层`.
    static func repair(pluginsJS: String) -> (text: String, repairs: [String]) {
        guard let arrayRange = pluginsArrayRange(in: pluginsJS) else {
            return (pluginsJS, [])
        }
        let arrayText = String(pluginsJS[arrayRange])
        guard let data = arrayText.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data),
              var plugins = parsed as? [[String: Any]] else {
            return (pluginsJS, [])
        }
        var repairs: [String] = []
        for pi in plugins.indices {
            guard (plugins[pi]["name"] as? String) == "Drill_DialogChoiceButton",
                  var params = plugins[pi]["parameters"] as? [String: Any] else { continue }
            let pluginName = "Drill_DialogChoiceButton"
            var changed = false
            for key in repairedStyleKeys {
                guard let value = params[key] as? String,
                      let structData = value.data(using: .utf8),
                      let structParsed = try? JSONSerialization.jsonObject(with: structData),
                      var structDict = structParsed as? [String: Any],
                      let layer = structDict["地图层级"] as? String,
                      layer == pictureLayer else { continue }
                structDict["地图层级"] = topLayer
                guard let newStructData = try? JSONSerialization.data(withJSONObject: structDict),
                      let newStruct = String(data: newStructData, encoding: .utf8) else { continue }
                params[key] = newStruct
                changed = true
                repairs.append("\(pluginName) \(key) 地图层级 \(pictureLayer)→\(topLayer)")
            }
            if changed { plugins[pi]["parameters"] = params }
        }
        guard !repairs.isEmpty,
              let outData = try? JSONSerialization.data(withJSONObject: plugins),
              var outText = String(data: outData, encoding: .utf8) else {
            return (pluginsJS, [])
        }
        // JSON is a subset of JS except for U+2028/U+2029 in
        // string literals — escape them so the served file is
        // valid JS even if a plugin name or parameter contains
        // one.
        outText = outText
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        let head = String(pluginsJS[..<arrayRange.lowerBound])
        let tail = String(pluginsJS[arrayRange.upperBound...])
        return (head + outText + tail, repairs)
    }
}

/// The range of the `[...]` array literal after
/// `var $plugins =` in the file text. String-aware: a `[`
/// or `]` inside a quoted string (or after a backslash
/// escape) does not count. Nil when the file has no such
/// array. Shared by PluginScriptRepair (build 49) and
/// PluginLayerRepair (build 62) — both patch the served
/// plugins.js in memory.
fileprivate func pluginsArrayRange(in text: String) -> Range<String.Index>? {
    guard let varRange = text.range(of: "var $plugins") else { return nil }
    guard let open = text[varRange.upperBound...].firstIndex(of: "[") else { return nil }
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
        } else {
            if ch == "\"" { inString = true }
            else if ch == "[" { depth += 1 }
            else if ch == "]" {
                depth -= 1
                if depth == 0 { return open..<text.index(after: i) }
            }
        }
        i = text.index(after: i)
    }
    return nil
}

// MARK: - Runtime crash recorder

/// Collects plugin-file errors that happen while the game is
/// loading. Owned by GamePlayer; the JS console handler calls
/// `record` for every error whose source is a js/plugins file, and
/// the player only keeps the ones inside the load window (the
/// handler's closure checks `loadWindowOpen` first). Deduped by
/// plugin file — the first error is the one that matters.
final class PluginCrashRecorder {
    private(set) var crashes: [(file: String, message: String)] = []

    func record(file: String, message: String) {
        guard !crashes.contains(where: { $0.file == file }) else { return }
        crashes.append((file: file, message: message))
        DebugLog.log("plugin load error: \(file) — \(String(message.prefix(200)))")
    }

    var isEmpty: Bool { crashes.isEmpty }
}
