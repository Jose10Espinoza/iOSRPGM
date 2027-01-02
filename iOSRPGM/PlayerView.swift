import SwiftUI
import WebKit

/// Append-only debug log the user can send us when a game crashes on
/// boot: Documents/iOSRPGM-debug.log (NOT inside Games/, so it is
/// visible in the Files app next to the Games folder). Kept to the
/// last ~2000 lines so it never grows unbounded. (Build 33: raised
/// from 200 — a single map load floods ~150 `http 200` image lines
/// in under a second, so the 200-line cap evicted the conversion
/// summary, movies inventory, and video lines from Jose's
/// 2026-12-08 log before he could send it. 2000 lines covers a
/// normal play session's flood while staying a small file.)
/// Logging never throws and never affects play — every failure here
/// is swallowed.
enum DebugLog {
    static let fileName = "iOSRPGM-debug.log"
    private static let maxLines = 2000
    /// Build 50 — the error ring. The 2000-line main-log cap
    /// evicts JS errors: a single map load floods ~150 `http 200`
    /// lines, so the EventMutiSwitch error that fired after Jose
    /// loaded a save and walked a few steps (build 49) was gone
    /// by the time he sent the log — its message never survived.
    /// Every `js error` / `js console.error` line is ALSO written
    /// here, capped at the last ~100 lines, so the exact error
    /// name + message + top frame is always in
    /// Documents/iOSRPGM-errors.log next to the main log.
    /// Cleared when a new player is created, so one session's
    /// ring holds only that session's errors.
    static let errorFileName = "iOSRPGM-errors.log"
    private static let maxErrorLines = 100
    /// Build 127 — persistent diagnostics file.
    /// The 2000-line main log rolls: the build-126 session proved
    /// the launch-time "errprobe armed" line and any real-time
    /// first-occurrence errprobe lines had already rolled off
    /// before the retained window started (session ~02:39, window
    /// from 02:43; all 49 `js` lines sat in the exit flush as
    /// repeat summaries). First occurrences must therefore live
    /// somewhere the flood cannot evict. This file holds ONLY
    /// first-occurrence diagnostic lines (kinds errprobe, evictlog,
    /// tileset) — rare by construction — capped at 500 lines so it
    /// stays small, and cleared at player creation like the error
    /// ring, so one file holds one session. Jose sends it next to
    /// the debug + errors logs.
    static let diagFileName = "iOSRPGM-diagnostics.log"
    private static let maxDiagLines = 500

    static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(fileName)
    }

    static var errorURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(errorFileName)
    }

    static var diagURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(diagFileName)
    }

    static func read() -> String {
        // Flush first, so lines still queued (or coalesced) are in
        // the file before anyone reads it.
        flush()
        if let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty {
            return text
        }
        return "No log file yet — the app hasn't written one."
    }

    static func log(_ message: String) {
        enqueue(message, to: mainFile)
    }

    /// Append one line to the error ring (same timestamp format
    /// as the main log). Never throws, never affects play.
    static func logError(_ message: String) {
        enqueue(message, to: errorFile)
    }

    /// Clear the ring (new player session).
    static func clearErrors() {
        clear(file: errorFile)
    }

    /// Append one line to the persistent diagnostics file (same
    /// timestamp format as the main log). Never throws.
    static func logDiag(_ message: String) {
        enqueue(message, to: diagFile)
    }

    /// Clear the diagnostics file (new player session).
    static func clearDiagnostics() {
        clear(file: diagFile)
    }

    /// Clear the main log (new player session). Build 143: the
    /// main log was never cleared at launch, so one file held
    /// two sessions (update-148: 910 lines of the build 141 run
    /// stayed in the build 142 log).
    static func clearMain() {
        clear(file: mainFile)
    }

    // MARK: - Build 140: append-only logger
    //
    // Before: append() read the WHOLE file, split it, joined it and
    // rewrote it atomically on EVERY line (~230 KB read + rewrite
    // per line; ~4.7k appends = ~1 GB of file churn in a 10-min
    // session, proven by a diskwrites_resource report). It also ran
    // synchronously on the caller's thread — the HTTP server's
    // serial queue and the main thread — with no lock, so concurrent
    // appends raced and lost lines.
    //
    // Now: log()/logError()/logDiag() only enqueue on one background
    // serial queue and return immediately, so the server queue and
    // the main thread never touch the disk and never block. That
    // queue owns an in-memory ring per file plus an append-only
    // FileHandle; the file is rewritten from the ring only in
    // batches (every 500 lines or 10 s), via an atomic swap, so a
    // failed trim can never truncate the log. `http 200` flood lines
    // are coalesced per folder per second. Files, paths, timestamp
    // format and caps are unchanged.

    /// One background serial queue owns ALL log state (rings,
    /// handles, coalescing). Callers never touch the disk.
    private static let queueKey = DispatchSpecificKey<Void>()
    private static let logQueue: DispatchQueue = {
        let queue = DispatchQueue(label: "iOSRPGM.DebugLog", qos: .utility)
        queue.setSpecific(key: queueKey, value: ())
        return queue
    }()

    /// Bounds the pending queue: a burst faster than the disk can
    /// absorb drops lines instead of growing memory without bound.
    private static let pendingSemaphore = DispatchSemaphore(value: 5000)

    /// Lines dropped because the pending queue was full. Lock-free:
    /// incremented with OSAtomic from any thread (Synchronization.
    /// Atomic is iOS 18+ and this app targets iOS 17).
    private static var droppedStorage: Int32 = 0
    static var droppedLineCount: Int {
        Int(OSAtomicAdd32Barrier(0, &droppedStorage))
    }

    /// Per-file state. Everything here is touched ONLY on logQueue.
    private final class LogFile {
        let url: URL
        let maxLines: Int
        var ring: [String] = []
        var handle: FileHandle?
        var linesSinceTrim = 0
        var lastTrim = Date()
        var loaded = false
        init(url: URL, maxLines: Int) {
            self.url = url
            self.maxLines = maxLines
        }
    }

    private static let mainFile = LogFile(url: url, maxLines: maxLines)
    private static let errorFile = LogFile(url: errorURL, maxLines: maxErrorLines)
    private static let diagFile = LogFile(url: diagURL, maxLines: maxDiagLines)

    /// Pending coalesced `http 200` counts, by folder (same folder
    /// definition as LocalGameServer.folder(of:): the path up to the
    /// last `/`). Value is the second the count belongs to, and how
    /// many lines AFTER the first (already written) line were
    /// swallowed in that second. logQueue-owned.
    private static var http200Pending: [String: (second: Int, count: Int)] = [:]
    private static var http200FlushScheduled = false

    /// Highest dropped count already reported into the log.
    /// logQueue-owned. Int (the atomic storage underneath is Int32;
    /// droppedLineCount already converts).
    private static var lastReportedDropped: Int = 0

    /// Shared timestamp formatter. Only ever used on logQueue, so
    /// one instance is safe (and far cheaper than building one per
    /// line, as the old timestamped() did).
    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static func timestamped(_ message: String) -> String {
        "\(timestampFormatter.string(from: Date())) \(message)"
    }

    /// Enqueue one line. Never blocks the caller and never touches
    /// the disk; the line is timestamped and written on logQueue.
    private static func enqueue(_ message: String, to file: LogFile) {
        guard pendingSemaphore.wait(timeout: .now()) == .success else {
            OSAtomicAdd32Barrier(1, &droppedStorage)
            return
        }
        logQueue.async {
            defer { pendingSemaphore.signal() }
            appendOnQueue(timestamped(message), to: file)
        }
    }

    /// Wait until every queued line is on disk, and flush any
    /// coalesced `http 200` counts. Called by read() and by
    /// ReportIssueView before attaching the logs, so a shared
    /// report is complete. Safe to call from logQueue itself.
    static func flush() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            flushHTTP200Counts()
            return
        }
        logQueue.sync { flushHTTP200Counts() }
    }

    private static func clear(file: LogFile) {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            clearOnQueue(file)
            return
        }
        logQueue.sync { clearOnQueue(file) }
    }

    private static func clearOnQueue(_ file: LogFile) {
        file.handle?.closeFile()
        file.handle = nil
        file.ring.removeAll()
        file.loaded = false
        file.linesSinceTrim = 0
        try? FileManager.default.removeItem(at: file.url)
    }

    /// Runs on logQueue. Routes `http 200` flood lines through the
    /// coalescer; everything else flushes pending counts first so
    /// ordering is preserved, then appends. (Lines arrive already
    /// timestamped, so the check is `contains`, not `hasPrefix`.)
    private static func appendOnQueue(_ line: String, to file: LogFile) {
        if line.contains("http 200 \"") {
            if coalesceHTTP200(line, to: file) { return }
        } else {
            flushHTTP200Counts()
        }
        appendLineOnQueue(line, to: file)
        reportDropsIfNeeded(file: file)
    }

    /// Coalesce one `http 200 "<relative-path>"` line. The first
    /// line of a folder-second is written as before (returns false);
    /// further lines for the same folder in the same second are
    /// swallowed into the pending count (returns true).
    private static func coalesceHTTP200(_ line: String, to file: LogFile) -> Bool {
        guard let firstQuote = line.firstIndex(of: "\""),
              let lastQuote = line.lastIndex(of: "\""),
              firstQuote != lastQuote else { return false }
        let relative = String(line[line.index(after: firstQuote)..<lastQuote])
        let folder = folderOf(relative)
        let second = Int(Date().timeIntervalSince1970)
        if var pending = http200Pending[folder], pending.second == second {
            pending.count += 1
            http200Pending[folder] = pending
            return true
        }
        // New second for this folder: flush the old count first.
        if let pending = http200Pending[folder], pending.count > 0 {
            appendLineOnQueue(http200Summary(folder: folder, count: pending.count), to: file)
        }
        http200Pending[folder] = (second: second, count: 0)
        scheduleHTTP200Flush()
        return false
    }

    private static func folderOf(_ relativePath: String) -> String {
        if let idx = relativePath.lastIndex(of: "/") {
            return String(relativePath[..<idx])
        }
        return ""
    }

    private static func http200Summary(folder: String, count: Int) -> String {
        "http 200 \(folder)/ (+\(count) more in 1s)"
    }

    private static func scheduleHTTP200Flush() {
        guard !http200FlushScheduled else { return }
        http200FlushScheduled = true
        logQueue.asyncAfter(deadline: .now() + 1.1) {
            http200FlushScheduled = false
            flushHTTP200Counts()
        }
    }

    /// Write one summary line per folder with swallowed lines, then
    /// drop all pending counts. Summaries start with `http 200 `
    /// but not `http 200 "`, so they never re-trigger coalescing.
    private static func flushHTTP200Counts() {
        guard !http200Pending.isEmpty else { return }
        let pending = http200Pending
        http200Pending.removeAll()
        for (folder, entry) in pending where entry.count > 0 {
            appendLineOnQueue(http200Summary(folder: folder, count: entry.count), to: mainFile)
        }
    }

    /// Append one line to the ring and to the file. Runs on logQueue.
    private static func appendLineOnQueue(_ line: String, to file: LogFile) {
        ensureOpenOnQueue(file)
        file.ring.append(line)
        if file.ring.count > file.maxLines {
            file.ring.removeFirst(file.ring.count - file.maxLines)
        }
        if let data = (line + "\n").data(using: .utf8) {
            do {
                try file.handle?.write(contentsOf: data)
                file.linesSinceTrim += 1
            } catch {
                OSAtomicAdd32Barrier(1, &droppedStorage)
                return
            }
        }
        if file.linesSinceTrim >= 500 ||
            Date().timeIntervalSince(file.lastTrim) >= 10 {
            trimOnQueue(file)
        }
    }

    /// Open the file on first use: the existing tail becomes the
    /// ring (the main log is never cleared at player creation, so
    /// its history must survive into the new session), and the
    /// handle is positioned at the end for append-only writes.
    private static func ensureOpenOnQueue(_ file: LogFile) {
        if !file.loaded {
            file.loaded = true
            if let text = try? String(contentsOf: file.url, encoding: .utf8) {
                let lines = text.components(separatedBy: .newlines).filter { !$0.isEmpty }
                file.ring = Array(lines.suffix(file.maxLines))
            }
            if !FileManager.default.fileExists(atPath: file.url.path) {
                FileManager.default.createFile(atPath: file.url.path, contents: nil)
            }
        }
        if file.handle == nil {
            file.handle = try? FileHandle(forWritingTo: file.url)
            try? file.handle?.seekToEnd()
        }
    }

    /// Rewrite the file from the in-memory ring, atomically: the
    /// ring goes to a temp file, then replaces the original in one
    /// swap, so a failed trim can never leave a truncated log.
    private static func trimOnQueue(_ file: LogFile) {
        let text = file.ring.joined(separator: "\n") + (file.ring.isEmpty ? "" : "\n")
        guard let data = text.data(using: .utf8) else { return }
        let tmpURL = file.url.appendingPathExtension("tmp")
        do {
            try data.write(to: tmpURL, options: .atomic)
            file.handle?.closeFile()
            file.handle = nil
            _ = try FileManager.default.replaceItemAt(file.url, withItemAt: tmpURL)
            file.handle = try FileHandle(forWritingTo: file.url)
            try file.handle?.seekToEnd()
            file.linesSinceTrim = 0
            file.lastTrim = Date()
        } catch {
            // The original is intact (replace is atomic); if it
            // went missing, the temp file holds the ring instead.
            if !FileManager.default.fileExists(atPath: file.url.path),
               FileManager.default.fileExists(atPath: tmpURL.path) {
                try? FileManager.default.moveItem(at: tmpURL, to: file.url)
            }
            file.handle?.closeFile()
            file.handle = try? FileHandle(forWritingTo: file.url)
            try? file.handle?.seekToEnd()
            OSAtomicAdd32Barrier(1, &droppedStorage)
        }
    }

    /// Report drops into the log: the first time any line is
    /// dropped, and every 100th drop after that.
    private static func reportDropsIfNeeded(file: LogFile) {
        let dropped = droppedLineCount
        guard dropped > lastReportedDropped else { return }
        guard lastReportedDropped == 0 || dropped - lastReportedDropped >= 100 else { return }
        lastReportedDropped = dropped
        appendLineOnQueue("log dropped: \(dropped) line(s) total (queue full — lines lost)", to: file)
    }
}

