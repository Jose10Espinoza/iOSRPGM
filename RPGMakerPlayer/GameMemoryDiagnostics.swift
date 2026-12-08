import Foundation

/// Memory diagnostics (build 38).
///
/// The event: Jose played SAO for ~4.5 minutes (session
/// 2026-12-08T06:29:48–06:33:59Z, Dec 7 22:29–22:33 PST) and the
/// web content process was killed —
/// `webContentProcessDidTerminate — game process stopped (often
/// out of memory)` — after several map changes (apartment →
/// coffee shop → clothing store → convenience store → arcade →
/// street → gym → hotel hallway). The app's termination screen
/// showed, Try Again reloaded to the title screen, and he exited
/// normally. The game is 9.3 GB with many large images.
///
/// What is UNKNOWN, and what this file exists to find out: whether
/// the growth is JS heap (the engine's ImageManager cache, game
/// objects) or native image/texture memory (decoded bitmaps the JS
/// heap never sees). `performance.memory` answers the JS half;
/// the image-serve count (LocalGameServer) and the ImageManager
/// cache count (the fallback below) are the only native-side
/// proxies the app can see without private API.
///
/// Diagnostics ONLY. Nothing here changes behaviour: no
/// auto-reload, no cache trimming, no mutation of any game
/// object, no change to the choice fallback, the plugin scanner,
/// or the video observer. The heap poll only READS. The
/// termination screen text is unchanged.
enum GameMemoryDiagnostics {
    /// Poll cadence: every 10 s while the player is open.
    static let pollInterval: TimeInterval = 10

    /// How much the used JS heap must move before a poll writes a
    /// line (10 MB absolute or 10% relative, whichever trips
    /// first). A steady session costs ~1 line; a growing one
    /// shows the growth.
    static let heapLogDeltaMB: Double = 10
    static let heapLogDeltaFraction: Double = 0.10

    /// How much the fallback image counts must move before a poll
    /// writes a line (10 images / 10 cache entries).
    static let fallbackLogDelta: Int = 10

    /// Read-only heap snapshot, evaluated from Swift via
    /// evaluateJavaScript (the existing JS bridge) — NOT injected
    /// as a user script, so there is no in-page timer and no code
    /// running inside the game loop. It only READS:
    /// `performance.memory` (used/total/limit), and — only when
    /// that is undefined — `document.images.length` plus the size
    /// of `ImageManager._cache` (Map size or key count, read-only).
    /// It never writes, clears, deletes, or calls any mutating
    /// method on any game object, and never touches localStorage
    /// or any save data. Returns a JSON string so the Swift side
    /// can parse it without bridging numbers through
    /// evaluateJavaScript's result type.
    static let heapScript = """
    (function () {
      try {
        var out = {};
        var m = (typeof performance !== 'undefined') ? performance.memory : undefined;
        if (m) {
          out.used = m.usedJSHeapSize;
          out.total = m.totalJSHeapSize;
          out.limit = m.jsHeapSizeLimit;
        } else {
          out.perfMemory = false;
          out.images = (typeof document !== 'undefined' && document.images) ? document.images.length : 0;
          try {
            var c = (typeof window.ImageManager !== 'undefined') ? window.ImageManager._cache : null;
            if (c) {
              if (typeof Map !== 'undefined' && c instanceof Map) { out.imageCache = c.size; }
              else { var n = 0; for (var k in c) { n++; } out.imageCache = n; }
            }
          } catch (e) {}
        }
        return JSON.stringify(out);
      } catch (e) { return JSON.stringify({ error: String(e) }); }
    })();
    """

    /// One heap reading, parsed from the script above. The MB
    /// fields are set only when performance.memory exists; the
    /// image counts only when it does not.
    struct Reading {
        let usedMB: Double?
        let totalMB: Double?
        let limitMB: Double?
        let images: Int?
        let imageCache: Int?
        let at: Date
        var hasPerfMemory: Bool { usedMB != nil }
    }

