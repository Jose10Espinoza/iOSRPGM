import Foundation
import Darwin
import Network

/// Minimal static-file HTTP server on localhost, serving one game
/// folder to the WKWebView.
///
/// Why this exists: the old player loaded the game with
/// `loadFileURL` plus two undocumented KVC calls on WKPreferences
/// (`allowFileAccessFromFileURLs` /
/// `allowUniversalAccessFromFileURLs`). On iOS 27 those calls can throw
/// NSUnknownKeyException and crash the whole app the moment a game is
/// tapped — before any log line, which is exactly the crash Jose saw
/// (build 11: tap game, app exits, no log). Serving over http://
/// 127.0.0.1 needs no private API: XHR/fetch to the same origin just
/// works, and the game loads its data/*.json, images and audio like
/// any normal web page.
///
/// Fixed port: localStorage (where RPG Maker saves live) is scoped
/// by origin, and the origin includes the port — so the server tries
/// port 8123 first and only moves up if that port is already taken.
/// A different port on a later launch would orphan saves from the
/// earlier port, so the chosen port is logged.
///
/// Safety: only files under the game root are served (path traversal
/// rejected), only the loopback interface is used
/// (`requiredInterfaceType = .loopback`), and only GET/HEAD are
/// honoured. Range requests are supported so audio/video can seek.
final class LocalGameServer {
    private let root: URL
    private let queue = DispatchQueue(label: "iOSRPGM.LocalGameServer")
    private var listener: NWListener?
    private var completion: ((UInt16?) -> Void)?
    private var finished = false
    /// The port actually bound, once the listener is ready. Nil
    /// while starting, after stop, or when no port worked — this
    /// is what `isRunning` reads, so the player can tell whether
    /// a reload may load against the server or must restart it
    /// first (build 24: a reload after the server died loaded
    /// against a dead listener and failed -1004 every time).
    private var boundPort: UInt16?
    /// Build 45 — boot timing: when start() was called, so
    /// finish() can log how long the bind took.
    private var startTime: Date?

    /// Build 132 — fd-exhaustion guard (Claude handoff, build-131
    /// 404 burst: 1683 actionSeq 404s at up to 270 req/s, all
    /// "no sibling", lone retries succeeding; iOS soft
    /// RLIMIT_NOFILE is 256, and each concurrent request holds a
    /// socket fd plus a file fd). The limit is raised once per
    /// start() to min(rlim_max, 10240); file reads are capped by
    /// a 48-slot semaphore; overload answers 503, never 404.
    private let fileReadSemaphore = DispatchSemaphore(value: 48)
    private var fileReadInFlight = 0
    /// Connections accepted and not yet failed/cancelled — the
    /// in-flight request count for the 404 diagnostics line.
    private var activeConnections = 0
    /// errno of the last directory-scan failure
    /// (contentsOfDirectory throwing), so a 404 caused by EMFILE
    /// can answer 503 instead of looking like a missing file.
    private var lastDirectoryScanErrno: Int32?
    /// 404s per folder this session; the first 404 per folder
    /// also goes to the persistent diagnostics file, so the head
    /// of a burst is never rolled off the 2000-line debug tail.
    private var diag404FolderCounts: [String: Int] = [:]
    private var diag404FolderLogged: Set<String> = []
    private var overload503Count = 0

    /// True once the listener is ready and not yet stopped.
    var isRunning: Bool { boundPort != nil }

    /// Preferred ports, in order. 8123 first so the origin (and
    /// therefore saves) is stable across launches.
    private let preferredPorts: [UInt16] = [8123, 8124, 8125, 8126, 8127, 8128, 8129, 8130]

    /// Save-map provider (build 40): returns the active
    /// profile's file-slot values ("RPG FileN") as a JSON
    /// object string plus the slot count, read fresh from
    /// disk on every call. Served at GET /__iosrpgm_saves
    /// for the file-backed save backend — the in-memory JS
    /// map on the game page. Nil when no game is open or the
    /// profile has no file slots (the endpoint then answers
    /// 503 and the page falls back to localStorage).
    var saveMapProvider: (() -> (json: String, count: Int)?)?

    /// The game being served, for the mod override (build 79).
    private let game: GameInfo
    /// Enabled mod folders in serve order (per-game first, then
    /// this engine's global mods), resolved once when the server
    /// is created — mods apply the next time the game loads.
    private let modFolders: [(name: String, url: URL)]
    /// Mod-override lines logged once per path per session (the
    /// same pattern as the plugin-repair / viewport-rewrite logs).
    private var loggedModOverridePaths = Set<String>()

    init(root: URL, game: GameInfo) {
        self.root = root.standardizedFileURL
        self.game = game
        self.modFolders = ModStore.enabledModFolders(for: game)
    }

    /// Start listening. Calls completion exactly once, on the main
    /// thread, with the port actually bound, or nil if no port worked.
    /// Restartable: a stopped server can be started again (a reload
    /// after the server died re-binds 8123 first, so the origin —
    /// and the saves — stay stable).
    func start(completion: @escaping (UInt16?) -> Void) {
        self.completion = completion
        finished = false
        boundPort = nil
        // Build 132 — raise the fd limit before binding (see the
        // state comment above), and log the actionSeq folder size
        // once, so the next 404 burst can be checked against how
        // many files are actually on disk.
        raiseFileDescriptorLimit()
        logActionSeqFolderCount()
        // Build 45 — boot timing: the server bind is the first
        // step of a launch, so its duration is logged in finish.
        startTime = Date.now
        tryNextPort(at: 0)
    }