/// Owns the single WKWebView that plays one game.
///
/// Saves: the configuration uses `WKWebsiteDataStore.default()` — the
/// shared, persistent data store — and nothing in this app ever clears
/// it. RPG Maker MV/MZ save to `localStorage`, which WebKit persists in
/// that store, so saves survive quitting the game, quitting the app,
/// and updating the app. Do NOT switch this to `.nonPersistent()`, and
/// do NOT call `WKWebsiteDataStore.removeData(...)` anywhere: either
/// would silently wipe every game's saves.
final class GamePlayer: ObservableObject {
    let game: GameInfo
    /// The save profile active when this session launched
    /// (SaveStore). The profile is fixed for the session: the
    /// preload step writes its files into localStorage before the
    /// game loads, and leaving exports localStorage back to it.
    let profile: String
    let webView: WKWebView
    @Published var isLoading = true
    @Published var loadError: String?
    /// The current game's keybinds (build 26), loaded at player
    /// creation. @Published so the on-screen pad re-renders its
    /// custom-key buttons when the editor changes them mid-game.
    @Published var keyBindings: KeyBindings
    /// Fill-scaling zoom factor (1 when Fit, or when the canvas
    /// hasn't been measured yet). Measured from the game's own
    /// canvas rect vs the window — see GameWebView.Coordinator.
    @Published var fillScale: CGFloat = 1
    /// Build 100: the game canvas rect in player-view points,
    /// nil until the first measurement. The on-screen pad uses
    /// it (Fit only) to move controls into the letterbox black
    /// bars instead of over the game art. The web view fills
    /// the player view, so in Fit the canvas rect in web-view
    /// points IS the rect in player-view points; in Fill the
    /// scaleEffect zooms it, so the caller passes nil instead.
    @Published var gameCanvasRect: CGRect? = nil
    /// True once the save-sync preload page has run. The preload is
    /// a blank document from the game origin whose only job is to
    /// give the sync a localStorage to read/write before the game
    /// page loads.
    var preloadDone = false
    /// True once the game page itself finished loading. The
    /// onDisappear save export only runs when this is set: in
    /// build 23 a player that died before loading still exported
    /// "0 keys" on exit — harmless (the export writes nothing when
    /// empty), but a failed load must never be able to touch the
    /// profile at all, so the export is gated on a real load.
    var didLoadGame = false

    /// Localhost server serving this game's folder. Kept alive for
    /// the whole player session — stopping it would kill the page.
    private let server: LocalGameServer
    /// Set when stopServer() runs. The server-start completion is
    /// dispatched to the main thread, so it can land AFTER the
    /// player was torn down (build 23: the completion loaded the
    /// preload against the just-stopped server and failed -1004).
    /// The completion checks this and loads nothing when set.
    private var serverStopped = false
    /// Receives the game's JS errors via the "rpgConsole" message
    /// handler. Kept alive here (the user content controller also
    /// retains it) for the whole player session.
    private let consoleHandler = RPGConsoleHandler()
    /// Plugin files that threw during load, this session (build 27).
    /// Applied — turned off, with the real error recorded — when
    /// the player exits, never while the game is running.
    let crashRecorder = PluginCrashRecorder()
    /// End of the load window: errors from plugin files count as
    /// "crashed at load" while the page is loading, or within 5 s
    /// after it finished (title-scene init). Later errors are
    /// gameplay errors, not load crashes, and never auto-off.
    var loadWindowEnd: Date?

    /// Build 38: memory diagnostics. The web content process was
    /// killed mid-play after ~4.5 min (2026-12-08T06:33:59Z) and
    /// whether the growth is JS heap or native image memory is
    /// unknown — this state is what the next log answers with.
    /// All of it is recorded while the game is alive; the
    /// termination block reads it back, because a dead process
    /// cannot be asked anything. Main thread only (the heap timer
    /// and the console handler both run there).
    /// When this player was created (uptime in the termination
    /// report is measured from here).
    let playerOpenedAt = Date()
    /// Build 144: whether the app was backgrounded since this
    /// player was created. The resume marker only fires after
    /// a real backgrounding — the first didBecomeActive after
    /// launch is not a resume. Per-session counters stay the
    /// launch session's (a fresh WKWebView per launch), and
    /// the marker's timestamp labels the resumed stretch.
    private var wasBackgrounded = false
    /// The 10 s heap poll timer (nil when stopped).
    private var heapTimer: Timer?
    // Build 68: the freeing-health poll timer (30 s, same
    // lifecycle as the heap poll — it only LOGS, unconditionally).
    private var healthTimer: Timer?
    /// Last heap reading from any poll, and the last one that was
    /// actually worth logging (the throttle compares against the
    /// logged one, so a slow climb still shows).
    private var lastHeapReading: GameMemoryDiagnostics.Reading?
    private var lastLoggedHeapReading: GameMemoryDiagnostics.Reading?
    /// Build 146 — stuck detector state: the interpreter key
    /// (map:event:index) of the last heap poll and when it was
    /// first seen, plus the key already dumped (one dump per
    /// stuck, so a long stuck does not repeat every 10 s).
    /// Nil when no interpreter is running on the last poll.
    private var lastInterpKey: String?
    private var lastInterpKeySince: Date?
    private var stuckDumpedKey: String?
    /// Build 152 — the last pending-autorun-pages key
    /// ("mapId:evId:page,...") seen by the heap poll, so a
    /// change logs one diagnostics line (e.g. Map388 EV001
    /// p2 -> p3 at var100=1279).
    private var lastAutoPagesKey: String?
    /// Logged once when performance.memory turns out to be
    /// undefined in this web view (then the fallback counts are
    /// used instead).
    private var perfMemoryUnavailableLogged = false
    /// Last scene the boot diagnostics saw, and the last three
    /// boot-state lines verbatim (the log file's copies are
    /// deduped and may be stale, so these live in memory).
    private var lastScene: String?
    private var lastBootStates: [String] = []
    /// Build 71 — crash marker: the previous
    /// session's marker, when it survived — "game=... started=..."
    /// — meaning the previous session did NOT exit cleanly
    /// (kill or crash). Nil when the previous session exited
    /// cleanly. Read by the termination report.
    private(set) var previousSessionUnclosed: String? = nil
    /// Build 71 — whether the post-burst folder baseline has
    /// been marked yet (once, when the health poll first runs
    /// with uptime >= 30 s).
    private var postBurstBaselineMarked = false
    /// Build 71 — app-process memory watch:
    /// the peak resident footprint and the lowest available
    /// memory seen this session, updated on every sample
    /// (see currentMemorySample). The health poll samples
    /// every 30 s; init samples once (so the termination
    /// report has a sample even if the process dies before
    /// the first health poll).
    private var peakFootprintMB: Double = 0
    private var lowestAvailableMB: Double?

    /// Build 71 — crash marker
    /// (`iOSRPGMOpenSession.txt`): an open-session file
    /// written when a game session starts and deleted on a
    /// clean exit. If the app is killed (jetsam) or crashes,
    /// the marker survives, and the NEXT session logs
    /// "previous session ended without closing" and carries
    /// it in the termination report — so a kill is
    /// distinguishable from a clean exit even when the
    /// termination report itself was never written. The
    /// terminate handler does NOT delete it (a kill is not
    /// a clean exit); stopServer() does.
    static let openSessionFileName = "iOSRPGMOpenSession.txt"
    private static var openSessionURL: URL {
        GameLibrary.documentsDirectory.appendingPathComponent(openSessionFileName)
    }

    /// Build 71 — one app-process memory sample (memory
    /// watch): the available memory (headroom
    /// before iOS closes the app), the peak resident
    /// footprint, and the lowest available memory seen this
    /// session. Updates the running peak/lowest on every
    /// call. The available memory is the same number build
    /// 70's Settings row reads (os_proc_available_memory);
    /// the footprint is the app's own resident size via mach
    /// task_info (0 when the call fails — a real footprint
    /// is never 0, so 0 means "not measured").
    private func currentMemorySample() -> GameMemoryDiagnostics.AppMemorySample {
        let available = Double(os_proc_available_memory()) / 1_048_576
        let footprint = GameMemoryDiagnostics.currentFootprintMB() ?? 0
        if footprint > 0 && footprint > peakFootprintMB { peakFootprintMB = footprint }
        if let lowest = lowestAvailableMB {
            if available < lowest { lowestAvailableMB = available }
        } else {
            lowestAvailableMB = available
        }
        return GameMemoryDiagnostics.AppMemorySample(
            availableMB: available,
            peakFootprintMB: peakFootprintMB,
            lowestAvailableMB: lowestAvailableMB ?? available
        )
    }

    /// Build 39/40: when the title-screen save check
    /// (GameSaveDiagnostics) last ran. Nil until the first
    /// title entry; the check runs on every title entry but
    /// at most once per 10 s (a reload reuses the player, so
    /// a once-per-player flag would never re-run it — build
    /// 39's bug). The check itself runs 1 s later so the
    /// title scene has settled.
    private var lastTitleSaveCheck: Date?
    /// Build 39: the pending rotation re-fit work item (see
    /// refitCanvasAfterRotation). Cancelled and replaced on
    /// every new geometry change, so a rotation fires one
    /// re-fit 250 ms after the last size change, not one per
    /// intermediate size.
    private var refitWorkItem: DispatchWorkItem?

    /// True while a plugin-file error still counts as a load crash.
    var loadWindowOpen: Bool {
        isLoading || (loadWindowEnd.map { Date() < $0 } ?? false)
    }
    /// The http://127.0.0.1:<port>/index.html URL the game loads
    /// from, once the server is up. Nil while starting / if the
    /// server failed (then loadFileURL is the fallback).
    private var baseURL: URL?
    /// The preload URL (a blank document from the same origin),
    /// loaded before the game so the save sync has a localStorage
    /// to work with. Nil while starting / if the server failed.
    private var preloadURL: URL?

    /// Build 128: wrap an injected player script so a throw
    /// at install time is logged with the script's tag name
    /// and stack instead of surfacing as a masked "Script
    /// error." with no file/line (build 127: the masked
    /// errors fire at t=14-73ms of page load, before any
    /// game script loads — possibly from an injected
    /// script). Every player script is an IIFE, so a
    /// try/catch around the source is semantically neutral;
    /// the catch posts kind 'errprobe' (reserved quota)
    /// through the rpgConsole handler, which is registered
    /// before any script runs. Tags are single words, so no
    /// quoting can break out of the JS string.
    private static func wrappedScript(_ tag: String, _ source: String) -> String {
        "try {\n" + source + "\n} catch (e) {\n  try { window.webkit.messageHandlers.rpgConsole.postMessage({kind: 'errprobe', message: 'script-install-error tag=" + tag + " stack=' + (e && e.stack ? String(e.stack) : String(e)), source: '', line: 0}); } catch (e2) {}\n}\n"
    }