    /// Parse the script's JSON string into a Reading. Nil when
    /// the page is gone, the result is not a string, or the shape
    /// is not the expected one (including an {error:} payload).
    static func parse(_ text: String, at date: Date) -> Reading? {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["error"] == nil else { return nil }
        func mb(_ key: String) -> Double? {
            guard let number = json[key] as? NSNumber else { return nil }
            return number.doubleValue / 1_048_576
        }
        func count(_ key: String) -> Int? {
            (json[key] as? NSNumber)?.intValue
        }
        return Reading(
            usedMB: mb("used"), totalMB: mb("total"), limitMB: mb("limit"),
            images: count("images"), imageCache: count("imageCache"),
            at: date
        )
    }

    /// Log-worthy change? The first reading always logs. After
    /// that, a performance.memory reading logs only when the used
    /// heap moved by more than 10 MB or more than 10% since the
    /// last LOGGED reading; a fallback reading logs only when
    /// either image count moved by 10 or more.
    static func shouldLog(_ reading: Reading, lastLogged: Reading?) -> Bool {
        guard let last = lastLogged else { return true }
        if reading.hasPerfMemory, let used = reading.usedMB, let lastUsed = last.usedMB {
            let delta = abs(used - lastUsed)
            return delta > heapLogDeltaMB || (lastUsed > 0 && delta / lastUsed > heapLogDeltaFraction)
        }
        if !reading.hasPerfMemory {
            let imageDelta = abs((reading.images ?? 0) - (last.images ?? 0))
            let cacheDelta = abs((reading.imageCache ?? 0) - (last.imageCache ?? 0))
            return imageDelta >= fallbackLogDelta || cacheDelta >= fallbackLogDelta
        }
        return true
    }

    /// The human-readable fragment for a reading, shared by the
    /// poll line, the exit line, and the termination block.
    static func describe(_ reading: Reading) -> String {
        if let used = reading.usedMB, let total = reading.totalMB, let limit = reading.limitMB {
            return "used=\(formatMB(used))MB total=\(formatMB(total))MB limit=\(formatMB(limit))MB"
        }
        var parts: [String] = []
        if let images = reading.images { parts.append("document.images=\(images)") }
        if let cache = reading.imageCache { parts.append("imageCache=\(cache)") }
        return parts.isEmpty ? "no heap data" : parts.joined(separator: " ") + " (performance.memory unavailable)"
    }

    /// The one line a poll writes when the reading is worth
    /// logging.
    static func line(for reading: Reading) -> String {
        "memory heap: \(describe(reading))"
    }

    /// The termination block: one line per fact the next
    /// diagnosis needs, all from state recorded while the game
    /// was alive — the dead process cannot be asked anything.
    /// `lastReadingAgeSeconds` is how long before the kill the
    /// last reading was taken.
    static func terminationLines(
        uptimeSeconds: Int,
        lastReading: Reading?,
        lastReadingAgeSeconds: Int?,
        scene: String?,
        lastBootStates: [String],
        imageServeCount: Int,
        uniqueImageCount: Int
    ) -> [String] {
        var lines: [String] = []
        lines.append("memory termination report: uptime=\(uptimeSeconds)s since player opened")
        if let reading = lastReading, let age = lastReadingAgeSeconds {
            lines.append("memory termination report: last heap \(describe(reading)) (taken \(age)s before the kill)")
        } else {
            lines.append("memory termination report: no heap reading yet (game had not loaded when the process died)")
        }
        lines.append("memory termination report: scene=\(scene ?? "none seen yet") (last boot-state scene)")
        lines.append("memory termination report: image serves=\(imageServeCount) total, \(uniqueImageCount) unique paths this session")
        if lastBootStates.isEmpty {
            lines.append("memory termination report: last boot states: none seen")
        } else {
            lines.append("memory termination report: last boot states: \(lastBootStates.joined(separator: " | "))")
        }
        return lines
    }

    /// One decimal place (412.3), so heap lines stay comparable
    /// across polls.
    private static func formatMB(_ value: Double) -> String {
        String(format: "%.1f", value)
    }
}
