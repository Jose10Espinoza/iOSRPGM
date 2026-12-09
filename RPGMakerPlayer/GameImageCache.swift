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
/// insertion order (best-effort; SAO is MV, the proven path
/// is MV's _items).
enum GameImageCache {
    /// Injected at document start, after the save backend.
    /// Everything is guarded: no throw ever escapes, and any
    /// failure leaves the game exactly as it was.
    static let script = #"""
    (function () {
      function send(kind, msg) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: kind, message: String(msg), source: '', line: 0
          });
        } catch (e) {}
      }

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

      // Build 58 — a real CAP, not just a drain. The build 40
      // sweep only releases reservations whose files have not
      // been loaded in 60 s, on a 20 s grid. At ~105 new images
      // per second (Jose's 2026-12-08 18:59 PST session: 6,305
      // unique in 60 s) nothing is stale when the process dies
      // at 60 s, and 3,347 of 3,446 cached items were still
      // reserved. The engine's own 10M-pixel limit never
      // touches reserved bitmaps, so the reserved set grows
      // until iOS kills the process (~3,450 items / ~4.28B
      // nominal px on both kills on record). These caps sit
      // ~6x / ~17x below that kill: 600 items, 250M nominal
      // px, swept every 5 s. Peak between sweeps is ~1,125
      // items / ~600M px — still well under the kill.
      var MAX_ITEMS = 600;
      var MAX_PX = 250000000;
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
      function evictToCap(im) {
        var evicted = 0;
        try {
          var cache = im._imageCache || im._cache || null;
          if (!cache) return 0;
          var nums = cacheNumbers();
          if (!nums) return 0;
          if (nums.items <= MAX_ITEMS && nums.pixels <= MAX_PX) return 0;
          var items = cache._items || null;
          if (items) {
            var list = [];
            for (var k in items) {
              var it = items[k];
              if (!it) continue;
              var bm = it.bitmap || null;
              var ready = true;
              try { ready = bm && typeof bm.isReady === 'function' ? bm.isReady() : true; } catch (e) { ready = false; }
              if (!ready) continue;
              var px = 0;
              try { px = (bm && typeof bm.width === 'number' && typeof bm.height === 'number') ? bm.width * bm.height : 0; } catch (e) { px = 0; }
              list.push({ key: k, touch: (typeof it.touch === 'number' ? it.touch : 0), px: px });
            }
            list.sort(function (a, b) { return a.touch - b.touch; });
            var n = nums.items, p = nums.pixels;
            for (var i = 0; i < list.length && (n > MAX_ITEMS || p > MAX_PX); i++) {
              try { delete items[list[i].key]; } catch (e) { continue; }
              n--; p -= list[i].px; evicted++;
            }
            return evicted;
          }
          if (typeof Map !== 'undefined' && cache instanceof Map) {
            // MZ: insertion order is oldest first. No pixel
            // total is available for a Map (the stats read
            // returns 0), so only the item count is capped.
            var keys = [];
            cache.forEach(function (v, kk) { keys.push(kk); });
            var over = keys.length - MAX_ITEMS;
            for (var j = 0; j < keys.length && over > 0; j++) {
              var v = null;
              try { v = cache.get(keys[j]); } catch (e) { v = null; }
              var rdy = true;
              try { rdy = v && typeof v.isReady === 'function' ? v.isReady() : true; } catch (e) { rdy = false; }
              if (!rdy) continue;
              try { cache.delete(keys[j]); evicted++; over--; } catch (e) {}
            }
            return evicted;
          }
        } catch (e) {}
        return evicted;
      }

      function sweep() {
        try {
          var im = (typeof window.ImageManager !== 'undefined') ? window.ImageManager : null;
          if (!im || typeof im.releaseReservation !== 'function') return;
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
            if (!fresh) released.push(id);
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
          if (released.length) {
            try {
              var cache = im._imageCache || im._cache || null;
              if (cache && typeof cache._truncateCache === 'function') cache._truncateCache();
            } catch (e) {}
          }
          var evicted = evictToCap(im);
          if (evicted > 0) {
            send('memory', 'cache sweep: cap enforced — evicted ' + evicted + ' entries (oldest first), released ' + released.length + ' stale reservation(s), ' + cacheStatsText());
          } else if (released.length) {
            send('memory', 'cache sweep: released ' + released.length + ' stale reservation(s), ' + cacheStatsText());
          }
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
          var origReserve = im.reserveBitmap;
          var origLoad = im.loadBitmap;
          im.reserveBitmap = function (folder, filename, hue, smooth, reservationId) {
            try {
              if (reservationId) {
                var id = String(reservationId);
                var rec = reservations[id];
                if (!rec) { rec = { files: [], firstSeen: Date.now() }; reservations[id] = rec; }
                var fk = fileKey(folder, filename);
                if (rec.files.indexOf(fk) === -1) rec.files.push(fk);
              }
            } catch (e) {}
            return origReserve.apply(this, arguments);
          };
          im.loadBitmap = function (folder, filename, hue, smooth) {
            try { lastLoad[fileKey(folder, filename)] = Date.now(); } catch (e) {}
            return origLoad.apply(this, arguments);
          };
          setInterval(sweep, SWEEP_MS);
          // Harness hook: run one sweep on demand and return
          // the stats. The game never calls it.
          window.__iosrpgmSweepNow = function () {
            try { sweep(); } catch (e) {}
            try { return window.__iosrpgmCacheStats(); } catch (e) { return null; }
          };
          send('memory', 'cache sweeper installed (cap ' + MAX_ITEMS + ' items / ' + (MAX_PX / 1000000) + 'M px, sweep ' + (SWEEP_MS / 1000) + 's; ' + cacheStatsText() + ')');
        } catch (e) { clearInterval(bootTimer); }
      }, 100);
    })();
    """#
}
