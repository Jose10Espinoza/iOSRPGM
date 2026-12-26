import Foundation

/// Image-cache sweeper (build 40) — the bound on the OOM.
///
/// The cause, proven from source: Drill's action sequences
/// (Drill_CoreOfActionSequence.js v2.0, public
/// DrillUp/drill_plugins) reserve EVERY frame of every
/// sequence with `ImageManager.reserveBitmap(..., cacheId)` —
/// one fresh cacheId per sequence — and NEVER call
/// `releaseReservation` (zero occurrences in the file). MV's
/// ImageCache (limit 10M pixels) NEVER evicts reserved
/// bitmaps, and `reserve` does not even trigger truncation.
/// So every frame ever played stays cached forever: the
/// 2026-12-08T08:11:42–08:15:49Z session served 6,360
/// DIFFERENT images in 8 minutes, and the web content process
/// was jetsam-killed at 482 s, right as the save menu opened
/// (Scene_Menu -> Scene_Save). The save menu was the last
/// straw, not the cause — it decompresses every save to draw
/// the list, on top of a cache that had been growing all
/// session.
///
/// The mitigation, and what it does NOT do: every 20 s, release
/// the reservations whose files have not been loaded in the
/// last 60 s, then run the engine's own `_truncateCache()` so
/// the released bitmaps become evictable. An active sequence
/// loads its current frame on every frame change (Drill's
/// updateParentBitmap calls loadBitmap per change), so its
/// reservation stays fresh and is never touched. A finished
/// sequence's frames go stale, are released, and are evicted
/// by the engine's own LRU — the next `add` would have done
/// it anyway; the sweep just makes it happen promptly.
/// It never destroys a texture directly and never touches a
/// live sprite's bitmap: eviction only removes the cache
/// entry, and a sprite holds its own bitmap reference, so
/// rendering is unaffected; a frame needed again re-fetches
/// from the local server (fast) via loadBitmap. It never
/// changes game logic, picture content, or save data.
///
/// What it does NOT claim: the OOM is fixed until a long
/// device session — including opening the save menu — survives.
///
/// Build 133 (Claude build-136 handoff, "how to separate
/// them" items 2-4): the build-132 session ended in
/// webContentProcessDidTerminate at 523 s, 92 ms after an
/// Escape press, with no JS/http line in the last 3 s and
/// the app process fine (peak 193 MB, 3.3 GB free) — so
/// the kill is either WebContent jetsam (unmeasured) or a
/// crash in the menu-transition work. This build adds the
/// separating diagnostics: a JS-side decoded-memory
/// estimate on every heap line and every scene change
/// (liveDecodedMB + imageElementsAlive + bitmaps created
/// since the last line), synchronous before/after logging
/// around SceneManager.push/goto/pop, Scene_Menu.create/
/// start begin/end with the loadBitmap count inside
/// create, per-scene burst size (loads, peak images/s,
/// live decoded MB), and a native 50-line JS ring buffer
/// flushed on termination (item 4). Plus two bisect
/// switches, default OFF: H keeps Menu__* resident for
/// the whole session; I caps registry sweeps at 40 clears
/// per sweep. No fd-exhaustion changes (retracted).
///
/// Build 134 (Claude build-137 handoff, Q1+Q2): the
/// build-133 session ran liveDecodedMB 5.0–6.2 G for 9
/// clean minutes, so the single sum is a worst-case
/// ceiling, not resident memory — split it into canvasMB
/// (real, non-purgeable canvas backing stores, ~0.54–0.57
/// G sustained) and imageNominalMB (ceiling, loaded Image
/// nominal px), plus recentlyDrawnMB (the working set:
/// nominal px of Images drawn in the last ~10 s, hooked
/// into the drawImage guard stamp), reported on every heap
/// line. And the build-133 scene hooks fired but their
/// lines never survived (16 begins, 0 ends): they now ride
/// kind 'scenehook' with its own reserved Swift quota (60)
/// + persistent-diagnostics write, a monotonic seq number,
/// performance.now() timestamps, try/finally end logging,
/// a Scene_Menu.terminate wrap, and a one-shot install
/// line. H/I stay as bisect switches, default OFF.
/// The heap poll now also reports the cache size (see
/// GameMemoryDiagnostics), so the next log proves whether the
/// growth is bounded.
///
/// Build 58: the build 40 sweep is a drain, not a cap, and
/// Jose's 2026-12-08 18:59 PST session proved it cannot keep
/// up — 6,305 unique images in 60 s (~105/sec), killed at 60 s
/// with 3,347 of 3,446 cached items still reserved. At that
/// rate nothing is stale within the 60 s kill window, and the
/// engine's 10M-pixel limit never touches reserved bitmaps.
/// The sweep now runs every 5 s and enforces a hard cap —
/// 600 cached items / 250M nominal px — by directly evicting
/// the oldest entries (by touch, skipping not-ready bitmaps)
/// until under both caps. The caps sit ~6x / ~17x below the
/// kill on record (~3,450 items / ~4.28B nominal px). Eviction
/// is `delete items[key]` only, exactly what the engine's own
/// _truncateCache does — never a dispose, never a sprite's
/// bitmap, never a texture. The 60 s stale release and the
/// _truncateCache call after it are unchanged; the cap path
/// does NOT call _truncateCache (its 10M-px target would
/// thrash the working set at a 5 s cadence). `lastLoad` entries
/// older than 5 min are pruned so the tracker itself does not
/// grow unbounded. An MZ Map-shaped cache is capped by
/// insertion order (best-effort; one game is MV, the proven path
/// is MV's _items).
///
/// Build 63: the OOM kill RECURRED in a ~7.4-minute session
/// (log iOSRPGM-debug-c19cd79f.log, kill at 09:20:09Z, uptime
/// 443 s, 5,777 unique image serves, NO TypeError) even though
/// the build 58 cap HELD (heap steady at 315 items /
/// 249,408,000 nominal px from 8 s in to the kill). The cap
/// bounds the MV cache ENTRY count, but `delete items[key]`
/// never frees the Bitmap's canvas (CPU) or the Pixi GPU
/// texture — those linger until the Pixi GC (GL texture, after
/// `maxIdle` frames idle) and JS GC (canvas). So eviction now
/// ALSO destroys the evicted bitmap's Pixi texture and frees
/// its canvas (see destroyBitmap), guarded by the verified Pixi
/// rule: only destroy when `renderer.textureGC.count -
/// texture.touched > 600` frames (10 s) — a texture being drawn
/// has `touched` refreshed on every bind, so the working set
/// is never destroyed. The caps are lowered to 300 items /
/// 100M nominal px (~69 full-screen 1440x1008 frames; a
/// ~50-frame sequence is ~72.5M px, leaving ~27.5M for
/// map/picture/UI bitmaps — a working set that fits with
/// headroom, while cutting the cache's nominal footprint to
/// 40% of build 58's 250M). Pixi GC idle: the Pixi SETTINGS default is
/// GC_MAX_IDLE = 3600 (60 s), but MV's own
/// Graphics._createRenderer sets `renderer.textureGC.maxIdle =
/// 1` (rpg_core.js) — the live GC is already maximally
/// aggressive, so the build NEVER raises it: the settings
/// default is set to 1200 (for any future renderer) and the
/// live GC's maxIdle is only ever clamped DOWN to 1200, never
/// up. The diagnostic now logs the real live stores (Pixi
/// _managedTextures count + MV cache stats + GC count/maxIdle
/// + total textures destroyed) in the heap poll and the
/// termination report, so the next log proves which store
/// grows. A live Bitmap canvas count is NOT separately
/// reported: it would duplicate the nominal px already read
/// (the canvas is sized to the bitmap), and a full scan of
/// live canvases would cost more than it proves.
///
/// Build 64: build 63's destroy NEVER fired on device.
/// Jose's 2026-12-09 09:57 PST session (logs
/// iOSRPGM-debug-080a25b7.log + iOSRPGM-errors-5003b3c5.log)
/// crashed again at 306 s uptime (Scene_Map, 6,625 serves /
/// 5,860 unique, no TypeError, no save-menu activity, no
/// rotation/background line before the kill — the kill
/// happened during a small burst of character + Map__layer
/// loads in the last 0.04 s), even though it got further in
/// the game. texDestroyed = 0 in all 8 occurrences in both
/// logs; sync eviction fired ~48 times and destroyed 0
/// textures every time; pixiManaged / texPx / gcCount /
/// gcMaxIdle appear ZERO times in either log — the Pixi
/// diagnostic produced no numbers at all, only texDestroyed
/// (= 0) came through. The MV cache was bounded at the kill
/// (202 items / 99,063,429 px, under the 300/100M cap) and
/// the heap reading at the kill is identical to the digit to
/// the 17:51:51 reading (~4m20s earlier). Root cause,
/// verified from destroyBitmap: it fails closed when a bitmap
/// has no __baseTexture (returns false, clears nothing — but
/// the canvas holds decoded pixels whether or not a
/// BaseTexture exists, and in a ~270/s burst most evicted
/// bitmaps were never drawn), and the 600-frame (10 s)
/// touched guard is far too conservative for a 60fps
/// sequence (a frame not drawn for 2 s is stale; the current
/// frame is drawn every frame). So build 64: (1) when an
/// evicted bitmap has NO BaseTexture, clear its canvas to 1x1
/// and its Image src anyway, counted separately as canvases
/// freed (NOT in texDestroyed) — the eviction already picks
/// the OLDEST entries by touch, and a bitmap about to be
/// drawn for the first time was requested within the last
/// frame or two, so it is the NEWEST entry, not an eviction
/// candidate; (2) the destroy threshold drops 600 -> 120
/// frames (2 s) for bitmaps WITH a BaseTexture; (3) the
/// Pixi stores reader now also reports renderer reachability
/// (whether Graphics exists, whether _renderer exists, the
/// renderer type — WebGL vs Canvas — and textureGC /
/// textureManager presence) so the next log tells us
/// definitively why the Pixi reads fail instead of guessing.
/// The touched guard is NOT removed: a live sprite's texture
/// source is still protected, and a bitmap whose BaseTexture
/// is FRESH (within 120 frames) is never cleared. The cap,
/// sync eviction, 5 s sweep, Pixi GC idle handling, server
/// headers, game files, plugin order, choice watcher, and
/// build 62 layer repair are all unchanged.
///
/// Build 65: build 64 crashed AGAIN on device — Jose's
/// 2026-12-09 11:07 PST session (logs
/// iOSRPGM-debug-1c5186ea.log + iOSRPGM-errors-2990abd5.log):
/// `webContentProcessDidTerminate` at 19:06:40.044Z, uptime
/// 122 s, Scene_Map, 5,828 image serves / 5,828 unique
/// paths, NO TypeError. Last activity: face/expression
/// pictures, a save persist at 19:06:37, one more image at
/// 19:06:38, kill at 19:06:40. Uptime dropped across the
/// three kills (443 s -> 306 s -> 122 s) because the burst
/// rate rose (5,828 serves in 122 s = ~48/s vs 6,625 in
/// 306 s = ~22/s) — the user is in a heavier scene, not
/// because the builds made it worse. The builds did not make
/// it worse; their fixes simply never fired. Three decisive
/// facts from those logs: (1) the renderer is definitively
/// CANVAS: `renderer=canvas texGC=no texMgr=no` (heap lines
/// + termination report) — the build 64 diagnostic worked.
/// There are no GPU textures, no textureGC, no
/// textureManager, so the build 63 destroy path (which needs
/// `textureGC.count`) can NEVER fire on this game — it is
/// permanently fail-closed. (2) canvasFreed = 0 AND
/// texDestroyed = 0 in all occurrences; sync eviction lines
/// read "destroyed 0 texture(s), freed 0 canvas(es)". Build
/// 64 Fix 1 ALSO never fired. Why, verified from the game's
/// own files (rpg_core.js): a decoded never-drawn bitmap HAS
/// a `__baseTexture` (from `Bitmap.decode()`, rpg_core.js:
/// 1590-1598 — `if(!this.__canvas) this._createBaseTexture
/// (this._image)`, backed by the Image, `touched = 0`) and
/// NO canvas (the canvas backing field `__canvas` is lazy
/// via `_createCanvas`, rpg_core.js:754-756). So it matches
/// NEITHER Fix 1 (which requires NO BaseTexture) NOR the
/// destroy path (which requires a readable GC count, absent
/// on Canvas). The bitmap's decoded pixels live ONLY in its
/// `_image` (HTMLImageElement). (3) The game does NOT force
/// Canvas — no `rendererType` setting in the game files;
/// `Graphics._rendererType` defaults to `'auto'`
/// (rpg_core.js:1737) -> autoDetect -> WebGL if supported,
/// Canvas fallback — so WebGL context creation failed at
/// boot in this WKWebView. Forcing WebGL is OUT OF SCOPE for
/// this build: the app's scripts run atDocumentStart
/// (PlayerView.swift, before rpg_core.js defines `Graphics`),
/// so the renderer type cannot be set by a simple assignment,
/// and synchronous script tags mean no timer can run between
/// rpg_core.js defining Graphics and main.js creating the
/// renderer — it would need index.html injection. So build
/// 65: Canvas-aware eviction. (1) A live-sprite guard —
/// `__iosrpgmLiveBitmaps()` walks the current scene's
/// display list from `SceneManager._scene` (+ `_nextScene`)
/// and collects every Bitmap referenced by a live node, from
/// KNOWN bitmap fields only (`node.bitmap` / `node._bitmap`
/// — the Sprite/TilingSprite accessor, rpg_core.js:3990 and
/// 5974 — and `node.bitmaps` / `node._bitmaps` arrays — the
/// Tilemap tileset array is `this.bitmaps`, rpg_core.js:4550;
/// `_bitmaps` is a defensive extra for plugin variants),
/// never enumerating all properties; cycle-safe (visited
/// set), never throws, returns null ("unknown") on any
/// error or when there is no scene. The walk runs at
/// EVICTION time, not per frame. (2) On the Canvas renderer
/// (or whenever textureGC is unreadable), for each evicted
/// bitmap NOT in the live set, clear the Image src
/// (`_clearImgInstance()` — rpg_core.js:787, clears the src,
/// nulls the handlers, reuses the Image element — or
/// `_image.src = ''`) AND clear the canvas to 1x1 if one
/// exists, counted separately as images freed
/// (`imagesFreedTotal`, NOT in texDestroyed/canvasFreed).
/// If the bitmap IS in the live set, skip it; if the walk
/// returned null, skip ALL clearing for that eviction (fail
/// closed). On Canvas there is no `touched` to read, so the
/// live set is the ONLY guard. The WebGL destroy path (120-
/// frame touched guard) is unchanged for when the renderer
/// IS WebGL. The cap, sync eviction, 5 s sweep, Pixi GC idle
/// handling, server headers, game files, plugin order,
/// choice watcher, and build 62 layer repair are all
/// unchanged.
///
/// Build 66: build 65 fixed the OOM (Jose's 2026-12-09 11:35
/// PST session, logs iOSRPGM-debug-ba2a7302.log +
/// iOSRPGM-errors-1c43998a.log: NO webContentProcessDidTerminate
/// in ~6m33s, 19:26:32 -> 19:33:05, normal "server stopping"
/// exit — longer than all three kills, 443 s / 306 s / 122 s;
/// imagesFreed climbed 779 -> 3140 -> 6530; exit heap
/// imageCache=300, cacheReserved=272, renderer=canvas), but
/// the fix has a cost Jose reported with a video: first-open
/// pop-in — the pause menu / CG textures load one by one the
/// first time, then instant; the choice menu takes 1-2 s to
/// pop up after the question. The mechanism is the trade-off
/// of the eviction: evicted images must re-fetch from the
/// local server and re-decode on first use. So build 66 pins
/// the hot set: a URL loaded 3 times becomes hot and is then
/// exempt from eviction (5 s sweep + sync hook) and from
/// Image clearing, bounded to 100 URLs / 50M nominal px, and
/// its cache entry is reserved with a dedicated id so the
/// engine's own _truncateCache (10M-px budget, holds only
/// reserved / not-ready bitmaps) cannot evict it either; the
/// hot URL list is persisted to localStorage and warmed at
/// boot (3 at a time, only under the cap and with no burst in
/// progress) so the first menu/choice in a session is instant
/// for images that were hot last session. The CG gallery
/// first-open pop-in is NOT fixed by this build — the CG
/// thumbnails are too many and too large to preload; only the
/// menu icons, the choice buttons, and images reused 3+ times
/// are. The cap (300/100M), sync eviction (1.5x), 5 s sweep,
/// Pixi GC idle handling, live-sprite guard, server headers,
/// game files, plugin order, choice watcher, and build 62
/// layer repair are all unchanged.
///
/// Build 68: CORRECTION — build 65 did NOT fix the OOM.
/// Jose's next build 65 session (2026-12-09 12:25 PST,
/// logs iOSRPGM-debug-afc763f3.log +
/// iOSRPGM-errors-87b12e25.log) crashed at 386 s uptime
/// (Scene_Map, 8,424 serves / 8,424 unique paths, NO
/// TypeError). The earlier ~6m33s session just exited
/// before the kill. Decisive: imagesFreed froze at 6530
/// from 19:48:09 to the kill (~5m50s, no heap lines after
/// 19:48:09) while images kept loading — the image-clearing
/// STOPS ~6 min in and memory then grows until the kill.
/// The per-eviction lines that would say why were evicted
/// from the 2,000-line debug log. So build 68 is a
/// DIAGNOSTIC, not a fix — it changes NO behaviour, it only
/// adds logging so the next crash reveals why the freeing
/// stops: (1) cumulative evictions + live-sprite walk
/// outcome counts (ok / null / throw + last failure reason)
/// + latest eviction's live/skipped counts + whether a sync
/// eviction fired in the last 30 s, reported in
/// __iosrpgmPixiStores; (2) a 30 s freeing-health line on
/// the ERRORS ring (PlayerView poll, unconditional — logged
/// even when nothing changed, so a freeze shows as a flat
/// line); (3) the walk-failure count, final evictions /
/// freed / live / skipped totals, and hot size + hotPx in
/// the termination block. The eviction, cap, sync eviction,
/// 5 s sweep, Pixi GC idle handling, live-sprite guard, hot
/// set, server headers, game files, plugin order, choice
/// watcher, and build 62 layer repair are all unchanged.
///
/// Build 71: Claude's OOM answers (2026-12-09) change the
/// plan. Two headline corrections: (a) Increased Memory
/// Limit almost certainly does NOT help the web content
/// process (WebKit bug 274637 closed WONTFIX; the web
/// process has its own ~2GB ceiling) — enabling it is
/// deprioritised for the WebKit route, and this build adds
/// nothing entitlement-related; (b) the "freeze" may be
/// eviction never being asked — post-burst loads bypassing
/// the ImageCache — rather than eviction breaking, and the
/// logger suppresses identical lines, so "no heap lines"
/// may just mean the line did not change. So build 71 adds
/// the extra counters Claude asked for (Part 1a) and stops
/// the burst at the source (Part 1b). Part 1a — the counters
/// that distinguish the four freeze causes: a sweep tick
/// counter + last sweep start/end timestamps + the
/// in-progress flag (a stuck sweep or dead timer is
/// visible); a caught-exception counter with the last
/// message (the eviction/clearing path's catches were
/// silent); a WeakRef registry of EVERY Bitmap created
/// (cache or not — the "missing ground truth" for the
/// bypass case); a unique sequence number in each health
/// line (so the logger cannot dedupe identical lines); and
/// served-folder counts for the post-burst window (the
/// server tracks them — see LocalGameServer). Part 1b —
/// the burst itself: Drill's action-sequence core
/// (Drill_CoreOfActionSequence.js) reserves EVERY frame of
/// a sequence up front when gif_preload is on (reserveBitmap
/// per frame, ~6,500 frames in 30 s), and NEVER calls
/// releaseReservation. Playback does NOT use the reserved
/// bitmap — Drill's updateParentBitmap calls loadBitmap for
/// the current frame on every frame change (verified in the
/// game's own file) — so the reserve is pure preload. The
/// reserve wrapper now DEFERS requests for paths under
/// img/Special__actionSeq/: no cache entry, no reservation,
/// no download up front; the frame loads on demand via
/// loadBitmap when the sequence actually plays. Normal
/// (non-actionSeq) reserves are unaffected. requestBitmap is
/// NOT wrapped: Drill never calls it (0 occurrences), and
/// its callers (YEP_X_CoreUpdatesOpt, DKTools) use the
/// returned bitmap for display — it is a load-on-demand
/// path, not the preload path. The cap (300/100M), the 5 s
/// sweep, sync eviction (1.5x), Pixi GC idle handling, the
/// live-sprite guard, the hot set, server headers, game
/// files, plugin order, choice watcher, and build 62 layer
/// repair are all unchanged.
///
/// Build 96: the OOM kill is fixed at the root (research
/// report hidden_files/oom-root-cause-research-2026-12-10.md,
/// confidence high). The cause, proven from the build 65 and
/// build 67 crash logs (both converge to the IDENTICAL state
/// — 300 items / 300 nominal px / 272 reserved — at ~30 s,
/// and imagesFreed freezes at 6,530 / 6,541 while serves
/// continue): the eviction is the only code that frees
/// decoded image memory, and it only runs when the ImageCache
/// reads over its cap (300 items / 100M nominal px) — but the
/// cache's nominal-px total collapses to ~0 once its entries
/// are cleared 1x1 bitmaps, so evictToCap returns 0 and
/// maybeEvictSync never fires for the last 4-6 minutes of a
/// session. Meanwhile the engine's own _truncateCache (10M px
/// budget) deletes the oldest ready, unreserved cache entries
/// on every add — a bare `delete items[key]` that never frees
/// the bitmap's decoded image — and Drill holds
/// action-sequence frames in its own arrays
/// (_drill_COAS_stateBitmap / _drill_COAS_actBitmap on the
/// sprite decorator, plus the preload tank on Game_Temp)
/// OUTSIDE the cache, so those bitmaps survive cache deletion
/// and are never garbage-collected. Each frame is 1440x1008,
/// ~5.8 MB decoded; 1,187 action-sequence serves arrived in
/// the 4 minutes before the build 67 kill. The process grows
/// until jetsam kills it at the ~2 GB WebContent ceiling.
/// This is NOT a latch, dead timer, or exception (ruled out:
/// the freeze is deterministic, two sessions converge to
/// identical numbers; the sweep has try/finally since build
/// 71); NOT the live-sprite walk failing (a null walk would
/// still delete entries and drain the cache, which does not
/// drain); NOT the hot set (100 tiny menu icons, 36,864 px,
/// proven innocent); NOT the server (streams from disk,
/// retains nothing); NOT fixable with entitlements or JIT.
/// So build 96 stops gating the freeing on the ImageCache
/// metric and drives it by the build 71 WeakRef registry
/// instead: sweep() and maybeEvictSync() check registryStats()
/// (regPx = total nominal px of ALL registry bitmaps still
/// holding data, cache or not) and, when regPx exceeds the
/// same 100M nominal px threshold (now applied to all retained
/// bitmaps), free the oldest non-live, non-hot bitmaps until
/// under it — selecting victims from the registry (ordered by
/// last-load touch, oldest first, tracked in a WeakMap so the
/// tracking itself never keeps a bitmap alive) rather than
/// from cache._items. Freeing a bitmap BOTH deletes its cache
/// entry (if any) AND clears its image (the existing
/// destroyBitmap / clearImageAndCanvas path): deleting the
/// entry matters, because a cleared bitmap left in the cache
/// would be returned blank by a later loadBitmap without
/// re-fetching; deleting it forces a fresh bitmap and a
/// re-fetch (one frame of pop-in, then it displays — the same
/// trade-off the current eviction already makes). The live set
/// and the hot set remain exempt; Drill's decorator arrays and
/// the preload tank are deliberately NOT added to the live set
/// (those frames are held, not displayed — protecting them
/// would re-create the accumulation). Belt-and-braces: the
/// engine's _truncateCache is wrapped (prototype) so that
/// when it deletes an entry it also frees that bitmap's image
/// (unless live or hot) — the engine's 10M px budget and
/// _mustBeHeld are unchanged, only free-on-delete is added.
/// The live set is cached for at most 1 s (liveSetFresh) so
/// the hook — which runs on every cache add, up to ~270/s in
/// a burst — never walks the scene per call. Logging: the
/// stores reader reports regFreed / regEvicted /
/// truncateFreed (cumulative, per deleter — the cache path's
/// share is imagesFreedTotal minus those two), and the sweep
/// and sync log lines report the registry path's freed /
/// deleted counts plus the pre/post regPx and the hook's
/// cumulative total, so the log shows which deleter was
/// active. The fix is proven when a long session shows regPx
/// bounded (not climbing), imagesFreed still climbing past
/// 30 s, and no kill past 386 s — not by a single short
/// session. Rejected (research §7.5): Swift ImageIO
/// downscaling (delays the kill, does not fix the
/// accumulation); QuickJS rewrite (massive, loses WebKit JIT,
/// retention would apply on any engine); lowering the cap
/// (the metric reads 300 px, far under any cap — the metric
/// is broken, not the threshold); entitlements / JIT /
/// GetMoreRam (proven not to help WebContent); extending the
/// live walk to Drill's arrays (would protect the retained
/// frames and make it worse); deferring the preload only
/// (build 71, necessary but not sufficient). The cap
/// (300/100M), the 5 s sweep, sync eviction (1.5x), Pixi GC
/// idle handling, the live-sprite guard, the hot set, server
/// headers, game files, plugin order, choice watcher, and
/// build 62 layer repair are all unchanged.
///
/// Build 106: streaming residency for the animation black
/// screen (build-104 log: 1,709 sequence frames served
/// sequentially, registry saturated at 100M px, one frame
/// guard-re-fetched 412 times). Oldest-touch eviction retained
/// the preload tail while presentation needs the head, and
/// the 16-entry queue pin was defeated by churn. Now: (1) a
/// budgeted protection registry (40M px) honoured regardless
/// of queue membership; (2) tiered victim order in both
/// eviction paths — presented large oldest-first,
/// never-presented large newest-first (head retention /
/// admission control), small LRU; the _truncateCache hook
/// defers large never-presented frames to the registry path
/// instead of clearing the head on engine truncate; (3)
/// bounded lookahead (K=16) loading the next sequence frames
/// ahead of presentation via the wrapped loadBitmap, only
/// for URLs proven to exist, protected 3000 ms and reserved
/// against the engine's 10M px truncate. Caps (300/100M),
/// sweep, sync trigger, live/hot exemptions and the build-71
/// reserve deferral are unchanged; total retained px stays
/// within MAX_PX + the 40M protection budget. The heap merge
/// also forwards the guard/pin/blt counters that build 103
/// produced but never reached a log.
/// Build 109: animation bisect + instrumentation (Claude's
/// design review, 2026-12-10 — stop patching the eviction
/// policy; four policy rewrites changed the numbers and left
/// the visible result the same). NO new policy. Five kill
/// switches (Settings, persisted, default all features ON =
/// build 107), injected as window.__iosrpgmBisect before this
/// script: A reserve deferral off, B lookahead off, C
/// drawImage guard off (skip/reload only; stamping/ring
/// observation stays), D all eviction off for the sequence
/// folder (victim lists, clear choke point, truncate hook,
/// reservation release), E whole cache layer pass-through
/// (no deferral/lookahead/guard/eviction/sweep/sync/truncate
/// free/hot warm or reserve/Bitmap-constructor wrap; counting
/// wrappers + pixel probe + presented ring still observe).
/// Decision rule: E still black => cache layer is not the
/// cause (plugin error / layer order next); E visible => the
/// other flags name the part to redesign. D/E leave memory
/// unbounded — ~60 s runs. Instrumentation: atomic heap
/// snapshot (snapAt + cache numbers inside the one
/// __iosrpgmPixiStores read), per-path clear counters
/// (registry/cache/truncate/engine/other; engine = the
/// _clearImgInstance wrapper firing outside our own clear),
/// pool push (exact, wrapper delta) / net pop (1 s sampler)
/// / length, reload-tag owner-mismatch + owner-dead counters
/// (counted, behaviour unchanged), draw-source counts (blt
/// vs renderer drawImage, sequence subsets), presented-frame
/// ring (frame:complete:naturalWidth:ownerMatch), canvas
/// pixel probe 1/s (black/lit/err + state-change log),
/// exact per-URL re-fetch counts. Swift side: server bytes
/// served, os_proc_available_memory + footprint in the heap
/// line, memory-kind log lines keyed on full text.
/// Build 139 (Claude build-142 handoff, 2026-12-13): stop
/// circling — measure + diagnose + bound loading, no new
/// freeing. (1) Silent-empty diagnostics + protection: every
/// canvas-only (no url) clear logs w×h, owner, inLiveSet /
/// inTilemapSet / inSpritesetSet; the Tilemap's own layer
/// canvases (_lowerBitmap/_upperBitmap) and Sprite_Character /
/// picture bitmaps are protected by identity via a direct
/// SceneManager._scene._spriteset walk; the drawImage guard
/// reload is FIXED — root cause of guardSkipped=7 /
/// guardReloaded=0 on build 138, verified against the game's
/// own rpg_core.js: with F ON every cleared bitmap is state
/// 'purged', and reloadEmptyReadyBitmap refused every state
/// except 'loaded'/'none' (plus F disables the reload tag, so
/// the owner ref was never set) — purged-but-empty owners now
/// reload via _requestImage, a live/tilemap/spriteset scan
/// finds the owner when the tag is missing, every skip names
/// its reason (heap guardSkipWhy), and the canvas branch
/// repaints an emptied tilemap layer instead of returning;
/// a black pixel probe triggers an immediate scene + tileset
/// dump, and tileset state is dumped on EVERY map entry.
/// (2) Two new bisect switches, both default OFF: J = COAS
/// window loading (a Drill_COAS_SpriteDecorator loads Bitmaps
/// only for current frame ±6, URL placeholders elsewhere,
/// resolved on demand at frame change — the frame arrays are
/// only a preload + ready gate, display re-loads by name per
/// frame change, so no displayed frame is ever deferred); K =
/// no actionSeq reserve (reserveBitmap for the sequence folder
/// registers intent only — a plain-object placeholder, zero
/// Bitmaps created — where switch A still creates one shared
/// placeholder Bitmap). (3) webView.isInspectable = true
/// (PlayerView); aliveEncodedMB / recentlyDrawnMB / burst
/// loads / peakPerSec verified still on heap lines. Ring /
/// registry freeing EXACTLY as build 138: no 135 ceiling, no
/// 137 ring px budget, no scene-end freeing, no lookahead
/// caps. H/I stay default OFF, F/G on as 138.
enum GameImageCache {
    /// Injected at document start, after the save backend.
    /// Everything is guarded: no throw ever escapes, and any
    /// failure leaves the game exactly as it was.
    static let script = #"""
    (function () {
      // Build 133, item 4: this posts each line to the native
      // bridge IMMEDIATELY — there is no timer batching on
      // the JS side. A line sent 92 ms before a kill still
      // reaches native (delivery is the WKScriptMessageHandler
      // call); what can still lose a line is the Swift-side
      // 150-message session cap + dedupe, which is why the
      // native side keeps a 50-line ring buffer flushed on
      // webContentProcessDidTerminate (see GameInput.swift /
      // GameMemoryDiagnostics.swift).
      function send(kind, msg) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: kind, message: String(msg), source: '', line: 0
          });
        } catch (e) {}
      }

      // Build 109 — bisect kill switches (see header). Flags
      // arrive as window.__iosrpgmBisect, injected before this
      // script; absent flags = all features on (107 behaviour).
      var BISECT = {};
      try { BISECT = window.__iosrpgmBisect || {}; } catch (e) { BISECT = {}; }
      var bisectReserveOff = !!BISECT.reserveOff;
      var bisectLookaheadOff = !!BISECT.lookaheadOff;
      var bisectGuardOff = !!BISECT.guardOff;
      var bisectSeqEvictOff = !!BISECT.seqEvictOff;
      var bisectPass = !!BISECT.passThrough;
      // Build 111 switch F (Claude purge-state finding):
      // default off = current behaviour. On: clearing a
      // loaded bitmap sets _loadingState='purged' BEFORE
      // _clearImgInstance, so isReady() goes false and the
      // engine re-requests the image on next loadBitmap /
      // decode instead of drawing a dead element from a
      // poisoned 'loaded' cache entry (loadBitmap cache hit
      // + isReady true = no reload, ever). Tag/guard
      // re-fetch recovery is inert under F; lookahead
      // decode()s purged targets.
      var bisectPurgeFix = !!BISECT.purgeFix && !bisectPass;
      var purgeClearsTotal = 0;
      var purgeDecodesTotal = 0;
      var purgeRepairsTotal = 0;
      // Build 113 switch G (Claude sequence ring): default
      // ring ON. Sequence frames admitted on loadBitmap are
      // owned by a bounded ring (K=32) exempt from general
      // eviction/purge/truncate-freeing; when full, the ring
      // clears the oldest frame not drawn for >500 ms
      // (pin/draw-recency guard retained) with purge-state,
      // so a later loadBitmap re-requests it. G ON disables
      // the ring for F/G isolation. E overrides both.
      var bisectRingOff = !!BISECT.ringOff;
      var ringActive = !bisectRingOff && !bisectPass;
      // Build 133 switch H (Claude build-136 handoff,
      // mitigation experiment): default OFF = current
      // behaviour (menu art exempt only while a menu scene
      // is current or within 30 s of one — build 129). ON:
      // img/Menu__* and img/system/ bitmaps are exempt
      // from eviction for the whole session once loaded,
      // so the menu's ~900 GIF frames are never re-fetched
      // and re-cleared on every open. They are a fixed set;
      // the cost is their resident decoded memory.
      var bisectMenuResident = !!BISECT.menuResident;
      // Build 133 switch I (Claude build-136 handoff,
      // mitigation experiment): default OFF = current
      // behaviour (a registry sweep clears as many victims
      // as the cap needs — ~310 in the 19:24:40 burst).
      // ON: a registry sweep clears at most 40 bitmaps and
      // leaves the rest for later sweeps, spreading a bulk
      // release over several ticks. sweepCapTotal counts
      // the sweeps the cap stopped, forwarded to the heap
      // line.
      var bisectSweepCap = !!BISECT.sweepCap;
      var sweepCapTotal = 0;
      // Build 139 switch J (Claude build-142 handoff,
      // option 2): COAS window loading. Default OFF =
      // current behaviour (a Drill_COAS_SpriteDecorator
      // loadBitmaps EVERY frame of every state/act at
      // creation). ON: only the current frame ±6 are real
      // Bitmaps; the rest are URL placeholders resolved on
      // demand at frame change (see tryInstallCoasWindow).
      // Never frees a displayed frame: only non-displayed
      // frames are deferred, and display re-loads the
      // current frame by name on every frame change anyway.
      var bisectCoasWindow = !!BISECT.coasWindow;
      // Build 139 switch K (Claude build-142 handoff,
      // option 1): no actionSeq reserve. Default OFF =
      // current behaviour (switch A already defers the
      // reserve, returning one shared placeholder Bitmap).
      // ON: an actionSeq reserve registers intent only —
      // a plain-object placeholder, zero Bitmaps created
      // at reserve time (see the reserve hook).
      var bisectNoSeqReserve = !!BISECT.noSeqReserve;
      var coasReserveSkippedTotal = 0;
      var coasReserveIntentCount = 0;
      var coasReserveIntentSeen = {};
      var coasReserveIntentSamples = [];
      var coasWindowInstalled = false;
      var coasWindowSpritesTotal = 0;
      var coasWindowLoadedTotal = 0;
      var coasWindowPlaceholdersTotal = 0;
      var coasWindowResolvedTotal = 0;
      var guardSkipReasons = { noOwner: 0, noOwner0x0: 0, noUrl: 0, wrongState: 0, notReady: 0, notEmpty: 0, cooldown: 0, noRequest: 0 };
      var guardSkipReasonLogs = 0;
      // Build 144: the noOwner draw stack is logged once per
      // distinct top-3-frame signature (cap 8), with the
      // source size, canvas-vs-img, scene, map and time — the
      // once-per-session stack was usually a boot artefact,
      // and the line itself was eaten by the JS cap (it now
      // rides the persistent 'evictlog' channel).
      var guardNoOwnerStackSigs = {};
      var guardNoOwnerStackCount = 0;
      var guardCanvasReloadedTotal = 0;
      var guardCanvasSkippedTotal = 0;
      var silentEmptyTotal = 0;
      var silentEmptyLogs = 0;
      // Build 144: per-kind / per-folder silent-empty tally
      // (the 37 in the own-route run were not inspectable —
      // only the total survived). Summarized into the
      // diagnostics file when a new kind/folder appears and
      // every 50 empties; also forwarded on the heap line.
      var silentEmptyByKind = {};
      var silentEmptyByFolder = {};
      var silentEmptySummaryKeys = 0;
      var silentEmptySummaryTotal = 0;
      // Build 142: title-art clears counted separately —
      // they are expected teardown when leaving the title
      // and drowned the layer signal (39 of 46 in the
      // 141 run-1 log).
      var silentEmptyTitlesTotal = 0;
      // Build 145: bust-clear canary + bust reloads — a
      // picture bitmap cleared while recently drawn /
      // loaded is the build-144 defect (see the canary in
      // clearImageAndCanvas), and a re-requested picture
      // bitmap is its recovery (see reloadEmptyReadyBitmap
      // / reRequestBitmap). Forwarded on the heap line as
      // bustClearedRecent / bustReloaded.
      var bustClearedRecentTotal = 0;
      var bustClearedRecentLogs = 0;
      var bustReloadedTotal = 0;
      // Build 135 (Claude test 4, build-138 handoff):
      // retained encoded size — PerformanceResourceTiming
      // keeps only the most recent ~150 resource entries
      // by default, so a 4,000-image session would lose
      // almost every encodedBodySize before the heap line
      // reads it. Widen the buffer at install (document
      // start, before the game loads) so aliveEncodedMB()
      // can match most alive image URLs. Defensive: the
      // API may not exist, and the buffer only grows from
      // here — entries already evicted stay evicted, so
      // the estimate is a lower bound when coverage is
      // partial (see encCovered on the heap line).
      try {
        if (typeof performance !== 'undefined' && performance && typeof performance.setResourceTimingBufferSize === 'function') performance.setResourceTimingBufferSize(20000);
      } catch (e) {}
      // Build 114c: Drill preloads whole sequences (~1,950 frames in
      // one 7 s burst in the build-114 log) into its own arrays and
      // plays them by index without re-requesting. A ring of 32 emptied
      // frames that were still to be shown (static image, no
      // purgeDecodes). 2400 keeps the preload resident (build-111 E run:
      // 3,455 cached images = footMB 208) yet stays under the ~3,450
      // image count where builds 65/67 died. WATCH footMB/ringSize.
      var RING_MAX = 2400;
      var RING_DRAW_GUARD_MS = 500;
      var seqRing = [];
      // Build 114: never-drawn ring frames are protected for
      // this long after admission / scene start (held frames
      // get drawn within seconds; unused preloads age out).
      var RING_NEVER_DRAWN_GRACE_MS = 120000;
      var ringSceneStartAt = 0;
      var ringClearsTotal = 0;
      var deferActive = !bisectReserveOff && !bisectPass;
      var lookaheadActive = !bisectLookaheadOff && !bisectPass;
      var guardActive = !bisectGuardOff && !bisectPass;
      function bisectText() {
        return 'A:' + (deferActive ? 'on' : 'OFF') +
          ',B:' + (lookaheadActive ? 'on' : 'OFF') +
          ',C:' + (guardActive ? 'on' : 'OFF') +
          ',D:' + ((!bisectSeqEvictOff && !bisectPass) ? 'on' : 'OFF') +
          ',E:' + (bisectPass ? 'ON' : 'off') +
          ',F:' + (bisectPurgeFix ? 'ON' : 'off') +
          ',G:' + (ringActive ? 'on' : 'OFF') +
          ',H:' + (bisectMenuResident ? 'ON' : 'off') +
          ',I:' + (bisectSweepCap ? 'ON' : 'off') +
          ',J:' + (bisectCoasWindow ? 'ON' : 'off') +
          ',K:' + (bisectNoSeqReserve ? 'ON' : 'off');
      }
      function isSeqUrl(url) {
        try { return typeof url === 'string' && url.indexOf('Special__actionSeq') !== -1; } catch (e) { return false; }
      }
      // Build 126 — current map's tilesets. The build-125 log
      // proved 6 tilesets poisoned (loaded, ready, no image,
      // 1x1) after a bulk eviction while Scene_Map was current:
      // the live walk / scene-enter exemption did not cover
      // them (loaded before the map's scene-enter mark, or
      // evicted while a menu buried the map scene). Tilesets
      // are named by $dataTilesets[$gameMap.tilesetId()].
      // tilesetNames — generic, no folder/game names. Cached
      // per tileset id; recomputed when the map changes.
      var tilesetCacheId = -2;
      var tilesetUrlSet = null;
      var tilesetNamesList = [];
      // Build 132: the RAW tilesetNames array, blanks included,
      // kept alongside the compacted list above. Repair and the
      // state dump index tm.bitmaps[i] by slot, so a compacted
      // list misaligns every slot after a blank (tilesetId 75
      // slot 2 blank: compacted names[2] is Modern_A4 - Walls
      // while tm.bitmaps[2] is the blank slot — a repair would
      // load the wrong tileset into slot 2). The compacted
      // list stays for URL-set/exemption use only.
      var tilesetRawNamesList = [];
      // Build 130: the previous map's tilesets stay protected
      // until the transfer window closes — the first eviction
      // burst runs during the transfer, before the destination
      // map's exemption exists (build-129: the burst cleared
      // the previous map's set, which shares names with the
      // destination's). Kept for PREV_TILESET_WINDOW_MS after
      // the tileset id changes.
      var prevTilesetUrlSet = null;
      var prevTilesetNamesList = [];
      var prevTilesetUntil = 0;
      var PREV_TILESET_WINDOW_MS = 10000;
      var tilesetExemptTotal = 0;
      var noneMarkedTotal = 0;
      var evictLogTotal = 0;
      var lastEvictContextAt = 0;
      // Build 127: tileset-verify state — last tileset id a
      // verification line was logged for (log once per map, or
      // whenever a tileset lands in the victim list).
      var tilesetVerifyLastId = -2;
      // Build 127: no-URL registry-clear caller stacks, deduped
      // (one line per distinct stack, max 10 per session).
      var clearStackSeen = {};
      var clearStackSeenCount = 0;
      function currentTilesets() {
        try {
          var mid = -1, tid = -1;
          try {
            if (typeof $gameMap !== 'undefined' && $gameMap) {
              mid = $gameMap._mapId;
              if (typeof $gameMap.tilesetId === 'function') tid = $gameMap.tilesetId();
            }
          } catch (e) {}
          if (tid !== tilesetCacheId) {
            // Build 130: keep the previous map's set for the
            // transfer window (see prevTilesetUrlSet above).
            try {
              if (tilesetUrlSet) { prevTilesetUrlSet = tilesetUrlSet; prevTilesetNamesList = tilesetNamesList; prevTilesetUntil = Date.now() + PREV_TILESET_WINDOW_MS; }
            } catch (e) {}
            tilesetCacheId = tid;
            tilesetUrlSet = null;
            tilesetNamesList = [];
            tilesetRawNamesList = [];
            try {
              var ts = (typeof $dataTilesets !== 'undefined' && $dataTilesets) ? $dataTilesets[tid] : null;
              var names = ts ? ts.tilesetNames : null;
              if (names && typeof names.length === 'number') {
                var s = (typeof Set !== 'undefined') ? new Set() : null;
                for (var i = 0; i < names.length; i++) {
                  var nm = names[i];
                  // Build 132: raw list keeps every slot (see
                  // above); the compacted list and URL set
                  // take non-blank names only.
                  tilesetRawNamesList.push(nm);
                  if (typeof nm === 'string' && nm) {
                    tilesetNamesList.push(nm);
                    if (s) s.add('img/tilesets/' + nm + '.png');
                  }
                }
                tilesetUrlSet = s;
              }
            } catch (e) {}
          }
          return { mapId: mid, tilesetId: tid, names: tilesetNamesList, rawNames: tilesetRawNamesList, urls: tilesetUrlSet };
        } catch (e) { return { mapId: -1, tilesetId: -1, names: [], rawNames: [], urls: null }; }
      }
      function isTilesetUrl(url) {
        try {
          if (typeof url !== 'string' || !url) return false;
          var t = currentTilesets();
          var u = url;
          try { u = decodeURIComponent(u); } catch (e) {}
          var at = u.indexOf('img/tilesets/');
          if (at >= 0) u = u.slice(at);
          // Build 130: cache keys carry a ':<hue>' suffix
          // (key = path + ':' + hue, rpg_managers.js) —
          // 'img/tilesets/X.png:0' never matched the set's
          // 'img/tilesets/X.png', so the tileset exemption
          // silently never fired on the paths that take keys,
          // not bitmap URLs (evictToCap, the _truncateCache
          // hook, MZ branch). Strip the suffix before lookup.
          // Verified against the game's own rpg_managers.js:
          // ImageManager._imageCache._items, key path:hue.
          try { u = u.replace(/(\.png):\d+$/, '$1'); } catch (e) {}
          if (t.urls && t.urls.has(u)) return true;
          // Build 130: previous map's tilesets, inside the
          // transfer window.
          try {
            if (prevTilesetUrlSet && Date.now() < prevTilesetUntil && prevTilesetUrlSet.has(u)) return true;
          } catch (e) {}
          return false;
        } catch (e) { return false; }
      }
      // Build 129 — menu-scene protection. The build-128
      // log proved Menu__layer_gif cleared 94x while
      // Scene_Menu was the current scene: the working-set
      // exemption covers map tilesets, but the menu's GIF
      // frames sit in Drill's preload arrays, not on the
      // display list, so the live walk (__iosrpgmLiveBitmaps)
      // misses every frame except the one currently
      // assigned to a sprite. A URL exemption is the only
      // cover that does not depend on the walk: while a
      // menu scene is current, or within 30 s after one
      // (the menu->map transition, where the closing menu
      // still holds its bitmaps), img/Menu__* and
      // img/system/ bitmaps are never eviction victims on
      // any path (registry, cache, truncate). Menu scenes
      // are Scene_MenuBase and its subclasses; any scene
      // name containing 'Menu' counts too (plugin menu
      // scenes). menuExemptTotal is forwarded to the heap
      // line like tilesetExempt.
      var MENU_SCENE_WINDOW_MS = 30000;
      var lastMenuSceneAt = 0;
      var menuExemptTotal = 0;
      function isMenuSceneName(n) {
        try {
          if (!n || typeof n !== 'string') return false;
          if (n.indexOf('Menu') !== -1) return true;
          return n === 'Scene_Item' || n === 'Scene_Skill' || n === 'Scene_Equip' ||
            n === 'Scene_Status' || n === 'Scene_Options' || n === 'Scene_Save' ||
            n === 'Scene_Load' || n === 'Scene_GameEnd' || n === 'Scene_File';
        } catch (e) { return false; }
      }
      function menuSceneRecent() {
        try {
          var n = currentSceneName();
          if (isMenuSceneName(n)) { lastMenuSceneAt = Date.now(); return true; }
          if (lastMenuSceneAt && (Date.now() - lastMenuSceneAt) < MENU_SCENE_WINDOW_MS) return true;
        } catch (e) {}
        return false;
      }
      function isMenuProtectedUrl(url) {
        try {
          if (typeof url !== 'string' || !url) return false;
          var u = url;
          try { u = decodeURIComponent(u); } catch (e) {}
          var at = u.indexOf('img/');
          if (at >= 0) u = u.slice(at);
          return u.indexOf('img/Menu__') === 0 || u.indexOf('img/system/') === 0;
        } catch (e) { return false; }
      }
      // Build 133 switch H: with H ON a menu-protected URL
      // is exempt for the whole session (see the flag
      // comment above); with H OFF the build-129 rule
      // applies — exempt only while a menu scene is current
      // or recent. Every eviction path calls this instead of
      // inlining `menuRecent && isMenuProtectedUrl(...)`, so
      // the four sites (cache, MZ cache, registry,
      // truncate) cannot drift apart again.
      function menuExemptFor(url, menuRecent) {
        try {
          if (!isMenuProtectedUrl(url)) return false;
          if (bisectMenuResident) return true;
          return !!menuRecent;
        } catch (e) { return false; }
      }
      // Build 126 — one eviction-context line: scene, map id,
      // tileset id + names. Throttled to 1 per 5 s (the
      // truncate hook runs per cache add); returns '' when
      // throttled so callers can skip the send.
      function evictContextLine() {
        try {
          var now = Date.now();
          if (lastEvictContextAt && (now - lastEvictContextAt) < 5000) return '';
          lastEvictContextAt = now;
          var t = currentTilesets();
          return 'scene=' + currentSceneName() + ' started=' + sceneStartedNow() +
            ' mapId=' + t.mapId + ' tilesetId=' + t.tilesetId +
            ' tilesets=[' + t.names.join(',') + ']';
        } catch (e) { return ''; }
      }
      // Build 113: current scene name for purge gating.
      function currentSceneName() {
        try {
          var sm = (typeof SceneManager !== 'undefined') ? SceneManager : null;
          var sc = sm ? (sm._scene || sm._nextScene || null) : null;
          if (sc && sc.constructor && typeof sc.constructor.name === 'string') return sc.constructor.name;
        } catch (e) {}
        return '';
      }
      // Build 114: true while the current scene has not started
      // (Now Loading). Nothing may be cleared/purged then: the
      // scene's held bitmaps are loaded but undrawn for seconds
      // and Drill never re-requests them once the scene runs.
      function sceneStartedNow() {
        try {
          var sm = (typeof SceneManager !== 'undefined') ? SceneManager : null;
          if (sm && typeof sm.isCurrentSceneStarted === 'function') return !!sm.isCurrentSceneStarted();
        } catch (e) {}
        return true;
      }
      function purgeSceneGated() {
        var n = currentSceneName();
        if (n === 'Scene_Boot' || n === 'Scene_Title' || n === 'Scene_Load') return true;
        return !sceneStartedNow();
      }
      // Build 113 ring: last-draw age via element stamp /
      // presented stamp; null = never drawn.
      function ringDrawAgeMs(bm, now) {
        try {
          var el = bm._image || bm.__canvas || null;
          if (el && typeof el.__iosrpgmDrawnAt === 'number') return now - el.__iosrpgmDrawnAt;
        } catch (e) {}
        try {
          var pa = presentedAtOf(bm);
          if (typeof pa === 'number') return Date.now() - pa;
        } catch (e) {}
        return null;
      }
      // Build 116b diagnostic (observation only): on every scene
      // change, 2 s and 6 s after the new scene is current, log the
      // scene's live bitmaps that are empty/not ready (url, state,
      // size), so a missing menu animation names the exact bitmaps.
      var sceneDumpTimer = null;
      var nonSeqClearLogs = 0;
      // Build 127: once-per-map tileset state dumps. The
      // build-126 log proved 6 tilesets poisoned but the
      // scene dumps were absent from the retained window, so
      // whether any tileset ended poisoned was unknown. These
      // lines list every current tileset's state at +2s/+6s
      // after each map entry, on kind 'tileset' (reserved
      // quota + persistent diagnostics file).
      var tilesetDue = [];
      var tilesetLastKey = '';
      // Build 120b: scene-scoped ownership. Bitmaps loaded/touched since
      // the current scene (or map) was entered are the scene's working
      // set (Drill title/menu frames, layer masks): registry eviction
      // must not clear them while the scene is current, or they stay
      // empty (build 120 log: 80 title frames cleared 2 s after the
      // title started). Bounded by SCENE_OWNED_MAX_PX nominal px.
      var sceneEnterAt = 0;
      var sceneEnterKey = '';
      var SCENE_OWNED_MAX_PX = 800000000;
      var sceneDumpLastName = '';
      var sceneDumpDue = [];
      function dumpSceneBitmaps(label) {
        try {
          var ls = null;
          try { ls = liveSetFresh(); } catch (e) { ls = null; }
          if (!ls || typeof ls.forEach !== 'function') { send('scenedump', 'scene dump ' + label + ': no live set'); return; }
          var total = 0, bad = 0, lines = [];
          var urlBacked = 0, poisoned = 0, loading = 0;
          var poisonedByFolder = {};
          ls.forEach(function (b) {
            try {
              total++;
              var hasImg = !!(b._image && b._image.src);
              var hasCv = !!(b.__canvas && b.__canvas.width > 1);
              var st = b._loadingState;
              var rdy = (typeof b.isReady === 'function') ? b.isReady() : null;
              // Build 119b: only URL-backed bitmaps can be the missing picture;
              // `new Bitmap(w,h)` ones (state 'none', no url) are window/sprite canvases.
              if (b._url) {
                urlBacked++;
                if (rdy === true && !hasImg && !hasCv) {
                  // Build 129: poisoned = ready but empty — the state that draws blank (a loading bitmap is not ready, a canvas bitmap has no URL).
                  poisoned++;
                  try {
                    var __u = b._url;
                    try { __u = decodeURIComponent(__u); } catch (e) {}
                    var __at = __u.indexOf('img/');
                    if (__at >= 0) __u = __u.slice(__at);
                    var __parts = __u.split('/');
                    var __folder = (__parts.length >= 2) ? (__parts[0] + '/' + __parts[1]) : __u;
                    poisonedByFolder[__folder] = (poisonedByFolder[__folder] || 0) + 1;
                  } catch (e) {}
                } else if (rdy === false) {
                  loading++;
                }
              }
              if (b._url && ((!hasImg && !hasCv) || st !== 'loaded' || rdy === false)) {
                bad++;
                if (lines.length < 25) {
                  // Build 143: name who cleared a ready-but-empty
                  // bitmap (Claude Q1) from the last-clear stamp
                  // set in clearImageAndCanvas / the engine hook.
                  // Build 144: print clearedBy only when a stamp
                  // exists — '?' on requesting/unemptied bitmaps
                  // was noise on every line.
                  var __cb = '';
                  try {
                    var __lc = b.__iosrpgmLastClear || null;
                    if (__lc && typeof __lc.path === 'string') {
                      var __age = Math.round((Date.now() - (__lc.t || 0)) / 1000);
                      __cb = ' clearedBy=' + __lc.path + '@' + (__lc.scene || '?') + '/map' + (__lc.map != null ? __lc.map : '?') + ' ' + (__age >= 0 ? __age : '?') + 's ago';
                    }
                  } catch (e) {}
                  lines.push((b._url || '(no url)') + ' state=' + st + ' ready=' + rdy + ' img=' + hasImg + ' cv=' + hasCv + ' ' + b.width + 'x' + b.height + __cb);
                }
              }
            } catch (e) {}
          });
          send('scenedump', 'scene dump ' + label + ': live=' + total + ' empty/notready=' + bad);
          // Build 129: per-menu summary — poisoned vs ok counts and which folder the poisoned ones are in (the build-128 menu dumps listed individual bitmaps only via suppressed repeats; this line survives retention as one line per dump).
          try {
            if (label.indexOf('Scene_Menu') === 0) {
              var __folders = [];
              for (var __fk in poisonedByFolder) { try { __folders.push(__fk + ':' + poisonedByFolder[__fk]); } catch (e) {} }
              send('scenedump', 'scene dump ' + label + ' menu: poisoned=' + poisoned + ' loading=' + loading + ' ok=' + (urlBacked - bad) + ' folders={' + __folders.join(',') + '}');
            }
          } catch (e) {}
          for (var i = 0; i < lines.length; i++) send('scenedump', 'scene dump ' + label + ' #' + i + ': ' + lines[i]);
        } catch (e) {}
      }
      function dumpTilesetStates(label) {
        try {
          var t = currentTilesets();
          var found = {};
          try {
            var ls = liveSetFresh();
            if (ls && typeof ls.forEach === 'function') {
              ls.forEach(function (b) {
                try {
                  if (!b || !b._url) return;
                  var u = b._url;
                  try { u = decodeURIComponent(u); } catch (e) {}
                  var at = u.indexOf('img/tilesets/');
                  if (at >= 0) u = u.slice(at);
                  found[u] = b;
                } catch (e) {}
              });
            }
          } catch (e) {}
          var names = t.rawNames || t.names || [];
          send('tileset', 'tileset state ' + label + ' mapId=' + t.mapId + ' tilesetId=' + t.tilesetId + ' n=' + names.length);
          for (var i = 0; i < names.length; i++) {
            var nm = names[i];
            // Build 132: a blank name is an empty tileset
            // slot — loadTileset returns a ready blank
            // bitmap and no request is made, so there is no
            // URL to look up. Say so, instead of the
            // misleading 'missing' a real absent file gets.
            if (typeof nm !== 'string' || !nm.trim()) { send('tileset', 'tileset state ' + label + ' img/tilesets/.png (blank slot — no request)'); continue; }
            var key = 'img/tilesets/' + nm + '.png';
            var b = found[key] || null;
            // Build 142: at map-enter the live-set walk has
            // not picked up the just-created tilemap's
            // bitmaps yet, so every tileset read "missing"
            // (141 run 1, map 426) while +2s showed them
            // loaded. Fall back to the tilemap's own
            // bitmaps[] by slot index (names[] and bitmaps[]
            // share the tileset order).
            if (!b) {
              try {
                var __tm4 = currentTilemap();
                if (__tm4 && __tm4.bitmaps && typeof __tm4.bitmaps.length === 'number' && __tm4.bitmaps[i]) b = __tm4.bitmaps[i];
              } catch (e) {}
            }
            if (!b) { send('tileset', 'tileset state ' + label + ' ' + key + ' missing'); continue; }
            var hasImg = false, hasCv = false;
            try { hasImg = !!(b._image && b._image.src); } catch (e) {}
            try { hasCv = !!(b.__canvas && b.__canvas.width > 1); } catch (e) {}
            var st = '';
            try { st = b._loadingState; } catch (e) {}
            var rdy = null;
            try { rdy = (typeof b.isReady === 'function') ? b.isReady() : null; } catch (e) {}
            send('tileset', 'tileset state ' + label + ' ' + key + ' state=' + st + ' ready=' + rdy + ' img=' + hasImg + ' cv=' + hasCv + ' ' + b.width + 'x' + b.height);
          }
        } catch (e) {}
      }
      function startSceneDumpPoller() {
        try {
          if (sceneDumpTimer) return;
          sceneDumpTimer = setInterval(function () {
            try {
              var n = currentSceneName();
              var now = Date.now();
              // Build 129: keep the menu-scene recency stamp fresh while a menu scene is current, so the menu exemption's 30 s window measures from the menu's last frame even when no eviction runs between scene changes.
              try { if (isMenuSceneName(n)) lastMenuSceneAt = now; } catch (e) {}
              try {
                var mid = (typeof $gameMap !== 'undefined' && $gameMap) ? $gameMap._mapId : 0;
                var ek = n + ':' + mid;
                if (ek !== sceneEnterKey) { sceneEnterKey = ek; sceneEnterAt = now - 1500; }
              } catch (e) {}
              if (n && n !== sceneDumpLastName) {
                sceneDumpLastName = n;
                send('scenedump', 'scene change -> ' + n);
                sceneDumpDue.push({ at: now + 2000, label: n + '+2s' });
                sceneDumpDue.push({ at: now + 6000, label: n + '+6s' });
              }
              // Build 127: once per map entry, schedule the
              // tileset state dumps at +2s/+6s (keyed on
              // scene:mapId, so a map transfer inside
              // Scene_Map reschedules them).
              try {
                if (n === 'Scene_Map') {
                  var mk = n + ':' + mid;
                  if (mk !== tilesetLastKey) {
                    tilesetLastKey = mk;
                    // Build 139: tileset state for EVERY map
                    // entered — an immediate dump at entry (the
                    // due loop below fires at <= now in this
                    // same tick) plus the +2s/+6s ones. The
                    // 138 audit found dumps for only 5 maps;
                    // an entry dump proves the map was entered
                    // and what its tilesets looked like then,
                    // even if the later dumps are lost.
                    tilesetDue.push({ at: now, label: 'map' + mid + '-enter' });
                    tilesetDue.push({ at: now + 2000, label: 'map' + mid + '+2s' });
                    tilesetDue.push({ at: now + 6000, label: 'map' + mid + '+6s' });
                  }
                }
              } catch (e) {}
              // Build 130 fix 2: tilemap repair window — on a
              // new map entry, re-check the live tilemap every
              // poll (500 ms) for 3 s and replace any
              // ready-but-empty tileset bitmap (see
              // repairTilemapBitmaps). The tilemap never
              // re-requests its own bitmaps, so exemption
              // alone cannot heal one that was already emptied.
              // Build 131: install the loadTileset wrap lazily
              // (ImageManager may not exist at script init).
              // Build 132: install the empty-tileset probe
              // first, so it sees the wrap's Bitmap.load calls.
              try { tryInstallEmptyTilesetProbe(); } catch (e) {}
              try { tryInstallSceneChangeHooks(); } catch (e) {}
              try { wrapLoadTileset(); } catch (e) {}
              // Build 139 switch J: install the COAS window
              // patch lazily (the plugin loads after this
              // script); a no-op when J is OFF or COAS is
              // absent.
              try { tryInstallCoasWindow(); } catch (e) {}
              try {
                if (n === 'Scene_Map') {
                  var rk = n + ':' + mid;
                  if (rk !== tilemapRepairKey) { tilemapRepairKey = rk; tilemapRepairUntil = now + 3000; }
                  if (now <= tilemapRepairUntil) repairTilemapBitmaps();
                }
              } catch (e) {}
              for (var i = sceneDumpDue.length - 1; i >= 0; i--) {
                if (sceneDumpDue[i].at <= now) {
                  var d = sceneDumpDue.splice(i, 1)[0];
                  dumpSceneBitmaps(d.label);
                }
              }
              for (var ti = tilesetDue.length - 1; ti >= 0; ti--) {
                if (tilesetDue[ti].at <= now) {
                  var td = tilesetDue.splice(ti, 1)[0];
                  dumpTilesetStates(td.label);
                }
              }
            } catch (e) {}
          }, 500);
        } catch (e) {}
      }
      // Build 118: start unconditionally at script init. Build
      // 117 only started it from ringEnforce, which never runs
      // on the title/main menu (no sequence loads), so the
      // diagnostic produced zero lines exactly where it was
      // needed. The ringEnforce call stays as a harmless
      // idempotent no-op (sceneDumpTimer guard).
      startSceneDumpPoller();
      try { setTimeout(startSceneDumpPoller, 1000); } catch (e) {}
      // Build 134 (Claude Q2, build-137 handoff): the
      // build-133 hook lines rode kind 'memory' through
      // the capped/deduplicated JS path and never
      // survived (16 `menu create begin` with 0 `end`).
      // They now ride kind 'scenehook' with its own
      // reserved Swift quota (60) + persistent
      // diagnostics write (see GameInput.swift), a
      // monotonic seq number, performance.now()
      // timestamps, try/finally end logging, and a
      // one-shot install line. See sceneHookSend /
      // tryInstallSceneChangeHooks below.
      var burstLoads = 0;
      var burstWindow = [];
      var burstPeakPerSec = 0;
      var burstScene = '';
      var menuCreateActive = false;
      var menuCreateLoads = 0;
      function noteBurstLoad() {
        try {
          var now = Date.now();
          burstLoads++;
          burstWindow.push(now);
          while (burstWindow.length && (now - burstWindow[0]) > 1000) burstWindow.shift();
          if (burstWindow.length > burstPeakPerSec) burstPeakPerSec = burstWindow.length;
        } catch (e) {}
      }
      // Build 134 (Claude Q2, build-137 handoff): the
      // build-133 hooks fired but their lines never
      // survived — only the exit-flush repeat summary of
      // `menu create begin` x16 appeared, with no `end`,
      // no before/after-push, no burst end. The 133 lines
      // rode kind 'memory' through the capped/deduplicated
      // JS path (150-message session cap, first-occurrence
      // dedupe). The 134 lines ride a NEW kind
      // 'scenehook' with its own reserved Swift quota
      // (60) and persistent-diagnostics write, the same
      // mechanism that makes errprobe/tileset lines appear
      // reliably. Every hook line carries a monotonic
      // ring sequence number (seq=) and a performance.now()
      // timestamp (t=...ms), so create→start→first-frame
      // latency is visible and every occurrence is
      // distinct to the Swift dedupe (seq is early in the
      // message, inside the 120-char dedupe prefix).
      var sceneHookSeq = 0;
      function sceneHookSend(msg) {
        try {
          var tms = -1;
          try { if (typeof performance !== 'undefined' && performance && typeof performance.now === 'function') tms = Math.round(performance.now()); } catch (e) {}
          sceneHookSeq++;
          send('scenehook', 'seq=' + sceneHookSeq + ' t=' + tms + 'ms ' + msg);
        } catch (e) {}
      }
      // Build 134: one metric fragment for the hook lines
      // and the burst summary — canvasMB (real, canvas
      // backing stores), imageNominalMB (ceiling, loaded
      // Image nominal px), recentlyDrawnMB (working set,
      // drawn in the last ~10 s). Each field is read
      // defensively on its own so one bad read degrades
      // to '?' instead of losing the whole line (the
      // build-133 burst fallback proved a single throw
      // hides the scene name). liveDecodedMB is kept for
      // continuity (it is canvasMB + imageNominalMB).
      function memoryMetricText() {
        var cMB = '?', iMB = '?', rMB = '?', dMB = '?';
        try {
          var dm = decodedMemoryStats();
          dMB = String(Math.round(dm.px / 104857.6) / 10);
          if (typeof dm.canvasPx === 'number') cMB = String(Math.round(dm.canvasPx / 104857.6) / 10);
          if (typeof dm.imagePx === 'number') iMB = String(Math.round(dm.imagePx / 104857.6) / 10);
        } catch (e) {}
        try { rMB = String(recentlyDrawnMB()); } catch (e) {}
        return 'liveDecodedMB=' + dMB + ' canvasMB=' + cMB + ' imageNominalMB=' + iMB + ' recentlyDrawnMB=' + rMB;
      }
      function burstSummaryText() {
        try {
          return 'scene=' + (burstScene || currentSceneName() || '?') +
            ' loads=' + burstLoads + ' peakPerSec=' + burstPeakPerSec +
            ' ' + memoryMetricText();
        } catch (e) { return 'scene=? loads=' + burstLoads; }
      }
      function sceneTransitionSnapshot(tag, name) {
        try {
          sceneHookSend('scene ' + tag + ' ' + (name || '?') +
            ' ' + memoryMetricText() +
            ' imgAlive=' + (function () { try { return decodedMemoryStats().imgs; } catch (e) { return '?'; } })() + ' created=' + bitmapsCreatedSinceLast);
        } catch (e) {}
      }
      // Build 134: install-state flags for the one-shot
      // install line. The sig is re-emitted only when the
      // installed set changes (the poller calls this
      // repeatedly; in practice one line, at the moment
      // SceneManager + Scene_Menu are both present).
      var sceneHookInstallLoggedSig = '';
      function sceneHookInstallLine() {
        try {
          var sm = (typeof window.SceneManager !== 'undefined') ? SceneManager : null;
          var push = !!(sm && sm.push && sm.push.__iosrpgmScene133);
          var go = !!(sm && sm.goto && sm.goto.__iosrpgmScene133);
          var pop = !!(sm && sm.pop && sm.pop.__iosrpgmScene133);
          var create = !!(typeof window.Scene_Menu !== 'undefined' && Scene_Menu && Scene_Menu.prototype && Scene_Menu.prototype.create && Scene_Menu.prototype.create.__iosrpgmMenu133);
          var start = !!(typeof window.Scene_Menu !== 'undefined' && Scene_Menu && Scene_Menu.prototype && Scene_Menu.prototype.start && Scene_Menu.prototype.start.__iosrpgmMenu133);
          var term = !!(typeof window.Scene_Menu !== 'undefined' && Scene_Menu && Scene_Menu.prototype && Scene_Menu.prototype.terminate && Scene_Menu.prototype.terminate.__iosrpgmMenu133);
          var sig = [push, go, pop, create, start, term].join(',');
          if (sig === sceneHookInstallLoggedSig) return;
          sceneHookInstallLoggedSig = sig;
          sceneHookSend('scene hooks installed: push=' + push + ' goto=' + go + ' pop=' + pop + ' create=' + create + ' start=' + start + ' terminate=' + term);
        } catch (e) {}
      }
      function tryInstallSceneChangeHooks() {
        try {
          if (typeof window.SceneManager === 'undefined' || !SceneManager) return;
          var sm = SceneManager;
          // push / goto / pop: log before + after. The
          // after-log reads the scene that is current now
          // (pop has no argument; goto/push name the class).
          // Each wrap installs once (marker on the function,
          // like the crash-diagnostics goto wrap, which may
          // already wrap goto — wrapping a wrapper is fine
          // as long as each calls through). Build 134: the
          // after-logs run in a finally, so they fire even
          // when the original transition throws.
          var methods = ['push', 'goto', 'pop'];
          for (var mi = 0; mi < methods.length; mi++) {
            (function (m) {
              try {
                if (typeof sm[m] !== 'function' || sm[m].__iosrpgmScene133) return;
                var orig = sm[m];
                var wrapped = function () {
                  var argName = '';
                  try { var a0 = arguments[0]; if (a0 && a0.name) argName = String(a0.name); } catch (e) {}
                  // The burst belongs to the scene being left,
                  // so capture its name BEFORE the call — after
                  // orig.apply the current scene is already the
                  // new one.
                  var beforeScene = '';
                  try { beforeScene = currentSceneName(); } catch (e) {}
                  try { sceneTransitionSnapshot('before-' + m, argName || beforeScene); } catch (e) {}
                  var r;
                  try {
                    r = orig.apply(this, arguments);
                  } finally {
                    try {
                      burstScene = beforeScene;
                      sceneHookSend('burst end ' + burstSummaryText());
                      burstLoads = 0; burstWindow = []; burstPeakPerSec = 0;
                      try { burstScene = currentSceneName(); } catch (e) { burstScene = ''; }
                      sceneTransitionSnapshot('after-' + m, argName || currentSceneName());
                    } catch (e) {}
                  }
                  return r;
                };
                wrapped.__iosrpgmScene133 = true;
                sm[m] = wrapped;
              } catch (e) {}
            })(methods[mi]);
          }
          // Scene_Menu.create/start/terminate: begin/end
          // with the loadBitmap count inside create.
          // Installed once. Build 134: the end log runs in
          // a finally, so a throw inside create/start/
          // terminate still produces its end line (the
          // build-133 log had 16 begins and 0 ends).
          try {
            if (typeof window.Scene_Menu !== 'undefined' && Scene_Menu && Scene_Menu.prototype &&
                typeof Scene_Menu.prototype.create === 'function' &&
                !Scene_Menu.prototype.create.__iosrpgmMenu133) {
              var origCreate = Scene_Menu.prototype.create;
              var wrappedCreate = function () {
                menuCreateLoads = 0;
                menuCreateActive = true;
                sceneHookSend('menu create begin scene=' + currentSceneName());
                var r;
                try {
                  r = origCreate.apply(this, arguments);
                } finally {
                  menuCreateActive = false;
                  try { sceneHookSend('menu create end loadBitmapCalls=' + menuCreateLoads + ' ' + burstSummaryText()); } catch (e) {}
                }
                return r;
              };
              wrappedCreate.__iosrpgmMenu133 = true;
              Scene_Menu.prototype.create = wrappedCreate;
            }
          } catch (e) {}
          try {
            if (typeof window.Scene_Menu !== 'undefined' && Scene_Menu && Scene_Menu.prototype &&
                typeof Scene_Menu.prototype.start === 'function' &&
                !Scene_Menu.prototype.start.__iosrpgmMenu133) {
              var origStart = Scene_Menu.prototype.start;
              var wrappedStart = function () {
                sceneHookSend('menu start begin');
                var r;
                try {
                  r = origStart.apply(this, arguments);
                } finally {
                  try { sceneHookSend('menu start end'); } catch (e) {}
                }
                return r;
              };
              wrappedStart.__iosrpgmMenu133 = true;
              Scene_Menu.prototype.start = wrappedStart;
            }
          } catch (e) {}
          try {
            if (typeof window.Scene_Menu !== 'undefined' && Scene_Menu && Scene_Menu.prototype &&
                typeof Scene_Menu.prototype.terminate === 'function' &&
                !Scene_Menu.prototype.terminate.__iosrpgmMenu133) {
              var origTerminate = Scene_Menu.prototype.terminate;
              var wrappedTerminate = function () {
                sceneHookSend('menu terminate begin scene=' + currentSceneName());
                var r;
                try {
                  r = origTerminate.apply(this, arguments);
                } finally {
                  try { sceneHookSend('menu terminate end'); } catch (e) {}
                }
                return r;
              };
              wrappedTerminate.__iosrpgmMenu133 = true;
              Scene_Menu.prototype.terminate = wrappedTerminate;
            }
          } catch (e) {}
          // Build 134: one-shot install line (re-emitted
          // only if the installed set changes — see
          // sceneHookInstallLine).
          try { sceneHookInstallLine(); } catch (e) {}
        } catch (e) {}
      }
      function ringEnforce() {
        try {
          startSceneDumpPoller();
          if (!ringActive || bisectSeqEvictOff) return;
          // Build 114: no ring clears while the scene is loading.
          if (!sceneStartedNow()) { ringSceneStartAt = 0; return; }
          if (!ringSceneStartAt) ringSceneStartAt = Date.now();
          var guard = 0;
          while (seqRing.length > RING_MAX && guard++ < 256) {
            var now = drawNow();
            var idx = -1;
            for (var i = 0; i < seqRing.length; i++) {
              var cand = seqRing[i];
              if (!cand) continue;
              try { if (isBitmapPinned(cand, now)) continue; } catch (e) {}
              var age = ringDrawAgeMs(cand, now);
              if (age !== null && age <= RING_DRAW_GUARD_MS) continue;
              if (age === null) {
                // Build 114: never drawn yet — a frame the scene
                // holds but has not rendered. Keep it for a grace
                // period measured from admission or scene start.
                var baseT = 0;
                try { baseT = Math.max(cand.__iosrpgmRingAt || 0, ringSceneStartAt || 0); } catch (e) { baseT = 0; }
                if (Date.now() - baseT < RING_NEVER_DRAWN_GRACE_MS) continue;
              }
              idx = i;
              break;
            }
            if (idx < 0) return; // all recently drawn/pinned: exceed briefly
            var victim = seqRing[idx];
            seqRing.splice(idx, 1);
            // Ring-owned clear: purge-state first (sequence-
            // only by construction, scene-gated, never a
            // loading bitmap) so loadBitmap re-requests.
            try {
              if (!purgeSceneGated() && victim._loadingState === 'loaded' && victim._image && !victim.__canvas) {
                victim._loadingState = 'purged';
                purgeClearsTotal++;
              }
            } catch (e) {}
            var freed = false;
            try { freed = clearImageAndCanvas(victim, 'ring'); } catch (e) { freed = false; }
            if (freed) ringClearsTotal++;
          }
        } catch (e) {}
      }
      function ringAdmit(bm) {
        try {
          if (!ringActive || !bm || typeof bm !== 'object') return;
          if (!isSeqUrl(bm._url)) return;
          try { if (!bm.__iosrpgmRingAt) bm.__iosrpgmRingAt = Date.now(); } catch (e) {}
          var at = seqRing.indexOf(bm);
          if (at >= 0) seqRing.splice(at, 1);
          seqRing.push(bm);
          ringEnforce();
        } catch (e) {}
      }

      // Build 109 — instrumentation counters (observation
      // only; none of these change behaviour in any switch
      // position). Clear paths: which deleter cleared the
      // bitmap; engine = Bitmap._clearImgInstance invoked
      // outside our own clearImageAndCanvas.
      var clearPathCounts = { registry: 0, cache: 0, truncate: 0, engine: 0, ring: 0, other: 0 };
      // Build 128 fix 1: engine-cache keys deleted when a
      // registry clear empties a bitmap (so the next
      // loadBitmap creates a fresh Bitmap instead of
      // returning the emptied one). Counted separately from
      // clearPathCounts.cache (which also counts path
      // 'cache' clears); both are exposed in the heap line.
      var cacheKeyDeletedTotal = 0;
      // Build 128 fix 2: guard-reload log lines are capped
      // separately from the guard-skip URL log (first 20).
      var guardReloadLogCount = 0;
      var clearImgCallsTotal = 0;
      var inOurClear = false;
      var poolPushTotal = 0;
      var poolPopNetTotal = 0;
      var poolLenLast = -1;
      var tagMismatchTotal = 0;
      var tagOwnerDeadTotal = 0;
      var drawImgCallsTotal = 0;
      var drawImgSeqTotal = 0;
      var bltSeqTotal = 0;
      var probeBlackTotal = 0;
      var probeLitTotal = 0;
      var probeErrTotal = 0;
      var probeState = 'none';
      // Build 143: last 20 black samples (scene/age/t) so the
      // headline black counter can be audited from the heap
      // line — the 142 run-1 exit line read probe=black:40 with
      // only 2 black lines in the log.
      var probeBlackSamples = [];
      var probeSessionStartAt = Date.now();
      // Build 142: black samples taken while loading or
      // fading (Scene_Load/Boot/Title, or < 3 s after a
      // scene change) are expected blackness, counted
      // separately so the headline black count means
      // black during steady gameplay.
      var probeBlackLoadTotal = 0;
      var probeLastSceneName = '';
      // Build 144: age restarts per MAP entry — the scene name
      // alone never reset on Scene_Map -> Scene_Map transfers,
      // so a black run read as age 35-59 s instead of 0 s.
      var probeLastSceneMapId = -1;
      var probeLastSceneChangeAt = 0;
      // Build 144: black-run summary — one line per black run
      // when it ends, with the game-side context the probe
      // alone cannot see (tone, fade, message, event, pics).
      var probeBlackRun = null;
      var presentedRing = [];
      var reloadCountByUrl = {};
      function poolLenNow() {
        try {
          var B = (typeof window.Bitmap !== 'undefined') ? window.Bitmap : null;
          if (B && B._reuseImages && typeof B._reuseImages.length === 'number') return B._reuseImages.length;
        } catch (e) {}
        return -1;
      }
      // Presented-frame ring: last 8 distinct consecutive
      // sequence presentations as num:complete:naturalWidth:
      // ownerMatch (1 yes, 0 no, ? unknown). Frame numbers
      // only, never filenames.
      function notePresented(num, complete, naturalWidth, ownerMatch) {
        try {
          if (typeof num !== 'number' || num < 0) return;
          var entry = num + ':' + (complete ? 1 : 0) + ':' +
            (typeof naturalWidth === 'number' ? naturalWidth : -1) + ':' + ownerMatch;
          var n = presentedRing.length;
          if (n > 0) {
            var lastNum = parseInt(presentedRing[n - 1], 10);
            if (lastNum === num) { presentedRing[n - 1] = entry; return; }
          }
          presentedRing.push(entry);
          while (presentedRing.length > 8) presentedRing.shift();
        } catch (e) {}
      }
      // Build 144 — black-run context helpers. Every read is
      // guarded: a missing engine object yields '?' / -1,
      // never a throw, and a missing context never blocks
      // the probe line itself.
      function probeSessionSecs() { try { return Math.round((Date.now() - probeSessionStartAt) / 1000); } catch (e) { return -1; } }
      function probeToneStr() {
        try {
          if (typeof $gameScreen !== 'undefined' && $gameScreen && typeof $gameScreen.tone === 'function') {
            var t = $gameScreen.tone();
            if (t && typeof t.length === 'number' && t.length >= 4) return '[' + t[0] + ',' + t[1] + ',' + t[2] + ',' + t[3] + ']';
          }
        } catch (e) {}
        return '?';
      }
      function probeFadeStr() {
        try {
          var sc = (typeof SceneManager !== 'undefined') ? (SceneManager._scene || null) : null;
          if (sc && sc._fadeSprite && typeof sc._fadeSprite.opacity === 'number') return String(Math.round(sc._fadeSprite.opacity));
        } catch (e) {}
        return '?';
      }
      function probeMsgBusy() { try { return (typeof $gameMessage !== 'undefined' && $gameMessage && typeof $gameMessage.isBusy === 'function') ? !!$gameMessage.isBusy() : false; } catch (e) { return false; } }
      function probeEventStr() {
        try {
          if (typeof $gameMap !== 'undefined' && $gameMap) {
            var running = (typeof $gameMap.isEventRunning === 'function') ? !!$gameMap.isEventRunning() : false;
            var eid = -1, eidx = -1;
            try { var ip = $gameMap._interpreter || null; if (ip) { eid = (typeof ip._eventId === 'number') ? ip._eventId : -1; eidx = (typeof ip._index === 'number') ? ip._index : -1; } } catch (e2) {}
            return (running ? 'run' : 'idle') + ':' + eid + '/' + eidx;
          }
        } catch (e) {}
        return '?';
      }
      function probeVisiblePictureCount() {
        try {
          if (typeof $gameScreen !== 'undefined' && $gameScreen && $gameScreen._pictures && typeof $gameScreen._pictures.length === 'number') {
            var n = 0;
            for (var i = 0; i < $gameScreen._pictures.length; i++) {
              try {
                var p = $gameScreen._pictures[i];
                if (!p) continue;
                var nm = '';
                try { nm = (typeof p.name === 'function') ? p.name() : (p._name || ''); } catch (e2) {}
                if (!nm) continue;
                var op = -1;
                try { op = (typeof p.opacity === 'function') ? p.opacity() : p._opacity; } catch (e2) {}
                if (typeof op === 'number' && op > 0) n++;
              } catch (e2) {}
            }
            return n;
          }
        } catch (e) {}
        return -1;
      }
      function probeBlackRunStart(scene, mapId) {
        try {
          probeBlackRun = { scene: scene || '?', maps: {}, startT: probeSessionSecs(), tone: probeToneStr(), fade: probeFadeStr(), msg: probeMsgBusy(), ev: probeEventStr(), pics: probeVisiblePictureCount() };
          if (typeof mapId === 'number' && mapId >= 0) probeBlackRun.maps[mapId] = 1;
        } catch (e) { probeBlackRun = null; }
      }
      function probeBlackRunEnd() {
        try {
          var r = probeBlackRun;
          probeBlackRun = null;
          if (!r) return;
          var endT = probeSessionSecs();
          var mapList = [];
          try { for (var k in r.maps) mapList.push(k); } catch (e) {}
          send('evictlog', 'black run: scene=' + r.scene + ' mapId=' + (mapList.length ? mapList.join(',') : '?') + ' start=' + r.startT + 's end=' + endT + 's dur=' + Math.max(0, endT - r.startT) + 's tone=' + r.tone + ' fade=' + r.fade + ' msg=' + (r.msg ? 1 : 0) + ' ev=' + r.ev + ' pics=' + r.pics + ' endTone=' + probeToneStr());
        } catch (e) {}
      }
      // Canvas pixel probe (ground truth the logs lacked):
      // sample 5 points in the upper/centre canvas (dialogue
      // sits at the bottom) once a second; all near-black =
      // black. Logs only on state change. Read-only; a
      // WebGL/tainted canvas counts as probeErr.
      function pixelProbe() {
        try {
          // Pool net-pop sampler rides the probe tick.
          try {
            var plen = poolLenNow();
            if (plen >= 0 && poolLenLast >= 0 && plen < poolLenLast) {
              poolPopNetTotal += (poolLenLast - plen);
            }
            if (plen >= 0) poolLenLast = plen;
          } catch (e) {}
          var canvas = null;
          try {
            if (typeof Graphics !== 'undefined' && Graphics && Graphics._canvas) canvas = Graphics._canvas;
          } catch (e) {}
          if (!canvas && typeof document !== 'undefined' && document.querySelector) {
            try { canvas = document.querySelector('canvas'); } catch (e) {}
          }
          if (!canvas || !canvas.width || !canvas.height ||
              typeof canvas.getContext !== 'function') {
            probeErrTotal++;
            return;
          }
          var ctx = canvas.getContext('2d');
          if (!ctx || typeof ctx.getImageData !== 'function') { probeErrTotal++; return; }
          var fracs = [[0.5, 0.2], [0.25, 0.4], [0.75, 0.4], [0.5, 0.5], [0.5, 0.65]];
          var maxLum = 0;
          for (var i = 0; i < fracs.length; i++) {
            var x = Math.min(canvas.width - 1, Math.max(0, Math.floor(canvas.width * fracs[i][0])));
            var y = Math.min(canvas.height - 1, Math.max(0, Math.floor(canvas.height * fracs[i][1])));
            var d = ctx.getImageData(x, y, 1, 1).data;
            var lum = (d[0] + d[1] + d[2]) / 3;
            if (lum > maxLum) maxLum = lum;
          }
          // Build 144: HUD/message-region sample — the message
          // window sits at the bottom and the HUD orbs at the
          // edges, so "game canvas black but UI lit" reads
          // hudMax>0 while "everything black" reads 0.
          var hudMax = 0;
          try {
            var hudFracs = [[0.5, 0.92], [0.25, 0.9], [0.75, 0.9], [0.08, 0.06], [0.92, 0.06]];
            for (var hi = 0; hi < hudFracs.length; hi++) {
              var hx = Math.min(canvas.width - 1, Math.max(0, Math.floor(canvas.width * hudFracs[hi][0])));
              var hy = Math.min(canvas.height - 1, Math.max(0, Math.floor(canvas.height * hudFracs[hi][1])));
              var hd = ctx.getImageData(hx, hy, 1, 1).data;
              var hlum = (hd[0] + hd[1] + hd[2]) / 3;
              if (hlum > hudMax) hudMax = hlum;
            }
          } catch (e) {}
          var state = (maxLum < 12) ? 'black' : 'lit';
          // Build 142: black during a load/fade is expected
          // blackness, not a broken map (the 141 run-1 log's
          // four black probes were all at boot / Scene_Load
          // / transfer fades). Track the scene and the age
          // since the last scene change; black on a load
          // scene, or within 3 s of a change, counts
          // separately so the headline black count means
          // black during steady gameplay.
          var __pScene = '';
          var __pMap = -1;
          var __pAgeS = -1;
          try {
            __pScene = currentSceneName() || '';
            try { __pMap = (typeof $gameMap !== 'undefined' && $gameMap) ? $gameMap._mapId : -1; } catch (e2) {}
            var __pNow = Date.now();
            // Build 144: the key is scene + mapId, so age
            // restarts on every map entry (see the var note
            // above) instead of only on a scene-name change.
            if (__pScene && (__pScene !== probeLastSceneName || __pMap !== probeLastSceneMapId)) { probeLastSceneName = __pScene; probeLastSceneMapId = __pMap; probeLastSceneChangeAt = __pNow; }
            if (probeLastSceneChangeAt) __pAgeS = Math.round((__pNow - probeLastSceneChangeAt) / 1000);
          } catch (e) {}
          var __pIsLoad = false;
          try { __pIsLoad = (__pScene === 'Scene_Load' || __pScene === 'Scene_Boot' || __pScene === 'Scene_Title' || (__pAgeS >= 0 && __pAgeS < 3)); } catch (e) {}
          if (state === 'black') {
            if (__pIsLoad) probeBlackLoadTotal++; else probeBlackTotal++;
            // Build 143: keep the sample (scene/age/t) so the
            // counter can be audited — see probeBlackSamples.
            try {
              probeBlackSamples.push((__pScene || '?') + '/' + (__pAgeS >= 0 ? (__pAgeS + 's') : '?') + '@' + Math.round((Date.now() - probeSessionStartAt) / 1000));
              while (probeBlackSamples.length > 20) probeBlackSamples.shift();
            } catch (e) {}
            // Build 144: a black run can span transfers —
            // record every mapId it passes through.
            try { if (probeBlackRun && typeof __pMap === 'number' && __pMap >= 0) probeBlackRun.maps[__pMap] = 1; } catch (e) {}
          } else probeLitTotal++;
          if (state !== probeState) {
            var __prevState144 = probeState;
            probeState = state;
            // Build 144: start/end the black run here, and
            // route the transition line through the persistent
            // 'evictlog' channel — the capped 'memory' channel
            // ate it in every real session (update-153: zero
            // pixel-probe lines in the whole log).
            try {
              if (state === 'black') probeBlackRunStart(__pScene, __pMap);
              else if (__prevState144 === 'black') probeBlackRunEnd();
            } catch (e) {}
            send('evictlog', 'pixel probe: ' + state + ' maxLum=' + Math.round(maxLum) + ' hudMax=' + Math.round(hudMax) +
              ' canvas=' + canvas.width + 'x' + canvas.height + ' scene=' + (__pScene || '?') + ' map=' + (__pMap >= 0 ? __pMap : '?') + ' age=' + (__pAgeS >= 0 ? (__pAgeS + 's') : '?') + ' bisect=' + bisectText());
            // Build 139: a black probe is the symptom — dump
            // NOW, not only at +2s/+6s. The scene dump names
            // every live empty/not-ready bitmap; the tileset
            // dump names every current tileset's state. The
            // +2s/+6s dumps still run (the poller schedules
            // them on scene change).
            if (state === 'black') {
              try { dumpSceneBitmaps('black-probe'); } catch (e) {}
              try { dumpTilesetStates('black-probe'); } catch (e) {}
            }
          }
        } catch (e) { try { probeErrTotal++; } catch (e2) {} }
      }
      try { setInterval(pixelProbe, 1000); } catch (e) {}
      // Build 144 — integrity checks (the chopped-bust /
      // missing-map-parts detectors). Once per 2 s, only on
      // mismatch, on the persistent 'evictlog' channel.
      // Silent when everything matches, so a clean session
      // logs nothing. The tilemap check confirms a mismatch
      // with a second sample 1 s later before logging (a
      // repaint that never happens = parts that fill in only
      // after a transition). Both checks are capped at 20
      // lines per session, once per distinct signature.
      var picIntegrityLogged = {};
      var picIntegrityLogCount = 0;
      var tilemapIntegrityLogged = {};
      var tilemapIntegrityLogCount = 0;
      var tilemapIntegrityPending = null;
      var tilemapRefreshTotal = 0;
      function pictureSpriteList() {
        try {
          var sm = (typeof SceneManager !== 'undefined') ? SceneManager : null;
          if (!sm) return [];
          var scenes = [];
          try { if (sm._scene) scenes.push(sm._scene); } catch (e) {}
          try { if (sm._nextScene) scenes.push(sm._nextScene); } catch (e) {}
          try {
            if (sm._stack && typeof sm._stack.length === 'number') {
              for (var si = 0; si < sm._stack.length && si < 4; si++) {
                try { if (sm._stack[si]) scenes.push(sm._stack[si]); } catch (e) {}
              }
            }
          } catch (e) {}
          var out = [];
          for (var s = 0; s < scenes.length; s++) {
            try {
              var ss = scenes[s]._spriteset || null;
              if (!ss) continue;
              var pc = ss._pictureContainer || null;
              if (!pc || !pc.children || typeof pc.children.length !== 'number') continue;
              for (var p = 0; p < pc.children.length; p++) {
                try { if (pc.children[p]) out.push(pc.children[p]); } catch (e) {}
              }
            } catch (e) {}
          }
          return out;
        } catch (e) { return []; }
      }
      function pictureIntegrityCheck() {
        try {
          var list = pictureSpriteList();
          var anyVisible = false;
          for (var i = 0; i < list.length; i++) {
            try { if (list[i] && typeof list[i].opacity === 'number' && list[i].opacity > 0) { anyVisible = true; break; } } catch (e) {}
          }
          if (!anyVisible) return;
          var scene = currentSceneName();
          var mapId = -1;
          try { mapId = (typeof $gameMap !== 'undefined' && $gameMap) ? $gameMap._mapId : -1; } catch (e) {}
          for (var j = 0; j < list.length; j++) {
            try {
              var sp = list[j];
              if (!sp || typeof sp.opacity !== 'number' || sp.opacity <= 0) continue;
              var id = (typeof sp._pictureId !== 'undefined' && sp._pictureId != null) ? sp._pictureId : '?';
              var name = '';
              try { var gp = (typeof sp.picture === 'function') ? sp.picture() : null; if (gp) name = (typeof gp.name === 'function') ? gp.name() : (gp._name || ''); } catch (e) {}
              var bm = null;
              try { bm = sp.bitmap || sp._bitmap || null; } catch (e) {}
              var problems = [];
              var bw = -1, bh = -1, natW = -1, natH = -1, st = '?', rdy = null, hasImg = 0, hasCv = 0;
              if (!bm) { problems.push('nobitmap'); }
              else {
                try { bw = (typeof bm.width === 'number') ? bm.width : -1; bh = (typeof bm.height === 'number') ? bm.height : -1; } catch (e) {}
                try { st = bm._loadingState || '?'; } catch (e) {}
                try { rdy = (typeof bm.isReady === 'function') ? bm.isReady() : null; } catch (e) {}
                try { hasImg = (bm._image && bm._image.src) ? 1 : 0; } catch (e) {}
                try { hasCv = (bm.__canvas && bm.__canvas.width > 1) ? 1 : 0; } catch (e) {}
                try { if (bm._image && typeof bm._image.naturalWidth === 'number') { natW = bm._image.naturalWidth; natH = bm._image.naturalHeight; } } catch (e) {}
                if (rdy === true && !hasImg && !hasCv) problems.push('empty-ready');
                if (natW > 0 && (bw !== natW || bh !== natH)) problems.push('size-mismatch');
                try {
                  var fr = sp._frame || null;
                  if (fr && typeof fr.width === 'number' && typeof fr.height === 'number' && bw > 0 && bh > 0) {
                    if (fr.width < bw || fr.height < bh) problems.push('frame-smaller');
                  }
                } catch (e) {}
              }
              if (!problems.length) continue;
              var sig = id + '|' + problems.join(',');
              if (picIntegrityLogged[sig] || picIntegrityLogCount >= 20) continue;
              picIntegrityLogged[sig] = 1;
              picIntegrityLogCount++;
              var sc = '?/?';
              try { sc = Math.round((sp.scale && sp.scale.x) || 0) + '/' + Math.round((sp.scale && sp.scale.y) || 0); } catch (e) {}
              var org = '?';
              try { var gp2 = (typeof sp.picture === 'function') ? sp.picture() : null; if (gp2) org = (typeof gp2.origin === 'function') ? String(gp2.origin()) : String(gp2._origin); } catch (e) {}
              send('evictlog', 'pic-integrity: id=' + id + ' name="' + String(name || '').slice(0, 24) + '" mismatch=' + problems.join(',') + ' bm=' + bw + 'x' + bh + ' nat=' + natW + 'x' + natH + ' state=' + st + ' ready=' + rdy + ' img=' + hasImg + ' cv=' + hasCv + ' scale=' + sc + ' origin=' + org + ' scene=' + (scene || '?') + ' mapId=' + mapId);
            } catch (e) {}
          }
        } catch (e) {}
      }
      function tryInstallTilemapRefreshHook() {
        try {
          if (typeof window.Tilemap === 'undefined' || !Tilemap.prototype || typeof Tilemap.prototype.refresh !== 'function') return;
          if (Tilemap.prototype.refresh.__iosrpgmWrapped) return;
          var origRefresh = Tilemap.prototype.refresh;
          var wrappedRefresh = function () {
            try { tilemapRefreshTotal++; } catch (e) {}
            return origRefresh.apply(this, arguments);
          };
          wrappedRefresh.__iosrpgmWrapped = true;
          Tilemap.prototype.refresh = wrappedRefresh;
        } catch (e) {}
      }
      // Sampled grid: any non-transparent pixel means the
      // layer has content. 1 = blank, 0 = has pixels,
      // -1 = cannot sample.
      function tilemapLayerBlank(canvasEl) {
        try {
          if (!canvasEl || typeof canvasEl.width !== 'number' || canvasEl.width <= 1 || canvasEl.height <= 1) return 1;
          if (typeof canvasEl.getContext !== 'function') return -1;
          var g = canvasEl.getContext('2d');
          if (!g || typeof g.getImageData !== 'function') return -1;
          var nx = 6, ny = 4;
          for (var ix = 0; ix < nx; ix++) {
            for (var iy = 0; iy < ny; iy++) {
              var x = Math.min(canvasEl.width - 1, Math.floor(canvasEl.width * (ix + 0.5) / nx));
              var y = Math.min(canvasEl.height - 1, Math.floor(canvasEl.height * (iy + 0.5) / ny));
              try {
                var d = g.getImageData(x, y, 1, 1).data;
                if (d && d[3] > 0) return 0;
              } catch (e) {}
            }
          }
          return 1;
        } catch (e) { return -1; }
      }
      // Build 145: does $dataMap.data hold any upper-layer
      // tile (layers 2/3) in the visible region? $dataMap.data
      // is indexed (z * height + y) * width + x, z in 0..5,
      // layers 2/3 are the upper layers. The visible region
      // comes from $gameMap display coordinates + the screen
      // size in tiles; when either is unreadable the whole
      // map is scanned instead. Returns true when the data
      // is unreadable, so a missing map can never hide a
      // real mismatch behind this check.
      function mapHasUpperTilesVisible() {
        try {
          var dm = (typeof $dataMap !== 'undefined') ? $dataMap : null;
          if (!dm || !dm.data || typeof dm.data.length !== 'number') return true;
          var w = dm.width, h = dm.height;
          if (typeof w !== 'number' || typeof h !== 'number' || w <= 0 || h <= 0) return true;
          var x0 = 0, y0 = 0, x1 = w - 1, y1 = h - 1;
          try {
            var dx = -1, dy = -1;
            if (typeof $gameMap !== 'undefined' && $gameMap) {
              if (typeof $gameMap.displayX === 'function') dx = $gameMap.displayX();
              else if (typeof $gameMap._displayX === 'number') dx = $gameMap._displayX;
              if (typeof $gameMap.displayY === 'function') dy = $gameMap.displayY();
              else if (typeof $gameMap._displayY === 'number') dy = $gameMap._displayY;
            }
            var tw = 48, th = 48;
            try { if (typeof $gameMap !== 'undefined' && $gameMap && typeof $gameMap.tileWidth === 'function') tw = $gameMap.tileWidth(); } catch (e) {}
            try { if (typeof $gameMap !== 'undefined' && $gameMap && typeof $gameMap.tileHeight === 'function') th = $gameMap.tileHeight(); } catch (e) {}
            var sw = -1, sh = -1;
            try { if (typeof Graphics !== 'undefined' && Graphics) { sw = Graphics.width; sh = Graphics.height; } } catch (e) {}
            if (typeof dx === 'number' && dx >= 0 && typeof dy === 'number' && dy >= 0 && sw > 0 && sh > 0 && tw > 0 && th > 0) {
              x0 = Math.max(0, Math.floor(dx));
              y0 = Math.max(0, Math.floor(dy));
              x1 = Math.min(w - 1, Math.ceil(dx + sw / tw));
              y1 = Math.min(h - 1, Math.ceil(dy + sh / th));
            }
          } catch (e) {}
          for (var z = 2; z <= 3; z++) {
            for (var y = y0; y <= y1; y++) {
              var base = (z * h + y) * w;
              for (var x = x0; x <= x1; x++) {
                var t = 0;
                try { t = dm.data[base + x] || 0; } catch (e) { t = 0; }
                if (t) return true;
              }
            }
          }
          return false;
        } catch (e) { return true; }
      }
      // Returns { sig, mapId, problems, needsRepaint } or null
      // when healthy / no map / not a steady map scene.
      function tilemapIntegritySnapshot() {
        try {
          var tm = currentTilemap();
          if (!tm) return null;
          if (currentSceneName() !== 'Scene_Map') return null;
          if (!sceneStartedNow()) return null;
          var problems = [];
          var mapId = -1;
          try { mapId = (typeof $gameMap !== 'undefined' && $gameMap) ? $gameMap._mapId : -1; } catch (e) {}
          try {
            if (tm.bitmaps && typeof tm.bitmaps.length === 'number') {
              // Build 145: the raw tileset names, blanks
              // included, indexed by slot like tm.bitmaps[i]
              // (see currentTilesets) — a blank slot is the
              // shared loadEmptyBitmap(), ready, 0x0, by
              // design, not a mismatch.
              var __rawNames145 = null;
              try { __rawNames145 = currentTilesets().rawNames || null; } catch (e) {}
              for (var i = 0; i < tm.bitmaps.length; i++) {
                try {
                  var b = tm.bitmaps[i];
                  if (!b) continue;
                  var rdy = (typeof b.isReady === 'function') ? b.isReady() : null;
                  var hasImg = !!(b._image && b._image.src);
                  var hasCv = !!(b.__canvas && b.__canvas.width > 1);
                  if (rdy === true && !hasImg && !hasCv) {
                    var __blankSlot145 = false;
                    try { __blankSlot145 = (__rawNames145 && typeof __rawNames145[i] === 'string' && __rawNames145[i] === ''); } catch (e) {}
                    if (!__blankSlot145) problems.push('tileset[' + i + '] empty-ready');
                  }
                } catch (e) {}
              }
            }
          } catch (e) {}
          var lower = '?', upper = '?';
          try {
            var lb = tm._lowerBitmap || null;
            if (!lb) lower = 'missing';
            else {
              var lcv = lb.__canvas || null;
              if (!lcv || lcv.width <= 1 || lcv.height <= 1) lower = 'empty';
              else lower = (tilemapLayerBlank(lcv) === 1) ? 'blank' : 'ok';
            }
          } catch (e) {}
          try {
            var ub = tm._upperBitmap || null;
            if (!ub) upper = 'missing';
            else {
              var ucv = ub.__canvas || null;
              if (!ucv || ucv.width <= 1 || ucv.height <= 1) upper = 'empty';
              else upper = (tilemapLayerBlank(ucv) === 1) ? 'blank' : 'ok';
            }
          } catch (e) {}
          if (lower !== 'ok') problems.push('lower=' + lower);
          // Build 145: only flag upper=blank when the map
          // data actually has upper-layer tiles (layers 2/3)
          // in the visible region — most maps have no upper
          // tiles and a blank upper layer is normal there
          // (see mapHasUpperTilesVisible). Missing/empty
          // upper bitmaps are still flagged.
          if (upper !== 'ok') {
            var __flagUpper145 = true;
            try { if (upper === 'blank' && !mapHasUpperTilesVisible()) __flagUpper145 = false; } catch (e) {}
            if (__flagUpper145) problems.push('upper=' + upper);
          }
          var needsRepaint = 0;
          try { needsRepaint = tm._needsRepaint ? 1 : 0; } catch (e) {}
          if (needsRepaint) problems.push('needsRepaint');
          if (!problems.length) return null;
          return { sig: mapId + '|' + problems.join(','), mapId: mapId, problems: problems.join(','), needsRepaint: needsRepaint };
        } catch (e) { return null; }
      }
      function tilemapIntegrityConfirm() {
        try {
          var pend = tilemapIntegrityPending;
          tilemapIntegrityPending = null;
          if (!pend) return;
          var now = tilemapIntegritySnapshot();
          if (!now || now.sig !== pend.sig) return;
          if (tilemapIntegrityLogged[now.sig] || tilemapIntegrityLogCount >= 20) return;
          tilemapIntegrityLogged[now.sig] = 1;
          tilemapIntegrityLogCount++;
          send('evictlog', 'tilemap-integrity: mapId=' + now.mapId + ' mismatch=' + now.problems + ' refresh=' + tilemapRefreshTotal + ' needsRepaint=' + now.needsRepaint + ' scene=' + currentSceneName());
        } catch (e) {}
      }
      function tilemapIntegrityCheck() {
        try {
          tryInstallTilemapRefreshHook();
          if (tilemapIntegrityPending) return;
          var snap = tilemapIntegritySnapshot();
          if (!snap) return;
          if (tilemapIntegrityLogged[snap.sig] || tilemapIntegrityLogCount >= 20) return;
          tilemapIntegrityPending = snap;
          try { setTimeout(tilemapIntegrityConfirm, 1000); } catch (e) {}
        } catch (e) {}
      }
      function integrityChecks() {
        try { pictureIntegrityCheck(); } catch (e) {}
        try { tilemapIntegrityCheck(); } catch (e) {}
      }
      try { setInterval(integrityChecks, 2000); } catch (e) {}
      // Engine clear wrapper: count _clearImgInstance calls,
      // exact pool pushes (length delta), and engine-initiated
      // clears (firing outside our clearImageAndCanvas).
      // Counting only — the original always runs unchanged.
      var clearHookInstalled = false;
      function tryInstallClearHook() {
        try {
          if (clearHookInstalled) return;
          var B = (typeof window.Bitmap !== 'undefined') ? window.Bitmap : null;
          if (!B || !B.prototype || typeof B.prototype._clearImgInstance !== 'function') return;
          if (B.prototype._clearImgInstance.__iosrpgmClearHook) { clearHookInstalled = true; return; }
          clearHookInstalled = true;
          var origClear = B.prototype._clearImgInstance;
          var wrappedClear = function () {
            var before = poolLenNow();
            // Build 129 fix 4: idempotent clear. The engine's
            // _clearImgInstance dereferences this._image
            // unguarded (this._image.src = ''), so a second
            // clear — or a clear of a canvas bitmap, whose
            // _image is null by design — throws. Skip the
            // original when there is no image to clear.
            var hadImage = false;
            try { hadImage = !!this._image; } catch (e) { hadImage = false; }
            var r = undefined;
            if (hadImage) {
              r = origClear.apply(this, arguments);
            }
            try {
              clearImgCallsTotal++;
              var after = poolLenNow();
              if (before >= 0 && after > before) poolPushTotal += (after - before);
              if (after >= 0) poolLenLast = after;
              if (!inOurClear) clearPathCounts.engine++;
            } catch (e) {}
            // Build 143: same provenance stamp as
            // clearImageAndCanvas, for clears the engine fires
            // on its own (path 'engine'). Only when we are not
            // inside our own clear (that path stamps itself).
            try {
              if (!inOurClear) {
                var __ecMap = -1;
                try { __ecMap = (typeof $gameMap !== 'undefined' && $gameMap) ? $gameMap._mapId : -1; } catch (e2) {}
                this.__iosrpgmLastClear = { path: 'engine', scene: currentSceneName(), map: __ecMap, t: Date.now(), drawn: false };
              }
            } catch (e) {}
            // Build 129 fix 4: never leave a URL-backed
            // bitmap with _image null after a clear (see
            // clearImageAndCanvas — same reason). Canvas
            // bitmaps (no _url) keep _image null by design.
            try {
              if (!this._image && typeof this._url === 'string' && this._url) this._image = new Image();
            } catch (e) {}
            return r;
          };
          try { wrappedClear.__iosrpgmClearHook = true; } catch (e) {}
          B.prototype._clearImgInstance = wrappedClear;
        } catch (e) {}
      }

      // Build 102 — drawImage guard + cleared-image recovery
      // (the drawImage crash, 2026-12-10). The registry
      // eviction frees a bitmap by clearing its Image (src='')
      // and its canvas to 1x1. A sprite whose PIXI BaseTexture
      // was created FROM that Image keeps drawing it every
      // frame: WebKit's CanvasRenderingContext2D.drawImage
      // throws InvalidStateError on an Image with naturalWidth
      // 0 (cleared, or not yet loaded) and on a 0x0 canvas,
      // and the throw surfaces as the game's "encountered a
      // bug" screen. So drawImage is wrapped once, at the top
      // of this IIFE (CanvasRenderingContext2D is a browser
      // builtin, present at document start): an Image with
      // naturalWidth 0, or a canvas with a 0 width/height, is
      // skipped instead of throwing. A legitimately-loading
      // image also has naturalWidth 0 and skipping its draw
      // is correct (nothing to draw yet); it draws once
      // loaded. The wrapper is idempotent across injections
      // (marker on the method, like the truncate hook) and
      // costs one property read + comparison on the fast path.
      // Recovery: clearImageAndCanvas tags the cleared Image
      // with its reload URL (bm._url); when the guard skips
      // such an Image whose src attribute is still empty, it
      // re-fetches the URL once — the file was decrypted at
      // import, so the local server serves it, and later
      // frames draw it again. The empty-src check is essential:
      // a cleared Image may be reused from Bitmap._reuseImages
      // by a new Bitmap (which sets a new src), and the stale
      // tag must never hijack it. Canvas-source bitmaps
      // (Tilemap / blt targets) do NOT auto-recover — their
      // canvas stays 1x1 and _renewCanvas needs _image, which
      // is null — but the touch-refresh below makes the free
      // rare, the guard stops the crash, and those recover
      // when the game next loads them. Counters are exposed
      // for the harness; each reload logs one line.
      // Build 103 — draw stamp + pin (Claude's animation fix
      // A/B). The drawImage guard (below) stamps every drawn
      // Image/canvas element with __iosrpgmDrawnAt. The eviction
      // refuses to clear a bitmap whose element was drawn within
      // PIN_WINDOW_MS, so a displayed frame is never the victim.
      // The pin is bounded: only the PIN_MAX most recently drawn
      // elements count (~23M px max at 1.45M px per 1440x1008
      // frame), enforced by a 16-entry queue — an element is
      // pinned only while it is in the queue AND its stamp is
      // fresh (or its __iosrpgmPinUntil, set on re-fetch, is in
      // the future). The queue holds strong refs to at most 16
      // elements (alive anyway while drawn); entries drop out
      // as newer draws arrive. drawNow() is performance.now()
      // on device and Date.now() where performance is absent
      // (the harness vm has no performance global, so the mock
      // clock drives it there — deterministic in tests).
      var PIN_WINDOW_MS = 300;
      var PIN_MAX = 16;
      function drawNow() {
        try {
          if (typeof performance !== 'undefined' && performance && typeof performance.now === 'function') return performance.now();
        } catch (e) {}
        return Date.now();
      }
      var recentDrawnElements = [];
      function noteDrawnElement(el) {
        try {
          if (!el || typeof el !== 'object') return;
          var n = recentDrawnElements.length;
          if (n > 0 && recentDrawnElements[n - 1] === el) return;
          var at = -1;
          for (var i = 0; i < n; i++) {
            if (recentDrawnElements[i] === el) { at = i; break; }
          }
          if (at >= 0) recentDrawnElements.splice(at, 1);
          recentDrawnElements.push(el);
          while (recentDrawnElements.length > PIN_MAX) recentDrawnElements.shift();
        } catch (e) {}
      }
      // Build 106 — churn-proof protection with a px budget.
      // The build-103 queue pin only protects an element while
      // it stays in the 16-entry recent-drawn queue, so drawing
      // 16 other elements defeats the 1.5 s re-fetch pin (the
      // build-104 log: one frame re-fetched 412 times). The
      // protection registry is element -> {until, px} in a Map
      // (strong refs, pruned on consult and in the sweep);
      // isElementPinned honours an unexpired entry regardless
      // of queue membership. Total protected px is capped at
      // PROTECTION_BUDGET_PX (40M, ~27 full-screen frames):
      // when adding would exceed it, the entries with the
      // earliest expiry are expired first, so the bound holds
      // and the newest protections (the presentation frontier)
      // survive. A single entry larger than the budget is
      // refused, so total retained px stays within MAX_PX +
      // budget. Expiry uses drawNow(), the pin clock.
      var PROTECTION_BUDGET_PX = 40000000;
      var FRAME_PX_ESTIMATE = 1440 * 1008;
      var protectionMap = (typeof Map !== 'undefined') ? new Map() : null;
      var protectionTotalPx = 0;
      function pruneProtection(now) {
        try {
          if (!protectionMap) return;
          var t = (typeof now === 'number') ? now : drawNow();
          protectionMap.forEach(function (rec, el) {
            if (!rec || rec.until <= t) {
              protectionTotalPx -= (rec && typeof rec.px === 'number') ? rec.px : 0;
              protectionMap.delete(el);
            }
          });
          if (protectionTotalPx < 0) protectionTotalPx = 0;
        } catch (e) {}
      }
      function protectElement(el, ms, px) {
        try {
          if (!protectionMap || !el || typeof el !== 'object') return;
          var p = (typeof px === 'number' && px > 0) ? px : FRAME_PX_ESTIMATE;
          if (p > PROTECTION_BUDGET_PX) return;
          var now = drawNow();
          pruneProtection(now);
          var old = protectionMap.get(el);
          if (old) protectionTotalPx -= old.px;
          protectionMap.set(el, { until: now + ms, px: p });
          protectionTotalPx += p;
          // Enforce the budget: expire earliest-expiry first.
          // The just-added entry has the latest expiry in
          // practice (ms is 1500/3000), so it survives; the
          // loop is bounded by the map size.
          while (protectionTotalPx > PROTECTION_BUDGET_PX && protectionMap.size > 0) {
            var victimEl = null, victimUntil = Infinity, victimPx = 0;
            protectionMap.forEach(function (rec, key) {
              if (rec && rec.until < victimUntil) {
                victimUntil = rec.until; victimEl = key; victimPx = rec.px;
              }
            });
            if (!victimEl) break;
            protectionMap.delete(victimEl);
            protectionTotalPx -= victimPx;
          }
          if (protectionTotalPx < 0) protectionTotalPx = 0;
        } catch (e) {}
      }
      function isElementProtected(el, now) {
        try {
          if (!protectionMap || !el || typeof el !== 'object') return false;
          var rec = protectionMap.get(el);
          if (!rec) return false;
          var t = (typeof now === 'number') ? now : drawNow();
          if (rec.until > t) return true;
          protectionMap.delete(el);
          protectionTotalPx -= rec.px;
          if (protectionTotalPx < 0) protectionTotalPx = 0;
          return false;
        } catch (e) { return false; }
      }
      function isElementPinned(el, now) {
        try {
          if (!el || typeof el !== 'object') return false;
          var t = (typeof now === 'number') ? now : drawNow();
          // Build 106: an unexpired protection entry pins the
          // element regardless of the 16-entry queue (churn
          // cannot defeat it); the queue rule below still
          // covers just-drawn frames.
          if (isElementProtected(el, t)) return true;
          var inQueue = false;
          for (var i = 0; i < recentDrawnElements.length; i++) {
            if (recentDrawnElements[i] === el) { inQueue = true; break; }
          }
          if (!inQueue) return false;
          try {
            var until = el.__iosrpgmPinUntil;
            if (typeof until === 'number' && until > t) return true;
          } catch (e) {}
          var drawnAt = null;
          try { drawnAt = el.__iosrpgmDrawnAt; } catch (e) { drawnAt = null; }
          if (typeof drawnAt !== 'number') return false;
          return (t - drawnAt) <= PIN_WINDOW_MS;
        } catch (e) { return false; }
      }
      function isBitmapPinned(bm, now) {
        try {
          if (!bm || typeof bm !== 'object') return false;
          var t = (typeof now === 'number') ? now : drawNow();
          var im = null;
          try { im = bm._image || null; } catch (e) { im = null; }
          if (im && isElementPinned(im, t)) return true;
          var cv = null;
          try { cv = bm.__canvas || null; } catch (e) { cv = null; }
          if (cv && isElementPinned(cv, t)) return true;
          return false;
        } catch (e) { return false; }
      }
      // Build 103 D — per-URL clear counter + cooldown. A URL
      // cleared more than CLEAR_LOOP_MAX times in
      // CLEAR_LOOP_WINDOW_MS logs once (with the registry
      // state) and stops re-fetching for
      // CLEAR_LOOP_COOLDOWN_MS, so a clear -> re-fetch ->
      // clear loop is visible and finite instead of silent.
      // The map is one small record per URL ever cleared
      // (like the hot set's load counters, never pruned).
      var CLEAR_LOOP_MAX = 10;
      var CLEAR_LOOP_WINDOW_MS = 10000;
      var CLEAR_LOOP_COOLDOWN_MS = 2000;
      var clearCountByUrl = {};
      var clearLoopCooldownUntil = {};
      var clearLoopLogged = {};
      var clearLoopTripsTotal = 0;
      var pinnedSkippedTotal = 0;
      function noteClearForUrl(url) {
        try {
          var now = Date.now();
          var rec = clearCountByUrl[url] || null;
          if (!rec || (now - rec.windowStart) > CLEAR_LOOP_WINDOW_MS) {
            rec = { count: 0, windowStart: now };
            clearCountByUrl[url] = rec;
            try { delete clearLoopLogged[url]; } catch (e) {}
            try { delete clearLoopCooldownUntil[url]; } catch (e) {}
          }
          rec.count++;
          if (rec.count > CLEAR_LOOP_MAX) {
            try { clearLoopCooldownUntil[url] = now + CLEAR_LOOP_COOLDOWN_MS; } catch (e) {}
            if (!clearLoopLogged[url]) {
              clearLoopLogged[url] = true;
              clearLoopTripsTotal++;
              var rs = null;
              try { rs = registryStats(); } catch (e) { rs = null; }
              var reuseLen = -1;
              try {
                var B = (typeof window.Bitmap !== 'undefined') ? window.Bitmap : null;
                if (B && B._reuseImages && typeof B._reuseImages.length === 'number') reuseLen = B._reuseImages.length;
              } catch (e) {}
              send('memory', 'clear loop: ' + url + ' cleared ' + rec.count + ' times in 10 s — re-fetch paused 2 s (regPx=' + (rs ? rs.px : '?') + ' reg=' + (rs ? rs.count : '?') + ' live=' + sweepLiveCount + ' reuse=' + reuseLen + ')');
            }
          }
        } catch (e) {}
      }
      // Build 103 E — diagnostic: log the first 10 clears of
      // an element drawn in the last 2 s. If the pin is working
      // these should be rare; a flood here means the 300 ms /
      // 16-entry bound is too tight for the scene's draw
      // cadence. Logged once per element (a flag on it).
      var recentDrawClearLogs = 0;
      var RECENT_DRAW_CLEAR_LOG_MAX = 10;
      var RECENT_DRAW_CLEAR_WINDOW_MS = 2000;
      var drawImageGuardSkippedTotal = 0;
      var imageReloadTotal = 0;
      // Build 107: last guard-skipped sequence frame number
      // (-1 when none) for the heap line. Frame number only,
      // never a filename.
      var guardSkipFrame = -1;
      // Build 114: log URL of first 20 guard skips per session
      // (Claude diagnostic: which bitmaps are empty), then stop.
      var guardSkipUrlLogs = 0;
      function maybeReloadClearedImage(image) {
        // Build 111 F: tag recovery inert — the engine
        // re-requests purged bitmaps itself.
        // Build 129: the build-126 'none' exception is gone
        // with the 'none' marking itself (see
        // clearImageAndCanvas) — no bitmap is ever marked
        // 'none' now, so there is no 'none'-marked bitmap
        // for this path to rescue.
        if (bisectPurgeFix) return;
        try {
          var url = null;
          try { url = image.__iosrpgmReloadUrl || null; } catch (e) { url = null; }
          if (!url || typeof url !== 'string') return;
          // Build 103 D — per-URL cooldown: a URL that was
          // cleared too often stops re-fetching for 2 s.
          try {
            var cd = clearLoopCooldownUntil[url];
            if (typeof cd === 'number' && Date.now() < cd) return;
          } catch (e) {}
          try { if (image.__iosrpgmReloading) return; } catch (e) { return; }
          var src = null;
          try { src = image.getAttribute('src'); } catch (e) { src = null; }
          if (src !== '' && src !== null) return;
          // Build 109: recycled-tag check (counted only,
          // behaviour unchanged) — if the tag's owner bitmap
          // no longer holds THIS element, the engine recycled
          // it and the reload below writes the tagged URL into
          // another frame's element (Claude point 2).
          try {
            var tagRef = null;
            try { tagRef = image.__iosrpgmOwnerRef || null; } catch (e) { tagRef = null; }
            if (tagRef && typeof tagRef.deref === 'function') {
              var tagOwner = null;
              try { tagOwner = tagRef.deref(); } catch (e) { tagOwner = null; }
              if (!tagOwner) tagOwnerDeadTotal++;
              else if (tagOwner._image !== image) tagMismatchTotal++;
            }
          } catch (e) {}
          try { image.__iosrpgmReloading = true; } catch (e) {}
          try { image.src = url; } catch (e) {}
          try { imageReloadTotal++; } catch (e) {}
          // Build 109: exact per-URL re-fetch count (the log
          // suppressor used to merge digit-differing URLs).
          try { reloadCountByUrl[url] = (reloadCountByUrl[url] || 0) + 1; } catch (e) {}
          // Build 103 C — pin the re-fetched element for 1.5 s
          // and refresh the owning bitmap's touch, so the
          // re-fetched frame is the newest entry, not the next
          // victim. The pin is stamped on the element with a
          // fresh drawnAt + queue entry, so it counts in the
          // 16-entry bound.
          // Build 106: also protect the element for 1500 ms in
          // the budgeted protection registry, which churn
          // cannot defeat. Px from the owner bitmap when known,
          // else the element's natural size, else the
          // conservative full-frame estimate.
          var owner = null;
          try {
            var ownerRef = null;
            try { ownerRef = image.__iosrpgmOwnerRef || null; } catch (e) { ownerRef = null; }
            if (ownerRef && typeof ownerRef.deref === 'function') {
              try { owner = ownerRef.deref(); } catch (e) { owner = null; }
            }
          } catch (e) {}
          try {
            var t = drawNow();
            image.__iosrpgmDrawnAt = t;
            image.__iosrpgmPinUntil = t + 1500;
            noteDrawnElement(image);
            var px = 0;
            try {
              if (owner && typeof owner.width === 'number' && typeof owner.height === 'number') px = owner.width * owner.height;
            } catch (e) { px = 0; }
            if (!(px > 0)) {
              try {
                if (typeof image.naturalWidth === 'number' && typeof image.naturalHeight === 'number') px = image.naturalWidth * image.naturalHeight;
              } catch (e) { px = 0; }
            }
            protectElement(image, 1500, px > 0 ? px : FRAME_PX_ESTIMATE);
          } catch (e) {}
          try {
            if (owner) { try { touchRegistryBitmap(owner); } catch (e) {} }
          } catch (e) {}
          send('memory', 'drawImage guard: re-fetching cleared image ' + url);
          // Build 106: a re-fetched sequence frame means
          // presentation reached a cleared frame — stream the
          // next frames ahead of it.
          try { maybeLookahead(url, 'present'); } catch (e) {}
        } catch (e) {}
      }
      // Build 139: find the Bitmap that owns an Image
      // element, by identity scan of the live / tilemap /
      // spriteset sets. The owner tag
      // (image.__iosrpgmOwnerRef) is missing whenever F is
      // ON (F disables tagging — see clearImageAndCanvas)
      // or the bitmap was cleared by the engine, not by us.
      // Without this fallback the guard can never reload,
      // and fails silently. Bounded (three small sets).
      function findBitmapByImage(image) {
        try {
          if (!image || typeof image !== 'object') return null;
          var sets = [];
          try { var __ls = liveSetFresh(); if (__ls) sets.push(__ls); } catch (e) {}
          try { var __ts = tilemapSetFresh(); if (__ts) sets.push(__ts); } catch (e) {}
          try { var __ss = spritesetSetFresh(); if (__ss) sets.push(__ss); } catch (e) {}
          // Build 145: picture bitmaps named by the game,
          // even with no sprite yet (see pictureSetFresh).
          try { var __ps = pictureSetFresh(); if (__ps) sets.push(__ps); } catch (e) {}
          for (var i = 0; i < sets.length; i++) {
            var found = null;
            try {
              sets[i].forEach(function (b) {
                try { if (!found && b && b._image === image) found = b; } catch (e) {}
              });
            } catch (e) {}
            if (found) return found;
          }
        } catch (e) {}
        return null;
      }
      // Build 145: the reload URL a cleared element
      // carries — the __iosrpgmReloadUrl tag the clear
      // stamped on it, else its src — normalized to the
      // relative img/ path the cache keys use. The guard
      // uses it to find an owner by URL when no owner
      // tag and no live set holds the bitmap (a bust
      // cleared between dialogue lines has neither).
      function pictureReloadUrlOf(image) {
        try {
          if (!image || typeof image !== 'object') return null;
          var u = null;
          try { u = image.__iosrpgmReloadUrl || null; } catch (e) { u = null; }
          if (typeof u !== 'string' || !u) {
            try { u = (typeof image.src === 'string') ? image.src : null; } catch (e) { u = null; }
          }
          if (typeof u !== 'string' || !u) return null;
          var at = u.indexOf('img/');
          if (at >= 0) u = u.slice(at);
          return u;
        } catch (e) { return null; }
      }
      // Build 145: find a registered bitmap by its URL
      // (cache keys carry a ':<hue>' suffix; bitmap _url
      // is the plain path — both are normalized before
      // comparing). Lets the draw guard recover an
      // emptied picture bitmap whose owner tag is missing
      // (F ON skips the clear-time tag) and which no live
      // set holds. Read-only; scans the registry once.
      function findBitmapByUrl(url) {
        try {
          if (typeof url !== 'string' || !url) return null;
          var norm = url;
          try { norm = decodeURIComponent(norm); } catch (e) {}
          try { norm = norm.replace(/(\.png):\d+$/, '$1'); } catch (e) {}
          for (var i = 0; i < bitmapRegistry.length; i++) {
            var b = null;
            try { b = bitmapRegistry[i].deref(); } catch (e) { b = null; }
            if (!b) continue;
            var bu = '';
            try { bu = (typeof b._url === 'string') ? b._url : ''; } catch (e) { bu = ''; }
            if (!bu) continue;
            var bn = bu;
            try { bn = decodeURIComponent(bn); } catch (e) {}
            try { bn = bn.replace(/(\.png):\d+$/, '$1'); } catch (e) {}
            if (bn === norm) return b;
          }
        } catch (e) {}
        return null;
      }
      // Build 143: log once per distinct reason AND per scene
      // (Claude: the 140 run-1 87 skips had only one surviving
      // reason line). Key = reason|scene|mapId, up to 3 lines
      // per key, 40 total. Each line names the source size,
      // whether it is a tilemap layer or a sprite bitmap, the
      // scene/map and the frame time.
      var guardSkipReasonByKey = {};
      // Build 144: the draw source's size, shared by the
      // reason line and the noOwner 0x0 split. Build 145
      // correction: a 0x0 source here is usually the DRAW
      // of a bust the sweep already emptied (the pre-clear
      // size is in the silent-empty line) — the skips are
      // the symptom of the cleared bust, not benign noise.
      function drawSourceSize(image) {
        var w = -1, h = -1;
        try {
          if (image) {
            if (typeof image.naturalWidth === 'number' && image.naturalWidth > 0) { w = image.naturalWidth; h = image.naturalHeight; }
            else if (typeof image.width === 'number') { w = image.width; h = image.height; }
          }
        } catch (e) {}
        return [w, h];
      }
      function logGuardSkipReason(reason, image) {
        try {
          var __scene = '';
          var __map = -1;
          try { __scene = currentSceneName() || ''; } catch (e) {}
          try { __map = (typeof $gameMap !== 'undefined' && $gameMap) ? $gameMap._mapId : -1; } catch (e) {}
          var __key = reason + '|' + __scene + '|' + __map;
          var __n = guardSkipReasonByKey[__key] || 0;
          if (__n >= 3 || guardSkipReasonLogs >= 40) return;
          guardSkipReasonByKey[__key] = __n + 1;
          guardSkipReasonLogs++;
          var u = '';
          try { u = image.__iosrpgmReloadUrl || image.src || ''; } catch (e) {}
          if (typeof u === 'string' && u) { var at = u.indexOf('img/'); if (at > 0) u = u.slice(at); }
          var __w = -1, __h = -1;
          try { var __sz144 = drawSourceSize(image); __w = __sz144[0]; __h = __sz144[1]; } catch (e) {}
          var __layer = 0, __sprite = 0;
          try { __layer = isTilemapLayerCanvas(image) ? 1 : 0; } catch (e) {}
          try {
            var __own = findBitmapByImage(image);
            if (__own) { var __ss = spritesetSetFresh(); __sprite = (__ss && __ss.has(__own)) ? 1 : 0; }
          } catch (e) {}
          var __t = -1;
          try { __t = Math.round(drawNow()); } catch (e) {}
          send('memory', 'guard skip reason: ' + reason + ' url=' + (u || '(no url)') + ' ' + __w + 'x' + __h + ' layer=' + __layer + ' sprite=' + __sprite + ' scene=' + (__scene || '?') + ' map=' + __map + ' t=' + __t);
        } catch (e) {}
      }
      // Build 139: is this canvas element one of the
      // current tilemap's layer canvases? A layer canvas
      // cleared to 1x1 is drawn stretched every frame
      // (transparent black = the large black voids), and
      // the guard's old 0-size test never saw it.
      function isTilemapLayerCanvas(el) {
        try {
          if (!el || typeof el !== 'object') return false;
          var tm = null;
          try { tm = currentTilemap(); } catch (e) { tm = null; }
          if (!tm) return false;
          try { if (tm._lowerBitmap && tm._lowerBitmap.__canvas === el) return true; } catch (e) {}
          try { if (tm._upperBitmap && tm._upperBitmap.__canvas === el) return true; } catch (e) {}
        } catch (e) {}
        return false;
      }
      // Build 139: recover an emptied canvas draw source.
      // A tilemap layer canvas is repainted in place
      // (refresh() clears _lastTiles, forcing a repaint on
      // the tilemap's next update — rpg_core.js). Any other
      // Bitmap's canvas re-requests the bitmap's image via
      // the same path as the image branch. Counts into
      // guardCanvasReloaded / guardCanvasSkipped.
      function reloadEmptyCanvas(canvasEl) {
        try {
          if (!canvasEl || typeof canvasEl !== 'object') return false;
          var tm = null;
          try { tm = currentTilemap(); } catch (e) { tm = null; }
          if (tm) {
            var isLayer = false;
            try { isLayer = (tm._lowerBitmap && tm._lowerBitmap.__canvas === canvasEl) || (tm._upperBitmap && tm._upperBitmap.__canvas === canvasEl); } catch (e) {}
            if (isLayer) {
              // Build 141: a repaint alone cannot heal a 1x1 layer —
              // _paintAllTiles blits onto the layer's own 1x1 context
              // (rpg_core.js bltImage), so the repaint is clipped to
              // 1x1. Restore the canvas to the layer's real size
              // first (engine _createCanvas, same element in place),
              // then repaint.
              var __lw141 = 0, __lh141 = 0;
              try {
                var __lb141 = (tm._lowerBitmap && tm._lowerBitmap.__canvas === canvasEl) ? tm._lowerBitmap : tm._upperBitmap;
                try { if (typeof tm._layerWidth === 'number' && tm._layerWidth > 1) __lw141 = tm._layerWidth; } catch (e2) {}
                try { if (typeof tm._layerHeight === 'number' && tm._layerHeight > 1) __lh141 = tm._layerHeight; } catch (e2) {}
                if ((!__lw141 || !__lh141) && tm._width && tm._tileWidth && tm._height && tm._tileHeight) {
                  try { __lw141 = (Math.ceil(tm._width / tm._tileWidth) + 1) * tm._tileWidth; } catch (e2) {}
                  try { __lh141 = (Math.ceil(tm._height / tm._tileHeight) + 1) * tm._tileHeight; } catch (e2) {}
                }
                if (__lb141 && __lw141 > 1 && __lh141 > 1 && typeof __lb141._createCanvas === 'function') __lb141._createCanvas(__lw141, __lh141);
              } catch (e) {}
              try { tm._needsRepaint = true; if (typeof tm.refresh === 'function') tm.refresh(); } catch (e) {}
              try { guardCanvasReloadedTotal++; } catch (e) {}
              try {
                if (guardSkipReasonLogs < 20) {
                  guardSkipReasonLogs++;
                  send('memory', 'drawImage guard: repainting emptied tilemap layer canvas ' + (__lw141 > 1 && __lh141 > 1 ? (__lw141 + 'x' + __lh141) : 'size-unknown'));
                }
              } catch (e) {}
              return true;
            }
          }
          var owner = null;
          try {
            var sets = [];
            try { var __ls2 = liveSetFresh(); if (__ls2) sets.push(__ls2); } catch (e) {}
            try { var __ts2 = tilemapSetFresh(); if (__ts2) sets.push(__ts2); } catch (e) {}
            try { var __ss2 = spritesetSetFresh(); if (__ss2) sets.push(__ss2); } catch (e) {}
            for (var i = 0; i < sets.length; i++) {
              var f = null;
              try {
                sets[i].forEach(function (b) {
                  try { if (!f && b && b.__canvas === canvasEl) f = b; } catch (e) {}
                });
              } catch (e) {}
              if (f) { owner = f; break; }
            }
          } catch (e) {}
          if (owner) {
            try {
              if (reRequestBitmap(owner, 'guard-canvas')) {
                guardCanvasReloadedTotal++;
                return true;
              }
            } catch (e) {}
          }
          try { guardCanvasSkippedTotal++; } catch (e) {}
          return false;
        } catch (e) { return false; }
      }
      // Build 128 fix 2: reload a bitmap that is ready but
      // empty. A poisoned bitmap (state 'loaded', isReady()
      // true, no pixels, 1x1) is never re-requested by the
      // engine — loadBitmap returns the cached object and
      // isReady() stays true — so the draw guard just skips
      // it forever (guardSkipped climbs, guardReloaded 0).
      // When the guard skips such a bitmap, re-request its
      // image into the SAME bitmap object via the engine's
      // own _requestImage (state 'requesting' -> _onLoad ->
      // decode() -> 'loaded', _renewCanvas rebuilds the
      // canvas, _setDirty refreshes the texture), so sprites
      // already holding it recover in place. Per-bitmap
      // 2 s cooldown + the per-URL clear-loop cooldown, so
      // a still-empty frame cannot spin. Only fires for an
      // owner that is ready AND empty (width<=1, or no
      // _image and no usable canvas); a legitimately-loading
      // bitmap is not ready, and a canvas-created bitmap
      // has no _url, so neither is touched. Counts into
      // imageReloadTotal (heap guardReloaded).
      // Build 139 — the build-138 guard fix. Root cause of
      // guardSkipped=7 / guardReloaded=0, verified against
      // the game's own rpg_core.js: with F ON (138
      // behaviour) every cleared bitmap is state 'purged',
      // and this function accepted only 'loaded'/'none' —
      // so a purged owner could never reload. A purged
      // bitmap IS reloadable: decode() on 'purged' calls
      // _requestImage, and _requestImage re-fetches into
      // the SAME bitmap object, so holders recover in
      // place. 'purged' is now accepted (and the isReady
      // check skipped for it — purged is never ready by
      // definition). The owner tag is also missing under F
      // (tagging is disabled when F is ON), so the owner is
      // found by identity scan when the tag is absent.
      // Every refusal now names its reason (heap
      // guardSkipWhy + first-20 log lines) instead of
      // failing silently.
      function reloadEmptyReadyBitmap(image) {
        try {
          var owner = null;
          try {
            var oRef = image.__iosrpgmOwnerRef || null;
            if (oRef && typeof oRef.deref === 'function') owner = oRef.deref();
          } catch (e) { owner = null; }
          if (!owner) { try { owner = findBitmapByImage(image); } catch (e) { owner = null; } }
          // Build 145: URL fallback — a bust cleared
          // between dialogue lines has no owner tag (F ON
          // skips the clear-time tag) and sits in no live
          // set, so the scan above misses it. The cleared
          // element still carries its reload URL (stamped
          // by the clear), and the registry still holds
          // the bitmap under that URL — find it directly.
          if (!owner) { try { owner = findBitmapByUrl(pictureReloadUrlOf(image)); } catch (e) { owner = null; } }
          if (!owner) {
            try {
              guardSkipReasons.noOwner++;
              // Build 144: count 0x0 sources separately from
              // skips with pixels (see drawSourceSize above).
              var __sz144 = drawSourceSize(image);
              if (__sz144[0] === 0 && __sz144[1] === 0) guardSkipReasons.noOwner0x0 = (guardSkipReasons.noOwner0x0 || 0) + 1;
            } catch (e) {}
            try { logGuardSkipReason('noOwner', image); } catch (e) {}
            // Build 144: stack once per distinct top-3-frame
            // signature (cap 8), with the source size, kind,
            // scene, map and time — the once-per-session stack
            // was usually a boot artefact. The line rides the
            // persistent 'evictlog' channel: the capped
            // 'memory' channel ate it in the own-route run.
            try {
              var __st144 = '';
              try { __st144 = (new Error().stack || ''); } catch (e2) {}
              var __frames144 = [];
              try {
                var __sl144 = __st144.split('\n');
                for (var __si144 = 0; __si144 < __sl144.length && __frames144.length < 6; __si144++) {
                  var __fl144 = __sl144[__si144].trim();
                  if (!__fl144 || __fl144.indexOf('Error') === 0) continue;
                  var __cut144 = __fl144.indexOf('@');
                  if (__cut144 < 0) __cut144 = __fl144.indexOf('(');
                  __frames144.push(__cut144 >= 0 ? __fl144.slice(0, __cut144).trim() : __fl144);
                }
              } catch (e2) {}
              var __sig144 = __frames144.slice(0, 3).join(' > ');
              if (__sig144 && !guardNoOwnerStackSigs[__sig144] && guardNoOwnerStackCount < 8) {
                guardNoOwnerStackSigs[__sig144] = 1;
                guardNoOwnerStackCount++;
                var __sz2 = drawSourceSize(image);
                var __kind144 = 'img';
                try { if (image && image.tagName === 'CANVAS') __kind144 = 'canvas'; else if (image && typeof image.getContext === 'function' && !image.src) __kind144 = 'canvas'; } catch (e2) {}
                var __sc144 = '', __mp144 = -1;
                try { __sc144 = currentSceneName() || ''; } catch (e2) {}
                try { __mp144 = (typeof $gameMap !== 'undefined' && $gameMap) ? $gameMap._mapId : -1; } catch (e2) {}
                send('evictlog', 'guard noOwner stack: ' + (__frames144.length ? __frames144.join(' > ') : '(no stack)') + ' size=' + __sz2[0] + 'x' + __sz2[1] + ' kind=' + __kind144 + ' scene=' + (__sc144 || '?') + ' map=' + __mp144 + ' t=' + Math.round(drawNow()));
              }
            } catch (e) {}
            return;
          }
          // Build 132: the shared empty bitmap (or any
          // never-requested bitmap) is legitimately empty —
          // never re-request it. The URL guard below already
          // skips it (no _url), this is the explicit check.
          try { if (isSharedEmptyBitmap(owner)) return; } catch (e) {}
          var url = null;
          try { url = owner._url || null; } catch (e) { url = null; }
          if (typeof url !== 'string' || !url) { try { guardSkipReasons.noUrl++; } catch (e) {} try { logGuardSkipReason('noUrl', image); } catch (e) {} return; }
          var st = null;
          try { st = owner._loadingState; } catch (e) { st = null; }
          if (st !== 'loaded' && st !== 'none' && st !== 'purged') { try { guardSkipReasons.wrongState++; } catch (e) {} try { logGuardSkipReason('wrongState:' + st, image); } catch (e) {} return; }
          var ready = false;
          try { ready = (typeof owner.isReady === 'function') ? owner.isReady() : false; } catch (e) { ready = false; }
          if (st !== 'purged' && !ready) { try { guardSkipReasons.notReady++; } catch (e) {} try { logGuardSkipReason('notReady', image); } catch (e) {} return; }
          var empty = false;
          try {
            var w = (typeof owner.width === 'number') ? owner.width : -1;
            if (w >= 0 && w <= 1) empty = true;
          } catch (e) {}
          if (!empty) {
            try {
              var hasImg = !!owner._image;
              var cv = null;
              try { cv = owner.__canvas || null; } catch (e) { cv = null; }
              if (!hasImg && !(cv && cv.width > 1)) empty = true;
            } catch (e) {}
          }
          if (!empty) { try { guardSkipReasons.notEmpty++; } catch (e) {} return; }
          var now = Date.now();
          try {
            var last = owner.__iosrpgmGuardReloadAt || 0;
            if (now - last < 2000) { try { guardSkipReasons.cooldown++; } catch (e) {} return; }
          } catch (e) {}
          try {
            var cd = clearLoopCooldownUntil[url];
            if (typeof cd === 'number' && now < cd) { try { guardSkipReasons.cooldown++; } catch (e) {} return; }
          } catch (e) {}
          try { owner.__iosrpgmGuardReloadAt = now; } catch (e) {}
          try {
            if (typeof owner._requestImage === 'function') owner._requestImage(url);
            else if (typeof owner.decode === 'function') { owner._loadingState = 'purged'; owner.decode(); }
            else { try { guardSkipReasons.noRequest++; } catch (e) {} try { logGuardSkipReason('noRequest', image); } catch (e) {} return; }
          } catch (e) { try { guardSkipReasons.noRequest++; } catch (e) {} return; }
          try { imageReloadTotal++; } catch (e) {}
          // Build 145: a re-requested picture bitmap is a
          // recovered bust (see bustReloadedTotal). The
          // re-request goes through the engine's own
          // _requestImage, whose _onLoad / _callLoadListeners
          // refresh the holding sprite's texture in place.
          try { if (typeof url === 'string' && url.indexOf('img/pictures/') >= 0) bustReloadedTotal++; } catch (e) {}
          try {
            if (guardReloadLogCount < 20) {
              guardReloadLogCount++;
              send('memory', 'drawImage guard: reloading empty-ready bitmap ' + url + ' state=' + st);
            }
          } catch (e) {}
          try { touchRegistryBitmap(owner); } catch (e) {}
        } catch (e) {}
      }
      // Build 129 fix 3: re-request a cleared bitmap's image
      // into the SAME bitmap object, via the engine's own
      // _requestImage (state 'requesting' -> _onLoad ->
      // decode() -> 'loaded'; decode() rebuilds the
      // BaseTexture from the new image when the bitmap has
      // no canvas yet, and _callLoadListeners refreshes the
      // holding sprite's texture). Same guards as the build-
      // 128 guard reload: URL present, state 'loaded' (a
      // 'purged' bitmap re-requests via the engine, a
      // 'requesting' one is already loading), 2 s per-bitmap
      // cooldown + per-URL clear-loop cooldown, so a still-
      // empty frame cannot spin. Counts into
      // imageReloadTotal (heap guardReloaded), first 20
      // logged. Used by the clear-time recovery in
      // clearImageAndCanvas; the draw-guard reload
      // (reloadEmptyReadyBitmap) keeps its own element-based
      // path and shares the cooldown stamp.
      function reRequestBitmap(bm, reason) {
        try {
          if (!bm) return false;
          // Build 132: never re-request the shared empty
          // bitmap (or any never-requested bitmap). The URL
          // guard below already skips it (no _url).
          try { if (isSharedEmptyBitmap(bm)) return false; } catch (e) {}
          var url = null;
          try { url = bm._url || null; } catch (e) { url = null; }
          if (typeof url !== 'string' || !url) return false;
          var st = null;
          try { st = bm._loadingState; } catch (e) { st = null; }
          if (st !== 'loaded') return false;
          var now = Date.now();
          try {
            var last = bm.__iosrpgmGuardReloadAt || 0;
            if (now - last < 2000) return false;
          } catch (e) {}
          try {
            var cd = clearLoopCooldownUntil[url];
            if (typeof cd === 'number' && now < cd) return false;
          } catch (e) {}
          try { bm.__iosrpgmGuardReloadAt = now; } catch (e) {}
          try {
            if (typeof bm._requestImage === 'function') bm._requestImage(url);
            else return false;
          } catch (e) { return false; }
          try { imageReloadTotal++; } catch (e) {}
          // Build 145: a re-requested picture bitmap is a
          // recovered bust (see bustReloadedTotal).
          try { if (typeof url === 'string' && url.indexOf('img/pictures/') >= 0) bustReloadedTotal++; } catch (e) {}
          try {
            if (guardReloadLogCount < 20) {
              guardReloadLogCount++;
              send('memory', 'clear: re-requesting live bitmap ' + url + ' (' + (reason || '') + ')');
            }
          } catch (e) {}
          try { touchRegistryBitmap(bm); } catch (e) {}
          return true;
        } catch (e) { return false; }
      }
      var drawImageGuardInstalled = false;
      (function installDrawImageGuard() {
        try {
          if (drawImageGuardInstalled) return;
          var C = (typeof window.CanvasRenderingContext2D !== 'undefined') ? window.CanvasRenderingContext2D : null;
          if (!C || !C.prototype || typeof C.prototype.drawImage !== 'function') return;
          if (C.prototype.drawImage.__iosrpgmDrawImageGuard) { drawImageGuardInstalled = true; return; }
          drawImageGuardInstalled = true;
          var origDrawImage = C.prototype.drawImage;
          var guarded = function (image) {
            // Build 109: draw-source count (renderer drawImage
            // vs blt) + presented ring for sequence elements.
            try {
              drawImgCallsTotal++;
              if (image && typeof image === 'object') {
                var drawUrl = null;
                try { drawUrl = image.__iosrpgmReloadUrl || null; } catch (e) { drawUrl = null; }
                if (typeof drawUrl !== 'string' || !drawUrl) {
                  try { drawUrl = (typeof image.src === 'string') ? image.src : null; } catch (e) { drawUrl = null; }
                }
                if (typeof drawUrl === 'string' && drawUrl) {
                  var dAt = drawUrl.indexOf('img/');
                  if (dAt > 0) drawUrl = drawUrl.slice(dAt);
                  if (isSeqUrl(drawUrl)) {
                    drawImgSeqTotal++;
                    var dParsed = parseSequenceUrl(drawUrl);
                    if (dParsed) {
                      var ownerMatch = '?';
                      try {
                        var oRef = image.__iosrpgmOwnerRef || null;
                        if (oRef && typeof oRef.deref === 'function') {
                          var oBm = oRef.deref();
                          ownerMatch = !oBm ? '?' : ((oBm._image === image) ? '1' : '0');
                        }
                      } catch (e) { ownerMatch = '?'; }
                      notePresented(dParsed.num, !!image.complete,
                        (typeof image.naturalWidth === 'number' ? image.naturalWidth : -1),
                        ownerMatch);
                    }
                  }
                }
              }
            } catch (e) {}
            try {
              // Build 103 A — stamp the drawn element (Image or
              // canvas) so the eviction can pin recently-drawn
              // frames. Stamped on the ELEMENT (identity-correct
              // even when elements are pooled), before the skip
              // checks — a skipped draw still stamps, so a
              // re-fetched element is pinned once it loads. One
              // property write + one queue push per draw.
              try {
                if (image && typeof image === 'object' && !bisectPass) {
                  image.__iosrpgmDrawnAt = drawNow();
                  noteDrawnElement(image);
                  // Build 134: refresh the recently-drawn
                  // working-set entry (see noteRecentDraw).
                  try { noteRecentDraw(image); } catch (e) {}
                  // Build 106: a drawn element tagged with a
                  // sequence-frame reload URL is a presentation
                  // signal — stream ahead (throttled inside).
                  try {
                    var rurl = image.__iosrpgmReloadUrl;
                    if (typeof rurl === 'string' && rurl) maybeLookahead(rurl, 'present');
                    else if (typeof image.src === 'string' && image.src) {
                      // Build 107: a drawn sequence frame is a
                      // presentation signal even when it was
                      // never cleared (no reload tag). The
                      // element src is absolute; normalize to
                      // the relative img/ path the load hooks
                      // use so prefixes match.
                      var srcPath = image.src;
                      var imgAt = srcPath.indexOf('img/');
                      if (imgAt > 0) srcPath = srcPath.slice(imgAt);
                      if (srcPath.indexOf('Special__actionSeq') !== -1) maybeLookahead(srcPath, 'present');
                    }
                  } catch (e) {}
                }
              } catch (e) {}
              if (image && guardActive) {
                if (typeof image.naturalWidth === 'number') {
                  if (image.naturalWidth === 0) {
                    try { drawImageGuardSkippedTotal++; } catch (e) {}
                    try {
                      var skipUrl = image.__iosrpgmReloadUrl;
                      if (typeof skipUrl !== 'string' || !skipUrl) skipUrl = image.src;
                      if (typeof skipUrl === 'string' && skipUrl) {
                        var imgAt2 = skipUrl.indexOf('img/');
                        if (imgAt2 > 0) skipUrl = skipUrl.slice(imgAt2);
                        var skipParsed = parseSequenceUrl(skipUrl);
                        if (skipParsed) guardSkipFrame = skipParsed.num;
                        if (guardSkipUrlLogs < 20) {
                          guardSkipUrlLogs++;
                          send('memory', 'guard skip #' + guardSkipUrlLogs + ' url=' + skipUrl);
                        }
                      }
                    } catch (e) {}
                    try { maybeReloadClearedImage(image); } catch (e) {}
                    // Build 128 fix 2: if the skipped element
                    // belongs to a bitmap that is ready but
                    // empty, re-request its image in place.
                    try { reloadEmptyReadyBitmap(image); } catch (e) {}
                    return;
                  }
                } else if (typeof image.width === 'number' && typeof image.height === 'number') {
                  // Build 139: a 1x1 canvas is also empty when
                  // it is a tilemap layer canvas (cleared to
                  // 1x1 by clearImageAndCanvas, then drawn
                  // stretched = transparent black). Any other
                  // 1x1 canvas is left alone (the shared empty
                  // bitmap's canvas is legitimately tiny).
                  var __isLayer = false;
                  try { __isLayer = isTilemapLayerCanvas(image); } catch (e) {}
                  if (image.width === 0 || image.height === 0 ||
                      (image.width <= 1 && image.height <= 1 && __isLayer)) {
                    try { drawImageGuardSkippedTotal++; } catch (e) {}
                    try {
                      if (guardSkipUrlLogs < 20) {
                        guardSkipUrlLogs++;
                        var skipUrl2 = image.__iosrpgmReloadUrl || image.src || '(no url)';
                        send('memory', 'guard skip #' + guardSkipUrlLogs + ' url=' + skipUrl2 + (__isLayer ? ' tilemap-layer-canvas' : ''));
                      }
                    } catch (e) {}
                    // Build 139: a canvas source can recover
                    // too — repaint an emptied tilemap layer,
                    // or re-request a Bitmap's image in place.
                    try { reloadEmptyCanvas(image); } catch (e) {}
                    return;
                  }
                }
              }
            } catch (e) {}
            return origDrawImage.apply(this, arguments);
          };
          try { guarded.__iosrpgmDrawImageGuard = true; } catch (e) {}
          C.prototype.drawImage = guarded;
        } catch (e) {}
      })();
      window.__iosrpgmDrawImageGuardStats = function () {
        try { return JSON.stringify({ skipped: drawImageGuardSkippedTotal, reloaded: imageReloadTotal, installed: drawImageGuardInstalled }); } catch (e) { return null; }
      };

      // Cache stats for the heap poll (and the sweep log):
      // { items, pixels, reserved } — or null when the engine
      // has no image cache yet. Reads only, never mutates.
      // Build 51 — what `pixels` actually is, verified: the sum
      // of bitmap.width*height over EVERY item in
      // `_imageCache._items` — one entry per unique file+hue,
      // reserved or not (an unloaded bitmap is 0x0, so it adds
      // nothing). It is NOMINAL decoded size, not RAM: the
      // browser decodes images lazily and can purge decoded
      // data, and MV's own 10M-pixel cache limit exempts
      // reserved bitmaps — which is why the sum can read
      // 4,278,391,044 (≈17 GB nominal at 4 bytes/px) on a phone
      // that holds far less, while the process keeps running.
      // The 2026-12-08 reading that prompted this note is
      // therefore not a measurement error and not 17 GB of live
      // memory — it is 3,453 cached bitmaps' nominal size. The
      // display label is `nominalPx` so the OOM diagnostics are
      // never read as memory; the JSON field stays `pixels` (the
      // Swift heap poll reads it by that name).
      window.__iosrpgmCacheStats = function () {
        try {
          var im = (typeof window.ImageManager !== 'undefined') ? window.ImageManager : null;
          if (!im) return null;
          var cache = im._imageCache || im._cache || null;
          if (!cache) return null;
          var items = cache._items || null;
          if (!items) {
            if (typeof Map !== 'undefined' && cache instanceof Map) {
              return JSON.stringify({ items: cache.size, pixels: 0, reserved: 0 });
            }
            var n0 = 0;
            for (var k0 in cache) { n0++; }
            return JSON.stringify({ items: n0, pixels: 0, reserved: 0 });
          }
          var n = 0, px = 0, res = 0;
          for (var k in items) {
            var it = items[k];
            if (!it) continue;
            n++;
            var b = it.bitmap || null;
            if (b && typeof b.width === 'number' && typeof b.height === 'number') {
              px += b.width * b.height;
            }
            if (it.reservationId) res++;
          }
          return JSON.stringify({ items: n, pixels: px, reserved: res });
        } catch (e) { return null; }
      };

      // Reservation tracking: reservationId -> { files: [key],
      // firstSeen }. file key = folder + '\n' + filename, the
      // same pair reserveBitmap and loadBitmap both receive.
      // lastLoad maps file key -> Date.now() of its last load.
      var reservations = {};
      var lastLoad = {};
      var sweepInstalled = false;
      var sweepTries = 0;

      function fileKey(folder, filename) {
        return String(folder || '') + '\n' + String(filename || '');
      }

      // Build 146: missing-asset substitution. The injected
      // window.__iosrpgmMissingPictures array (display paths,
      // "img/pictures/Foo") is the Health check's full missing
      // list, injected at document start before this script.
      // A loadBitmap for a missing name never attempts the
      // load: the caller gets the engine's shared empty bitmap
      // (the same object loadEmptyBitmap() returns for a blank
      // slot) and one evictlog line names the substitution.
      // The lookup is built lazily on first use; an absent or
      // empty set means "nothing known missing" — every load
      // passes through, exactly as before.
      var missingPictureSet146 = null;
      var missingPictureLogged146 = {};
      function missingPictureDisplayPath146(folder, filename) {
        var f = String(folder || '');
        if (f && f.charAt(f.length - 1) !== '/') f += '/';
        return f + String(filename || '');
      }
      function isMissingPicture146(folder, filename) {
        try {
          if (!filename) return false;
          if (missingPictureSet146 === null) {
            missingPictureSet146 = {};
            var arr = null;
            try { arr = window.__iosrpgmMissingPictures; } catch (e) {}
            if (arr && arr.length) {
              for (var i = 0; i < arr.length; i++) {
                try { missingPictureSet146[String(arr[i])] = true; } catch (e) {}
              }
            }
          }
          return !!missingPictureSet146[missingPictureDisplayPath146(folder, filename)];
        } catch (e) { return false; }
      }

      function cacheStatsText() {
        try {
          var s = window.__iosrpgmCacheStats();
          if (!s) return 'cache=?';
          var o = JSON.parse(s);
          return 'cache items=' + o.items + ' nominalPx=' + o.pixels + ' reserved=' + o.reserved;
        } catch (e) { return 'cache=?'; }
      }

      function cacheNumbers() {
        try {
          var s = window.__iosrpgmCacheStats();
          if (!s) return null;
          return JSON.parse(s);
        } catch (e) { return null; }
      }

      // Build 63 — actually release the memory on eviction.
      // MV's Bitmap has no destroy(), so this shim does it:
      // for an evicted bitmap, destroy its Pixi BaseTexture
      // (BaseTexture.destroy() sets source=null and emits
      // 'dispose', which the TextureManager handles by
      // destroying the GL texture and removing the texture
      // from _managedTextures — verified in the game's own
      // pixi.js, BaseTexture.destroy at line 24832 and
      // dispose at 24862) and clear its canvas and Image src
      // so the decoded pixels are freed. Guarded by the
      // verified Pixi rule: destroy ONLY when the texture has
      // not been BOUND (drawn) for more than
      // DESTROY_IDLE_FRAMES. A texture being drawn has
      // `touched` refreshed on every bind
      // (WebGLRenderer.bindTexture), so it is never destroyed.
      // Reads `__baseTexture` directly — NEVER the
      // `_baseTexture` getter, which would CREATE a
      // BaseTexture for a bitmap that has none. If the GC
      // count or the touched stamp cannot be read, fail
      // closed (do not destroy). Never throws.
      //
      // Build 64 — the build 63 destroy NEVER fired on
      // device (texDestroyed = 0 in all 8 occurrences in the
      // 2026-12-09 09:57 PST session; sync eviction fired
      // ~48 times, 0 textures each time), for two reasons
      // verified from this function: (1) it returned false
      // without clearing ANYTHING when the bitmap had no
      // BaseTexture — but an MV Bitmap's canvas exists from
      // construction and holds decoded pixels whether or not
      // a BaseTexture was ever created, and in a ~270/s burst
      // most evicted bitmaps were never drawn; (2) the guard
      // was 600 frames (10 s) — a frame drawn 1 s ago was
      // protected for 10 s, so even bitmaps WITH a BaseTexture
      // were almost never destroyed while the sequence played.
      // So: the threshold is now 120 frames (2 s) — a frame
      // not drawn for 2 s in a 60fps game is not in the
      // working set; the current frame is drawn every frame
      // so its `touched` is always current and the guard
      // still protects it. And a bitmap with NO BaseTexture
      // now gets its canvas cleared to 1x1 and its Image src
      // cleared anyway, counted separately as a freed canvas
      // (canvasFreedTotal) — NOT in texDestroyed, so the log
      // can tell "textures destroyed" from "canvases freed".
      // Safety for the no-BaseTexture path: eviction already
      // picks the OLDEST entries by cache `touch`, and a
      // bitmap that was never drawn has no live texture
      // binding, so no live sprite is currently drawing it.
      // The only risk is a sprite about to draw it for the
      // first time; that bitmap was requested (touch
      // refreshed) within the last frame or two, so it is the
      // NEWEST entry, not the oldest, and the oldest-first
      // eviction will not pick it. A bitmap whose BaseTexture
      // is FRESH (touched within the 120-frame threshold) is
      // NEVER cleared — that is a live sprite's texture
      // source. Returns 'texture' when a BaseTexture was
      // destroyed, 'canvas' when there was no BaseTexture but
      // a canvas or Image was freed, 'image' when the Image
      // was cleared on the Canvas path (build 65), false when
      // nothing was freed.
      //
      // Build 65 — Canvas-aware eviction. The renderer is
      // definitively CANVAS on device (build 64 diagnostic:
      // renderer=canvas texGC=no texMgr=no), so the WebGL
      // destroy path can never fire, and a decoded never-
      // drawn bitmap HAS a __baseTexture (decode() creates it
      // from the Image, no canvas) — so build 64 Fix 1 never
      // fired either. On Canvas the decoded pixels live ONLY
      // in the Bitmap's _image. So destroyBitmap now takes
      // (bm, liveSet, canvasMode): canvasMode is chosen once
      // per eviction by whether textureGC.count is readable.
      // On WebGL (canvasMode false) the path is exactly build
      // 64: 120-frame touched guard for bitmaps WITH a
      // BaseTexture, canvas+Image clear for bitmaps WITHOUT
      // one. On Canvas (canvasMode true) the live set — walked
      // once per eviction by __iosrpgmLiveBitmaps — is the
      // ONLY guard (there is no `touched` to read): a bitmap
      // in the live set is skipped (counted in
      // sweepLiveSkipped); a null live set means NO clearing
      // at all in that eviction (fail closed); anything else
      // gets its Image src cleared (+ canvas to 1x1 when one
      // exists), counted as images freed ('image') when it
      // HAD a BaseTexture or canvases freed ('canvas') when
      // it had none — never in texDestroyed. A bitmap whose
      // BaseTexture is FRESH is still protected on WebGL by
      // the touched guard; on Canvas a live bitmap is
      // protected by the live set. Never throws.
      var DESTROY_IDLE_FRAMES = 120;
      var destroyedTotal = 0;
      var canvasFreedTotal = 0;
      var imagesFreedTotal = 0;
      var sweepDestroyed = 0;
      var sweepCanvasFreed = 0;
      var sweepImagesFreed = 0;
      var sweepLiveSkipped = 0;
      var sweepLiveCount = 0;
      // Build 68 — freeing-health counters (diagnostic only,
      // no behaviour change): cumulative evictions, and the
      // live-sprite walk outcome counts. The walk is the
      // guard for the Canvas eviction path, and the build
      // 65 session proved the freeing can STOP for ~6
      // minutes (imagesFreed froze at 6530) with no log
      // line saying why — these counters are the evidence
      // the next crash needs. walkOk counts walks that
      // returned a live Set; walkNull counts walks that
      // returned null because there was no SceneManager or
      // no scene; walkThrow counts walks that returned null
      // because the walk itself threw; walkLastFail is the
      // reason of the LAST failure ('none' | 'no-scene' |
      // 'throw') and is NOT reset by a later success, so
      // the counts tell whether the walk recovered.
      var evictedTotal = 0;
      var walkOkTotal = 0;
      var walkNullTotal = 0;
      var walkThrowTotal = 0;
      var walkLastFail = 'none';

      // Build 71 — the extra counters Claude asked for (Part
      // 1a, OOM answers Q1): the numbers that distinguish the
      // four freeze causes. (1) Sweep liveness: sweepTick
      // increments on EVERY 5 s sweep (even one that evicts
      // nothing), sweepLastStart / sweepLastEnd bracket the
      // last sweep in Date.now() ms, and sweepBusy is 1 while
      // a sweep is running (set with try/finally, so a sweep
      // that throws still clears it). A dead timer shows as
      // a frozen tick + a growing age; a stuck sweep shows as
      // busy=1 with an old start. (2) Caught exceptions: the
      // eviction/clearing path's catches were silent — a
      // throw inside evictToCap / destroyBitmap / sweep /
      // maybeEvictSync aborted the whole eviction and left no
      // trace. evictCaughtTotal counts them, evictCaughtLast
      // keeps the last message (sanitised to one token, so
      // the health line stays space-separated). (3) The
      // WeakRef registry (below): EVERY Bitmap created, cache
      // or not. (4) healthSeq: a unique sequence number in
      // each __iosrpgmPixiStores() read, so the health line
      // is never identical to the last one and the logger
      // cannot dedupe it.
      var sweepTick = 0;
      var sweepLastStart = 0;
      var sweepLastEnd = 0;
      var sweepBusy = false;
      var evictCaughtTotal = 0;
      var evictCaughtLast = 'none';

      // Build 96 — per-deleter freeing counters (diagnostic
      // only, no behaviour change): how many bitmaps the
      // registry path cleared (regFreedTotal) and how many
      // cache entries it deleted (regEvictedTotal), and how
      // many bitmaps the _truncateCache hook cleared
      // (truncateFreedTotal). imagesFreedTotal (Canvas path)
      // is the TOTAL across all three deleters — the cache
      // path's share is imagesFreedTotal minus these two —
      // so the three numbers together say which deleter was
      // active. sweepRegFreed / sweepRegEvicted are the
      // per-eviction (single sweep/sync) counts for the
      // registry path, reset at the start of
      // evictRegistryToCap like sweepDestroyed et al. are
      // reset in evictToCap.
      var regFreedTotal = 0;
      var regEvictedTotal = 0;
      var truncateFreedTotal = 0;
      var sweepRegFreed = 0;
      var sweepRegEvicted = 0;
      var healthSeq = 0;

      // Count an exception caught in the eviction/clearing
      // path, with the last message. `where` names the
      // function whose catch fired. The message is
      // sanitised to a single token (spaces -> '_',
      // truncated to ~120 chars) so it survives the
      // space-separated health line. Never throws.
      function noteEvictCaught(where, e) {
        try {
          evictCaughtTotal++;
          var m = '';
          try { m = String(e && e.message ? e.message : e); } catch (e2) { m = '?'; }
          m = m.replace(/\s+/g, '_').slice(0, 120);
          evictCaughtLast = String(where) + ':' + m;
        } catch (e3) {}
      }

      // Build 71 — WeakRef registry of EVERY Bitmap created
      // (cache or not). Claude's Q1: the missing ground
      // truth — whether bitmaps are created outside the
      // ImageCache and never counted or evicted (the bypass
      // case). Registered at creation: the Bitmap
      // constructor wrapper (catches `new Bitmap()` — the
      // path Bitmap.load() takes, which bypasses the
      // ImageCache) and the reserve/load hooks (which
      // register the returned bitmap). Stores WeakRefs only,
      // so the registry itself never keeps a bitmap alive.
      // A bitmap counts as "holding data" at report time
      // when its _image.src is non-empty or its __canvas is
      // wider than 1 px (a freed bitmap has src cleared and
      // canvas 1x1, so it reads as not holding data). Dead
      // WeakRefs are pruned in the sweep (and when the
      // array grows past 20,000 entries, so the registry
      // itself stays bounded). Bitmaps only: the engine's
      // decoded-image unit — a Bitmap's _image IS the
      // pixels, and standalone `new Image()` elements are
      // not part of the MV image pipeline. A bitmap is
      // tagged __iosrpgmReg when first registered, so a
      // bitmap that arrives through BOTH the constructor
      // and a hook is counted once. Guarded by WeakRef
      // support; when WeakRef is unavailable the registry
      // stays empty and reports regSupported=no. Never
      // throws.
      var registrySupported = (typeof WeakRef !== 'undefined');
      var bitmapRegistry = [];
      // Build 133: bitmaps first registered since the last
      // __iosrpgmPixiStores read (the heap line's delta).
      // registerBitmap tags each bitmap once, so this counts
      // distinct Bitmap objects first seen, not cache hits
      // (a bitmap re-returned by a hook is already tagged).
      // Bitmaps created before this script installed are
      // counted once at first sight — a bounded startup
      // artifact, not a leak.
      var bitmapsCreatedSinceLast = 0;
      function registerBitmap(bm) {
        try {
          if (!registrySupported || !bm || typeof bm !== 'object') return;
          try { if (bm.__iosrpgmReg) return; } catch (e) {}
          try { bm.__iosrpgmReg = 1; } catch (e) {}
          try { bitmapsCreatedSinceLast++; } catch (e) {}
          bitmapRegistry.push(new WeakRef(bm));
          // Build 96: stamp the first-registration touch
          // (the hooks refresh it on every later return).
          try { touchRegistryBitmap(bm); } catch (e) {}
          // Build 106: a sequence-frame URL seen here proves
          // the frame exists for lookahead targeting.
          try { if (typeof bm._url === 'string') noteKnownFrameUrl(bm._url, bm); } catch (e) {}
          if (bitmapRegistry.length > 20000) pruneRegistry();
        } catch (e) {}
      }
      function pruneRegistry() {
        try {
          var alive = [];
          for (var i = 0; i < bitmapRegistry.length; i++) {
            var b = null;
            try { b = bitmapRegistry[i].deref(); } catch (e) { b = null; }
            if (b) alive.push(bitmapRegistry[i]);
          }
          bitmapRegistry = alive;
        } catch (e) {}
      }
      // Build 107: last computed registry px, so a hook load
      // can tell the registry is over cap without a full scan
      // on every load (updated by every registryStats read).
      var lastKnownRegPx = 0;
      // Returns { count, px }: count = WeakRefs still alive,
      // px = total nominal px of those still "holding data".
      // Reads only, never mutates.
      function registryStats() {
        var count = 0, px = 0;
        try {
          for (var i = 0; i < bitmapRegistry.length; i++) {
            var b = null;
            try { b = bitmapRegistry[i].deref(); } catch (e) { b = null; }
            if (!b) continue;
            count++;
            var holding = false, w = 0, h = 0;
            try { if (b._image && b._image.src) holding = true; } catch (e) {}
            try { if (b.__canvas && typeof b.__canvas.width === 'number' && b.__canvas.width > 1) holding = true; } catch (e) {}
            if (holding) {
              try { w = (typeof b.width === 'number') ? b.width : 0; h = (typeof b.height === 'number') ? b.height : 0; } catch (e) {}
              px += w * h;
            }
          }
        } catch (e) {}
        try { lastKnownRegPx = px; } catch (e) {}
        return { count: count, px: px };
      }

      // Build 96 — last-load touch per registry bitmap, for
      // the registry eviction's oldest-first victim order.
      // A WeakMap keyed by bitmap -> Date.now() of its last
      // return from a reserve/load hook (or its registration
      // time when it never passed through a hook again):
      // WeakMap entries do not keep bitmaps alive, so the
      // tracking itself can never retain one. registerBitmap
      // stamps the touch on first registration; the
      // reserve/load hooks refresh it on every return, so a
      // bitmap re-loaded (cache hit) ages from its latest
      // load, like the engine cache's `touch`. A bitmap
      // whose touch is missing reads 0 (oldest) — the safe
      // direction, and Array.sort is stable, so ties keep
      // registry (creation) order. Guarded by WeakMap
      // support; when unavailable every touch reads 0 and
      // victims fall back to creation order. Never throws.
      var registryTouchSupported = (typeof WeakMap !== 'undefined');
      var registryTouch = registryTouchSupported ? new WeakMap() : null;
      function touchRegistryBitmap(bm) {
        try { if (registryTouch && bm && typeof bm === 'object') registryTouch.set(bm, Date.now()); } catch (e) {}
      }
      function registryTouchOf(bm) {
        try {
          if (registryTouch && bm && typeof bm === 'object') {
            var t = registryTouch.get(bm);
            if (typeof t === 'number') return t;
          }
        } catch (e) {}
        return 0;
      }

      // Build 145: bust protection in the sweep. The
      // build-144 log proved the registry sweep clears
      // dialogue bust bitmaps between lines: no
      // Sprite_Picture references the bitmap at that
      // instant (live=0) even though it was drawn within
      // the last 10 s and is about to be re-shown. The
      // canvas is emptied in place, the next show reuses
      // the cached emptied object, and the guard cannot
      // repair it (owner=unknown) — the draw is skipped
      // and the bust reads chopped. A bitmap is NEVER a
      // sweep victim when it was drawn in the last ~60 s
      // (BUST_DRAWN_WINDOW_MS, on the drawNow clock — the
      // same clock as the __iosrpgmDrawnAt /
      // __iosrpgmPresentedAt stamps), when it was loaded
      // < ~30 s ago (BUST_LOADED_WINDOW_MS, stamped as
      // __iosrpgmLoadedAt by the load/reserve wraps — a
      // dedicated stamp, not the registry touch, which is
      // refreshed at registration too), or when it is a
      // picture bitmap named by the game (see
      // pictureSetFresh). Only these classes are
      // protected; genuinely stale bitmaps are still
      // freed. Every call site is try/caught by the
      // caller, and every helper here never throws, so a
      // missing signal degrades to "not protected"
      // instead of breaking an eviction.
      var BUST_DRAWN_WINDOW_MS = 60000;
      var BUST_LOADED_WINDOW_MS = 30000;
      function drawnMsAgoOf(bm) {
        try {
          if (!bm || typeof bm !== 'object') return -1;
          var now = drawNow();
          var el = null;
          try { el = bm._image || bm.__canvas || null; } catch (e) { el = null; }
          if (el && typeof el.__iosrpgmDrawnAt === 'number') {
            var a = now - el.__iosrpgmDrawnAt;
            if (a >= 0) return a;
          }
          var pa = null;
          try { pa = presentedAtOf(bm); } catch (e) { pa = null; }
          if (typeof pa === 'number') {
            var b = now - pa;
            if (b >= 0) return b;
          }
        } catch (e) {}
        return -1;
      }
      function loadedMsAgoOf(bm) {
        try {
          if (!bm || typeof bm !== 'object') return -1;
          var at = bm.__iosrpgmLoadedAt;
          if (typeof at !== 'number') return -1;
          var age = Date.now() - at;
          return (age >= 0) ? age : -1;
        } catch (e) { return -1; }
      }
      function isBustProtected(bm) {
        try {
          if (!bm || typeof bm !== 'object') return false;
          // Build 151: a picture bitmap is NEVER evicted, on
          // any path — a dialogue bust is shown, hidden
          // between lines, and re-shown after a gap longer
          // than the drawn/loaded windows, so the windows
          // alone do not protect it (build 150 run: four
          // busts cleared by the registry sweep, then their
          // draws skipped as noOwner 0x0). Pictures are 13
          // bitmaps / 14 MB against ~1.3 G px of registry,
          // so the cost is negligible and bounded.
          var __u151 = '';
          try { __u151 = (typeof bm._url === 'string') ? bm._url : ''; } catch (e) { __u151 = ''; }
          if (__u151 && __u151.indexOf('img/pictures/') >= 0) return true;
          var d = -1;
          try { d = drawnMsAgoOf(bm); } catch (e) { d = -1; }
          if (d >= 0 && d < BUST_DRAWN_WINDOW_MS) return true;
          var l = -1;
          try { l = loadedMsAgoOf(bm); } catch (e) { l = -1; }
          if (l >= 0 && l < BUST_LOADED_WINDOW_MS) return true;
          var ps = null;
          try { ps = pictureSetFresh(); } catch (e) { ps = null; }
          if (ps && ps.has(bm)) return true;
        } catch (e) {}
        return false;
      }

      // Short registry stats text for the sweep/sync log
      // lines (build 96): the "after" reading, paired with
      // the pre-eviction regPx the caller captured.
      function registryStatsText() {
        try {
          var rs = registryStats();
          return 'registry count=' + rs.count + ' regPx=' + rs.px;
        } catch (e) { return 'registry=?'; }
      }

      // Build 135 (Claude test 1, build-138 handoff): WHO
      // holds the 2.5–3.1 G px. One registry pass, reported
      // on every heap line as regBreakdown: by folder (px
      // and count, top 8 by px, rest folded into other) and
      // by eligibility class (first match wins):
      //   live — in the live set (currently displayed);
      //   hot — a cache key in the hot set (reused UI);
      //   pinned — drawn within the last 300 ms / PinUntil;
      //   lookahead — a lookahead reservation holds it
      //     (reservationId '__iosrpgmLA:*', or the URL is
      //     in lookaheadReservations);
      //   reserved — a cache entry holds a reservationId
      //     (engine/Drill reserve preloads included);
      //   drill — an action-sequence URL held outside the
      //     cache (Drill decorator/preload arrays keep the
      //     Bitmap objects directly — no cache entry, no
      //     reservation, which is exactly why the build-96
      //     cap could not find victims);
      //   old — holding data but in none of the above
      //     (unclassified, aged out of every exemption).
      // Folder comes from bm._url ('img/<folder>/...'):
      // no URL (canvas-only bitmap) reads as 'canvas',
      // anything else without an img/ prefix as 'other'.
      // Read-only; one registry pass plus the 1 s-cached
      // live/tilemap walks and a cache-items scan (the
      // cache is ~40–120 items, the registry ~4 k).
      // Never throws.
      function registryBreakdown() {
        try {
          var folders = {};
          var classes = { live: 0, hot: 0, pinned: 0, lookahead: 0, reserved: 0, drill: 0, old: 0 };
          var classPx = { live: 0, hot: 0, pinned: 0, lookahead: 0, reserved: 0, drill: 0, old: 0 };
          var canvasMode = false;
          try { canvasMode = !isTextureGCReadable(); } catch (e) {}
          var liveSet = null;
          if (canvasMode) { try { liveSet = liveSetFresh(); } catch (e) { liveSet = null; } }
          var now = 0;
          try { now = drawNow(); } catch (e) { now = Date.now(); }
          // Bitmap -> cache keys + reservation flags, from
          // one scan of the engine cache items (Map or
          // plain object, MV _items or MZ Map).
          var keyMap = null;
          try {
            if (typeof Map !== 'undefined') keyMap = new Map();
          } catch (e) { keyMap = null; }
          try {
            var im135 = (typeof window.ImageManager !== 'undefined') ? window.ImageManager : null;
            var cache135 = im135 ? (im135._imageCache || im135._cache || null) : null;
            var items135 = cache135 ? (cache135._items || null) : null;
            var putKey = function (k, b, rid) {
              try {
                if (!b || typeof b !== 'object' || !keyMap) return;
                var rec = keyMap.get(b);
                if (!rec) { rec = { keys: [], reserved: false, la: false }; keyMap.set(b, rec); }
                rec.keys.push(k);
                if (rid) {
                  rec.reserved = true;
                  if (typeof rid === 'string' && rid.indexOf('__iosrpgmLA:') === 0) rec.la = true;
                }
              } catch (e) {}
            };
            if (items135) {
              if (typeof Map !== 'undefined' && items135 instanceof Map) {
                items135.forEach(function (it, k) {
                  try { var b = (it && it.bitmap) ? it.bitmap : it; putKey(k, b, it ? it.reservationId : null); } catch (e) {}
                });
              } else {
                for (var k135 in items135) {
                  try { var it2 = items135[k135]; var b2 = (it2 && it2.bitmap) ? it2.bitmap : null; putKey(k135, b2, it2 ? it2.reservationId : null); } catch (e) {}
                }
              }
            }
          } catch (e) {}
          for (var i = 0; i < bitmapRegistry.length; i++) {
            var b = null;
            try { b = bitmapRegistry[i].deref(); } catch (e) { b = null; }
            if (!b) continue;
            var holding = false;
            try { if (b._image && b._image.src) holding = true; } catch (e) {}
            try { if (b.__canvas && typeof b.__canvas.width === 'number' && b.__canvas.width > 1) holding = true; } catch (e) {}
            if (!holding) continue;
            var px = 0;
            try { px = (typeof b.width === 'number' && typeof b.height === 'number') ? b.width * b.height : 0; } catch (e) { px = 0; }
            var url = '';
            try { url = (typeof b._url === 'string') ? b._url : ''; } catch (e) {}
            // Folder.
            var folder = 'other';
            try {
              if (!url) folder = 'canvas';
              else {
                var du = url;
                try { du = decodeURIComponent(du); } catch (e) {}
                var m = /img\/([^\/]+)\//.exec(du);
                if (m) folder = m[1];
              }
            } catch (e) {}
            var f = folders[folder];
            if (!f) { f = { n: 0, px: 0 }; folders[folder] = f; }
            f.n++; f.px += px;
            // Eligibility class, first match wins.
            var cls = 'old';
            var rec = null;
            try { rec = keyMap ? keyMap.get(b) : null; } catch (e) { rec = null; }
            if (liveSet && liveSet.has(b)) cls = 'live';
            else if (rec && rec.keys.length) {
              var isHot = false;
              for (var hi = 0; hi < rec.keys.length; hi++) { if (hotSet[rec.keys[hi]]) { isHot = true; break; } }
              if (isHot) cls = 'hot';
            }
            if (cls === 'old') {
              var pinnedNow = false;
              try { pinnedNow = isBitmapPinned(b, now); } catch (e) { pinnedNow = false; }
              if (pinnedNow) cls = 'pinned';
              else if (rec && rec.la) cls = 'lookahead';
              else if (url && lookaheadReservations) {
                var laHit = false;
                try { laHit = lookaheadReservations.has(url); } catch (e) {}
                if (!laHit) { try { laHit = lookaheadReservations.has(decodeURIComponent(url)); } catch (e) {} }
                if (laHit) cls = 'lookahead';
              }
              if (cls === 'old' && rec && rec.reserved) cls = 'reserved';
              if (cls === 'old' && isSeqUrl(url)) cls = 'drill';
            }
            classes[cls]++; classPx[cls] += px;
          }
          var names = [];
          for (var fn in folders) names.push(fn);
          names.sort(function (a, c) { return folders[c].px - folders[a].px; });
          var top = names.slice(0, 8);
          var otherN = 0, otherPx = 0;
          for (var oi = 8; oi < names.length; oi++) { otherN += folders[names[oi]].n; otherPx += folders[names[oi]].px; }
          var parts = [];
          for (var ti = 0; ti < top.length; ti++) {
            var fr = folders[top[ti]];
            parts.push(top[ti] + ':' + fr.n + '/' + Math.round(fr.px / 1000000) + 'M');
          }
          if (otherN > 0) parts.push('other:' + otherN + '/' + Math.round(otherPx / 1000000) + 'M');
          var order = ['live', 'hot', 'pinned', 'lookahead', 'reserved', 'drill', 'old'];
          var cparts = [];
          for (var ci = 0; ci < order.length; ci++) {
            var cn = order[ci];
            cparts.push(cn + ':' + classes[cn] + '/' + Math.round(classPx[cn] / 1000000) + 'M');
          }
          return 'regBy=' + parts.join(',') + ' regClass=' + cparts.join(',');
        } catch (e) { return 'regBy=?'; }
      }

      // Build 135 (Claude test 4, build-138 handoff):
      // retained ENCODED size — the number the nominal-px
      // ceiling cannot see. Sums PerformanceResourceTiming
      // encodedBodySize over the resource entries whose URL
      // matches a live registry Image's src (deduped by
      // URL). Same-origin (localhost) so encodedBodySize is
      // populated; cross-origin would read 0. Coverage is
      // reported as covered/alive: entries evicted from
      // the timing buffer (widened to 20,000 at install)
      // cannot be recovered, so a partial coverage makes
      // this a LOWER bound on retained encoded bytes.
      // Never throws.
      function aliveEncodedMB() {
        var out = { mb: 0, covered: 0, alive: 0 };
        try {
          var urls = {};
          var alive = 0;
          for (var i = 0; i < bitmapRegistry.length; i++) {
            var b = null;
            try { b = bitmapRegistry[i].deref(); } catch (e) { b = null; }
            if (!b) continue;
            var src = '';
            try { src = (b._image && b._image.src) ? String(b._image.src) : ''; } catch (e) { src = ''; }
            if (!src) continue;
            if (!urls[src]) { urls[src] = 1; alive++; }
          }
          out.alive = alive;
          if (alive > 0 && typeof performance !== 'undefined' && performance && typeof performance.getEntriesByType === 'function') {
            var entries = performance.getEntriesByType('resource');
            var bytes = 0, covered = 0;
            for (var j = 0; j < entries.length; j++) {
              var e = entries[j];
              try {
                if (e && e.name && urls[e.name] === 1 && typeof e.encodedBodySize === 'number' && e.encodedBodySize > 0) {
                  bytes += e.encodedBodySize;
                  urls[e.name] = 2;
                  covered++;
                }
              } catch (e2) {}
            }
            out.mb = Math.round(bytes / 104857.6) / 10;
            out.covered = covered;
          }
        } catch (e) {}
        return out;
      }

      // Build 133 (Claude build-136 handoff, item 2): the
      // JS-side decoded-memory estimate — the number the
      // app-process footprint cannot see. Sums over the
      // live registry bitmaps: an _image with src set
      // contributes naturalWidth*naturalHeight*4 (decoded
      // RGBA; naturalWidth is 0 until the image decodes,
      // so an unloaded image contributes nothing), and a
      // __canvas wider than 1 px contributes w*h*4. A
      // freed bitmap contributes ~0 on both (src cleared,
      // canvas 1x1). imageElementsAlive counts the _image
      // objects with src set — the MV pipeline's images
      // plus any plugin/GIF-sprite bitmap images, which
      // all flow through registerBitmap. Standalone `new
      // Image()` elements outside any Bitmap are NOT part
      // of the MV image pipeline (see registerBitmap) and
      // are not counted; if the decoded estimate stays
      // far below the kill while imageElementsAlive is
      // small, the kill is not image memory. Read-only;
      // one registry pass, same cost as registryStats().
      function decodedMemoryStats() {
        // Build 134: split the old single px sum (kept as
        // `px` for continuity) into imagePx — the nominal
        // px of every loaded Image element still referenced
        // (a worst-case CEILING: WebKit decodes lazily and
        // keeps decoded surfaces purgeable) — and canvasPx —
        // canvas backing stores, which are NON-purgeable and
        // therefore the one number in this metric worth
        // trusting. Claude Q1 (build-137 handoff): the 9-min
        // build-133 session ran liveDecodedMB 5.0–6.2 G
        // throughout, so the sum is an overcount for
        // resident memory; ~0.54–0.57 G of it was canvas.
        var px = 0, imgs = 0, imagePx = 0, canvasPx = 0, canvasN = 0;
        try {
          for (var i = 0; i < bitmapRegistry.length; i++) {
            var b = null;
            try { b = bitmapRegistry[i].deref(); } catch (e) { b = null; }
            if (!b) continue;
            var im = null;
            try { im = b._image || null; } catch (e) { im = null; }
            if (im && im.src) {
              imgs++;
              try {
                var nw = (typeof im.naturalWidth === 'number' && im.naturalWidth > 0) ? im.naturalWidth : 0;
                var nh = (typeof im.naturalHeight === 'number' && im.naturalHeight > 0) ? im.naturalHeight : 0;
                imagePx += nw * nh * 4;
              } catch (e) {}
            }
            try {
              var cv = b.__canvas || null;
              // Build 143: count the canvases too, so an exit
              // canvasMB that repeats exactly (156.3 in both
              // the 141 and 142 exit lines) can be checked
              // against the canvas set that produced it.
              if (cv && typeof cv.width === 'number' && cv.width > 1) { canvasPx += cv.width * cv.height * 4; canvasN++; }
            } catch (e) {}
          }
        } catch (e) {}
        px = imagePx + canvasPx;
        return { px: px, imgs: imgs, imagePx: imagePx, canvasPx: canvasPx, canvasCount: canvasN };
      }

      // Build 134 (Claude Q1, build-137 handoff): the
      // actually-decoded working set, approximated as the
      // nominal px of Image elements drawn in the last
      // ~10 s. Hooked into the drawImage guard's stamp
      // (noteRecentDraw, called next to noteDrawnElement),
      // so every presented Image refreshes its entry;
      // entries older than the window are pruned on read.
      // Canvas draws are excluded — their backing stores
      // are already counted in canvasPx above. One Map
      // entry per distinct Image (re-draws refresh the
      // timestamp instead of double-counting). Never throws.
      var RECENT_DRAW_WINDOW_MS = 10000;
      var recentDrawnMap = new Map();
      function noteRecentDraw(image) {
        try {
          if (!image || typeof image !== 'object') return;
          // HTMLImageElement only: canvases have no
          // naturalWidth, and their memory is canvasPx.
          if (typeof image.naturalWidth !== 'number' || image.naturalWidth <= 0) return;
          if (typeof image.naturalHeight !== 'number' || image.naturalHeight <= 0) return;
          recentDrawnMap.set(image, { px: image.naturalWidth * image.naturalHeight * 4, t: drawNow() });
        } catch (e) {}
      }
      function recentlyDrawnMB() {
        try {
          var now = drawNow();
          var px = 0;
          recentDrawnMap.forEach(function (v, k) {
            try {
              if (now - v.t > RECENT_DRAW_WINDOW_MS) recentDrawnMap.delete(k);
              else px += v.px;
            } catch (e) {}
          });
          return Math.round(px / 104857.6) / 10;
        } catch (e) { return -1; }
      }

      // Build 66 — pin the hot set: stop the first-open
      // pop-in and the 1-2 s choice delay (see the enum
      // comment). A URL becomes HOT once it has been loaded
      // 3 times (tracked in the reserve/load hooks, keyed by
      // the engine's cache key — verified in the game's own
      // rpg_managers.js, MV 1.6.1: ImageManager.loadBitmap
      // builds path = folder + encodeURIComponent(filename)
      // + '.png' and loadNormalBitmap keys it as
      // _generateCacheKey(path, hue) = path + ':' + hue;
      // reserveBitmap / reserveNormalBitmap use the same
      // key; `folder` already ends in '/', the filename is
      // bare). Hot URLs are exempt from eviction (evictToCap
      // skips them when building its list, both the MV and
      // the MZ branches) AND from Image clearing, and their
      // cache entry is reserved with HOT_RESERVATION_ID so
      // the ENGINE's own _truncateCache (which runs on every
      // add, 10M-px budget, and holds only reserved /
      // not-ready bitmaps — rpg_core.js v1.6.1,
      // _truncateCache / _mustBeHeld) cannot evict them
      // either. Bounded: at most 100 hot URLs and 25M total
      // nominal px at pin time (about 34 full-screen
      // frames); a candidate that would exceed either bound
      // is NOT pinned and stays evictable. The load counters
      // are in-memory only (one small number per unique URL
      // ever loaded — a few thousand entries in a long
      // session, negligible, and never pruned: a URL loaded
      // once an hour ago and again now is still a reuse);
      // the hot SET (URLs) is persisted to localStorage
      // under HOT_LS_KEY whenever a URL becomes hot, and
      // warmed at boot (see tryWarmup). The px is read at
      // pin time (0 if the bitmap has not decoded yet — the
      // bound is a safety valve, and the URL count is the
      // primary bound). Never throws.
      var HOT_THRESHOLD = 3;
      var HOT_MAX_URLS = 100;
      // Build 107: the build-106 device log showed
      // hot=100, hotPx=49.4M — half the 100M budget locked
      // eviction-exempt by arbitrary full-screen sequence
      // frames (preload + lookahead + presentation loads
      // each count toward admission). Hot is a menu/UI
      // pop-in fix; it must never hold action-sequence or
      // large frames. noteHotLoad excludes the
      // Special__actionSeq folder and px >= LARGE_PX, the
      // persisted list is purged of sequence keys on read,
      // and HOT_MAX_PX drops 50M -> 25M (the menu/UI
      // working set is small).
      var HOT_MAX_PX = 25000000;
      var HOT_RESERVATION_ID = '__iosrpgmHot';
      var HOT_LS_KEY = '__iosrpgmHotImages';
      var hotCounts = {};
      var hotSet = {};
      var hotPx = 0;
      var hotCount = 0;
      var lastSyncEvictAt = 0;
      var warmingUp = false;
      var warmDone = false;
      var warmQueue = null;

      // The engine's cache key for a (folder, filename,
      // hue) triple — see the comment above.
      function hotCacheKey(folder, filename, hue) {
        try {
          return String(folder || '') + encodeURIComponent(String(filename || '')) + '.png:' + (hue || 0);
        } catch (e) { return String(folder || '') + String(filename || '') + '.png:' + (hue || 0); }
      }

      function hotStatsText() {
        try { return 'hot=' + hotCount + ' hotPx=' + hotPx; } catch (e) { return 'hot=?'; }
      }
      // Build 107: hot keys that are action-sequence frames.
      // Must read 0 after the exclusion + persisted purge;
      // the heap line carries it as proof.
      function hotSeqCount() {
        try {
          var n = 0;
          for (var k in hotSet) {
            if (k.indexOf('Special__actionSeq') !== -1) n++;
          }
          return n;
        } catch (e) { return -1; }
      }

      // Reserve a hot bitmap's cache entry with the
      // dedicated id so the engine's _truncateCache holds
      // it. Only when the entry exists and holds this
      // bitmap — never creates an entry (reserve() would
      // create one for a missing key, which would corrupt
      // the cache). Never throws. Overwrites any sequence
      // reservation id on the entry: the hot id protects it
      // more strongly, and the app's sweep releases only ids
      // in its own `reservations` map, never this one.
      function reserveHot(im, key, bm) {
        try {
          if (!im) return;
          var cache = im._imageCache || im._cache || null;
          if (!cache || !cache._items) return;
          var it = cache._items[key];
          if (!it || it.bitmap !== bm) return;
          if (typeof cache.reserve === 'function') cache.reserve(key, bm, HOT_RESERVATION_ID);
          else it.reservationId = HOT_RESERVATION_ID;
        } catch (e) {}
      }

      // Persist the hot URL list (just the URLs, capped at
      // 100) to localStorage whenever a URL becomes hot.
      // Guarded: a localStorage failure never throws.
      function saveHotSet() {
        try {
          if (typeof localStorage === 'undefined') return;
          // Build 107: never persist sequence keys (admission
          // excludes them; belt-and-braces so a stale
          // in-memory entry cannot re-seed the clog).
          var urls = Object.keys(hotSet).filter(function (u) {
            return u.indexOf('Special__actionSeq') === -1;
          });
          if (urls.length > HOT_MAX_URLS) urls = urls.slice(0, HOT_MAX_URLS);
          localStorage.setItem(HOT_LS_KEY, JSON.stringify(urls));
        } catch (e) {}
      }

      function readStoredHotSet() {
        try {
          if (typeof localStorage === 'undefined') return null;
          var raw = localStorage.getItem(HOT_LS_KEY);
          if (!raw) return null;
          var arr = JSON.parse(raw);
          if (!Array.isArray(arr)) return null;
          var clean = arr.filter(function (u) { return typeof u === 'string' && u.length > 0; });
          // Build 107: purge persisted action-sequence keys
          // (previous builds persisted them; warm-up must not
          // reload sequence frames at boot) and rewrite the
          // stored list without them.
          var purged = clean.filter(function (u) { return u.indexOf('Special__actionSeq') === -1; });
          var capped = purged.slice(0, HOT_MAX_URLS);
          if (purged.length !== clean.length) {
            try { localStorage.setItem(HOT_LS_KEY, JSON.stringify(capped)); } catch (e) {}
          }
          return capped;
        } catch (e) { return null; }
      }

      // Parse a stored hot URL (cache key) back into the
      // (folder, filename, hue) triple loadBitmap needs:
      // key = path + ':' + hue, path = folder + '/' +
      // encodeURIComponent(filename) + '.png'. The last ':'
      // is the hue separator (encodeURIComponent escapes ':'
      // in filenames as %3A) and the last '/' is the folder
      // separator (filenames escape '/' as %2F). Returns
      // null for a malformed URL (skipped, never throws).
      function parseHotUrl(url) {
        try {
          var i = url.lastIndexOf(':');
          if (i < 0) return null;
          var hue = parseInt(url.slice(i + 1), 10);
          if (isNaN(hue)) hue = 0;
          var path = url.slice(0, i);
          if (path.slice(-4) !== '.png') return null;
          path = path.slice(0, -4);
          var j = path.lastIndexOf('/');
          if (j < 0) return null;
          var folder = path.slice(0, j + 1);
          var filename = '';
          try { filename = decodeURIComponent(path.slice(j + 1)); } catch (e) { return null; }
          if (!filename) return null;
          return { folder: folder, filename: filename, hue: hue };
        } catch (e) { return null; }
      }

      // Count a load toward the hot set. Called from the
      // reserve/load hooks after the original call returns,
      // with the bitmap it returned (for the pin-time px).
      // A URL becomes hot at 3 loads; the pin is bounded
      // (100 URLs / 25M px — a candidate over either bound
      // stays evictable). An already-hot URL re-reserves its
      // entry on every load (the game may have cleared the
      // cache and re-loaded it, dropping the hot
      // reservation). Never throws.
      function noteHotLoad(im, folder, filename, hue, bm) {
        try {
          if (!filename) return;
          // Build 107: never admit (and do not count toward
          // admission) action-sequence frames or large
          // bitmaps. The folder rule covers undecoded
          // sequence frames (px unknown); for non-sequence
          // unknown-px bitmaps behaviour is unchanged, but a
          // later load revealing px >= LARGE_PX evicts any
          // earlier admission so the invariant holds.
          var px = 0;
          try { px = (bm && typeof bm.width === 'number' && typeof bm.height === 'number') ? bm.width * bm.height : 0; } catch (e) { px = 0; }
          var key = hotCacheKey(folder, filename, hue);
          if (String(folder || '').indexOf('Special__actionSeq') !== -1 || px >= LARGE_PX) {
            if (hotSet[key] !== undefined) {
              hotPx -= hotSet[key];
              if (hotPx < 0) hotPx = 0;
              delete hotSet[key];
              if (hotCount > 0) hotCount--;
              saveHotSet();
            }
            return;
          }
          var c = (hotCounts[key] || 0) + 1;
          hotCounts[key] = c;
          if (hotSet[key]) { reserveHot(im, key, bm); return; }
          if (c < HOT_THRESHOLD) return;
          if (hotCount >= HOT_MAX_URLS) return;
          if (hotPx + px > HOT_MAX_PX) return;
          hotSet[key] = px;
          hotPx += px;
          hotCount++;
          reserveHot(im, key, bm);
          saveHotSet();
        } catch (e) {}
      }

      // Build 66 — warm the persisted hot set at boot. Runs
      // once per session (warmDone): 2 s after the sweeper
      // installs, load each stored hot URL in the background
      // via the normal loadBitmap path (so it goes through
      // the cache and counts as a load), at most 3 at a time
      // with 500 ms between batches. Before the first batch
      // and before every batch, the cache must be under the
      // cap AND no burst may be in progress (no sync
      // eviction in the last 5 s — a sync eviction is the
      // burst signal); if either check fails, the warm-up
      // stops for this session (warmDone stays true, the
      // remaining URLs are abandoned — the next session
      // tries again). Warm-up loads set `warmingUp` so
      // maybeEvictSync never fires from a warm-up load.
      // Never preloads anything not in the stored hot set.
      // Never throws. The ready signal is the sweeper being
      // installed (ImageManager available) — the warm-up
      // needs nothing else, and the 2 s delay lets the
      // title's own load burst start first.
      function warmBatch() {
        try {
          if (!warmQueue || !warmQueue.length) { warmQueue = null; return; }
          var nums = cacheNumbers();
          if (!nums || nums.items > MAX_ITEMS || nums.pixels > MAX_PX) { warmQueue = null; return; }
          if (Date.now() - lastSyncEvictAt < 5000) { warmQueue = null; return; }
          var im = null;
          try { im = (typeof window.ImageManager !== 'undefined') ? window.ImageManager : null; } catch (e) { im = null; }
          if (!im || typeof im.loadBitmap !== 'function') { warmQueue = null; return; }
          var batch = warmQueue.splice(0, 3);
          for (var i = 0; i < batch.length; i++) {
            try {
              warmingUp = true;
              im.loadBitmap(batch[i].folder, batch[i].filename, batch[i].hue, true);
            } catch (e) {} finally { warmingUp = false; }
          }
          if (warmQueue.length) setTimeout(warmBatch, 500);
          else warmQueue = null;
        } catch (e) { warmQueue = null; }
      }

      function tryWarmup() {
        try {
          if (warmDone) return;
          var urls = readStoredHotSet();
          if (!urls || !urls.length) { warmDone = true; return; }
          var nums = cacheNumbers();
          if (!nums || nums.items > MAX_ITEMS || nums.pixels > MAX_PX) { warmDone = true; return; }
          if (Date.now() - lastSyncEvictAt < 5000) { warmDone = true; return; }
          var queue = [];
          for (var i = 0; i < urls.length; i++) {
            var p = parseHotUrl(urls[i]);
            if (p) queue.push(p);
          }
          if (!queue.length) { warmDone = true; return; }
          warmQueue = queue;
          warmDone = true;
          warmBatch();
        } catch (e) { warmDone = true; warmQueue = null; }
      }

      // Build 65 — the live-sprite guard. Walks the current
      // scene's display list from SceneManager._scene (and
      // SceneManager._nextScene when a transition is pending)
      // and collects every Bitmap referenced by a live node,
      // returned as a Set (or null when unknown). Collects
      // ONLY from known bitmap fields — `node.bitmap` /
      // `node._bitmap` (the Sprite/TilingSprite accessor,
      // rpg_core.js:3990 and 5974 — the getter just returns
      // `_bitmap`) and `node.bitmaps` / `node._bitmaps` arrays
      // (the Tilemap tileset array is `this.bitmaps`,
      // rpg_core.js:4550; `_bitmaps` is a defensive extra for
      // plugin variants) — never enumerating all object
      // properties, which could invoke getters and throw.
      // Window contents need no separate field: a Window's
      // contents bitmap lives on its `_windowContentsSprite`
      // child (rpg_core.js:6638), reached by the `children`
      // walk like any other sprite. Weather bitmaps are the
      // same: assigned to sprites via `sprite.bitmap`
      // (rpg_core.js:7391). Cycle-safe (a visited set of
      // nodes — a child can point back at its parent), and
      // every read is guarded: on any error, or when there
      // is no scene at all, returns null meaning "unknown".
      // Runs at EVICTION time (inside evictToCap), not per
      // frame — a few hundred node reads per eviction is
      // trivial next to a 270/s load burst.
      window.__iosrpgmLiveBitmaps = function () {
        try {
          var sm = null;
          try { sm = (typeof SceneManager !== 'undefined') ? SceneManager : null; } catch (e) { sm = null; }
          if (!sm) { walkNullTotal++; walkLastFail = 'no-scene'; return null; }
          var roots = [];
          try { if (sm._scene) roots.push(sm._scene); } catch (e) {}
          try { if (sm._nextScene) roots.push(sm._nextScene); } catch (e) {}
          // Build 126: scenes buried in the stack are still
          // the working set — when Scene_Menu opens over
          // Scene_Map, the map (and its Tilemap/tilesets) sits
          // in _stack, not _scene/_nextScene, so the walk
          // missed it and eviction cleared live tilesets
          // (build-125 log). Cap at 4 entries to bound cost.
          try {
            if (sm._stack && typeof sm._stack.length === 'number') {
              for (var si = 0; si < sm._stack.length && si < 4; si++) {
                try { if (sm._stack[si]) roots.push(sm._stack[si]); } catch (e) {}
              }
            }
          } catch (e) {}
          if (!roots.length) { walkNullTotal++; walkLastFail = 'no-scene'; return null; }
          var live = new Set();
          var seen = new Set();
          var stack = roots.slice();
          while (stack.length) {
            var node = stack.pop();
            if (!node || typeof node !== 'object') continue;
            if (seen.has(node)) continue;
            seen.add(node);
            try {
              var b1 = null;
              try { b1 = node.bitmap || null; } catch (e) { b1 = null; }
              if (b1 && typeof b1 === 'object') live.add(b1);
            } catch (e) {}
            try {
              var b2 = null;
              try { b2 = node._bitmap || null; } catch (e) { b2 = null; }
              if (b2 && typeof b2 === 'object') live.add(b2);
            } catch (e) {}
            try {
              var arr = node.bitmaps || null;
              if (arr && typeof arr.length === 'number') {
                for (var i = 0; i < arr.length; i++) {
                  var ab = null;
                  try { ab = arr[i]; } catch (e) {}
                  if (ab && typeof ab === 'object') live.add(ab);
                }
              }
            } catch (e) {}
            try {
              var arr2 = node._bitmaps || null;
              if (arr2 && typeof arr2.length === 'number') {
                for (var j = 0; j < arr2.length; j++) {
                  var ab2 = null;
                  try { ab2 = arr2[j]; } catch (e) {}
                  if (ab2 && typeof ab2 === 'object') live.add(ab2);
                }
              }
            } catch (e) {}
            try {
              var ch = node.children || null;
              if (ch && typeof ch.length === 'number') {
                for (var k = 0; k < ch.length; k++) {
                  try { if (ch[k]) stack.push(ch[k]); } catch (e) {}
                }
              }
            } catch (e) {}
          }
          // Build 102 — refresh the registry touch of every
          // live bitmap. The registry eviction frees oldest
          // first by last-load touch, so a bitmap re-displayed
          // long after loading (a looped action-sequence frame,
          // a re-shown picture, a dialogue background) had an
          // old touch and could be freed WHILE displayed — the
          // black screen + drawImage crash. A displayed
          // bitmap is now the newest entry, so eviction never
          // picks it; when it stops being displayed its touch
          // freezes and it ages out normally. The walk runs at
          // most once per second (liveSetFresh cache), so this
          // is a WeakMap set per live bitmap at most 1/s.
          try {
            live.forEach(function (b) { try { touchRegistryBitmap(b); } catch (e) {} });
          } catch (e) {}
          walkOkTotal++;
          return live;
        } catch (e) { walkThrowTotal++; walkLastFail = 'throw'; return null; }
      };

      // Build 96 — cached live set. Walking the scene is
      // hundreds of node reads; the _truncateCache hook runs
      // on every cache add (up to ~270/s in a burst), so it
      // cannot walk per call. The cached set is at most 1 s
      // old; a bitmap that became live within that window was
      // just loaded (its touch refreshed), so it is the
      // newest entry and neither _truncateCache (oldest-first)
      // nor the registry eviction (oldest-first) will pick
      // it. The Set itself holds its bitmaps strongly for at
      // most ~1 s (they are live/displayed anyway, so the
      // scene holds them regardless). A cached null (no scene
      // a second ago) is returned as-is — fail closed, the
      // same as a fresh null. Never throws.
      var liveSetCache = null;
      var liveSetCacheAt = 0;
      var LIVE_SET_CACHE_MS = 1000;
      function liveSetFresh() {
        try {
          var now = Date.now();
          if (liveSetCacheAt && (now - liveSetCacheAt) < LIVE_SET_CACHE_MS) return liveSetCache;
          var s = null;
          try { s = window.__iosrpgmLiveBitmaps(); } catch (e) { s = null; }
          liveSetCache = s;
          liveSetCacheAt = now;
          return s;
        } catch (e) { return null; }
      }

      // Build 130 fix 1 — exempt by identity: the bitmaps
      // reachable from the live Tilemap(s). The tilemap keeps
      // its bitmap objects and never re-requests them, so
      // clearing one poisons the map until something repairs
      // it (build-129: six tilesets). The 1 s-cached live set
      // already walks node.bitmaps, but it is a scene walk
      // that can be stale across a map transfer; this reads
      // SceneManager._scene/_nextScene/_stack -> _spriteset
      // -> _tilemap.bitmaps directly, so it is exact at the
      // moment of the check. Cached 1 s like the live set
      // (tilemapSetFresh) because destroyBitmap runs in hot
      // loops; the tilemap exists for the whole map session,
      // so a 1 s-old set is still the live one.
      // repairTilemapBitmaps (fix 2, build 131 verified reload) heals
      // bitmaps that were already emptied: in Scene_Map.start and
      // each +0.5 s until +3 s, for each tilemap.bitmaps[i] that
      // isReady() but empty (no width, or no _image/_canvas),
      // repairOne drops the cache key AND any entry holding the
      // bitmap by identity, loads fresh via Bitmap.load (bypassing
      // the engine's return-cached path), installs into
      // _imageCache._items, and repaints ONLY on the fresh
      // bitmap's load listener. Counts into tilemapRepairTotal
      // (heap tilemapRepairs) and imageReloadTotal
      // (guardReloaded) ONLY when fresh !== bm. A bitmap still
      // loading is not ready and is skipped; a load-error bitmap
      // is not ready either. Never throws; a missing
      // tilemap/ImageManager is a no-op.
      var tilemapSetCache = null;
      var tilemapSetCacheAt = 0;
      var TILEMAP_SET_CACHE_MS = 1000;
      var tilemapRepairTotal = 0;
      var tilemapRepairLogCount = 0;
      var tilemapRepairKey = '';
      var tilemapRepairUntil = 0;
      function liveTilemapBitmaps() {
        try {
          var sm = (typeof SceneManager !== 'undefined') ? SceneManager : null;
          if (!sm) return null;
          var scenes = [];
          try { if (sm._scene) scenes.push(sm._scene); } catch (e) {}
          try { if (sm._nextScene) scenes.push(sm._nextScene); } catch (e) {}
          try {
            if (sm._stack && typeof sm._stack.length === 'number') {
              for (var si = 0; si < sm._stack.length && si < 4; si++) {
                try { if (sm._stack[si]) scenes.push(sm._stack[si]); } catch (e) {}
              }
            }
          } catch (e) {}
          var out = new Set();
          for (var s = 0; s < scenes.length; s++) {
            try {
              var tm = null;
              try { var ss = scenes[s]._spriteset || null; if (ss) tm = ss._tilemap || null; } catch (e) {}
              if (!tm) { try { tm = scenes[s]._tilemap || null; } catch (e) {} }
              if (tm && tm.bitmaps && typeof tm.bitmaps.length === 'number') {
                for (var j = 0; j < tm.bitmaps.length; j++) {
                  try { var b = tm.bitmaps[j]; if (b && typeof b === 'object') out.add(b); } catch (e) {}
                }
              }
            } catch (e) {}
          }
          return out;
        } catch (e) { return null; }
      }
      function tilemapSetFresh() {
        try {
          var now = Date.now();
          if (tilemapSetCacheAt && (now - tilemapSetCacheAt) < TILEMAP_SET_CACHE_MS) return tilemapSetCache;
          var s = null;
          try { s = liveTilemapBitmaps(); } catch (e) { s = null; }
          tilemapSetCache = s;
          tilemapSetCacheAt = now;
          return s;
        } catch (e) { return null; }
      }
      function currentTilemap() {
        try {
          var sm = (typeof SceneManager !== 'undefined') ? SceneManager : null;
          if (!sm) return null;
          var sc = null;
          try { sc = sm._scene || sm._nextScene || null; } catch (e) {}
          if (!sc) return null;
          var tm = null;
          try { var ss = sc._spriteset || null; if (ss) tm = ss._tilemap || null; } catch (e) {}
          if (!tm) { try { tm = sc._tilemap || null; } catch (e) {} }
          return tm;
        } catch (e) { return null; }
      }
      // Build 142: tilemaps buried in the scene stack
      // (Menu/Load pushed over Scene_Map). currentTilemap()
      // reads _scene/_nextScene only, so a buried map's
      // layers were protected only by the 1 s-cached
      // spriteset set. Read them by field, no cache, same
      // pattern as currentTilemap(). Capped at 4 scenes
      // like the live walk.
      function stackTilemaps() {
        try {
          var sm = (typeof SceneManager !== 'undefined') ? SceneManager : null;
          if (!sm) return [];
          var out = [];
          try {
            if (sm._stack && typeof sm._stack.length === 'number') {
              for (var si = 0; si < sm._stack.length && si < 4; si++) {
                try {
                  var sc2 = sm._stack[si] || null;
                  if (!sc2) continue;
                  var tm2 = null;
                  try { var ss2 = sc2._spriteset || null; if (ss2) tm2 = ss2._tilemap || null; } catch (e2) {}
                  if (!tm2) { try { tm2 = sc2._tilemap || null; } catch (e2) {} }
                  if (tm2) out.push(tm2);
                } catch (e2) {}
              }
            }
          } catch (e) {}
          return out;
        } catch (e) { return []; }
      }
      // Build 142: is this bitmap a layer of any live
      // tilemap (current, next, or buried in the stack)?
      // Returns the tilemap or null. Used by the
      // destroyBitmap guard and by the silent-empty
      // classification. Uncached field reads only.
      function tilemapHoldingLayer(bm) {
        try {
          if (!bm) return null;
          var tms = [];
          try { var __ctm = currentTilemap(); if (__ctm) tms.push(__ctm); } catch (e) {}
          try {
            var __stm = stackTilemaps();
            for (var i = 0; i < __stm.length; i++) { try { if (__stm[i] && tms.indexOf(__stm[i]) < 0) tms.push(__stm[i]); } catch (e2) {} }
          } catch (e) {}
          // _nextScene's tilemap, when it is not _scene yet
          // (currentTilemap prefers _scene).
          try {
            var sm = (typeof SceneManager !== 'undefined') ? SceneManager : null;
            if (sm && sm._nextScene && sm._nextScene !== sm._scene) {
              var __ntm = null;
              try { var __nss = sm._nextScene._spriteset || null; if (__nss) __ntm = __nss._tilemap || null; } catch (e2) {}
              if (!__ntm) { try { __ntm = sm._nextScene._tilemap || null; } catch (e2) {} }
              if (__ntm && tms.indexOf(__ntm) < 0) tms.push(__ntm);
            }
          } catch (e) {}
          for (var j = 0; j < tms.length; j++) {
            try {
              var tm = tms[j];
              if (!tm) continue;
              if ((tm._lowerBitmap && tm._lowerBitmap === bm) || (tm._upperBitmap && tm._upperBitmap === bm)) return tm;
            } catch (e2) {}
          }
        } catch (e) {}
        return null;
      }
      // Build 139 — spriteset protected set. The live walk
      // (__iosrpgmLiveBitmaps) reaches these bitmaps through
      // node.bitmap / children in theory, but the 138 audit
      // found black maps with clean tilesets and a face-only
      // character sprite — bitmaps the walk can miss when it
      // is stale, null, or the holder is not on the walked
      // tree. This reads them DIRECTLY from the spriteset,
      // by field, so protection does not depend on the walk:
      // the Tilemap's own layer canvases (_lowerBitmap /
      // _upperBitmap — a cleared layer stays black because
      // the tilemap repaints only on _needsRepaint / frame
      // change), the Tilemap's tileset bitmaps, every
      // Sprite_Character bitmap, and every picture-sprite
      // bitmap. Cached 1 s like the live/tilemap sets. The
      // owners map names the holder for the (no url) clear
      // log (w×h + owner + membership flags) — a canvas-only
      // bitmap is never cleared anonymously again. Checked
      // in destroyBitmap (every path) and in the registry
      // victim scan; also used by the guard's owner fallback
      // and the silent-empty log.
      var spritesetSetCache = null;
      var spritesetSetCacheAt = 0;
      var spritesetOwnersCache = null;
      var SPRITESET_SET_CACHE_MS = 1000;
      function liveSpritesetBitmaps() {
        try {
          var sm = (typeof SceneManager !== 'undefined') ? SceneManager : null;
          if (!sm) return null;
          var scenes = [];
          try { if (sm._scene) scenes.push(sm._scene); } catch (e) {}
          try { if (sm._nextScene) scenes.push(sm._nextScene); } catch (e) {}
          try {
            if (sm._stack && typeof sm._stack.length === 'number') {
              for (var si = 0; si < sm._stack.length && si < 4; si++) {
                try { if (sm._stack[si]) scenes.push(sm._stack[si]); } catch (e) {}
              }
            }
          } catch (e) {}
          var out = new Set();
          var owners = new Map();
          function __add(b, desc) {
            try {
              if (b && typeof b === 'object' && !out.has(b)) { out.add(b); owners.set(b, desc); }
            } catch (e) {}
          }
          for (var s = 0; s < scenes.length; s++) {
            try {
              var ss = null;
              try { ss = scenes[s]._spriteset || null; } catch (e) {}
              if (!ss) continue;
              var tm = null;
              try { tm = ss._tilemap || null; } catch (e) {}
              if (tm) {
                try { if (tm.bitmaps && typeof tm.bitmaps.length === 'number') { for (var j = 0; j < tm.bitmaps.length; j++) __add(tm.bitmaps[j], 'Tilemap.bitmaps[' + j + ']'); } } catch (e) {}
                try { __add(tm._lowerBitmap, 'Tilemap._lowerBitmap'); } catch (e) {}
                try { __add(tm._upperBitmap, 'Tilemap._upperBitmap'); } catch (e) {}
              }
              try {
                var ch = ss._characterSprites || null;
                if (ch && typeof ch.length === 'number') {
                  for (var c = 0; c < ch.length; c++) {
                    try { var __cb = ch[c] ? (ch[c].bitmap || ch[c]._bitmap || null) : null; __add(__cb, 'Sprite_Character'); } catch (e) {}
                  }
                }
              } catch (e) {}
              try {
                var pc = ss._pictureContainer || null;
                if (pc && pc.children && typeof pc.children.length === 'number') {
                  for (var p = 0; p < pc.children.length; p++) {
                    try { var __pb = pc.children[p] ? (pc.children[p].bitmap || pc.children[p]._bitmap || null) : null; __add(__pb, 'Sprite_Picture'); } catch (e) {}
                  }
                }
              } catch (e) {}
            } catch (e) {}
          }
          return { set: out, owners: owners };
        } catch (e) { return null; }
      }
      function spritesetSetFresh() {
        try {
          var now = Date.now();
          if (spritesetSetCacheAt && (now - spritesetSetCacheAt) < SPRITESET_SET_CACHE_MS) return spritesetSetCache;
          var r = null;
          try { r = liveSpritesetBitmaps(); } catch (e) { r = null; }
          spritesetSetCache = r ? r.set : null;
          spritesetOwnersCache = r ? r.owners : null;
          spritesetSetCacheAt = now;
          return spritesetSetCache;
        } catch (e) { return null; }
      }
      // Build 145: picture bitmaps named by the game, even
      // with no sprite yet. A dialogue bust is erased
      // between lines (no Sprite_Picture holds it) and
      // re-shown on the next line; an opacity-0 picture
      // likewise has a name but no visible sprite. The
      // spriteset set only protects bitmaps a live sprite
      // holds, so these busts were sweep victims (build-144
      // log: silent-empty 1792x1008 live=0 drawn10s=1).
      // Walk $gameScreen._pictures by name
      // (Game_Picture._name) plus the Drill face/bust
      // arrays, and resolve each name to the Bitmap objects
      // in the registry whose _url is that picture file
      // (cache keys carry a ':<hue>' suffix; bitmap _url
      // is the plain path). Cached 1 s like the spriteset
      // set; read once per eviction. Read-only.
      var pictureSetCache = null;
      var pictureSetCacheAt = 0;
      var PICTURE_SET_CACHE_MS = 1000;
      function livePictureBitmaps() {
        try {
          var names = [];
          try {
            if (typeof $gameScreen !== 'undefined' && $gameScreen && $gameScreen._pictures && typeof $gameScreen._pictures.length === 'number') {
              for (var i = 0; i < $gameScreen._pictures.length; i++) {
                try {
                  var p = $gameScreen._pictures[i];
                  if (!p) continue;
                  var nm = '';
                  try { nm = (typeof p.name === 'function') ? p.name() : (p._name || ''); } catch (e2) {}
                  if (typeof nm === 'string' && nm) names.push(nm);
                } catch (e2) {}
              }
            }
          } catch (e) {}
          // Drill face/bust arrays: Drill's picture plugins
          // keep their own name lists outside
          // $gameScreen._pictures. Any array-valued field on
          // $gameScreen / $gameSystem whose name mentions
          // drill + face/bust, holding objects with a
          // _name/name string, contributes its names.
          try {
            var __holders = [];
            try { if (typeof $gameScreen !== 'undefined' && $gameScreen) __holders.push($gameScreen); } catch (e2) {}
            try { if (typeof $gameSystem !== 'undefined' && $gameSystem) __holders.push($gameSystem); } catch (e2) {}
            for (var h = 0; h < __holders.length; h++) {
              try {
                var __ho = __holders[h];
                for (var __k in __ho) {
                  try {
                    var __kl = String(__k).toLowerCase();
                    if (__kl.indexOf('drill') < 0) continue;
                    if (__kl.indexOf('face') < 0 && __kl.indexOf('bust') < 0) continue;
                    var __arr = __ho[__k];
                    if (!__arr || typeof __arr.length !== 'number') continue;
                    for (var __j = 0; __j < __arr.length; __j++) {
                      try {
                        var __el = __arr[__j];
                        if (!__el) continue;
                        var __nm2 = '';
                        try { __nm2 = (typeof __el.name === 'function') ? __el.name() : (__el._name || __el.name || ''); } catch (e3) {}
                        if (typeof __nm2 === 'string' && __nm2) names.push(__nm2);
                      } catch (e3) {}
                    }
                  } catch (e3) {}
                }
              } catch (e2) {}
            }
          } catch (e) {}
          if (!names.length) return null;
          var wanted = {};
          for (var n = 0; n < names.length; n++) {
            try { wanted['img/pictures/' + names[n] + '.png'] = 1; } catch (e) {}
          }
          var out = new Set();
          try {
            for (var r = 0; r < bitmapRegistry.length; r++) {
              var b = null;
              try { b = bitmapRegistry[r].deref(); } catch (e) { b = null; }
              if (!b) continue;
              var u = '';
              try { u = (typeof b._url === 'string') ? b._url : ''; } catch (e) { u = ''; }
              if (!u) continue;
              var nu = u;
              try { nu = decodeURIComponent(nu); } catch (e) {}
              try { nu = nu.replace(/(\.png):\d+$/, '$1'); } catch (e) {}
              if (wanted[nu]) out.add(b);
            }
          } catch (e) {}
          return out;
        } catch (e) { return null; }
      }
      function pictureSetFresh() {
        try {
          var now = Date.now();
          if (pictureSetCacheAt && (now - pictureSetCacheAt) < PICTURE_SET_CACHE_MS) return pictureSetCache;
          var s = null;
          try { s = livePictureBitmaps(); } catch (e) { s = null; }
          pictureSetCache = s;
          pictureSetCacheAt = now;
          return s;
        } catch (e) { return null; }
      }
      // Build 145: tag a picture bitmap at load/reserve
      // time (see the loadPicture / reservePicture wraps).
      // Under F the clear-time owner tag
      // (clearImageAndCanvas) is skipped, so a cleared bust
      // had no owner and the guard could not reload it
      // (owner=unknown). Tagging here — regardless of F —
      // gives reloadEmptyReadyBitmap an owner and a URL for
      // every picture bitmap: the tag lives on the bitmap
      // AND its image element (the guard reads the element's
      // tag), as a WeakRef so it never keeps a bitmap alive.
      // The bitmap's _url is already kept by the clear; the
      // load stamp below feeds the sweep's recency rule.
      function tagPictureBitmap(bm, filename) {
        try {
          if (!bm || typeof bm !== 'object') return;
          try { if (typeof filename === 'string' && filename) bm.__iosrpgmPictureName = filename; } catch (e) {}
          try { bm.__iosrpgmLoadedAt = Date.now(); } catch (e) {}
          try {
            if (typeof WeakRef !== 'undefined') {
              bm.__iosrpgmOwnerRef = new WeakRef(bm);
              if (bm._image) bm._image.__iosrpgmOwnerRef = new WeakRef(bm);
            }
          } catch (e) {}
        } catch (e) {}
      }
      function spritesetOwnerDesc(bm) {
        try {
          if (!bm || typeof bm !== 'object') return '';
          try { spritesetSetFresh(); } catch (e) {}
          if (spritesetOwnersCache) {
            try {
              var d = spritesetOwnersCache.get(bm);
              if (typeof d === 'string' && d) return d;
            } catch (e) {}
          }
          return '';
        } catch (e) { return ''; }
      }
      // Build 131: verified tilemap repair (Claude rev2, code-grounded
      // against rpg_core.js/rpg_managers.js). Build 130's repair
      // reported success without proving it: it counted a repair
      // even when loadTileset returned the SAME poisoned object
      // (fresh === bm), deleteCacheKeyForBitmap no-ops when
      // bm._url is empty, and tm.refresh() ran immediately, before
      // a fresh bitmap finished loading — with canvas Tilemap
      // nothing repaints later on its own. repairOne drops BOTH
      // the cache key and any entry holding bm by identity (never
      // depends on bm._url), loads fresh via Bitmap.load
      // (bypassing loadNormalBitmap's return-cached path), installs
      // into _imageCache._items, and repaints ONLY on the fresh
      // bitmap's load listener. A repair counts only when
      // fresh !== bm. Retries up to 3 times (+1s/+2s/+3s) while any
      // tilemap bitmap is still ready-but-empty, and schedules
      // tileset state lines at +0.5s/+1.5s after a repair.
      var tilemapRepairAttempts = {};
      var tilemapRepairPending = {};
      var bitmapIdNext = 0;
      function bitmapId(b) {
        try {
          if (!b) return -1;
          if (typeof b.__iosrpgmId !== 'number') b.__iosrpgmId = (++bitmapIdNext);
          return b.__iosrpgmId;
        } catch (e) { return -1; }
      }
      // Build 132 (Claude review): is this the engine's shared
      // empty bitmap? MV returns one shared, reserved, ready
      // blank Bitmap for every blank name
      // (ImageManager.loadEmptyBitmap(), cached under key
      // 'empty'): width 0, _loadingState 'none', no _url, no
      // _image. It must never be treated as a poisoned bitmap,
      // reloaded, or dropped from the cache — a blank slot is
      // a legitimate empty slot, not a failed load. The
      // build-131 wrap misread exactly this object (ready,
      // width 0) as poisoned and reloaded it as
      // 'img/tilesets/.png' — the 31x 404. Fallback when the
      // cache cannot be read: a never-requested bitmap (state
      // 'none', no URL) is legitimately empty by the same rule.
      // Never throws.
      function isSharedEmptyBitmap(bm) {
        try {
          if (!bm || typeof bm !== 'object') return false;
          var im = (typeof window.ImageManager !== 'undefined') ? window.ImageManager : null;
          if (im && im._imageCache) {
            try {
              var c = im._imageCache;
              var empty = null;
              if (typeof c.get === 'function') { var got = c.get('empty'); empty = (got && got.bitmap) ? got.bitmap : got; }
              else if (c._items) { var it = c._items['empty']; empty = (it && it.bitmap) ? it.bitmap : it; }
              if (empty && empty === bm) return true;
            } catch (e) {}
          }
          try {
            var st = bm._loadingState;
            var u = bm._url;
            if (st === 'none' && (u === '' || u === null || typeof u === 'undefined')) return true;
          } catch (e) {}
          return false;
        } catch (e) { return false; }
      }
      function dropPoisonedFromCache(im, nm, bm) {
        // Build 132: never build a URL from an empty name,
        // and never drop the shared empty bitmap. With nm =
        // '' the path below is 'img/tilesets/.png' (the 404),
        // and the identity scan would delete the cache's
        // 'empty' entry holding the shared bitmap itself.
        try { if (typeof nm !== 'string' || !nm) return false; } catch (e) { return false; }
        try { if (isSharedEmptyBitmap(bm)) return false; } catch (e) {}
        // Drop BOTH the cache key for this tileset name and any
        // entry holding bm by identity. Never depends on bm._url
        // (empty on a cleared bitmap, which made the build-130
        // delete silently no-op). Returns whether the keyed entry
        // held bm before the drop (diagnostic only).
        try {
          var cache = im ? im._imageCache : null;
          if (!cache) return false;
          var items = cache._items || null;
          if (!items) return false;
          var path = 'img/tilesets/' + encodeURIComponent(nm) + '.png';
          var key = null;
          try { key = (typeof im._generateCacheKey === 'function') ? im._generateCacheKey(path, 0) : (path + ':0'); } catch (e) { key = path + ':0'; }
          var heldByKey = false;
          try {
            if (typeof Map !== 'undefined' && items instanceof Map) { heldByKey = !!(items.get(key) && items.get(key).bitmap === bm); }
            else { heldByKey = !!(items[key] && items[key].bitmap === bm); }
          } catch (e) {}
          try {
            if (typeof Map !== 'undefined' && items instanceof Map) {
              items.delete(key);
              items.forEach(function (it, k) { try { if (it && it.bitmap === bm) items.delete(k); } catch (e) {} });
            } else {
              try { delete items[key]; } catch (e) {}
              for (var k in items) { try { if (items[k] && items[k].bitmap === bm) delete items[k]; } catch (e) {} }
            }
          } catch (e) {}
          return heldByKey;
        } catch (e) { return false; }
      }
      function repairOne(tm, i, nm, bm) {
        // Build 132: never repair a blank name (no URL exists
        // to build — 'img/tilesets/.png' is the 404) and never
        // repair the shared empty bitmap.
        try { if (typeof nm !== 'string' || !nm) return null; } catch (e) { return null; }
        try { if (isSharedEmptyBitmap(bm)) return null; } catch (e) {}
        try {
          var im = (typeof window.ImageManager !== 'undefined') ? window.ImageManager : null;
          if (!im || !im._imageCache) return null;
          var BitmapCtor = null;
          try { BitmapCtor = (typeof window.Bitmap !== 'undefined') ? window.Bitmap : (typeof Bitmap !== 'undefined' ? Bitmap : null); } catch (e) {}
          if (!BitmapCtor || typeof BitmapCtor.load !== 'function') return null;
          var path = 'img/tilesets/' + encodeURIComponent(nm) + '.png';
          var key = null;
          try { key = (typeof im._generateCacheKey === 'function') ? im._generateCacheKey(path, 0) : (path + ':0'); } catch (e) { key = path + ':0'; }
          var oldUrl = '';
          try { oldUrl = (typeof bm._url === 'string') ? bm._url : ''; } catch (e) {}
          var heldByKey = dropPoisonedFromCache(im, nm, bm);
          // Fresh bitmap, bypassing ImageManager.loadNormalBitmap's
          // return-cached path.
          var fresh = null;
          try { fresh = BitmapCtor.load(decodeURIComponent(path)); } catch (e) { fresh = null; }
          if (!fresh) return null;
          try { fresh.smooth = false; } catch (e) {}
          try {
            var items = im._imageCache._items || null;
            if (items) {
              var entry = { bitmap: fresh, touch: Date.now(), key: key };
              if (typeof Map !== 'undefined' && items instanceof Map) items.set(key, entry);
              else items[key] = entry;
            }
          } catch (e) {}
          var oldId = bitmapId(bm), newId = bitmapId(fresh);
          var counted = (fresh !== bm);
          try { tm.bitmaps[i] = fresh; } catch (e) {}
          // Repaint ONLY when the fresh bitmap finishes loading.
          // An immediate refresh would paint an unloaded source
          // and nothing would re-trigger later.
          try {
            if (typeof fresh.addLoadListener === 'function') {
              fresh.addLoadListener(function () { try { tm.refresh(); tm._needsRepaint = true; } catch (e) {} });
            }
          } catch (e) {}
          // Invalidate the live-tilemap identity cache: the fresh
          // bitmap is in tm.bitmaps, so the next tilemapSetFresh
          // rebuild covers it.
          try { tilemapSetCache = null; tilemapSetCacheAt = 0; } catch (e) {}
          try {
            if (tilemapRepairLogCount < 40) {
              tilemapRepairLogCount++;
              var st0 = '', w0 = -1, h0 = -1;
              try { st0 = fresh._loadingState; w0 = fresh.width; h0 = fresh.height; } catch (e) {}
              send('tileset', 'tilemap repair: ' + nm + ' idx=' + i + ' oldId=' + oldId + ' newId=' + newId + ' same=' + (!counted) + ' url=' + oldUrl + ' key=' + key + ' heldByKey=' + heldByKey + ' state=' + st0 + ' ' + w0 + 'x' + h0 + ' t=+0');
              var f2 = fresh, nm2 = nm, i2 = i;
              setTimeout(function () { try { send('tileset', 'tilemap repair: ' + nm2 + ' idx=' + i2 + ' state=' + f2._loadingState + ' ' + f2.width + 'x' + f2.height + ' t=+300ms'); } catch (e) {} }, 300);
              setTimeout(function () { try { send('tileset', 'tilemap repair: ' + nm2 + ' idx=' + i2 + ' state=' + f2._loadingState + ' ' + f2.width + 'x' + f2.height + ' t=+1s'); } catch (e) {} }, 1000);
            }
          } catch (e) {}
          return counted ? fresh : null;
        } catch (e) { return null; }
      }
      // Build 132 one-shot probe: find the emitter of any
      // 'img/tilesets/.png' request definitively. Hooks
      // Bitmap.load (the call every repair/load path funnels
      // through) and, the first time a URL ends in
      // 'img/tilesets/.png', logs the call stack once to the
      // persistent diagnostics file (kind 'tileset' — first
      // occurrences land in Documents/iOSRPGM-diagnostics.log
      // via DebugLog.logDiag). After the build-132 guards the
      // probe should stay silent; if it fires, the stack
      // names the emitter. Installed lazily from the poller
      // next to wrapLoadTileset, and exposed for the harness.
      var emptyTilesetProbeInstalled = false;
      var emptyTilesetProbeFired = false;
      function tryInstallEmptyTilesetProbe() {
        try {
          if (emptyTilesetProbeInstalled) return;
          var B = (typeof window.Bitmap !== 'undefined') ? window.Bitmap : null;
          if (!B || typeof B.load !== 'function') return;
          if (B.load.__iosrpgmEmptyProbe) { emptyTilesetProbeInstalled = true; return; }
          emptyTilesetProbeInstalled = true;
          var origLoad = B.load;
          var wrappedLoad = function (url) {
            try {
              if (!emptyTilesetProbeFired && typeof url === 'string' && /img\/tilesets\/\.png$/.test(url)) {
                emptyTilesetProbeFired = true;
                var stk = '';
                try { stk = String(new Error().stack || ''); } catch (e) {}
                send('tileset', 'empty-tileset probe: Bitmap.load img/tilesets/.png stack=' + stk);
              }
            } catch (e) {}
            return origLoad.apply(this, arguments);
          };
          try { wrappedLoad.__iosrpgmEmptyProbe = true; } catch (e) {}
          B.load = wrappedLoad;
        } catch (e) {}
      }
      try { window.__iosrpgmInstallEmptyTilesetProbe = tryInstallEmptyTilesetProbe; } catch (e) {}
      // Build 131 belt-and-braces: wrap ImageManager.loadTileset so
      // it never returns a ready-but-empty bitmap. If the engine
      // hands back a poisoned object, repair it in place (when it
      // is already in the live tilemap) or drop it and return a
      // fresh Bitmap.load. Installed lazily from the poller because
      // ImageManager may not exist at script-init time. Never
      // throws; on any doubt returns the engine's bitmap.
      var loadTilesetWrapped = false;
      function wrapLoadTileset() {
        try {
          var im = (typeof window.ImageManager !== 'undefined') ? window.ImageManager : null;
          if (!im || typeof im.loadTileset !== 'function' || loadTilesetWrapped) return;
          var orig = im.loadTileset;
          loadTilesetWrapped = true;
          im.loadTileset = function (name) {
            // Build 132 (Claude review): a blank tileset name
            // is an empty slot in Tilesets.json, not a failed
            // load. MV's own contract returns the shared empty
            // bitmap for it (ImageManager.loadBitmap(folder,
            // '') -> loadEmptyBitmap(), cached under key
            // 'empty') with no request at all — return that
            // object. The build-131 wrap returned the
            // engine's bitmap into the poisoned check below,
            // which misread the shared empty bitmap (ready,
            // width 0, state 'none', no _url/_image) as
            // poisoned and reloaded it as 'img/tilesets/.png'
            // (the 31x 404). Non-string names (null /
            // undefined) are the same blank slot.
            try {
              if (typeof name !== 'string' || !name.trim()) {
                try { if (typeof im.loadEmptyBitmap === 'function') return im.loadEmptyBitmap(); } catch (e0) {}
                var b0 = null;
                try { b0 = orig.call(im, name); } catch (e1) { return b0; }
                return b0;
              }
            } catch (e) {}
            var b = null;
            try { b = orig.call(im, name); } catch (e) { return b; }
            try {
              if (!b) return b;
              // Build 132: the shared empty bitmap (or any
              // never-requested bitmap: no _url, state 'none')
              // is legitimately empty — never reload it.
              try { if (isSharedEmptyBitmap(b)) return b; } catch (e) {}
              var ready = (typeof b.isReady === 'function') ? b.isReady() : false;
              if (!ready) return b;
              var empty = false;
              try { var w = (typeof b.width === 'number') ? b.width : -1; if (w >= 0 && w <= 1) empty = true; } catch (e) {}
              if (!empty) { try { if (!b._image && !(b.__canvas && b.__canvas.width > 1)) empty = true; } catch (e) {} }
              if (!empty) return b;
              var tm2 = currentTilemap();
              if (tm2 && tm2.bitmaps) {
                for (var j = 0; j < tm2.bitmaps.length; j++) {
                  try {
                    if (tm2.bitmaps[j] === b) {
                      var f = repairOne(tm2, j, name, b);
                      return f || tm2.bitmaps[j];
                    }
                  } catch (e) {}
                }
              }
              dropPoisonedFromCache(im, name, b);
              var BitmapCtor2 = null;
              try { BitmapCtor2 = (typeof window.Bitmap !== 'undefined') ? window.Bitmap : (typeof Bitmap !== 'undefined' ? Bitmap : null); } catch (e) {}
              var fresh2 = null;
              // Build 132: never build a URL from an empty
              // name — the early return above already covers
              // it, this is the belt-and-braces.
              try { if (name && BitmapCtor2 && typeof BitmapCtor2.load === 'function') fresh2 = BitmapCtor2.load('img/tilesets/' + name + '.png'); } catch (e) {}
              return fresh2 || b;
            } catch (e) { return b; }
          };
        } catch (e) {}
      }
      function repairTilemapBitmaps() {
        try {
          var tm = currentTilemap();
          if (!tm || !tm.bitmaps || typeof tm.bitmaps.length !== 'number') return 0;
          var im = (typeof window.ImageManager !== 'undefined') ? window.ImageManager : null;
          if (!im || typeof im.loadTileset !== 'function') return 0;
          try { wrapLoadTileset(); } catch (e) {}
          var t = currentTilesets();
          // Build 132: index by the RAW tilesetNames array —
          // the compacted list misaligns tm.bitmaps[i] after
          // any blank slot (tilesetId 75 slot 2 blank would
          // get Modern_A4 - Walls loaded into slot 2). Blank
          // slots are skipped below, and a bitmap that IS the
          // shared empty bitmap is legitimate, never poisoned.
          var names = t.rawNames || t.names || [];
          var repaired = 0;
          var n = Math.min(tm.bitmaps.length, names.length);
          for (var i = 0; i < n; i++) {
            var nm = names[i];
            if (!nm) continue;
            var bm = null;
            try { bm = tm.bitmaps[i]; } catch (e) {}
            if (!bm) continue;
            try { if (isSharedEmptyBitmap(bm)) continue; } catch (e) {}
            var ready = false;
            try { ready = (typeof bm.isReady === 'function') ? bm.isReady() : false; } catch (e) {}
            if (!ready) continue;
            var empty = false;
            try { var w = (typeof bm.width === 'number') ? bm.width : -1; if (w >= 0 && w <= 1) empty = true; } catch (e) {}
            if (!empty) {
              try {
                var hi = !!bm._image;
                var cv = null;
                try { cv = bm.__canvas || null; } catch (e) {}
                if (!hi && !(cv && cv.width > 1)) empty = true;
              } catch (e) {}
            }
            if (!empty) continue;
            var fresh = null;
            try { fresh = repairOne(tm, i, nm, bm); } catch (e) { fresh = null; }
            if (!fresh) continue;
            try { tilemapRepairTotal++; imageReloadTotal++; } catch (e) {}
            repaired++;
          }
          if (repaired > 0) {
            // Tileset state lines at +0.5s/+1.5s after the repair,
            // for the five names (dumpTilesetStates covers all
            // names of the current map's tileset).
            try {
              var now2 = Date.now();
              tilesetDue.push({ at: now2 + 500, label: 'map' + t.mapId + '+repair+0.5s' });
              tilesetDue.push({ at: now2 + 1500, label: 'map' + t.mapId + '+repair+1.5s' });
            } catch (e) {}
          }
          // Retry up to 3 times (+1s/+2s/+3s) while any tilemap
          // bitmap is still ready-but-empty.
          try {
            var stillEmpty = false;
            var nn = Math.min(tm.bitmaps.length, names.length);
            for (var ri = 0; ri < nn; ri++) {
              try {
                var rb = tm.bitmaps[ri];
                if (!rb) continue;
                // Build 132: a blank slot (no name) and the
                // shared empty bitmap in it are legitimately
                // empty — they must not trigger a retry, or
                // every map with a blank slot would burn all
                // 3 retries on a slot that can never fill.
                try { if (!names[ri] || isSharedEmptyBitmap(rb)) continue; } catch (e) {}
                var rdy = (typeof rb.isReady === 'function') ? rb.isReady() : false;
                if (!rdy) continue;
                var rw = (typeof rb.width === 'number') ? rb.width : -1;
                if ((rw >= 0 && rw <= 1) || (!rb._image && !(rb.__canvas && rb.__canvas.width > 1))) { stillEmpty = true; break; }
              } catch (e) {}
            }
            if (stillEmpty) {
              var rk = tilemapRepairKey || 'x';
              var att = tilemapRepairAttempts[rk] || 0;
              if (att < 3 && !tilemapRepairPending[rk]) {
                tilemapRepairAttempts[rk] = att + 1;
                tilemapRepairPending[rk] = true;
                var delay = (att + 1) * 1000;
                setTimeout(function () {
                  try { tilemapRepairPending[rk] = false; } catch (e) {}
                  try { repairTilemapBitmaps(); } catch (e) {}
                }, delay);
              }
            }
          } catch (e) {}
          return repaired;
        } catch (e) { return 0; }
      }

      // Build 96 — cache-entry helpers shared by the
      // registry eviction and the _truncateCache hook. The
      // engine cache has three shapes: MV _items (a plain
      // object keyed by URL, values {bitmap, touch, key,
      // reservationId?}), MZ _items (a Map of the same
      // values), and the MZ cache itself being a Map (values
      // are bitmaps, or {bitmap} wrappers — handled both
      // ways). snapshotCacheEntries returns { key: bitmap }
      // for every entry; cacheHasKey / cacheDeleteKey test
      // and delete one key in whichever shape is present.
      // Never throws; a shape it cannot read yields an
      // empty snapshot / false.
      function snapshotCacheEntries(cache) {
        var out = {};
        try {
          var items = cache ? (cache._items || null) : null;
          if (items) {
            if (typeof Map !== 'undefined' && items instanceof Map) {
              items.forEach(function (it, k) {
                try { var b = (it && it.bitmap) ? it.bitmap : it; if (b && typeof b === 'object') out[k] = b; } catch (e) {}
              });
            } else {
              for (var k in items) {
                try { var it2 = items[k]; var b2 = (it2 && it2.bitmap) ? it2.bitmap : null; if (b2) out[k] = b2; } catch (e) {}
              }
            }
          } else if (cache && typeof Map !== 'undefined' && cache instanceof Map) {
            cache.forEach(function (v, k) {
              try { var b3 = (v && v.bitmap) ? v.bitmap : v; if (b3 && typeof b3 === 'object') out[k] = b3; } catch (e) {}
            });
          }
        } catch (e) {}
        return out;
      }
      function cacheHasKey(cache, key) {
        try {
          var items = cache ? (cache._items || null) : null;
          if (items) {
            if (typeof Map !== 'undefined' && items instanceof Map) return items.has(key);
            return key in items;
          }
          if (cache && typeof Map !== 'undefined' && cache instanceof Map) return cache.has(key);
        } catch (e) {}
        return false;
      }
      function cacheDeleteKey(cache, key) {
        try {
          var items = cache ? (cache._items || null) : null;
          if (items) {
            if (typeof Map !== 'undefined' && items instanceof Map) return !!items.delete(key);
            return delete items[key];
          }
          if (cache && typeof Map !== 'undefined' && cache instanceof Map) return !!cache.delete(key);
        } catch (e) {}
        return false;
      }

      // Build 65 — is the Pixi textureGC readable? On the
      // WebGL renderer it is (textureGC.count); on the Canvas
      // renderer there is no textureGC at all, so this is
      // false and the eviction takes the Canvas branch. Read
      // once per eviction (the renderer never changes mid-
      // session), not once per bitmap.
      function isTextureGCReadable() {
        try {
          var r = (typeof Graphics !== 'undefined') ? Graphics._renderer : null;
          return !!(r && r.textureGC && typeof r.textureGC.count === 'number');
        } catch (e) { return false; }
      }

      // Build 128 fix 1: delete the engine cache entry for a
      // bitmap about to be emptied, so the next loadBitmap
      // creates a fresh Bitmap instead of returning the
      // emptied one (build 127: menu art cleared while on
      // the map, the menu then reuses the poisoned cached
      // Bitmap and guardSkipped climbs). Key =
      // _generateCacheKey(path, hue) = path + ':' + hue
      // (rpg_managers.js); path = folder +
      // encodeURIComponent(filename) + '.png'. bm._url is
      // the DECODED path (Bitmap.load decodes it), so the
      // filename segment is re-encoded here. Hue is not
      // stored on the bitmap (rotateHue transforms pixels
      // in place), so hue 0 is tried first and the fallback
      // is an identity scan of the cache — only on a miss,
      // so the common path stays O(1). Deleting the entry
      // is engine-consistent: _truncateCache does exactly
      // `delete items[item.key]`. Returns true when an
      // entry was deleted. Never throws.
      // Build 130 fix 3: the engine cache key for a bitmap
      // (path + ':' + hue, rpg_managers.js), for logging and
      // for deleteCacheKeyForBitmap below. bm._url is the
      // DECODED path; the filename segment is re-encoded.
      // Returns '' when the bitmap has no URL. Never throws.
      function cacheKeyForBitmap(bm) {
        try {
          var url = null;
          try { url = bm._url || null; } catch (e) { url = null; }
          if (typeof url !== 'string' || !url) return '';
          var encPath = null;
          try {
            var slash = url.lastIndexOf('/');
            if (slash >= 0) encPath = url.slice(0, slash + 1) + encodeURIComponent(url.slice(slash + 1));
            else encPath = encodeURIComponent(url);
          } catch (e) { encPath = url; }
          return encPath + ':0';
        } catch (e) { return ''; }
      }
      function deleteCacheKeyForBitmap(bm) {
        try {
          var im = (typeof window.ImageManager !== 'undefined') ? window.ImageManager : null;
          if (!im) return false;
          var cache = im._imageCache || im._cache || null;
          if (!cache || !cache._items) return false;
          var items = cache._items;
          // Build 130: key computation is inline here (not via
          // cacheKeyForBitmap) so this function stays
          // self-contained for harness extraction — same
          // encoding as cacheKeyForBitmap above.
          var url = null;
          try { url = bm._url || null; } catch (e) { url = null; }
          if (typeof url !== 'string' || !url) return false;
          var encPath = null;
          try {
            var slash = url.lastIndexOf('/');
            if (slash >= 0) encPath = url.slice(0, slash + 1) + encodeURIComponent(url.slice(slash + 1));
            else encPath = encodeURIComponent(url);
          } catch (e) { encPath = url; }
          var key0 = encPath + ':0';
          var it0 = null;
          try { it0 = items[key0] || null; } catch (e) { it0 = null; }
          if (it0 && it0.bitmap === bm) {
            try { delete items[key0]; } catch (e) { return false; }
            return true;
          }
          for (var k in items) {
            try {
              var it = items[k];
              if (it && it.bitmap === bm) {
                try { delete items[k]; } catch (e) { return false; }
                return true;
              }
            } catch (e) {}
          }
          return false;
        } catch (e) { return false; }
      }

      // Build 65 — free a bitmap's decoded pixels without
      // touching any Pixi texture: clear the canvas to 1x1
      // when one exists and clear the Image src (via
      // _clearImgInstance when present — it clears the src,
      // nulls the handlers and reuses the Image element,
      // rpg_core.js:787 — else `_image.src = ''`). Returns
      // true when anything was freed. Never throws. Does NOT
      // read `__baseTexture` and never creates one.
      function clearImageAndCanvas(bm, path) {
        // Build 109 D/E: sequence-folder bitmaps are never
        // cleared under D; nothing is cleared under E.
        try {
          if (bisectPass) return false;
          if (bisectSeqEvictOff && bm && isSeqUrl(bm._url)) return false;
          // Build 113 ring: sequence frames are exempt from
          // general clearing; only the ring itself clears
          // them (path 'ring', bounded K=32).
          if (ringActive && path !== 'ring' && bm && isSeqUrl(bm._url)) return false;
        } catch (e) {}
        // Build 103 B — pin: do not clear a bitmap drawn
        // within the last 300 ms (or with a live PinUntil).
        // Returns false (nothing freed) so the caller does
        // not count it.
        try { if (isBitmapPinned(bm, drawNow())) return false; } catch (e) {}
        // Build 103 E — diagnostic: log the first 10 clears
        // of an element drawn in the last 2 s (URL, age since
        // last draw, owner touch age, reuse-pool length). The
        // pin above already refused recently-drawn elements,
        // so a line here means the element was drawn 300 ms–
        // 2 s ago or fell out of the 16-entry queue — a flood
        // here means the bound is too tight for the scene.
        try {
          if (recentDrawClearLogs < RECENT_DRAW_CLEAR_LOG_MAX) {
            var el2 = null;
            try { el2 = bm._image || null; } catch (e) { el2 = null; }
            if (!el2) { try { el2 = bm.__canvas || null; } catch (e) { el2 = null; } }
            if (el2 && !el2.__iosrpgmDrawClearLogged) {
              var da = null;
              try { da = el2.__iosrpgmDrawnAt; } catch (e) { da = null; }
              if (typeof da === 'number') {
                var age = drawNow() - da;
                if (age >= 0 && age <= RECENT_DRAW_CLEAR_WINDOW_MS) {
                  el2.__iosrpgmDrawClearLogged = true;
                  recentDrawClearLogs++;
                  var tAge = -1;
                  try { tAge = Date.now() - registryTouchOf(bm); } catch (e) { tAge = -1; }
                  var reuseLen2 = -1;
                  try {
                    var B2 = (typeof window.Bitmap !== 'undefined') ? window.Bitmap : null;
                    if (B2 && B2._reuseImages && typeof B2._reuseImages.length === 'number') reuseLen2 = B2._reuseImages.length;
                  } catch (e) {}
                  var u2 = '';
                  try { u2 = (typeof bm._url === 'string') ? bm._url : ''; } catch (e) { u2 = ''; }
                  send('memory', 'pin diagnostic: clearing an element drawn ' + Math.round(age) + ' ms ago (url=' + u2 + ' ownerTouchAge=' + tAge + 'ms reuse=' + reuseLen2 + ')');
                }
              }
            }
          }
        } catch (e) {}
        var freed = false;
        // Build 139: log silent emptiness — a bitmap that is
        // referenced by a displayed sprite or the tilemap
        // (live / tilemap / spriteset set, or drawn within
        // the last 10 s) is about to be emptied. Folder,
        // path, scene, map, size and owner — the line the
        // 138 audit was missing for the black maps. Capped
        // at 40 lines per session; the counter is uncapped.
        try {
          var __seLive = false, __seTm = false, __seSs = false, __seDrawn = false;
          try { var __seLs = liveSetFresh(); __seLive = !!(__seLs && __seLs.has(bm)); } catch (e) {}
          try { var __seTs = tilemapSetFresh(); __seTm = !!(__seTs && __seTs.has(bm)); } catch (e) {}
          try { var __seSs2 = spritesetSetFresh(); __seSs = !!(__seSs2 && __seSs2.has(bm)); } catch (e) {}
          try {
            var __seEl = bm._image || bm.__canvas || null;
            if (__seEl && typeof __seEl.__iosrpgmDrawnAt === 'number' && (drawNow() - __seEl.__iosrpgmDrawnAt) <= 10000) __seDrawn = true;
          } catch (e) {}
          if (__seLive || __seTm || __seSs || __seDrawn) {
            var __seW0 = -1, __seH0 = -1;
            try { __seW0 = bm.width; __seH0 = bm.height; } catch (e) {}
            var __seUrl0 = '';
            try { __seUrl0 = (typeof bm._url === 'string') ? bm._url : ''; } catch (e) {}
            // Build 142: classify before counting. Title art
            // (img/titles1/) is expected teardown when the
            // game leaves the title — it was 39 of the 46 in
            // the 141 run-1 log and drowned the layer signal,
            // so it is counted separately. layer = a layer
            // of a live tilemap (current/next/stack); a
            // layer-sized (1536x1104, engine _createLayers:
            // screen+margin) bitmap with no live holder is an
            // orphan layer from a dead tilemap.
            var __seKind = 'canvas', __seOrphan = 0;
            try {
              if (__seUrl0 && __seUrl0.indexOf('img/titles1/') >= 0) __seKind = 'title';
              else if (tilemapHoldingLayer(bm)) __seKind = 'layer';
              else if (!__seUrl0 && __seW0 === 1536 && __seH0 === 1104) { __seKind = 'layer'; __seOrphan = 1; }
            } catch (e) {}
            try {
              if (__seKind === 'title') silentEmptyTitlesTotal++;
              else silentEmptyTotal++;
              // Build 144: tally per kind / per folder (see
              // the var note above).
              try {
                silentEmptyByKind[__seKind] = (silentEmptyByKind[__seKind] || 0) + 1;
                var __seFolder = '(no url)';
                try {
                  if (__seUrl0) { var __fp = __seUrl0.split('/'); __seFolder = (__fp.length >= 2) ? (__fp[0] + '/' + __fp[1]) : __seUrl0; }
                } catch (e2) {}
                silentEmptyByFolder[__seFolder] = (silentEmptyByFolder[__seFolder] || 0) + 1;
              } catch (e) {}
            } catch (e) {}
            if (silentEmptyLogs < 50) {
              silentEmptyLogs++;
              var __seW = __seW0, __seH = __seH0;
              var __seOwner = '';
              try { __seOwner = spritesetOwnerDesc(bm); } catch (e) {}
              var __seMap = -1;
              try { __seMap = (typeof $gameMap !== 'undefined' && $gameMap) ? $gameMap._mapId : -1; } catch (e) {}
              var __seUrl = __seUrl0;
              try { if (__seUrl) { var __at = __seUrl.indexOf('img/'); if (__at >= 0) __seUrl = __seUrl.slice(__at); } } catch (e) {}
              send('evictlog', 'silent-empty: ' + (__seUrl || '(no url)') + ' ' + __seW + 'x' + __seH + ' kind=' + __seKind + ' orphan=' + __seOrphan + ' owner=' + (__seOwner || 'unknown') + ' live=' + (__seLive ? 1 : 0) + ' tilemap=' + (__seTm ? 1 : 0) + ' spriteset=' + (__seSs ? 1 : 0) + ' drawn10s=' + (__seDrawn ? 1 : 0) + ' path=' + path + ' scene=' + currentSceneName() + ' mapId=' + __seMap);
            }
            // Build 144: per-kind / per-folder tally into the
            // diagnostics file — emitted when a new kind or
            // folder first appears, and every 50 empties, so
            // the tally survives even when the first-50 line
            // cap is spent.
            try {
              var __seTotal2 = silentEmptyTotal + silentEmptyTitlesTotal;
              var __seKeys = 0;
              for (var __kk in silentEmptyByKind) __seKeys++;
              for (var __fk2 in silentEmptyByFolder) __seKeys++;
              if (__seKeys !== silentEmptySummaryKeys || (__seTotal2 % 50 === 0 && __seTotal2 !== silentEmptySummaryTotal)) {
                silentEmptySummaryKeys = __seKeys;
                silentEmptySummaryTotal = __seTotal2;
                var __kp = [], __fp2 = [];
                for (var __k2 in silentEmptyByKind) __kp.push(__k2 + ':' + silentEmptyByKind[__k2]);
                for (var __f2 in silentEmptyByFolder) __fp2.push(__f2 + ':' + silentEmptyByFolder[__f2]);
                send('evictlog', 'silent-empty summary: total=' + __seTotal2 + ' kinds={' + __kp.join(',') + '} folders={' + __fp2.join(',') + '}');
              }
            } catch (e) {}
          }
        } catch (e) {}
        // Build 145: bust-clear canary — a picture bitmap
        // cleared while still recently drawn (or recently
        // loaded) is the build-144 defect; the sweep should
        // never pick it now (see isBustProtected), so a line
        // here means a path bypassed the sweep checks.
        // Capped at 20 lines per session; the counter is
        // uncapped and rides the heap line as
        // bustClearedRecent.
        try {
          var __bcUrl = '';
          try { __bcUrl = (typeof bm._url === 'string') ? bm._url : ''; } catch (e) {}
          if (__bcUrl && __bcUrl.indexOf('img/pictures/') >= 0) {
            var __bcDrawn = -1, __bcLoaded = -1;
            try { __bcDrawn = drawnMsAgoOf(bm); } catch (e) { __bcDrawn = -1; }
            try { __bcLoaded = loadedMsAgoOf(bm); } catch (e) { __bcLoaded = -1; }
            if ((__bcDrawn >= 0 && __bcDrawn < BUST_DRAWN_WINDOW_MS) ||
                (__bcLoaded >= 0 && __bcLoaded < BUST_LOADED_WINDOW_MS)) {
              try { bustClearedRecentTotal++; } catch (e) {}
              if (bustClearedRecentLogs < 20) {
                bustClearedRecentLogs++;
                var __bcMap = -1;
                try { __bcMap = (typeof $gameMap !== 'undefined' && $gameMap) ? $gameMap._mapId : -1; } catch (e) {}
                var __bcU = __bcUrl;
                try { var __at = __bcU.indexOf('img/'); if (__at >= 0) __bcU = __bcU.slice(__at); } catch (e) {}
                send('evictlog', 'bust cleared recent: ' + __bcU + ' drawnMsAgo=' + __bcDrawn + ' loadedMsAgo=' + __bcLoaded + ' path=' + path + ' scene=' + currentSceneName() + ' mapId=' + __bcMap);
              }
            }
          }
        } catch (e) {}
        // Build 143: stamp every clear with its provenance so
        // dumpSceneBitmaps can name who emptied a still-live
        // bitmap (the 142 run-1 character/picture cases had no
        // clear line in the retained window — they were cleared
        // while not live/drawn, so the silent-empty log never
        // fired for them). Diagnostic only; the stamp is a
        // plain object on the bitmap.
        try {
          var __lcDrawn = false;
          try {
            var __lcEl = bm._image || bm.__canvas || null;
            if (__lcEl && typeof __lcEl.__iosrpgmDrawnAt === 'number' && (drawNow() - __lcEl.__iosrpgmDrawnAt) <= 10000) __lcDrawn = true;
          } catch (e2) {}
          var __lcMap = -1;
          try { __lcMap = (typeof $gameMap !== 'undefined' && $gameMap) ? $gameMap._mapId : -1; } catch (e2) {}
          bm.__iosrpgmLastClear = { path: path, scene: currentSceneName(), map: __lcMap, t: Date.now(), drawn: __lcDrawn };
        } catch (e) {}
        // Build 129 fix 3: remember whether this bitmap was
        // a loaded, image-backed bitmap before the clear, so
        // a still-live one can be re-requested below. (Never
        // 'none' — see the fix-3 note at the re-request.)
        var __clearHadImage = false;
        var __clearWasLoaded = false;
        try { __clearHadImage = !!bm._image; } catch (e) {}
        try { __clearWasLoaded = (bm._loadingState === 'loaded'); } catch (e) {}
        try {
          var cv = null;
          try { cv = bm.__canvas || null; } catch (e) { cv = null; }
          if (cv) { cv.width = 1; cv.height = 1; freed = true; }
        } catch (e) {}
        try {
          if (bm._image) {
            // Build 102 — tag the Image with its reload URL
            // BEFORE clearing, so the drawImage guard can
            // re-fetch it (see the guard at the top of this
            // IIFE). bm._url is the cache key / relative URL
            // (it resolves against the local server). Reset
            // the reloading flag so a re-cleared image can
            // reload again.
            try {
              if (!bisectPurgeFix && typeof bm._url === 'string' && bm._url) {
                bm._image.__iosrpgmReloadUrl = bm._url;
                bm._image.__iosrpgmReloading = false;
                // Build 103 C — remember the owner, so a
                // re-fetch can refresh its touch (the tag
                // lives on the pooled element, the owner is
                // the bitmap that was cleared).
                try {
                  if (typeof WeakRef !== 'undefined') bm._image.__iosrpgmOwnerRef = new WeakRef(bm);
                } catch (e) {}
              }
            } catch (e) {}
            // Build 111 F: mark purged BEFORE clearing, only
            // for a loaded bitmap with an image and no canvas
            // of its own (canvas bitmaps keep their pixels
            // path; engine's own purge does exactly this
            // state-then-clear in _onLoad).
            // Build 113 scope (Claude): sequence-only and
            // scene-gated — never Boot/Title/Load, never a
            // still-loading bitmap (loaded check). Non-
            // sequence purge caused the Continue hang (F+D).
            // Ring clears set purge-state in ringEnforce.
            try {
              if (bisectPurgeFix && path !== 'ring' && isSeqUrl(bm._url) && !purgeSceneGated() &&
                  bm._loadingState === 'loaded' && bm._image && !bm.__canvas) {
                bm._loadingState = 'purged';
                purgeClearsTotal++;
              }
            } catch (e) {}
            // Build 128 fix 1: BEFORE _clearImgInstance
            // nulls bm._image (below), delete this bitmap's
            // engine cache entry so the next loadBitmap
            // creates a fresh Bitmap instead of returning the
            // emptied one. Sequence bitmaps and ring clears
            // are excluded (F purge / the ring own those).
            // Build 129: the 'none' marking that used to sit
            // here is REMOVED (Claude's correction to the
            // build-128 proposal): MV isReady() returns true
            // for 'loaded' AND 'none' (rpg_core.js:955), so a
            // bitmap marked 'none' looks ready, draws empty,
            // and is never re-requested — exactly the
            // build-128 menu dumps (state=none ready=true
            // img=false 1x1, noneMarked=250). A cleared
            // bitmap keeps state 'loaded' now; the next
            // consumer gets a fresh Bitmap via the deleted
            // cache key, and a still-live holder is
            // re-requested below instead.
            try {
              if (path !== 'ring' && !isSeqUrl(bm._url) &&
                  (bm._loadingState === 'loaded' || bm._loadingState === 'none')) {
                var __keyDeleted = false;
                try { __keyDeleted = deleteCacheKeyForBitmap(bm); } catch (e) { __keyDeleted = false; }
                if (__keyDeleted) {
                  try { clearPathCounts.cache++; cacheKeyDeletedTotal++; } catch (e) {}
                }
                try { bm._image.__iosrpgmReloadUrl = bm._url || ''; } catch (e) {}
                try { bm._image.__iosrpgmReloading = false; } catch (e) {}
                try { if (typeof WeakRef !== 'undefined') bm._image.__iosrpgmOwnerRef = new WeakRef(bm); } catch (e) {}
              }
            } catch (e) {}
            // Build 129 fix 4: idempotent clear. The engine's
            // _clearImgInstance dereferences this._image
            // unguarded (this._image.src = ''), so calling it
            // on an already-cleared bitmap throws — skip it
            // when there is no image to clear.
            if (typeof bm._clearImgInstance === 'function') {
              if (bm._image) {
                inOurClear = true;
                try { bm._clearImgInstance(); } finally { inOurClear = false; }
              }
              // Build 129 fix 4: never leave a URL-backed
              // bitmap with _image null after a clear. Plugin
              // code (CBR_imgFusion check:
              // bitmap._image.removeEventListener) and the
              // engine's own _onLoad/decode touch _image
              // unguarded — null throws TypeError (build-128
              // run1). A detached new Image() (no src) is
              // harmless: hasImg checks require src, isReady()
              // ignores _image, and _requestImage replaces it
              // outright. Canvas bitmaps (no _url) keep
              // _image null by design — their width getter
              // falls back to _canvas.width, which a detached
              // Image would break (width 0).
              try { if (!bm._image && typeof bm._url === 'string' && bm._url) bm._image = new Image(); } catch (e) {}
            }
            else { try { bm._image.src = ''; } catch (e2) {} }
            freed = true;
          }
        } catch (e) {}
        // Build 129 fix 3: a cleared bitmap still referenced
        // by a live sprite — or a menu-scene bitmap, whose
        // GIF frames sit in Drill's preload arrays rather
        // than the live set — must not stay empty.
        // Re-request its image into the SAME bitmap via
        // _requestImage (see reRequestBitmap), so sprites
        // holding it redraw on load. Never mark 'none' (see
        // above). Sequence/ring clears are excluded.
        try {
          if (freed && __clearHadImage && __clearWasLoaded && path !== 'ring' && !isSeqUrl(bm._url)) {
            var __liveRef = false;
            try { var __ls2 = liveSetFresh(); if (__ls2 && __ls2.has(bm)) __liveRef = true; } catch (e) {}
            if (!__liveRef) { try { if (isMenuProtectedUrl(bm._url) && menuSceneRecent()) __liveRef = true; } catch (e) {} }
            if (__liveRef) reRequestBitmap(bm, 'clear:' + path);
          }
        } catch (e) {}
        // Build 129 fix 4: never leave a URL-backed bitmap
        // with _image null after ANY clear path in this
        // function — including the canvas-only branch above,
        // where the image block never ran (a previously
        // cleared bitmap still has its canvas). Same reason
        // as the detached Image at the _clearImgInstance
        // call; canvas bitmaps (no _url) are untouched.
        try { if (bm._url && !bm._image) bm._image = new Image(); } catch (e) {}
        // Build 126: log EVERY clear (URL, path, scene) on
        // the reserved 'evictlog' quota — the 125 tilesets
        // were emptied by a path the 15-cap non-seq log never
        // named. Ring clears excluded: the ring has its own
        // counters (ringClears).
        // Build 127: for a no-URL path=registry clear (152x
        // in the build-126 log, caller unnamed), also log the
        // call stack once per distinct stack (max 10/session)
        // so the caller of the bulk clear is named.
        try {
          if (freed && path !== 'ring') {
            evictLogTotal++;
            // Build 130 fix 3: name the unnamed clears — for
            // a (no url) clear or a truncate clear, log the
            // engine cache key, the image src, and whether
            // the bitmap is in the live tilemap, so the
            // emptier of a poisoned bitmap is identifiable
            // even when bm._url is gone (build-129: no
            // per-URL clear line existed for the six).
            var __extra130 = '';
            try {
              if (!bm._url || path === 'truncate') {
                var __ck130 = '';
                try { __ck130 = cacheKeyForBitmap(bm) || ''; } catch (e) {}
                var __src130 = '';
                try { __src130 = (bm._image && typeof bm._image.src === 'string') ? bm._image.src : ''; } catch (e) {}
                if (__src130) { try { __src130 = __src130.slice(-160); } catch (e) {} }
                var __inTm130 = false;
                try { var __tm130b = tilemapSetFresh(); __inTm130 = !!(__tm130b && __tm130b.has(bm)); } catch (e) {}
                // Build 139: a (no url) clear is a canvas-only
                // bitmap — name its size, its owner, and
                // whether it was in the live / tilemap /
                // spriteset sets at clear time. Never clear
                // anonymously again.
                var __wh139 = '?x?';
                try { __wh139 = bm.width + 'x' + bm.height; } catch (e) {}
                var __own139 = '';
                try { __own139 = spritesetOwnerDesc(bm); } catch (e) {}
                var __inLive139 = false, __inSs139 = false;
                try { var __ls139 = liveSetFresh(); __inLive139 = !!(__ls139 && __ls139.has(bm)); } catch (e) {}
                try { var __ss139b = spritesetSetFresh(); __inSs139 = !!(__ss139b && __ss139b.has(bm)); } catch (e) {}
                __extra130 = ' key=' + (__ck130 || '-') + ' src=' + (__src130 || '-') + ' inTilemap=' + __inTm130 + ' ' + __wh139 + ' owner=' + (__own139 || 'unknown') + ' inLiveSet=' + (__inLive139 ? 1 : 0) + ' inTilemapSet=' + (__inTm130 ? 1 : 0) + ' inSpritesetSet=' + (__inSs139 ? 1 : 0);
              }
            } catch (e) {}
            send('evictlog', 'clear: ' + (bm._url || '(no url)') + ' path=' + path + ' scene=' + currentSceneName() + ' started=' + sceneStartedNow() + __extra130);
            if (path === 'registry' && !bm._url) {
              try {
                var __stk = [];
                try { __stk = String(new Error().stack || '').split('\n').slice(1, 5); } catch (e) {}
                var __key = __stk.join('|').slice(0, 300);
                if (__key && !clearStackSeen[__key] && clearStackSeenCount < 10) {
                  clearStackSeen[__key] = true;
                  clearStackSeenCount++;
                  send('evictlog', 'clear-stack: ' + __stk.join(' | '));
                }
              } catch (e) {}
            }
          }
        } catch (e) {}
        // Build 119b: name the first 15 non-sequence clears (url, path, scene).
        try {
          if (freed && !isSeqUrl(bm._url) && nonSeqClearLogs < 15) {
            nonSeqClearLogs++;
            send('scenedump', 'non-seq clear: ' + (bm._url || '(no url)') + ' path=' + path + ' scene=' + currentSceneName() + ' started=' + sceneStartedNow());
          }
        } catch (e) {}
        // Build 103 D — count the clear against its URL.
        try {
          if (freed && typeof bm._url === 'string' && bm._url) noteClearForUrl(bm._url);
        } catch (e) {}
        // Build 109: per-path clear counter.
        try {
          if (freed) {
            var cp = (path && clearPathCounts.hasOwnProperty(path)) ? path : 'other';
            clearPathCounts[cp]++;
          }
        } catch (e) {}
        return freed;
      }

      function destroyBitmap(bm, liveSet, canvasMode, path) {
        try {
          if (!bm) return false;
          // Build 141: direct (uncached) layer check. The 1 s-cached
          // live/tilemap/spriteset sets go stale across a map transfer
          // (SceneManager.goto creates a new Scene_Map + Tilemap; the
          // load-burst sync eviction runs inside the stale window), so
          // a just-created layer bitmap is in NO set at clear time
          // (build-140 run 1: silentEmpty=79, all (no url), map-sized,
          // drawn10s=1, live/tilemap/spriteset 0). Read the CURRENT
          // tilemap's layers by field, no cache: a layer canvas is
          // never a victim on any path.
          try {
            var __tm141 = currentTilemap();
            if (__tm141) {
              if ((__tm141._lowerBitmap && __tm141._lowerBitmap === bm) ||
                  (__tm141._upperBitmap && __tm141._upperBitmap === bm)) return false;
            }
          } catch (e) {}
          // Build 142: same, for tilemaps buried in the
          // scene stack (Menu/Load pushed over Scene_Map).
          // currentTilemap() reads _scene/_nextScene only,
          // so a buried map's layers were protected only by
          // the 1 s-cached spriteset set. Refuse-only: it
          // can delay freeing ~14 MB of buried layers, never
          // black-screen anything.
          try { if (tilemapHoldingLayer(bm)) return false; } catch (e) {}
          // Build 130 fix 1: never clear a bitmap the live
          // tilemap holds, by identity — the tilemap keeps
          // its bitmap objects and never re-requests them, so
          // clearing one poisons the map until the repair
          // heals it (build-129: six tilesets). Checked here,
          // in destroyBitmap itself, so it covers every path
          // (registry, cache, truncate) even when a caller's
          // live set is a stale 1 s cache. The tilemap set is
          // cached 1 s like the live set (tilemapSetFresh).
          try { var __tm130 = tilemapSetFresh(); if (__tm130 && __tm130.has(bm)) return false; } catch (e) {}
          // Build 139: same, for the spriteset protected
          // set — the Tilemap's layer canvases
          // (_lowerBitmap/_upperBitmap), character sprites
          // and picture sprites, read directly from the
          // spriteset by field (see liveSpritesetBitmaps).
          // A cleared layer canvas stays black (the tilemap
          // repaints only on demand), so it is never a
          // victim on any path.
          try { var __ss139 = spritesetSetFresh(); if (__ss139 && __ss139.has(bm)) return false; } catch (e) {}
          // Build 145: bust protection — a bitmap drawn in
          // the last ~60 s, loaded < ~30 s ago, or named by
          // the current pictures is never cleared on any
          // path (see isBustProtected). Build 151: ANY
          // picture bitmap (img/pictures/) is never cleared,
          // regardless of when it was drawn or loaded — a
          // dialogue bust is hidden between lines and
          // re-shown after a gap longer than the windows, and
          // the sweep was clearing it and the guard could not
          // repair it (build 150 run). Checked here, in
          // destroyBitmap itself, so it covers every path
          // (registry, cache, truncate) even when a caller's
          // protection set is a stale 1 s cache. Refuse-only:
          // pictures are 13 bitmaps / 14 MB against ~1.3 G px
          // of registry, so never freeing one costs almost
          // nothing and never black-screens anything.
          try { if (isBustProtected(bm)) return false; } catch (e) {}
          // Build 103 B — pin: a bitmap drawn within the last
          // 300 ms (or with a live PinUntil) is never cleared,
          // on any path (registry eviction, _truncateCache
          // hook, cache eviction). Checked here, before the
          // WebGL texture destroy below — a pinned bitmap's
          // texture must not be destroyed either. Returning
          // false means "not freed", so the caller does not
          // count it.
          try { if (isBitmapPinned(bm, drawNow())) return false; } catch (e) {}
          var bt = null;
          try { bt = bm.__baseTexture || null; } catch (e) { bt = null; }
          if (bt) {
            if (!canvasMode) {
              // WebGL path (build 63/64, unchanged): destroy
              // ONLY when the texture has not been BOUND for
              // more than DESTROY_IDLE_FRAMES (120 = 2 s). A
              // texture being drawn has `touched` refreshed on
              // every bind, so the working set is never
              // destroyed. If the GC count or the touched
              // stamp cannot be read, fail closed.
              var gcCount = -1, touched = -1;
              try {
                var r = (typeof Graphics !== 'undefined') ? Graphics._renderer : null;
                if (r && r.textureGC && typeof r.textureGC.count === 'number') gcCount = r.textureGC.count;
              } catch (e) {}
              try { touched = (typeof bt.touched === 'number') ? bt.touched : -1; } catch (e) { touched = -1; }
              if (gcCount < 0 || touched < 0) return false;
              if (gcCount - touched <= DESTROY_IDLE_FRAMES) return false;
              try { if (typeof bt.destroy === 'function') bt.destroy(); } catch (e) {}
              clearImageAndCanvas(bm, path);
              destroyedTotal++;
              return 'texture';
            }
            // Canvas path (build 65): there is no textureGC
            // and no `touched` to read, so the live set is
            // the ONLY guard. Null live set (unknown) fails
            // closed — clear nothing. A live bitmap is
            // skipped. Otherwise clear the Image src + canvas:
            // the decoded pixels live ONLY in the _image here
            // (decode() created the BaseTexture from the
            // Image, no canvas), so this is the freeing that
            // builds 63/64 never did. Counted separately as
            // images freed, NOT in texDestroyed/canvasFreed.
            // The BaseTexture itself is NOT destroyed: it
            // holds no pixels on Canvas (its source is the
            // now-cleared Image).
            if (!liveSet) return false;
            if (liveSet.has(bm)) { sweepLiveSkipped++; return false; }
            if (clearImageAndCanvas(bm, path)) { imagesFreedTotal++; return 'image'; }
            return false;
          }
          // No BaseTexture.
          if (canvasMode) {
            // Canvas path: same live-set guard as above. A
            // bitmap with no BaseTexture, no canvas and no
            // Image frees nothing and is counted in neither
            // counter.
            if (!liveSet) return false;
            if (liveSet.has(bm)) { sweepLiveSkipped++; return false; }
            if (clearImageAndCanvas(bm, path)) { canvasFreedTotal++; return 'canvas'; }
            return false;
          }
          // WebGL path, no BaseTexture (build 64, unchanged):
          // clear the canvas to 1x1 and the Image src anyway.
          // Safety: eviction picks the OLDEST entries by
          // cache `touch`, and a bitmap about to be drawn for
          // the first time was requested within the last frame
          // or two, so it is the NEWEST entry, not an
          // eviction candidate.
          if (clearImageAndCanvas(bm, path)) { canvasFreedTotal++; return 'canvas'; }
          return false;
        } catch (e) { noteEvictCaught('destroyBitmap', e); return false; }
      }

      // Build 63 — Pixi GC idle time. The Pixi SETTINGS default
      // is GC_MAX_IDLE = 3600 (60 s), but MV's own
      // Graphics._createRenderer sets renderer.textureGC.maxIdle
      // = 1 — the live GC is already maximally aggressive, so
      // this NEVER raises it: the settings default is set to
      // 1200 (for any future renderer) and the live GC's
      // maxIdle is only clamped DOWN to 1200, never up. Called
      // at install and at the start of every sweep, so it takes
      // effect even if the renderer is created after install.
      var GC_MAX_IDLE_TARGET = 1200;
      function applyPixiGCIdle() {
        try {
          if (typeof PIXI !== 'undefined' && PIXI.settings) PIXI.settings.GC_MAX_IDLE = GC_MAX_IDLE_TARGET;
        } catch (e) {}
        try {
          var r = (typeof Graphics !== 'undefined') ? Graphics._renderer : null;
          if (r && r.textureGC && typeof r.textureGC.maxIdle === 'number' && r.textureGC.maxIdle > GC_MAX_IDLE_TARGET) r.textureGC.maxIdle = GC_MAX_IDLE_TARGET;
        } catch (e) {}
      }

      // Build 63 — synchronous eviction in the load/reserve
      // hooks. The sweep runs every 5 s, but the load BURST
      // is ~270 images/s (not the ~13/s session average), so
      // up to ~1,350 new items (~1.4B nominal px) can
      // accumulate between sweeps and blow past the cap. After
      // the original reserve/load, if the cache is over 1.5x
      // the cap, run evictToCap synchronously right here (the
      // SAME function, same destroy-on-evict) instead of
      // waiting for the 5 s sweep. The stats read is a full
      // cache scan, so it runs at most once per 25 hook calls
      // — a burst of 270/s still checks ~11x/s, while
      // steady-state loads under the cap never trigger it.
      // Build 107: the build-106 log sampled regPx at 230M
      // mid-burst (2.3x cap) — checks/freeing lagged inflow
      // (and the hot clog shrank the victim pool; fixed
      // above). HOOK_CHECK_EVERY drops 25 -> 5, and a large
      // hook load while the last known regPx is over cap
      // checks immediately (at most one immediate sync
      // eviction per 50 ms), evicting the registry back to
      // cap instead of waiting for the 1.5x threshold. A
      // sequence-folder load counts as large even before
      // decode reveals its px (width is 0 until decoded, so
      // a px-only test would never fire during the burst).
      // Caps unchanged.
      var HOOK_CHECK_EVERY = 5;
      var hookLoads = 0;
      var lastImmediateSyncAt = 0;
      function maybeEvictSync(im, bm, folder) {
        try {
          if (bisectPass) return; // Build 109 E: no sync eviction.
          // Build 66: never let a warm-up load trigger a sync
          // eviction — the warm-up checks the cap itself, and
          // its loads are opportunistic, not load pressure.
          if (warmingUp) return;
          hookLoads++;
          var immediate = false;
          try {
            var loadPx = (bm && typeof bm.width === 'number' && typeof bm.height === 'number')
              ? bm.width * bm.height : 0;
            var largeLoad = loadPx >= LARGE_PX ||
              String(folder || '').indexOf('Special__actionSeq') !== -1;
            var nowMs = Date.now();
            if (largeLoad && lastKnownRegPx > MAX_PX &&
                nowMs - lastImmediateSyncAt >= 50) {
              immediate = true;
              lastImmediateSyncAt = nowMs;
            }
          } catch (e) { immediate = false; }
          if (!immediate && hookLoads < HOOK_CHECK_EVERY) return;
          hookLoads = 0;
          // Build 96: the sync trigger is the REGISTRY, not
          // the cache — the cache's nominal-px total collapses
          // to ~0 once its entries are cleared 1x1 bitmaps
          // (build 65/67 crash logs: 300 items / 300 px at
          // ~30 s, frozen until the kill), so the old cache
          // check never fired. regPx counts ALL retained
          // bitmaps holding data, cache or not, so a burst
          // still triggers prompt freeing. The cache 1.5x
          // check stays as a SECONDARY trigger (it bounds
          // the cache ITEM count, which the registry path
          // does not); either trigger runs its own path.
          var rs = registryStats();
          // Build 107: an immediate large-load check evicts
          // at cap, not 1.5x cap, so sampled peak regPx
          // stays near the cap during a burst.
          var regOver = !!(rs && rs.px > (immediate ? MAX_PX : MAX_PX * 1.5));
          var nums = cacheNumbers();
          var cacheOver = !!(nums && (nums.items > MAX_ITEMS * 1.5 || nums.pixels > MAX_PX * 1.5));
          if (!regOver && !cacheOver) return;
          // Reset the per-eviction counters before either
          // path runs: evictToCap resets the shared ones
          // itself, but it may not run (cache under caps),
          // and the registry path does not touch them — so
          // without this reset a registry-only sync eviction
          // would log the previous eviction's numbers.
          sweepDestroyed = 0; sweepCanvasFreed = 0; sweepImagesFreed = 0;
          sweepLiveSkipped = 0; sweepLiveCount = 0;
          sweepRegFreed = 0; sweepRegEvicted = 0;
          var regBeforePx = rs ? rs.px : 0;
          var ev = 0, regEv = 0;
          // Cache path FIRST (like sweep): it bounds the
          // cache ITEM count and evicts the oldest cache
          // entries — including any the registry does not
          // know (a bitmap put in the cache without going
          // through reserve/load) — while the cache is over
          // its caps. The registry path then bounds all
          // retained decoded images. Registry-first would
          // bring the cache to its caps and the cache path's
          // own re-check would return 0, leaving an
          // unregistered cache bitmap in place.
          if (cacheOver) ev = evictToCap(im);
          if (regOver) regEv = evictRegistryToCap(im);
          // Build 68: cumulative evictions (diagnostic).
          try { evictedTotal += ev + regEv; } catch (e) {}
          // The sync path logs its own line (evictToCap
          // itself does not log — only sweep() does), so the
          // next OOM investigation can tell the hook fired
          // instead of the 5 s sweep.
          if (ev > 0 || regEv > 0 || sweepRegFreed > 0) {
            // Build 66: a sync eviction is the burst
            // signal the warm-up checks (no burst in the
            // last 5 s).
            try { lastSyncEvictAt = Date.now(); } catch (e) {}
            send('memory', 'cache sweep: sync eviction in hook — evicted ' + ev + ' entries (over 1.5x cap), registry freed ' + sweepRegFreed + ' bitmap(s) / deleted ' + sweepRegEvicted + ' entr(ies) (regPx ' + regBeforePx + ' -> ' + registryStats().px + '), truncateHook freed ' + truncateFreedTotal + ' total, destroyed ' + sweepDestroyed + ' texture(s), freed ' + sweepCanvasFreed + ' canvas(es), freed ' + sweepImagesFreed + ' image(s), live=' + sweepLiveCount + ' skipped=' + sweepLiveSkipped + ', ' + cacheStatsText() + ', ' + registryStatsText() + ', ' + hotStatsText());
          }
        } catch (e) { noteEvictCaught('maybeEvictSync', e); }
      }

      // Build 63 — the real live stores for the memory
      // diagnostic: Pixi managed-texture count + total texture
      // pixels + GC count and maxIdle + total textures
      // destroyed by this build's sweeper. Reads only, never
      // mutates. Keys are omitted when unavailable (no
      // renderer yet, Canvas renderer with no textureGC, or a
      // Pixi without _managedTextures). Total texture pixels
      // is the sum of width*height across the managed
      // textures; a texture without numeric width/height is
      // skipped, and the key is omitted when none qualify.
      //
      // Build 64 — renderer reachability: the build 63 Pixi
      // diagnostic produced NO numbers at all on device
      // (pixiManaged / texPx / gcCount / gcMaxIdle appear
      // ZERO times in the 2026-12-09 09:57 PST session logs;
      // only texDestroyed = 0 came through), so the next log
      // must say WHY instead of guessing. This reader now
      // also reports whether `Graphics` exists at all, whether
      // `Graphics._renderer` exists, the renderer TYPE
      // (WebGL vs Canvas — from the constructor name, with a
      // textureGC/textureManager fallback for a renderer whose
      // constructor name is unfamiliar), and whether
      // textureGC / textureManager exist. `renderer=none`
      // means there is no renderer; `renderer=canvas` means a
      // Canvas renderer, which has neither textureGC nor
      // textureManager, so the Pixi fields will stay empty
      // permanently and the diagnostic says so rather than
      // silently omitting them. `graphics=no` is reported only
      // when Graphics itself is missing (otherwise the
      // renderer field already distinguishes "no renderer"
      // from "Canvas renderer"). Total canvases freed by the
      // no-BaseTexture path is reported alongside
      // texDestroyed, so the two freeing paths stay
      // distinguishable in the log.
      window.__iosrpgmPixiStores = function () {
        try {
          var out = {};
          var graphics = false;
          var r = null;
          try { graphics = (typeof Graphics !== 'undefined') && !!Graphics; } catch (e) { graphics = false; }
          try { r = graphics ? (Graphics._renderer || null) : null; } catch (e) { r = null; }
          if (!graphics) out.graphics = 'no';
          var rt = 'none';
          var hasGC = false, hasMgr = false;
          if (r) {
            var cn = '';
            try { cn = (r.constructor && r.constructor.name) ? String(r.constructor.name) : ''; } catch (e) {}
            if (/WebGL/i.test(cn)) rt = 'webgl';
            else if (/Canvas/i.test(cn)) rt = 'canvas';
            else if (r.textureGC || r.textureManager) rt = 'webgl';
            else rt = 'unknown';
            try { hasGC = !!r.textureGC; } catch (e) {}
            try { hasMgr = !!r.textureManager; } catch (e) {}
          }
          out.renderer = rt;
          out.texGC = hasGC ? 'yes' : 'no';
          out.texMgr = hasMgr ? 'yes' : 'no';
          if (r) {
            try {
              var tm = r.textureManager || null;
              if (tm && tm._managedTextures && typeof tm._managedTextures.length === 'number') {
                out.managed = tm._managedTextures.length;
                var totalPx = 0, seen = 0;
                for (var mi = 0; mi < tm._managedTextures.length; mi++) {
                  var tx = tm._managedTextures[mi];
                  if (tx && typeof tx.width === 'number' && typeof tx.height === 'number') { totalPx += tx.width * tx.height; seen++; }
                }
                if (seen > 0) out.texPx = totalPx;
              }
            } catch (e) {}
            try {
              var gc = r.textureGC || null;
              if (gc) {
                if (typeof gc.count === 'number') out.gcCount = gc.count;
                if (typeof gc.maxIdle === 'number') out.gcMaxIdle = gc.maxIdle;
              }
            } catch (e) {}
          }
          try { out.texDestroyed = destroyedTotal; } catch (e) {}
          try { out.canvasFreed = canvasFreedTotal; } catch (e) {}
          try { out.imagesFreed = imagesFreedTotal; } catch (e) {}
          // Build 66: the hot set, so the heap line proves
          // the pin is working and bounded.
          try { out.hot = hotCount; } catch (e) {}
          try { out.hotPx = hotPx; } catch (e) {}
          // Build 68 — freeing health (diagnostic only):
          // cumulative evictions, live-sprite walk outcome
          // counts + last failure reason, the latest
          // eviction's live/skipped counts, and whether a
          // sync eviction fired in the last 30 s (the burst
          // signal). These are the numbers the 30 s health
          // line and the termination block report, so the
          // next crash shows whether the freeing stopped and
          // why — the build 65 session froze imagesFreed at
          // 6530 for ~6 minutes with no line saying why.
          try { out.evicted = evictedTotal; } catch (e) {}
          try { out.walkOk = walkOkTotal; } catch (e) {}
          try { out.walkNull = walkNullTotal; } catch (e) {}
          try { out.walkThrow = walkThrowTotal; } catch (e) {}
          try { out.walkLastFail = walkLastFail; } catch (e) {}
          try { out.live = sweepLiveCount; } catch (e) {}
          try { out.skipped = sweepLiveSkipped; } catch (e) {}
          try { out.syncRecent = (Date.now() - lastSyncEvictAt < 30000) ? 'yes' : 'no'; } catch (e) {}
          // Build 71 — the extra counters (see the header
          // comment): a unique sequence number per read, the
          // sweep liveness (tick / age / duration / busy),
          // the caught-exception counter + last message, and
          // the WeakRef registry (count + nominal px still
          // holding data, and whether WeakRef is supported).
          // sweepAgeMs / sweepDurMs are -1 before the first
          // sweep has run or finished.
          try { out.healthSeq = ++healthSeq; } catch (e) {}
          try { out.sweepTick = sweepTick; } catch (e) {}
          try { out.sweepAgeMs = sweepLastStart ? (Date.now() - sweepLastStart) : -1; } catch (e) {}
          try { out.sweepDurMs = (sweepLastStart && sweepLastEnd) ? (sweepLastEnd - sweepLastStart) : -1; } catch (e) {}
          try { out.sweepBusy = sweepBusy ? 1 : 0; } catch (e) {}
          try { out.evictCaught = evictCaughtTotal; } catch (e) {}
          try { out.evictCaughtLast = evictCaughtLast; } catch (e) {}
          try {
            var rs = registryStats();
            out.regCount = rs.count;
            out.regPx = rs.px;
          } catch (e) {}
          try { out.regSupported = registrySupported ? 'yes' : 'no'; } catch (e) {}
          // Build 135 (Claude tests 1/4, build-138
          // handoff): registry breakdown (who holds the px,
          // by folder and eligibility class), why the last
          // registry sweep stopped, and retained encoded
          // size (next to imageNominalMB in the Swift
          // fragment). Build 136: the hard-ceiling state
          // (test 2) was reverted with the ceiling itself.
          try { out.regBreakdown = registryBreakdown(); } catch (e) {}
          try { out.sweepStop = sweepStopReason; } catch (e) {}
          try { var ae135 = aliveEncodedMB(); out.aliveEncodedMB = ae135.mb; out.encCovered = ae135.covered + '/' + ae135.alive; } catch (e) {}
          // Build 96 — per-deleter freeing totals, so the
          // log shows which deleter was active: bitmaps the
          // registry path cleared (regFreed), cache entries
          // it deleted (regEvicted), and bitmaps the
          // _truncateCache hook cleared (truncateFreed).
          // imagesFreed is the total across all three
          // deleters; the cache path's share is imagesFreed
          // minus regFreed minus truncateFreed.
          try { out.regFreed = regFreedTotal; } catch (e) {}
          try { out.regEvicted = regEvictedTotal; } catch (e) {}
          try { out.truncateFreed = truncateFreedTotal; } catch (e) {}
          // Build 103 — drawImage guard stats + blt-hook
          // counter + pinned-set size, so the heap line shows
          // whether the guard is skipping/re-fetching, whether
          // the blt hook is installed and ever fires, and how
          // many elements are currently pinned (<= 16).
          try { out.guardSkipped = drawImageGuardSkippedTotal; } catch (e) {}
          // Build 143: per-reason guard skip counters (Claude:
          // guardSkipNoOwner, guardSkipEmptiedUrl — noUrl is the
          // emptied-URL reason: the owner exists but has no URL).
          // Build 144: noOwner0x0 is the 0x0 subset of noOwner
          // (a zero-size source carries no pixels).
          try { out.guardSkipNoOwner = guardSkipReasons.noOwner; } catch (e) {}
          try { out.guardSkipNoOwner0x0 = guardSkipReasons.noOwner0x0 || 0; } catch (e) {}
          try { out.guardSkipNoUrl = guardSkipReasons.noUrl; } catch (e) {}
          try { out.guardReloaded = imageReloadTotal; } catch (e) {}
          // Build 139: why the guard skipped without
          // reloading (heap guardSkipWhy), canvas-source
          // recoveries, and the silent-empty count.
          try {
            var __gsw = [];
            for (var __gk in guardSkipReasons) { try { __gsw.push(__gk + ':' + guardSkipReasons[__gk]); } catch (e) {} }
            out.guardSkipWhy = __gsw.join(',');
          } catch (e) {}
          try { out.guardCanvasReloaded = guardCanvasReloadedTotal; } catch (e) {}
          try { out.guardCanvasSkipped = guardCanvasSkippedTotal; } catch (e) {}
          try { out.silentEmpty = silentEmptyTotal; } catch (e) {}
          try { out.silentEmptyTitles = silentEmptyTitlesTotal; } catch (e) {}
          // Build 145: bust-clear canary + bust reloads (see
          // clearImageAndCanvas / reloadEmptyReadyBitmap).
          try { out.bustClearedRecent = bustClearedRecentTotal; } catch (e) {}
          try { out.bustReloaded = bustReloadedTotal; } catch (e) {}
          // Build 144: per-kind silent-empty tally, for the heap
          // line (the per-line detail rides 'evictlog').
          try {
            var __sek = [];
            for (var __sk in silentEmptyByKind) { try { __sek.push(__sk + ':' + silentEmptyByKind[__sk]); } catch (e) {} }
            out.silentEmptyByKind = __sek.join(',');
          } catch (e) {}
          // Build 139: COAS window (J) + no-reserve (K)
          // counters.
          try { out.coasPatched = coasWindowInstalled ? 1 : 0; } catch (e) {}
          try { out.coasSprites = coasWindowSpritesTotal; } catch (e) {}
          try { out.coasLoaded = coasWindowLoadedTotal; } catch (e) {}
          try { out.coasPlaceholders = coasWindowPlaceholdersTotal; } catch (e) {}
          try { out.coasResolved = coasWindowResolvedTotal; } catch (e) {}
          try { out.coasReserveSkipped = coasReserveSkippedTotal; } catch (e) {}
          try { out.coasReserveIntent = coasReserveIntentCount; } catch (e) {}
          try { out.guardInstalled = drawImageGuardInstalled ? 'yes' : 'no'; } catch (e) {}
          try { out.bltInstalled = bltTouchHookInstalled ? 'yes' : 'no'; } catch (e) {}
          try { out.bltCalls = bltTouchHookCalls; } catch (e) {}
          try { out.pinned = recentDrawnElements.length; } catch (e) {}
          // Build 106: victims skipped as pinned/protected and
          // clear-loop cap trips (forwarded by the heap merge
          // from this build; see GameMemoryDiagnostics).
          try { out.pinnedSkipped = pinnedSkippedTotal; } catch (e) {}
          try { out.clearLoopTrips = clearLoopTripsTotal; } catch (e) {}
          // Build 107: hot-clog proof (hotSeq must read 0),
          // lookahead gating/accounting counters, and the
          // last guard-skipped frame number.
          try { out.hotSeq = hotSeqCount(); } catch (e) {}
          try { out.laTriggers = laTriggersTotal; } catch (e) {}
          try { out.laLoaded = laLoadedTotal; } catch (e) {}
          try { out.laSplitFail = laSplitFailTotal; } catch (e) {}
          try { out.guardSkipFrame = guardSkipFrame; } catch (e) {}
          // Build 111 F: purge-state counters.
          try { out.purgeClears = purgeClearsTotal; } catch (e) {}
          try { out.purgeDecodes = purgeDecodesTotal; } catch (e) {}
          try { out.purgeRepairs = purgeRepairsTotal; } catch (e) {}
          // Build 113: times the isReady wrap overrode a purged-only veto.
          try { out.purgeReadyOverrides = window.__iosrpgmPurgeReadyOverrides || 0; } catch (e) {}
          // Build 113 ring counters.
          try { out.ringSize = seqRing.length; } catch (e) {}
          try { out.ringClears = ringClearsTotal; } catch (e) {}
          // Build 137 (diagnostics kept in build 138): seqPx /
          // exemptPx (last registry sweep's sequence /
          // exempt px). ringPx and the lookahead cap hits
          // were removed with the build-137 revert — their
          // sources (ringPxNow, the lookahead caps) no
          // longer exist.
          try { out.seqPx = seqPxLast; } catch (e) {}
          try { out.exemptPx = exemptPxLast; } catch (e) {}
          // Build 126: tileset exemption / 'none' reload-marker /
          // evict-log counts (forwarded by GameMemoryDiagnostics).
          try { out.tilesetExempt = tilesetExemptTotal; } catch (e) {}
          try { out.noneMarked = noneMarkedTotal; } catch (e) {}
          try { out.evictLogged = evictLogTotal; } catch (e) {}
          // Build 129: menu-scene exemption count. (noneMarked
          // stays 0 by design now — build 129 never marks
          // 'none'; the counter is kept so the heap line proves
          // it.)
          try { out.menuExempt = menuExemptTotal; } catch (e) {}
          // Build 130 fix 2: tilemap repairs (ready-but-empty
          // tileset bitmaps replaced with fresh loadTileset).
          try { out.tilemapRepairs = tilemapRepairTotal; } catch (e) {}
          // Build 133: JS-side decoded-memory estimate +
          // live Image count + bitmaps created since the
          // last read. The delta resets here, so the heap
          // line's bitmapsCreated covers exactly one poll
          // interval; liveDecodedMB is rounded to 0.1 MB.
          // Build 134: split liveDecodedMB into canvasMB
          // (real, canvas backing stores) and
          // imageNominalMB (ceiling, loaded Image nominal
          // px), plus recentlyDrawnMB (working set drawn
          // in the last ~10 s). liveDecodedMB is kept as
          // their sum for continuity.
          try { var dm133 = decodedMemoryStats(); out.liveDecodedMB = Math.round(dm133.px / 104857.6) / 10; out.canvasMB = Math.round(dm133.canvasPx / 104857.6) / 10; out.imageNominalMB = Math.round(dm133.imagePx / 104857.6) / 10; out.recentlyDrawnMB = recentlyDrawnMB(); out.imageElementsAlive = dm133.imgs; } catch (e) {}
          try { out.bitmapsCreated = bitmapsCreatedSinceLast; bitmapsCreatedSinceLast = 0; } catch (e) {}
          // Build 143: canvas count behind canvasMB (see
          // decodedMemoryStats). dm133 is function-scoped var,
          // so it is readable here; a throw leaves it unset.
          try { out.canvasCount = dm133.canvasCount; } catch (e) {}
          try { out.sweepCapHits = sweepCapTotal; } catch (e) {}
          // Build 109: one atomic snapshot — timestamp plus
          // cache numbers read inside this same call, so the
          // heap line never mixes sampling instants (Claude
          // point 1). Plus bisect state and instrumentation.
          try { out.snapAt = Date.now(); } catch (e) {}
          try {
            var cn = cacheNumbers();
            if (cn) {
              out.cacheItems = cn.items;
              out.cachePx = cn.pixels;
              out.cacheReserved = cn.reserved;
            }
          } catch (e) {}
          try { out.bisect = bisectText(); } catch (e) {}
          try { out.clearRegistry = clearPathCounts.registry; } catch (e) {}
          try { out.clearCache = clearPathCounts.cache; } catch (e) {}
          // Build 128 fix 1: engine-cache keys deleted on
          // registry clears (clearCache counts those too).
          try { out.cacheKeyDeleted = cacheKeyDeletedTotal; } catch (e) {}
          try { out.clearTruncate = clearPathCounts.truncate; } catch (e) {}
          try { out.clearEngine = clearPathCounts.engine; } catch (e) {}
          try { out.clearImgCalls = clearImgCallsTotal; } catch (e) {}
          try { out.poolPush = poolPushTotal; } catch (e) {}
          try { out.poolPop = poolPopNetTotal; } catch (e) {}
          try { out.poolLen = poolLenNow(); } catch (e) {}
          try { out.tagMismatch = tagMismatchTotal; } catch (e) {}
          try { out.tagOwnerDead = tagOwnerDeadTotal; } catch (e) {}
          try { out.drawImgCalls = drawImgCallsTotal; } catch (e) {}
          try { out.drawImgSeq = drawImgSeqTotal; } catch (e) {}
          try { out.bltSeq = bltSeqTotal; } catch (e) {}
          try { out.probeBlack = probeBlackTotal; } catch (e) {}
          try { out.probeBlackLoad = probeBlackLoadTotal; } catch (e) {}
          // Build 143: last 20 black samples, so the headline
          // black counter can be audited from the heap line.
          try { out.probeBlackLast = probeBlackSamples.join(','); } catch (e) {}
          try { out.probeLit = probeLitTotal; } catch (e) {}
          try { out.probeErr = probeErrTotal; } catch (e) {}
          try { out.probeState = probeState; } catch (e) {}
          try { out.presRing = presentedRing.join(','); } catch (e) {}
          try {
            var rUrls = 0, rMax = 0;
            for (var rk in reloadCountByUrl) {
              rUrls++;
              if (reloadCountByUrl[rk] > rMax) rMax = reloadCountByUrl[rk];
            }
            out.refetchUrls = rUrls;
            out.refetchMax = rMax;
          } catch (e) {}
          return JSON.stringify(out);
        } catch (e) { return null; }
      };

      // Build 106 — streaming residency: tiered victim order.
      // The build-104 device log: 1,709 action-sequence frames
      // served sequentially (41 sequences, frame 1..N each),
      // registry saturated at the 100M px cap (~69 full-screen
      // frames), guard re-fetch loop persisting (one frame
      // re-fetched 412 times). Oldest-touch-first eviction
      // retains the TAIL of a preload burst (last-loaded
      // frames) while presentation needs the HEAD (frame 1
      // onwards), so every frame is cleared before its first
      // presentation and the guard re-fetches it too late.
      // Victim order is now tiered for large bitmaps
      // (px >= LARGE_PX): Tier A large + presented, oldest
      // presented first (already shown; not needed until a
      // loop wraps); Tier B large + never-presented, NEWEST
      // touch first (tail of a preload burst — admission
      // control retaining the head/frontier); Tier C small,
      // oldest touch first (LRU as before, for UI/pictures).
      // Caps, live/hot/pinned exemptions unchanged — only
      // victim choice changes, so the retained-px bound is
      // unchanged. presentedAt is the blt stamp on the bitmap,
      // else the guard draw stamp on its Image element; both
      // use the drawNow() clock so Tier A ordering is coherent.
      var LARGE_PX = 500000;
      function presentedAtOf(bm) {
        try {
          if (!bm || typeof bm !== 'object') return null;
          var p = bm.__iosrpgmPresentedAt;
          if (typeof p === 'number') return p;
          var im = null;
          try { im = bm._image || null; } catch (e) { im = null; }
          if (im && typeof im.__iosrpgmDrawnAt === 'number') return im.__iosrpgmDrawnAt;
          return null;
        } catch (e) { return null; }
      }
      function victimTier(px, presentedAt) {
        if (px >= LARGE_PX) return (presentedAt === null) ? 1 : 0;
        return 2;
      }
      function compareVictims(a, b) {
        if (a.tier !== b.tier) return a.tier - b.tier;
        if (a.tier === 0) return a.presentedAt - b.presentedAt;
        if (a.tier === 1) return b.touch - a.touch;
        return a.touch - b.touch;
      }

      // Build 106 — bounded lookahead reload ahead of
      // presentation. When a sequence frame is presented
      // (loadBitmap for the current frame — Drill's
      // updateParentBitmap signal — a blt source, a guard
      // draw of a tagged element, or a guard re-fetch), load
      // the next LOOKAHEAD_K frames so streaming stays ahead
      // of presentation. Targets are only URLs proven to
      // exist (seen at registration/load/presentation in
      // knownFrameUrls, with a throttled registry scan as
      // fallback), so frames the game does not have are never
      // requested (no 404 spam) and a first preload burst —
      // future frames not yet seen — triggers no lookahead
      // loads at all. Loads go through the wrapped loadBitmap
      // (registration/touch/sync-eviction run normally), each
      // loaded bitmap's element is protected for 3000 ms
      // under the 40M px budget, and its cache entry is
      // reserved under a per-URL id so the engine's own
      // _truncateCache (10M px, ~6 full-screen frames — less
      // than the K=16 window) cannot delete the frontier
      // before presentation; reservations release behind the
      // window and after 10 s, and never overwrite a hot or
      // game reservation. A cleared held bitmap (the blt
      // source path) is reloaded via the guard mechanism.
      // Throttled to frame advance per sequence prefix (wrap
      // and stale restarts re-trigger); concurrent loads
      // capped at K in flight. Never throws into the game.
      // Logs once per prefix, frame number + count only.
      var LOOKAHEAD_K = 16;
      var LOOKAHEAD_PROTECT_MS = 3000;
      var KNOWN_FRAME_URL_MAX = 30000;
      var knownFrameUrls = (typeof Map !== 'undefined') ? new Map() : null;
      var lookaheadLastByPrefix = {};
      var lookaheadLoggedPrefixes = {};
      var lookaheadInFlight = 0;
      var lookaheadLoading = false;
      var lookaheadReservations = (typeof Map !== 'undefined') ? new Map() : null;
      var lastKnownScanAt = 0;
      // Build 107: presentation gating + honest accounting.
      // The build-106 log showed ~29 frame-1 lookahead
      // triggers during the preload burst (loadBitmap-hook
      // trigger), churning the protection budget and feeding
      // hot admission instead of streaming presentation.
      // loadBitmap-triggered lookahead now requires the
      // prefix to have been presented (blt / guard draw /
      // guard re-fetch) within 10 s, or a low sequence-load
      // rate (<= 40/s in the last 1 s — presentation pace,
      // not a burst). Guard/blt/re-fetch triggers are
      // presentation and always allowed. A global cap of 12
      // lookahead executions/s (presentation advance at
      // 10 fps needs 10/s; the per-prefix advance throttle
      // already limits per sequence) stops multi-sequence
      // floods. Counters feed the heap line: laTriggers
      // (executions with targets), laLoaded (actual load
      // initiations), laSplitFail (splitFrameUrl round-trip
      // failures — instrumented, not loosened blindly).
      var presentedPrefixAt = {};
      var seqLoadTimes = [];
      var lastSeqLoadAt = 0;
      var seqLoadLastInterval = Infinity;
      var laExecTimes = [];
      var laTriggersTotal = 0;
      var laLoadedTotal = 0;
      var laSplitFailTotal = 0;
      function noteSeqLoad() {
        try {
          var now = Date.now();
          seqLoadLastInterval = lastSeqLoadAt ? (now - lastSeqLoadAt) : Infinity;
          lastSeqLoadAt = now;
          seqLoadTimes.push(now);
          while (seqLoadTimes.length && now - seqLoadTimes[0] > 1000) seqLoadTimes.shift();
        } catch (e) {}
      }
      // Sustained presentation pace, not burst onset: at
      // least two game sequence loads in the last second,
      // the latest at least 25 ms after the previous
      // (<= 40/s instantaneous), and <= 40 in the last 1 s.
      // A burst's first load after idle has no demonstrated
      // pace and its following loads arrive ~4 ms apart, so
      // load-triggered lookahead/protection stay off for the
      // whole burst; guard/blt presentation triggers (always
      // allowed) cover a genuine first presentation frame.
      function loadPaceAllows(prefix, now) {
        try {
          var presentedAt = presentedPrefixAt[prefix];
          if (typeof presentedAt === 'number' && now - presentedAt <= 10000) return true;
          return seqLoadRate() <= 40 && seqLoadTimes.length >= 2 &&
            seqLoadLastInterval >= 25;
        } catch (e) { return false; }
      }
      function seqLoadRate() {
        try {
          var now = Date.now();
          while (seqLoadTimes.length && now - seqLoadTimes[0] > 1000) seqLoadTimes.shift();
          return seqLoadTimes.length;
        } catch (e) { return 0; }
      }
      function parseSequenceUrl(url) {
        try {
          if (typeof url !== 'string' || !url) return null;
          var m = /^(.*\()(\d+)(\).*\.png)$/.exec(url);
          if (!m) m = /^(.*?)(\d+)(\.png)$/.exec(url);
          if (!m) return null;
          var num = parseInt(m[2], 10);
          if (isNaN(num)) return null;
          return { prefix: m[1], num: num, width: m[2].length, suffix: m[3] };
        } catch (e) { return null; }
      }
      function padFrameNum(n, width) {
        var s = String(n);
        while (s.length < width) s = '0' + s;
        return s;
      }
      function noteKnownFrameUrl(url, bm) {
        try {
          if (!knownFrameUrls || typeof url !== 'string' || !url) return;
          if (!parseSequenceUrl(url)) return;
          if (knownFrameUrls.size >= KNOWN_FRAME_URL_MAX && !knownFrameUrls.has(url)) {
            knownFrameUrls.clear();
          }
          if (bm && typeof bm === 'object' && typeof WeakRef !== 'undefined') {
            knownFrameUrls.set(url, new WeakRef(bm));
          } else if (!knownFrameUrls.has(url)) {
            knownFrameUrls.set(url, null);
          }
        } catch (e) {}
      }
      function scanRegistryForFrameUrls() {
        try {
          var now = Date.now();
          if (now - lastKnownScanAt < 1000) return;
          lastKnownScanAt = now;
          for (var i = 0; i < bitmapRegistry.length; i++) {
            var b = null;
            try { b = bitmapRegistry[i].deref(); } catch (e) { b = null; }
            if (!b) continue;
            var u = null;
            try { u = (typeof b._url === 'string') ? b._url : null; } catch (e) { u = null; }
            if (u) noteKnownFrameUrl(u, b);
          }
        } catch (e) {}
      }
      function bitmapHoldingData(bm) {
        try {
          if (!bm) return false;
          if (bm._image && bm._image.src) return true;
          if (bm.__canvas && typeof bm.__canvas.width === 'number' && bm.__canvas.width > 1) return true;
          return false;
        } catch (e) { return false; }
      }
      function bitmapPx(bm) {
        try {
          if (bm && typeof bm.width === 'number' && typeof bm.height === 'number') return bm.width * bm.height;
        } catch (e) {}
        return 0;
      }
      function protectBitmapElement(bm, ms) {
        try {
          if (!bm) return;
          var px = bitmapPx(bm);
          var el = null;
          try { el = bm.__canvas || null; } catch (e) { el = null; }
          if (!el) { try { el = bm._image || null; } catch (e) { el = null; } }
          if (el) protectElement(el, ms, px > 0 ? px : FRAME_PX_ESTIMATE);
        } catch (e) {}
      }
      function reserveLookaheadEntry(im, key, bm, url, prefix, num) {
        try {
          if (!lookaheadReservations || !im) return;
          var cache = im._imageCache || im._cache || null;
          if (!cache || !cache._items || typeof cache.reserve !== 'function') return;
          var it = cache._items[key];
          if (!it || it.bitmap !== bm) return;
          if (it.reservationId) return;
          var id = '__iosrpgmLA:' + url;
          cache.reserve(key, bm, id);
          lookaheadReservations.set(url, { id: id, key: key, prefix: prefix, num: num, at: Date.now() });
        } catch (e) {}
      }
      function releaseLookaheadReservation(url) {
        try {
          if (!lookaheadReservations) return;
          var rec = lookaheadReservations.get(url);
          if (!rec) return;
          lookaheadReservations.delete(url);
          var im = (typeof window.ImageManager !== 'undefined') ? window.ImageManager : null;
          var cache = im ? (im._imageCache || im._cache || null) : null;
          if (cache && cache._items) {
            var it = cache._items[rec.key];
            if (it && it.reservationId === rec.id) delete it.reservationId;
          }
        } catch (e) {}
      }
      function releaseLookaheadBehind(prefix, num) {
        try {
          if (!lookaheadReservations) return;
          var urls = [];
          lookaheadReservations.forEach(function (rec, url) {
            if (rec && rec.prefix === prefix && rec.num < num) urls.push(url);
          });
          for (var i = 0; i < urls.length; i++) releaseLookaheadReservation(urls[i]);
        } catch (e) {}
      }
      function releaseExpiredLookaheadReservations() {
        try {
          if (!lookaheadReservations) return;
          var now = Date.now();
          var urls = [];
          lookaheadReservations.forEach(function (rec, url) {
            if (!rec || now - rec.at > 10000) urls.push(url);
          });
          for (var i = 0; i < urls.length; i++) releaseLookaheadReservation(urls[i]);
        } catch (e) {}
      }
      function splitFrameUrl(url) {
        try {
          var j = url.lastIndexOf('/');
          if (j < 0) return null;
          var folder = url.slice(0, j + 1);
          var base = url.slice(j + 1);
          if (base.slice(-4) !== '.png') return null;
          var filename = null;
          try { filename = decodeURIComponent(base.slice(0, -4)); } catch (e) { return null; }
          if (!filename) return null;
          if (folder + encodeURIComponent(filename) + '.png' !== url) return null;
          return { folder: folder, filename: filename };
        } catch (e) { return null; }
      }
      function trackLookaheadInFlight(bm) {
        try {
          if (!bm || typeof bm.isReady !== 'function' || bm.isReady()) return;
          if (typeof bm.addLoadListener !== 'function') return;
          lookaheadInFlight++;
          var done = false;
          var finish = function () {
            if (done) return;
            done = true;
            lookaheadInFlight--;
            if (lookaheadInFlight < 0) lookaheadInFlight = 0;
          };
          bm.addLoadListener(finish);
          try { setTimeout(finish, 5000); } catch (e) {}
        } catch (e) {}
      }
      // Returns true only when a reload was actually
      // initiated (src set); false for null _image / non-empty
      // src no-ops (build 107 honest accounting).
      function reloadClearedHeldBitmap(bm, url) {
        // Build 111 F: held-bitmap tag recovery inert;
        // lookahead decode()s purged targets instead.
        if (bisectPurgeFix) return false;
        try {
          var image = null;
          try { image = bm._image || null; } catch (e) { image = null; }
          if (!image) return false;
          var src = null;
          try { src = image.getAttribute('src'); } catch (e) { src = null; }
          if (src !== '' && src !== null) return false;
          try {
            image.__iosrpgmReloadUrl = url;
            image.__iosrpgmReloading = true;
            if (typeof WeakRef !== 'undefined') image.__iosrpgmOwnerRef = new WeakRef(bm);
          } catch (e) {}
          try { image.src = url; } catch (e) {}
          try { imageReloadTotal++; } catch (e) {}
          var px = bitmapPx(bm);
          protectElement(image, LOOKAHEAD_PROTECT_MS, px > 0 ? px : FRAME_PX_ESTIMATE);
          return true;
        } catch (e) { return false; }
      }
      // Build 107 honest accounting: returns 'loaded'
      // (loadBitmap invoked), 'held-reloaded' (cleared held
      // bitmap reload initiated), 'held' (already holding,
      // protection only), or 'failed' (split failure / no
      // bitmap / reload no-op). Previously any held bitmap
      // counted as "acted" even when no load happened, so
      // "loading 16 ahead" could overstate actual loads.
      function lookaheadTarget(im, targetUrl, prefix, num) {
        try {
          var key = targetUrl + ':0';
          var cacheBm = null;
          try {
            var cache = im ? (im._imageCache || im._cache || null) : null;
            if (cache && cache._items) {
              var it = cache._items[key];
              if (it && it.bitmap) cacheBm = it.bitmap;
            }
          } catch (e) { cacheBm = null; }
          var heldBm = null;
          try {
            var ref = knownFrameUrls ? knownFrameUrls.get(targetUrl) : null;
            if (ref && typeof ref.deref === 'function') heldBm = ref.deref();
          } catch (e) { heldBm = null; }
          var loadedBm = null;
          var code = 'failed';
          // Build 111 F: a purged cache target is decoded
          // (engine re-requests from WebKit cache), never
          // counted as a held cache hit. A 'loaded' target
          // holding no data is poisoned (cleared by a path
          // that bypassed the purge) — repair it the same
          // way and count it.
          if (bisectPurgeFix && cacheBm && typeof cacheBm.decode === 'function' &&
              (cacheBm._loadingState === 'purged' ||
               (cacheBm._loadingState === 'loaded' && !bitmapHoldingData(cacheBm) && !cacheBm.__canvas))) {
            try {
              if (cacheBm._loadingState === 'loaded') {
                cacheBm._loadingState = 'purged';
                purgeRepairsTotal++;
              }
              cacheBm.decode();
              purgeDecodesTotal++;
              loadedBm = cacheBm;
              code = 'loaded';
              noteKnownFrameUrl(targetUrl, cacheBm);
              trackLookaheadInFlight(cacheBm);
            } catch (e) { loadedBm = null; code = 'failed'; }
          } else if (cacheBm && bitmapHoldingData(cacheBm) && bitmapPx(cacheBm) > 0) {
            loadedBm = cacheBm;
            code = 'held';
          } else if (im && typeof im.loadBitmap === 'function') {
            var split = splitFrameUrl(targetUrl);
            if (!split) {
              try { laSplitFailTotal++; } catch (e) {}
            } else {
              var bm = null;
              try { bm = im.loadBitmap(split.folder, split.filename, 0, true); } catch (e) { bm = null; }
              if (bm) {
                loadedBm = bm;
                code = 'loaded';
                noteKnownFrameUrl(targetUrl, bm);
                trackLookaheadInFlight(bm);
              }
            }
          }
          if (loadedBm) {
            protectBitmapElement(loadedBm, LOOKAHEAD_PROTECT_MS);
            reserveLookaheadEntry(im, key, loadedBm, targetUrl, prefix, num);
          }
          if (heldBm && heldBm !== loadedBm) {
            if (bisectPurgeFix && typeof heldBm.decode === 'function' &&
                (heldBm._loadingState === 'purged' ||
                 (heldBm._loadingState === 'loaded' && !bitmapHoldingData(heldBm) && !heldBm.__canvas))) {
              try {
                if (heldBm._loadingState === 'loaded') {
                  heldBm._loadingState = 'purged';
                  purgeRepairsTotal++;
                }
                heldBm.decode();
                purgeDecodesTotal++;
                if (code === 'failed' || code === 'held') code = 'held-reloaded';
              } catch (e) {}
            } else if (bitmapHoldingData(heldBm)) {
              protectBitmapElement(heldBm, LOOKAHEAD_PROTECT_MS);
              if (code === 'failed') code = 'held';
            } else if (reloadClearedHeldBitmap(heldBm, targetUrl)) {
              if (code === 'failed' || code === 'held') code = 'held-reloaded';
            }
          }
          return code;
        } catch (e) { return 'failed'; }
      }
      function maybeLookahead(url, source) {
        try {
          if (!lookaheadActive) return; // Build 109 B/E.
          if (lookaheadLoading) return;
          var parsed = parseSequenceUrl(url);
          if (!parsed) return;
          var prefix = parsed.prefix, num = parsed.num;
          var now = Date.now();
          // Build 107 presentation gating (see state comment
          // above). Presentation triggers mark the prefix;
          // loadBitmap triggers need a presented prefix or a
          // non-burst sequence-load rate. A gated-out trigger
          // does not consume the per-prefix advance throttle.
          if (source === 'present') {
            try { presentedPrefixAt[prefix] = now; } catch (e) {}
          } else if (source === 'load') {
            if (!loadPaceAllows(prefix, now)) return;
          }
          var last = lookaheadLastByPrefix[prefix];
          if (last && typeof last.num === 'number') {
            var advanced = num > last.num;
            var wrapped = (last.num - num) > LOOKAHEAD_K;
            var stale = (now - last.at) > 2000;
            if (!advanced && !wrapped && !stale) return;
          }
          if (lookaheadInFlight >= LOOKAHEAD_K) return;
          var targets = [];
          var missing = false;
          for (var k = 1; k <= LOOKAHEAD_K; k++) {
            var tUrl = prefix + padFrameNum(num + k, parsed.width) + parsed.suffix;
            if (knownFrameUrls && knownFrameUrls.has(tUrl)) targets.push({ url: tUrl, num: num + k });
            else missing = true;
          }
          if (missing) {
            scanRegistryForFrameUrls();
            targets = [];
            for (var k2 = 1; k2 <= LOOKAHEAD_K; k2++) {
              var tUrl2 = prefix + padFrameNum(num + k2, parsed.width) + parsed.suffix;
              if (knownFrameUrls && knownFrameUrls.has(tUrl2)) targets.push({ url: tUrl2, num: num + k2 });
            }
          }
          if (!targets.length) return;
          // Build 107 global execution cap: at most 12
          // lookahead executions per second across all
          // prefixes. A capped trigger does not consume the
          // per-prefix advance throttle, so the next frame
          // advance can retry.
          try {
            while (laExecTimes.length && now - laExecTimes[0] > 1000) laExecTimes.shift();
            if (laExecTimes.length >= 12) return;
            laExecTimes.push(now);
          } catch (e) {}
          lookaheadLastByPrefix[prefix] = { num: num, at: now };
          releaseLookaheadBehind(prefix, num);
          try { laTriggersTotal++; } catch (e) {}
          var im = (typeof window.ImageManager !== 'undefined') ? window.ImageManager : null;
          var loaded = 0, held = 0;
          lookaheadLoading = true;
          try {
            for (var i = 0; i < targets.length; i++) {
              var code = lookaheadTarget(im, targets[i].url, prefix, targets[i].num);
              if (code === 'loaded' || code === 'held-reloaded') loaded++;
              else if (code === 'held') held++;
            }
          } finally { lookaheadLoading = false; }
          try { laLoadedTotal += loaded; } catch (e) {}
          if ((loaded + held) > 0 && !lookaheadLoggedPrefixes[prefix]) {
            lookaheadLoggedPrefixes[prefix] = true;
            send('memory', 'lookahead: frame ' + num + ', loaded ' + loaded + ' ahead (held ' + held + ')');
          }
        } catch (e) {}
      }

      // Build 58 — a real CAP, not just a drain. The build 40
      // sweep only releases reservations whose files have not
      // been loaded in 60 s, on a 20 s grid. At ~105 new images
      // per second (Jose's 2026-12-08 18:59 PST session: 6,305
      // unique in 60 s) nothing is stale when the process dies
      // at 60 s, and 3,347 of 3,446 cached items were still
      // reserved. The engine's own 10M-pixel limit never
      // touches reserved bitmaps, so the reserved set grows
      // until iOS kills the process (~3,450 items / ~4.28B
      // nominal px on both kills on record). Build 58 set the
      // caps ~6x / ~17x below that kill: 600 items, 250M
      // nominal px, swept every 5 s. Build 63 lowered them to
      // 300 items / 100M nominal px (see the header comment):
      // ~69 full-screen 1440x1008 frames; a ~50-frame
      // sequence is ~72.5M px, leaving ~27.5M for map /
      // picture / UI bitmaps. With the synchronous eviction
      // in the load/reserve hooks (build 63), the peak between
      // sweeps is bounded by the 1.5x sync threshold: ~450
      // items / ~152M px — still well under the kill.
      var MAX_ITEMS = 300;
      var MAX_PX = 100000000;
      var SWEEP_MS = 5000;
      var LASTLOAD_PRUNE_MS = 300000;

      // Direct LRU eviction to the caps. Returns how many
      // entries were deleted. MV: _items keyed by URL, each
      // {bitmap, touch, key, reservationId?}; MZ: a Map keyed
      // by URL whose values are bitmaps. Deletes only — never
      // disposes a bitmap, never touches a sprite. Entries
      // whose bitmap is not ready (still loading, or error)
      // are skipped: the engine holds them, and the build-56
      // isReady wrap handles error bitmaps separately. A live
      // sprite holds its own bitmap reference, so rendering of
      // the current frame is unaffected; a frame needed again
      // re-fetches from the local server via loadBitmap.
      // Build 63: after an entry is deleted, destroyBitmap()
      // releases its Pixi texture and canvas — but ONLY when
      // the texture has not been bound in 120 frames (build
      // 64: was 600; the touched guard inside destroyBitmap),
      // so a playing sequence's frames are never destroyed.
      // Build 64: a bitmap with NO BaseTexture has its canvas
      // and Image freed instead, counted in sweepCanvasFreed
      // (NOT in sweepDestroyed). The destroy happens only
      // AFTER the delete succeeds, so a failed delete can
      // never strand a live entry with a destroyed bitmap.
      // sweepDestroyed counts the texture destroys for the
      // sweep log line; sweepCanvasFreed counts the canvases
      // freed on the no-BaseTexture path.
      // Build 65: on the Canvas renderer (textureGC
      // unreadable) the branch is chosen once per eviction
      // and the live set is walked once per eviction, not per
      // bitmap; a null live set means NO clearing at all in
      // that eviction (fail closed — entries are still
      // deleted). sweepImagesFreed counts the Images freed
      // on the Canvas path (NOT in sweepDestroyed or
      // sweepCanvasFreed); sweepLiveCount is the live set's
      // size and sweepLiveSkipped the bitmaps skipped as
      // live, both for the sweep/sync log lines.
      function evictToCap(im) {
        var evicted = 0;
        sweepDestroyed = 0;
        sweepCanvasFreed = 0;
        sweepImagesFreed = 0;
        sweepLiveSkipped = 0;
        sweepLiveCount = 0;
        try {
          var cache = im._imageCache || im._cache || null;
          if (!cache) return 0;
          var nums = cacheNumbers();
          if (!nums) return 0;
          if (nums.items <= MAX_ITEMS && nums.pixels <= MAX_PX) return 0;
          // Build 126: name the eviction (scene/map/tilesets)
          // on the reserved quota before any entry is deleted.
          try { var __ctx = evictContextLine(); if (__ctx) send('evictlog', 'evict-cache ' + __ctx); } catch (e) {}
          // Build 65: branch once per eviction on whether
          // textureGC is readable (WebGL) or not (Canvas).
          // On Canvas the live set is walked ONCE here, not
          // per bitmap, and its size is logged; a null live
          // set (unknown) means NO clearing at all in this
          // eviction — destroyBitmap fails closed per bitmap
          // and the entries are still deleted. On WebGL the
          // live set is not needed (the touched guard is the
          // protection), so it stays null.
          var canvasMode = !isTextureGCReadable();
          var liveSet = null;
          if (canvasMode) {
            try { liveSet = window.__iosrpgmLiveBitmaps(); } catch (e) { liveSet = null; }
            if (liveSet) { try { sweepLiveCount = liveSet.size; } catch (e) { sweepLiveCount = 0; } }
          }
          // Build 130 fix 1: live tilemap set, read once per
          // eviction (see liveTilemapBitmaps).
          var tilemapSet = null;
          try { tilemapSet = tilemapSetFresh(); } catch (e) { tilemapSet = null; }
          // Build 139: spriteset protected set, read once
          // per eviction (see liveSpritesetBitmaps) — the
          // tilemap layer canvases, character and picture
          // sprites.
          var spritesetSet = null;
          try { spritesetSet = spritesetSetFresh(); } catch (e) { spritesetSet = null; }
          // Build 145: picture bitmaps named by the game,
          // read once per eviction (see pictureSetFresh).
          var pictureSet = null;
          try { pictureSet = pictureSetFresh(); } catch (e) { pictureSet = null; }
          // Build 129: menu-scene recency, read once per eviction.
          var menuRecent = false;
          try { menuRecent = menuSceneRecent(); } catch (e) { menuRecent = false; }
          var items = cache._items || null;
          if (items) {
            var list = [];
            for (var k in items) {
              var it = items[k];
              if (!it) continue;
              // Build 66: hot URLs are exempt from eviction.
              if (hotSet[k]) continue;
              // Build 126: current map's tilesets are never
              // eviction victims (build-125 poisoned tilesets).
              if (isTilesetUrl(k)) continue;
              // Build 129: menu-scene bitmaps are never
              // eviction victims while a menu scene is current
              // or recent (see evictRegistryToCap).
              if (menuExemptFor(k, menuRecent)) { try { menuExemptTotal++; } catch (e) {} continue; }
              // Build 109 D: sequence entries are never
              // eviction victims (entry kept, image kept).
              if ((bisectSeqEvictOff || ringActive) && isSeqUrl(k)) continue; // Build 113 ring exempt.
              var bm = it.bitmap || null;
              // Build 130 fix 1: a bitmap in the live tilemap
              // is never an eviction victim, by identity.
              if (tilemapSet && bm && tilemapSet.has(bm)) continue;
              // Build 139: same for the spriteset protected
              // set (tilemap layer canvases, character and
              // picture sprites).
              if (spritesetSet && bm && spritesetSet.has(bm)) continue;
              // Build 145: bust protection — a picture bitmap
              // named by the game is never an eviction victim,
              // even with no sprite yet (see pictureSetFresh);
              // a bitmap drawn in the last ~60 s or loaded
              // < ~30 s ago is never a victim either,
              // regardless of live (see isBustProtected).
              if (pictureSet && bm && pictureSet.has(bm)) continue;
              var __bustProt = false;
              try { __bustProt = isBustProtected(bm); } catch (e) { __bustProt = false; }
              if (__bustProt) continue;
              var ready = true;
              try { ready = bm && typeof bm.isReady === 'function' ? bm.isReady() : true; } catch (e) { ready = false; }
              if (!ready) continue;
              var px = 0;
              try { px = (bm && typeof bm.width === 'number' && typeof bm.height === 'number') ? bm.width * bm.height : 0; } catch (e) { px = 0; }
              var presentedAt = presentedAtOf(bm);
              list.push({ key: k, touch: (typeof it.touch === 'number' ? it.touch : 0), px: px, bm: bm, presentedAt: presentedAt, tier: victimTier(px, presentedAt) });
            }
            // Build 106: tiered victim order (presented large
            // oldest-first, never-presented large newest-first
            // retaining the head, small LRU) — the same order
            // as the registry path, so the cache path cannot
            // clear the head frames the registry path retained.
            list.sort(compareVictims);
            var n = nums.items, p = nums.pixels;
            for (var i = 0; i < list.length && (n > MAX_ITEMS || p > MAX_PX); i++) {
              // Build 106: pinned/protected bitmaps are skipped
              // and their cache keys are NOT deleted.
              var pinnedNow = false;
              try { pinnedNow = isBitmapPinned(list[i].bm, drawNow()); } catch (e) { pinnedNow = false; }
              if (pinnedNow) {
                try { pinnedSkippedTotal++; } catch (e) {}
                continue;
              }
              var deleted = false;
              try { deleted = delete items[list[i].key]; } catch (e) { deleted = false; }
              if (!deleted) continue;
              // Build 129 fix 2: count the key deletion (see evictRegistryToCap).
              try { cacheKeyDeletedTotal++; } catch (e) {}
              try { var dr = destroyBitmap(list[i].bm, liveSet, canvasMode, 'cache'); if (dr === 'texture') sweepDestroyed++; else if (dr === 'canvas') sweepCanvasFreed++; else if (dr === 'image') sweepImagesFreed++; } catch (e) {}
              n--; p -= list[i].px; evicted++;
            }
            return evicted;
          }
          if (typeof Map !== 'undefined' && cache instanceof Map) {
            // MZ: only the item count is capped (no pixel
            // total is available for a Map — the stats read
            // returns 0). Build 106: victims take the same
            // tier order as the MV branch (touch from the
            // registry), and pinned/protected bitmaps are
            // skipped with their keys kept.
            var mzList = [];
            cache.forEach(function (v, kk) {
              if (hotSet[kk]) return;
              // Build 126: current map's tilesets are never
              // eviction victims (build-125 poisoned tilesets).
              if (isTilesetUrl(kk)) return;
              // Build 129: menu-scene bitmaps are never
              // eviction victims while a menu scene is current
              // or recent (see evictRegistryToCap).
              if (menuExemptFor(kk, menuRecent)) { try { menuExemptTotal++; } catch (e) {} return; }
              if ((bisectSeqEvictOff || ringActive) && isSeqUrl(kk)) return; // Build 109 D / 113 ring.
              var bm2 = (v && v.bitmap) ? v.bitmap : v;
              // Build 130 fix 1: a bitmap in the live tilemap
              // is never an eviction victim, by identity.
              if (tilemapSet && bm2 && tilemapSet.has(bm2)) return;
              // Build 139: same for the spriteset protected set.
              if (spritesetSet && bm2 && spritesetSet.has(bm2)) return;
              // Build 145: bust protection (see the MV branch
              // above) — named picture bitmaps, recently drawn
              // or recently loaded bitmaps are never victims.
              if (pictureSet && bm2 && pictureSet.has(bm2)) return;
              var __bustProt2 = false;
              try { __bustProt2 = isBustProtected(bm2); } catch (e) { __bustProt2 = false; }
              if (__bustProt2) return;
              var rdy2 = true;
              try { rdy2 = bm2 && typeof bm2.isReady === 'function' ? bm2.isReady() : true; } catch (e) { rdy2 = false; }
              if (!rdy2) return;
              var px2 = bitmapPx(bm2);
              var presentedAt2 = presentedAtOf(bm2);
              mzList.push({ key: kk, bm: bm2, px: px2, touch: registryTouchOf(bm2), presentedAt: presentedAt2, tier: victimTier(px2, presentedAt2) });
            });
            mzList.sort(compareVictims);
            var over = cache.size - MAX_ITEMS;
            for (var j = 0; j < mzList.length && over > 0; j++) {
              var pinnedMz = false;
              try { pinnedMz = isBitmapPinned(mzList[j].bm, drawNow()); } catch (e) { pinnedMz = false; }
              if (pinnedMz) {
                try { pinnedSkippedTotal++; } catch (e) {}
                continue;
              }
              var didDelete = false;
              try { didDelete = cache.delete(mzList[j].key); } catch (e) { didDelete = false; }
              if (!didDelete) continue;
              // Build 129 fix 2: count the key deletion (see evictRegistryToCap).
              try { cacheKeyDeletedTotal++; } catch (e) {}
              try { var dr2 = destroyBitmap(mzList[j].bm, liveSet, canvasMode, 'cache'); if (dr2 === 'texture') sweepDestroyed++; else if (dr2 === 'canvas') sweepCanvasFreed++; else if (dr2 === 'image') sweepImagesFreed++; } catch (e) {}
              evicted++; over--;
            }
            return evicted;
          }
        } catch (e) { noteEvictCaught('evictToCap', e); }
        return evicted;
      }

      // Build 96 — registry-driven eviction: the fix for the
      // OOM kill. The cache path (evictToCap) only frees when
      // the ImageCache reads over its caps — but the cache's
      // nominal-px total collapses to ~0 (300 items / 300 px
      // at ~30 s in the build 65/67 crash logs) once its
      // entries are cleared 1x1 bitmaps, so it returns 0 and
      // nothing is freed for the last 4-6 minutes while Drill
      // keeps loading new frames. This path drives off the
      // registry instead: regPx counts EVERY bitmap still
      // holding decoded data, cache or not. When regPx
      // exceeds the same 100M nominal px threshold (MAX_PX,
      // now applied to all retained bitmaps), free the oldest
      // non-live, non-hot bitmaps until under it. Victims
      // come from the registry (WeakRefs, oldest first by
      // last-load touch); a victim IN the cache has its entry
      // (or entries — a bitmap can sit under more than one
      // key) deleted first, so a later loadBitmap re-fetches
      // instead of returning the cleared bitmap blank, and
      // then its image cleared; a victim NOT in the cache
      // (Drill-retained) just has its image cleared. The
      // live set (currently displayed) and the hot set
      // (reused UI) are exempt — Drill's decorator arrays and
      // the preload tank are deliberately NOT in the live set
      // (held, not displayed). On Canvas a null live set
      // fails closed for CLEARING (entries are still deleted,
      // exactly like evictToCap); on WebGL the touched guard
      // inside destroyBitmap is the protection. Returns the
      // number of cache entries deleted (like evictToCap), so
      // callers add it to evictedTotal the same way;
      // sweepRegFreed / sweepRegEvicted are the per-eviction
      // counts for the log line, and regFreedTotal /
      // regEvictedTotal the cumulative ones. Never throws.
      // Build 135 (Claude test 1, build-138 handoff):
      // why the last registry sweep stopped — forwarded
      // to the heap line. Values: 'not-over-cap' (regPx
      // already under the 100M MAX_PX), 'scene-not-started'
      // (119b gate), 'under-cap' (loop freed to the cap),
      // 'no-victims' (candidate list exhausted while still
      // over — every remaining bitmap is exempt/pinned/
      // not-ready), 'pass-limit-40' (switch I stopped it).
      var sweepStopReason = 'never';
      // Build 137 (Claude item 2): the last registry
      // sweep's sequence px and exempt px, forwarded to
      // the heap line (out.seqPx / out.exemptPx). Updated
      // by evictRegistryToCap's scan; stale between sweeps.
      var seqPxLast = 0;
      var exemptPxLast = 0;
      // Build 136: the build-135 hard registry ceiling was
      // REVERTED — it regressed rendering (black screen on
      // load: it freed up to 260 frames per sweep while
      // regPx stayed ~3.2 G, because the big frames are all
      // live/exempt, so it kept freeing frames the scene
      // was about to draw). Eviction is back to the build-134
      // behaviour (100M px build-96 cap loop + sync hook).
      function evictRegistryToCap(im) {
          // Build 119b: no registry eviction while the current scene has not
          // started (Boot/Now Loading). The title picture (titles1/*.png) was found
          // loaded-but-imageless in the 119 dump: non-sequence bitmaps are cleared
          // without a purge marker, so nothing ever reloads them.
          if (!sceneStartedNow()) { try { sweepStopReason = 'scene-not-started'; } catch (e) {} return 0; }
        var evicted = 0;
        sweepRegFreed = 0;
        sweepRegEvicted = 0;
        try {
          var rs = registryStats();
          if (!rs || rs.px <= MAX_PX) { try { sweepStopReason = 'not-over-cap'; } catch (e) {} return 0; }
          // Build 126: name the eviction (scene/map/tilesets)
          // on the reserved quota before any victim is picked.
          try { var __rctx = evictContextLine(); if (__rctx) send('evictlog', 'evict-registry ' + __rctx); } catch (e) {}
          // Branch once per eviction (like evictToCap): on
          // Canvas the live set is the only guard, on WebGL
          // the touched guard inside destroyBitmap is.
          var canvasMode = !isTextureGCReadable();
          var liveSet = null;
          if (canvasMode) {
            try { liveSet = liveSetFresh(); } catch (e) { liveSet = null; }
            if (liveSet) { try { sweepLiveCount = liveSet.size; } catch (e) { sweepLiveCount = 0; } }
          }
          // Build 130 fix 1: live tilemap set, read once per
          // eviction (see liveTilemapBitmaps).
          var tilemapSet = null;
          try { tilemapSet = tilemapSetFresh(); } catch (e) { tilemapSet = null; }
          // Build 139: spriteset protected set, read once
          // per eviction (see liveSpritesetBitmaps) — the
          // tilemap layer canvases, character and picture
          // sprites.
          var spritesetSet = null;
          try { spritesetSet = spritesetSetFresh(); } catch (e) { spritesetSet = null; }
          // Build 145: picture bitmaps named by the game,
          // read once per eviction (see pictureSetFresh).
          var pictureSet = null;
          try { pictureSet = pictureSetFresh(); } catch (e) { pictureSet = null; }
          // Bitmap -> cache keys, for the hot check and for
          // deleting the entry (or entries) on free. Built
          // once per eviction from a snapshot (the cache is
          // a few thousand entries at most; the registry
          // scan below is the same order). A bitmap can sit
          // under more than one key, so the value is an
          // array of keys.
          var cache = im._imageCache || im._cache || null;
          var bitmapToKeys = null;
          try {
            if (typeof Map !== 'undefined') {
              bitmapToKeys = new Map();
              var snap = snapshotCacheEntries(cache);
              for (var sk in snap) {
                try {
                  var arr = bitmapToKeys.get(snap[sk]);
                  if (!arr) { arr = []; bitmapToKeys.set(snap[sk], arr); }
                  arr.push(sk);
                } catch (e) {}
              }
            }
          } catch (e) { bitmapToKeys = null; }
          // Build 115: px held by ring-/D-exempt sequence frames. They
          // can never be victims, so they must not count toward the
          // cap target (build 115 log: regPx 2.37B, all of it sequence
          // frames; the loop freed every non-sequence bitmap and
          // emptied the ImageCache, so dialogue/menu bitmaps went
          // empty).
          var exemptPx = 0;
          var seqPx = 0;
          var sceneOwnedPx = 0;
          var list = [];
          // Build 127: verify the tileset exemption actually
          // covers the current map's tilesetNames before any
          // victim is cleared — counted in this same scan, so
          // the verification cannot drift from the decision.
          var tsSeen = 0, tsLive = 0, tsEx = 0;
          var tsMissed = [];
          // Build 129: menu-scene recency, read once per
          // eviction (menuSceneRecent refreshes the stamp
          // while a menu scene is current).
          var menuRecent = false;
          try { menuRecent = menuSceneRecent(); } catch (e) { menuRecent = false; }
          for (var i = 0; i < bitmapRegistry.length; i++) {
            var b = null;
            try { b = bitmapRegistry[i].deref(); } catch (e) { b = null; }
            if (!b) continue;
            // Build 130: count tilesets BEFORE the holding
            // skip below — a poisoned tileset has no image or
            // canvas, so it fails `holding` and was never
            // counted (build-129 verify seen=3 while six were
            // poisoned; the 3 seen were exactly the 3 healthy
            // ones). A poisoned tileset in the registry is
            // the bug signal, not a non-entry.
            var __isTs = false;
            try { __isTs = isTilesetUrl(b._url); } catch (e) {}
            if (__isTs) tsSeen++;
            if (__isTs && canvasMode && liveSet && liveSet.has(b)) tsLive++;
            var holding = false;
            try { if (b._image && b._image.src) holding = true; } catch (e) {}
            try { if (b.__canvas && typeof b.__canvas.width === 'number' && b.__canvas.width > 1) holding = true; } catch (e) {}
            if (!holding) continue;
            // Live bitmaps are exempt (Canvas only — on
            // WebGL the touched guard in destroyBitmap is
            // the protection, and liveSet stays null there).
            // A null live set does NOT skip the victim: the
            // entry is still deleted below (like
            // evictToCap), but destroyBitmap will refuse to
            // clear the image, and a later eviction with a
            // valid live set clears it.
            if (canvasMode && liveSet && liveSet.has(b)) continue;
            // Build 130 fix 1: a bitmap in the live tilemap
            // is never a victim, by identity (the registry
            // scan's live-set check uses a 1 s-cached walk
            // that can be stale across a map transfer).
            if (tilemapSet && tilemapSet.has(b)) continue;
            // Build 139: a bitmap in the spriteset protected
            // set (tilemap layer canvases, character and
            // picture sprites) is never a victim, by
            // identity. Its px is exempt from the cap target
            // like tileset px — it cannot be freed, so it
            // must not count toward what the loop has to free.
            if (spritesetSet && spritesetSet.has(b)) {
              try { var __sspx = (typeof b.width === 'number' && typeof b.height === 'number') ? b.width * b.height : 0; exemptPx += __sspx; } catch (e) {}
              continue;
            }
            var keys = null;
            if (bitmapToKeys) { try { keys = bitmapToKeys.get(b) || null; } catch (e) { keys = null; } }
            var hot = false;
            if (keys) {
              for (var hi = 0; hi < keys.length; hi++) { if (hotSet[keys[hi]]) { hot = true; break; } }
            }
            if (hot) continue;
            // Build 109 D: sequence bitmaps are never victims
            // on the registry path — the ring owns them
            // (build 113). Build 138: reverted to build-136
            // behavior — their px counts in exemptPx again
            // (it was split into seqPx by build 137, whose
            // ring pixel budget was reverted). seqPx is
            // still tallied here as a diagnostics-only split
            // for the heap line; the victim loop's target
            // (p, below) is exactly build 136's.
            if ((bisectSeqEvictOff || ringActive) && isSeqUrl(b._url)) {
              try { var __spx = (typeof b.width === 'number' && typeof b.height === 'number') ? b.width * b.height : 0; exemptPx += __spx; seqPx += __spx; } catch (e) {}
              continue; // Build 113 ring exempt.
            }
            var px = 0;
            try { px = (typeof b.width === 'number' && typeof b.height === 'number') ? b.width * b.height : 0; } catch (e) { px = 0; }
            var touch = 0;
            try { touch = registryTouchOf(b); } catch (e) { touch = 0; }
            // Build 126: current map's tilesets are never
            // victims (build-125 poisoned tilesets). Their px
            // is exempt from the cap target like sequence px.
            if (isTilesetUrl(b._url)) {
              try { exemptPx += px; tilesetExemptTotal++; tsEx++; } catch (e) {}
              continue;
            }
            // Build 129: menu-scene bitmaps are never victims
            // while a menu scene is current or within 30 s of
            // one (build-128: Menu__layer_gif cleared 94x
            // while Scene_Menu was current). Their px is
            // exempt from the cap target like tileset px.
            if (menuExemptFor(b._url, menuRecent)) {
              try { exemptPx += px; menuExemptTotal++; } catch (e) {}
              continue;
            }
            // Build 120b: scene-owned working set is not a victim.
            if (sceneEnterAt && touch >= sceneEnterAt && (sceneOwnedPx + px) <= SCENE_OWNED_MAX_PX) {
              sceneOwnedPx += px;
              exemptPx += px;
              continue;
            }
            // Build 145: bust protection — a picture bitmap
            // named by the game is never a victim, even with
            // no sprite yet (see pictureSetFresh); a bitmap
            // drawn in the last ~60 s or loaded < ~30 s ago
            // is never a victim either, regardless of live
            // (see isBustProtected). Their px is exempt from
            // the cap target like tileset px — they cannot be
            // freed, so they must not count toward what the
            // loop has to free.
            if (pictureSet && pictureSet.has(b)) {
              try { exemptPx += px; } catch (e) {}
              continue;
            }
            var __bustProt = false;
            try { __bustProt = isBustProtected(b); } catch (e) { __bustProt = false; }
            if (__bustProt) {
              try { exemptPx += px; } catch (e) {}
              continue;
            }
            var presentedAt = presentedAtOf(b);
            list.push({ bm: b, keys: keys, px: px, touch: touch, presentedAt: presentedAt, tier: victimTier(px, presentedAt) });
          }
          // Build 127: the verification — a tileset bitmap
          // must never reach the victim list. Log once per
          // map, or whenever one does (the bug signal), with
          // the counts from the scan above.
          try {
            for (var __vi = 0; __vi < list.length; __vi++) {
              try { if (isTilesetUrl(list[__vi].bm._url)) tsMissed.push(list[__vi].bm._url); } catch (e) {}
            }
            var __tset = currentTilesets();
            if (tsMissed.length > 0 || __tset.tilesetId !== tilesetVerifyLastId) {
              tilesetVerifyLastId = __tset.tilesetId;
              send('evictlog', 'tileset verify: mapId=' + __tset.mapId + ' tilesetId=' + __tset.tilesetId + ' seen=' + tsSeen + ' liveExempt=' + tsLive + ' tilesetExempt=' + tsEx + ' inVictimList=' + tsMissed.length + (tsMissed.length ? ' missed=[' + tsMissed.join(',') + ']' : ''));
            }
          } catch (e) {}
          // Build 106: tiered victim order — presented large
          // oldest-presented first, never-presented large
          // newest-touch first (admission control retaining
          // the preload head/frontier), small LRU. Live/hot
          // candidates are already excluded above; pinned/
          // protected victims are skipped in the loop with
          // their cache keys kept.
          list.sort(compareVictims);
          var p = rs.px - exemptPx;
          try { seqPxLast = seqPx; exemptPxLast = exemptPx; } catch (e) {}
          // Build 133 switch I: at most 40 clears per
          // registry sweep (see the flag comment above).
          // A bulk release (~310 in the 19:24:40 burst)
          // spreads over later sweeps instead of landing
          // in one tick. clearedThisSweep counts victims
          // actually cleared (cache key deleted and/or
          // image destroyed); pinned/skipped victims do
          // not count, so the cap never protects a bitmap
          // that was never going to be cleared.
          var clearedThisSweep = 0;
          var sweepStoppedByCap = false;
          for (var j = 0; j < list.length && p > MAX_PX; j++) {
            var victim = list[j];
            var clearedVictim = false;
            // Build 103 B — pin: a bitmap drawn within the last
            // 300 ms (or with a live PinUntil) is skipped, not
            // freed, and its cache keys are NOT deleted. If
            // every candidate is pinned the loop ends with
            // p > MAX_PX; the cap may be exceeded briefly
            // rather than a displayed frame being freed.
            var pinnedNow = false;
            try { pinnedNow = isBitmapPinned(victim.bm, drawNow()); } catch (e) { pinnedNow = false; }
            if (pinnedNow) {
              try { pinnedSkippedTotal++; } catch (e) {}
              continue;
            }
            // Build 145: bust backstop — the 1 s-cached
            // picture set can go stale between the scan and
            // this loop; refuse a bust-protected victim here
            // too, with its keys kept (like pinned).
            var __bustLoop = false;
            try { __bustLoop = isBustProtected(victim.bm); } catch (e) { __bustLoop = false; }
            if (__bustLoop) continue;
            if (victim.keys && cache) {
              for (var k = 0; k < victim.keys.length; k++) {
                try {
                  if (cacheDeleteKey(cache, victim.keys[k])) {
                    evicted++;
                    sweepRegEvicted++;
                    clearedVictim = true;
                    try { regEvictedTotal++; } catch (e) {}
                    // Build 129 fix 2: count the deletion here, where it actually happens — the build-128 counter in clearImageAndCanvas only fired when the key still existed at clear time, which the registry path had usually already deleted (cacheKeyDeleted stayed 0 in build 128).
                    try { cacheKeyDeletedTotal++; } catch (e) {}
                  }
                } catch (e) {}
              }
            }
            var dr = null;
            try { dr = destroyBitmap(victim.bm, liveSet, canvasMode, 'registry'); } catch (e) { dr = null; }
            if (dr) {
              clearedVictim = true;
              sweepRegFreed++;
              try { regFreedTotal++; } catch (e) {}
              // Mirror evictToCap: the per-eviction counters
              // (sweepDestroyed / sweepCanvasFreed /
              // sweepImagesFreed) are the TOTAL freed by this
              // eviction, both paths — the log line's "freed
              // N image(s)" must count the registry path's
              // frees too, or it reads 0 while the registry
              // freed dozens. The registry breakout
              // (sweepRegFreed) still says which deleter did
              // it.
              if (dr === 'texture') sweepDestroyed++;
              else if (dr === 'canvas') sweepCanvasFreed++;
              else if (dr === 'image') sweepImagesFreed++;
              p -= victim.px;
            }
            if (clearedVictim) {
              clearedThisSweep++;
              if (bisectSweepCap && clearedThisSweep >= 40) {
                try { sweepCapTotal++; } catch (e) {}
                sweepStoppedByCap = true;
                break;
              }
            }
          }
          // Build 135: name why the sweep stopped, for the
          // heap line (test 1). The loop ends only three
          // ways: p reached the cap, the list ran out, or
          // switch I stopped it.
          try {
            if (sweepStoppedByCap) sweepStopReason = 'pass-limit-40';
            else if (p <= MAX_PX) sweepStopReason = 'under-cap';
            else sweepStopReason = 'no-victims';
          } catch (e) {}
          // Build 136: no ceiling call here (reverted).
          return evicted;
        } catch (e) { noteEvictCaught('evictRegistryToCap', e); }
        return evicted;
      }

      // Build 71 — sweep liveness (Claude Q1): the tick
      // increments on EVERY sweep, the start/end timestamps
      // bracket it, and the busy flag is set with
      // try/finally — so a dead timer shows as a frozen
      // tick + growing age, and a sweep that throws still
      // clears busy and records its end. The registry is
      // pruned here too (dead WeakRefs drop out on the 5 s
      // cadence). The early return (no ImageManager yet)
      // still passes through the finally, so the tick/start/
      // end/busy stay truthful even before the game loads.
      function sweep() {
        try { sweepTick++; } catch (e) {}
        try { sweepLastStart = Date.now(); } catch (e) {}
        sweepBusy = true;
        try {
          // Build 109 E: pass-through — tick stamps above stay
          // truthful, but no GC-idle clamp, release, or
          // eviction runs. The clear-count wrapper still
          // installs (observation).
          if (bisectPass) { try { tryInstallClearHook(); } catch (e) {} return; }
          try { applyPixiGCIdle(); } catch (e) {}
          var im = (typeof window.ImageManager !== 'undefined') ? window.ImageManager : null;
          if (!im || typeof im.releaseReservation !== 'function') return;
          try { pruneRegistry(); } catch (e) {}
          // Build 106: prune expired protection entries and
          // release stale lookahead reservations, so neither
          // registry can linger past its bound.
          try { pruneProtection(); } catch (e) {}
          // Build 113: ring bound also enforced on sweep
          // (frames drawn at admission age past the guard).
          try { ringEnforce(); } catch (e) {}
          try { releaseExpiredLookaheadReservations(); } catch (e) {}
          // Build 96: retry the _truncateCache hook install
          // if it did not take at boot (ImageCache was not
          // defined yet) — a one-line flag check once it is.
          // Build 102: same retry for the blt touch hook.
          try { tryInstallTruncateHook(); } catch (e) {}
          try { tryInstallBltTouchHook(); } catch (e) {}
          try { tryInstallClearHook(); } catch (e) {}
          var now = Date.now();
          var staleMs = 60000;
          var released = [];
          for (var id in reservations) {
            var rec = reservations[id];
            var fresh = false;
            for (var i = 0; i < rec.files.length; i++) {
              var t = lastLoad[rec.files[i]];
              if (t && (now - t) < staleMs) { fresh = true; break; }
            }
            // Build 109 D: never release a reservation holding
            // sequence files (release would expose them to the
            // engine truncate; D means sequence eviction off).
            var hasSeq = false;
            if (bisectSeqEvictOff || ringActive) {
              for (var si = 0; si < rec.files.length; si++) {
                if (String(rec.files[si]).indexOf('Special__actionSeq') !== -1) { hasSeq = true; break; }
              }
            }
            if (!fresh && !hasSeq) released.push(id);
          }
          for (var j = 0; j < released.length; j++) {
            try { im.releaseReservation(released[j]); } catch (e) {}
            delete reservations[released[j]];
          }
          // Bound the lastLoad tracker itself: one entry per
          // unique file ever loaded is a slow leak over a long
          // session. Entries older than 5 min are long past
          // the 60 s staleness window, so dropping them cannot
          // keep a live reservation fresh.
          var pruneBefore = now - LASTLOAD_PRUNE_MS;
          for (var fk in lastLoad) {
            if (lastLoad[fk] < pruneBefore) delete lastLoad[fk];
          }
          // Make the release take effect now: the engine only
          // truncates on `add`, so released bitmaps would sit
          // until the next load. _truncateCache is the engine's
          // own LRU eviction — reserved and not-ready bitmaps
          // are held, everything else over the limit goes.
          // (Build 96: this call now goes through the
          // _truncateCache hook, so the entries it deletes
          // have their images freed immediately instead of
          // waiting for the registry sweep below.)
          if (released.length) {
            try {
              var cache = im._imageCache || im._cache || null;
              if (cache && typeof cache._truncateCache === 'function') cache._truncateCache();
            } catch (e) {}
          }
          // Build 96: the cache path first (it bounds the
          // cache ITEM count), then the registry path (it
          // bounds all retained decoded images — the fix).
          // The registry path runs even when the cache path
          // returns 0 (the frozen state: cache under caps,
          // registry over threshold). regBeforePx is the
          // pre-eviction registry total, for the log line.
          var regBefore = registryStats();
          var regBeforePx = regBefore ? regBefore.px : 0;
          var evicted = evictToCap(im);
          var regEvicted = evictRegistryToCap(im);
          // Build 68: cumulative evictions (diagnostic).
          try { evictedTotal += evicted + regEvicted; } catch (e) {}
          if (evicted > 0 || regEvicted > 0 || sweepRegFreed > 0) {
            send('memory', 'cache sweep: cap enforced — evicted ' + evicted + ' entries (oldest first), registry freed ' + sweepRegFreed + ' bitmap(s) / deleted ' + sweepRegEvicted + ' entr(ies) (regPx ' + regBeforePx + ' -> ' + registryStats().px + '), truncateHook freed ' + truncateFreedTotal + ' total, released ' + released.length + ' stale reservation(s), destroyed ' + sweepDestroyed + ' texture(s), freed ' + sweepCanvasFreed + ' canvas(es), freed ' + sweepImagesFreed + ' image(s), live=' + sweepLiveCount + ' skipped=' + sweepLiveSkipped + ', ' + cacheStatsText() + ', ' + registryStatsText() + ', ' + hotStatsText());
          } else if (released.length) {
            send('memory', 'cache sweep: released ' + released.length + ' stale reservation(s), ' + cacheStatsText());
          }
        } catch (e) { noteEvictCaught('sweep', e); }
        finally { sweepBusy = false; try { sweepLastEnd = Date.now(); } catch (e) {} }
      }

      // Build 71 — defer the action-sequence preload
      // (Claude Q4 option 2). Drill's action-sequence core
      // reserves EVERY frame of a sequence up front when
      // gif_preload is on (reserveBitmap per frame), and the
      // return value is NEVER used (0 assignments in the
      // file — both calls are bare statements) — playback
      // loads the current frame via loadBitmap on every
      // frame change. So a reserve for a path under
      // img/Special__actionSeq/ is pure preload and can be
      // skipped: no cache entry, no reservation, no download
      // up front. The wrapper returns a shared placeholder
      // Bitmap (0x0, isReady true) so a caller that keeps
      // the return value never sees null; it is never drawn
      // (playback uses loadBitmap). The folder is
      // 'img/Special__actionSeq/' (Drill sets
      // data['gif_src_file'] to exactly that) — the check is
      // a contains-match so a leading-path variation still
      // defers. Normal (non-actionSeq) reserves are
      // unaffected.
      var actionSeqPlaceholderBm = null;
      function isActionSeqFolder(folder) {
        try { return String(folder || '').indexOf('Special__actionSeq') !== -1; } catch (e) { return false; }
      }
      function actionSeqPlaceholder() {
        try {
          if (actionSeqPlaceholderBm) return actionSeqPlaceholderBm;
          var B = (typeof window.Bitmap !== 'undefined') ? window.Bitmap : null;
          if (B && typeof B === 'function') {
            try { actionSeqPlaceholderBm = new B(); } catch (e) { actionSeqPlaceholderBm = null; }
          }
          if (!actionSeqPlaceholderBm) {
            actionSeqPlaceholderBm = { width: 0, height: 0, isReady: function () { return true; } };
          }
          return actionSeqPlaceholderBm;
        } catch (e) {
          return { width: 0, height: 0, isReady: function () { return true; } };
        }
      }
      // Build 139 switch K: the intent-only placeholder —
      // a plain object, never a Bitmap. Shared: Drill's
      // preload tank holds one reference per frame and
      // never reads or mutates it.
      var coasIntentPlaceholderObj = null;
      function coasIntentPlaceholder() {
        try {
          if (!coasIntentPlaceholderObj) {
            coasIntentPlaceholderObj = { width: 0, height: 0, isReady: function () { return true; }, addLoadListener: function () {} };
          }
          return coasIntentPlaceholderObj;
        } catch (e) {
          return { width: 0, height: 0, isReady: function () { return true; }, addLoadListener: function () {} };
        }
      }

      // Build 139 switch J — COAS window loading.
      // Read of the frame path (Drill_CoreOfActionSequence.js,
      // verified against the plugin source, not Claude's
      // summary): drill_spriteMain_initAttr loads EVERY frame
      // of every state/act into the flat
      // _drill_COAS_stateBitmap / _drill_COAS_actBitmap
      // arrays at sprite creation. Those arrays are read ONLY
      // by drill_spriteMain_isAllBitmapReady (the
      // wait-for-preload gate); display never reads them —
      // drill_spriteMain_updateParentBitmap re-loads the
      // CURRENT frame by name via ImageManager.loadBitmap on
      // every frame change (controller _drill_curBitmapName).
      // So the arrays are a preload + ready gate, and
      // deferring all but a sliding window (current index ±6)
      // cannot blank a displayed frame: the displayed frame
      // is always loaded by name at frame-change time, and a
      // placeholder reports isReady() true so the gate never
      // blocks on a deferred frame. Resolution runs in the
      // updateParentBitmap wrap, only when the current frame
      // name changes. Installed lazily from the scene-dump
      // poller (the plugin loads after this script); a no-op
      // when J is OFF or COAS is absent. Decorators created
      // before the patch installs keep the original loader.
      var COAS_WINDOW = 6;
      function coasPlaceholderEntry(folder, file, tint, smooth) {
        return {
          width: 0, height: 0,
          _url: String(folder || '') + encodeURIComponent(String(file || '')) + '.png',
          __iosrpgmCoasPlaceholder: true,
          __iosrpgmCoasFolder: folder, __iosrpgmCoasFile: file,
          __iosrpgmCoasTint: tint, __iosrpgmCoasSmooth: smooth,
          isReady: function () { return true; }
        };
      }
      function coasLoadFrame(folder, file, tint, smooth) {
        try {
          var im = (typeof window.ImageManager !== 'undefined') ? window.ImageManager : null;
          if (!im || typeof im.loadBitmap !== 'function') return null;
          return im.loadBitmap(folder, file, tint, smooth);
        } catch (e) { return null; }
      }
      // Resolve placeholders within ±COAS_WINDOW of the
      // decorator's current frame name, in both flat arrays.
      // Runs on frame change only (name cached on the
      // decorator). Placeholders outside the window stay
      // placeholders — they are never drawn, only gated on.
      function coasResolveWindow(decorator) {
        try {
          if (!decorator || !decorator._drill_controller) return;
          var cur = '';
          try { cur = decorator._drill_controller._drill_curBitmapName || ''; } catch (e) {}
          if (!cur) return;
          if (cur === decorator.__iosrpgmCoasLastCur) return;
          decorator.__iosrpgmCoasLastCur = cur;
          var arrs = [];
          try { if (decorator._drill_COAS_stateBitmap) arrs.push(decorator._drill_COAS_stateBitmap); } catch (e) {}
          try { if (decorator._drill_COAS_actBitmap) arrs.push(decorator._drill_COAS_actBitmap); } catch (e) {}
          for (var a = 0; a < arrs.length; a++) {
            var arr = arrs[a];
            var idx = -1;
            for (var i = 0; i < arr.length; i++) {
              try {
                var e0 = arr[i];
                if (!e0) continue;
                var nm = '';
                if (e0.__iosrpgmCoasPlaceholder) nm = e0.__iosrpgmCoasFile || '';
                else if (typeof e0._url === 'string') {
                  var u = e0._url;
                  try { u = decodeURIComponent(u); } catch (e2) {}
                  var slash = u.lastIndexOf('/');
                  nm = (slash >= 0) ? u.slice(slash + 1) : u;
                  if (nm.slice(-4) === '.png') nm = nm.slice(0, -4);
                }
                if (nm === cur) { idx = i; break; }
              } catch (e) {}
            }
            if (idx < 0) continue;
            for (var j = Math.max(0, idx - COAS_WINDOW); j <= Math.min(arr.length - 1, idx + COAS_WINDOW); j++) {
              try {
                var ent = arr[j];
                if (ent && ent.__iosrpgmCoasPlaceholder) {
                  var real = coasLoadFrame(ent.__iosrpgmCoasFolder, ent.__iosrpgmCoasFile, ent.__iosrpgmCoasTint, ent.__iosrpgmCoasSmooth);
                  if (real) { arr[j] = real; try { coasWindowResolvedTotal++; } catch (e) {} }
                }
              } catch (e) {}
            }
          }
        } catch (e) {}
      }
      function tryInstallCoasWindow() {
        try {
          if (!bisectCoasWindow) return;
          if (coasWindowInstalled) return;
          var D = (typeof window.Drill_COAS_SpriteDecorator !== 'undefined') ? window.Drill_COAS_SpriteDecorator : null;
          if (!D || !D.prototype || typeof D.prototype.drill_spriteMain_initAttr !== 'function') return;
          if (D.prototype.drill_spriteMain_initAttr.__iosrpgmCoasWindow) { coasWindowInstalled = true; return; }
          coasWindowInstalled = true;
          // Windowed initAttr: same shape as the original
          // (flat per-state/per-act arrays, same order), but
          // only frames within ±COAS_WINDOW of the current
          // frame name are real Bitmaps; the rest are URL
          // placeholders. At creation the current name is
          // usually '' (the controller sets it on its first
          // update, before the decorator's first frame
          // change resolves the window) — then the window is
          // anchored at index 0 of each array.
          D.prototype.drill_spriteMain_initAttr = function () {
            try {
              var data = this._drill_controller.drill_data();
              this._drill_COAS_stateBitmap = [];
              this._drill_COAS_actBitmap = [];
              var curName = '';
              try { curName = this._drill_controller._drill_curBitmapName || ''; } catch (e) {}
              try { coasWindowSpritesTotal++; } catch (e2) {}
              var self = this;
              function __build(tank, arrName) {
                var flat = [];
                for (var i = 0; i < tank.length; i++) {
                  var t = tank[i];
                  var names = (t && t['gif_src']) ? t['gif_src'] : [];
                  for (var j = 0; j < names.length; j++) flat.push({ file: names[j], folder: t['gif_src_file'], tint: t['tint'], smooth: t['smooth'] });
                }
                var anchor = -1;
                if (curName) { for (var k = 0; k < flat.length; k++) { if (flat[k].file === curName) { anchor = k; break; } } }
                if (anchor < 0) anchor = 0;
                var out = [];
                for (var m = 0; m < flat.length; m++) {
                  if (Math.abs(m - anchor) <= COAS_WINDOW) {
                    var real = coasLoadFrame(flat[m].folder, flat[m].file, flat[m].tint, flat[m].smooth);
                    if (real) { out.push(real); try { coasWindowLoadedTotal++; } catch (e) {} }
                    else { out.push(coasPlaceholderEntry(flat[m].folder, flat[m].file, flat[m].tint, flat[m].smooth)); try { coasWindowPlaceholdersTotal++; } catch (e) {} }
                  } else {
                    out.push(coasPlaceholderEntry(flat[m].folder, flat[m].file, flat[m].tint, flat[m].smooth));
                    try { coasWindowPlaceholdersTotal++; } catch (e) {}
                  }
                }
                self[arrName] = out;
              }
              try { __build(data['state_tank'] || [], '_drill_COAS_stateBitmap'); } catch (e) {}
              try { __build(data['act_tank'] || [], '_drill_COAS_actBitmap'); } catch (e) {}
            } catch (e) {}
          };
          try { D.prototype.drill_spriteMain_initAttr.__iosrpgmCoasWindow = true; } catch (e) {}
          // Frame-change resolution: after the original sets
          // the parent bitmap for the new current frame,
          // resolve the window around it.
          if (typeof D.prototype.drill_spriteMain_updateParentBitmap === 'function' &&
              !D.prototype.drill_spriteMain_updateParentBitmap.__iosrpgmCoasWindow) {
            var origUpdateParent = D.prototype.drill_spriteMain_updateParentBitmap;
            var wrappedUpdateParent = function () {
              var r = origUpdateParent.apply(this, arguments);
              try { coasResolveWindow(this); } catch (e) {}
              return r;
            };
            try { wrappedUpdateParent.__iosrpgmCoasWindow = true; } catch (e) {}
            D.prototype.drill_spriteMain_updateParentBitmap = wrappedUpdateParent;
          }
          try { send('memory', 'coas window: patched Drill_COAS_SpriteDecorator (J ON, window ±' + COAS_WINDOW + ')'); } catch (e) {}
        } catch (e) {}
      }

      // Build 71 — wrap the Bitmap constructor so EVERY
      // `new Bitmap()` registers in the WeakRef registry
      // (the path Bitmap.load() takes, which bypasses the
      // ImageCache). The sweeper installs at document start,
      // before rpg_core.js defines Bitmap, so this polls
      // every 100 ms until Bitmap exists (300 tries = 30 s,
      // then it gives up — the reserve/load hooks still
      // register ImageManager bitmaps). Reflect.construct
      // preserves `instanceof` for BOTH the wrapper and the
      // original, and the wrapper copies the original's
      // enumerable statics (Bitmap.load et al.) so the
      // engine keeps working. A Bitmap created before the
      // wrap (or via a captured pre-wrap reference) is
      // simply not registered by this path — the hooks are
      // the other net. Never throws; a failed install leaves
      // the game exactly as it was.
      var bitmapWrapInstalled = false;
      var bitmapWrapTries = 0;
      var bitmapWrapTimer = null;
      function tryInstallBitmapWrap() {
        try {
          // Build 109 E: no constructor replacement in
          // pass-through (registration is behaviour-adjacent);
          // counting wrappers still install.
          if (bisectPass) { try { tryInstallBltTouchHook(); } catch (e) {} try { tryInstallClearHook(); } catch (e) {} return; }
          if (bitmapWrapInstalled) return;
          var B = (typeof window.Bitmap !== 'undefined') ? window.Bitmap : null;
          if (!B || typeof B !== 'function') {
            bitmapWrapTries++;
            if (bitmapWrapTries >= 300 && bitmapWrapTimer) { clearInterval(bitmapWrapTimer); bitmapWrapTimer = null; }
            return;
          }
          if (bitmapWrapTimer) { clearInterval(bitmapWrapTimer); bitmapWrapTimer = null; }
          bitmapWrapInstalled = true;
          if (typeof Reflect === 'undefined' || typeof Reflect.construct !== 'function') return;
          var OrigBitmap = B;
          function BitmapWrapper() {
            var inst = Reflect.construct(OrigBitmap, arguments, OrigBitmap);
            try { registerBitmap(inst); } catch (e) {}
            return inst;
          }
          try { BitmapWrapper.prototype = OrigBitmap.prototype; } catch (e) {}
          try {
            for (var k in OrigBitmap) { try { BitmapWrapper[k] = OrigBitmap[k]; } catch (e2) {} }
          } catch (e) {}
          window.Bitmap = BitmapWrapper;
          // Build 102 — hook blt / bltImage so a bitmap being
          // DRAWN refreshes its registry touch (see below).
          try { tryInstallBltTouchHook(); } catch (e) {}
          try { tryInstallClearHook(); } catch (e) {}
        } catch (e) {}
      }

      // Build 102 — refresh the registry touch of the bitmaps
      // a blt actually draws. Drill's animation plugins keep
      // their frame bitmaps in plugin arrays, never in the
      // scene tree, so the live walk above never sees them —
      // and they draw through Bitmap.prototype.blt / bltImage
      // (source -> destination canvas), not through a sprite's
      // bitmap. Hooking both methods refreshes the touch of
      // the destination (this) and the source on every draw,
      // so a frame being actively drawn is the newest entry
      // and the registry eviction (oldest-first) never frees
      // it. A frame that stops being drawn ages out normally.
      // Idempotent on the methods themselves (marker, like
      // the truncate hook) so a second injection never
      // double-wraps. Installed from tryInstallBitmapWrap
      // (Bitmap exists by then) and retried by the sweep.
      // Never throws; a failed install leaves the engine
      // exactly as it was.
      var bltTouchHookInstalled = false;
      var bltTouchHookCalls = 0;
      function tryInstallBltTouchHook() {
        try {
          if (bltTouchHookInstalled) return;
          var B = (typeof window.Bitmap !== 'undefined') ? window.Bitmap : null;
          if (!B || !B.prototype) return;
          var names = ['blt', 'bltImage'];
          var anyInstalled = false;
          for (var i = 0; i < names.length; i++) {
            var name = names[i];
            var orig = B.prototype[name];
            if (typeof orig !== 'function') continue;
            if (orig.__iosrpgmBltTouchHook) { anyInstalled = true; continue; }
            var wrapped = (function (origFn) {
              var w = function (source) {
                // Build 103 E — count wrapped blt calls, so the
                // heap line can say whether the hook ever fires.
                try { bltTouchHookCalls++; } catch (e) {}
                // Build 109: draw-source sequence count +
                // presented ring (observation in every switch
                // position, including E).
                try {
                  if (source && typeof source === 'object' && isSeqUrl(source._url)) {
                    bltSeqTotal++;
                    var bParsed = parseSequenceUrl(source._url);
                    if (bParsed) {
                      var bImg = null;
                      try { bImg = source._image || null; } catch (e) { bImg = null; }
                      notePresented(bParsed.num, !!(bImg && bImg.complete),
                        (bImg && typeof bImg.naturalWidth === 'number' ? bImg.naturalWidth : -1),
                        bImg ? '1' : '?');
                    }
                  }
                } catch (e) {}
                // Build 130 fix 4: the tilemap draws through
                // blt/bltImage, which the drawImage guard never
                // sees — a poisoned (ready, empty) tileset
                // source silently draws nothing, because the
                // engine's own bounds check (sx+sw <=
                // source.width) fails at width 0. Queue a
                // re-request of the source into itself
                // (cooldown-gated inside reRequestBitmap, so
                // this costs one cheap width read per blt once
                // the cooldown is set), then fall through to
                // the original, which no-ops on the empty
                // source. Healthy sources (width > 1) take the
                // fast path with no extra work.
                try {
                  if (source && typeof source === 'object') {
                    var __sw = -1;
                    try { __sw = (typeof source.width === 'number') ? source.width : -1; } catch (e) {}
                    if (__sw >= 0 && __sw <= 1) {
                      var __sst = null;
                      try { __sst = source._loadingState; } catch (e) {}
                      if (__sst === 'loaded' && typeof source._url === 'string' && source._url) {
                        try { reRequestBitmap(source, 'blt'); } catch (e) {}
                      }
                    }
                  }
                } catch (e) {}
                if (!bisectPass) {
                  try { touchRegistryBitmap(this); } catch (e) {}
                  try { if (source) touchRegistryBitmap(source); } catch (e) {}
                }
                // Build 106: stamp the SOURCE as presented (the
                // sequence frame being shown) for Tier A victim
                // order, and stream lookahead ahead of it. The
                // destination is the composition canvas, not a
                // presented frame, so it is not stamped. The
                // stamp uses drawNow(), the guard draw clock, so
                // presentedAt values stay comparable.
                try {
                  if (source && typeof source === 'object' && !bisectPass) {
                    source.__iosrpgmPresentedAt = drawNow();
                    if (typeof source._url === 'string' && source._url) {
                      noteKnownFrameUrl(source._url, source);
                      maybeLookahead(source._url, 'present');
                    }
                  }
                } catch (e) {}
                return origFn.apply(this, arguments);
              };
              try { w.__iosrpgmBltTouchHook = true; } catch (e) {}
              return w;
            })(orig);
            B.prototype[name] = wrapped;
            anyInstalled = true;
          }
          if (anyInstalled) bltTouchHookInstalled = true;
        } catch (e) {}
      }

      // Build 96 — wrap the engine's _truncateCache so the
      // engine cannot drop a cache entry without freeing its
      // image (belt-and-braces for the registry sweep, which
      // catches such bitmaps within 5 s anyway; the hook
      // prevents the accumulation BETWEEN sweeps during a
      // burst). The wrapper snapshots the entry keys (bitmap
      // per key) before the original runs, runs it, and for
      // every key it deleted clears that bitmap's image via
      // the same destroyBitmap / clearImageAndCanvas path —
      // unless the bitmap is live or its key is hot. It does
      // NOT change the engine's 10M px budget or
      // _mustBeHeld: the original decides what to delete,
      // the hook only frees what it deleted. The live set is
      // the cached one (liveSetFresh, at most 1 s old) — the
      // hook runs on every cache add (up to ~270/s in a
      // burst) and cannot walk the scene per call; a bitmap
      // that became live within that window was just loaded
      // (touch refreshed), so it is the newest entry and
      // _truncateCache (oldest-first) will not delete it.
      // Installed once (flag); the sweep retries the install
      // if ImageCache was not defined at boot. Never throws;
      // a failed install leaves the engine exactly as it was
      // (the registry sweep still frees the bitmaps).
      var truncateHookInstalled = false;
      function tryInstallTruncateHook() {
        try {
          if (bisectPass) return; // Build 109 E: engine truncate untouched.
          if (truncateHookInstalled) return;
          var IC = (typeof window.ImageCache !== 'undefined') ? window.ImageCache : null;
          if (!IC || !IC.prototype || typeof IC.prototype._truncateCache !== 'function') return;
          // Idempotent on the prototype itself: if this script is
          // injected twice into the same JS context (no page
          // reload), the second injection must NOT wrap the
          // already-wrapped method — a nested wrapper would walk
          // a stale scene and free bitmaps the outer wrapper's
          // live set protects. The script-scoped flag above only
          // guards one injection; the marker on the method
          // guards across injections.
          if (IC.prototype._truncateCache.__iosrpgmTruncateHook) { truncateHookInstalled = true; return; }
          truncateHookInstalled = true;
          var origTruncate = IC.prototype._truncateCache;
          var wrappedTruncate = function () {
            var before = null;
            try { before = snapshotCacheEntries(this); } catch (e) { before = null; }
            var r = origTruncate.apply(this, arguments);
            if (!before) return r;
            try {
              var canvasMode = !isTextureGCReadable();
              var liveSet = null;
              if (canvasMode) { try { liveSet = liveSetFresh(); } catch (e) { liveSet = null; } }
              // Build 130 fix 1: live tilemap set, read once
              // per truncation (see liveTilemapBitmaps).
              var tilemapSetT = null;
              try { tilemapSetT = tilemapSetFresh(); } catch (e) { tilemapSetT = null; }
              // Build 139: spriteset protected set, read once
              // per truncation (see liveSpritesetBitmaps).
              var spritesetSetT = null;
              try { spritesetSetT = spritesetSetFresh(); } catch (e) { spritesetSetT = null; }
              // Build 129: menu-scene recency, read once per truncation.
              var menuRecent = false;
              try { menuRecent = menuSceneRecent(); } catch (e) { menuRecent = false; }
              var truncateFreedAny = false;
              for (var key in before) {
                try {
                  if (cacheHasKey(this, key)) continue;
                  if (hotSet[key]) continue;
                  if ((bisectSeqEvictOff || ringActive) && isSeqUrl(key)) continue; // Build 109 D / 113 ring.
                  // Build 126: current map's tilesets are never
                  // freed here (build-125 poisoned tilesets).
                  if (isTilesetUrl(key)) continue;
                  // Build 129: menu-scene bitmaps are never
                  // freed here while a menu scene is current or
                  // recent (see evictRegistryToCap).
                  if (menuExemptFor(key, menuRecent)) { try { menuExemptTotal++; } catch (e) {} continue; }
                  var bm = before[key];
                  if (!bm) continue;
                  // Build 130 fix 1: a bitmap in the live
                  // tilemap is never freed here, by identity.
                  if (tilemapSetT && tilemapSetT.has(bm)) continue;
                  // Build 139: same for the spriteset
                  // protected set (tilemap layer canvases,
                  // character and picture sprites).
                  if (spritesetSetT && spritesetSetT.has(bm)) continue;
                  if (canvasMode) {
                    if (!liveSet) continue;
                    if (liveSet.has(bm)) continue;
                  }
                  // Build 106: a large never-presented bitmap
                  // (a preload head/frontier frame) is NOT
                  // cleared here — the engine truncates oldest
                  // entries first, so clearing on delete would
                  // free exactly the head frames the tiered
                  // registry eviction retains. Defer it to the
                  // registry path (tail-first admission
                  // control; sweep + sync eviction bound the
                  // total). Presented large and small bitmaps
                  // still free on delete as before.
                  try {
                    var bmp = bitmapPx(bm);
                    if (bmp >= LARGE_PX && presentedAtOf(bm) === null) continue;
                  } catch (e) {}
                  var dr = null;
                  try { dr = destroyBitmap(bm, liveSet, canvasMode, 'truncate'); } catch (e) { dr = null; }
                  if (dr) { try { truncateFreedTotal++; truncateFreedAny = true; } catch (e) {} }
                } catch (e) { continue; }
              }
              // Build 126: name the truncation (scene/map/
              // tilesets) when it freed anything — throttled
              // inside evictContextLine (1 per 5 s).
              try {
                if (truncateFreedAny) {
                  var __tctx = evictContextLine();
                  if (__tctx) send('evictlog', 'evict-truncate ' + __tctx);
                }
              } catch (e) {}
            } catch (e) { noteEvictCaught('truncateHook', e); }
            return r;
          };
          try { wrappedTruncate.__iosrpgmTruncateHook = true; } catch (e) {}
          IC.prototype._truncateCache = wrappedTruncate;
        } catch (e) {}
      }

      var bootTimer = setInterval(function () {
        sweepTries++;
        try {
          var im = (typeof window.ImageManager !== 'undefined') ? window.ImageManager : null;
          if (!im || typeof im.reserveBitmap !== 'function' || typeof im.loadBitmap !== 'function') {
            if (sweepTries >= 300) clearInterval(bootTimer);
            return;
          }
          clearInterval(bootTimer);
          if (sweepInstalled) return;
          sweepInstalled = true;
          if (!bisectPass) { try { applyPixiGCIdle(); } catch (e) {} }
          var origReserve = im.reserveBitmap;
          var origLoad = im.loadBitmap;
          im.reserveBitmap = function (folder, filename, hue, smooth, reservationId) {
            // Build 139 switch K — no actionSeq reserve:
            // register intent only, do not create Bitmaps.
            // Takes precedence over switch A (which returns
            // one shared placeholder Bitmap). The intent is
            // recorded (folder + filename, capped samples)
            // for the heap line; the returned plain object
            // only needs isReady() — Drill's preload tank
            // holds it and never reads it (playback loads
            // the current frame via loadBitmap on every
            // frame change). A shared object: the tank holds
            // one reference per frame, and nothing mutates
            // it; addLoadListener is a no-op for safety.
            if (bisectNoSeqReserve && isActionSeqFolder(folder)) {
              try {
                coasReserveSkippedTotal++;
                var __ikey = String(folder || '') + String(filename || '');
                if (!coasReserveIntentSeen[__ikey]) {
                  coasReserveIntentSeen[__ikey] = true;
                  coasReserveIntentCount++;
                  if (coasReserveIntentSamples.length < 50) coasReserveIntentSamples.push(__ikey);
                }
              } catch (e) {}
              return coasIntentPlaceholder();
            }
            // Build 71 — defer the action-sequence preload:
            // a reserve for img/Special__actionSeq/ is NOT
            // executed (no cache entry, no reservation, no
            // download). The frame loads on demand via
            // loadBitmap when the sequence plays. The
            // reservation is NOT recorded and the load is NOT
            // counted toward the hot set (nothing was
            // reserved or loaded).
            if (deferActive && isActionSeqFolder(folder)) {
              return actionSeqPlaceholder();
            }
            try {
              if (reservationId) {
                var id = String(reservationId);
                var rec = reservations[id];
                if (!rec) { rec = { files: [], firstSeen: Date.now() }; reservations[id] = rec; }
                var fk = fileKey(folder, filename);
                if (rec.files.indexOf(fk) === -1) rec.files.push(fk);
              }
            } catch (e) {}
            var rr = origReserve.apply(this, arguments);
            // Build 71: register the bitmap (WeakRef — the
            // registry's ground truth for the bypass case).
            try { registerBitmap(rr); } catch (e) {}
            // Build 96: refresh the registry last-load touch
            // (the registry eviction frees oldest first).
            try { touchRegistryBitmap(rr); } catch (e) {}
            // Build 145: stamp the load time for the sweep's
            // loaded-recency rule (see loadedMsAgoOf).
            try { if (rr) rr.__iosrpgmLoadedAt = Date.now(); } catch (e) {}
            // Build 106: prove the frame URL exists for
            // lookahead targeting.
            try { if (rr && typeof rr._url === 'string') noteKnownFrameUrl(rr._url, rr); } catch (e) {}
            // Build 66: count the load toward the hot set.
            // Build 109 E: no hot counting/reserving, no sync.
            if (!bisectPass) {
              try { noteHotLoad(im, folder, filename, hue, rr); } catch (e) {}
              try { maybeEvictSync(im, rr, folder); } catch (e) {}
            }
            return rr;
          };
          im.loadBitmap = function (folder, filename, hue, smooth) {
            // Build 146: missing-asset substitution — a missing
            // name never reaches the engine loader (no request,
            // no error/retry flow, no registry/hot accounting):
            // the shared empty bitmap stands in, exactly as for
            // a blank slot. Falls through to the original loader
            // when no empty-bitmap helper exists (very old engine).
            try {
              if (isMissingPicture146(folder, filename)) {
                var __mp146 = missingPictureDisplayPath146(folder, filename);
                if (!missingPictureLogged146[__mp146]) {
                  missingPictureLogged146[__mp146] = true;
                  try { send('evictlog', 'picture missing: ' + __mp146 + ' substituted'); } catch (e) {}
                }
                try { if (typeof im.loadEmptyBitmap === 'function') return im.loadEmptyBitmap(); } catch (e) {}
              }
            } catch (e) {}
            try { lastLoad[fileKey(folder, filename)] = Date.now(); } catch (e) {}
            // Build 133: per-scene burst accounting (peak
            // images/s + loads per scene) and the
            // Scene_Menu.create loadBitmap count.
            try { noteBurstLoad(); if (menuCreateActive) menuCreateLoads++; } catch (e) {}
            var rl = origLoad.apply(this, arguments);
            // Build 71: register the bitmap (WeakRef).
            try { registerBitmap(rl); } catch (e) {}
            // Build 113 ring: admit sequence frames on load
            // (presentation + lookahead loads; reserve preload
            // does not flood the ring).
            try { if (rl && isActionSeqFolder(folder)) ringAdmit(rl); } catch (e) {}
            // Build 96: refresh the registry last-load touch
            // (the registry eviction frees oldest first).
            try { touchRegistryBitmap(rl); } catch (e) {}
            // Build 145: stamp the load time for the sweep's
            // loaded-recency rule (see loadedMsAgoOf).
            try { if (rl) rl.__iosrpgmLoadedAt = Date.now(); } catch (e) {}
            // Build 106: prove the frame URL exists for
            // lookahead targeting, and protect a just-loaded
            // sequence frame briefly when it was already known
            // to exist (presentation/replay load) — Tier B
            // frees newest-touch never-presented large bitmaps
            // first, so without this the sync eviction below
            // could free the frame presentation is about to
            // show. First-sight loads (preload burst) are not
            // protected: admission control retains the head.
            // Bounded by the protection budget either way.
            try {
              if (rl && filename) {
                var loadUrl = String(folder || '') + encodeURIComponent(String(filename)) + '.png';
                var parsedLoad = parseSequenceUrl(loadUrl);
                // Build 107: record game sequence-load pace
                // before protection/lookahead decisions.
                // Lookahead's own loads are excluded so
                // presentation pace measures game loads only.
                if (!lookaheadLoading && parsedLoad &&
                    String(folder || '').indexOf('Special__actionSeq') !== -1) {
                  noteSeqLoad();
                }
                var wasKnown = !!(knownFrameUrls && knownFrameUrls.has(loadUrl));
                if (typeof rl._url === 'string') noteKnownFrameUrl(rl._url, rl);
                // Build 107: just-loaded protection only at
                // presentation pace / presented prefix. During
                // a known-URL preload burst it otherwise churns
                // the protection budget and lets eviction free
                // the retained head.
                if (!bisectPass && wasKnown && parsedLoad && loadPaceAllows(parsedLoad.prefix, Date.now())) {
                  protectBitmapElement(rl, 1500);
                }
              } else if (rl && typeof rl._url === 'string') {
                noteKnownFrameUrl(rl._url, rl);
              }
            } catch (e) {}
            // Build 66: count the load toward the hot set.
            if (!bisectPass) {
              try { noteHotLoad(im, folder, filename, hue, rl); } catch (e) {}
              try { maybeEvictSync(im, rl, folder); } catch (e) {}
            }
            // Build 106: loadBitmap of a sequence frame is the
            // presentation signal (Drill's updateParentBitmap
            // loads the current frame every frame change) —
            // stream the next frames ahead. Suppressed while
            // lookahead itself is loading (no recursion); a
            // first preload burst triggers nothing because the
            // future frames are not yet known to exist.
            try {
              if (!lookaheadLoading && filename) {
                maybeLookahead(String(folder || '') + encodeURIComponent(String(filename)) + '.png', 'load');
              }
            } catch (e) {}
            return rl;
          };
          // Build 145: tag picture bitmaps at load/reserve
          // time (see tagPictureBitmap). Under F the
          // clear-time owner tag (clearImageAndCanvas) is
          // skipped, so a cleared bust had no owner and the
          // guard could not reload it (owner=unknown).
          // Tagging here — regardless of F — gives
          // reloadEmptyReadyBitmap an owner and a URL for
          // every picture bitmap. The wraps call the
          // engine originals, which route through the
          // wrapped loadBitmap / reserveBitmap above, so
          // registration, touch, load stamp and hot counting
          // all still run exactly once.
          if (!bisectPass && im.loadPicture && typeof im.loadPicture === 'function' && !im.loadPicture.__iosrpgmPictureWrap) {
            var origLoadPicture = im.loadPicture;
            var wrappedLoadPicture = function (filename, hue) {
              var pb = origLoadPicture.apply(this, arguments);
              // Build 146: a substituted load returns the shared
              // empty bitmap — never tag it with a picture name
              // or a load stamp (it is one object for every
              // blank/missing picture; tagging it would corrupt
              // the owner tag and the sweep's recency rules).
              try { if (isSharedEmptyBitmap(pb)) return pb; } catch (e) {}
              try { tagPictureBitmap(pb, filename); } catch (e) {}
              return pb;
            };
            try { wrappedLoadPicture.__iosrpgmPictureWrap = true; } catch (e) {}
            im.loadPicture = wrappedLoadPicture;
          }
          if (!bisectPass && im.reservePicture && typeof im.reservePicture === 'function' && !im.reservePicture.__iosrpgmPictureWrap) {
            var origReservePicture = im.reservePicture;
            var wrappedReservePicture = function (filename, hue, reservationId) {
              var rb = origReservePicture.apply(this, arguments);
              // Build 146: same shared-empty guard as loadPicture.
              try { if (isSharedEmptyBitmap(rb)) return rb; } catch (e) {}
              try { tagPictureBitmap(rb, filename); } catch (e) {}
              return rb;
            };
            try { wrappedReservePicture.__iosrpgmPictureWrap = true; } catch (e) {}
            im.reservePicture = wrappedReservePicture;
          }
          setInterval(sweep, SWEEP_MS);
          // Build 71 — start the Bitmap-constructor wrap
          // poll (registers every `new Bitmap()` in the
          // WeakRef registry). The game never calls it;
          // the harness can force it via
          // __iosrpgmInstallBitmapWrap.
          if (!bitmapWrapInstalled && !bitmapWrapTimer) {
            try { bitmapWrapTimer = setInterval(tryInstallBitmapWrap, 100); } catch (e) {}
          }
          // Build 96 — wrap the engine's _truncateCache so
          // a cache entry it deletes has its image freed
          // (free-on-delete). The sweep retries the install
          // if ImageCache was not defined yet.
          try { tryInstallTruncateHook(); } catch (e) {}
          try { tryInstallClearHook(); } catch (e) {}
          window.__iosrpgmInstallBitmapWrap = tryInstallBitmapWrap;
          // Build 102 — harness hook for the blt touch hook
          // (the game never calls it).
          window.__iosrpgmInstallBltTouchHook = tryInstallBltTouchHook;
          // Harness hook: register one bitmap in the WeakRef
          // registry (the reserve/load hooks and the Bitmap
          // wrapper call the same function). The game never
          // calls it; the harness uses it to prove a bitmap
          // registered twice is counted once.
          window.__iosrpgmRegisterBitmap = registerBitmap;
          // Build 106 — harness hook: protection registry size
          // + total protected px, so the harness can assert the
          // 40M budget bound. The game never calls it.
          window.__iosrpgmProtectionStats = function () {
            try {
              pruneProtection();
              return JSON.stringify({
                count: protectionMap ? protectionMap.size : 0,
                px: protectionTotalPx,
                budget: PROTECTION_BUDGET_PX,
                lookaheadInFlight: lookaheadInFlight,
                knownFrameUrls: knownFrameUrls ? knownFrameUrls.size : 0
              });
            } catch (e) { return null; }
          };
          // Build 66 — warm the persisted hot set once per
          // session, 2 s after install (the title has started
          // loading by then). Exposed as __iosrpgmWarmHotSet
          // for the harness; the game never calls it.
          window.__iosrpgmWarmHotSet = tryWarmup;
          if (!bisectPass) setTimeout(tryWarmup, 2000);
          // Build 122: Drill_TitleTiledGif probe (handoff build121).
          // The title image is resident but static: create ran, then
          // either drill_TTG_update stops being called, the swapped
          // bitmap never repaints, or later frames are empty. Wrap
          // Scene_Title.prototype.drill_TTG_update and log at t=120
          // and t=360 (frame ~2 s / ~6 s at 60 fps). NOTE: the handoff
          // spells console.log, but the bridge wraps only
          // console.error/warn — a console.log would never reach the
          // Swift log — so the probe posts kind 'ttgprobe' via send(),
          // which has its own reserved quota (GameInput.swift).
          // The cache script runs at document start, before the game
          // scripts define Scene_Title, so poll until the method
          // exists; stop after 60 s if the game has no Drill title
          // animation. All guarded: a probe failure never breaks
          // the game's own update. Placed here (init tail) rather
          // than beside the scene-dump poller so the 118/119
          // harness extraction regions stay intact.
          var ttgProbeTimer = null;
          var ttgProbeTries = 0;
          function installTTGProbe() {
            try {
              if (window.__iosrpgmTTGInstalled) return;
              var ST = (typeof Scene_Title !== 'undefined') ? Scene_Title : null;
              if (!ST || !ST.prototype || typeof ST.prototype.drill_TTG_update !== 'function') {
                if (++ttgProbeTries > 120) { try { clearInterval(ttgProbeTimer); } catch (e) {} }
                return;
              }
              try { clearInterval(ttgProbeTimer); } catch (e) {}
              window.__iosrpgmTTGInstalled = true;
              var _ttgOrig = ST.prototype.drill_TTG_update;
              // Build 123: remember the previous canvas pattern so the
              // probe can report whether it changed between t=120/360.
              var _ttgPrevPattern = null;
              var _ttgPrevPatternSeen = false;
              ST.prototype.drill_TTG_update = function () {
                _ttgOrig.call(this);
                try {
                  var s = this._drill_TTG_spriteTank && this._drill_TTG_spriteTank[0];
                  var d = this._drill_TTG_dataTank && this._drill_TTG_dataTank[0];
                  if (!s || !d || !d.src_bitmaps || !d.src_bitmaps.length || !d.interval) return;
                  var t = s._time;
                  // Build 124 (handoff build123): canvas TilingSprite
                  // keeps a cached _canvasPattern built from frame 0
                  // and never rebuilds it on bitmap swap, so the title
                  // stays frozen (build 123 probe: hasPattern=true,
                  // patChanged=false). Invalidate the pattern on every
                  // frame change so the next render rebuilds it from
                  // the current bitmap. Guarded: a missing field must
                  // never throw out of the game's update.
                  try {
                    var _idx = Math.floor(t / d.interval) % d.src_bitmaps.length;
                    if (s._ttgIdx !== _idx) { s._ttgIdx = _idx; s._canvasPattern = null; }
                  } catch (e) {}
                  if (t === 120 || t === 360) {
                    var i = Math.floor(t / d.interval) % d.src_bitmaps.length;
                    var b = d.src_bitmaps[i];
                    // Build 123 extended probe (handoff build122):
                    // is the swapped bitmap actually reaching the
                    // texture the canvas renders from, and is the
                    // cached TilingSprite pattern stale? Each field
                    // guarded so a missing field logs '?' instead of
                    // breaking the probe. Build 124 adds the pattern
                    // invalidation above, so patChanged should now
                    // read true at t=360.
                    var webgl = '?';
                    try { webgl = (typeof Graphics !== 'undefined' && Graphics && typeof Graphics.isWebGL === 'function') ? Graphics.isWebGL() : '?'; } catch (e) {}
                    var texFollows = '?';
                    try { texFollows = (s.texture && s.texture.baseTexture && b.baseTexture) ? (s.texture.baseTexture === b.baseTexture) : '?'; } catch (e) {}
                    var srcFollows = '?';
                    try { srcFollows = (s.texture && s.texture.baseTexture) ? (s.texture.baseTexture.source === (b._canvas || b._image)) : '?'; } catch (e) {}
                    var frameW = '?';
                    try { frameW = (s.texture && s.texture.frame) ? s.texture.frame.width : '?'; } catch (e) {}
                    var pat = null;
                    try { pat = s._canvasPattern; } catch (e) { pat = null; }
                    var patChanged = _ttgPrevPatternSeen ? (pat !== _ttgPrevPattern) : '?';
                    _ttgPrevPattern = pat;
                    _ttgPrevPatternSeen = true;
                    send('ttgprobe', 'TTG t=' + t + ' idx=' + i +
                      ' same=' + (s.bitmap === b) +
                      ' ready=' + b.isReady() +
                      ' url=' + (b._url || b.url) +
                      ' w=' + b.width +
                      ' distinct=' + new Set(d.src_bitmaps).size +
                      ' webgl=' + webgl +
                      ' texFollows=' + texFollows +
                      ' srcFollows=' + srcFollows +
                      ' frameW=' + frameW +
                      ' hasPattern=' + (!!pat) +
                      ' patChanged=' + patChanged);
                  }
                } catch (e) {}
              };
            } catch (e) {}
          }
          try { ttgProbeTimer = setInterval(installTTGProbe, 500); } catch (e) {}
          try { installTTGProbe(); } catch (e) {}
          // Harness hook: run one sweep on demand and return
          // the stats. The game never calls it.
          window.__iosrpgmSweepNow = function () {
            try { sweep(); } catch (e) {}
            try { return window.__iosrpgmCacheStats(); } catch (e) { return null; }
          };
          send('memory', 'cache sweeper installed (cap ' + MAX_ITEMS + ' items / ' + (MAX_PX / 1000000) + 'M px, sweep ' + (SWEEP_MS / 1000) + 's; bisect=' + bisectText() + '; ' + cacheStatsText() + ')');
          if (bisectSeqEvictOff || bisectPass) {
            send('memory', 'bisect warning: D/E active — memory unbounded, keep this run short (~60 s)');
          }
        } catch (e) { clearInterval(bootTimer); }
      }, 100);
    })();
    """#
}