    init(game: GameInfo, profile: String) {
        // Build 50: fresh error ring for this session — the
        // ring holds only this session's JS errors, so the
        // exact message of a mid-play error (build 49's
        // EventMutiSwitch wall) is in iOSRPGM-errors.log when
        // Jose sends the log.
        DebugLog.clearErrors()
        // Build 127: fresh diagnostics file for this session —
        // first-occurrence errprobe/evictlog/tileset lines only.
        DebugLog.clearDiagnostics()
        // Build 143: fresh main log for this session + a session
        // separator as the first line, so one log file never
        // mixes two sessions again (update-148). Clear is
        // synchronous on logQueue; the separator enqueues after
        // it, so it lands first. (JS per-session counters need
        // no reset: every session creates a fresh WKWebView, so
        // all JS counters start at 0.)
        DebugLog.clearMain()
        DebugLog.log("=== session start \(AppBuildInfo.displayedBuildLabel) ===")
        DebugLog.logDiag("=== session start \(AppBuildInfo.displayedBuildLabel) ===")
        self.game = game
        self.profile = profile
        // Build 99: reconcile checker decisions before the page
        // loads — re-enable a plugin the old checker wrongly
        // disabled (or a crash victim whose provider is back),
        // so the game boots with its library intact. Runs before
        // startServer / webView.load below; bounded to plugins
        // with checker records.
        PluginCompatibilityChecker.reconcile(game: game)
        self.keyBindings = KeyBindingsStore.bindings(for: game.folderName)
        // The folder holding index.html (the game root — root
        // index.html, or www/ when that's the layout). Needed
        // before the web view is built: the video .mp4-sibling map
        // is computed from it (build 33).
        let gameRoot = game.indexURL.deletingLastPathComponent()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webpagePreferences = WKWebpagePreferences()
        webpagePreferences.allowsContentJavaScript = true
        config.defaultWebpagePreferences = webpagePreferences
        // Games play their own audio/video on their own schedule — no
        // tap-to-play gate.
        config.mediaTypesRequiringUserActionForPlayback = []
        // Build 33: movies must play INLINE in the game canvas, not
        // fullscreen. The default is false, so without this the
        // video element cannot play inline even once the obsolete
        // iphone-inline-video polyfill is neutralized (see
        // GameVideoPlayback.swift) — the movie would either go
        // fullscreen or not play at all.
        config.allowsInlineMediaPlayback = true
        // Build 33: neutralize the obsolete iphone-inline-video
        // polyfill BEFORE anything else runs. MV's rpg_core.js
        // calls makeVideoPlayableInline on its video element; the
        // lib (iOS 8/9 era) wraps play() and drives playback from
        // an Audio element it creates with src "data:" (the video
        // has no src at wrap time), so every play() rejects with
        // NotSupportedError and the movie never plays. Freezing
        // the function as a no-op makes the lib file's own
        // assignment to it fail silently and leaves the video
        // element with native play(). Must be the FIRST script:
        // every atDocumentStart script runs before the page's own
        // scripts, and injection order is execution order.
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("video-neutralize", GameVideoPlayback.neutralizeScript),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // The game's own JS errors, forwarded to the debug log
        // (GameConsole). Injected BEFORE the bridge script so it is
        // in place before any game script runs.
        config.userContentController.add(consoleHandler, name: "rpgConsole")
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("console", GameConsole.script),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // The virtual gamepad / controller bridge (GameInput.swift).
        // Before it: the ogg audio decoder + shim (GameAudio.swift).
        // The engine ships .ogg audio only and WebKit on iOS cannot
        // decode Vorbis, so without this every track is silent. The
        // decoder is a vendored WASM file loaded from the bundle; if
        // it is missing, the shim safely does nothing and audio stays
        // exactly as it was. Verified in a JS harness on the VM (see
        // GameAudio.swift) — playback on device is still unproven.
        if let decoderSource = GameAudio.decoderScript {
            config.userContentController.addUserScript(WKUserScript(
                source: Self.wrappedScript("ogg-decoder", decoderSource),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
        } else {
            DebugLog.log("ogg decoder resource missing from bundle — audio stays silent")
        }
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("audio-shim", GameAudio.shimScript),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("input-bridge", GameInput.bridgeScript),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // Build 30: the Drill choice-button watchdog + fallback.
        // This game's choices are image buttons (Drill) that render
        // nothing on Jose's phone while staying tappable — the
        // question text renders, the buttons don't, and the log
        // shows no picture 404s. The shim logs every choice (options,
        // style, button positions/visibility/bitmap state) and, when
        // the Drill buttons are not visibly rendering, hides the
        // group and shows the standard MV text choice window for
        // that choice. It never touches the standard window when
        // Drill is disabled, and never changes a game whose Drill
        // buttons render fine.
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("choice-fallback", GameChoiceFallback.script),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // Build 53: pause-menu diagnostic + fast-forward entrance.
        // The menu's items appear one at a time. This script
        // timestamps every command-window item draw, polls the
        // command window's openness/contentsOpacity and the Drill
        // menu button sprites' opacity for 1 s after Scene_Menu
        // starts (distinguishing a Drill entrance stagger from
        // per-item image loading from a window animation), and
        // fast-forwards the entrance by setting each Drill menu
        // button's opacity to 255 and any fold-time counter past
        // its end, so the items appear together.
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("menu-diagnostics", GameMenuDiagnostics.script),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // Build 31: boot diagnostics. A game can black-screen on
        // boot with no JS error and no further requests (Solgante:
        // navigation finishes, the 4 system SEs 404, then nothing
        // for ~23 s), which the old logging could not see. This
        // shim logs the engine, scene transitions, and once per
        // second what the boot is waiting on (database loaded?
        // images ready? which bitmaps/audio buffers are stuck?),
        // so the next black-screen log names the cause.
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("boot-diagnostics", GameBootDiagnostics.script),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // Build 39: rotation re-fit + picture-geometry probe
        // (GameRotationFit.swift). Jose's 2026-12-07 ~23:08 PST
        // report: rotating leaves the game as a narrow sideways
        // strip, and a CG (a $gameScreen picture with a Drill
        // action sequence) renders huge over the map. The player
        // had NO rotation handling at all — MV's canvas re-fit
        // depends on the window resize event, which nothing
        // dispatched. This script listens for resize /
        // orientationchange, calls the engine's own
        // _updateAllElements, and logs the geometry (canvas
        // rect, realScale, every picture's game + screen rect)
        // so the next log proves what the CG is doing. It never
        // touches game logic or picture content.
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("rotation-fit", GameRotationFit.script),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // Build 44: screen fit (GameFitFix.swift). Two parts:
        // (1) the MZ _stretchHeight override - the engine
        // reserves 10% of the height for mobile-browser chrome
        // that does not exist in this chromeless web view, so
        // the canvas renders at 0.9x the true fit scale
        // (landscape 649x406 instead of 721x451);
        // (2) the per-game Fill screen engine resize, applied
        // at boot only. Both are guarded no-ops on MV / on
        // failure, and neither touches game logic, pictures,
        // saves, or the splash watchdog.
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("fit-stretch", GameFitFix.stretchFixScript),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("fit-fill", GameFitFix.fillScreenScript),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // Build 46: the viewport/safe-area probe
        // (GameViewportFit.swift). Logs one `viewport:` line per
        // geometry settle — layout viewport, visual viewport,
        // canvas rect + style + backing store, and the four
        // env(safe-area-inset-*) values — plus the native
        // webView frame + safeAreaInsets in
        // refitCanvasAfterRotation. The build 44 log proved the
        // canvas is full-height (722x451) while the photo shows
        // a ~21 CSS px black strip at the bottom; the probe
        // proves whether that strip is the landscape bottom
        // safe-area inset (home indicator) and whether the
        // viewport-fit=cover rewrite below closed it. Guarded
        // no-op on failure; it never touches the game.
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("viewport-probe", GameViewportFit.probeScript),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // Build 102: Problem 4 (a message-window safe-area lift)
        // was WITHDRAWN — the text cut-off was Jose's own Fill
        // scaling, not a bug, so no lift script is injected and
        // Fill/Fit behaviour is unchanged.
        // Build 50: the build 49 bottom-strip diagnostic bar
        // (a 4 px red bar fixed to the page bottom) is REMOVED
        // here — it served its purpose. The build 49 photos
        // show 0 red pixels in the bottom 40 rows of both
        // photos, while black canvas pixels ARE present at the
        // exact rows the bar should occupy and the canvas is
        // full-height in both the log and the photo: the page
        // demonstrably reaches the bottom, so WebKit is NOT
        // clipping it — the opaque (composited WebGL) canvas
        // paints over the fixed div. No further diagnostic bar.
        // Build 40: the file-backed save backend (GameSaveBackend)
        // and the image-cache sweeper (GameImageCache). The
        // backend fetches the profile's file slots from the
        // server endpoint and shims StorageManager; the sweeper
        // releases stale image reservations so Drill's never-
        // released frame reservations cannot grow without bound.
        // Both are guarded no-ops on failure — neither can break
        // the game. They run after the rotation script (whose
        // geometry line now also reports the Fill state).
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("save-backend", GameSaveBackend.script),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // Build 109: animation bisect kill switches (Claude
        // design). Flags are injected BEFORE the cache script
        // reads them at document start; defaults are all
        // features on (build 107 behaviour). The state is
        // logged at every game launch so one debug log can
        // cover several bisect runs; D/E also log the OOM
        // warning (memory unbounded, short runs only).
        let bisect = AppSettings.shared
        DebugLog.log("bisect switches at game launch: \(bisect.bisectStateText)")
        if bisect.bisectSequenceEvictionOff || bisect.bisectCachePassThrough {
            DebugLog.log("bisect warning: D/E active — memory unbounded, keep this run short (~60 s) or iOS may kill the game")
        }
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("bisect-flags", "window.__iosrpgmBisect = {reserveOff:\(bisect.bisectReserveDeferralOff),lookaheadOff:\(bisect.bisectLookaheadOff),guardOff:\(bisect.bisectDrawImageGuardOff),seqEvictOff:\(bisect.bisectSequenceEvictionOff),passThrough:\(bisect.bisectCachePassThrough),purgeFix:\(bisect.bisectPurgeStateFix),ringOff:\(bisect.bisectSequenceRingOff),menuResident:\(bisect.bisectMenuResident),sweepCap:\(bisect.bisectSweepCap),coasWindow:\(bisect.bisectCoasWindow),noSeqReserve:\(bisect.bisectNoSeqReserve)};"),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // Build 152: known game fixes (Claude Dec 29 review) —
        // the route-wait watchdog and the CE87 / 388 story
        // repair (GameFixes.swift). Flags are injected BEFORE
        // the script reads them at document start, like the
        // bisect flags; defaults are both fixes ON. The state
        // is logged at every game launch so one debug log can
        // cover a run.
        let gameFixes = AppSettings.shared
        DebugLog.log("known game fixes at game launch: routeWatchdog=\(gameFixes.gameFixRouteWatchdog ? "ON" : "off") storyRepair=\(gameFixes.gameFixStoryRepair ? "ON" : "off")")
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("gamefixes-flags", "window.__iosrpgmGameFixes = {routeWatchdog:\(gameFixes.gameFixRouteWatchdog),storyRepair:\(gameFixes.gameFixStoryRepair)};"),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("gamefixes", GameFixes.script),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // Build 146: missing-asset substitution sets (see
        // GameHealthCheck.missingSetsForSubstitution) — injected
        // at document start BEFORE the image-cache /
        // crash-diagnostics scripts that read them, as
        // window.__iosrpgmMissingAudio / __iosrpgmMissingPictures
        // (display paths: "audio/bgm/Foo", "img/pictures/Bar").
        // JSONEncoder, never JSONSerialization for a top-level
        // value (build 36). Empty arrays mean "nothing known
        // missing": the wraps pass everything through, as before.
        let missing146 = GameHealthCheck.missingSetsForSubstitution(game: game)
        if let audioData = try? JSONEncoder().encode(missing146.audio),
           let audioJSON = String(data: audioData, encoding: .utf8),
           let picData = try? JSONEncoder().encode(missing146.pictures),
           let picJSON = String(data: picData, encoding: .utf8) {
            config.userContentController.addUserScript(WKUserScript(
                source: Self.wrappedScript("missing-assets", "window.__iosrpgmMissingAudio = \(audioJSON); window.__iosrpgmMissingPictures = \(picJSON);"),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
        }
        DebugLog.log("missing-assets injected game=\"\(game.folderName)\" audio=\(missing146.audio.count) pictures=\(missing146.pictures.count) source=\(missing146.source)")
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("image-cache", GameImageCache.script),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // Build 35: crash diagnostics. The game dies in
        // Scene_Boot with an empty error message and top frame
        // JB_YEP_BattleAICore_AutoBattleActors.js:27:32, reached
        // through the DataManager.isDatabaseLoaded alias chain.
        // This shim fetches the live game files and logs the
        // exact lines (JB lines 1-60, the rpg_managers.js
        // windows around 1907 / 1973 / 2018, rpg_scenes.js
        // 360-385, rpg_core.js 1-5), and wraps isDatabaseLoaded
        // + extractMetadata log-and-rethrow so the next crash
        // logs which $data* globals were loaded and the active
        // profile before the game's red error screen appears.
        // Diagnosis only: it never blocks boot, never changes
        // game behaviour, never patches game files.
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("crash-diagnostics", GameCrashDiagnostics.script),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // Build 91: decrypt tolerance + TRP_CORE.remove polyfill
        // (GameDecryptTolerance.swift). MV/MZ's Decrypter throws
        // "Header is wrong" when hasEncryptedAudio is true but
        // the served bytes are plain (the server's 404 fallback
        // serves the plain .ogg / .m4a sibling for a .rpgmvo
        // request) — three MV games hit exactly this at boot and
        // lose all audio. The wrap passes plain buffers through
        // and only decrypts RPGMV-header buffers, so
        // already-imported games are fixed without re-import.
        // The TRP polyfill covers an MZ game whose TRP_Core
        // lacks `remove`, which TRP_MapFilter's filterClear
        // calls on scene change. Both install by polling for
        // the engine objects, so injection order is not load
        // order — the wrap lands before the first audio load.
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("decrypt-tolerance", GameDecryptTolerance.script),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // Build 33: video playback repair (GameVideoPlayback).
        // The .mp4-sibling map tells the fetch/XHR rewrite which
        // .webm movies actually have a converted .mp4 next to
        // them, so a request for one is rewritten to the .mp4
        // before it goes out. Computed from the same game root
        // the server serves, at player creation — before the page
        // loads, so the map is in place for the first movie
        // request. A .webm with no sibling is left alone (the
        // rewrite must never turn a playable request into a 404).
        // The video script itself goes after GameConsole so its
        // fetch/XHR wrappers sit outside GameConsole's (a
        // rewritten URL is what the failure logging sees).
        // Build 36: JSONEncoder, not JSONSerialization, for the
        // map (same reason as the profile block below — a top-
        // level String/array through JSONSerialization is safe
        // only for arrays/dictionaries, and the encoder throws
        // catchable Swift errors instead of raising).
        let mp4BaseNames = MediaConverter.mp4SiblingBaseNames(gameRoot: gameRoot)
        if let mapData = try? JSONEncoder().encode(mp4BaseNames),
           let mapJSON = String(data: mapData, encoding: .utf8) {
            config.userContentController.addUserScript(WKUserScript(
                source: Self.wrappedScript("mp4-movies", "window.__iosrpgmMp4Movies = \(mapJSON);"),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
        }
        // Build 35: the active save profile, for the crash
        // diagnostics (the crash-context block names the profile
        // the crashing session used). Same pattern as the .mp4
        // map above.
        // Build 36: NEVER pass a bare String (or any
        // non-array/dictionary top level) to
        // JSONSerialization.data(withJSONObject:) — it raises an
        // uncaught NSInvalidArgumentException ("Invalid
        // top-level type in JSON write"), which try? cannot
        // catch, and the app dies the moment Play is tapped.
        // That was the build 35 regression: the log showed
        // "opening game" and then nothing — no "player
        // created", no audio inventory — four times in 45 s,
        // the player never appearing on screen (the video
        // shows detail page -> home screen in ~1 s). A Swift
        // String passed as Any bridges as __SwiftValue, and
        // Foundation treats the contract violation as a
        // programmer error, not a recoverable error.
        // JSONEncoder handles top-level fragments and only
        // throws catchable Swift errors.
        if let profileData = try? JSONEncoder().encode(profile),
           let profileJSON = String(data: profileData, encoding: .utf8) {
            config.userContentController.addUserScript(WKUserScript(
                source: Self.wrappedScript("profile", "window.__iosrpgmProfile = \(profileJSON);"),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
        }
        // Build 44: publish the per-game Fill screen state
        // BEFORE the game scripts run - the boot poll in
        // GameFitFix.fillScreenScript reads it, and
        // publishFillState() runs later (after didFinish), so
        // the flag must be in place from the start.
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("fit-fill-state", GameFitFix.fillScreenStateScript(fillScreen: AppSettings.fillScreen(for: game.folderName))),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // Build 37: the plugin probe payload (see
        // GameCrashDiagnostics.script). The build 36 diagnostics
        // proved the boot crash was `processCoreAINotetags1 is not
        // a function` — YEP_BattleAICore defines it — and the
        // 05:15:24Z scan had auto-turned BattleAICore off. This
        // payload gives the JS probe the LIVE statuses from the
        // phone's actual js/plugins.js plus the PluginStatus
        // records, so the next log proves (rather than assumes)
        // what is on and what the app auto-turned-off. Encoded
        // with JSONEncoder (build 36 lesson — never
        // JSONSerialization on a fragment).
        struct PluginProbePlugin: Codable {
            let status: Bool
            let fileExists: Bool
            let kind: String?
            let reason: String?
            let autoDisabled: Bool
            let userOverridden: Bool
        }
        struct PluginProbePayload: Codable {
            let plugins: [String: PluginProbePlugin]
            let onCount: Int
            let autoDisabled: [String]
        }
        let probeNames = ["YEP_BattleAICore", "YEP_BattleEngineCore", "JB_YEP_BattleAICore_AutoBattleActors"]
        var probePlugins: [String: PluginProbePlugin] = [:]
        var probeOnCount = 0
        var probeAutoDisabled: [String] = []
        let probeRecords = PluginCompatibilityStore.records(for: game)
        for (name, record) in probeRecords where record.autoDisabled {
            probeAutoDisabled.append(name)
        }
        if case .loaded(let probeEntries) = PluginManager.load(game: game) {
            probeOnCount = probeEntries.filter { $0.status }.count
            for entry in probeEntries {
                let base = entry.name.hasSuffix(".js") ? String(entry.name.dropLast(3)) : entry.name
                guard probeNames.contains(base) || probeRecords[entry.name] != nil || probeRecords[base] != nil else { continue }
                let fileExists = FileManager.default.fileExists(
                    atPath: game.rootURL.appendingPathComponent("js/plugins/\(base).js").path)
                let record = probeRecords[entry.name] ?? probeRecords[base]
                probePlugins[entry.name] = PluginProbePlugin(
                    status: entry.status, fileExists: fileExists,
                    kind: record?.kind.rawValue, reason: record?.reason,
                    autoDisabled: record?.autoDisabled ?? false,
                    userOverridden: record?.userOverridden ?? false
                )
            }
        }
        let probePayload = PluginProbePayload(plugins: probePlugins, onCount: probeOnCount, autoDisabled: probeAutoDisabled.sorted())
        if let probeData = try? JSONEncoder().encode(probePayload),
           let probeJSON = String(data: probeData, encoding: .utf8) {
            config.userContentController.addUserScript(WKUserScript(
                source: Self.wrappedScript("plugin-probe", "window.__iosrpgmPluginProbe = \(probeJSON);"),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
        }
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("video-playback", GameVideoPlayback.script),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // Build 43: splash watchdog (GameSplashWatchdog). Solgante
        // stalls on its image splash screen: the scene is reached,
        // no error is raised, and it never advances (the video
        // element in the log is MZ's empty gameVideo, played by
        // Video._onUserGesture on Jose's tap — not a movie the
        // splash waits for; the splash itself is image logos on a
        // frame timer). The watchdog forces Splash_Screen to
        // Scene_Title after a 20 s / 1200-frame budget and logs
        // the loop state, so the next log proves whether the loop
        // was ticking. It never touches any other scene.
        config.userContentController.addUserScript(WKUserScript(
            source: Self.wrappedScript("splash-watchdog", GameSplashWatchdog.script),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // NO private-API KVC calls on WKPreferences here. The old
        // code set allowFileAccessFromFileURLs /
        // allowUniversalAccessFromFileURLs via setValue(forKey:);
        // on iOS 27 that can throw NSUnknownKeyException and crash
        // the whole app the moment a game is tapped — before any
        // log line, which is exactly the build 11 crash. Instead the
        // game is served over http://127.0.0.1 by LocalGameServer,
        // where XHR/fetch to the same origin just works.

        let webView = WKWebView(frame: .zero, configuration: config)
        // Build 139: allow Safari Web Inspector (Mac: Develop
        // → iPhone) to attach to the game page (iOS 16.4+).
        // Jose has no Mac, so this is for future inspection;
        // the live path is the in-page metrics (aliveEncodedMB
        // / recentlyDrawnMB / burst loads / peakPerSec on the
        // heap line).
        if #available(iOS 16.4, *) { webView.isInspectable = true }
        // The game owns touch input: no scrolling, no bounce, no
        // pull-to-refresh behaviour fighting the game's own gestures.
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsBackForwardNavigationGestures = false
        // Build 50 — borders (Issue 2): the diagnostic colours
        // are off. The build 49 photos proved the cyan host
        // margins are the SwiftUI container insetting the web
        // view by the safe area (side margins ~61 pt = window
        // insets l/r 62, bottom ~19 pt = b:20) — the web view's
        // own .ignoresSafeArea() was not enough, so the
        // CONTAINER ignores the safe area too (PlayerView.body).
        // The host and under-page backgrounds are black now:
        // any sliver that ever shows is the same black as the
        // game's own letterbox bars, never
        // a colour.
        webView.underPageBackgroundColor = .black
        webView.scrollView.backgroundColor = .black
        self.webView = webView

        // Serve the folder holding index.html (the game root —
        // computed above, before the web view, for the video map).
        let server = LocalGameServer(root: gameRoot, game: game)
        // Build 40: the save-backend endpoint serves the active
        // profile's file slots, read fresh from disk per
        // request, so a save persisted mid-session is served on
        // the next load. The closure captures the game/profile
        // values (not self), so it cannot keep the player alive.
        server.saveMapProvider = { [game, profile] in
            GameSaveBackend.saveMapJSON(game: game, profile: profile)
        }
        self.server = server
        logAudioInventory(root: gameRoot)
        logMoviesInventory(root: gameRoot)
        DebugLog.log("player created game=\"\(game.title)\" engine=\(game.engine.displayName) folder=\"\(game.folderName)\" index=\"\(game.indexURL.path)\"")
        // Build 71: crash marker — a stale marker means the
        // previous session did NOT exit cleanly (kill or
        // crash). Log it and keep it for the termination
        // report, then write this session's marker. The
        // marker is written at session start so even a
        // session that dies before the game loads leaves
        // one; stopServer() deletes it on a clean exit.
        if let stale = try? String(contentsOf: Self.openSessionURL, encoding: .utf8), !stale.isEmpty {
            let desc = stale.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
            previousSessionUnclosed = desc
            DebugLog.log("previous session ended without closing (\(desc))")
        }
        let marker = "game=\(game.title)\nstarted=\(ISO8601DateFormatter().string(from: Date()))"
        try? marker.write(to: Self.openSessionURL, atomically: true, encoding: .utf8)
        // Build 71: baseline app-process memory sample, so
        // the termination report has a peak/lowest even if
        // the process dies before the first health poll.
        _ = currentMemorySample()
        // Build 27: plugin load errors reach the crash recorder —
        // but only inside the load window (the closure checks it),
        // so a plugin that throws mid-game is never auto-offed.
        consoleHandler.onPluginError = { [weak self] file, message in
            guard let self, self.loadWindowOpen else { return }
            self.crashRecorder.record(file: file, message: message)
        }
        // Build 40: the save backend's persist channel — the
        // game saving a slot posts kind 'save' and native
        // writes the profile file immediately (see
        // SaveStore.persistSaveKey / removeSaveKey). Not gated
        // on the load window: a save is a save, whenever it
        // happens. The value is never logged.
        consoleHandler.onSave = { [weak self] op, key, value in
            guard let self else { return }
            if op == "remove" {
                SaveStore.removeSaveKey(game: self.game, profile: self.profile, key: key)
            } else {
                SaveStore.persistSaveKey(game: self.game, profile: self.profile, key: key, value: value)
            }
        }
        // Build 38: remember the last scene and boot-state lines
        // for the termination report (a dead process cannot be
        // asked what scene it was in).
        consoleHandler.onBootState = { [weak self] scene, line in
            guard let self else { return }
            self.lastScene = scene
            self.lastBootStates.append(line)
            if self.lastBootStates.count > 3 { self.lastBootStates.removeFirst() }
            // Build 39/40: once the title screen is up, ask the
            // GAME what it sees — its own Continue state plus
            // the slot lists (GameSaveDiagnostics). The sync
            // read-back already verified what the stores hold;
            // this is the game's verdict on it, and the line it
            // produces is what proves the Continue fix on the
            // next log. Runs 1 s after the title scene is
            // reached so it has settled, on EVERY title entry
            // (debounced to at most once per 10 s) — build 39's
            // once-per-player flag meant a reload reused the
            // player and never re-ran the check, so the line
            // never appeared after the first title.
            if scene == "Scene_Title" {
                let now = Date()
                if self.lastTitleSaveCheck == nil
                    || now.timeIntervalSince(self.lastTitleSaveCheck!) > 10 {
                    self.lastTitleSaveCheck = now
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                        self?.checkSavesAtTitle()
                    }
                }
            }
        }
        startServer()
        startHeapPolling()
        // Build 68: the freeing-health line every 30 s —
        // same lifecycle, unconditional (no shouldLog gate).
        startHealthPolling()
        // Build 144: resume marker — the own-route build-143
        // log had no session separator and started at t=285 s
        // because the app was resumed from background, not
        // fresh-launched. Log the resume to both logs so a
        // resumed session is labelled; registered here, at
        // the end of init, so self is fully initialized.
        NotificationCenter.default.addObserver(self, selector: #selector(noteBackgrounded144), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(noteBecameActive144), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    /// Build 144: resume-marker bookkeeping (see
    /// wasBackgrounded above).
    @objc private func noteBackgrounded144() {
        wasBackgrounded = true
    }

    @objc private func noteBecameActive144() {
        guard wasBackgrounded else { return }
        wasBackgrounded = false
        let ts = ISO8601DateFormatter().string(from: Date())
        DebugLog.log("=== resumed \(ts) ===")
        DebugLog.logDiag("=== resumed \(ts) ===")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        heapTimer?.invalidate()
        healthTimer?.invalidate()
        refitWorkItem?.cancel()
    }

    /// Whether the localhost server is actually listening right
    /// now. A reload loads against it only when this is true —
    /// otherwise it restarts the server first (build 24).
    var serverIsRunning: Bool { server.isRunning }

    /// Start (or restart) the server, then load the save-sync
    /// preload page and the game — but only while the server is
    /// confirmed up and this player is still alive.
    private func startServer() {
        serverStopped = false
        server.start { [weak self] port in
            guard let self else { return }
            // The completion is dispatched to the main thread, so
            // it can land after stopServer() ran (build 23: the
            // player was torn down 26 ms after creation, and this
            // completion then loaded the preload against the dead
            // server). Never load into a torn-down player.
            guard !self.serverStopped else {
                DebugLog.log("server start completed after the player was dismissed — not loading")
                return
            }
            guard let port else {
                // No free localhost port: say so plainly instead of
                // showing a generic "could not connect" — and load
                // nothing. Try Again restarts the server (reload).
                DebugLog.log("http server failed to start — no free localhost port")
                self.isLoading = false
                self.loadError = "The game's local server couldn't start (no free port on this iPhone). Tap Try Again — the player will try to start the server again."
                return
            }
            let url = URL(string: "http://127.0.0.1:\(port)/index.html")!
            self.baseURL = url
            self.preloadURL = URL(string: "http://127.0.0.1:\(port)/__iosrpgm_preload")!
            DebugLog.log("loading preload (save sync) then game over http url=\"\(url.absoluteString)\"")
            self.webView.load(URLRequest(url: self.preloadURL!))
        }
    }

    func stopServer() {
        serverStopped = true
        baseURL = nil
        preloadURL = nil
        stopHeapPolling()
        stopHealthPolling()
        consoleHandler.flushRepeatSummary()
        // Build 71: clean exit — delete the crash marker, so
        // the next session knows this one closed properly.
        // (The terminate handler does NOT delete it: a kill
        // is not a clean exit, and the marker must survive
        // for the next launch to see it.)
        try? FileManager.default.removeItem(at: Self.openSessionURL)
        DebugLog.log("http server stopping game=\"\(game.title)\"")
        server.stop()
    }

    /// Build 34: one-line video outcome at player exit. The
    /// title-screen session start is usually evicted from the
    /// debug log by the 2000-line cap (one map load floods ~150
    /// `http 200` lines), so the video shim tracks the outcome
    /// in-page and this reads it back here, before the server
    /// stops and the web view is torn down. The evaluate is
    /// async, so the line lands after the synchronous exit
    /// lines — at the END of the file, where the cap cannot
    /// evict it. A missing shim (page never loaded) still logs
    /// one line saying so.
    func logVideoSummary() {
        webView.evaluateJavaScript(
            "window.__iosrpgmVideoSummary ? window.__iosrpgmVideoSummary() : 'video summary: no video shim (page never loaded the video script)'"
        ) { result, _ in
            if let text = result as? String {
                DebugLog.log(text)
            } else {
                DebugLog.log("video summary: unavailable (web view gone)")
            }
        }
    }

    /// Build 50: one-line error summary at player exit. The main
    /// log's 2000-line cap evicts JS error lines mid-session
    /// (build 49's EventMutiSwitch error was gone by the time
    /// Jose sent the log); this line lands at the END of the log,
    /// next to the video / heap / title exit lines, so the count
    /// + first error always survive. The full list is in
    /// Documents/iOSRPGM-errors.log (the error ring — every
    /// distinct js error / console.error this session, capped at
    /// 100 lines). The first error is truncated: the full line
    /// carries up to 8 stack frames and would flood the summary.
    func logErrorSummary() {
        let count = consoleHandler.errorCount
        if count == 0 {
            DebugLog.log("js errors: none this session")
        } else if let first = consoleHandler.firstErrorLine {
            DebugLog.log("js errors: \(count) distinct error(s) this session — first: \(first.prefix(300)) (full list in iOSRPGM-errors.log)")
        } else {
            DebugLog.log("js errors: \(count) distinct error(s) this session (full list in iOSRPGM-errors.log)")
        }
    }

    /// Build 127: re-emit the session's first-occurrence
    /// errprobe lines at player exit. The main log's 2000-line
    /// cap evicts real-time errprobe lines mid-session (build
    /// 126: armed + first occurrences had rolled off before the
    /// retained window started); the replay lands at the END of
    /// the log next to the error summary, where the cap cannot
    /// evict it. The same lines also live in
    /// Documents/iOSRPGM-diagnostics.log. A "none" line proves
    /// the replay ran and no errprobe fired.
    func logErrprobeReplay() {
        consoleHandler.flushErrprobeReplay()
    }

    /// Build 38: one heap line at player exit. Called first in
    /// onDisappear next to logVideoSummary, while the web view is
    /// still alive; the evaluate is async, so the line lands at
    /// the end of the log.
    func logHeapAtExit() {
        // Build 109: capture app memory + server bytes now,
        // while the server is alive; the evaluate is async.
        let sample = currentMemorySample()
        let foot = GameMemoryDiagnostics.currentFootprintMB()
        let serverBytes = server.bytesServedTotal
        let imageBytes = server.imageBytesServedTotal
        webView.evaluateJavaScript(GameMemoryDiagnostics.heapScript) { result, _ in
            guard let text = result as? String,
                  var reading = GameMemoryDiagnostics.parse(text, at: Date()) else {
                DebugLog.log("memory heap at exit: unavailable (web view gone)")
                return
            }
            reading.availMB = sample.availableMB
            reading.footMB = foot
            DebugLog.log("memory heap at exit: \(GameMemoryDiagnostics.describe(reading)) serverBytes=\(serverBytes) imageBytes=\(imageBytes)")
        }
    }

    /// Build 39/40: the title-screen save check
    /// (GameSaveDiagnostics). Asks the game itself —
    /// the slot lists as they actually are in the two stores
    /// (localStorage and the backend map), a per-key
    /// decompress+parse with the engine's LZString, and the
    /// live `DataManager.isAnySavefileExists()` — and logs one
    /// line with its verdict. Called 1 s after Scene_Title is
    /// reached (debounced), and at player exit (tag " (exit)")
    /// so the verdict lands at the end of the log where the
    /// 2000-line cap cannot evict it — build 39's check ran
    /// once early in the session and its line was gone by the
    /// time Jose sent the log. Read-only: it never writes
    /// localStorage or game state. Build 42: `continue` is the
    /// UNION predicate (any in-range slot in either store) —
    /// the build 40 line listed 36 slots while reporting
    /// `continue=false`, because the boolean read the map only
    /// through the shimmed exists while the lists read the
    /// union. The live engine value is logged separately as
    /// `engine=` so a divergence stays visible; `lsOnly=` /
    /// `mapOnly=` name the slots living in exactly one store.
    func checkSavesAtTitle(tag: String = "") {
        webView.evaluateJavaScript(GameSaveDiagnostics.titleCheckScript) { result, _ in
            guard let text = result as? String,
                  let data = text.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                DebugLog.log("saves: title continue check failed (no result from the game page)\(tag)")
                return
            }
            if let error = json["error"] as? String {
                DebugLog.log("saves: title continue check failed (\(error))\(tag)")
                return
            }
            let cont = (json["continue"] as? Bool) ?? false
            let engine = (json["engine"] as? Bool) ?? false
            let inRange = (json["slotsInRange"] as? [Int]) ?? []
            let above = (json["slotsAbove"] as? [Int]) ?? []
            let lsOnly = (json["lsOnly"] as? [Int]) ?? []
            let mapOnly = (json["mapOnly"] as? [Int]) ?? []
            let bad = (json["bad"] as? [String]) ?? []
            let mzZip = (json["mzZip"] as? [String]) ?? []
            // Build 47: the script has returned these since
            // build 45, but the formatter dropped them — so the
            // 21:14 device log never showed which leg carried
            // the headers. globalInfo is the count of truthy
            // entries in the engine's own _globalInfo (what
            // Continue actually sees); lsGlobal / mapGlobal say
            // whether the global info reached localStorage / was
            // served by the backend map. They ride on the title
            // line (and the exit verdict) so they survive the
            // 2000-line cap.
            let globalInfo = (json["globalInfo"] as? Int) ?? -1
            let lsGlobal = (json["lsGlobal"] as? Bool) ?? false
            let mapGlobal = (json["mapGlobal"] as? Bool) ?? false
            var line = "saves: title continue=\(cont) engine=\(engine) globalInfo=\(globalInfo) lsGlobal=\(lsGlobal) mapGlobal=\(mapGlobal) slots 1-20=\(inRange) above-20=\(above)"
            if !lsOnly.isEmpty { line += " lsOnly=\(lsOnly)" }
            if !mapOnly.isEmpty { line += " mapOnly=\(mapOnly)" }
            if let contError = json["continueError"] as? String {
                line += " continueError=\(contError)"
            }
            if !bad.isEmpty { line += " bad=[\(bad.joined(separator: ", "))]" }
            if !mzZip.isEmpty { line += " mz-zip=[\(mzZip.joined(separator: ", "))]" }
            // Build 49 (Issue 1): the isThisGameFile diagnostic
            // — the values that decide whether stock MV counts a
            // save as this game's file. Appended only when the
            // script reported them, so older pages stay readable.
            if let gid = json["globalId"] as? String, !gid.isEmpty {
                line += " gamefile globalId=\(gid)"
                if let gt = json["gameTitle"] as? String, !gt.isEmpty { line += " gameTitle=\"\(gt)\"" }
                if let lm = json["isLocalMode"] as? Bool { line += " isLocalMode=\(lm)" }
                if let hk = json["headerKeys"] as? [String], !hk.isEmpty { line += " header[8] keys=\(hk)" }
                if let hg = json["headerGlobalId"] as? String { line += " headerGlobalId=\(hg)" }
                if let ht = json["headerTitle"] as? String { line += " headerTitle=\"\(ht)\"" }
                if let tf = json["isThisGameFile8"] as? Bool { line += " isThisGameFile(8)=\(tf)" }
            }
            DebugLog.log(line + tag)
        }
    }

    /// Build 40: the exit title verdict — the same check as
    /// checkSavesAtTitle, run from onDisappear while the web
    /// view is still alive, so the Continue verdict lands at
    /// the END of the log (same pattern as logVideoSummary /
    /// logHeapAtExit). Works from any scene: the script reads
    /// the engine's own exists() check, not the title screen.
    func logTitleVerdictAtExit() {
        checkSavesAtTitle(tag: " (exit)")
    }

    /// Build 40: publish the Fill state to the page so the
    /// geometry probe can report it (see
    /// GameRotationFit.geometryLine): window.__iosrpgmFillScale
    /// (the applied factor) and window.__iosrpgmScaling
    /// ("fit"/"fill"). Called after every Fill measurement,
    /// so the page always has the current state when a
    /// picture shows or a rotation settles.
    /// Build 44: also re-publishes window.__iosrpgmFillScreen
    /// (the per-game Fill screen setting) so the flag stays
    /// current if the setting changed since the player was
    /// created. It only takes effect on the next launch -
    /// the boot poll in GameFitFix applies it, never a
    /// mid-game call, because MZ never re-lays a scene out
    /// on Graphics.resize.
    func publishFillState() {
        let scale = fillScale
        let scaling = AppSettings.shared.scaling.rawValue
        let fillScreen = AppSettings.fillScreen(for: game.folderName)
        webView.evaluateJavaScript(
            "window.__iosrpgmFillScale = \(scale); window.__iosrpgmScaling = '\(scaling)'; window.__iosrpgmFillScreen = \(fillScreen);",
            completionHandler: nil)
    }

    /// Build 40: apply a measured Fill factor. The cover
    /// factor is capped at 5% beyond the fit factor (see
    /// GameRotationFit.cappedFillFactor) — the uncapped 1.521
    /// in landscape cropped ~34% of the game height, which is
    /// the CG cut at the top and the message window cut at the
    /// bottom in Jose's photos. Logs the applied factor when
    /// Fill is the active scaling and it changed, so the next
    /// log proves the crop is bounded. Fit is untouched
    /// (the scaleEffect only applies fillScale when scaling == .fill —
    /// the factor is measured and published either way, so the probe
    /// can report it).
    /// - `cx`/`cy` (build 100): the canvas rect's left/top in
    ///   CSS px, so the canvas rect can be published in
    ///   player-view points for the on-screen pad's letterbox
    ///   placement. Points per CSS px = webView.bounds.width /
    ///   ww; the web view fills the player view, so in Fit the
    ///   web-view-point rect is the player-view rect.
    func applyMeasuredFillFactor(cw: Double, ch: Double, ww: Double, wh: Double, cx: Double = 0, cy: Double = 0) {
        let cover = max(ww / cw, wh / ch)
        let capped = GameRotationFit.cappedFillFactor(cw: cw, ch: ch, ww: ww, wh: wh)
        if AppSettings.shared.scaling == .fill, abs(capped - fillScale) > 0.01 {
            DebugLog.log("fill scale: cover=\(String(format: "%.3f", cover)) applied=\(String(format: "%.3f", capped)) (capped at 5% crop) scaling=fill")
        }
        fillScale = capped
        // Build 100: publish the canvas rect in view points.
        // Guarded on a real web-view size — before the first
        // layout the bounds are zero and the rect would be
        // meaningless.
        let viewWidth = webView.bounds.width
        if viewWidth > 0, ww > 0 {
            let pointsPerCSSPx = viewWidth / ww
            gameCanvasRect = CGRect(
                x: cx * pointsPerCSSPx, y: cy * pointsPerCSSPx,
                width: cw * pointsPerCSSPx, height: ch * pointsPerCSSPx
            )
        }
        publishFillState()
    }

    /// Build 39: re-fit the game canvas after a rotation (or any
    /// web-view size change). Called from PlayerView's
    /// .onGeometryChange on the GameWebView. There was no
    /// rotation handling at all before this: MV's canvas re-fit
    /// depends on the window resize event
    /// (Graphics._onWindowResize -> _updateAllElements), and
    /// nothing dispatched it — rotating left the game as a
    /// narrow sideways strip (Jose's 2026-12-07 video, ~2 s in).
    /// Debounced 250 ms: a rotation fires several geometry
    /// changes, and only the settled size gets a re-fit. Two
    /// parts: (1) dispatch the resize the engine already listens
    /// for, so its own listener re-fits the canvas (the injected
    /// rotation script also calls _updateAllElements directly
    /// and logs the geometry); (2) re-measure the Fill factor
    /// for the new size with the same snippet didFinish uses, so
    /// Fill doesn't keep the old orientation's zoom. Fit is
    /// untouched (fillScale stays 1). The SwiftUI scaleEffect
    /// does not change the view's size, so it cannot re-trigger
    /// this. Safe before the game loads (the evaluates no-op on
    /// a page with no canvas) and after teardown (weak self).
    func refitCanvasAfterRotation() {
        refitWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Build 46: the native half of the viewport probe —
            // the web view's rect in window coordinates, its
            // safe-area insets, the window's insets, and the
            // screen size. The build 44 log proved the canvas is
            // full-height (722x451) while the photo shows a ~21
            // CSS px black strip at the bottom; if
            // safeAreaInsets.bottom is 21 here, the strip is the
            // landscape home-indicator inset and the
            // viewport-fit=cover rewrite is the fix. One line per
            // geometry change, debounced by this work item.
            let frame = webView.convert(webView.bounds, to: nil)
            let insets = webView.safeAreaInsets
            let windowInsets = webView.window?.safeAreaInsets ?? .zero
            let windowBounds = webView.window?.bounds ?? .zero
            let screen = UIScreen.main.bounds
            // Build 50 — reconcile the build 49 contradiction:
            // the log claimed webView frame=[0,0 956x440] while
            // the photo showed it inset by ~61 pt on the sides
            // and ~19 pt at the bottom. The nominal frame is not
            // the rendered frame: log the web view's frame in its
            // superview's coordinates, the superview's own frame
            // + safeAreaInsets, and the frame in fixed screen
            // coordinates — whichever of the three is short names
            // the layer that insets it. The old fields stay, so
            // the new line is comparable with older logs.
            let superFrame = webView.superview?.frame ?? .zero
            let superInsets = webView.superview?.safeAreaInsets ?? .zero
            let screenFrame = webView.convert(webView.bounds, to: UIScreen.main.fixedCoordinateSpace)
            DebugLog.log("viewport native: webView frame=[\(Int(frame.origin.x)),\(Int(frame.origin.y)) \(Int(frame.width))x\(Int(frame.height))] window=[\(Int(windowBounds.width))x\(Int(windowBounds.height))] frameInSuperview=[\(Int(webView.frame.origin.x)),\(Int(webView.frame.origin.y)) \(Int(webView.frame.width))x\(Int(webView.frame.height))] superview=[\(Int(superFrame.origin.x)),\(Int(superFrame.origin.y)) \(Int(superFrame.width))x\(Int(superFrame.height))] superviewSafe=t:\(Int(superInsets.top)) b:\(Int(superInsets.bottom)) l:\(Int(superInsets.left)) r:\(Int(superInsets.right)) screenFrame=[\(Int(screenFrame.origin.x)),\(Int(screenFrame.origin.y)) \(Int(screenFrame.width))x\(Int(screenFrame.height))] safeAreaInsets=t:\(Int(insets.top)) b:\(Int(insets.bottom)) l:\(Int(insets.left)) r:\(Int(insets.right)) windowInsets=t:\(Int(windowInsets.top)) b:\(Int(windowInsets.bottom)) l:\(Int(windowInsets.left)) r:\(Int(windowInsets.right)) screen=\(Int(screen.width))x\(Int(screen.height)) scale=\(UIScreen.main.scale)")
            self.webView.evaluateJavaScript("window.dispatchEvent(new Event('resize'));") { _, _ in }
            self.webView.evaluateJavaScript(GameRotationFit.fillMeasureScript) { [weak self] result, _ in
                guard let self,
                      let text = result as? String,
                      let data = text.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Double],
                      let cw = json["cw"], let ch = json["ch"],
                      let ww = json["ww"], let wh = json["wh"],
                      cw > 0, ch > 0, ww > 0, wh > 0 else { return }
                // Build 40: the capped factor (see
                // applyMeasuredFillFactor), not the raw cover
                // factor — the raw 1.521 in landscape cropped
                // ~34% of the game height. Build 100: cx/cy
                // (canvas left/top) travel with the size so the
                // pad can place controls in the letterbox bars.
                Task { @MainActor in self.applyMeasuredFillFactor(cw: cw, ch: ch, ww: ww, wh: wh, cx: json["cx"] ?? 0, cy: json["cy"] ?? 0) }
            }
        }
        refitWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// Build 38: poll the JS heap every 10 s while the player is
    /// open. The script only reads (see GameMemoryDiagnostics) —
    /// the game is never touched. Readings before the game page
    /// has loaded are not recorded: the preload page has a heap
    /// too, but logging it would be noise. A poll against a dead
    /// process returns nothing and is silently skipped.
    private func startHeapPolling() {
        heapTimer?.invalidate()
        heapTimer = Timer.scheduledTimer(withTimeInterval: GameMemoryDiagnostics.pollInterval, repeats: true) { [weak self] _ in
            self?.pollHeap()
        }
    }

    /// Stop the poll (the process died, or the player is going
    /// away). The last reading is kept — the termination report
    /// and the exit line read it.
    func stopHeapPolling() {
        heapTimer?.invalidate()
        heapTimer = nil
    }

    /// Build 68: poll the freeing health every 30 s while the
    /// player is open — the same read-only heap script, but
    /// the line is written UNCONDITIONALLY (no shouldLog
    /// gate), so a freeze shows as a flat line instead of
    /// silence. The build 65 session froze imagesFreed at
    /// 6530 for ~6 minutes and the heap poll went silent
    /// because shouldLog stopped firing; this line is the
    /// evidence the next crash needs. It rides the errors
    /// ring like the heap line (the 100-line ring survives;
    /// the 2,000-line debug log does not). ~12 lines in a
    /// 6-minute session.
    private func startHealthPolling() {
        healthTimer?.invalidate()
        healthTimer = Timer.scheduledTimer(withTimeInterval: GameMemoryDiagnostics.healthInterval, repeats: true) { [weak self] _ in
            self?.pollFreeingHealth()
        }
    }

    /// Stop the health poll (the process died, or the player
    /// is going away). Same lifecycle as the heap poll.
    func stopHealthPolling() {
        healthTimer?.invalidate()
        healthTimer = nil
    }

    private func pollFreeingHealth() {
        guard didLoadGame else { return }
        // Build 71: mark the post-burst folder baseline the
        // first time the health poll runs with uptime >= 30 s
        // (the burst is the first ~30 s; the folders served
        // after that are the post-burst window the health
        // line reports).
        if !postBurstBaselineMarked, Date().timeIntervalSince(playerOpenedAt) >= 30 {
            postBurstBaselineMarked = true
            server.markPostBurstBaseline()
        }
        webView.evaluateJavaScript(GameMemoryDiagnostics.heapScript) { [weak self] result, _ in
            guard let self, let text = result as? String,
                  let reading = GameMemoryDiagnostics.parse(text, at: Date()) else { return }
            // The health poll keeps the termination report's
            // last-heap reading fresh (at most 30 s old) even
            // when the gated heap poll has gone silent.
            self.lastHeapReading = reading
            // Build 71: the health line now carries the
            // post-burst served folders and the app-process
            // memory sample (available / peak / lowest).
            // Sampled once per poll, so the two lines match.
            let sample = self.currentMemorySample()
            let folders = self.server.postBurstFolderCounts
            let health = GameMemoryDiagnostics.healthLine(
                for: reading, postBurstFolders: folders, memory: sample,
                serverBytes: self.server.bytesServedTotal,
                imageBytes: self.server.imageBytesServedTotal)
            DebugLog.log(health)
            DebugLog.logError(health)
        }
    }

    private func pollHeap() {
        guard didLoadGame else { return }
        webView.evaluateJavaScript(GameMemoryDiagnostics.heapScript) { [weak self] result, _ in
            guard let self, let text = result as? String,
                  var reading = GameMemoryDiagnostics.parse(text, at: Date()) else { return }
            // Build 109: measured app headroom + footprint ride
            // the heap line next to the nominal-px counters.
            reading.availMB = self.currentMemorySample().availableMB
            reading.footMB = GameMemoryDiagnostics.currentFootprintMB()
            self.lastHeapReading = reading
            // Build 146: stuck detector — the interpreter index
            // unchanged across two 10 s polls while an event is
            // running (see checkStuckDetector).
            self.checkStuckDetector(reading: reading)
            // Build 152: log when the pending autorun pages
            // change (e.g. Map388 EV001 p2 -> p3 at var100=1279)
            // — the heap line carries the pages, but a change
            // deserves its own diagnostics line. Fires on change
            // only, so it does not flood the 500-line file.
            let autoPagesKey = (reading.mapId.map(String.init) ?? "?") + ":" + (reading.autoPages ?? "")
            if autoPagesKey != self.lastAutoPagesKey {
                self.lastAutoPagesKey = autoPagesKey
                if let pages = reading.autoPages, !pages.isEmpty, let mapId = reading.mapId {
                    DebugLog.logDiag("autorun pages: map=\(mapId) \(pages)")
                }
            }
            if !reading.hasPerfMemory, !self.perfMemoryUnavailableLogged {
                self.perfMemoryUnavailableLogged = true
                DebugLog.log("memory heap: performance.memory unavailable in this web view — falling back to image counts")
            }
            if GameMemoryDiagnostics.shouldLog(reading, lastLogged: self.lastLoggedHeapReading) {
                self.lastLoggedHeapReading = reading
                // Build 63: the heap line ALSO rides the errors
                // ring (100 lines, never evicted by the image
                // flood), so the memory diagnostic survives even
                // when the main log is full of http 200 lines.
                // Same pattern as the choice-fade lines.
                let heapLine = GameMemoryDiagnostics.line(
                    for: reading,
                    serverBytes: self.server.bytesServedTotal,
                    imageBytes: self.server.imageBytesServedTotal)
                DebugLog.log(heapLine)
                DebugLog.logError(heapLine)
            }
        }
    }

    /// Build 146: stuck detector, driven by the 10 s heap poll.
    /// Polls are 10 s apart, so the same interpreter key at two
    /// consecutive polls means the index has not moved for
    /// >= 10 s. Fires only for a stuck candidate (an event is
    /// running, the game is not in a message/choice, and the
    /// interpreter is not in a timed wait — see
    /// Reading.isStuckCandidate). A parked interpreter that
    /// resumes resets the state; a new stuck dumps once. The
    /// dump rides the persistent diagnostics file (logDiag),
    /// not the capped JS channel, so it survives the session.
    private func checkStuckDetector(reading: GameMemoryDiagnostics.Reading) {
        guard reading.isStuckCandidate, let key = reading.interpStuckKey else {
            lastInterpKey = nil
            lastInterpKeySince = nil
            stuckDumpedKey = nil
            return
        }
        if key == lastInterpKey {
            if let since = lastInterpKeySince,
               Date().timeIntervalSince(since) >= 10,
               stuckDumpedKey != key {
                stuckDumpedKey = key
                DebugLog.logDiag(reading.stuckDumpLine())
                // Build 149: unstuck — a route wait parked for a
                // full 10 s with the player frozen is a wedged
                // move route (the 411 restroom: event 12 ordered
                // into an impassable tile; the interpreter
                // survives a teleport because Game_Map.setup
                // never resets it). Build 150: SKIP the wedged
                // move-route block (advance _index past the 205
                // Set Move Route and its 505 continuations, clear
                // _waitMode) instead of clearing the interpreter —
                // the clear let the unconditional autorun
                // re-trigger and wedge again (build 149 device
                // test: unstuck fired, result=cleared, but the
                // exit heap was back at 411:27:22 wait=route).
                // Skipping lets the event continue to its next
                // command (Play SE, Fadeout, player route,
                // Transfer to 395), so the scene completes and
                // the player ends up on 395 instead of looping.
                // Only a route wait with a frozen player;
                // anything else is dumped, never cleared.
                if reading.intWaitMode == "route", reading.canMove == false {
                    unstickInterpreter(reading: reading)
                }
            }
        } else {
            lastInterpKey = key
            lastInterpKeySince = Date()
            stuckDumpedKey = nil
        }
    }

    /// Build 149: clear a wedged map interpreter. Build 150:
    /// SKIP the wedged move-route block instead — advance _index
    /// past the 205 Set Move Route and its 505 continuations and
    /// clear _waitMode, so the event continues to its next command
    /// (the scene completes and transfers, instead of the
    /// unconditional autorun re-triggering and wedging again).
    /// Falls back to the engine's Game_Interpreter.clear() when
    /// the current command is not a 205/505 block. Logs the
    /// outcome to the persistent diagnostics file so the device
    /// log proves it fired.
    private func unstickInterpreter(reading: GameMemoryDiagnostics.Reading) {
        let key = reading.interpStuckKey ?? "?"
        let script = """
        (function(){ try {
          var ip = (typeof $gameMap !== 'undefined' && $gameMap) ? $gameMap._interpreter : null;
          if (!ip) return 'no-interpreter';
          if (!ip._list || ip._waitMode !== 'route') return 'not-route-wait';
          var list = ip._list, i = ip._index, start = i;
          while (i < list.length && (list[i].code === 205 || list[i].code === 505)) i++;
          if (i > start) {
            ip._index = i; ip._waitMode = ''; ip._waitCount = 0;
            return 'skipped:' + start + '->' + i;
          }
          if (typeof ip.clear === 'function') { ip.clear(); return 'cleared-fallback'; }
          return 'no-clear';
        } catch(e){ return 'error:' + e.message; } })()
        """
        webView.evaluateJavaScript(script) { result, _ in
            let outcome = (result as? String) ?? "?"
            DebugLog.logDiag("unstick: skipped route key=\(key) wait=route canMove=0 result=\(outcome)")
        }
    }

    /// Build 38: when the web content process dies, the existing
    /// one-line log and error UI stay exactly as they are — this
    /// only ADDS a block with what the next diagnosis needs:
    /// uptime, the last heap reading and its age, the last scene
    /// the boot diagnostics saw, how many images the server had
    /// served, and the last boot-state lines. Everything here is
    /// state recorded while the game was alive.
    func logTerminationReport() {
        let uptime = Int(Date().timeIntervalSince(playerOpenedAt))
        let age = lastHeapReading.map { Int(Date().timeIntervalSince($0.at)) }
        let lines = GameMemoryDiagnostics.terminationLines(
            uptimeSeconds: uptime,
            lastReading: lastHeapReading,
            lastReadingAgeSeconds: age,
            scene: lastScene,
            lastBootStates: lastBootStates,
            imageServeCount: server.imageServeCount,
            uniqueImageCount: server.uniqueImageCount,
            // Build 71: the previous-session marker, the
            // app-process memory sample (kill-time available
            // + session peak/lowest), the cumulative top
            // served folders, and the oversize-image count +
            // px. The server is still alive here (a kill is
            // not a clean exit), so its counters are intact.
            previousSessionUnclosed: previousSessionUnclosed,
            memory: currentMemorySample(),
            folderCounts: server.cumulativeFolderCounts,
            oversizeCount: server.oversizeImageCount,
            oversizePx: server.oversizeImageTotalPx,
            serverBytes: server.bytesServedTotal,
            imageBytes: server.imageBytesServedTotal,
            // Build 133, item 4: the last 50 JS lines
            // received before the kill (native ring buffer).
            lastJSRingLines: consoleHandler.lastJSLines
        )
        for line in lines { DebugLog.log(line) }
        // Build 63: the termination block ALSO rides the errors
        // ring — it is the single most valuable block when the
        // process dies, and the main log may have evicted it
        // behind the image flood by the time Jose sends the log.
        // The last-heap line carries the reading's own
        // timestamp (see GameMemoryDiagnostics), so a stale
        // reading is distinguishable from a frozen cache.
        for line in lines { DebugLog.logError(line) }
    }

    /// One-line summary of what is actually on disk for the two
    /// audio files the build 12 log showed 404ing (audio/bgm/
    /// 悲しみを越えて.m4a and audio/se/文字响声_1_键盘.m4a), plus how
    /// many files each audio folder holds. Answers, without anyone
    /// having to browse Japanese filenames in Files, whether the
    /// game ships .m4a at all, ships only .ogg, or still has the
    /// encrypted .rpgmvm the decrypter should have handled.
    private func logAudioInventory(root: URL) {
        let fm = FileManager.default
        func extensionsPresent(dir: String, base: String) -> [String] {
            let folder = root.appendingPathComponent(dir)
            guard let files = try? fm.contentsOfDirectory(atPath: folder.path) else { return [] }
            return files
                .filter { $0.hasPrefix(base + ".") }
                .map { String($0.dropFirst(base.count + 1)) }
                .sorted()
        }
        func fileCount(in dir: String) -> String {
            guard let files = try? fm.contentsOfDirectory(
                atPath: root.appendingPathComponent(dir).path
            ) else { return "folder missing" }
            return "\(files.count) files"
        }
        let bgm = extensionsPresent(dir: "audio/bgm", base: "悲しみを越えて")
        let se = extensionsPresent(dir: "audio/se", base: "文字响声_1_键盘")
        DebugLog.log(
            "audio inventory bgm/悲しみを越えて.* = \(bgm.isEmpty ? "none" : bgm.joined(separator: ","))"
            + " (audio/bgm: \(fileCount(in: "audio/bgm")));"
            + " se/文字响声_1_键盘.* = \(se.isEmpty ? "none" : se.joined(separator: ","))"
            + " (audio/se: \(fileCount(in: "audio/se")))"
        )
    }

    /// Movies inventory (build 25): what video files the game
    /// actually ships, with each file's real container/codec
    /// probed from its header — so a title movie that doesn't
    /// play can be diagnosed from the log instead of guessed
    /// from the extension. See MediaConverter.
    private func logMoviesInventory(root: URL) {
        for line in MediaConverter.inventoryLines(gameRoot: root) {
            DebugLog.log(line)
        }
    }

    /// One press/release of a bound action: standard buttons go
    /// through `__rpgInput`, custom letter keys through `__rpgKey`
    /// with their native keyCode. The pad and the physical
    /// controller both send through here.
    func sendAction(_ action: GameAction, pressed down: Bool) {
        webView.evaluateJavaScript(GameInput.javaScript(for: action, pressed: down), completionHandler: nil)
    }

    /// Push the current keybinds' remap table into the page, so a
    /// keyboard key bound to a different action triggers that
    /// action. Called when the game page finishes loading and
    /// whenever the editor saves (via refreshKeyBindings).
    func applyKeyBindings() {
        webView.evaluateJavaScript(GameInput.remapScript(for: keyBindings), completionHandler: nil)
    }

    /// Reload the bindings from the store (the editor saves there)
    /// and apply them to the page and the pad.
    func refreshKeyBindings() {
        keyBindings = KeyBindingsStore.bindings(for: game.folderName)
        applyKeyBindings()
    }

    func reload() {
        loadError = nil
        isLoading = true
        preloadDone = false
        // Build 40: a reload reuses this player — reset the
        // title-check debounce so the reloaded title re-runs
        // the check (build 39's once-per-player flag meant it
        // never did, so the line never appeared after the
        // first title).
        lastTitleSaveCheck = nil
        DebugLog.log("reload tapped game=\"\(game.title)\"")
        // Build 38: the poll stops when the process dies — restart
        // it for the reloaded page (idempotent when already running).
        startHeapPolling()
        // Build 68: same for the freeing-health poll.
        startHealthPolling()
        if serverIsRunning, let preloadURL {
            // Re-run the save sync first (it may have changed while
            // the player was open — e.g. a profile import), then the
            // game page.
            DebugLog.log("loading preload (save sync) then game")
            webView.load(URLRequest(url: preloadURL))
        } else if serverIsRunning, let baseURL {
            DebugLog.log("loading game over http url=\"\(baseURL.absoluteString)\"")
            webView.load(URLRequest(url: baseURL))
        } else {
            // The server is not listening (build 23: Try Again
            // loaded against the stopped server and failed -1004
            // every time). Restart it first — the game loads from
            // the start completion, only once the server is up.
            DebugLog.log("reload: server not running — restarting it before loading")
            startServer()
        }
    }

    // MARK: - JavaScript evaluation

    /// Evaluate JS in the game's web view and return the raw
    /// result (nil when it fails). Used by the Trainer. All calls
    /// are wrapped in try/catch by the caller.
    func evalJS(_ script: String) async -> Any? {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(script) { result, error in
                if let error {
                    DebugLog.log("evalJS error: \(error)")
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: result)
            }
        }
    }

    /// Send a key press to the game (from the on-screen keyboard):
    /// keydown, then keyup 100 ms later, matching the gamepad's
    /// minimum press — RPG Maker polls Input state once per frame,
    /// so a tap shorter than one frame is never seen. The bridge's
    /// __rpgKey dispatches the events (see GameInput.swift).
    func sendKey(_ code: Int) {
        guard code > 0 else { return }
        webView.evaluateJavaScript("window.__rpgKey && window.__rpgKey(\(code), true)") { _, _ in }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            self?.webView.evaluateJavaScript("window.__rpgKey && window.__rpgKey(\(code), false)") { _, _ in }
        }
    }

    // MARK: - Save sync (preload / export)

    /// The preload page has finished: import the active profile's
    /// files into localStorage, then load the game. If the profile
    /// has no files, the existing localStorage (if any) is kept and
    /// migrated into the profile — that's how saves made before
    /// build 23 survive the switch to files (see SaveStore).
    /// The sync never blocks playing: on any failure the game
    /// still loads, and the failure is in the debug log.
    func preloadDidFinish() {
        guard !preloadDone else { return }
        preloadDone = true
        DebugLog.log("preload finished, syncing saves for profile \"\(profile)\"")
        Task {
            await SaveStore.syncBeforeLaunch(game: game, profile: profile, from: webView)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if let baseURL {
                    DebugLog.log("save sync done, loading \(baseURL)")
                    webView.load(URLRequest(url: baseURL))
                } else {
                    // No server: load the game page by file URL.
                    DebugLog.log("save sync done, loading by file URL")
                    webView.loadFileURL(game.indexURL, allowingReadAccessTo: game.folderURL)
                }
            }
        }
    }

    /// Export the game's localStorage save keys back to the active
    /// profile's files. Runs when the player exits to the library
    /// (PlayerView.onDisappear). Atomic per file (write to temp,
    /// then move), so the sync can never lose a save.
    func exportSaves() async {
        let count = await SaveStore.exportCurrent(game: game, profile: profile, from: webView)
        DebugLog.log("save export on exit: \(count) key(s) to profile \"\(profile)\" for \"\(game.folderName)\"")
    }

    /// Turn off the plugins that crashed during load, this session
    /// (build 27). Runs when the player exits — the game page is
    /// already gone, so flipping plugins.js is safe. A no-op when
    /// nothing crashed. The file work runs off the main thread:
    /// plugins.js can be megabytes.
    func applyPluginCrashOffs() async {
        guard !crashRecorder.isEmpty else { return }
        let crashes = crashRecorder.crashes
        let game = self.game
        await Task.detached(priority: .utility) {
            PluginCompatibilityChecker.applyCrashOffs(game: game, crashes: crashes)
        }.value
    }
}

/// SwiftUI wrapper around the player's web view.
struct GameWebView: UIViewRepresentable {
    @ObservedObject var player: GamePlayer

    func makeCoordinator() -> Coordinator { Coordinator(player: player) }

    func makeUIView(context: Context) -> WKWebView {
        let webView = player.webView
        webView.navigationDelegate = context.coordinator
        // Build 57 — native focus attempt (see Coordinator.
        // webViewTapped): a tap asks the webview to become first
        // responder so document.hasFocus() can become true.
        // cancelsTouchesInView=false so the game's own touch
        // handling still receives the tap.
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.webViewTapped(_:)))
        tap.cancelsTouchesInView = false
        webView.addGestureRecognizer(tap)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let player: GamePlayer

        init(player: GamePlayer) { self.player = player }

        // Build 57 — native focus attempt. document.hasFocus()
        // is false forever in this webview (see
        // GameSplashWatchdog.swift), which freezes every scene
        // update. A tap asks the webview to become first
        // responder so hasFocus() itself can become true. Best
        // effort — the JS isGameActive wrap is the guarantee.
        @objc func webViewTapped(_ sender: UITapGestureRecognizer) {
            sender.view?.becomeFirstResponder()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // The preload page (a blank document from the game
            // origin, /__iosrpgm_preload): run the save sync, then
            // load the game. The game page's didFinish runs the
            // normal work below. A reload resets preloadDone, so
            // the sync re-runs then too.
            if webView.url?.path == "/__iosrpgm_preload" {
                DebugLog.log("didFinish preload")
                player.preloadDidFinish()
                return
            }
            DebugLog.log("didFinish navigation")
            Task { @MainActor in
                self.player.isLoading = false
                self.player.didLoadGame = true
                // Build 27: plugin errors in the next 5 s still
                // count as load crashes (title-scene init).
                self.player.loadWindowEnd = Date().addingTimeInterval(5)
                // Install the keybind remap table now that the game
                // page exists (the bridge script defined the
                // listener at document start; the table itself is
                // applied here and on every editor save).
                self.player.applyKeyBindings()
            }
            measureFillScale(in: webView)
            // Auto backup saves (Settings): zip the profile's
            // save files now, before this session's play overwrites
            // anything. A failure only logs — it never blocks the
            // game.
            if AppSettings.shared.autoBackupSaves {
                SaveBackupManager.backupForGame(self.player.game)
            }
        }

        /// Fill scaling: the engine letterboxes its canvas inside
        /// the window (bars on the sides or top/bottom). Measure the
        /// canvas rect vs the window and work out the zoom that
        /// would make the canvas cover the screen. Fit ignores it;
        /// Fill applies it as a centred scaleEffect (see PlayerView).
        /// Retries once after 2s — the canvas may not exist yet at
        /// didFinish for a slow-loading game.
        private func measureFillScale(in webView: WKWebView) {
            // Build 39: the measurement lives in GameRotationFit
            // now — the rotation re-fit reuses the same snippet,
            // so the two call sites cannot drift apart.
            let js = GameRotationFit.fillMeasureScript
            let measure: () -> Void = {
                webView.evaluateJavaScript(js) { [weak self] result, _ in
                    guard let self,
                          let text = result as? String,
                          let data = text.data(using: .utf8),
                          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Double],
                          let cw = json["cw"], let ch = json["ch"],
                          let ww = json["ww"], let wh = json["wh"],
                          cw > 0, ch > 0, ww > 0, wh > 0 else { return }
                    // Build 40: the capped factor, via
                    // GamePlayer.applyMeasuredFillFactor — the
                    // raw cover factor (1.521 in landscape)
                    // cropped ~34% of the game height. Build
                    // 100: cx/cy travel with the size so the
                    // pad can place controls in the bars.
                    Task { @MainActor in self.player.applyMeasuredFillFactor(cw: cw, ch: ch, ww: ww, wh: wh, cx: json["cx"] ?? 0, cy: json["cy"] ?? 0) }
                }
            }
            measure()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { measure() }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            DebugLog.log("didFail navigation error=\"\(error.localizedDescription)\" (\( (error as NSError).domain) \((error as NSError).code))")
            Task { @MainActor in
                self.player.isLoading = false
                self.player.loadError = self.errorText(for: error)
            }
        }

        func webView(
            _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error
        ) {
            DebugLog.log("didFailProvisionalNavigation error=\"\(error.localizedDescription)\" (\( (error as NSError).domain) \((error as NSError).code))")
            Task { @MainActor in
                self.player.isLoading = false
                self.player.loadError = self.errorText(for: error)
            }
        }

        /// The error text for a failed load. A -1004 ("Could not
        /// connect to the server") while the local server isn't
        /// listening is the server's failure, not the game's — say
        /// so, and say Try Again restarts it (build 23 showed the
        /// bare -1004 for a server that had been stopped by the
        /// player's own teardown, which said nothing useful).
        private func errorText(for error: Error) -> String {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCannotConnectToHost
                && !player.serverIsRunning {
                return "The game's local server stopped before the game could load. Tap Try Again — the player will restart the server first."
            }
            return error.localizedDescription
        }

        /// The web content process died (most commonly the OS killed
        /// it for memory — a heavy game can do this on boot). The app
        /// itself did not crash, so do NOT leave a blank screen: show
        /// the error UI with Try Again, and log it so the cause can
        /// be diagnosed from the debug log.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            DebugLog.log("webContentProcessDidTerminate — game process stopped (often out of memory)")
            // Build 38: the termination report (uptime, last heap
            // reading + age, last scene, image serves, last boot
            // states). The line and error text above are unchanged,
            // and there is still no auto-reload. Stop the heap poll
            // — the process is dead; reload() restarts it.
            player.logTerminationReport()
            player.stopHeapPolling()
            player.stopHealthPolling()
            Task { @MainActor in
                self.player.isLoading = false
                self.player.loadError = "The game process stopped — this usually means it ran out of memory. Try reloading, and if it keeps happening, tell Kairi at what point it stops."
            }
        }

        /// The game is served from http://127.0.0.1 by the embedded
        /// server (or, as a fallback, from file://). Anything else
        /// leaving (a plugin link, for example) opens in Safari
        /// instead of navigating the game view away.
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            if let url = navigationAction.request.url {
                if url.scheme == "about" || url.scheme == "file" { decisionHandler(.allow); return }
                if url.scheme == "http" && (url.host == "127.0.0.1" || url.host == "localhost") {
                    decisionHandler(.allow)
                    return
                }
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        }
    }
}

/// Full-screen player: the game fills the screen. The ONLY UI over
/// the game is the floating ball menu (FloatingBallMenu) — the old
/// top bar (back / reload / gamepad toggle / controller name) is
/// gone; everything it did lives in the ball menu now (Reload,
/// Gamepad, Exit). The optional on-screen pad and the
/// optional on-screen keyboard sit below it.
struct PlayerView: View {
    let game: GameInfo
    let onExit: () -> Void

    @StateObject private var player: GamePlayer
    @StateObject private var controllers = GameControllerManager()
    @ObservedObject private var settings = AppSettings.shared
    @State private var showPad = false
    @State private var keyboardOn = false
    @State private var keyboardEcho = ""
    @State private var showExitConfirm = false
    @State private var showSettings = false
    @State private var showTrainer = false
    @State private var showKeybinds = false
    /// The visual pad layout (build 28): positions + looks, per game.
    @State private var padLayout: PadLayout
    /// Visual edit mode (ball → Edit Controls).
    @State private var editingPad = false
    /// The button whose Edit Button sheet is open, if any.
    @State private var editingButtonId: UUID?
    /// When this session started, for the play-time counter.
    @State private var sessionStartedAt: Date?

    init(game: GameInfo, onExit: @escaping () -> Void) {
        self.game = game
        self.onExit = onExit
        // Log BEFORE GamePlayer is created: in build 11 the first
        // log line was inside GamePlayer.init, after the WKWebView
        // setup — so a crash in that setup left no log at all.
        DebugLog.log("opening game \"\(game.title)\" folder=\"\(game.folderName)\" profile=\"\(SaveStore.activeProfile(for: game))\"")
        _player = StateObject(wrappedValue: GamePlayer(game: game, profile: SaveStore.activeProfile(for: game)))
        let bindings = KeyBindingsStore.bindings(for: game.folderName)
        _padLayout = State(initialValue: PadLayoutStore.layout(for: game.folderName, bindings: bindings, scale: AppSettings.shared.padSize))
    }

    var body: some View {
        ZStack {
            GameWebView(player: player)
                .ignoresSafeArea()
                // Fill scaling: zoom the letterboxed canvas to cover
                // the screen (factor measured from the game's own
                // canvas). Fit leaves the web view untouched.
                .scaleEffect(settings.scaling == .fill ? player.fillScale : 1)
                .clipped()
                // Build 39: rotation re-fit. The web view's size
                // changes on rotation; without this nothing told
                // the game, so its canvas kept the old size and
                // the game showed as a narrow sideways strip.
                // onGeometryChange reports the layout size (the
                // scaleEffect above is a rendering transform and
                // does not change it), and the player debounces
                // and re-fits from there.
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { _ in
                    player.refitCanvasAfterRotation()
                }

            // "Touch game while pad is open" off: the pad takes over
            // the screen — taps anywhere except the pad buttons and
            // the floating ball are swallowed instead of reaching
            // the game. Sits above the web view but below the ball
            // and the pad.
            if showPad && !settings.touchWithPad {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {}
                    .ignoresSafeArea()
            }

            if player.isLoading {
                ProgressView()
                    .progressViewStyle(.circular)
                    .controlSize(.large)
            }

            if let error = player.loadError {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle)
                    Text("This game didn't load")
                        .font(.headline)
                    Text(error)
                        .font(.caption)
                        .multilineTextAlignment(.center)
                    Button("Try Again") { player.reload() }
                        .buttonStyle(.borderedProminent)
                }
                .padding()
                .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 16))
                .padding()
            }

            // The floating ball is the only in-game UI. Drag it to
            // any edge; tap it for the menu. It sits above the
            // touch-swallowing layer so it stays tappable while the
            // pad is open.
            // Build 83: hidden entirely (ball AND pill) while the
            // visual editor is open — a dragged button could go
            // under the pill or the ball, where it cannot be seen
            // or positioned. The Edit Controls top bar is the only
            // chrome in edit mode; the ball returns when it closes.
            if !editingPad {
                FloatingBallMenu(
                    showPad: $showPad,
                    keyboardOn: $keyboardOn,
                    controllerName: controllers.controllerName,
                    onSettings: { showSettings = true },
                    onTrainer: { showTrainer = true },
                    onKeybinds: { showKeybinds = true },
                    onEditControls: { editingPad = true; showPad = true },
                    onReload: { player.reload() },
                    onExit: { showExitConfirm = true }
                )
            }

            // The on-screen pad, positioned from the per-game
            // layout (build 28). In edit mode it is replaced by
            // the edit overlay, which shows the same buttons
            // draggable instead of pressable.
            if showPad && !editingPad {
                GamepadOverlay(
                    send: { player.sendAction($0, pressed: $1) },
                    layout: padLayout,
                    bindings: player.keyBindings,
                    scale: settings.padSize,
                    opacity: settings.padOpacity,
                    hapticsEnabled: settings.hapticsEnabled,
                    // Build 101: the canvas rect in BOTH scalings,
                    // so controls move into the letterbox bars
                    // instead of over the game. Build 100 passed
                    // it only in Fit ("Fill has no bars") — but
                    // Fill DOES letterbox in portrait (it caps at
                    // 5% crop, so there is still a black band
                    // above and below the game), and Jose's
                    // scaling IS Fill, so pass 2 never ran for
                    // him and his Escape stayed on the canvas.
                    // The measured rect IS the game content in
                    // both modes (the canvas element is
                    // game-content-sized and centred), and the
                    // bar pass itself decides whether a bar is
                    // tall enough — in landscape Fill the bars
                    // are ~0 pt, so nothing moves, correctly.
                    gameCanvasRect: player.gameCanvasRect
                )
            }
            if editingPad {
                PadEditOverlay(
                    layout: $padLayout,
                    bindings: player.keyBindings,
                    scale: settings.padSize,
                    onEditButton: { editingButtonId = $0 },
                    onAdd: { addPadButton() },
                    onReset: { resetPadLayout() },
                    onDone: { editingPad = false; savePadLayout() },
                    onChanged: { savePadLayout() },
                    // Build 101: the canvas rect in BOTH scalings
                    // (see the GamepadOverlay call site above —
                    // Fill letterboxes too, and Jose's scaling
                    // is Fill), so the editor previews the same
                    // bar placement the live pad will show.
                    gameCanvasRect: player.gameCanvasRect
                )
            }

            VStack {
                Spacer()
                if keyboardOn {
                    // A UITextField used only as a key sink: it
                    // becomes first responder so the iOS keyboard
                    // appears, and every character typed is sent to
                    // the game as a key press (see PlayerOverlay).
                    // It is 1pt tall and invisible — the keyboard
                    // itself is the UI. The bar above it echoes the
                    // last few characters typed, so Jose can see
                    // what reached the game.
                    VStack(spacing: 0) {
                        HStack {
                            Text(keyboardEcho.isEmpty ? "Keyboard — type to send keys to the game" : keyboardEcho)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            Button("Hide") { keyboardOn = false }
                                .font(.caption.weight(.semibold))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial)
                        GameKeyboardBridge(
                            active: keyboardOn,
                            onKey: { player.sendKey($0) },
                            onText: { text in
                                keyboardEcho = (keyboardEcho + text).suffix(24).description
                            }
                        )
                        .frame(height: 1)
                    }
                }
            }
        }
        // Build 50 — borders (Issue 2): the container ignores
        // the safe area, so the web view reaches the left, right
        // and bottom edges. Build 49's photos proved the
        // container was insetting it by the window's safe-area
        // insets (l:62 r:62 b:20) even though the web view itself
        // ignores the safe area and the log claimed a full-window
        // frame — the web view's own modifier was not enough.
        // The host background is black (was cyan, diagnostic
        // only): after the fix the frame is the game full-height
        // with thin BLACK letterbox bars on the sides only — the
        // Full-height look. Do NOT turn on Fill to kill the side
        // bars (separate option with known regressions).
        .ignoresSafeArea()
        .background(Color.black)
        .statusBarHidden()
        .confirmationDialog("Leave this game?", isPresented: $showExitConfirm) {
            Button("Leave Game", role: .destructive) { onExit() }
            Button("Stay", role: .cancel) {}
        } message: {
            // Saves happen when the game itself saves (save points /
            // save menu), not on exit — leaving is always safe, and
            // leaving now exports localStorage to the profile files.
            Text("Your saves are kept — leaving exports them to your save profile.")
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(settings: settings, currentGame: game)
                .onDisappear {
                    // Build 100: the Movement control picker in
                    // Settings writes the game's pad layout
                    // directly (PadLayoutStore), so the live pad
                    // must re-read it when the sheet closes —
                    // otherwise the D-pad/joystick switch would
                    // not apply until the next game open.
                    padLayout = PadLayoutStore.layout(for: game.folderName, bindings: player.keyBindings, scale: settings.padSize)
                }
        }
        .sheet(isPresented: $showTrainer) {
            TrainerView(game: game) { script in
                await player.evalJS(script)
            }
        }
        .sheet(isPresented: $showKeybinds) {
            // The editor is a sheet over the running game — it
            // never reloads or restarts it. Every save refreshes
            // the page's remap table and the controller mapping
            // live, so a new bind works the moment the sheet
            // closes.
            NavigationStack {
                KeybindsView(game: game, controllerManager: controllers) {
                    player.refreshKeyBindings()
                    controllers.bindings = player.keyBindings
                    syncPadLayout()
                    savePadLayout()
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { editingButtonId != nil },
            set: { if !$0 { editingButtonId = nil } }
        )) {
            // The Edit Button sheet (build 28): appearance + key
            // mapping for one pad button, over the running game.
            // Every change saves the layout and refreshes the
            // bindings live, so a remapped button works the moment
            // the sheet closes.
            if let buttonId = editingButtonId {
                PadButtonEditorView(game: game, buttonId: buttonId, layout: $padLayout) {
                    player.refreshKeyBindings()
                    controllers.bindings = player.keyBindings
                    syncPadLayout()
                    savePadLayout()
                }
            }
        }
        // Build 103: the Appearance picker must stick in the
        // Player too, not just the Library. A full-screen cover
        // does not reliably inherit the presenter's
        // preferredColorScheme, so the modifier goes on this
        // view's own root as well.
        .preferredColorScheme(settings.appearance.colorScheme)
        .onChange(of: settings.padSize) { _, newScale in
            // Build 83: the pad-size slider grows every button but
            // not the spacing between them — a layout that was fine
            // at 1.0x can overlap at 1.4x. Re-derive the positions
            // when (and only when) the layout is actually broken
            // at the new size; a valid dragged layout is untouched.
            padLayout = PadLayoutStore.repaired(padLayout, scale: newScale)
            savePadLayout()
        }
        .onAppear {
            controllers.onAction = { action, pressed in player.sendAction(action, pressed: pressed) }
            controllers.bindings = player.keyBindings
            controllers.start()
            UIApplication.shared.isIdleTimerDisabled = true
            sessionStartedAt = Date()
            showPad = settings.autoActivatePad
            // Auto-rotate off: lock to landscape while a game is open.
            AppDelegate.orientationLock = settings.autoRotate ? .all : .landscape
            // Build 57 — native focus attempt: ask the webview
            // to become first responder now that it is in the
            // window, so document.hasFocus() can become true.
            // Best effort; the JS isGameActive wrap is the
            // guarantee.
            player.webView.becomeFirstResponder()
        }
        .onDisappear {
            // Build 34: video outcome first — the evaluate is
            // async and must start while the web view is still
            // alive; its line lands at the end of the log.
            player.logVideoSummary()
            // Build 38: same pattern for the heap — one final
            // reading at exit, while the web view is still alive.
            player.logHeapAtExit()
            // Build 40: same pattern for the title verdict — the
            // Continue state at exit, while the web view is still
            // alive, so the line lands at the end of the log
            // where the cap cannot evict it.
            player.logTitleVerdictAtExit()
            // Build 50: same pattern for the error summary — the
            // count + first JS error at exit, so the exact
            // message survives the 2000-line cap (the full list
            // is in iOSRPGM-errors.log).
            player.logErrorSummary()
            // Build 127: same pattern for the errprobe replay —
            // first-occurrence errprobe lines at exit, so the
            // masked-error context survives even when the
            // real-time lines rolled off mid-session.
            player.logErrprobeReplay()
            if let started = sessionStartedAt {
                AppSettings.addPlayTime(Date().timeIntervalSince(started), for: game.folderName)
                sessionStartedAt = nil
            }
            DebugLog.log("player disappeared game=\"\(game.title)\"")
            // Export the session's saves to the profile files
            // before the web view is torn down — after this the
            // localStorage is gone, so this is the last chance.
            // Only when the game actually loaded, though: a player
            // that died before loading has no session saves, and a
            // failed-load exit must never touch the profile (build
            // 23 logged "save export on exit: 0 keys" on every
            // failed launch — the export writes nothing when empty,
            // but the export is now skipped outright instead).
            if player.didLoadGame {
                Task {
                    await player.exportSaves()
                }
            } else {
                DebugLog.log("player disappeared before the game loaded — no save export (profile untouched)")
            }
            // Build 27: turn off any plugin that crashed during
            // load, with the real error recorded. Applies even when
            // the game never finished loading — that is the boot-crash
            // case. A no-op when nothing crashed.
            Task {
                await player.applyPluginCrashOffs()
            }
            player.stopServer()
            controllers.releaseAll()
            controllers.stop()
            UIApplication.shared.isIdleTimerDisabled = false
            AppDelegate.orientationLock = .all
        }
    }

    // MARK: - Visual pad layout (build 28)

    /// Save the pad layout to the per-game store.
    private func savePadLayout() {
        PadLayoutStore.save(padLayout, for: game.folderName)
    }

    /// Restore the default layout (positions + looks). Key
    /// mappings are untouched — only the layout resets.
    /// Build 83: the default is derived from the real button
    /// diameters at the current pad size, so Reset always gives
    /// the corrected, non-overlapping layout.
    private func resetPadLayout() {
        padLayout = PadLayoutStore.defaults(for: player.keyBindings, scale: settings.padSize)
        savePadLayout()
    }

    /// Bring the layout in line with the current bindings (a
    /// custom key added / hidden / deleted in the list editor
    /// gains or loses its pad button). Called when the player
    /// opens (via init) and whenever the keybinds change.
    private func syncPadLayout() {
        padLayout = PadLayoutStore.synced(padLayout, with: player.keyBindings, scale: settings.padSize)
    }

    /// Add a button (ball → Edit Controls → +): a new custom key
    /// — the next unbound letter — as a button at a free spot, and
    /// open its Edit Button sheet so Jose can map it right away.
    /// The key is added to the game's custom keys
    /// (shown on the pad), so the list editor sees it too.
    private func addPadButton() {
        var bindings = KeyBindingsStore.bindings(for: game.folderName)
        let code = (65...90).first { c in
            !bindings.customKeys.contains(where: { $0.keyCode == c })
        } ?? 83
        if !bindings.customKeys.contains(where: { $0.keyCode == code }) {
            bindings.addCustomKey(code)
            KeyBindingsStore.save(bindings, for: game.folderName)
        }
        player.refreshKeyBindings()
        let spot = PadLayoutStore.freeSpot(in: padLayout, preferred: CGPoint(x: 0.88, y: 0.62), newRadius: 24 * settings.padSize, scale: settings.padSize)
        let entry = PadButtonLayout(
            id: UUID(), actionId: "key_\(code)", x: spot.x, y: spot.y,
            style: PadButtonStyle(size: 48)
        )
        padLayout.buttons.append(entry)
        savePadLayout()
        editingButtonId = entry.id
    }
}

/// The debug log writer is DebugLog (top of this file) — the log
/// files are still written to Documents and read in the Files app.
/// Build 75 removed the in-app log viewer (DebugLogView) that used
/// to live here: the ball menu's "View Logs" entry is gone, so
/// there is no in-app way to read the logs any more.
