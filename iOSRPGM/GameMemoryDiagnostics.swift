import Foundation

/// Memory diagnostics (build 38).
///
/// The event: a game was played for ~4.5 minutes (session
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
/// Build 40: the heap script's cache read is fixed (MV 1.5+
/// keeps the cache in `ImageManager._imageCache._items`, not
/// `_cache` — the old read found nothing, so the cache was
/// invisible in every reading) and now reports cache pixels
/// and reserved counts, which is the proof that the build 40
/// image-cache sweeper (GameImageCache) bounds the growth.
///
/// Diagnostics ONLY. Nothing here changes behaviour: no
/// auto-reload, no cache trimming, no mutation of any game
/// object, no change to the choice fallback, the plugin scanner,
/// or the video observer. The heap poll only READS. The
/// termination screen text is unchanged.
///
/// Build 63: the store that kills the process is the MV cache +
/// Pixi GPU textures, so the heap script merges the JS
/// `__iosrpgmPixiStores()` reading into the same heap line:
/// Pixi `_managedTextures` count + TOTAL texture pixels (sum of
/// width*height across the managed textures) + GC count/maxIdle
/// + total textures destroyed by the sweeper's destroy-on-evict,
/// alongside the MV cache stats. The termination report's
/// last-heap line also carries the reading's own timestamp, so a
/// stale reading is distinguishable from a frozen cache (the
/// kill-time heap reading was identical to the digit to one from
/// ~6.7 minutes earlier).
///
/// Build 64: build 63's Pixi diagnostic produced NO numbers on
/// device (pixiManaged / texPx / gcCount / gcMaxIdle appear
/// ZERO times in the 2026-12-09 09:57 PST session logs) and the
/// heap poll went silent after 17:51:51 because `shouldLog()`
/// stopped firing (the cache was frozen at 202 items / 99M px,
/// so no delta tripped, and the Pixi stores were all empty).
/// The heap script now also merges the renderer-reachability
/// fields from `__iosrpgmPixiStores()` — renderer type (webgl /
/// canvas / unknown / none), textureGC / textureManager
/// presence, whether Graphics exists, and total canvases freed
/// — so the next log says which renderer the game uses and
/// whether the Pixi reads can ever work. `shouldLog()` fires
/// on a renderer-type change, and while the renderer is missing
/// it fires at least once a minute so the poll proves the
/// renderer is still missing instead of going silent (the heap
/// line also rides the errors ring, so a once-a-minute line
/// costs 5 lines in a 5-minute session, not a flood). Canvas
/// freeing is logged on its own movement (≥10) like texture
/// destroys.
///
/// Build 65: build 64 crashed AGAIN on device (Jose's
/// 2026-12-09 11:07 PST session, logs
/// iOSRPGM-debug-1c5186ea.log + iOSRPGM-errors-2990abd5.log):
/// kill at 19:06:40.044Z, uptime 122 s, Scene_Map, 5,828
/// serves / 5,828 unique, NO TypeError — and the build 64
/// diagnostic settled the renderer question: it is
/// definitively CANVAS (`renderer=canvas texGC=no texMgr=no`),
/// so there are no GPU textures and the build 63 destroy
/// path can never fire; and canvasFreed = 0 AND texDestroyed
/// = 0, so build 64 Fix 1 never fired either (a decoded
/// never-drawn bitmap HAS a __baseTexture from
/// `Bitmap.decode()`, backed by the Image, and NO canvas —
/// its decoded pixels live ONLY in its `_image`). The heap
/// script now also merges total Images freed on the build 65
/// Canvas eviction path (`imagesFreed`), and `shouldLog()`
/// fires on its movement (≥10) like texture destroys and
/// canvases freed, so the poll does not go silent while the
/// new counter moves.
///
/// Build 66: build 65 fixed the OOM (Jose's 2026-12-09 11:35
/// PST session, logs iOSRPGM-debug-ba2a7302.log +
/// iOSRPGM-errors-1c43998a.log: NO webContentProcessDidTerminate
/// in ~6m33s, normal "server stopping" exit; imagesFreed
/// climbed 779 -> 3140 -> 6530), but eviction clears Images,
/// so menu / CG / choice images must re-fetch + re-decode on
/// first use in a session (1-2 s pop-in). The sweeper now pins
/// the hot set (URLs loaded 3+ times, max 100 URLs / 50M px)
/// and warms it at boot from localStorage. The heap script
/// merges the hot-set size and px (`hot` / `hotPx`) from
/// `__iosrpgmPixiStores()`, `shouldLog()` fires on hot-set
/// movement (size by >=5, px by >=5M), and `describe()`
/// appends `hot=<n> hotPx=<n>` — so the next log proves the
/// pin is working and bounded. The CG gallery first-open
/// pop-in is NOT fixed by this build (too many/large to
/// preload); only the menu icons, the choice buttons, and
/// images reused 3+ times are.
///
/// Build 68: CORRECTION — build 65 did NOT fix the OOM.
/// Jose's next build 65 session (2026-12-09 12:25 PST, logs
/// iOSRPGM-debug-afc763f3.log + iOSRPGM-errors-87b12e25.log)
/// crashed at 386 s uptime (Scene_Map, 8,424 serves / 8,424
/// unique paths, NO TypeError); the earlier ~6m33s session
/// just exited before the kill. Decisive: imagesFreed froze
/// at 6530 from 19:48:09 to the kill (~5m50s, no heap lines
/// after 19:48:09) while images kept loading — the
/// image-clearing STOPS ~6 min in and memory then grows
/// until the kill, and the heap poll went silent because
/// `shouldLog()` stopped firing (nothing moved). So build 68
/// is a DIAGNOSTIC, not a fix: it changes NO behaviour, it
/// only adds logging so the next crash reveals why the
/// freeing stops. The heap script merges the freeing-health
/// fields (cumulative evictions, live-sprite walk outcome
/// counts + last failure reason, latest eviction's
/// live/skipped counts, whether a sync eviction fired in the
/// last 30 s) from `__iosrpgmPixiStores()`; `describe()`
/// appends them to the last-heap line, so the termination
/// block carries the summary; and a separate 30 s
/// freeing-health poll (PlayerView, `healthInterval`) writes
/// `healthLine(for:)` UNCONDITIONALLY — no `shouldLog` gate
/// — so a freeze shows as a flat line instead of silence.
/// The line rides the errors ring like the heap line (the
/// 100-line ring survives; the 2,000-line debug log does
/// not). ~12 lines in a 6-minute session.
///
/// Build 71: Claude's OOM answers (2026-12-09) add the
/// counters that distinguish the four freeze causes, and
/// Build 71 adds the memory watch. The heap script
/// merges the new fields from __iosrpgmPixiStores(): a
/// unique sequence number per read (healthSeq), the sweep
/// liveness (sweepTick / sweepAgeMs / sweepDurMs /
/// sweepBusy), the caught-exception counter + last message
/// (evictCaught / evictCaughtLast), and the WeakRef
/// registry (regCount / regPx / regSupported). healthLine
/// appends them after the existing fields (the build-68
/// field order is preserved), plus the post-burst served
/// folders and the app-process memory sample (available /
/// peak footprint / lowest available) when the caller
/// passes them. terminationLines gains the same memory
/// sample, the cumulative served-folder counts, the
/// oversize-image count + px, and the previous-session
/// marker — all as optional parameters, appended after the
/// existing lines. AppMemorySample is the one sample type
/// (available / peak / lowest, all MB); the footprint is
/// read via mach task_info, the available memory via
/// os_proc_available_memory() (already bridged for build
/// 70). No behaviour change: this file still only reads
/// and reports.
enum GameMemoryDiagnostics {
    /// Poll cadence: every 10 s while the player is open.
    static let pollInterval: TimeInterval = 10

