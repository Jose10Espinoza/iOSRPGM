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
/// on fixed the boot (Jose, 2026-12-07). The build-37 fix blanked
/// environment-guarded blocks before the rules saw them; build 99
/// removed that blanking — the T2 classifier subsumes it (guards in
/// `if` bodies land in control frames). A fresh scan that finds nothing also clears a stale
/// incompatible/review record, so a plugin the fixed scan now
/// passes stops showing the old label.
///
/// Build 99 — the checker asked the wrong question, so it kept
/// producing new false positives (Claude, 2026-12-10,
/// `workspace/user/files/checker-redesign-everything.md`): it
/// asked "does this source text mention a desktop API?" when the
/// question that matters is "will executing this plugin's
/// load-time code throw on iOS?" A mention is not an execution.
/// The third false positive proved it: the scan auto-disabled
/// `EliMZ_Book` (the core library for all Eli plugins) because
/// its `nw.Window` calls sit inside helper methods
/// (`openDevTools`, `changeGameWindowPosition`) that are only
/// ever called from `if (Utils.isNwjs() ...)` blocks — the
/// build-37 blanking only covers `nw.*` directly inside an `if`
/// body, not guard-at-call-site — and the build-91 dependency
/// protection (file-name token) missed it because Eli plugins
/// depend on the shared `Eli` namespace, not the file name.
/// With the library off, `Eli.PluginManager` was undefined and
/// the first Eli plugin to load (`EliMZ_CharManager.js:779`,
/// `Eli.PluginManager.getPluginName()`) threw, so the game
/// never reached the title screen — and crash-off then blamed
/// the victim (CharManager) instead of the cause (Book).
/// Patching guard shapes one at a time cannot converge: the
/// vocabulary of guards is unbounded (ternary, `&&`, early
/// return, `try/catch`, lazy function, class method, ...).
///
/// The redesign (build 99) therefore replaces presence with
/// load-time execution:
///   * T2 auto-off only when a desktop global is evaluated
///     UNCONDITIONALLY AT LOAD TIME (`classifyHits` — a
///     brace-stack frame classifier ported from Claude's JS
///     prototype: not inside a non-IIFE function, class, or
///     control block; no `?`/`&&`/`||`/`typeof`/`isNwjs` on the
///     statement; no earlier `return`; identifier not locally
///     declared; clean parse). Everything else is T1 review
///     and stays ON. `fs`/`os`/`path` are T1 hints only (they
///     are redundant with the `require` they depend on, and
///     they match ordinary local identifiers); greenworks /
///     steamworks / discord must match a call or require, never
///     the mere word (an existence check is T1).
///   * Every record carries `checkerVersion` (the app build
///     number). The reconcile pass (`reconcile`, run at every
///     launch and at the start of every scan) re-judges a
///     static record written by an older checker version (R1)
///     and re-enables a crash-off victim whose missing member
///     path is now provided by an enabled plugin (R2, capped
///     at one retry per plugin+error), and revisits everything
///     a re-enabled cause caused (R3, `causedBy`). That is
///     what repairs a game the checker already broke, with no
///     hardcoded plugin names — and what makes the next false
///     positive self-healing on app update instead of
///     permanent.
/// A false positive (disabling a good plugin) breaks the game
/// silently and is hard to diagnose; a false negative (letting
/// a bad plugin through) is caught by crash-off at load. So
/// the checker is biased toward NOT disabling: uncertainty
/// means T1, never T2.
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
///
/// Build 99: `checkerVersion` is the app build number that wrote
/// the record (nil for records written before build 99 — those
/// are treated as older than any current version, so the reconcile
/// pass re-judges them). `causedBy` (R3) is the plugin whose
/// disable/crash caused this record, so undoing the cause can
/// revisit it. `r2Retries` (R2) counts how many times the
/// reconcile pass has re-enabled this plugin for its current
/// crash error — capped at one per (plugin, error). All three
/// are Optional so records written by older builds (which lack
/// the keys) still decode: the synthesized Codable conformance
/// uses decodeIfPresent for Optional properties.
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
    var checkerVersion: Int? = nil
    var causedBy: String? = nil
    var r2Retries: Int? = nil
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

    // MARK: Rules (build 99)

    /// Build 99: the checker version stamped on every record the
    /// scan or crash-off writes. It is the app build number: a
    /// record whose checkerVersion is older (or missing — written
    /// before build 99) is re-judged by the current classifier in
    /// the reconcile pass (R1).
    static let checkerVersion = AppBuildInfo.buildNumber

    /// One desktop-only pattern. `{1}` in the reason is replaced by
    /// regex capture group 1 when the pattern has one. Rules are
    /// tried in order — the first T2 hit is the reason shown, so
    /// the most specific rules come first.
    ///
    /// `tier` is the highest tier the rule can reach. `.loadTime`
    /// rules are T2 candidates: they auto-off only when the hit
    /// is unconditionally executed at load (see `classifyHits`).
    /// `.reviewOnly` rules (`fs`/`os`/`path`) can only ever be T1
    /// hints: they are redundant with the `require` they depend
    /// on, and they match ordinary local identifiers (a local
    /// array called `path` followed by `.join(',')`).
    private enum RuleTier { case loadTime, reviewOnly }

    private struct CheckerRule {
        let name: String
        let pattern: String
        let options: NSRegularExpression.Options
        let reason: String
        let tier: RuleTier
        /// True for the bare require() rule only: it must not fire
        /// on a plugin that defines its own require().
        let skipWhenOwnRequire: Bool
    }

    private static let checkerRules: [CheckerRule] = [
        // T2 candidates (true globals, evaluated at load).
        // A native binary module — can only ever load on desktop.
        CheckerRule(
            name: "require .node",
            pattern: #"require\s*\(\s*['"][^'"]*\.node['"]"#,
            options: [],
            reason: "Loads a native .node binary module — desktop only",
            tier: .loadTime,
            skipWhenOwnRequire: false
        ),
        // Named desktop modules, loaded by name.
        CheckerRule(
            name: "named module",
            pattern: #"require\s*\(\s*['"](nw\.gui|electron|greenworks|discord-rpc)['"]"#,
            options: [],
            reason: "Loads the desktop '{1}' module — desktop only",
            tier: .loadTime,
            skipWhenOwnRequire: false
        ),
        // Any Node.js require() call. Guarded below: a plugin that
        // defines its own require() is not flagged by this rule.
        CheckerRule(
            name: "bare require",
            pattern: #"(?<![A-Za-z0-9_$.])require\s*\("#,
            options: [],
            reason: "Uses Node.js require() to load modules — desktop only",
            tier: .loadTime,
            skipWhenOwnRequire: true
        ),
        CheckerRule(
            name: "window.require",
            pattern: #"window\s*\.\s*require\b"#,
            options: [],
            reason: "Uses window.require — Node.js, desktop only",
            tier: .loadTime,
            skipWhenOwnRequire: false
        ),
        CheckerRule(
            name: "process.*",
            pattern: #"(?<![A-Za-z0-9_$.])process\s*\.\s*(env|platform|argv|exit|versions|cwd|execPath|version)\b"#,
            options: [],
            reason: "Uses the Node.js process global — desktop only",
            tier: .loadTime,
            skipWhenOwnRequire: false
        ),
        CheckerRule(
            name: "nw.*",
            pattern: #"(?<![A-Za-z0-9_$.])nw\s*\.\s*(Window|App|gui|Menu|Shell|Clipboard|Screen)\b"#,
            options: [],
            reason: "Uses the NW.js API (nw.{1}) — desktop only",
            tier: .loadTime,
            skipWhenOwnRequire: false
        ),
        // Build 99: greenworks / steamworks / discord must match
        // a call or require, never the mere word. The bare-word
        // alternative is kept so a bare unguarded use
        // (`var x = greenworks;` at load) is still a hit — but
        // the classifier demotes an existence check (`typeof
        // greenworks !== 'undefined'`) to T1 via condition 4
        // (typeof on the statement), so the mere word in a guard
        // never auto-offs. `require('greenworks')` is caught by
        // the require alternative (and by the bare-require rule).
        CheckerRule(
            name: "greenworks",
            pattern: #"require\s*\(\s*['"]greenworks['"]|(?<![A-Za-z0-9_$.])greenworks\b"#,
            options: [.caseInsensitive],
            reason: "Uses Steamworks (Greenworks) — desktop only",
            tier: .loadTime,
            skipWhenOwnRequire: false
        ),
        CheckerRule(
            name: "steamworks",
            pattern: #"require\s*\(\s*['"]steamworks['"]|(?<![A-Za-z0-9_$.])steamworks\b"#,
            options: [.caseInsensitive],
            reason: "Uses Steamworks — desktop only",
            tier: .loadTime,
            skipWhenOwnRequire: false
        ),
        CheckerRule(
            name: "discord",
            pattern: #"require\s*\(\s*['"]discord-rpc['"]|discord-rpc|(?<![A-Za-z0-9_$.])DiscordRPC\b"#,
            options: [],
            reason: "Uses Discord Rich Presence — desktop only",
            tier: .loadTime,
            skipWhenOwnRequire: false
        ),
        CheckerRule(
            name: "child_process",
            pattern: #"(?<![A-Za-z0-9_$.])child_process\b"#,
            options: [],
            reason: "Uses Node.js child processes — desktop only",
            tier: .loadTime,
            skipWhenOwnRequire: false
        ),
        CheckerRule(
            name: "Buffer.*",
            pattern: #"(?<![A-Za-z0-9_$.])Buffer\s*\.\s*(from|alloc|concat)\b"#,
            options: [],
            reason: "Uses the Node.js Buffer API — desktop only",
            tier: .loadTime,
            skipWhenOwnRequire: false
        ),
        CheckerRule(
            name: "__dirname",
            pattern: #"(?<![A-Za-z0-9_$.])__(dirname|filename)\b"#,
            options: [],
            reason: "Uses Node.js __{1} — desktop only",
            tier: .loadTime,
            skipWhenOwnRequire: false
        ),
        // T1 hints only (never auto-off). See the RuleTier doc.
        CheckerRule(
            name: "fs.*",
            pattern: #"(?<![A-Za-z0-9_$.])fs\s*\.\s*(readFile|writeFile|readFileSync|writeFileSync|existsSync|readdir|readdirSync|mkdir|mkdirSync|unlink|stat|statSync|createReadStream|createWriteStream|appendFile|appendFileSync|exists)\b"#,
            options: [],
            reason: "Uses Node.js file access (fs.{1}) — desktop only",
            tier: .reviewOnly,
            skipWhenOwnRequire: false
        ),
        CheckerRule(
            name: "os.*",
            pattern: #"(?<![A-Za-z0-9_$.])os\s*\.\s*(platform|homedir|tmpdir|userInfo|release|type|arch|cpus|freemem|totalmem)\b"#,
            options: [],
            reason: "Uses the Node.js os module — desktop only",
            tier: .reviewOnly,
            skipWhenOwnRequire: false
        ),
        CheckerRule(
            name: "path.*",
            pattern: #"(?<![A-Za-z0-9_$.])path\s*\.\s*(join|resolve|dirname|basename|extname)\b"#,
            options: [],
            reason: "Uses the Node.js path module — desktop only",
            tier: .reviewOnly,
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

    private static let compiledCheckerRules: [(rule: CheckerRule, regex: NSRegularExpression)] = {
        checkerRules.compactMap { rule in
            guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: rule.options) else {
                return nil
            }
            return (rule, regex)
        }
    }()

    /// `class` header test for the frame scanner: the 120 chars
    /// before a `{` end with `class ...` and no `{`, `}` or `;`
    /// since the `class` keyword.
    private static let classHeaderPattern = try? NSRegularExpression(
        pattern: #"\bclass\b[^{};]*$"#,
        options: []
    )

    /// IIFE tail test for the frame scanner: after a function
    /// frame's closing `}`, an immediate call — `)(`, `(`, or
    /// `.call(` / `.apply(`.
    private static let iifeTailPattern = try? NSRegularExpression(
        pattern: #"^\s*\)?\s*(\(|\.\s*(call|apply)\s*\()"#,
        options: []
    )

    /// Top-level declarations for the R2 provider set:
    /// `var/let/const/function/class NAME`.
    private static let declarationPattern = try? NSRegularExpression(
        pattern: #"\b(?:var|let|const|function|class)\s+([A-Za-z_$][A-Za-z0-9_$]*)"#,
        options: []
    )

    /// Plain assignments for the R2 provider set: a dotted path
    /// followed by `=`. The lookbehind keeps the match on the
    /// full path (`A.B`, not just `B` after the dot) and keeps
    /// it off comparisons and compound assignments; the
    /// lookahead keeps it off `==`, `===` and `=>`.
    private static let assignmentPattern = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_$.=!<>+\-*/%&|^?:])([A-Za-z_$][A-Za-z0-9_$]*(?:\.[A-Za-z_$][A-Za-z0-9_$]*)*)\s*=(?![=>])"#,
        options: []
    )

    /// All locally-declared identifiers in the stripped source
    /// (`var/let/const/function/class NAME`), for the classifier's
    /// condition 6 (a locally-declared identifier is not the Node
    /// global of the same name).
    private static let localDeclarationPattern = try? NSRegularExpression(
        pattern: #"\b(?:var|let|const|function|class)\s+([A-Za-z_$][A-Za-z0-9_$]*)"#,
        options: []
    )

    /// R2 error parsing (Claude 4.4/4.5): the missing variable or
    /// member path a crash error names.
    private static let cantFindVariablePattern = try? NSRegularExpression(
        pattern: #"Can't find variable: ([A-Za-z_$][A-Za-z0-9_$]*)"#,
        options: []
    )
    private static let evaluatingPattern = try? NSRegularExpression(
        pattern: #"evaluating '([^']+)'"#,
        options: []
    )
    private static let isNotAFunctionPattern = try? NSRegularExpression(
        pattern: #"([A-Za-z_$][A-Za-z0-9_$]*(?:\.[A-Za-z_$][A-Za-z0-9_$]*)*) is not (?:a function|an object|a constructor)"#,
        options: []
    )
    private static let memberPathPattern = try? NSRegularExpression(
        pattern: #"^[A-Za-z_$][A-Za-z0-9_$]*(?:\.[A-Za-z_$][A-Za-z0-9_$]*)*$"#,
        options: []
    )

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

    /// Same as `strip`, plus whether the stripper ended in code
    /// state. Build 99, classifier condition 7: a file whose
    /// strip ends inside a comment or string (unterminated) has
    /// an untrustworthy token stream, so the whole plugin is T1,
    /// never T2 — uncertainty means do not disable.
    static func stripWithEndState(_ source: String, keepStrings: Bool) -> (code: String, endedInCode: Bool) {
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
        return (out, state == .code)
    }

    static func strip(_ source: String, keepStrings: Bool) -> String {
        stripWithEndState(source, keepStrings: keepStrings).code
    }

    // MARK: Load-time classifier (build 99)

    /// One `{...}` frame in the stripped source, classified by
    /// what opens it. Ported from Claude's JS prototype
    /// (loadtime.js) in
    /// `workspace/user/files/checker-redesign-everything.md`.
    private enum FrameKind { case function, `class`, control, object, block }

    private struct CodeFrame {
        var start: Int // index of '{'
        var end: Int   // index of matching '}', or source end if unclosed
        var kind: FrameKind
        var isIIFE: Bool
    }

    /// One desktop-API occurrence, classified by whether it runs
    /// unconditionally at plugin load (T2) or is deferred /
    /// conditional (T1, review only).
    private struct ClassifiedHit {
        let ruleName: String
        let reason: String
        let line: Int
        let isLoadTime: Bool
        let why: String
    }

    /// Scan the stripped source for `{...}` frames. One pass with
    /// a brace stack; each `{` is classified by the token before
    /// it. Returns the frames and whether the braces balanced (an
    /// unclosed `{` or a stray `}` makes the parse unclean —
    /// build 99 condition 7, the whole plugin is then T1, never
    /// T2). Unclosed frames run to the end of the source.
    private static func scanFrames(_ chars: [Character]) -> (frames: [CodeFrame], balanced: Bool) {
        let n = chars.count
        func isIdentChar(_ c: Character) -> Bool {
            c.isLetter || c.isNumber || c == "_" || c == "$"
        }
        func isSpace(_ c: Character) -> Bool {
            c == " " || c == "\t" || c == "\n" || c == "\r"
        }
        func prevToken(_ i: Int) -> Int {
            var j = i - 1
            while j >= 0 && isSpace(chars[j]) { j -= 1 }
            return j
        }
        var stack: [CodeFrame] = []
        var out: [CodeFrame] = []
        var balanced = true
        var i = 0
        while i < n {
            let ch = chars[i]
            if ch == "{" {
                let j = prevToken(i)
                var kind: FrameKind = .block
                if j >= 1 && chars[j] == ">" && chars[j - 1] == "=" {
                    kind = .function // arrow function
                } else if j >= 0 && chars[j] == ")" {
                    // Find the matching '(' for this ')', then the
                    // word before it: `function` -> function,
                    // `if`/`for`/etc. -> control, an identifier ->
                    // method shorthand (a function).
                    var depth = 0
                    var k = j
                    var openParen = -1
                    while k >= 0 {
                        if chars[k] == ")" { depth += 1 }
                        else if chars[k] == "(" {
                            depth -= 1
                            if depth == 0 { openParen = k; break }
                        }
                        k -= 1
                    }
                    if openParen >= 0 {
                        var h = openParen - 1
                        while h >= 0 && isSpace(chars[h]) { h -= 1 }
                        var e = h
                        while e >= 0 && isIdentChar(chars[e]) { e -= 1 }
                        let word = e + 1 <= h ? String(chars[(e + 1)...h]) : ""
                        if word == "function" { kind = .function }
                        else if ["if", "for", "while", "switch", "catch", "with"].contains(word) { kind = .control }
                        else if word.isEmpty { kind = .block }
                        else { kind = .function }
                    }
                } else if j >= 0 && isIdentChar(chars[j]) {
                    // A word before the brace: `else` / `try` /
                    // `finally` / `do` -> control; `class X` ->
                    // class; anything else -> block.
                    var e = j
                    while e >= 0 && isIdentChar(chars[e]) { e -= 1 }
                    let w = String(chars[(e + 1)...j])
                    if ["else", "try", "finally", "do"].contains(w) {
                        kind = .control
                    } else {
                        let headStart = max(0, i - 120)
                        let head = String(chars[headStart..<i])
                        kind = isClassHeader(head) ? .class : .block
                    }
                } else if j >= 0 && (chars[j] == "," || chars[j] == "=" || chars[j] == "(" || chars[j] == ":" || chars[j] == "[" || chars[j] == "r") {
                    kind = .object
                }
                stack.append(CodeFrame(start: i, end: n, kind: kind, isIIFE: false))
            } else if ch == "}" {
                if var f = stack.popLast() {
                    f.end = i
                    out.append(f)
                } else {
                    balanced = false // stray '}' with no opener
                }
            }
            i += 1
        }
        if !stack.isEmpty { balanced = false }
        for f in stack { out.append(f) }
        // IIFE detection: a function frame whose closing '}' is
        // followed by ')(' or '(' or ').call(' / ').apply('.
        // IIFE bodies run at load, so a hit inside one is a
        // load-time hit unless another condition demotes it.
        for idx in out.indices where out[idx].kind == .function {
            let tailStart = out[idx].end + 1
            guard tailStart < n else { continue }
            let tailEnd = min(n, tailStart + 40)
            let tail = String(chars[tailStart..<tailEnd])
            if isIIFETail(tail) { out[idx].isIIFE = true }
        }
        return (out, balanced)
    }

    /// `class` header test for the frame scanner: the 120 chars
    /// before a `{` end with `class ...` and no `{`, `}` or `;`
    /// since the `class` keyword.
    static func isClassHeader(_ head: String) -> Bool {
        guard let regex = classHeaderPattern else { return false }
        let range = NSRange(head.startIndex..., in: head)
        return regex.firstMatch(in: head, range: range) != nil
    }

    /// IIFE tail test for the frame scanner: after a function
    /// frame's closing `}`, an immediate call — `)(`, `(`, or
    /// `.call(` / `.apply(`.
    static func isIIFETail(_ tail: String) -> Bool {
        guard let regex = iifeTailPattern else { return false }
        let range = NSRange(tail.startIndex..., in: tail)
        return regex.firstMatch(in: tail, range: range) != nil
    }

    /// The T2 enclosure test (Claude 4.2, conditions 1–3): the
    /// position runs unconditionally at load when no enclosing
    /// frame is a non-IIFE function, a class, or a control block.
    private static func hasLoadTimeEnclosure(_ pos: Int, frames: [CodeFrame]) -> Bool {
        for f in frames where f.start < pos && f.end > pos {
            if f.kind == .function && !f.isIIFE { return false }
            if f.kind == .class { return false }
            if f.kind == .control { return false }
        }
        return true
    }

    /// True when a declaration at the position is a file-level
    /// global: no enclosing function frame at all (a `var`
    /// inside a function is local to it, not a global the next
    /// plugin can use), no class, no control block.
    private static func isFileLevelDeclaration(_ pos: Int, frames: [CodeFrame]) -> Bool {
        for f in frames where f.start < pos && f.end > pos {
            if f.kind == .function { return false }
            if f.kind == .class { return false }
            if f.kind == .control { return false }
        }
        return true
    }

    /// All identifiers declared with `var`/`let`/`const`/
    /// `function`/`class` in the stripped source (classifier
    /// condition 6: a locally-declared identifier is not the
    /// Node global of the same name).
    static func locallyDeclaredIdentifiers(in code: String) -> Set<String> {
        guard let regex = localDeclarationPattern else { return [] }
        var out: Set<String> = []
        for m in regex.matches(in: code, range: NSRange(code.startIndex..., in: code)) {
            guard m.numberOfRanges > 1, let g = Range(m.range(at: 1), in: code) else { continue }
            out.insert(String(code[g]))
        }
        return out
    }

    /// The leading identifier of a match's text, if it starts
    /// with one (`process` for `process.platform`, `nw` for
    /// `nw.Window`, `require` for `require(`). Nil when the
    /// match starts with anything else.
    static func leadingIdentifier(of text: String) -> String? {
        var out = ""
        for (idx, ch) in text.enumerated() {
            let isIdentStart = (ch >= "A" && ch <= "Z") || (ch >= "a" && ch <= "z") || ch == "_" || ch == "$"
            let isIdentChar = isIdentStart || (ch >= "0" && ch <= "9")
            guard idx == 0 ? isIdentStart : isIdentChar else { break }
            out.append(ch)
        }
        return out.isEmpty ? nil : out
    }

    /// A UTF-16 NSRange's start as a character offset in `code`
    /// (NSRange is UTF-16 based; plugin code is mostly ASCII,
    /// but the conversion keeps it correct for any Unicode).
    static func charOffset(of nsRange: NSRange, in code: String) -> Int? {
        guard let range = Range(nsRange, in: code) else { return nil }
        return code.distance(from: code.startIndex, to: range.lowerBound)
    }

    /// The T2 test for one hit position (Claude 4.2): the hit is
    /// load-time-unconditional only when the enclosure test
    /// passes (conditions 1–3), the statement has no conditional
    /// operator or guard before the hit (condition 4), no
    /// `return` appears earlier in the same function frame
    /// (condition 5), and the parse was clean (condition 7).
    /// Returns whether it is load-time and a human-readable
    /// reason for the T1 wording. Anything unusual falls into
    /// T1: uncertainty means do not disable.
    private static func classifyPosition(_ pos: Int, chars: [Character], frames: [CodeFrame], cleanParse: Bool) -> (isLoadTime: Bool, why: String) {
        guard cleanParse else { return (false, "parse not clean — left on") }
        let enclosing = frames.filter { $0.start < pos && $0.end > pos }.sorted { $0.start < $1.start }
        for f in enclosing {
            if f.kind == .function && !f.isIIFE { return (false, "inside a function — runs only when called") }
            if f.kind == .class { return (false, "inside a class — runs only when used") }
            if f.kind == .control { return (false, "inside a conditional/control block") }
        }
        // Statement-level conditionals: ternary, &&, ||, typeof,
        // isNwjs on the same statement (possibly multi-line).
        var s = pos
        while s > 0 && !(chars[s - 1] == ";" || chars[s - 1] == "{" || chars[s - 1] == "}" || chars[s - 1] == "\n") { s -= 1 }
        var stmtStart = s
        while stmtStart > 0 && !(chars[stmtStart - 1] == ";" || chars[stmtStart - 1] == "{" || chars[stmtStart - 1] == "}") { stmtStart -= 1 }
        let stmt = String(chars[stmtStart..<pos])
        if stmt.contains("?") || stmt.contains("&&") || stmt.contains("||")
            || stmt.range(of: #"\btypeof\b"#, options: .regularExpression) != nil
            || stmt.range(of: #"\bisNwjs\b"#, options: .regularExpression) != nil {
            return (false, "guarded by a conditional expression on the same statement")
        }
        // Early return in the same function frame: code after a
        // `return` in the same frame may never run. Nested
        // function bodies are blanked out of the prefix first,
        // so a `return` inside a nested function does not count.
        let innermostFn = enclosing.reversed().first(where: { $0.kind == .function })
        let from = innermostFn?.start ?? 0
        let nested = frames.filter { $0.kind == .function && $0.start > from && $0.end < pos && (innermostFn == nil || $0.end < innermostFn!.end) }
        var preChars = Array(chars[from..<pos])
        for nf in nested {
            let a = nf.start - from, b = nf.end - from
            guard a >= 0, b <= preChars.count, a < b else { continue }
            for k in a..<b { preChars[k] = " " }
        }
        let pre = String(preChars)
        if pre.range(of: #"\breturn\b"#, options: .regularExpression) != nil {
            return (false, "after an early return in the same function")
        }
        return (true, "unconditional at load")
    }

    /// Classify every desktop-API occurrence in a plugin's
    /// source. Returns the hits in rule order (the first T2 hit
    /// is the one the scan reports) and whether the parse was
    /// clean. A hit is T2 only when `classifyPosition` says it
    /// is load-time-unconditional; a `.reviewOnly` rule (fs/os/
    /// path) is always T1. Rules are tried in order, and matches
    /// are in position order within a rule.
    private static func classifyHits(in source: String) -> (hits: [ClassifiedHit], cleanParse: Bool) {
        let (code, endedInCode) = stripWithEndState(source, keepStrings: false)
        let chars = Array(code)
        let (frames, balanced) = scanFrames(chars)
        let cleanParse = balanced && endedInCode
        let definesOwnRequire: Bool = {
            guard let regex = localRequirePattern else { return false }
            return regex.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)) != nil
        }()
        let locallyDeclared = locallyDeclaredIdentifiers(in: code)
        var hits: [ClassifiedHit] = []
        for (rule, regex) in compiledCheckerRules {
            let matches = regex.matches(in: code, range: NSRange(code.startIndex..., in: code))
            for match in matches {
                guard let matchRange = Range(match.range, in: code),
                      let pos = charOffset(of: match.range, in: code) else { continue }
                let matchText = String(code[matchRange])
                // Condition 6: a locally-declared identifier is
                // not the Node global of the same name. (The
                // `require` identifier is exempt here: the
                // bare-require rule has its own ownRequire skip.)
                if let id = leadingIdentifier(of: matchText),
                   id != "require", locallyDeclared.contains(id) { continue }
                // The bare require() rule must not fire on a
                // plugin that defines its own require().
                if rule.skipWhenOwnRequire && definesOwnRequire { continue }
                let isLoadTime: Bool
                let why: String
                if rule.tier == .reviewOnly {
                    isLoadTime = false
                    why = "hint only — never auto-off"
                } else {
                    let classified = classifyPosition(pos, chars: chars, frames: frames, cleanParse: cleanParse)
                    isLoadTime = classified.isLoadTime
                    why = classified.why
                }
                var reason = rule.reason
                if reason.contains("{1}"), match.numberOfRanges > 1,
                   let groupRange = Range(match.range(at: 1), in: code) {
                    reason = reason.replacingOccurrences(of: "{1}", with: String(code[groupRange]))
                }
                let line = chars[..<pos].filter { $0 == "\n" }.count + 1
                hits.append(ClassifiedHit(ruleName: rule.name, reason: reason, line: line, isLoadTime: isLoadTime, why: why))
            }
        }
        return (hits, cleanParse)
    }

    // MARK: Provider set + error parsing (R2)

    /// The member paths a plugin defines at load time, at
    /// member-path granularity (Claude 4.4, edge 2 — used by the
    /// R2 stale-crash repair only in this build). `var X`,
    /// `function X`, `class X`, `X = ...`, `X.Y = ...`,
    /// `window.X = ...`. A definition counts only when it is
    /// load-time: declarations (`var`/`function`/`class`) must
    /// be file-level (a `var` inside a function is local to it,
    /// not a global the next plugin can use); assignments count
    /// when they are not inside a non-IIFE function, class, or
    /// control frame (an IIFE body runs at load). Every prefix
    /// of an assigned path is included — over-detection is the
    /// safe direction here: it only re-enables a victim, and a
    /// genuinely broken plugin crashes again and crash-off
    /// re-applies (capped by r2Retries).
    static func provides(in source: String) -> Set<String> {
        let (code, _) = stripWithEndState(source, keepStrings: false)
        let chars = Array(code)
        let (frames, _) = scanFrames(chars)
        var out: Set<String> = []
        func insertPath(_ path: String) {
            let parts = path.split(separator: ".").map(String.init)
            var prefix = ""
            for (idx, part) in parts.enumerated() {
                prefix = idx == 0 ? part : prefix + "." + part
                out.insert(prefix)
            }
        }
        // Declarations: file-level globals only.
        if let regex = declarationPattern {
            for m in regex.matches(in: code, range: NSRange(code.startIndex..., in: code)) {
                guard m.numberOfRanges > 1,
                      let g = Range(m.range(at: 1), in: code),
                      let pos = charOffset(of: m.range, in: code) else { continue }
                guard isFileLevelDeclaration(pos, frames: frames) else { continue }
                out.insert(String(code[g]))
            }
        }
        // Assignments: load-time enclosure.
        if let regex = assignmentPattern {
            for m in regex.matches(in: code, range: NSRange(code.startIndex..., in: code)) {
                guard m.numberOfRanges > 1,
                      let g = Range(m.range(at: 1), in: code),
                      let pos = charOffset(of: m.range, in: code) else { continue }
                guard hasLoadTimeEnclosure(pos, frames: frames) else { continue }
                let path = String(code[g])
                insertPath(path)
                // `window.X = ...` also provides `X` (a crash
                // error names the global, not the window
                // property).
                if path.hasPrefix("window.") {
                    insertPath(String(path.dropFirst("window.".count)))
                }
            }
        }
        return out
    }

    /// Parse a crash error into the missing variable or member
    /// path it names, if any. Covers the three forms Claude
    /// names: `ReferenceError: Can't find variable: X` → "X";
    /// `undefined is not an object (evaluating 'A.B.C')` → the
    /// receiver of the final access, "A.B" (for
    /// 'Eli.PluginManager.getPluginName' that is
    /// 'Eli.PluginManager' — the object whose method was
    /// called; requiring the full path would demand the method
    /// itself be provided, and requiring just the first segment
    /// would be the vacuous namespace-level rule the build-99
    /// plan was corrected for); `A.B is not a function` /
    /// `... is not an object` → "A.B". Nil when the error names
    /// no path (a SyntaxError, a JSON parse error, a null
    /// dereference on a local, ...).
    static func missingPath(from error: String) -> String? {
        if let regex = cantFindVariablePattern,
           let m = regex.firstMatch(in: error, range: NSRange(error.startIndex..., in: error)),
           m.numberOfRanges > 1, let g = Range(m.range(at: 1), in: error) {
            return String(error[g])
        }
        if let regex = evaluatingPattern,
           let m = regex.firstMatch(in: error, range: NSRange(error.startIndex..., in: error)),
           m.numberOfRanges > 1, let g = Range(m.range(at: 1), in: error) {
            let expr = String(error[g])
            guard let pathRegex = memberPathPattern,
                  pathRegex.firstMatch(in: expr, range: NSRange(expr.startIndex..., in: expr)) != nil else { return nil }
            let parts = expr.split(separator: ".").map(String.init)
            if parts.count > 1 { return parts.dropLast().joined(separator: ".") }
            return expr
        }
        if let regex = isNotAFunctionPattern,
           let m = regex.firstMatch(in: error, range: NSRange(error.startIndex..., in: error)),
           m.numberOfRanges > 1, let g = Range(m.range(at: 1), in: error) {
            let path = String(error[g])
            guard path != "undefined" else { return nil }
            return path
        }
        return nil
    }

    // MARK: Findings for one plugin file

    /// The findings for one plugin's source: at most one
    /// incompatible (T2) reason — the first load-time hit — plus
    /// any review (T1) findings. Empty when the plugin looks
    /// clean.
    ///
    /// Build 99: the incompatible rules run through the T2
    /// classifier (`classifyHits`), not through presence in the
    /// source — a desktop API that is never executed at load
    /// (inside a function, behind a conditional, inside a
    /// class, after an early return) is a review note and the
    /// plugin stays ON. The build-37 `if`-body blanking is gone:
    /// the classifier subsumes it (guards in `if` bodies land
    /// in control frames), and a call-graph heuristic was
    /// deliberately not added. Note the named-module rule can
    /// only match a module name that survives stripping: a real
    /// `require('nw.gui')` call has its string literal
    /// stripped, so the bare-require rule is the one that fires
    /// on it.
    static func findings(for source: String, pluginName: String) -> [PluginCompatFinding] {
        let classified = classifyHits(in: source)
        // T2: the first load-time-unconditional hit disables the
        // plugin (subject to the dependency protection in the
        // scan below).
        if let t2 = classified.hits.first(where: { $0.isLoadTime }) {
            return [PluginCompatFinding(name: pluginName, kind: .incompatible, reason: t2.reason)]
        }
        // T1: deferred/conditional hits are review notes — the
        // plugin stays ON. The first one is the reason shown,
        // with its line and why, so the Plugins sheet says what
        // was found and where.
        var findings: [PluginCompatFinding] = []
        if let t1 = classified.hits.first(where: { !$0.isLoadTime }) {
            findings.append(PluginCompatFinding(
                name: pluginName, kind: .review,
                reason: "\(t1.reason) — line \(t1.line), \(t1.why); left on for review"
            ))
        }
        // No desktop-API evidence — the existing review-level
        // notes (external URL, window.open).
        let code = strip(source, keepStrings: false)
        let range = NSRange(code.startIndex..., in: code)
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
    // MARK: Reconcile pass (build 99)

    /// The reconcile pass (Claude 4.5): run at every launch
    /// (`GamePlayer.init`) and at the start of every scan,
    /// before anything else. It undoes checker decisions the
    /// current checker would not make, so a false positive
    /// self-heals on app update instead of staying permanent —
    /// with no hardcoded plugin names.
    ///
    ///   R1 — versioned verdicts: a static (`incompatible`)
    ///     record written by an older checker version (or with
    ///     no version — pre-99 records have none) is re-judged
    ///     by the current classifier. If the plugin is no
    ///     longer T2, it is re-enabled and the record deleted.
    ///     If it is still T2, the record is re-stamped with
    ///     the current checker version so the next launch does
    ///     not re-judge it.
    ///   R2 — stale crash-offs: a `crashed` record whose error
    ///     parses to a missing variable/member path is
    ///     re-enabled when an enabled plugin now provides that
    ///     path — the victim crashed because its provider was
    ///     off, not because it is broken. Capped at one retry
    ///     per (plugin, error): `r2Retries` is kept in the
    ///     record and preserved across crash-off re-application
    ///     while the error is the same, so a genuinely broken
    ///     plugin cannot loop (it crashes again, crash-off
    ///     re-applies, and the next reconcile skips it).
    ///   R3 — causality: cascade and victim records carry
    ///     `causedBy` (the plugin whose disable/crash caused
    ///     them — set in `applyCrashOffs`). The pass runs up
    ///     to 3 rounds while any plugin was re-enabled, so
    ///     undoing a cause revisits everything it caused (a
    ///     chain A → B → C heals in successive rounds, because
    ///     each round re-loads entries and records).
    ///
    /// Only checker-disabled plugins are ever re-enabled
    /// (record `autoDisabled == true`, `userOverridden !=
    /// true`). A plugin the user turned off has no autoDisabled
    /// record and is never touched. Never throws: on any
    /// failure it logs and returns. Bounded: R1 reads only the
    /// sources of plugins with old-version records; the
    /// provider map (all ON plugins' sources) is built only
    /// when an R2 candidate exists.
    static func reconcile(game: GameInfo) {
        for _ in 0..<3 {
            guard case .loaded(let entries) = PluginManager.load(game: game) else { return }
            let records = PluginCompatibilityStore.records(for: game)
            var reEnabled: [(name: String, kind: CompatKind)] = []
            // R1: re-judge old-version static records.
            for entry in entries where !entry.status {
                guard let record = records[entry.name],
                      record.autoDisabled == true, record.userOverridden != true,
                      record.kind == .incompatible,
                      (record.checkerVersion ?? 0) < checkerVersion else { continue }
                guard let source = pluginSource(for: entry.name, game: game) else { continue }
                let f = findings(for: source, pluginName: entry.name)
                if f.contains(where: { $0.kind == .incompatible }) {
                    // Still T2 under the current classifier —
                    // keep it off, but stamp the current version
                    // so the next launch does not re-judge it.
                    var stamped = record
                    stamped.checkerVersion = checkerVersion
                    stamped.updatedAt = Date()
                    PluginCompatibilityStore.setRecord(stamped, for: entry.name, game: game)
                    DebugLog.log("plugin compat reconcile: \"\(entry.name)\" still incompatible under the current checker — left off")
                } else {
                    reEnabled.append((name: entry.name, kind: .incompatible))
                }
            }
            // R2: stale crash-offs whose missing path is now
            // provided by an enabled plugin. The provider map
            // is built only when a candidate exists.
            let hasR2Candidate = entries.contains { entry in
                guard let record = records[entry.name] else { return false }
                return !entry.status && record.autoDisabled == true
                    && record.userOverridden != true && record.kind == .crashed
                    && (record.r2Retries ?? 0) < 1
                    && missingPath(from: record.reason) != nil
            }
            var providesByPlugin: [String: Set<String>] = [:]
            if hasR2Candidate {
                for entry in entries where entry.status {
                    guard let source = pluginSource(for: entry.name, game: game) else { continue }
                    providesByPlugin[entry.name] = provides(in: source)
                }
            }
            for entry in entries where !entry.status {
                guard let record = records[entry.name],
                      record.autoDisabled == true, record.userOverridden != true,
                      record.kind == .crashed,
                      (record.r2Retries ?? 0) < 1,
                      let path = missingPath(from: record.reason),
                      !reEnabled.contains(where: { $0.name == entry.name }) else { continue }
                guard providesByPlugin.values.contains(where: { $0.contains(path) }) else { continue }
                reEnabled.append((name: entry.name, kind: .crashed))
            }
            // R3: revisit what a re-enabled cause caused. A
            // crashed record whose causedBy plugin is now ON
            // (re-enabled in this round, or turned back on by
            // the user) goes back on too — it only went off
            // because its cause was off.
            let reEnabledNames = Set(reEnabled.map { $0.name })
            for entry in entries where !entry.status {
                guard let record = records[entry.name],
                      record.autoDisabled == true, record.userOverridden != true,
                      record.kind == .crashed,
                      let cause = record.causedBy,
                      !reEnabled.contains(where: { $0.name == entry.name }) else { continue }
                let causeOn = entries.contains(where: { $0.name == cause && $0.status })
                    || reEnabledNames.contains(cause)
                guard causeOn else { continue }
                reEnabled.append((name: entry.name, kind: .crashed))
            }
            guard !reEnabled.isEmpty else { break }
            let toFlip = entries.filter { entry in
                reEnabled.contains(where: { $0.name == entry.name }) && !entry.status
            }
            let flipped = PluginManager.setStatuses(game: game, entries: toFlip, enabled: true)
            for name in flipped {
                guard let record = records[name] else { continue }
                if record.kind == .crashed {
                    // R2: keep the record (autoDisabled=false,
                    // r2Retries+1) so the retry cap survives a
                    // re-crash with the same error. The Plugins
                    // sheet shows nothing for an ON plugin with a
                    // non-userOverridden crashed record, so this
                    // is invisible; crash-off re-application with
                    // the same error preserves the count, and with
                    // a different error resets it.
                    var kept = record
                    kept.autoDisabled = false
                    kept.r2Retries = (record.r2Retries ?? 0) + 1
                    kept.updatedAt = Date()
                    PluginCompatibilityStore.setRecord(kept, for: name, game: game)
                } else {
                    // R1: the old verdict is gone — drop the
                    // record. The next scan re-derives it from
                    // the current classifier.
                    PluginCompatibilityStore.removeRecord(game: game, plugin: name)
                }
                DebugLog.log("plugin compat reconcile: \"\(name)\" re-enabled — checker decision no longer holds under the current checker (build \(checkerVersion))")
            }
        }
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
        // Build 99: reconcile first — undo checker decisions the
        // current checker would not make (re-enable a library the
        // old checker wrongly disabled) before judging anything
        // new. The scan below then reads the post-reconcile
        // entries and records.
        reconcile(game: game)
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
                        // never turn it off again. The existing
                        // record's r2Retries/causedBy are kept.
                        var refreshed = records[entry.name] ?? PluginCompatRecord(
                            kind: .incompatible, reason: finding.reason,
                            autoDisabled: false, userOverridden: true, updatedAt: Date()
                        )
                        refreshed.kind = .incompatible
                        refreshed.reason = finding.reason
                        refreshed.autoDisabled = false
                        refreshed.userOverridden = true
                        refreshed.checkerVersion = checkerVersion
                        refreshed.updatedAt = Date()
                        PluginCompatibilityStore.setRecord(refreshed, for: entry.name, game: game)
                    } else {
                        toDisable.append(entry)
                        disabledFindings.append(finding)
                    }
                case .review:
                    reviewFindings.append(finding)
                    PluginCompatibilityStore.setRecord(
                        PluginCompatRecord(
                            kind: .review, reason: finding.reason,
                            autoDisabled: false, userOverridden: false, updatedAt: Date(),
                            checkerVersion: checkerVersion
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
                        autoDisabled: true, userOverridden: false, updatedAt: Date(),
                        checkerVersion: checkerVersion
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
        // Build 99: providers re-enabled by the provider-first
        // check below, so a second victim naming the same path
        // in this call does not try to flip the same plugin
        // twice.
        var reEnabledProviders: Set<String> = []
        var toDisable: [(entry: PluginEntry, reason: String, causedBy: String?)] = []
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
                // Respect the user's choice — refresh the reason
                // so the sheet still shows the fresh error, but
                // never turn it off again. The existing record's
                // r2Retries/causedBy are kept.
                var refreshed = records[entry.name] ?? PluginCompatRecord(
                    kind: .crashed, reason: reason,
                    autoDisabled: false, userOverridden: true, updatedAt: Date()
                )
                refreshed.kind = .crashed
                refreshed.reason = reason
                refreshed.autoDisabled = false
                refreshed.userOverridden = true
                refreshed.checkerVersion = checkerVersion
                refreshed.updatedAt = Date()
                PluginCompatibilityStore.setRecord(refreshed, for: entry.name, game: game)
                DebugLog.log("plugin crash-off: \"\(entry.name)\" crashed at load but was turned back on by the user — left on: \(reason)")
                continue
            }
            // Build 99 (Claude 4.4, crash-off provider-first): a
            // crash that names a missing variable/member path is
            // blamed on the victim by default — but if the path's
            // provider is OFF with a checker record, the provider
            // is the cause, not the victim. Re-enable the provider
            // and leave the victim on: the next launch loads the
            // provider first and the victim's call succeeds. (The
            // CharManager case: its error names Eli.PluginManager,
            // provided by EliMZ_Book — re-enable Book, do not
            // disable CharManager.) A provider the user turned off
            // (no autoDisabled record) is never re-enabled.
            if let path = missingPath(from: reason) {
                var providerFound: String? = nil
                for offEntry in entries where !offEntry.status {
                    guard let offRecord = records[offEntry.name],
                          offRecord.autoDisabled == true, offRecord.userOverridden != true,
                          !reEnabledProviders.contains(offEntry.name),
                          let offSource = pluginSource(for: offEntry.name, game: game),
                          provides(in: offSource).contains(path) else { continue }
                    providerFound = offEntry.name
                    break
                }
                if let providerName = providerFound,
                   let providerEntry = entries.first(where: { $0.name == providerName }) {
                    let flipped = PluginManager.setStatuses(game: game, entries: [providerEntry], enabled: true)
                    if flipped.contains(providerName) {
                        reEnabledProviders.insert(providerName)
                        // Keep the provider's record (autoDisabled
                        // = false, current version) so the next
                        // scan re-judges it from the current
                        // classifier: a genuinely T2 provider is
                        // turned off again there; a false positive
                        // stays on.
                        var kept = records[providerName] ?? PluginCompatRecord(
                            kind: .incompatible, reason: "re-enabled by crash-off provider repair",
                            autoDisabled: false, userOverridden: false, updatedAt: Date()
                        )
                        kept.autoDisabled = false
                        kept.checkerVersion = checkerVersion
                        kept.updatedAt = Date()
                        PluginCompatibilityStore.setRecord(kept, for: providerName, game: game)
                        DebugLog.log("plugin crash-off: \"\(entry.name)\" crashed on missing \(path) — provider \"\(providerName)\" re-enabled instead of disabling the victim")
                        continue
                    }
                }
            }
            guard entry.status else { continue }
            toDisable.append((entry: entry, reason: reason, causedBy: nil))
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
        // respected and never flipped by the checker. Build 99:
        // a cascade record carries `causedBy` (R3) so the
        // reconcile pass can revisit it when the cause comes
        // back on.
        do {
            let disabledNames = Set(toDisable.map { $0.entry.name })
            let remainingSources: [(name: String, source: String)] = entries.compactMap { entry in
                guard entry.status, !disabledNames.contains(entry.name),
                      records[entry.name]?.userOverridden != true,
                      let source = pluginSource(for: entry.name, game: game) else { return nil }
                return (name: entry.name, source: source)
            }
            var cascade: [(entry: PluginEntry, reason: String, causedBy: String?)] = []
            for item in toDisable {
                for depName in dependents(of: item.entry.name, among: remainingSources) {
                    guard let depEntry = entries.first(where: { $0.name == depName }),
                          !toDisable.contains(where: { $0.entry.name == depName }),
                          !cascade.contains(where: { $0.entry.name == depName }) else { continue }
                    cascade.append((entry: depEntry, reason: "Depends on \"\(item.entry.name)\", which crashed at load and was turned off — it cannot run without it", causedBy: item.entry.name))
                }
            }
            for item in cascade {
                toDisable.append(item)
                DebugLog.log("plugin crash-off: \"\(item.entry.name)\" turned off with its dependency: \(item.reason)")
            }
        }
        // Flip first, then record only what actually flipped — a
        // record must never claim a plugin is off when it is on.
        // Build 99: the record is stamped with the current
        // checker version, and the R2 retry count is preserved
        // when the plugin crashes again with the SAME error (the
        // reconcile cap is per plugin+error); a different error
        // resets it.
        let flipped = PluginManager.setStatuses(game: game, entries: toDisable.map { $0.entry }, enabled: false)
        for item in toDisable where flipped.contains(item.entry.name) {
            let prior = records[item.entry.name]
            let sameError = prior?.reason == item.reason
            PluginCompatibilityStore.setRecord(
                PluginCompatRecord(
                    kind: .crashed, reason: item.reason,
                    autoDisabled: true, userOverridden: false, updatedAt: Date(),
                    checkerVersion: checkerVersion,
                    causedBy: item.causedBy,
                    r2Retries: sameError ? prior?.r2Retries : nil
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