    /// Build 132 — raise the soft RLIMIT_NOFILE to
    /// min(rlim_max, 10240) (process-wide, so once per start is
    /// idempotent). iOS starts processes at a soft limit of 256;
    /// a 270 req/s burst holds a socket fd per in-flight request
    /// plus a file fd per read, so the burst can starve opens.
    private func raiseFileDescriptorLimit() {
        var rl = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &rl) == 0 else {
            DebugLog.log("fd limit: getrlimit failed errno=\(errno)")
            return
        }
        let oldSoft = rl.rlim_cur
        let target: rlim_t = min(rl.rlim_max, 10240)
        guard target > oldSoft else {
            DebugLog.log("fd limit: soft=\(oldSoft) hard=\(rl.rlim_max) (already at target)")
            return
        }
        var next = rl
        next.rlim_cur = target
        if setrlimit(RLIMIT_NOFILE, &next) == 0 {
            DebugLog.log("fd limit: soft=\(oldSoft) -> \(target) hard=\(rl.rlim_max)")
        } else {
            DebugLog.log("fd limit: setrlimit to \(target) failed errno=\(errno) (soft stays \(oldSoft))")
        }
    }

    /// Build 132 — log the entry count of img/Special__actionSeq
    /// once per server start (async, off the bind path), so a
    /// later 404 burst can be checked against the on-disk count.
    private func logActionSeqFolderCount() {
        queue.async { [weak self] in
            guard let self else { return }
            let dir = self.root.appendingPathComponent("img/Special__actionSeq")
            let count = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.count ?? -1
            DebugLog.log("actionSeq folder: \(count) entries")
        }
    }

    func stop() {
        // Cancel the listener synchronously: a later start() must
        // be able to re-bind the same port right away, and an
        // async cancel could still be holding it when the next
        // start runs (which would push the server to 8124 and
        // orphan the saves on the 8123 origin). NWListener.cancel
        // is thread-safe. The 404 summary still flushes on the
        // server queue.
        listener?.cancel()
        listener = nil
        boundPort = nil
        queue.async { [weak self] in
            guard let self else { return }
            // Build 132 — per-folder 404 totals go to the
            // persistent diagnostics file too, so the head of a
            // burst survives the debug tail's 2000-line cap.
            for (folder, count) in self.diag404FolderCounts {
                DebugLog.logDiag("http 404 folder \"\(folder)\": \(count) total this session")
            }
            self.diag404FolderCounts.removeAll()
            self.diag404FolderLogged.removeAll()
            if self.overload503Count > 0 {
                DebugLog.log("http 503 overload: \(self.overload503Count) response(s) — fd/file-read exhaustion, not missing files")
            }
            self.overload503Count = 0
            // One summary line per 404 that repeated, so the count
            // isn't lost when the per-path lines below are suppressed.
            for (path, count) in self.notFoundCounts where count > 1 {
                DebugLog.log("http 404 \"\(path)\" (x\(count) total — repeats suppressed)")
            }
            self.notFoundCounts.removeAll()
            // Build 57: how many .png paths were really JPEG
            // content (served as-is — see sniffImage). One line,
            // not one per path: one game has 819 of them.
            if !self.jpegAsPngPaths.isEmpty {
                DebugLog.log("sniff: \(self.jpegAsPngPaths.count) .png path(s) are JPEG content — served as-is (browsers decode by magic number)")
            }
            self.jpegAsPngPaths.removeAll()
            // Build 94: how many .png paths were really WebP
            // content (served as image/webp — see sniffImage).
            // One line, not one per path.
            if !self.webpAsPngPaths.isEmpty {
                DebugLog.log("sniff: \(self.webpAsPngPaths.count) .png path(s) are WebP content — served as image/webp")
            }
            self.webpAsPngPaths.removeAll()
            // Build 71: how many served images were >= 1M
            // nominal px, and their total px (diagnostic
            // only — no downscaling). One line, not one per
            // path. The termination report carries the same
            // numbers when the process dies instead.
            if !self.oversizeImagePaths.isEmpty {
                DebugLog.log("oversize: \(self.oversizeImagePaths.count) image(s) >= 1M nominal px, total \(self.oversizeTotalPx) px (diagnostic only — no downscaling)")
            }
            self.oversizeImagePaths.removeAll()
            self.oversizeTotalPx = 0
        }
    }

    /// 404s already logged once this server session, and how many
    /// times each has repeated since. A typewriter SE 404s once per
    /// character — hundreds of identical lines drowned the log and
    /// hit the 200-line cap, hiding the real errors. Log the first
    /// occurrence only; the totals are flushed in stop().
    private var notFoundCounts: [String: Int] = [:]

    /// Whether the "serving converted .m4a" line has already been
    /// logged this server session — it fires once per game launch,
    /// not once per track.
    private var loggedConvertedAudio = false

    /// Same, for the "serving converted .mp4" line (build 25).
    private var loggedConvertedVideo = false

    /// Image paths already logged once with their 200 status
    /// (build 30). The 404 path already logs raw + decoded paths;
    /// this is the matching half for served images, so the next log
    /// shows every button/picture image's HTTP status instead of
    /// only the failures. First occurrence only — a map tileset
    /// requested a hundred times logs once.
    private var servedImagePaths: Set<String> = []

    /// Build 56: the per-path verdict of the image sniff
    /// (below) — a file that is not a decodable image gets the
    /// placeholder PNG on every serve, and the sniff runs once
    /// per image per server lifetime, not once per request.
    /// The verdict is what the log line names. Build 57: the
    /// verdict carries the DETECTED format, because the game
    /// ships JPEG bytes under .png names (819 files in one game) —
    /// the format is content, not extension, and the stop()
    /// summary counts how many .png paths were really JPEG.
    /// Build 71: the valid case also carries the image
    /// dimensions (nil when they cannot be read — the
    /// dimensions are a diagnostic for the oversize count,
    /// never part of the verdict).
    private enum ImageSniff: Equatable {
        case valid(DetectedFormat, width: Int?, height: Int?)
        case invalid(String) // reason, for the log line
    }
    private enum DetectedFormat: Equatable { case png, jpeg, webp, unknown }
    private var imageSniffResults: [String: ImageSniff] = [:]

    /// Build 57: .png paths whose bytes are really JPEG
    /// (SOI + EOI, not the PNG signature). Served as-is —
    /// browsers decode by magic number — and counted here so
    /// stop() can say how many, instead of logging one line
    /// per path (819 of them drowned the log in the build 56
    /// test).
    private var jpegAsPngPaths: Set<String> = []

    /// Build 94: .png paths whose bytes are really WebP (RIFF
    /// + WEBP — an MZ game encrypts some WebP images as .png_,
    /// and the decrypter now accepts them). Same counting as
    /// the JPEG case above; the stop() summary names them.
    private var webpAsPngPaths: Set<String> = []

    /// Build 38: every image response served this server session
    /// (repeats counted — a tileset requested a hundred times is
    /// a hundred serves into the web process). The termination
    /// report reads it, so the next log says how much image
    /// traffic the process had served before it died. Serialized
    /// on the server queue with the rest of respond().
    private(set) var imageServeCount = 0

    /// Build 109 — body bytes actually served (Claude bisect
    /// instrumentation): total across serveFile/serveData, and
    /// the image subset. Every frame was HTTP-fetched exactly
    /// once in the 104/106/107 logs; re-fetches came from
    /// WebKit's cache, whose retained encoded bytes are counted
    /// nowhere — these totals bound what the server handed
    /// WebKit. Serialized on the server queue like the other
    /// counters; read from the main thread (diagnostic pattern).
    private(set) var bytesServedTotal: UInt64 = 0
    private(set) var imageBytesServedTotal: UInt64 = 0

    /// Unique image paths served (the first-occurrence log set).
    var uniqueImageCount: Int { servedImagePaths.count }

    /// Build 71 — serves by folder (Claude Q1, served-folder
    /// counts for the post-burst window). The directory part
    /// of each served image path (e.g.
    /// "img/Special__actionSeq"), counted per serve (repeats
    /// counted, like imageServeCount). The health line and
    /// the termination report read the top folders, so the
    /// next log shows which folder the post-burst traffic
    /// came from. Serialized on the server queue with the
    /// rest of respond(); read from the main thread like
    /// imageServeCount (diagnostic counters, same pattern).
    private var folderCounts: [String: Int] = [:]

    /// Build 71 — the folder-count snapshot taken the first
    /// time the health poll runs with uptime >= 30 s (the
    /// post-burst baseline). postBurstFolderCounts is the
    /// delta against it. Nil until marked.
    private var postBurstBaseline: [String: Int]?

    /// Build 71 — oversize images (diagnostic only, no
    /// downscaling): unique paths whose served image is
    /// >= 1M nominal px, and their total nominal px.
    /// Counted once per unique path when the sniff first
    /// runs (the sniff already read the bytes, so the
    /// dimensions cost nothing extra). GIF/WebP are not
    /// sniffed, so they are not counted here — the
    /// action-sequence frames are PNG/JPEG.
    private var oversizeImagePaths: Set<String> = []
    private var oversizeTotalPx = 0
    var oversizeImageCount: Int { oversizeImagePaths.count }
    var oversizeImageTotalPx: Int { oversizeTotalPx }

    /// The directory part of a relative path
    /// ("img/Special__actionSeq/frame.png" ->
    /// "img/Special__actionSeq"; a bare filename -> "").
    private static func folder(of relativePath: String) -> String {
        if let idx = relativePath.lastIndex(of: "/") {
            return String(relativePath[..<idx])
        }
        return ""
    }

    /// Mark the post-burst baseline (called once, from the
    /// health poll, when uptime first reaches 30 s).
    func markPostBurstBaseline() {
        if postBurstBaseline == nil { postBurstBaseline = folderCounts }
    }

    /// Folder serves since the post-burst baseline was
    /// marked, top 3, sorted by count. Empty when the
    /// baseline has not been marked yet.
    var postBurstFolderCounts: [(String, Int)] {
        guard let baseline = postBurstBaseline else { return [] }
        var delta: [(String, Int)] = []
        for (folder, count) in folderCounts {
            let d = count - (baseline[folder] ?? 0)
            if d > 0 { delta.append((folder, d)) }
        }
        return delta.sorted { $0.1 > $1.1 }.prefix(3).map { $0 }
    }

    /// Cumulative folder serves this session, top 5,
    /// sorted by count. Read by the termination report.
    var cumulativeFolderCounts: [(String, Int)] {
        folderCounts.sorted { $0.value > $1.value }.prefix(5).map { ($0.key, $0.value) }
    }

    /// Build 36: database files already logged once with their
    /// 200 status (see below). The boot log never showed whether
    /// DataManager.loadDatabase ever runs — the server only
    /// logged image 200s, so data/*.json loads were invisible
    /// and "zero data requests in the log" looked like the
    /// database never loading. It proved nothing: the server
    /// simply never logged them.
    private var servedDataPaths: Set<String> = []

    /// Build 49: HTML paths whose viewport-rewrite outcome has
    /// already been logged this server session (first occurrence
    /// only — index.html is requested once per launch, but a
    /// game's other HTML pages must not spam the log either).
    private var loggedViewportRewritePaths: Set<String> = []

    /// Build 49: plugins.js paths whose script-repair outcome
    /// has already been logged this server session (first
    /// occurrence only — the engine loads it once per launch).
    private var loggedPluginRepairPaths: Set<String> = []

    /// Build 30 audit note: the request path IS percent-decoded
    /// before lookup (`removingPercentEncoding` below), and the
    /// device logs prove it works — a Chinese-named audio request
    /// arrived percent-encoded, the server decoded it, and the
    /// `.ogg` sibling was found on disk under the decoded name.
    /// The video-session log (2026-12-07T23:51:45Z) has zero
    /// picture 404s, so the Drill button images were served, not
    /// 404'd. The percent-decoding is therefore NOT the cause of
    /// the invisible choice buttons; the server changes in build
    /// 30 are diagnostics (served-image logging) and a narrow
    /// 404 fallback (directory scan below) for the case where a
    /// file's on-disk name differs from the requested name by
    /// Unicode normal form or case.

    // MARK: - Binding

    private func tryNextPort(at index: Int) {
        guard index < preferredPorts.count else {
            finish(with: nil)
            return
        }
        let port = preferredPorts[index]
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        // NWListener(using:on:) throws in this SDK, so a failed
        // bind is caught here and the next port is tried.
        guard let listener = try? NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!) else {
            queue.async { [weak self] in self?.tryNextPort(at: index + 1) }
            return
        }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.finish(with: port)
            case .failed:
                self.listener?.cancel()
                self.listener = nil
                self.queue.async { self.tryNextPort(at: index + 1) }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        listener.start(queue: queue)
    }

    private func finish(with port: UInt16?) {
        guard !finished else { return }
        finished = true
        boundPort = port
        let startMs = startTime.map { Int(Date.now.timeIntervalSince($0) * 1000) } ?? -1
        if let port {
            DebugLog.log("http server started port=\(port) root=\"\(root.lastPathComponent)\" in \(startMs) ms")
        } else {
            DebugLog.log("http server failed to start (no free port) after \(startMs) ms")
        }
        let completion = self.completion
        self.completion = nil
        DispatchQueue.main.async { completion?(port) }
    }

    // MARK: - Connections

    private func handle(_ connection: NWConnection) {
        // Build 132 — in-flight request count for the 404
        // diagnostics line (released exactly once, on
        // failed/cancelled).
        activeConnections += 1
        var released = false
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.receiveRequest(on: connection, accumulated: Data())
            case .failed, .cancelled:
                if !released {
                    released = true
                    if let self { self.activeConnections = max(0, self.activeConnections - 1) }
                }
                connection.cancel()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func receiveRequest(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            if let error {
                DebugLog.log("http server receive error: \(error.localizedDescription)")
                connection.cancel()
                return
            }
            var buffer = accumulated
            if let data { buffer.append(data) }
            if let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = buffer[buffer.startIndex..<headerEnd.lowerBound]
                self.respond(to: headerData, on: connection)
            } else if isComplete || buffer.count >= 16_384 {
                self.sendSimple(connection, status: "400 Bad Request", body: "Bad request")
            } else {
                self.receiveRequest(on: connection, accumulated: buffer)
            }
        }
    }

    // MARK: - Responding

    private func respond(to headerData: Data, on connection: NWConnection) {
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            sendSimple(connection, status: "400 Bad Request", body: "Bad request")
            return
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendSimple(connection, status: "400 Bad Request", body: "Bad request")
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendSimple(connection, status: "400 Bad Request", body: "Bad request")
            return
        }
        let method = String(parts[0]).uppercased()
        // The request path exactly as it arrived (percent-encoded,
        // query string included) — kept for the 404 log, so a
        // non-ASCII encoding mismatch can be ruled in or out.
        let rawRequestPath = String(parts[1])
        var rawPath = rawRequestPath
        guard method == "GET" || method == "HEAD" else {
            sendSimple(connection, status: "405 Method Not Allowed", body: "Only GET and HEAD are supported")
            return
        }
        // Strip any query string.
        if let q = rawPath.firstIndex(of: "?") { rawPath = String(rawPath[..<q]) }
        guard let decoded = rawPath.removingPercentEncoding else {
            sendSimple(connection, status: "400 Bad Request", body: "Bad path")
            return
        }
        var relative = decoded
        if relative.hasPrefix("/") { relative.removeFirst() }
        if relative.isEmpty { relative = "index.html" }
        // The save-sync preload page: a real blank document from
        // the game origin, not a 404. The web view needs a document
        // from this origin to give the sync a localStorage to work
        // with — before build 25 the server 404'd this path and
        // the sync ran on the error page instead (it worked, but a
        // 404 body is the wrong vehicle for it, and the log showed
        // a bogus "http 404 __iosrpgm_preload" on every launch).
        if relative == "__iosrpgm_preload" {
            let body = Data("<!doctype html><html><head><title>preload</title></head><body></body></html>".utf8)
            let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            var data = Data(header.utf8)
            data.append(body)
            sendBytes(connection, data) { connection.cancel() }
            return
        }
        // The save backend (build 40): the active profile's
        // file-slot values ("RPG FileN") as JSON, for the
        // in-memory save map on the game page. This is the
        // only way a 43-save profile (~13 MB) reaches the
        // game — localStorage caps at ~5 MB and the chunked
        // write still failed at chunk 6/10. Read fresh from
        // disk per request, so a save persisted mid-session
        // is served on the next load. No log line here: the
        // page logs 'backend map loaded N file slot(s)' once
        // per load, which is the proof that matters.
        if relative == "__iosrpgm_saves" {
            guard let provided = saveMapProvider?(),
                  let body = provided.json.data(using: .utf8) else {
                sendSimple(connection, status: "503 Service Unavailable", body: "no save map")
                return
            }
            let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            var data = Data(header.utf8)
            data.append(body)
            sendBytes(connection, data) { connection.cancel() }
            return
        }
        // Reject path traversal outright.
        let components = relative.split(separator: "/").map(String.init)
        guard !components.isEmpty, !components.contains(".."), !relative.hasPrefix("/") else {
            sendSimple(connection, status: "403 Forbidden", body: "Forbidden")
            return
        }
        var fileURL = root
        for component in components { fileURL.appendPathComponent(component) }
        fileURL = fileURL.standardizedFileURL
        guard fileURL.path == root.path || fileURL.path.hasPrefix(root.path + "/") else {
            sendSimple(connection, status: "403 Forbidden", body: "Forbidden")
            return
        }
        // Build 79: mods — a mod's file replaces the game's own
        // file at the same relative path (per-game mods first,
        // then this engine's global mods, enabled only). The game
        // folder is never touched; the override is serve-time
        // only. Logged once per path per session, so the log is
        // not flooded by a frame that loads every second.
        if let override = ModStore.overrideURL(for: relative, from: modFolders) {
            fileURL = override.url
            if loggedModOverridePaths.insert(relative).inserted {
                DebugLog.log("mod \"\(override.modName)\" overrides \"\(relative)\"")
            }
        }
        // A directory request serves its index.html.
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir)
        // Build 132 — fd-exhaustion probe: fileExists is a stat,
        // which cannot fail with EMFILE, but a burst at 270 req/s
        // against a 256 soft fd limit can still starve the opens
        // below. Probe with a real open() and capture errno, so a
        // 404 caused by overload is diagnosed — and answered 503,
        // never 404 — instead of looking like a missing file. An
        // open that succeeds after a false fileExists serves the
        // file (a transient stat miss must not 404 a file that
        // is really there).
        var openProbeErrno: Int32 = 0
        var openProbeSucceeded = false
        if !exists {
            let fd = open(fileURL.path, O_RDONLY)
            if fd >= 0 {
                close(fd)
                openProbeSucceeded = true
                DebugLog.log("http 404 avoided: fileExists false but open() ok for \"\(relative)\" — serving")
            } else {
                openProbeErrno = errno
            }
        }
        guard exists || openProbeSucceeded else {
            // Encrypted name, plain sibling on disk (build 31):
            // the decrypter ran (plain file written, encrypted
            // original deleted) but the engine still asks for the
            // encrypted name — the hasEncrypted flag wasn't cleared
            // in System.json, or the files were dropped in by hand
            // after decrypting elsewhere. Serve the plain sibling
            // instead of 404ing: the engine asked for e.g.
            // Cursor4.ogg_ and gets the Cursor4.ogg bytes, which
            // decode. The reverse is deliberately NOT done — a
            // .ogg request with only a .ogg_ on disk would serve
            // encrypted bytes that fail to decode, and the
            // decrypter at import is the right fix for that.
            if let plain = decryptedSibling(for: fileURL),
               FileManager.default.fileExists(atPath: plain.path) {
                DebugLog.log("serving decrypted sibling \"\(plain.lastPathComponent)\" for \"\(relative)\"")
                serveFile(plain, method: method, headers: headerLines(lines), on: connection)
                return
            }
            // The requested file is missing under its exact name.
            // Before calling it a 404, scan the parent directory
            // once: the on-disk name can differ from the requested
            // name by Unicode normal form (NFC vs NFD) or case,
            // which a byte-exact lookup misses even though the file
            // is really there. Serve the match and say so.
            if let resolved = resolveByDirectoryScan(relative: relative) {
                DebugLog.log("http 404 resolved by scan \"\(relative)\" -> \"\(resolved.lastPathComponent)\"")
                serveFile(resolved, method: method, headers: headerLines(lines), on: connection)
                return
            }
            // Build 59: a MISSING audio file must never 404.
            // A game that ships no system SEs (Cursor3 /
            // Decision2 / Cancel2 / Buzzer1) makes the engine
            // throw LoadError on the first cursor move and freeze
            // the main loop — the splash never advances and the
            // red error screen is all Jose sees. The audio
            // equivalent of build 56's placeholder PNG: serve
            // silence (0.5 s AAC, decodes natively) with HTTP
            // 200, so the buffer loads and the game plays on.
            // Applies to any missing audio file (any folder
            // under audio/, any of the engine's audio
            // extensions), not just the four system SEs — a
            // game missing any SE/BGM/ME cannot LoadError-crash.
            // A converted .m4a sibling is preferred over
            // silence when one exists (the .ogg was deleted
            // after import converted it); the files on disk
            // are never touched. Logged loudly once per path.
            if isMissingAudioRequest(relative) {
                if relative.lowercased().hasSuffix(".ogg"),
                   let m4a = convertedAudioSibling(for: fileURL),
                   FileManager.default.fileExists(atPath: m4a.path) {
                    DebugLog.log("serving converted .m4a sibling for missing audio \"\(relative)\"")
                    serveFile(m4a, method: method, headers: headerLines(lines), on: connection)
                    return
                }
                if !silentAudioPaths.contains(relative) {
                    silentAudioPaths.insert(relative)
                    DebugLog.log("serving silent audio for missing audio \"\(relative)\" (no file on disk — silence instead of 404)")
                }
                serveData(Self.silentAudio, contentType: "audio/mp4", method: method, headers: headerLines(lines), on: connection)
                return
            }
            // Log only — never serve a sibling file for a different
            // extension. The sibling note answers whether the game
            // ships the file under another extension (.ogg instead of
            // .m4a), or still has the encrypted .rpgmvm the
            // decrypter should have handled; the raw path next to the
            // decoded one shows whether the request arrived with a
            // different percent-encoding than the file on disk.
            // Log the first occurrence only — repeats are counted
            // in notFoundCounts and summarised when the server stops.
            // Build 132 — overload is 503, never 404: an EMFILE /
            // ENFILE / EAGAIN open (or directory scan) means the
            // file may well exist and the engine's retry should
            // treat it as transient, not as a missing file. The
            // 404 line carries the diagnostics that decide it:
            // errno of the failed open, fileExists + access()
            // results, open-fd count, in-flight requests, and
            // the folder's entry count. The first 404 per folder
            // also goes to the persistent diagnostics file.
            let overloaded = openProbeErrno == EMFILE || openProbeErrno == ENFILE || openProbeErrno == EAGAIN
                || lastDirectoryScanErrno == EMFILE || lastDirectoryScanErrno == ENFILE
            let count = (notFoundCounts[relative] ?? 0) + 1
            notFoundCounts[relative] = count
            let folder = Self.folder(of: relative)
            diag404FolderCounts[folder, default: 0] += 1
            if count == 1 {
                DebugLog.log("http 404 \"\(relative)\" raw=\"\(rawRequestPath)\" \(siblingNote(for: fileURL)) \(Self.notFoundDiagnostics(relative: relative, root: root, fileURL: fileURL, openErrno: openProbeErrno, inFlight: activeConnections, fileReads: fileReadInFlight))")
                if diag404FolderLogged.insert(folder).inserted {
                    DebugLog.logDiag("http 404 folder \"\(folder)\" first: \"\(relative)\" errno=\(openProbeErrno) fds=\(Self.openFdCount()) inflight=\(activeConnections) dirEntries=\(Self.directoryEntryCount(root: root, relative: relative))")
                }
            }
            if overloaded {
                sendOverloaded(connection)
            } else {
                sendSimple(connection, status: "404 Not Found", body: "Not found")
            }
            return
        }
        if isDir.boolValue {
            fileURL = fileURL.appendingPathComponent("index.html").standardizedFileURL
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                DebugLog.log("http 404 \"\(relative)\" raw=\"\(rawRequestPath)\" (directory, no index.html)")
                sendSimple(connection, status: "404 Not Found", body: "Not found")
                return
            }
        }
        // Converted audio: a request for a .ogg file with a
        // converted .m4a sibling on disk is served the .m4a
        // instead. This is safe because build 15's shim makes the
        // engine request .ogg and decodeAudioData decodes whatever
        // bytes arrive — AAC bytes for a .ogg URL just work, and
        // play natively with no WASM decode at all. With no
        // sibling .m4a, the .ogg is served exactly as before and
        // the runtime shim decodes it.
        if fileURL.pathExtension.lowercased() == "ogg" {
            let m4aURL = fileURL.deletingPathExtension().appendingPathExtension("m4a")
            var isM4aFile: ObjCBool = false
            if FileManager.default.fileExists(atPath: m4aURL.path, isDirectory: &isM4aFile),
               !isM4aFile.boolValue {
                if !loggedConvertedAudio {
                    loggedConvertedAudio = true
                    DebugLog.log("serving converted .m4a for \(fileURL.lastPathComponent)")
                }
                fileURL = m4aURL
            }
        }
        // Converted video: a request for a .webm file with a
        // converted .mp4 sibling on disk is served the .mp4
        // instead — same idea as the .ogg→.m4a swap above, and
        // what makes a PC-side ffmpeg conversion ("ffmpeg -i
        // in.webm -c:v libx264 ... out.mp4", dropped next to the
        // .webm) actually play in the game: the engine asks for
        // the .webm and gets H.264 bytes with a video/mp4 content
        // type, which the <video> element plays.
        if fileURL.pathExtension.lowercased() == "webm" {
            let mp4URL = fileURL.deletingPathExtension().appendingPathExtension("mp4")
            var isMp4File: ObjCBool = false
            if FileManager.default.fileExists(atPath: mp4URL.path, isDirectory: &isMp4File),
               !isMp4File.boolValue {
                if !loggedConvertedVideo {
                    loggedConvertedVideo = true
                    DebugLog.log("serving converted .mp4 for \(fileURL.lastPathComponent)")
                }
                fileURL = mp4URL
            }
        }
        // Served images, first occurrence only (build 30): the
        // matching half of the 404 log, so the next debug log shows
        // every button/picture image's HTTP status, not just the
        // failures. The request path is what matters here — the
        // .ogg→.m4a and .webm→.mp4 swaps above already log their
        // own lines.
        let ext = fileURL.pathExtension.lowercased()
        if ["png", "jpg", "jpeg", "gif", "webp"].contains(ext) {
            // Build 38: count every image serve, not just the
            // first occurrence (the log line below stays
            // first-occurrence only).
            imageServeCount += 1
            // Build 71: count the serve by folder, for the
            // post-burst window (health line / termination
            // report).
            folderCounts[Self.folder(of: relative), default: 0] += 1
            if !servedImagePaths.contains(relative) {
                servedImagePaths.insert(relative)
                DebugLog.log("http 200 \"\(relative)\"")
            }
        }
        // Build 56: a file that is not a decodable image must
        // never reach the engine as one. Jose's 2026-12-08 17:30
        // PST test died on `img/Special__actionSeq/7-22情人酒店接吻前戏
        // (13).png` — YEP's ImageManager.isReady throws for any
        // bitmap whose decode failed, and one failed bitmap
        // vetoes the whole scene (the map never starts). The
        // server served that file with HTTP 200 and zero 404s,
        // so the failure was in the bytes, not the routing. On
        // the first serve of each distinct PNG/JPEG path, sniff
        // the bytes (see sniffImage): a PNG must start with the
        // 8-byte signature and end with the 12-byte IEND chunk
        // (a missing IEND = truncated); a JPEG must start with
        // SOI (FF D8) and end with EOI (FF D9). A file that
        // fails the sniff — encrypted bytes the decrypter missed
        // (RPGMV header), a truncated body, or plain garbage —
        // is served a valid 1x1 transparent PNG instead, and the
        // substitution is logged loudly once per path, never
        // silently (the JS diagnosis names the same file, so the
        // log holds both halves). Files on disk are never
        // touched. A valid image is served exactly as before.
        // GIF/WebP are not sniffed — the JS isReady wrap is the
        // primary fix for those; this layer covers the PNG/JPEG
        // paths the engine actually uses for pictures and
        // action sequences.
        // Build 94: WebP IS sniffed now — an MZ game encrypts
        // some WebP images as .png_, and the decrypter accepts
        // them, so a WebP under a .png name is valid and must be
        // served (as image/webp) instead of getting the
        // placeholder. GIF is still not sniffed.
        // Build 57: the sniff is by CONTENT, not extension.
        // Build 56 branched on the extension first, so a JPEG
        // under a .png name was rejected as "bad PNG signature"
        // — Jose's 2026-12-08 18:24 PST test served the
        // placeholder for 819 real images (476 in
        // img/Menu__layer_gif, 343 in img/Special__actionSeq,
        // all head ffd8ffe0) and the CG scenes went missing.
        // Browsers decode by magic number, so a JPEG under a
        // .png name loads fine and must be served as-is; only
        // the count is logged (in stop(), one line), never one
        // line per path.
        // Build 94: the sniff verdict can also carry a
        // content type — a WebP under a .png name is served as
        // image/webp, not image/png (see the sniff block below
        // and serveFile's contentTypeOverride).
        var sniffedContentType: String? = nil
        if ext == "png" || ext == "jpg" || ext == "jpeg" {
            let verdict: ImageSniff
            if let cached = imageSniffResults[relative] {
                verdict = cached
            } else {
                verdict = sniffImage(at: fileURL)
                imageSniffResults[relative] = verdict
                if case .invalid(let reason) = verdict {
                    DebugLog.log("serving placeholder PNG for undecodable image \"\(relative)\" (\(reason))")
                } else if case .valid(.jpeg, _, _) = verdict, ext == "png" {
                    jpegAsPngPaths.insert(relative)
                } else if case .valid(.webp, _, _) = verdict, ext == "png" {
                    webpAsPngPaths.insert(relative)
                }
                // Build 71 — oversize logging (diagnostic
                // only): a served image >= 1M nominal px (a
                // full-screen frame is 1.45M). Counted once
                // per unique path, here, when the sniff first
                // runs — the sniff already read the bytes, so
                // the dimensions cost nothing extra.
                if case .valid(_, let w, let h) = verdict,
                   let w, let h, w * h >= 1_000_000,
                   oversizeImagePaths.insert(relative).inserted {
                    oversizeTotalPx += w * h
                }
            }
            // Build 94: a WebP under a .png name is served as
            // image/webp (the extension would say image/png).
            // Computed from the verdict on every serve, cached
            // or fresh — the count above is first-occurrence
            // only, the content type is not.
            if case .valid(.webp, _, _) = verdict {
                sniffedContentType = "image/webp"
            }
            if case .invalid = verdict {
                serveData(Self.placeholderPNG, contentType: "image/png", method: method, headers: headerLines(lines), on: connection)
                return
            }
        }
        // Served database files, first occurrence only (build
        // 36): the same idea for data/*.json, so the next log
        // proves DataManager.loadDatabase ran and each file
        // arrived — or that none was ever requested. Data 404s
        // were already logged by the 404 path above.
        if relative.hasPrefix("data/"), ext == "json",
           !servedDataPaths.contains(relative) {
            servedDataPaths.insert(relative)
            DebugLog.log("http 200 \"\(relative)\"")
        }
        // Build 46: the bottom black strip — viewport-fit=cover.
        // The game's index.html ships a viewport meta with no
        // viewport-fit value, so iOS keeps the page's composited
        // layers (the WebGL canvas) inside the safe area and the
        // bottom ~21 CSS px under the home indicator stay black,
        // even though the DOM layout is full-height (the build 44
        // log proves the canvas is 722x451). The server adds
        // viewport-fit=cover to the served bytes; the files on
        // disk are never touched, and a document with no viewport
        // meta is served unchanged (a meta is never invented —
        // adding one with a width= value would change the 980 px
        // layout viewport the engine's fit math depends on).
        if ext == "html" || ext == "htm" {
            if serveRewrittenHTML(fileURL, relativePath: relative, method: method, headers: headerLines(lines), on: connection) {
                return
            }
            // Any failure (unreadable, not UTF-8, over the 1 MB
            // cap) falls through to the plain serveFile below —
            // the game is never left without its page.
        }
        // Build 49: js/plugins.js with malformed script values
        // repaired in memory (PluginScriptRepair) and, since
        // build 62, the Drill choice-button map layer repaired
        // in memory (PluginLayerRepair). The game's Drill_WindowMenuButton Load button stores its script
        // as `SceneManager.push(Scene_Load);"` — missing its
        // opening quote — and the plugin JSON.parses it on
        // click, throwing a SyntaxError instead of opening
        // Scene_Load. The files on disk are never touched; the
        // repair happens on the served bytes only, and a file
        // with nothing to repair (or one that fails to parse)
        // falls through to the plain serveFile below, so the
        // game is never left without its plugins file.
        if relative.lowercased() == "js/plugins.js" {
            if serveRepairedPluginsJS(fileURL, relativePath: relative, method: method, headers: headerLines(lines), on: connection) {
                return
            }
        }
        serveFile(fileURL, method: method, headers: headerLines(lines), on: connection, contentTypeOverride: sniffedContentType)
    }

    private func headerLines(_ lines: [String]) -> [String: String] {
        var result: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            result[key] = value
        }
        return result
    }

    /// Build 46: serve an HTML file with `viewport-fit=cover`
    /// added to its viewport meta (see ViewportMetaRewrite in
    /// GameViewportFit.swift). Returns true when the (possibly
    /// rewritten) bytes were served, false when the caller should
    /// fall back to the plain serveFile path (unreadable file,
    /// not UTF-8, over the 1 MB cap — an HTML file that big is
    /// not a game page). Only serves via the Data path when the
    /// rewrite actually changed the bytes; an unchanged document
    /// (already has a viewport-fit value, or no viewport meta at
    /// all) falls through to serveFile so its streaming/Range
    /// behaviour is byte-identical to before this build. The
    /// outcome is logged once per path per session, so the next
    /// device log proves the rewrite ran for the game's index.
    private func serveRewrittenHTML(_ fileURL: URL, relativePath: String, method: String, headers: [String: String], on connection: NWConnection) -> Bool {
        guard let data = try? Data(contentsOf: fileURL),
              data.count <= 1_048_576,
              let html = String(data: data, encoding: .utf8) else { return false }
        let (rewritten, outcome) = ViewportMetaRewrite.rewrite(html: html)
        if !loggedViewportRewritePaths.contains(relativePath) {
            loggedViewportRewritePaths.insert(relativePath)
            DebugLog.log("viewport rewrite \"\(relativePath)\": \(outcome.rawValue)")
        }
        guard rewritten != html, let body = rewritten.data(using: .utf8) else { return false }
        serveData(body, contentType: "text/html", method: method, headers: headers, on: connection)
        return true
    }

    /// Build 49: serve js/plugins.js with malformed script
    /// values repaired in memory (see PluginScriptRepair in
    /// PluginCompatibility.swift). Build 62: also repairs the
    /// Drill choice-button map layer in memory (see
    /// PluginLayerRepair) — styles 1, 3 and 4 move from the
    /// picture layer to the top layer so the buttons are not
    /// covered by the Spriteset's black fade sprite after a
    /// Fadeout Screen. Returns true when the (possibly
    /// repaired) bytes were served, false when the caller
    /// should fall back to the plain serveFile path
    /// (unreadable file, not UTF-8, or nothing to repair —
    /// an unchanged document falls through to serveFile so its
    /// streaming/Range behaviour is byte-identical to before
    /// this build). The repair outcome is logged once per path
    /// per session, so the next device log proves the repair
    /// ran for the game's plugins.js and which values it fixed.
    private func serveRepairedPluginsJS(_ fileURL: URL, relativePath: String, method: String, headers: [String: String], on connection: NWConnection) -> Bool {
        guard let data = try? Data(contentsOf: fileURL),
              let text = String(data: data, encoding: .utf8) else { return false }
        let (scriptRepaired, scriptRepairs) = PluginScriptRepair.repair(pluginsJS: text)
        let (repaired, layerRepairs) = PluginLayerRepair.repair(pluginsJS: scriptRepaired)
        let repairs = scriptRepairs + layerRepairs
        if !loggedPluginRepairPaths.contains(relativePath) {
            loggedPluginRepairPaths.insert(relativePath)
            if repairs.isEmpty {
                DebugLog.log("plugins.js served (checks: no repairs needed)")
            } else {
                DebugLog.log("plugins.js served with \(repairs.count) repair(s): \(repairs.joined(separator: "; "))")
            }
        }
        guard repaired != text, let body = repaired.data(using: .utf8) else { return false }
        serveData(body, contentType: "text/javascript", method: method, headers: headers, on: connection)
        return true
    }

    /// Serve a small in-memory body (build 46: rewritten HTML)
    /// with the same Range/Content-Length behaviour as
    /// A 1x1 transparent PNG (70 bytes), served in place of a
    /// file that is not a decodable image (build 56). It decodes
    /// anywhere a PNG decodes, so the engine's bitmap loads
    /// cleanly and the scene starts; the substitution is logged
    /// loudly at the call site, never silently.
    private static let placeholderPNG: Data = {
        Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!
    }()

    /// Build 59: 0.5 s of silence, AAC in an M4A container
    /// (1054 bytes), served in place of a MISSING audio file.
    /// A game that ships no system SEs (Cursor3/Decision2/
    /// Cancel2/Buzzer1) makes the engine throw LoadError on the
    /// first cursor move and freeze the main loop at the splash
    /// screen — the engine never recovers from a failed audio
    /// load. Silence is the audio equivalent of build 56's 1x1
    /// placeholder PNG: the bytes decode cleanly, the buffer
    /// loads, and the game plays on in silence. AAC is used
    /// (not Vorbis) because it is what the server already serves
    /// for .ogg URLs — the converted-audio swap — and
    /// decodeAudioData decodes it natively in this WKWebView,
    /// while Vorbis does not decode natively. Generated with
    /// ffmpeg (anullsrc, 44.1 kHz stereo, 0.5 s) and verified
    /// by decoding it back; the harness re-decodes the embedded
    /// bytes so a bad payload can never ship silently.
    private static let silentAudio: Data = {
        Data(base64Encoded: "AAAAHGZ0eXBNNEEgAAACAE00QSBpc29taXNvMgAAA1dtb292AAAAbG12aGQAAAAAAAAAAAAAAAAAAAPoAAAB9AABAAABAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAACgXRyYWsAAABcdGtoZAAAAAMAAAAAAAAAAAAAAAEAAAAAAAAB9AAAAAAAAAAAAAAAAQEAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAACRlZHRzAAAAHGVsc3QAAAAAAAAAAQAAAfQAAAQAAAEAAAAAAfltZGlhAAAAIG1kaGQAAAAAAAAAAAAAAAAAAKxEAABaIlXEAAAAAAAtaGRscgAAAAAAAAAAc291bgAAAAAAAAAAAAAAAFNvdW5kSGFuZGxlcgAAAAGkbWluZgAAABBzbWhkAAAAAAAAAAAAAAAkZGluZgAAABxkcmVmAAAAAAAAAAEAAAAMdXJsIAAAAAEAAAFoc3RibAAAAGpzdHNkAAAAAAAAAAEAAABabXA0YQAAAAAAAAABAAAAAAAAAAAAAgAQAAAAAKxEAAAAAAA2ZXNkcwAAAAADgICAJQABAASAgIAXQBUAAAAAAH0AAAAJQQWAgIAFEhBW5QAGgICAAQIAAAAgc3R0cwAAAAAAAAACAAAAFgAABAAAAAABAAACIgAAABxzdHNjAAAAAAAAAAEAAAABAAAAFwAAAAEAAABwc3RzegAAAAAAAAAAAAAAFwAAABcAAAAGAAAABgAAAAYAAAAGAAAABgAAAAYAAAAGAAAABgAAAAYAAAAGAAAABgAAAAYAAAAGAAAABgAAAAYAAAAGAAAABgAAAAYAAAAGAAAABgAAAAYAAAAGAAAAFHN0Y28AAAAAAAAAAQAAA4MAAAAac2dwZAEAAAByb2xsAAAAAgAAAAH//wAAABxzYmdwAAAAAHJvbGwAAAABAAAAFwAAAAEAAABidWR0YQAAAFptZXRhAAAAAAAAACFoZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAAC1pbHN0AAAAJal0b28AAAAdZGF0YQAAAAEAAAAATGF2ZjYyLjEyLjEwMgAAAAhmcmVlAAAAo21kYXTeAgBMYXZjNjIuMjguMTAyAEIgCMEYOCEQBGCMHCEQBGCMHCEQBGCMHCEQBGCMHCEQBGCMHCEQBGCMHCEQBGCMHCEQBGCMHCEQBGCMHCEQBGCMHCEQBGCMHCEQBGCMHCEQBGCMHCEQBGCMHCEQBGCMHCEQBGCMHCEQBGCMHCEQBGCMHCEQBGCMHCEQBGCMHCEQBGCMHCEQBGCMHA==")!
    }()

    /// Build 59: audio paths already served silence for, this
    /// server session (first occurrence only — a missing SE
    /// requested once per keypress would otherwise spam the log
    /// the way the 404s did before build 30's counting).
    private var silentAudioPaths: Set<String> = []

    /// Sniff the first and last bytes of a PNG/JPEG file and say
    /// whether it can decode (build 56). A file the decrypter
    /// missed still starts with the 16-byte "RPGMV" header; a
    /// truncated PNG has the signature but no IEND chunk; a
    /// truncated JPEG has SOI but no EOI marker. An unreadable
    /// file is reported valid — the plain serveFile path below
    /// handles it (404/empty), and the sniff must never hide a
    /// serving failure behind a placeholder.
    /// Build 57: sniff by CONTENT, not extension. Build 56
    /// branched on the extension first (`if ext == "png"`),
    /// so JPEG bytes under a .png name were rejected as "bad
    /// PNG signature" — 819 real images in one game (head
    /// ffd8ffe0: SOI + JFIF APP0) got the placeholder and the
    /// CG scenes went missing/green. The format is decided by
    /// the magic bytes: FFD8 -> JPEG (needs EOI at the end),
    /// PNG signature -> PNG (needs IEND at the end), RIFF +
    /// WEBP -> WebP (build 94: an MZ game encrypts some WebP
    /// images as .png_, and the decrypter accepts them — a
    /// WebP under a .png name is valid and is served as
    /// image/webp), anything else -> invalid. A JPEG under a
    /// .png name is valid and is served as-is; browsers decode
    /// by magic number.
    private func sniffImage(at fileURL: URL) -> ImageSniff {
        // Build 132 — the read is a file open: take a slot from
        // the 48-slot cap; without a slot within 2 s the sniff
        // is skipped (valid/unknown) and serveFile answers 503
        // if the overload persists, instead of the sniff hiding
        // it behind a placeholder.
        guard acquireFileReadSlot() else { return .valid(.unknown, width: nil, height: nil) }
        defer { releaseFileReadSlot() }
        guard let data = readFileDataWithRetry(fileURL) else { return .valid(.unknown, width: nil, height: nil) }
        // JPEG first: SOI (FF D8) at the head, EOI (FF D9) at
        // the tail. A .png name is irrelevant — the game ships
        // JPEG bytes under .png names.
        if data.count >= 2 && data[0] == 0xFF && data[1] == 0xD8 {
            if data.count < 4 { return .invalid("only \(data.count) bytes") }
            if !(data[data.count - 2] == 0xFF && data[data.count - 1] == 0xD9) {
                return .invalid("truncated — no EOI marker (\(data.count) bytes)")
            }
            let dims = Self.imageDimensions(from: data, format: .jpeg)
            return .valid(.jpeg, width: dims?.width, height: dims?.height)
        }
        // PNG: 8-byte signature at the head, 12-byte IEND
        // chunk at the tail.
        if data.count >= 8 {
            let pngSig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            if data.prefix(8).elementsEqual(pngSig) {
                let iend: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]
                if data.count < 12 || !data.suffix(12).elementsEqual(iend) {
                    return .invalid("truncated — no IEND chunk (\(data.count) bytes)")
                }
                let dims = Self.imageDimensions(from: data, format: .png)
                return .valid(.png, width: dims?.width, height: dims?.height)
            }
        }
        // WebP (build 94): "RIFF" + 4-byte little-endian size
        // + "WEBP" at bytes 8-11. The RIFF size is the byte
        // count after its own 4 bytes, so a file shorter than
        // 8 + size is truncated. A WebP under a .png name is
        // valid — the decrypter accepts it and the handler
        // serves it as image/webp.
        if data.count >= 12,
           data[0] == 0x52 && data[1] == 0x49 && data[2] == 0x46 && data[3] == 0x46,
           data[8] == 0x57 && data[9] == 0x45 && data[10] == 0x42 && data[11] == 0x50 {
            let riffSize = Int(data[4]) | (Int(data[5]) << 8) | (Int(data[6]) << 16) | (Int(data[7]) << 24)
            if data.count < 8 + riffSize {
                return .invalid("truncated WebP — RIFF size \(riffSize) but only \(data.count) bytes")
            }
            let dims = Self.imageDimensions(from: data, format: .webp)
            return .valid(.webp, width: dims?.width, height: dims?.height)
        }
        // Still encrypted: the decrypter missed this file.
        if data.count >= 5 && data[0] == 0x52 && data[1] == 0x50 && data[2] == 0x47 && data[3] == 0x4D && data[4] == 0x56 {
            return .invalid("RPGMV header — never decrypted")
        }
        if data.count < 8 { return .invalid("only \(data.count) bytes") }
        return .invalid("bad image signature (head \(data.prefix(8).map { String(format: "%02x", $0) }.joined()))")
    }

    /// Build 71 — image dimensions from the bytes the sniff
    /// already loads (diagnostic only, for the oversize
    /// count). PNG: the IHDR chunk holds width (bytes 16-19)
    /// and height (bytes 20-23), big-endian UInt32. JPEG:
    /// scan the segments for a Start-Of-Frame marker
    /// (0xC0-0xCF except 0xC4 DHT, 0xC8 JPG, 0xCC DAC); the
    /// SOF segment holds precision (1 byte), height (2
    /// bytes), width (2 bytes), big-endian. Returns nil when
    /// the dimensions cannot be read — the file is still
    /// valid; dimensions are a diagnostic, never a verdict.
    private static func imageDimensions(from data: Data, format: DetectedFormat) -> (width: Int, height: Int)? {
        switch format {
        case .png:
            guard data.count >= 24 else { return nil }
            let w = data[16...19].reduce(0) { ($0 << 8) | Int($1) }
            let h = data[20...23].reduce(0) { ($0 << 8) | Int($1) }
            return (w, h)
        case .jpeg:
            // Scan segments: SOI (FF D8) at 0-1, then marker
            // (FF + type) + length (2 bytes) per segment.
            // Standalone markers (RSTn, SOI, EOI, TEM) have
            // no length field and are 2 bytes.
            var i = 2
            while i + 1 < data.count {
                guard data[i] == 0xFF else { return nil }
                let marker = data[i + 1]
                if marker == 0xD8 || marker == 0xD9 || marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7) {
                    i += 2
                    continue
                }
                guard i + 3 < data.count else { return nil }
                let length = (Int(data[i + 2]) << 8) | Int(data[i + 3])
                guard length >= 2 else { return nil }
                // SOF0-15 except DHT (C4), JPG (C8), DAC (CC).
                if marker >= 0xC0 && marker <= 0xCF && marker != 0xC4 && marker != 0xC8 && marker != 0xCC {
                    guard i + 8 < data.count else { return nil }
                    let h = (Int(data[i + 5]) << 8) | Int(data[i + 6])
                    let w = (Int(data[i + 7]) << 8) | Int(data[i + 8])
                    return (w, h)
                }
                i += 2 + length
            }
            return nil
        case .webp:
            // WebP (build 94): the first chunk after the 12-byte
            // RIFF header names the flavour. VP8X (extended):
            // canvas width-1 (24 bits LE) at bytes 24-26,
            // height-1 at 27-29. VP8 (lossy): the frame header
            // carries a 3-byte start code (9D 01 2A) at 23-25,
            // then width/height as 14-bit LE at 26-27 and 28-29.
            // VP8L (lossless): 5 bytes at 21-24 pack width-1
            // (14 bits) and height-1 (14 bits). Nil when the
            // layout doesn't match — dimensions are a diagnostic,
            // never a verdict.
            guard data.count >= 20 else { return nil }
            let chunk = String(bytes: data[12..<16], encoding: .ascii)
            switch chunk {
            case "VP8X":
                guard data.count >= 30 else { return nil }
                let w = 1 + (Int(data[24]) | (Int(data[25]) << 8) | (Int(data[26]) << 16))
                let h = 1 + (Int(data[27]) | (Int(data[28]) << 8) | (Int(data[29]) << 16))
                return (w, h)
            case "VP8 ":
                guard data.count >= 30,
                      data[23] == 0x9D && data[24] == 0x01 && data[25] == 0x2A else { return nil }
                let w = Int(data[26]) | ((Int(data[27]) & 0x3F) << 8)
                let h = Int(data[28]) | ((Int(data[29]) & 0x3F) << 8)
                return (w, h)
            case "VP8L":
                guard data.count >= 25 else { return nil }
                let w = 1 + (Int(data[21]) | ((Int(data[22]) & 0x3F) << 8))
                let h = 1 + (((Int(data[22]) >> 6) | (Int(data[23]) << 2) | ((Int(data[24]) & 0x0F) << 10)))
                return (w, h)
            default:
                return nil
            }
        case .unknown:
            return nil
        }
    }

    /// serveFile. The body is sent in one sendBytes — HTML
    /// files are kilobytes, so no streaming is needed. Range
    /// requests on HTML are essentially never made, but the
    /// slicing is implemented anyway so a ranged request gets a
    /// correct 206 instead of a wrong 200.
    private func serveData(_ data: Data, contentType: String, method: String, headers: [String: String], on connection: NWConnection) {
        let fileSize = UInt64(data.count)
        if fileSize == 0 {
            let header = "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nContent-Length: 0\r\nAccept-Ranges: bytes\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
            sendBytes(connection, Data(header.utf8)) { connection.cancel() }
            return
        }
        var range: (start: UInt64, end: UInt64)? = nil
        var statusLine = "200 OK"
        if let rangeHeader = headers["range"], rangeHeader.hasPrefix("bytes=") {
            let spec = String(rangeHeader.dropFirst("bytes=".count))
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            if bounds.count == 2 {
                if let start = UInt64(bounds[0]), bounds[1].isEmpty {
                    range = (start, fileSize - 1)
                } else if let end = UInt64(bounds[1]), bounds[0].isEmpty {
                    let suffix = min(end, fileSize)
                    range = (fileSize - suffix, fileSize - 1)
                } else if let start = UInt64(bounds[0]), let end = UInt64(bounds[1]) {
                    range = (start, min(end, fileSize - 1))
                }
                if let range, range.start >= fileSize || range.start > range.end {
                    let header = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(fileSize)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    sendBytes(connection, Data(header.utf8)) { connection.cancel() }
                    return
                }
                if range != nil { statusLine = "206 Partial Content" }
            }
        }
        let start = range?.start ?? 0
        let end = range?.end ?? (fileSize - 1)
        let length = end - start + 1
        var header = "HTTP/1.1 \(statusLine)\r\nContent-Type: \(contentType)\r\nContent-Length: \(length)\r\nAccept-Ranges: bytes\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n"
        if let range {
            header += "Content-Range: bytes \(range.start)-\(range.end)/\(fileSize)\r\n"
        }
        header += "\r\n"
        var response = Data(header.utf8)
        if method != "HEAD" {
            response.append(data[Int(start)...Int(end)])
            bytesServedTotal += length
            if contentType.hasPrefix("image/") { imageBytesServedTotal += length }
        }
        sendBytes(connection, response) { connection.cancel() }
    }

    private func serveFile(_ fileURL: URL, method: String, headers: [String: String], on connection: NWConnection, contentTypeOverride: String? = nil) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let sizeNumber = attrs[.size] as? NSNumber else {
            sendSimple(connection, status: "404 Not Found", body: "Not found")
            return
        }
        let fileSize = UInt64(sizeNumber.uint64Value)
        // Build 94: the sniff can override the content type —
        // a WebP under a .png name is served as image/webp,
        // not image/png. Otherwise the extension decides.
        let contentType = contentTypeOverride ?? contentType(for: fileURL.pathExtension)

        // Empty file: headers only, no body math (avoids UInt64
        // underflow on fileSize - 1 below).
        if fileSize == 0 {
            let header = "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nContent-Length: 0\r\nAccept-Ranges: bytes\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
            sendBytes(connection, Data(header.utf8)) { connection.cancel() }
            return
        }

        // Range: bytes=start-end, bytes=start-, or bytes=-suffix.
        var range: (start: UInt64, end: UInt64)? = nil
        var statusLine = "200 OK"
        if let rangeHeader = headers["range"], rangeHeader.hasPrefix("bytes=") {
            let spec = String(rangeHeader.dropFirst("bytes=".count))
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            if bounds.count == 2 {
                if let start = UInt64(bounds[0]), bounds[1].isEmpty {
                    range = (start, fileSize - 1)
                } else if let end = UInt64(bounds[1]), bounds[0].isEmpty {
                    let suffix = min(end, fileSize)
                    range = (fileSize - suffix, fileSize - 1)
                } else if let start = UInt64(bounds[0]), let end = UInt64(bounds[1]) {
                    range = (start, min(end, fileSize - 1))
                }
                if let range, range.start >= fileSize || range.start > range.end {
                    let header = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(fileSize)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    sendBytes(connection, Data(header.utf8)) { connection.cancel() }
                    return
                }
                if range != nil { statusLine = "206 Partial Content" }
            }
        }

        let start = range?.start ?? 0
        let end = range?.end ?? (fileSize - 1)
        let length = fileSize == 0 ? 0 : (end - start + 1)
        var header = "HTTP/1.1 \(statusLine)\r\nContent-Type: \(contentType)\r\nContent-Length: \(length)\r\nAccept-Ranges: bytes\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n"
        if let range {
            header += "Content-Range: bytes \(range.start)-\(range.end)/\(fileSize)\r\n"
        }
        header += "\r\n"
        let headerData = Data(header.utf8)
        if method == "HEAD" || fileSize == 0 {
            sendBytes(connection, headerData) { connection.cancel() }
            return
        }
        bytesServedTotal += length
        if contentType.hasPrefix("image/") { imageBytesServedTotal += length }
        sendBytes(connection, headerData) { [weak self] in
            guard let self else { connection.cancel(); return }
            self.queue.async {
                self.streamFile(fileURL, from: start, length: length, on: connection)
            }
        }
    }

    /// Stream a byte range of a file to the connection in 64 KiB
    /// chunks, so a large video/audio file is never loaded whole.
    /// Async recursion: each chunk is sent, and the next chunk is
    /// read only after that send completes. Never block the server
    /// queue waiting for a send — the send completion runs on this
    /// same queue, so blocking it would deadlock.
    private func streamFile(_ fileURL: URL, from start: UInt64, length: UInt64, on connection: NWConnection) {
        // Build 132 — the open is a file read: take a slot from
        // the 48-slot cap; without one the request is 503, not a
        // silent cancel. Retry the open on EMFILE/ENFILE/EAGAIN
        // (a burst can starve it for a moment); a persistent
        // overload is 503, any other failure keeps the old
        // cancel behaviour.
        guard acquireFileReadSlot() else {
            sendOverloaded(connection)
            return
        }
        let slot = FileReadSlot(self)
        var handle: FileHandle? = nil
        var lastCode = 0
        for attempt in 0..<3 {
            do { handle = try FileHandle(forReadingFrom: fileURL); break }
            catch {
                lastCode = (error as NSError).code
                if lastCode != EMFILE && lastCode != ENFILE && lastCode != EAGAIN { break }
                usleep(UInt32(20 << attempt) * 1000)
            }
        }
        guard let handle else {
            if lastCode == EMFILE || lastCode == ENFILE || lastCode == EAGAIN {
                sendOverloaded(connection)
            } else {
                connection.cancel()
            }
            return
        }
        do {
            try handle.seek(toOffset: start)
        } catch {
            try? handle.close()
            connection.cancel()
            return
        }
        sendNextChunk(handle: handle, remaining: length, on: connection, slot: slot)
    }

    private func sendNextChunk(handle: FileHandle, remaining: UInt64, on connection: NWConnection, slot: FileReadSlot? = nil) {
        guard remaining > 0 else {
            try? handle.close()
            connection.cancel()
            return
        }
        let toRead = Int(min(remaining, 64 * 1024))
        let chunk: Data
        do {
            guard let data = try handle.read(upToCount: toRead), !data.isEmpty else {
                try? handle.close()
                connection.cancel()
                return
            }
            chunk = data
        } catch {
            try? handle.close()
            connection.cancel()
            return
        }
        connection.send(content: chunk, completion: .contentProcessed({ [weak self] error in
            guard let self else {
                try? handle.close()
                connection.cancel()
                return
            }
            if error != nil {
                try? handle.close()
                connection.cancel()
                return
            }
            let left = remaining - UInt64(chunk.count)
            self.queue.async {
                self.sendNextChunk(handle: handle, remaining: left, on: connection, slot: slot)
            }
        }))
    }

    // MARK: - Build 132 helpers (fd guard + 404 diagnostics)

    /// Cap in-flight file reads at 48 (the fd guard): a read that
    /// cannot get a slot within 2 s is queued no longer — the
    /// caller answers 503 / defers instead.
    private func acquireFileReadSlot() -> Bool {
        if fileReadSemaphore.wait(timeout: .now() + 2) == .success {
            fileReadInFlight += 1
            return true
        }
        return false
    }

    private func releaseFileReadSlot() {
        fileReadInFlight = max(0, fileReadInFlight - 1)
        fileReadSemaphore.signal()
    }

    /// A slot holder whose deinit releases the slot — a stream
    /// keeps one alive for the whole chunked send, so the slot
    /// is held exactly while the file is open.
    private final class FileReadSlot {
        weak var server: LocalGameServer?
        init(_ server: LocalGameServer) { self.server = server }
        deinit { server?.releaseFileReadSlot() }
    }

    /// Read a whole file, retrying the open when the process is
    /// out of file descriptors (EMFILE/ENFILE/EAGAIN) instead of
    /// failing at once; nil when it still cannot be read (the
    /// caller treats unreadable as valid/unknown and the plain
    /// serve path answers for it).
    private func readFileDataWithRetry(_ fileURL: URL) -> Data? {
        var lastCode = 0
        for attempt in 0..<3 {
            do { return try Data(contentsOf: fileURL) }
            catch {
                lastCode = (error as NSError).code
                if lastCode != EMFILE && lastCode != ENFILE && lastCode != EAGAIN { return nil }
                usleep(UInt32(20 << attempt) * 1000)
            }
        }
        _ = lastCode
        return nil
    }

    /// Overload is 503 with Retry-After, never 404: the engine's
    /// ResourceHandler treats it as transient and retries,
    /// instead of showing the Loading Error screen for a file
    /// that exists.
    private func sendOverloaded(_ connection: NWConnection) {
        overload503Count += 1
        let body = "Server busy — retry"
        let response = "HTTP/1.1 503 Service Unavailable\r\nContent-Type: text/plain\r\nContent-Length: \(body.count)\r\nRetry-After: 1\r\nConnection: close\r\n\r\n\(body)"
        sendBytes(connection, Data(response.utf8)) { connection.cancel() }
    }

    /// Current open-fd count (entries in /dev/fd), or -1 when it
    /// cannot be read. A burst at the 256 soft limit shows up
    /// here as a count near 256.
    private static func openFdCount() -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd"))?.count ?? -1
    }

    /// Entry count of the folder holding `relative`, or -1.
    private static func directoryEntryCount(root: URL, relative: String) -> Int {
        let parent = (relative as NSString).deletingLastPathComponent
        var dirURL = root
        if !parent.isEmpty {
            for component in parent.split(separator: "/") { dirURL.appendPathComponent(String(component)) }
        }
        return (try? FileManager.default.contentsOfDirectory(atPath: dirURL.path))?.count ?? -1
    }

    /// One-line 404 diagnostics: errno of the failed open,
    /// fileExists + access() results, open-fd count, in-flight
    /// requests, in-flight file reads, and the folder's entry
    /// count — the fields that decide "missing file" vs
    /// "fd exhaustion".
    private static func notFoundDiagnostics(relative: String, root: URL, fileURL: URL, openErrno: Int32, inFlight: Int, fileReads: Int) -> String {
        let exists = FileManager.default.fileExists(atPath: fileURL.path)
        let readable = access(fileURL.path, R_OK) == 0
        return "errno=\(openErrno) exists=\(exists) accessR=\(readable) fds=\(openFdCount()) inflight=\(inFlight) fileReads=\(fileReads) dirEntries=\(directoryEntryCount(root: root, relative: relative))"
    }

    // MARK: - Small helpers

    /// 404 fallback (build 30): the requested file is missing under
    /// its exact name — scan the parent directory once for a file
    /// that matches case-insensitively or under a different Unicode
    /// normal form (NFC vs NFD). A zip can store a name in one form
    /// while the engine requests the other, and a byte-exact lookup
    /// then 404s for a file that is really there. Only runs on a
    /// 404, only matches regular files, and the match is always
    /// inside the game root (the parent dir is derived from the
    /// already-checked decoded path), so the traversal guard still
    /// holds. Returns nil when nothing matches.
    private func resolveByDirectoryScan(relative: String) -> URL? {
        let parent = (relative as NSString).deletingLastPathComponent
        let name = (relative as NSString).lastPathComponent
        guard !name.isEmpty else { return nil }
        var dirURL = root
        if !parent.isEmpty {
            for component in parent.split(separator: "/") {
                dirURL.appendPathComponent(String(component))
            }
        }
        dirURL = dirURL.standardizedFileURL
        guard dirURL.path == root.path || dirURL.path.hasPrefix(root.path + "/") else { return nil }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: dirURL.path)
        } catch {
            // Build 132 — record the failure errno: a scan that
            // throws with EMFILE/ENFILE is overload, not a
            // missing file, and the 404 branch answers 503.
            lastDirectoryScanErrno = Int32((error as NSError).code)
            return nil
        }
        let folded = name.lowercased()
        let nfc = name.precomposedStringWithCanonicalMapping
        let nfd = name.decomposedStringWithCanonicalMapping
        for candidate in names {
            guard candidate != name else { continue }
            let matches = candidate.lowercased() == folded
                || candidate.precomposedStringWithCanonicalMapping == nfc
                || candidate.decomposedStringWithCanonicalMapping == nfd
            guard matches else { continue }
            let candidateURL = dirURL.appendingPathComponent(candidate).standardizedFileURL
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: candidateURL.path, isDirectory: &isDir),
                  !isDir.boolValue else { continue }
            return candidateURL
        }
        return nil
    }

    /// The plain file for an encrypted request name (build 31):
    /// `Cursor4.ogg_` -> `Cursor4.ogg`, `Foo.m4a_` -> `Foo.m4a`,
    /// `Bar.png_` -> `Bar.png`, MV `.rpgmvo` -> `.ogg`,
    /// `.rpgmvm` -> `.m4a`, `.rpgmvp` -> `.png`. Nil for any other
    /// extension. Only the URL is returned — the caller checks
    /// the file exists before serving it.
    private func decryptedSibling(for fileURL: URL) -> URL? {
        let plain: String
        switch fileURL.pathExtension.lowercased() {
        case "ogg_", "rpgmvo": plain = "ogg"
        case "m4a_", "rpgmvm": plain = "m4a"
        case "png_", "rpgmvp": plain = "png"
        default: return nil
        }
        return fileURL.deletingPathExtension().appendingPathExtension(plain)
    }

    /// Build 59: is this request for an audio file? Any of the
    /// engine's audio extensions, in any folder — the missing-
    /// audio rule is general (a game missing any SE/BGM/ME
    /// cannot LoadError-crash), not limited to audio/se or to
    /// the four stock system SE names.
    private func isMissingAudioRequest(_ relative: String) -> Bool {
        let ext = (relative as NSString).pathExtension.lowercased()
        return ext == "ogg" || ext == "m4a" || ext == "mp3" || ext == "wav"
    }

    /// Build 59: the converted .m4a next to a requested .ogg
    /// (import converted it, the .ogg was later deleted). Nil
    /// for any other extension. Only the URL is returned — the
    /// caller checks the file exists before serving it.
    private func convertedAudioSibling(for fileURL: URL) -> URL? {
        guard fileURL.pathExtension.lowercased() == "ogg" else { return nil }
        return fileURL.deletingPathExtension().appendingPathExtension("m4a")
    }

    /// For a 404: does the same base name exist on disk under a
    /// different extension? Checks the extensions a missing audio
    /// or video file could plausibly live under — .ogg (the game
    /// ships only .ogg), .rpgmvm (still-encrypted MV audio the
    /// decrypter should have handled), .m4a_ (still-encrypted MZ
    /// audio), .mp4 (converted video next to a .webm), .webm (the
    /// original next to a converted .mp4). Log only — with two
    /// deliberate exceptions: a .ogg request WITH a converted
    /// .m4a sibling never 404s, because respond() serves the .m4a
    /// in its place (see there), and likewise .webm with an .mp4
    /// sibling.
    private func siblingNote(for fileURL: URL) -> String {        let base = fileURL.deletingPathExtension()
        let fm = FileManager.default
        var found: [String] = []
        for ext in ["ogg", "rpgmvm", "rpgmvp", "png_", "m4a_", "mp4", "webm"] {
            if fm.fileExists(atPath: base.appendingPathExtension(ext).path) {
                found.append(".\(ext)")
            }
        }
        return found.isEmpty ? "no sibling" : "sibling \(found.joined(separator: ", ")) exists"
    }

    private func sendSimple(_ connection: NWConnection, status: String, body: String) {
        let bodyData = Data(body.utf8)
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/plain\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
        var data = Data(response.utf8)
        data.append(bodyData)
        sendBytes(connection, data) { connection.cancel() }
    }

    private func sendBytes(_ connection: NWConnection, _ data: Data, completion: @escaping () -> Void) {
        connection.send(content: data, completion: .contentProcessed({ _ in completion() }))
    }

    private func contentType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html"
        case "js", "mjs": return "text/javascript"
        case "json": return "application/json"
        case "css": return "text/css"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        case "ogg": return "audio/ogg"
        case "m4a": return "audio/mp4"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "webm": return "video/webm"
        case "mp4": return "video/mp4"
        case "txt": return "text/plain"
        case "xml": return "application/xml"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        default: return "application/octet-stream"
        }
    }
}