    /// Freeing-health cadence (build 68): every 30 s while
    /// the player is open. The line is written unconditionally
    /// (no shouldLog gate) so a freeze shows as a flat line
    /// instead of silence.
    static let healthInterval: TimeInterval = 30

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
    /// that is undefined — `document.images.length` plus the
    /// ImageManager cache size and pixels.
    ///
    /// Build 40: the cache read was wrong. MV 1.5+ keeps the
    /// cache in `ImageManager._imageCache` (an ImageCache whose
    /// entries live in `_items`, each with `bitmap` and
    /// `reservationId`) — the old `ImageManager._cache` does
    /// not exist there, so every fallback reading logged only
    /// `document.images=0` and the cache was invisible. The
    /// script now prefers `window.__iosrpgmCacheStats()`
    /// (installed by GameImageCache), then reads
    /// `_imageCache._items` directly, then the old `_cache`
    /// shape. Cache pixels (sum of bitmap width*height — see
    /// GameImageCache for what it is: NOMINAL decoded size,
    /// not RAM, relabelled `cacheNominalPx` in the log lines
    /// in build 51 after a 4.28B reading) is the number that
    /// proves whether the build 40 sweeper bounds the growth.
    /// It never writes, clears, deletes, or calls any mutating
    /// method on any game object, and never touches
    /// localStorage or any save data. Returns a JSON string so
    /// the Swift side can parse it without bridging numbers
    /// through evaluateJavaScript's result type.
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
            if (typeof window.__iosrpgmCacheStats === 'function') {
              var s = JSON.parse(window.__iosrpgmCacheStats());
              out.imageCache = s.items;
              out.cachePixels = s.pixels;
              out.cacheReserved = s.reserved;
            } else if (typeof window.ImageManager !== 'undefined') {
              var im = window.ImageManager;
              var cache = im._imageCache || im._cache || null;
              var items = cache ? (cache._items || null) : null;
              if (items) {
                var n = 0, px = 0, res = 0;
                for (var k in items) {
                  var it = items[k];
                  if (!it) continue;
                  n++;
                  var b = it.bitmap || null;
                  if (b && typeof b.width === 'number' && typeof b.height === 'number') px += b.width * b.height;
                  if (it.reservationId) res++;
                }
                out.imageCache = n;
                out.cachePixels = px;
                out.cacheReserved = res;
              } else if (cache) {
                if (typeof Map !== 'undefined' && cache instanceof Map) { out.imageCache = cache.size; }
                else { var n2 = 0; for (var k2 in cache) { n2++; } out.imageCache = n2; }
              }
            }
          } catch (e) {}
        }
        // Build 63: the real live stores — Pixi managed-texture
        // count + GC count/maxIdle + total textures destroyed
        // by the sweeper (see GameImageCache). Read-only merge;
        // keys are omitted when the sweeper is not installed
        // or the renderer has no textureGC yet.
        // Build 64: also merge the renderer-reachability
        // fields — renderer type, textureGC / textureManager
        // presence, whether Graphics exists, and total
        // canvases freed on the no-BaseTexture path — so the
        // heap line says which renderer the game uses and
        // whether the Pixi reads can ever work.
        // Build 66: also merge the hot-set size and px, so
        // the heap line proves the pin is working and
        // bounded.
        // Build 68: also merge the freeing-health fields —
        // cumulative evictions, live-sprite walk outcome
        // counts + last failure reason, latest eviction's
        // live/skipped counts, and whether a sync eviction
        // fired in the last 30 s — so the health line and
        // the termination block can report why the freeing
        // stops.
        // Build 71: also merge the extra counters — the
        // sequence number, sweep liveness, caught-exception
        // counter + last message, and the WeakRef registry.
        try {
          if (typeof window.__iosrpgmPixiStores === 'function') {
            var ps = JSON.parse(window.__iosrpgmPixiStores());
            if (ps) {
              if (typeof ps.managed === 'number') out.managed = ps.managed;
              if (typeof ps.texPx === 'number') out.texPx = ps.texPx;
              if (typeof ps.gcCount === 'number') out.gcCount = ps.gcCount;
              if (typeof ps.gcMaxIdle === 'number') out.gcMaxIdle = ps.gcMaxIdle;
              if (typeof ps.texDestroyed === 'number') out.texDestroyed = ps.texDestroyed;
              if (typeof ps.renderer === 'string') out.renderer = ps.renderer;
              if (typeof ps.texGC === 'string') out.texGC = ps.texGC;
              if (typeof ps.texMgr === 'string') out.texMgr = ps.texMgr;
              if (typeof ps.graphics === 'string') out.graphics = ps.graphics;
              if (typeof ps.canvasFreed === 'number') out.canvasFreed = ps.canvasFreed;
              if (typeof ps.imagesFreed === 'number') out.imagesFreed = ps.imagesFreed;
              if (typeof ps.hot === 'number') out.hot = ps.hot;
              if (typeof ps.hotPx === 'number') out.hotPx = ps.hotPx;
              if (typeof ps.evicted === 'number') out.evicted = ps.evicted;
              if (typeof ps.walkOk === 'number') out.walkOk = ps.walkOk;
              if (typeof ps.walkNull === 'number') out.walkNull = ps.walkNull;
              if (typeof ps.walkThrow === 'number') out.walkThrow = ps.walkThrow;
              if (typeof ps.walkLastFail === 'string') out.walkLastFail = ps.walkLastFail;
              if (typeof ps.live === 'number') out.live = ps.live;
              if (typeof ps.skipped === 'number') out.skipped = ps.skipped;
              if (typeof ps.syncRecent === 'string') out.syncRecent = ps.syncRecent;
              // Build 71: the extra counters — a unique
              // sequence number per read, the sweep liveness
              // (tick / age / duration / busy), the
              // caught-exception counter + last message, and
              // the WeakRef registry (count + nominal px still
              // holding data, and whether WeakRef is
              // supported).
              if (typeof ps.healthSeq === 'number') out.healthSeq = ps.healthSeq;
              if (typeof ps.sweepTick === 'number') out.sweepTick = ps.sweepTick;
              if (typeof ps.sweepAgeMs === 'number') out.sweepAgeMs = ps.sweepAgeMs;
              if (typeof ps.sweepDurMs === 'number') out.sweepDurMs = ps.sweepDurMs;
              if (typeof ps.sweepBusy === 'number') out.sweepBusy = ps.sweepBusy;
              if (typeof ps.evictCaught === 'number') out.evictCaught = ps.evictCaught;
              if (typeof ps.evictCaughtLast === 'string') out.evictCaughtLast = ps.evictCaughtLast;
              if (typeof ps.regCount === 'number') out.regCount = ps.regCount;
              if (typeof ps.regPx === 'number') out.regPx = ps.regPx;
              if (typeof ps.regSupported === 'string') out.regSupported = ps.regSupported;
              // Build 106: forward the build-103 guard/pin/blt
              // counters (produced by __iosrpgmPixiStores since
              // build 103 but never copied here, so they never
              // reached any log) plus the pinned-skip and
              // clear-loop totals.
              if (typeof ps.guardSkipped === 'number') out.guardSkipped = ps.guardSkipped;
              if (typeof ps.guardReloaded === 'number') out.guardReloaded = ps.guardReloaded;
              if (typeof ps.guardInstalled === 'string') out.guardInstalled = ps.guardInstalled;
              if (typeof ps.bltInstalled === 'string') out.bltInstalled = ps.bltInstalled;
              if (typeof ps.bltCalls === 'number') out.bltCalls = ps.bltCalls;
              if (typeof ps.pinned === 'number') out.pinned = ps.pinned;
              if (typeof ps.pinnedSkipped === 'number') out.pinnedSkipped = ps.pinnedSkipped;
              if (typeof ps.clearLoopTrips === 'number') out.clearLoopTrips = ps.clearLoopTrips;
              // Build 107: hot-clog proof, lookahead
              // gating/accounting, last guard-skipped frame.
              if (typeof ps.hotSeq === 'number') out.hotSeq = ps.hotSeq;
              if (typeof ps.laTriggers === 'number') out.laTriggers = ps.laTriggers;
              if (typeof ps.laLoaded === 'number') out.laLoaded = ps.laLoaded;
              if (typeof ps.laSplitFail === 'number') out.laSplitFail = ps.laSplitFail;
              if (typeof ps.guardSkipFrame === 'number') out.guardSkipFrame = ps.guardSkipFrame;
              // Build 111 F: purge-state counters.
              if (typeof ps.purgeClears === 'number') out.purgeClears = ps.purgeClears;
              if (typeof ps.purgeDecodes === 'number') out.purgeDecodes = ps.purgeDecodes;
              if (typeof ps.purgeRepairs === 'number') out.purgeRepairs = ps.purgeRepairs;
              if (typeof ps.purgeReadyOverrides === 'number') out.purgeReadyOverrides = ps.purgeReadyOverrides;
              if (typeof ps.ringSize === 'number') out.ringSize = ps.ringSize;
              if (typeof ps.ringClears === 'number') out.ringClears = ps.ringClears;
              // Build 137 (diagnostics kept in build 138):
              // cap split (seqPx / exemptPx).
              if (typeof ps.seqPx === 'number') out.seqPx = ps.seqPx;
              if (typeof ps.exemptPx === 'number') out.exemptPx = ps.exemptPx;
              // Build 126: tileset exemption / 'none' reload-
              // marker / evict-log counts.
              if (typeof ps.tilesetExempt === 'number') out.tilesetExempt = ps.tilesetExempt;
              if (typeof ps.noneMarked === 'number') out.noneMarked = ps.noneMarked;
              if (typeof ps.evictLogged === 'number') out.evictLogged = ps.evictLogged;
              // Build 128 fix 1: engine-cache keys deleted on
              // registry clears.
              if (typeof ps.cacheKeyDeleted === 'number') out.cacheKeyDeleted = ps.cacheKeyDeleted;
              // Build 129: menu-scene exemption count.
              if (typeof ps.menuExempt === 'number') out.menuExempt = ps.menuExempt;
              // Build 130 fix 2: tilemap repairs.
              if (typeof ps.tilemapRepairs === 'number') out.tilemapRepairs = ps.tilemapRepairs;
              // Build 133: JS-side decoded-memory estimate +
              // live Image count + bitmaps created since the
              // last read + sweeps the 40-clear cap stopped.
              if (typeof ps.liveDecodedMB === 'number') out.liveDecodedMB = ps.liveDecodedMB;
              // Build 134: the split — canvasMB (real),
              // imageNominalMB (ceiling), recentlyDrawnMB
              // (working set drawn in the last ~10 s).
              if (typeof ps.canvasMB === 'number') out.canvasMB = ps.canvasMB;
              // Build 143: canvas count behind canvasMB.
              if (typeof ps.canvasCount === 'number') out.canvasCount = ps.canvasCount;
              if (typeof ps.imageNominalMB === 'number') out.imageNominalMB = ps.imageNominalMB;
              if (typeof ps.recentlyDrawnMB === 'number') out.recentlyDrawnMB = ps.recentlyDrawnMB;
              if (typeof ps.imageElementsAlive === 'number') out.imageElementsAlive = ps.imageElementsAlive;
              if (typeof ps.bitmapsCreated === 'number') out.bitmapsCreated = ps.bitmapsCreated;
              if (typeof ps.sweepCapHits === 'number') out.sweepCapHits = ps.sweepCapHits;
              // Build 139: guard skip reasons, canvas
              // recoveries, silent-empty count, COAS window
              // (J) + no-reserve (K) counters.
              if (typeof ps.guardSkipWhy === 'string') out.guardSkipWhy = ps.guardSkipWhy;
              // Build 143: per-reason guard skip counters.
              if (typeof ps.guardSkipNoOwner === 'number') out.guardSkipNoOwner = ps.guardSkipNoOwner;
              // Build 144: the 0x0 subset of noOwner.
              if (typeof ps.guardSkipNoOwner0x0 === 'number') out.guardSkipNoOwner0x0 = ps.guardSkipNoOwner0x0;
              // Build 145: bust protection canary + reload counts.
              if (typeof ps.bustClearedRecent === 'number') out.bustClearedRecent = ps.bustClearedRecent;
              if (typeof ps.bustReloaded === 'number') out.bustReloaded = ps.bustReloaded;
              if (typeof ps.guardSkipNoUrl === 'number') out.guardSkipNoUrl = ps.guardSkipNoUrl;
              if (typeof ps.guardCanvasReloaded === 'number') out.guardCanvasReloaded = ps.guardCanvasReloaded;
              if (typeof ps.guardCanvasSkipped === 'number') out.guardCanvasSkipped = ps.guardCanvasSkipped;
              if (typeof ps.silentEmpty === 'number') out.silentEmpty = ps.silentEmpty;
              // Build 143: silentEmptyTitles was never forwarded
              // either (same omission as probeBlackLoad) — the
              // Swift field always parsed nil.
              if (typeof ps.silentEmptyTitles === 'number') out.silentEmptyTitles = ps.silentEmptyTitles;
              // Build 144: per-kind silent-empty tally.
              if (typeof ps.silentEmptyByKind === 'string') out.silentEmptyByKind = ps.silentEmptyByKind;
              if (typeof ps.coasPatched === 'number') out.coasPatched = ps.coasPatched;
              if (typeof ps.coasSprites === 'number') out.coasSprites = ps.coasSprites;
              if (typeof ps.coasLoaded === 'number') out.coasLoaded = ps.coasLoaded;
              if (typeof ps.coasPlaceholders === 'number') out.coasPlaceholders = ps.coasPlaceholders;
              if (typeof ps.coasResolved === 'number') out.coasResolved = ps.coasResolved;
              if (typeof ps.coasReserveSkipped === 'number') out.coasReserveSkipped = ps.coasReserveSkipped;
              if (typeof ps.coasReserveIntent === 'number') out.coasReserveIntent = ps.coasReserveIntent;
              // Build 135: registry breakdown (who holds the
              // px, by folder and eligibility class), why the
              // last registry sweep stopped, and retained
              // encoded size + timing coverage. Build 136:
              // the hard-ceiling state was reverted with the
              // ceiling itself.
              if (typeof ps.regBreakdown === 'string') out.regBreakdown = ps.regBreakdown;
              if (typeof ps.sweepStop === 'string') out.sweepStop = ps.sweepStop;
              if (typeof ps.aliveEncodedMB === 'number') out.aliveEncodedMB = ps.aliveEncodedMB;
              if (typeof ps.encCovered === 'string') out.encCovered = ps.encCovered;
              // Build 109: bisect + instrumentation (Claude
              // design) — atomic snapshot timestamp + cache
              // numbers read inside the same PixiStores call,
              // switch state, per-path clear counters, pool
              // push/pop, tag mismatch, draw sources, pixel
              // probe, presented ring, exact re-fetch counts.
              if (typeof ps.snapAt === 'number') out.snapAt = ps.snapAt;
              if (typeof ps.cacheItems === 'number') out.imageCache = ps.cacheItems;
              if (typeof ps.cachePx === 'number') out.cachePixels = ps.cachePx;
              if (typeof ps.cacheReserved === 'number') out.cacheReserved = ps.cacheReserved;
              if (typeof ps.bisect === 'string') out.bisect = ps.bisect;
              if (typeof ps.clearRegistry === 'number') out.clearRegistry = ps.clearRegistry;
              if (typeof ps.clearCache === 'number') out.clearCache = ps.clearCache;
              if (typeof ps.clearTruncate === 'number') out.clearTruncate = ps.clearTruncate;
              if (typeof ps.clearEngine === 'number') out.clearEngine = ps.clearEngine;
              if (typeof ps.clearImgCalls === 'number') out.clearImgCalls = ps.clearImgCalls;
              if (typeof ps.poolPush === 'number') out.poolPush = ps.poolPush;
              if (typeof ps.poolPop === 'number') out.poolPop = ps.poolPop;
              if (typeof ps.poolLen === 'number') out.poolLen = ps.poolLen;
              if (typeof ps.tagMismatch === 'number') out.tagMismatch = ps.tagMismatch;
              if (typeof ps.tagOwnerDead === 'number') out.tagOwnerDead = ps.tagOwnerDead;
              if (typeof ps.drawImgCalls === 'number') out.drawImgCalls = ps.drawImgCalls;
              if (typeof ps.drawImgSeq === 'number') out.drawImgSeq = ps.drawImgSeq;
              if (typeof ps.bltSeq === 'number') out.bltSeq = ps.bltSeq;
              if (typeof ps.probeBlack === 'number') out.probeBlack = ps.probeBlack;
              // Build 143: probeBlackLoad was never forwarded —
              // the heap line always printed loadBlack 0 even
              // though the JS counter was correct (update-148).
              if (typeof ps.probeBlackLoad === 'number') out.probeBlackLoad = ps.probeBlackLoad;
              if (typeof ps.probeBlackLast === 'string') out.probeBlackLast = ps.probeBlackLast;
              if (typeof ps.probeLit === 'number') out.probeLit = ps.probeLit;
              if (typeof ps.probeErr === 'number') out.probeErr = ps.probeErr;
              if (typeof ps.probeState === 'string') out.probeState = ps.probeState;
              if (typeof ps.presRing === 'string') out.presRing = ps.presRing;
              if (typeof ps.refetchUrls === 'number') out.refetchUrls = ps.refetchUrls;
              if (typeof ps.refetchMax === 'number') out.refetchMax = ps.refetchMax;
            }
          }
        } catch (e) {}
        // Build 145: launch-allocation candidates on the JS
        // side — localStorage (the save-sync preload + saves
        // live here) and the live document image count — plus
        // the ImageManager.isReady swallow/retry counters
        // (GameCrashDiagnostics), so the heap line carries
        // them next to footMB. Read-only; keys are omitted
        // when the source is unavailable. localStorage lengths
        // are UTF-16 units — ~bytes for the Base64 save
        // payloads that dominate it.
        try {
          if (typeof window.localStorage !== 'undefined' && window.localStorage) {
            var lsN = 0, lsB = 0;
            try {
              lsN = window.localStorage.length || 0;
              for (var li = 0; li < window.localStorage.length; li++) {
                var lk = window.localStorage.key(li);
                if (lk == null) continue;
                var lv = window.localStorage.getItem(lk);
                if (lv) lsB += String(lv).length;
              }
            } catch (e) {}
            out.lsKeys = lsN;
            out.lsBytes = lsB;
          }
          if (typeof document !== 'undefined' && document.images) out.docImages = document.images.length;
          if (typeof window.__iosrpgmIsReadySwallowed === 'number') out.isReadySwallowed = window.__iosrpgmIsReadySwallowed;
          if (typeof window.__iosrpgmIsReadyRetried === 'number') out.isReadyRetried = window.__iosrpgmIsReadyRetried;
          if (typeof window.__iosrpgmIsReadyRetryFailed === 'number') out.isReadyRetryFailed = window.__iosrpgmIsReadyRetryFailed;
        } catch (e) {}
        // Build 146: interpreter state for the heap line and
        // the Swift-side stuck detector (pollHeap compares
        // event/index across 10 s polls). Read-only; keys are
        // omitted when the engine objects are not up yet.
        // var100 is the story variable the restroom trip
        // turns on; _waitCount > 0 is a timed wait (normal),
        // waitMode 'route' is a move-route wait (the 411
        // stuck). next is the current event command's code
        // (+ a truncated parameter summary for the dump).
        try {
          if (typeof $gameVariables !== 'undefined' && $gameVariables) {
            try { out.var100 = $gameVariables.value(100); } catch (e) {}
            // Build 152: var211 is the onsen time-period variable
            // — the 1277 dinner's double advance turns on it, so
            // the heap line carries it next to var100.
            try { out.var211 = $gameVariables.value(211); } catch (e) {}
          }
          if (typeof $gameMap !== 'undefined' && $gameMap) {
            try { out.mapId = $gameMap._mapId; } catch (e) {}
            try {
              var ip146 = $gameMap._interpreter;
              if (ip146) {
                out.intEv = ip146._eventId;
                out.intIdx = ip146._index;
                out.intWait = ip146._waitMode || '';
                out.intWaitCount = ip146._waitCount || 0;
                // Build 152: the running event's active page
                // index (Game_Event._pageIndex, -2 unset / -1
                // erased / >= 0 the page) — the page is what
                // decides which autorun runs.
                try {
                  var evs152 = $gameMap.events();
                  var ev152 = evs152 && evs152[ip146._eventId];
                  if (ev152 && typeof ev152._pageIndex === 'number') out.intPage = ev152._pageIndex;
                } catch (e) {}
                try {
                  var nx146 = ip146._list && ip146._list[ip146._index];
                  if (nx146) {
                    out.intNext = nx146.code;
                    try {
                      var ps146 = JSON.stringify(nx146.parameters || []);
                      if (ps146 && ps146.length > 80) ps146 = ps146.slice(0, 80) + '…';
                      out.intNextSummary = ps146 || '';
                    } catch (e) {}
                  }
                } catch (e) {}
                var ch146 = ip146._childInterpreter;
                if (ch146) {
                  out.intChildEv = ch146._eventId;
                  out.intChildIdx = ch146._index;
                  out.intChildWait = ch146._waitMode || '';
                }
              }
            } catch (e) {}
            // Build 152: the pending autorun pages on this map —
            // "evId:pageIndex" for events whose proper page is an
            // autorun page (trigger 3), capped at 8. The page is
            // decided by the highest-numbered page whose conditions
            // are met, so this is the line that shows Map388 EV001
            // going p2 -> p3 when var100 reaches 1279.
            try {
              var ap152 = [];
              var evsA = $gameMap.events();
              var dmA = (typeof $dataMap !== 'undefined' && $dataMap) ? $dataMap : null;
              if (evsA && dmA && dmA.events) {
                for (var ai152 = 0; ai152 < evsA.length && ap152.length < 8; ai152++) {
                  var evA = evsA[ai152];
                  if (!evA || typeof evA._pageIndex !== 'number' || evA._pageIndex < 0) continue;
                  var dEv = dmA.events[ai152];
                  if (!dEv || !dEv.pages) continue;
                  var pgA = dEv.pages[evA._pageIndex];
                  if (pgA && pgA.trigger === 3) ap152.push(ai152 + ':' + evA._pageIndex);
                }
              }
              if (ap152.length) out.autoPages = ap152.join(',');
            } catch (e) {}
            try { out.msgBusy = ($gameMessage && $gameMessage.isBusy && $gameMessage.isBusy()) ? 1 : 0; } catch (e) {}
            try { out.evRunning = ($gameMap.isEventRunning && $gameMap.isEventRunning()) ? 1 : 0; } catch (e) {}
          }
          if (typeof $gamePlayer !== 'undefined' && $gamePlayer) {
            try { out.canMove = ($gamePlayer.canMove && $gamePlayer.canMove()) ? 1 : 0; } catch (e) {}
          }
          try {
            if (typeof ImageManager !== 'undefined' && ImageManager && typeof ImageManager.isReady === 'function') {
              out.imgReady = ImageManager.isReady() ? 1 : 0;
            }
          } catch (e) {}
          // AudioManager pending buffers (same shape as the
          // boot diagnostics): bgm/bgs/me state + SE count.
          try {
            if (typeof AudioManager !== 'undefined' && AudioManager) {
              var pend146 = [];
              [['bgm', AudioManager._bgmBuffer], ['bgs', AudioManager._bgsBuffer], ['me', AudioManager._meBuffer]].forEach(function (pair) {
                var b146 = pair[1];
                if (b146) {
                  try {
                    var st146 = (b146.isReady && b146.isReady()) ? 'ok' : (b146.isError && b146.isError() ? 'error' : 'pending');
                    pend146.push(pair[0] + ':' + st146);
                  } catch (e) { pend146.push(pair[0] + ':?'); }
                }
              });
              try { var ses146 = AudioManager._seBuffers; if (ses146 && ses146.length) pend146.push('se:' + ses146.length); } catch (e) {}
              if (pend146.length) out.audioPend = pend146.join(',');
            }
          } catch (e) {}
          // Build 146: the Health-missing names the CURRENT
          // map references — its BGM/BGS/parallax/battlebacks
          // plus the picture/audio names in its events'
          // commands (231 Show Picture, 241/245/249/250
          // Play BGM/BGS/ME/SE), intersected with the
          // injected missing sets, capped at 8. Empty when
          // nothing is known missing or the map is clean.
          // Runs once per 10 s heap poll; the scan is bounded
          // by the map's own event/command counts.
          try {
            var mm146 = [];
            var am146 = {}, pm146 = {};
            try { var a146 = window.__iosrpgmMissingAudio || []; for (var ai = 0; ai < a146.length; ai++) am146[String(a146[ai])] = true; } catch (e) {}
            try { var p146 = window.__iosrpgmMissingPictures || []; for (var pi146 = 0; pi146 < p146.length; pi146++) pm146[String(p146[pi146])] = true; } catch (e) {}
            var dm146 = (typeof $dataMap !== 'undefined' && $dataMap) ? $dataMap : null;
            if (dm146) {
              var addMm146 = function (path) {
                if ((am146[path] || pm146[path]) && mm146.indexOf(path) === -1 && mm146.length < 8) mm146.push(path);
              };
              try { if (dm146.bgm && dm146.bgm.name) addMm146('audio/bgm/' + dm146.bgm.name); } catch (e) {}
              try { if (dm146.bgs && dm146.bgs.name) addMm146('audio/bgs/' + dm146.bgs.name); } catch (e) {}
              try { if (dm146.parallaxName) addMm146('img/parallax/' + dm146.parallaxName); } catch (e) {}
              try { if (dm146.battleback1Name) addMm146('img/battlebacks1/' + dm146.battleback1Name); } catch (e) {}
              try { if (dm146.battleback2Name) addMm146('img/battlebacks2/' + dm146.battleback2Name); } catch (e) {}
              if (dm146.events) {
                for (var ei146 = 0; ei146 < dm146.events.length; ei146++) {
                  var ev146 = dm146.events[ei146];
                  if (!ev146 || !ev146.pages) continue;
                  for (var pg146 = 0; pg146 < ev146.pages.length; pg146++) {
                    var list146 = ev146.pages[pg146] && ev146.pages[pg146].list;
                    if (!list146) continue;
                    for (var ci146 = 0; ci146 < list146.length; ci146++) {
                      var c146 = list146[ci146];
                      if (!c146) continue;
                      try {
                        if (c146.code === 231 && c146.parameters && c146.parameters[1]) addMm146('img/pictures/' + c146.parameters[1]);
                        else if (c146.code === 241 && c146.parameters && c146.parameters[0] && c146.parameters[0].name) addMm146('audio/bgm/' + c146.parameters[0].name);
                        else if (c146.code === 245 && c146.parameters && c146.parameters[0] && c146.parameters[0].name) addMm146('audio/bgs/' + c146.parameters[0].name);
                        else if (c146.code === 249 && c146.parameters && c146.parameters[0] && c146.parameters[0].name) addMm146('audio/me/' + c146.parameters[0].name);
                        else if (c146.code === 250 && c146.parameters && c146.parameters[0] && c146.parameters[0].name) addMm146('audio/se/' + c146.parameters[0].name);
                      } catch (e) {}
                    }
                  }
                }
              }
            }
            if (mm146.length) out.mapMissing = mm146.join('|');
          } catch (e) {}
        } catch (e) {}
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
        let cachePixels: Int?
        let cacheReserved: Int?
        // Build 63: the real live stores (Pixi managed-texture
        // count + total texture pixels + GC count/maxIdle +
        // textures destroyed by the sweeper). Nil when the
        // sweeper/renderer is not up yet.
        let managedTextures: Int?
        let texturePixels: Int?
        let gcCount: Int?
        let gcMaxIdle: Int?
        let texturesDestroyed: Int?
        // Build 64: renderer reachability (nil when the
        // sweeper is not installed yet) + total canvases freed
        // on the no-BaseTexture path.
        let rendererType: String?
        let textureGCPresent: String?
        let textureManagerPresent: String?
        let graphicsPresent: String?
        let canvasesFreed: Int?
        // Build 65: total Images freed on the Canvas eviction
        // path (live-set-guarded Image clear).
        let imagesFreed: Int?
        // Build 66: hot-set size and total nominal px (nil
        // when the sweeper is not installed yet).
        let hotCount: Int?
        let hotPixels: Int?
        // Build 68: freeing health (nil when the sweeper is
        // not installed yet) — cumulative evictions,
        // live-sprite walk outcome counts + last failure
        // reason, latest eviction's live/skipped counts, and
        // whether a sync eviction fired in the last 30 s.
        let evictionsTotal: Int?
        let walkOk: Int?
        let walkNull: Int?
        let walkThrow: Int?
        let walkLastFail: String?
        let liveCount: Int?
        let skippedCount: Int?
        let syncRecent: String?
        // Build 71: the extra counters (nil when the
        // sweeper is not installed yet, or when the page
        // predates build 71) — a unique sequence number per
        // read, the sweep liveness (tick, ms since the last
        // sweep started, last sweep duration, whether a
        // sweep is in progress), the caught-exception
        // counter + last message, and the WeakRef registry
        // (Bitmaps still alive, their total nominal px
        // still holding data, and whether WeakRef is
        // supported).
        let healthSeq: Int?
        let sweepTick: Int?
        let sweepAgeMs: Int?
        let sweepDurMs: Int?
        let sweepBusy: Int?
        let evictCaught: Int?
        let evictCaughtLast: String?
        let registryCount: Int?
        let registryPx: Int?
        let registrySupported: String?
        // Build 103: drawImage guard stats + blt-hook counter +
        // pinned-set size (nil when the sweeper is not installed
        // yet, or the page predates build 103).
        let guardSkipped: Int?
        let guardReloaded: Int?
        let guardInstalled: String?
        let bltInstalled: String?
        let bltCalls: Int?
        let pinnedCount: Int?
        // Build 106: eviction victims skipped as pinned, and
        // clear-loop cap trips (nil when the sweeper is not
        // installed yet, or the page predates build 106).
        let pinnedSkipped: Int?
        let clearLoopTrips: Int?
        // Build 107: hot action-sequence keys (must read 0),
        // lookahead executions / actual loads / split
        // failures, last guard-skipped frame number (-1 none).
        let hotSeq: Int?
        let laTriggers: Int?
        let laLoaded: Int?
        let laSplitFail: Int?
        let guardSkipFrame: Int?
        // Build 111 F: purge-state counters.
        let purgeClears: Int?
        let purgeDecodes: Int?
        let purgeRepairs: Int?
        let purgeReadyOverrides: Int?
        let ringSize: Int?
        let ringClears: Int?
        // Build 126: tileset exemption / 'none' reload-marker /
        // evict-log counts.
        let tilesetExempt: Int?
        let noneMarked: Int?
        let evictLogged: Int?
        // Build 128 fix 1: engine-cache keys deleted on
        // registry clears.
        let cacheKeyDeleted: Int?
        // Build 129: menu-scene exemption count.
        let menuExempt: Int?
        // Build 130 fix 2: tilemap repairs (ready-but-empty
        // tileset bitmaps replaced with fresh loadTileset).
        let tilemapRepairs: Int?
        // Build 109: bisect state + instrumentation (nil when
        // the sweeper is not installed yet, or the page predates
        // build 109). snapAt is the JS snapshot timestamp (ms),
        // so every counter in the line is one atomic read.
        let snapAt: Int?
        let bisectState: String?
        let clearRegistry: Int?
        let clearCache: Int?
        let clearTruncate: Int?
        let clearEngine: Int?
        let clearImgCalls: Int?
        let poolPush: Int?
        let poolPop: Int?
        let poolLen: Int?
        let tagMismatch: Int?
        let tagOwnerDead: Int?
        let drawImgCalls: Int?
        let drawImgSeq: Int?
        let bltSeq: Int?
        let probeBlack: Int?
        let probeBlackLoad: Int?
        // Build 143: last 20 black samples (scene/age/t) so the
        // headline black counter can be audited.
        let probeBlackLast: String?
        let probeLit: Int?
        let probeErr: Int?
        let probeState: String?
        let presRing: String?
        let refetchUrls: Int?
        let refetchMax: Int?
        // Build 133: JS-side decoded-memory estimate (MB,
        // already in MB from the JS — NOT divided by 1M on
        // parse), live Image objects with src set, bitmaps
        // first registered since the last read, and sweeps
        // the 40-clear cap stopped. Nil when the sweeper is
        // not installed yet, or the page predates build 133.
        let liveDecodedMB: Double?
        // Build 134: the split of liveDecodedMB — canvasMB
        // is the real non-purgeable canvas backing stores,
        // imageNominalMB the loaded-Image ceiling,
        // recentlyDrawnMB the working set drawn in the last
        // ~10 s. Nil when the page predates build 134.
        let canvasMB: Double?
        // Build 143: number of canvases behind canvasMB.
        let canvasCount: Int?
        let imageNominalMB: Double?
        let recentlyDrawnMB: Double?
        let imageElementsAlive: Int?
        let bitmapsCreated: Int?
        let sweepCapHits: Int?
        // Build 135: registry breakdown by folder/class,
        // why the last registry sweep stopped, and retained
        // encoded size + timing coverage. Nil when the page
        // predates build 135. Build 136: the hard-ceiling
        // fields were reverted with the ceiling itself.
        let regBreakdown: String?
        let sweepStop: String?
        let aliveEncodedMB: Double?
        let encCovered: String?
        /// Build 137 (diagnostics kept in build 138):
        /// registry-cap split (last sweep's sequence px /
        /// exempt px). Nil when the page predates build 137.
        let seqPx: Int?
        let exemptPx: Int?
        /// Build 139: guard skip reasons (why a skipped
        /// draw did not reload), canvas-source recoveries,
        /// silent-empty clears, COAS window (J) and
        /// no-reserve (K) counters. Nil when the page
        /// predates build 139.
        let guardSkipWhy: String?
        // Build 143: per-reason guard skip counters.
        let guardSkipNoOwner: Int?
        // Build 144: the 0x0 subset of noOwner (a zero-size
        // source carries no pixels — the guard prevented an
        // exception, it lost no art).
        let guardSkipNoOwner0x0: Int?
        let guardSkipNoUrl: Int?
        let guardCanvasReloaded: Int?
        let guardCanvasSkipped: Int?
        let silentEmpty: Int?
        let silentEmptyTitles: Int?
        // Build 144: per-kind silent-empty tally ("kind:n,...").
        let silentEmptyByKind: String?
        let coasPatched: Int?
        let coasSprites: Int?
        let coasLoaded: Int?
        let coasPlaceholders: Int?
        let coasResolved: Int?
        let coasReserveSkipped: Int?
        let coasReserveIntent: Int?
        /// Build 145: launch-allocation candidates (nil when
        /// the page predates build 145) + the isReady
        /// swallow/retry counters (nil until the first
        /// swallow). lsBytes is the localStorage total in
        /// UTF-16 units (~bytes, see heapScript).
        let lsKeys: Int?
        let lsBytes: Int?
        let docImages: Int?
        let isReadySwallowed: Int?
        let isReadyRetried: Int?
        let isReadyRetryFailed: Int?
        /// Build 145: bust protection canary (a picture
        /// bitmap cleared while still recent — should read
        /// 0 if protection holds) + bust reloads.
        let bustClearedRecent: Int?
        let bustReloaded: Int?
        /// Build 146: interpreter state (nil when the engine
        /// objects are not up yet, or the page predates build
        /// 146). var100 is the story variable; intEv/intIdx
        /// the map interpreter's event/index; intWait the
        /// wait mode ('' = running, 'route' = move-route
        /// wait, 'message' = message wait, 'wait' = timed
        /// wait); intNext the current command's code (+ a
        /// truncated parameter summary); the child fields
        /// the child interpreter when one is running.
        let var100: Int?
        /// Build 152: the onsen time-period variable — the 1277
        /// dinner's double advance turns on it (var211 3→4 calls
        /// CE89 a second time), so the heap line carries it next
        /// to var100.
        let var211: Int?
        let mapId: Int?
        let intEventId: Int?
        let intIndex: Int?
        /// Build 152: the running event's active page index
        /// (Game_Event._pageIndex; -2 unset, -1 erased, >= 0 the
        /// page). The page decides which autorun runs.
        let intPage: Int?
        let intWaitMode: String?
        let intWaitCount: Int?
        let intNextCode: Int?
        let intNextSummary: String?
        let intChildEventId: Int?
        let intChildIndex: Int?
        let intChildWaitMode: String?
        let msgBusy: Bool?
        let eventRunning: Bool?
        let canMove: Bool?
        let imgReady: Bool?
        let audioPend: String?
        /// Build 146: the Health-missing names the current
        /// map references (its BGM/BGS/parallax/battlebacks
        /// plus picture/audio names in its events' commands),
        /// '|'-joined, capped at 8. Nil/empty when the map is
        /// clean or nothing is known missing.
        let mapMissing: String?
        /// Build 152: the pending autorun pages on this map
        /// ("evId:pageIndex", capped at 8) — nil when no
        /// autorun page is pending.
        let autoPages: String?
        /// Build 109: app-process memory at poll time, set by
        /// the caller (os_proc_available_memory + mach
        /// footprint) so the heap line carries measured
        /// headroom next to the nominal-px counters.
        var availMB: Double? = nil
        var footMB: Double? = nil
        let at: Date
        var hasPerfMemory: Bool { usedMB != nil }

        /// Build 146: interpreter state for the stuck detector.
        /// `interpStuckKey` identifies one parked interpreter
        /// position (map:event:index). `isStuckCandidate` is
        /// true when an event is running, the game is not in a
        /// message/choice, and the interpreter is not in a
        /// timed wait — i.e. the index should be advancing, so
        /// the same key at two polls 10 s apart means it is
        /// parked.
        var interpStuckKey: String? {
            guard let mapId, let ev = intEventId, let idx = intIndex else { return nil }
            return "\(mapId):\(ev):\(idx)"
        }
        var isStuckCandidate: Bool {
            guard eventRunning == true, msgBusy != true else { return false }
            // A timed wait ('wait' with a remaining count) is
            // normal — the interpreter resumes on its own.
            if intWaitMode == "wait", (intWaitCount ?? 0) > 0 { return false }
            return interpStuckKey != nil
        }

        /// Build 146: one-line stuck dump for the persistent
        /// diagnostics file.
        func stuckDumpLine() -> String {
            var parts: [String] = ["stuck detector:"]
            if let mapId { parts.append("map=\(mapId)") }
            if let v = var100 { parts.append("var100=\(v)") }
            if let v211 = var211 { parts.append("var211=\(v211)") }
            if let ev = intEventId { parts.append("ev=\(ev)") }
            if let idx = intIndex { parts.append("idx=\(idx)") }
            if let pg = intPage { parts.append("page=\(pg)") }
            if let w = intWaitMode { parts.append("wait=\(w)") }
            if let wc = intWaitCount { parts.append("wc=\(wc)") }
            if let cev = intChildEventId, let cidx = intChildIndex {
                parts.append("child=\(cev):\(cidx)/\(intChildWaitMode ?? "?")")
            }
            parts.append("msg=\(msgBusy == true ? 1 : 0)")
            parts.append("run=\(eventRunning == true ? 1 : 0)")
            parts.append("canMove=\(canMove == true ? 1 : 0)")
            if let next = intNextCode {
                parts.append("next=\(next)\(GameMemoryDiagnostics.nextCommandName(next))")
            }
            if let summary = intNextSummary, !summary.isEmpty {
                parts.append("nextParams=\(summary)")
            }
            if let ready = imgReady { parts.append("imgReady=\(ready ? 1 : 0)") }
            if let pend = audioPend, !pend.isEmpty { parts.append("audioPend=\(pend)") }
            if let mm = mapMissing, !mm.isEmpty { parts.append("mapMissing=\(mm)") }
            return parts.joined(separator: " ")
        }
    }

    /// Build 146: short names for the event commands the stuck
    /// detector is most likely to land on.
    private static func nextCommandName(_ code: Int) -> String {
        switch code {
        case 101: return "(Show Text)"
        case 102: return "(Show Choices)"
        case 201: return "(Transfer Player)"
        case 205: return "(Set Move Route)"
        case 230: return "(Wait)"
        case 231: return "(Show Picture)"
        case 232: return "(Move Picture)"
        case 241: return "(Play BGM)"
        case 245: return "(Play BGS)"
        case 249: return "(Play ME)"
        case 250: return "(Play SE)"
        case 355: return "(Script)"
        case 356: return "(Plugin Command)"
        default: return ""
        }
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
        /// Build 133: a value the JS already reports in MB
        /// (liveDecodedMB) — unlike mb() above, no division.
        func dbl(_ key: String) -> Double? {
            (json[key] as? NSNumber)?.doubleValue
        }
        func str(_ key: String) -> String? {
            json[key] as? String
        }
        return Reading(
            usedMB: mb("used"), totalMB: mb("total"), limitMB: mb("limit"),
            images: count("images"), imageCache: count("imageCache"),
            cachePixels: count("cachePixels"), cacheReserved: count("cacheReserved"),
            managedTextures: count("managed"), texturePixels: count("texPx"),
            gcCount: count("gcCount"), gcMaxIdle: count("gcMaxIdle"),
            texturesDestroyed: count("texDestroyed"),
            rendererType: str("renderer"), textureGCPresent: str("texGC"),
            textureManagerPresent: str("texMgr"), graphicsPresent: str("graphics"),
            canvasesFreed: count("canvasFreed"),
            imagesFreed: count("imagesFreed"),
            hotCount: count("hot"),
            hotPixels: count("hotPx"),
            evictionsTotal: count("evicted"),
            walkOk: count("walkOk"), walkNull: count("walkNull"), walkThrow: count("walkThrow"),
            walkLastFail: str("walkLastFail"),
            liveCount: count("live"), skippedCount: count("skipped"),
            syncRecent: str("syncRecent"),
            healthSeq: count("healthSeq"),
            sweepTick: count("sweepTick"), sweepAgeMs: count("sweepAgeMs"),
            sweepDurMs: count("sweepDurMs"), sweepBusy: count("sweepBusy"),
            evictCaught: count("evictCaught"), evictCaughtLast: str("evictCaughtLast"),
            registryCount: count("regCount"), registryPx: count("regPx"),
            registrySupported: str("regSupported"),
            guardSkipped: count("guardSkipped"), guardReloaded: count("guardReloaded"),
            guardInstalled: str("guardInstalled"),
            bltInstalled: str("bltInstalled"), bltCalls: count("bltCalls"),
            pinnedCount: count("pinned"),
            pinnedSkipped: count("pinnedSkipped"),
            clearLoopTrips: count("clearLoopTrips"),
            hotSeq: count("hotSeq"),
            laTriggers: count("laTriggers"), laLoaded: count("laLoaded"),
            laSplitFail: count("laSplitFail"),
            guardSkipFrame: count("guardSkipFrame"),
            purgeClears: count("purgeClears"),
            purgeDecodes: count("purgeDecodes"),
            purgeRepairs: count("purgeRepairs"),
            purgeReadyOverrides: count("purgeReadyOverrides"),
            ringSize: count("ringSize"),
            ringClears: count("ringClears"),
            tilesetExempt: count("tilesetExempt"),
            noneMarked: count("noneMarked"),
            evictLogged: count("evictLogged"),
            cacheKeyDeleted: count("cacheKeyDeleted"),
            menuExempt: count("menuExempt"),
            tilemapRepairs: count("tilemapRepairs"),
            snapAt: count("snapAt"),
            bisectState: str("bisect"),
            clearRegistry: count("clearRegistry"),
            clearCache: count("clearCache"),
            clearTruncate: count("clearTruncate"),
            clearEngine: count("clearEngine"),
            clearImgCalls: count("clearImgCalls"),
            poolPush: count("poolPush"),
            poolPop: count("poolPop"),
            poolLen: count("poolLen"),
            tagMismatch: count("tagMismatch"),
            tagOwnerDead: count("tagOwnerDead"),
            drawImgCalls: count("drawImgCalls"),
            drawImgSeq: count("drawImgSeq"),
            bltSeq: count("bltSeq"),
            probeBlack: count("probeBlack"),
            probeBlackLoad: count("probeBlackLoad"),
            probeBlackLast: str("probeBlackLast"),
            probeLit: count("probeLit"),
            probeErr: count("probeErr"),
            probeState: str("probeState"),
            presRing: str("presRing"),
            refetchUrls: count("refetchUrls"),
            refetchMax: count("refetchMax"),
            liveDecodedMB: dbl("liveDecodedMB"),
            canvasMB: dbl("canvasMB"),
            canvasCount: count("canvasCount"),
            imageNominalMB: dbl("imageNominalMB"),
            recentlyDrawnMB: dbl("recentlyDrawnMB"),
            imageElementsAlive: count("imageElementsAlive"),
            bitmapsCreated: count("bitmapsCreated"),
            sweepCapHits: count("sweepCapHits"),
            regBreakdown: str("regBreakdown"),
            sweepStop: str("sweepStop"),
            aliveEncodedMB: dbl("aliveEncodedMB"),
            encCovered: str("encCovered"),
            seqPx: count("seqPx"),
            exemptPx: count("exemptPx"),
            guardSkipWhy: str("guardSkipWhy"),
            guardSkipNoOwner: count("guardSkipNoOwner"),
            guardSkipNoOwner0x0: count("guardSkipNoOwner0x0"),
            guardSkipNoUrl: count("guardSkipNoUrl"),
            guardCanvasReloaded: count("guardCanvasReloaded"),
            guardCanvasSkipped: count("guardCanvasSkipped"),
            silentEmpty: count("silentEmpty"),
            silentEmptyTitles: count("silentEmptyTitles"),
            silentEmptyByKind: str("silentEmptyByKind"),
            coasPatched: count("coasPatched"),
            coasSprites: count("coasSprites"),
            coasLoaded: count("coasLoaded"),
            coasPlaceholders: count("coasPlaceholders"),
            coasResolved: count("coasResolved"),
            coasReserveSkipped: count("coasReserveSkipped"),
            coasReserveIntent: count("coasReserveIntent"),
            lsKeys: count("lsKeys"),
            lsBytes: count("lsBytes"),
            docImages: count("docImages"),
            isReadySwallowed: count("isReadySwallowed"),
            isReadyRetried: count("isReadyRetried"),
            isReadyRetryFailed: count("isReadyRetryFailed"),
            bustClearedRecent: count("bustClearedRecent"),
            bustReloaded: count("bustReloaded"),
            var100: count("var100"),
            var211: count("var211"),
            mapId: count("mapId"),
            intEventId: count("intEv"),
            intIndex: count("intIdx"),
            intPage: count("intPage"),
            intWaitMode: str("intWait"),
            intWaitCount: count("intWaitCount"),
            intNextCode: count("intNext"),
            intNextSummary: str("intNextSummary"),
            intChildEventId: count("intChildEv"),
            intChildIndex: count("intChildIdx"),
            intChildWaitMode: str("intChildWait"),
            msgBusy: (json["msgBusy"] as? NSNumber).map { $0.intValue != 0 },
            eventRunning: (json["evRunning"] as? NSNumber).map { $0.intValue != 0 },
            canMove: (json["canMove"] as? NSNumber).map { $0.intValue != 0 },
            imgReady: (json["imgReady"] as? NSNumber).map { $0.intValue != 0 },
            audioPend: str("audioPend"),
            mapMissing: str("mapMissing"),
            autoPages: str("autoPages"),
            at: date
        )
    }

    /// Log-worthy change? The first reading always logs. After
    /// that, a performance.memory reading logs only when the used
    /// heap moved by more than 10 MB or more than 10% since the
    /// last LOGGED reading; a fallback reading logs only when
    /// either image count moved by 10 or more, or the cache
    /// pixel count moved by 1M or more (a full-screen
    /// 1440x1008 frame is 1.45M pixels, so this is roughly one
    /// frame's worth of change).
    static func shouldLog(_ reading: Reading, lastLogged: Reading?) -> Bool {
        guard let last = lastLogged else { return true }
        // Build 64: the renderer diagnostic must not go silent
        // — a renderer-type change is worth a line, and while
        // the renderer is missing (nil = sweeper not up yet,
        // "none" = no renderer) the poll logs at least once a
        // minute, so the log proves the renderer is still
        // missing instead of stopping. The 60 s throttle keeps
        // the once-a-minute line from flooding the errors
        // ring (the heap line also rides it).
        if reading.rendererType != last.rendererType { return true }
        if reading.rendererType == nil || reading.rendererType == "none" {
            if reading.at.timeIntervalSince(last.at) >= 60 { return true }
        }
        // Build 63: the live stores are logged on their own
        // movement, in either branch — managed textures moving
        // by 10+, GC maxIdle changing, textures destroyed moving
        // by 10+, or total texture pixels moving by 10M+ (about
        // 7 full-screen frames) is worth a line even when the
        // heap itself barely moved.
        // Build 64: canvases freed moving by 10+ is the same
        // signal on the no-BaseTexture path.
        // Build 66: hot-set movement is the same signal for
        // the pin — size by 5+, px by 5M+ (about 3-4
        // full-screen frames).
        let managedDelta = abs((reading.managedTextures ?? 0) - (last.managedTextures ?? 0))
        let destroyedDelta = abs((reading.texturesDestroyed ?? 0) - (last.texturesDestroyed ?? 0))
        let texPxDelta = abs((reading.texturePixels ?? 0) - (last.texturePixels ?? 0))
        let canvasFreedDelta = abs((reading.canvasesFreed ?? 0) - (last.canvasesFreed ?? 0))
        let imagesFreedDelta = abs((reading.imagesFreed ?? 0) - (last.imagesFreed ?? 0))
        let hotDelta = abs((reading.hotCount ?? 0) - (last.hotCount ?? 0))
        let hotPxDelta = abs((reading.hotPixels ?? 0) - (last.hotPixels ?? 0))
        let gcIdleChanged = reading.gcMaxIdle != last.gcMaxIdle
        // Build 103: the guard skipping 10+ more draws is the
        // same signal — the guard is active, so the line is
        // worth writing even when the heap barely moved.
        let guardSkippedDelta = abs((reading.guardSkipped ?? 0) - (last.guardSkipped ?? 0))
        // Build 133: the decoded-memory estimate moving by
        // 10+ MB is the same signal — it is the number the
        // jetsam question turns on, so a 10 MB move is worth
        // a line even when the nominal-px counters barely move.
        // Build 134: same for the split — a 10+ MB move in
        // canvasMB (real) or recentlyDrawnMB (working set)
        // is worth a line on its own.
        let decodedDelta = abs((reading.liveDecodedMB ?? 0) - (last.liveDecodedMB ?? 0))
        let canvasDelta = abs((reading.canvasMB ?? 0) - (last.canvasMB ?? 0))
        let drawnDelta = abs((reading.recentlyDrawnMB ?? 0) - (last.recentlyDrawnMB ?? 0))
        // Build 135: a 50M+ px move in regPx or a change
        // in the sweep stop reason is worth a line on its
        // own. (Build 136: the ceiling-run trigger was
        // reverted with the ceiling itself.)
        let regPxDelta = abs((reading.registryPx ?? 0) - (last.registryPx ?? 0))
        let stopChanged = reading.sweepStop != last.sweepStop
        if managedDelta >= 10 || destroyedDelta >= 10 || texPxDelta >= 10_000_000 || canvasFreedDelta >= 10 || imagesFreedDelta >= 10 || hotDelta >= 5 || hotPxDelta >= 5_000_000 || gcIdleChanged || guardSkippedDelta >= 10 || decodedDelta >= 10 || canvasDelta >= 10 || drawnDelta >= 10 || regPxDelta >= 50_000_000 || stopChanged { return true }
        // Build 146: a map entry is worth a line on its own —
        // the heap line now carries the interpreter fragment,
        // so every map entry lands in the log with var100,
        // the interpreter's event/index/wait, and canMove.
        // Build 152: a var211 change is the same signal — the
        // onsen time-period variable, and the 1277 dinner's
        // double advance turns on it.
        if reading.mapId != last.mapId { return true }
        if reading.var211 != last.var211 { return true }
        if reading.hasPerfMemory, let used = reading.usedMB, let lastUsed = last.usedMB {
            let delta = abs(used - lastUsed)
            return delta > heapLogDeltaMB || (lastUsed > 0 && delta / lastUsed > heapLogDeltaFraction)
        }
        if !reading.hasPerfMemory {
            let imageDelta = abs((reading.images ?? 0) - (last.images ?? 0))
            let cacheDelta = abs((reading.imageCache ?? 0) - (last.imageCache ?? 0))
            let pixelDelta = abs((reading.cachePixels ?? 0) - (last.cachePixels ?? 0))
            return imageDelta >= fallbackLogDelta || cacheDelta >= fallbackLogDelta || pixelDelta >= 1_000_000
        }
        return true
    }

    /// The human-readable fragment for a reading, shared by the
    /// poll line, the exit line, and the termination block.
    /// Build 63 appends the live stores (Pixi managed-texture
    /// count + total texture pixels + GC count/maxIdle +
    /// textures destroyed) when present, in BOTH branches.
    /// Build 64 appends the renderer reachability and the
    /// total canvases freed in the same fragment.
    /// Build 65 appends total Images freed on the Canvas
    /// eviction path.
    /// Build 66 appends the hot-set size and px.
    /// Build 68 appends the freeing-health fields (cumulative
    /// evictions, walk outcome counts + last failure reason,
    /// live/skipped, sync eviction in the last 30 s).
    static func describe(_ reading: Reading) -> String {
        let stores = storesFragment(reading)
        let interp = interpFragment(reading)
        if let used = reading.usedMB, let total = reading.totalMB, let limit = reading.limitMB {
            return "used=\(formatMB(used))MB total=\(formatMB(total))MB limit=\(formatMB(limit))MB" + stores + interp
        }
        var parts: [String] = []
        if let images = reading.images { parts.append("document.images=\(images)") }
        if let cache = reading.imageCache { parts.append("imageCache=\(cache)") }
        if let pixels = reading.cachePixels { parts.append("cacheNominalPx=\(pixels)") }
        if let reserved = reading.cacheReserved { parts.append("cacheReserved=\(reserved)") }
        let base = parts.isEmpty ? "no heap data" : parts.joined(separator: " ") + " (performance.memory unavailable)"
        return base + stores + interp
    }

    /// Build 146: the interpreter fragment, appended (leading
    /// space) when the engine is on a map — var100, the map
    /// interpreter's event/index/wait, message/event-running
    /// state, whether the player can move, and the next
    /// command's code. Empty when the engine objects are not
    /// up yet (title/boot), so early lines stay short.
    private static func interpFragment(_ reading: Reading) -> String {
        guard let mapId = reading.mapId else { return "" }
        var parts: [String] = ["interp"]
        parts.append("map=\(mapId)")
        if let v = reading.var100 { parts.append("var100=\(v)") }
        if let v211 = reading.var211 { parts.append("var211=\(v211)") }
        if let ev = reading.intEventId { parts.append("ev=\(ev)") }
        if let idx = reading.intIndex { parts.append("idx=\(idx)") }
        if let pg = reading.intPage { parts.append("page=\(pg)") }
        if let w = reading.intWaitMode { parts.append("wait=\(w)") }
        if let wc = reading.intWaitCount { parts.append("wc=\(wc)") }
        if let cev = reading.intChildEventId, let cidx = reading.intChildIndex {
            parts.append("child=\(cev):\(cidx)/\(reading.intChildWaitMode ?? "?")")
        }
        if let msg = reading.msgBusy { parts.append("msg=\(msg ? 1 : 0)") }
        if let run = reading.eventRunning { parts.append("run=\(run ? 1 : 0)") }
        if let cm = reading.canMove { parts.append("canMove=\(cm ? 1 : 0)") }
        if let next = reading.intNextCode { parts.append("next=\(next)") }
        if let ready = reading.imgReady { parts.append("imgReady=\(ready ? 1 : 0)") }
        if let pend = reading.audioPend, !pend.isEmpty { parts.append("audioPend=\(pend)") }
        if let mm = reading.mapMissing, !mm.isEmpty { parts.append("mapMissing=\(mm)") }
        return " " + parts.joined(separator: " ")
    }

    /// The live-stores fragment, appended (leading space) when
    /// at least one store is present, empty otherwise.
    /// Build 64 appends the renderer reachability
    /// (renderer=webgl|canvas|unknown|none texGC=yes|no
    /// texMgr=yes|no, plus graphics=no only when Graphics
    /// itself is missing) and the total canvases freed.
    /// Build 68 appends the freeing-health fields (cumulative
    /// evictions, live-sprite walk outcome counts + last
    /// failure reason, latest eviction's live/skipped counts,
    /// sync eviction in the last 30 s), so the termination
    /// block's last-heap line carries the summary even if the
    /// health lines are evicted.
    private static func storesFragment(_ reading: Reading) -> String {
        var parts: [String] = []
        if let managed = reading.managedTextures { parts.append("pixiManaged=\(managed)") }
        if let texPx = reading.texturePixels { parts.append("texPx=\(texPx)") }
        if let gcCount = reading.gcCount { parts.append("gcCount=\(gcCount)") }
        if let gcMaxIdle = reading.gcMaxIdle { parts.append("gcMaxIdle=\(gcMaxIdle)") }
        if let destroyed = reading.texturesDestroyed { parts.append("texDestroyed=\(destroyed)") }
        if let freed = reading.canvasesFreed { parts.append("canvasFreed=\(freed)") }
        if let freed = reading.imagesFreed { parts.append("imagesFreed=\(freed)") }
        if let hot = reading.hotCount { parts.append("hot=\(hot)") }
        if let hotPx = reading.hotPixels { parts.append("hotPx=\(hotPx)") }
        if let evicted = reading.evictionsTotal { parts.append("evicted=\(evicted)") }
        if let ok = reading.walkOk { parts.append("walkOk=\(ok)") }
        if let nulls = reading.walkNull { parts.append("walkNull=\(nulls)") }
        if let throwCount = reading.walkThrow { parts.append("walkThrow=\(throwCount)") }
        if let reason = reading.walkLastFail { parts.append("walkLastFail=\(reason)") }
        if let live = reading.liveCount { parts.append("live=\(live)") }
        if let skipped = reading.skippedCount { parts.append("skipped=\(skipped)") }
        if let sync = reading.syncRecent { parts.append("syncRecent=\(sync)") }
        // Build 71: the extra counters, appended after the
        // build-68 group (the termination block's last-heap
        // line carries the summary even if the health lines
        // are evicted).
        if let seq = reading.healthSeq { parts.append("seq=\(seq)") }
        if let tick = reading.sweepTick { parts.append("sweepTick=\(tick)") }
        if let age = reading.sweepAgeMs { parts.append("sweepAgeMs=\(age)") }
        if let dur = reading.sweepDurMs { parts.append("sweepDurMs=\(dur)") }
        if let busy = reading.sweepBusy { parts.append("sweepBusy=\(busy)") }
        if let caught = reading.evictCaught { parts.append("evictCaught=\(caught)") }
        if let last = reading.evictCaughtLast { parts.append("evictCaughtLast=\(last)") }
        if let reg = reading.registryCount { parts.append("reg=\(reg)") }
        if let regPx = reading.registryPx { parts.append("regPx=\(regPx)") }
        // Build 137: cap split, for the termination
        // report's last-heap line.
        if let v = reading.seqPx { parts.append("seqPx=\(v)") }
        if let v = reading.exemptPx { parts.append("exemptPx=\(v)") }
        if let supported = reading.registrySupported { parts.append("regSupported=\(supported)") }
        // Build 103: the drawImage guard stats, the blt-hook
        // counter, and the pinned-set size (<= 16).
        if let skipped = reading.guardSkipped { parts.append("guardSkipped=\(skipped)") }
        if let reloaded = reading.guardReloaded { parts.append("guardReloaded=\(reloaded)") }
        // Build 139: why the guard skipped without reloading,
        // canvas-source recoveries, silent-empty clears.
        if let v = reading.guardSkipWhy { parts.append("guardSkipWhy=\(v)") }
        // Build 143: per-reason guard skip counters.
        // Build 144: noOwner prints its 0x0 subset next to
        // the total, so a "90" that is all 0x0 reads as such.
        if let v = reading.guardSkipNoOwner {
            if let z = reading.guardSkipNoOwner0x0 { parts.append("guardSkipNoOwner=\(v) (0x0=\(z))") }
            else { parts.append("guardSkipNoOwner=\(v)") }
        }
        if let v = reading.guardSkipNoUrl { parts.append("guardSkipNoUrl=\(v)") }
        if let v = reading.guardCanvasReloaded { parts.append("guardCanvasReloaded=\(v)") }
        if let v = reading.guardCanvasSkipped { parts.append("guardCanvasSkipped=\(v)") }
        if let v = reading.silentEmpty { parts.append("silentEmpty=\(v)") }
        // Build 142: title-art clears counted separately (see
        // GameImageCache silentEmptyTitlesTotal) — they are
        // expected teardown, not layer clears.
        if let v = reading.silentEmptyTitles { parts.append("silentEmptyTitles=\(v)") }
        // Build 144: per-kind silent-empty tally.
        if let v = reading.silentEmptyByKind, !v.isEmpty { parts.append("silentEmptyByKind=\(v)") }
        // Build 139: COAS window (J) + no-reserve (K).
        if let v = reading.coasPatched { parts.append("coasPatched=\(v)") }
        if let v = reading.coasSprites { parts.append("coasSprites=\(v)") }
        if let v = reading.coasLoaded { parts.append("coasLoaded=\(v)") }
        if let v = reading.coasPlaceholders { parts.append("coasPlaceholders=\(v)") }
        if let v = reading.coasResolved { parts.append("coasResolved=\(v)") }
        if let v = reading.coasReserveSkipped { parts.append("coasReserveSkipped=\(v)") }
        if let v = reading.coasReserveIntent { parts.append("coasReserveIntent=\(v)") }
        // Build 145: the isReady swallow/retry counters, next
        // to the guard counters — nil until the first swallow.
        if let v = reading.isReadySwallowed { parts.append("isReadySwallowed=\(v)") }
        if let v = reading.isReadyRetried { parts.append("isReadyRetried=\(v)") }
        if let v = reading.isReadyRetryFailed { parts.append("isReadyRetryFailed=\(v)") }
        // Build 145: bust protection canary + reloads — nil
        // until the first clear/reload.
        if let v = reading.bustClearedRecent { parts.append("bustClearedRecent=\(v)") }
        if let v = reading.bustReloaded { parts.append("bustReloaded=\(v)") }
        if let installed = reading.guardInstalled { parts.append("guardInstalled=\(installed)") }
        if let bltInstalled = reading.bltInstalled { parts.append("bltInstalled=\(bltInstalled)") }
        if let calls = reading.bltCalls { parts.append("bltCalls=\(calls)") }
        if let pinned = reading.pinnedCount { parts.append("pinned=\(pinned)") }
        // Build 106: pinned-skip and clear-loop totals, next to
        // the build-103 guard fields.
        if let pinnedSkipped = reading.pinnedSkipped { parts.append("pinnedSkipped=\(pinnedSkipped)") }
        if let clearLoopTrips = reading.clearLoopTrips { parts.append("clearLoopTrips=\(clearLoopTrips)") }
        if let hotSeq = reading.hotSeq { parts.append("hotSeq=\(hotSeq)") }
        if let laTriggers = reading.laTriggers { parts.append("laTriggers=\(laTriggers)") }
        if let laLoaded = reading.laLoaded { parts.append("laLoaded=\(laLoaded)") }
        if let laSplitFail = reading.laSplitFail { parts.append("laSplitFail=\(laSplitFail)") }
        if let guardSkipFrame = reading.guardSkipFrame { parts.append("guardSkipFrame=\(guardSkipFrame)") }
        if let v = reading.purgeClears { parts.append("purgeClears=\(v)") }
        if let v = reading.purgeDecodes { parts.append("purgeDecodes=\(v)") }
        if let v = reading.purgeRepairs { parts.append("purgeRepairs=\(v)") }
        if let v = reading.purgeReadyOverrides { parts.append("purgeReadyOverrides=\(v)") }
        if let v = reading.ringSize { parts.append("ringSize=\(v)") }
        if let v = reading.ringClears { parts.append("ringClears=\(v)") }
        // Build 126: tileset exemption / 'none' reload-marker /
        // evict-log counts.
        if let v = reading.tilesetExempt { parts.append("tilesetExempt=\(v)") }
        if let v = reading.noneMarked { parts.append("noneMarked=\(v)") }
        if let v = reading.evictLogged { parts.append("evictLogged=\(v)") }
        // Build 128 fix 1: engine-cache keys deleted on
        // registry clears.
        if let v = reading.cacheKeyDeleted { parts.append("cacheKeyDeleted=\(v)") }
        // Build 129: menu-scene exemption count.
        if let v = reading.menuExempt { parts.append("menuExempt=\(v)") }
        // Build 130 fix 2: tilemap repairs.
        if let v = reading.tilemapRepairs { parts.append("tilemapRepairs=\(v)") }
        // Build 109: bisect + instrumentation, appended after
        // the build-107 group. bisect is the switch state
        // (feature on/OFF), snapAt the atomic snapshot time.
        if let bisect = reading.bisectState { parts.append("bisect=\(bisect)") }
        if let snapAt = reading.snapAt { parts.append("snapAt=\(snapAt)") }
        if let v = reading.clearRegistry { parts.append("clearReg=\(v)") }
        if let v = reading.clearCache { parts.append("clearCache=\(v)") }
        if let v = reading.clearTruncate { parts.append("clearTrunc=\(v)") }
        if let v = reading.clearEngine { parts.append("clearEngine=\(v)") }
        if let v = reading.clearImgCalls { parts.append("clearImgCalls=\(v)") }
        if let v = reading.poolPush { parts.append("poolPush=\(v)") }
        if let v = reading.poolPop { parts.append("poolPop=\(v)") }
        if let v = reading.poolLen { parts.append("poolLen=\(v)") }
        if let v = reading.tagMismatch { parts.append("tagMismatch=\(v)") }
        if let v = reading.tagOwnerDead { parts.append("tagOwnerDead=\(v)") }
        if let v = reading.drawImgCalls { parts.append("drawImg=\(v)") }
        if let v = reading.drawImgSeq { parts.append("drawImgSeq=\(v)") }
        if let v = reading.bltSeq { parts.append("bltSeq=\(v)") }
        if let b = reading.probeBlack, let l = reading.probeLit, let e = reading.probeErr {
            // Build 142: black samples taken while loading/fading
            // count separately (loadBlack), so the headline black
            // count means black during steady gameplay.
            parts.append("probe=black:\(b),loadBlack:\(reading.probeBlackLoad ?? 0),lit:\(l),err:\(e):\(reading.probeState ?? "?")")
            // Build 143: last 20 black samples, so the counter
            // can be audited from the heap line.
            if let last = reading.probeBlackLast, !last.isEmpty { parts.append("probeLast=[\(last)]") }
        }
        if let ring = reading.presRing, !ring.isEmpty { parts.append("presRing=\(ring)") }
        if let v = reading.refetchUrls { parts.append("refetchUrls=\(v)") }
        if let v = reading.refetchMax { parts.append("refetchMax=\(v)") }
        // Build 133: JS-side decoded-memory estimate — the
        // number the app-process footprint cannot see. One
        // decimal place like footMB/availMB.
        if let v = reading.liveDecodedMB { parts.append("liveDecodedMB=\(formatMB(v))") }
        // Build 134: the split, on every heap line —
        // canvasMB (real), imageNominalMB (ceiling),
        // recentlyDrawnMB (working set, last ~10 s).
        if let v = reading.canvasMB {
            // Build 143: canvas count behind the MB, so a
            // repeated exit value can be checked against the
            // canvas set that produced it.
            if let n = reading.canvasCount { parts.append("canvasMB=\(formatMB(v)) (n=\(n))") }
            else { parts.append("canvasMB=\(formatMB(v))") }
        }
        if let v = reading.imageNominalMB { parts.append("imageNominalMB=\(formatMB(v))") }
        if let v = reading.recentlyDrawnMB { parts.append("recentlyDrawnMB=\(formatMB(v))") }
        if let v = reading.imageElementsAlive { parts.append("imgAlive=\(v)") }
        if let v = reading.bitmapsCreated { parts.append("bmCreated=\(v)") }
        if let v = reading.sweepCapHits { parts.append("sweepCapHits=\(v)") }
        // Build 135: the registry breakdown (who holds the
        // px), why the last registry sweep stopped, and
        // retained encoded size. (Build 136: the ceiling
        // parts were reverted with the ceiling itself.)
        if let v = reading.regBreakdown { parts.append(v) }
        if let v = reading.sweepStop { parts.append("sweepStop=\(v)") }
        // Build 137: cap split, next to the breakdown.
        if let v = reading.seqPx { parts.append("seqPx=\(v)") }
        if let v = reading.exemptPx { parts.append("exemptPx=\(v)") }
        if let v = reading.aliveEncodedMB { parts.append("aliveEncodedMB=\(formatMB(v))") }
        if let v = reading.encCovered { parts.append("encCovered=\(v)") }
        if let avail = reading.availMB { parts.append("availMB=\(formatMB(avail))") }
        if let foot = reading.footMB { parts.append("footMB=\(formatMB(foot))") }
        if let graphics = reading.graphicsPresent, graphics == "no" { parts.append("graphics=no") }
        if let renderer = reading.rendererType { parts.append("renderer=\(renderer)") }
        if let texGC = reading.textureGCPresent { parts.append("texGC=\(texGC)") }
        if let texMgr = reading.textureManagerPresent { parts.append("texMgr=\(texMgr)") }
        return parts.isEmpty ? "" : " " + parts.joined(separator: " ")
    }

    /// Build 68: the one line the 30 s freeing-health poll
    /// writes, UNCONDITIONALLY (no shouldLog gate) — so a
    /// freeze shows as a flat line instead of silence. Only
    /// fields present in the reading are included, in a fixed
    /// order: cumulative evictions, the freed totals, the hot
    /// set, the cache size, the live-sprite walk outcome
    /// counts + last failure reason, the latest eviction's
    /// live/skipped counts, and whether a sync eviction fired
    /// in the last 30 s. Same timestamp format as the heap
    /// line (the caller adds it); the "memory freeing health:"
    /// prefix makes the line greppable in the errors ring.
    /// Build 71: the extra counters are appended after the
    /// existing fields (the build-68 field order is
    /// preserved) — the sequence number, sweep liveness,
    /// caught-exception counter + last message, and the
    /// WeakRef registry — then the post-burst served folders
    /// (top 3, only once the caller marked the baseline)
    /// and the app-process memory sample (available / peak
    /// footprint / lowest available MB) when the caller
    /// passes them. Both new parameters default to empty /
    /// nil, so a caller that passes only the reading gets
    /// the build-68 line plus the new counters.
    static func healthLine(for reading: Reading, postBurstFolders: [(String, Int)] = [], memory: AppMemorySample? = nil, serverBytes: UInt64? = nil, imageBytes: UInt64? = nil) -> String {
        var parts: [String] = []
        if let evicted = reading.evictionsTotal { parts.append("evicted=\(evicted)") }
        if let freed = reading.imagesFreed { parts.append("imagesFreed=\(freed)") }
        if let destroyed = reading.texturesDestroyed { parts.append("texDestroyed=\(destroyed)") }
        if let freed = reading.canvasesFreed { parts.append("canvasFreed=\(freed)") }
        if let hot = reading.hotCount { parts.append("hot=\(hot)") }
        if let hotPx = reading.hotPixels { parts.append("hotPx=\(hotPx)") }
        if let cache = reading.imageCache { parts.append("cache=\(cache)") }
        if let ok = reading.walkOk { parts.append("walkOk=\(ok)") }
        if let nulls = reading.walkNull { parts.append("walkNull=\(nulls)") }
        if let throwCount = reading.walkThrow { parts.append("walkThrow=\(throwCount)") }
        if let reason = reading.walkLastFail { parts.append("walkLastFail=\(reason)") }
        if let live = reading.liveCount { parts.append("live=\(live)") }
        if let skipped = reading.skippedCount { parts.append("skipped=\(skipped)") }
        if let sync = reading.syncRecent { parts.append("syncRecent=\(sync)") }
        // Build 71: the extra counters, in the same fixed
        // order as the stores fragment.
        if let seq = reading.healthSeq { parts.append("seq=\(seq)") }
        if let tick = reading.sweepTick { parts.append("sweepTick=\(tick)") }
        if let age = reading.sweepAgeMs { parts.append("sweepAgeMs=\(age)") }
        if let dur = reading.sweepDurMs { parts.append("sweepDurMs=\(dur)") }
        if let busy = reading.sweepBusy { parts.append("sweepBusy=\(busy)") }
        if let caught = reading.evictCaught { parts.append("evictCaught=\(caught)") }
        if let last = reading.evictCaughtLast { parts.append("evictCaughtLast=\(last)") }
        if let reg = reading.registryCount { parts.append("reg=\(reg)") }
        if let regPx = reading.registryPx { parts.append("regPx=\(regPx)") }
        // Build 137: cap split, for the termination
        // report's last-heap line.
        if let v = reading.seqPx { parts.append("seqPx=\(v)") }
        if let v = reading.exemptPx { parts.append("exemptPx=\(v)") }
        if let supported = reading.registrySupported { parts.append("regSupported=\(supported)") }
        // Build 71: the post-burst served folders (top 3)
        // and the app-process memory sample, appended last.
        if !postBurstFolders.isEmpty {
            let folders = postBurstFolders.prefix(3).map { "\($0.0):\($0.1)" }.joined(separator: ",")
            parts.append("postBurst=\(folders)")
        }
        if let memory {
            parts.append("availMB=\(formatMB(memory.availableMB))")
            parts.append("peakMB=\(formatMB(memory.peakFootprintMB))")
            parts.append("lowAvailMB=\(formatMB(memory.lowestAvailableMB))")
        }
        // Build 109: bisect state, pixel-probe verdict, tag
        // mismatch, engine-initiated clears, server bytes.
        if let bisect = reading.bisectState { parts.append("bisect=\(bisect)") }
        if let b = reading.probeBlack, let l = reading.probeLit, let e = reading.probeErr {
            // Build 142: black samples taken while loading/fading
            // count separately (loadBlack), so the headline black
            // count means black during steady gameplay.
            parts.append("probe=black:\(b),loadBlack:\(reading.probeBlackLoad ?? 0),lit:\(l),err:\(e):\(reading.probeState ?? "?")")
            // Build 143: last 20 black samples (same audit trail
            // as the heap line).
            if let last = reading.probeBlackLast, !last.isEmpty { parts.append("probeLast=[\(last)]") }
        }
        if let v = reading.tagMismatch { parts.append("tagMismatch=\(v)") }
        if let v = reading.clearEngine { parts.append("clearEngine=\(v)") }
        if let serverBytes { parts.append("serverBytes=\(serverBytes)") }
        if let imageBytes { parts.append("imageBytes=\(imageBytes)") }
        return "memory freeing health: " + (parts.isEmpty ? "no freeing data yet" : parts.joined(separator: " "))
    }

    /// ISO-8601 timestamp for a reading's date (build 63: the
    /// termination report's last-heap line carries the reading's
    /// own timestamp, so a stale reading is distinguishable
    /// from a frozen cache — the kill-time heap reading was
    /// identical to the digit to one from ~6.7 minutes earlier).
    private static func isoTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    /// The one line a poll writes when the reading is worth
    /// logging.
    static func line(for reading: Reading, serverBytes: UInt64? = nil, imageBytes: UInt64? = nil) -> String {
        var text = "memory heap: \(describe(reading))"
        if let serverBytes { text += " serverBytes=\(serverBytes)" }
        if let imageBytes { text += " imageBytes=\(imageBytes)" }
        // Build 145: the launch-allocation snapshot, on the
        // FIRST heap line only (see launchAllocationsFragment).
        // The first reading always logs (shouldLog returns true
        // with no last-logged reading), so the first line(for:)
        // call is the first heap line.
        if !launchAllocationsLogged {
            launchAllocationsLogged = true
            text += " " + launchAllocationsFragment(for: reading)
        }
        return text
    }

    /// Build 145 — whether the first heap line has already
    /// carried the launch-allocation snapshot. Static (not
    /// per-reading): one player session gets one snapshot, at
    /// the moment the first heap line is emitted.
    private static var launchAllocationsLogged = false

    /// Build 145 — the launch-time allocation snapshot (item
    /// 3: identify the +~150 MB app-footprint jump).
    /// footMB is 287.7 at the first heap line on build 144
    /// and 288–294 flat to exit; builds 140–143 were 110–235.
    /// No growth, so not a leak — a launch-time allocation.
    /// No single launch-time structure in the app accounts for
    /// ~150 MB from code reading: the 143→144 diff is small JS
    /// counters (probe/integrity tallies), the server builds no
    /// file index at launch (it scans one directory per
    /// request, on a miss only), and the log rings are
    /// line-capped files (2000 / 100 / 500 lines). So this logs
    /// every candidate that IS measurable at the moment the
    /// first heap line is emitted — counts + bytes — so the next
    /// run can name the jump instead of guessing: localStorage
    /// keys + bytes and live document images (JS side, from the
    /// reading), the three log files' on-disk sizes, and the
    /// number of game folders in Documents/Games (a shallow
    /// count only — no recursive walk: the folder is gigabytes
    /// and a walk would stall the poll). What is NOT measured
    /// here, and stays unknown: the server's per-path sniff
    /// cache (not exposed to this file), and any WebKit /
    /// system allocation inside the app-process footprint that
    /// no app counter sees. Diagnostic only — no allocation
    /// is changed. A -1 means the measurement itself failed
    /// (missing file / directory).
    private static func launchAllocationsFragment(for reading: Reading) -> String {
        func fileKB(_ url: URL) -> Int {
            guard let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber else { return -1 }
            return size.intValue / 1024
        }
        var games = -1
        do {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let entries = try FileManager.default.contentsOfDirectory(atPath: docs.appendingPathComponent("Games").path)
            games = entries.count
        } catch { games = -1 }
        var parts: [String] = []
        if let keys = reading.lsKeys { parts.append("lsKeys=\(keys)") }
        if let bytes = reading.lsBytes { parts.append("lsMB=\(formatMB(Double(bytes) / 1_048_576))") }
        if let imgs = reading.docImages { parts.append("docImages=\(imgs)") }
        parts.append("debugLogKB=\(fileKB(DebugLog.url))")
        parts.append("errRingKB=\(fileKB(DebugLog.errorURL))")
        parts.append("diagLogKB=\(fileKB(DebugLog.diagURL))")
        parts.append("games=\(games)")
        return "launchAlloc: " + parts.joined(separator: " ")
    }

    /// The termination block: one line per fact the next
    /// diagnosis needs, all from state recorded while the game
    /// was alive — the dead process cannot be asked anything.
    /// `lastReadingAgeSeconds` is how long before the kill the
    /// last reading was taken.
    /// Build 71: the optional parameters (all defaulted, so
    /// existing callers are unchanged) append the
    /// previous-session marker, the app-process memory
    /// sample, the cumulative top served folders, and the
    /// oversize-image count + px — after the existing lines.
    static func terminationLines(
        uptimeSeconds: Int,
        lastReading: Reading?,
        lastReadingAgeSeconds: Int?,
        scene: String?,
        lastBootStates: [String],
        imageServeCount: Int,
        uniqueImageCount: Int,
        previousSessionUnclosed: String? = nil,
        memory: AppMemorySample? = nil,
        folderCounts: [(String, Int)] = [],
        oversizeCount: Int? = nil,
        oversizePx: Int? = nil,
        serverBytes: UInt64? = nil,
        imageBytes: UInt64? = nil,
        // Build 133, item 4: the last JS lines received
        // before the kill (native 50-line ring buffer, see
        // RPGConsoleHandler.lastJSLines) — appended after
        // the server-bytes line so the last 2 s of JS
        // survive even when the 150-message session cap and
        // the 2000-line main-log cap have both dropped them.
        lastJSRingLines: [String] = []
    ) -> [String] {
        var lines: [String] = []
        lines.append("memory termination report: uptime=\(uptimeSeconds)s since player opened")
        if let reading = lastReading, let age = lastReadingAgeSeconds {
            lines.append("memory termination report: last heap \(describe(reading)) (taken \(age)s before the kill, reading at \(isoTimestamp(reading.at)))")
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
        // Build 71: the previous-session marker (the
        // open-session file survived a kill or crash, so the
        // last session did NOT exit cleanly), the app-process
        // memory sample, the cumulative top served folders,
        // and the oversize-image count + px. Appended after
        // the existing lines; omitted when absent.
        if let previous = previousSessionUnclosed {
            lines.append("memory termination report: previous session ended without closing (\(previous))")
        }
        if let memory {
            lines.append("memory termination report: app memory available=\(formatMB(memory.availableMB))MB peak footprint=\(formatMB(memory.peakFootprintMB))MB lowest available=\(formatMB(memory.lowestAvailableMB))MB")
        }
        if !folderCounts.isEmpty {
            let folders = folderCounts.prefix(5).map { "\($0.0):\($0.1)" }.joined(separator: ", ")
            lines.append("memory termination report: top served folders: \(folders)")
        }
        if let oversizeCount {
            lines.append("memory termination report: oversize images ≥1M nominal px: \(oversizeCount) unique path(s), \(oversizePx ?? 0) px total (diagnostic only — no downscaling)")
        }
        // Build 109: body bytes the local server handed WebKit
        // (total + image subset) — bounds the encoded bytes
        // WebKit may retain, which no counter saw before.
        if let serverBytes {
            lines.append("memory termination report: server bytes served=\(serverBytes) total, \(imageBytes ?? 0) image")
        }
        // Build 133, item 4: the ring-buffer lines. Each is
        // prefixed so the block greps as one unit; the lines
        // themselves are the exact JS lines as received
        // (kind + message), oldest first. Empty when no JS
        // line was ever received (game died before boot).
        if !lastJSRingLines.isEmpty {
            lines.append("memory termination report: last \(lastJSRingLines.count) JS lines received before death:")
            for ringLine in lastJSRingLines {
                lines.append("memory termination report: js-ring: \(ringLine)")
            }
        }
        return lines
    }

    /// One decimal place (412.3), so heap lines stay comparable
    /// across polls.
    private static func formatMB(_ value: Double) -> String {
        String(format: "%.1f", value)
    }

    /// Build 71 — one app-process memory sample (memory
    /// watch): the available memory (headroom
    /// before iOS closes the app), the peak resident
    /// footprint, and the lowest available memory seen this
    /// session. All MB. Sampled in the health poll (30 s)
    /// and at init. The lowest-available is the number the
    /// termination report wants — how close the APP process
    /// came to its own jetsam limit. Distinct from the web
    /// content process, which the app cannot sample
    /// directly (it is a separate process; its ~2GB ceiling
    /// is WebKit's own, per Claude's answer).
    ///
    /// Build 145 — launch-allocation snapshot (item 3) +
    /// isReady counters (item 5). The first heap line
    /// carries a `launchAlloc:` fragment (see
    /// launchAllocationsFragment): every launch-time
    /// candidate that is measurable at that moment, counts +
    /// bytes, so the next run can name the +~150 MB
    /// footprint jump instead of guessing. Diagnostic only
    /// — no allocation is changed. heapScript also forwards
    /// the ImageManager.isReady swallow/retry counters
    /// (GameCrashDiagnostics), so the heap line carries them
    /// next to footMB.
    struct AppMemorySample {
        let availableMB: Double
        let peakFootprintMB: Double
        let lowestAvailableMB: Double
    }

    /// Current app-process resident footprint in MB, via
    /// mach task_info (TASK_BASIC_INFO). Nil when the call
    /// fails. Read-only; never throws.
    static func currentFootprintMB() -> Double? {
        var info = task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Double(info.resident_size) / 1_048_576
    }
}
