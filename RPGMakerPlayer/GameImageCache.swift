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
          if (!released.length) return;
          for (var j = 0; j < released.length; j++) {
            try { im.releaseReservation(released[j]); } catch (e) {}
            delete reservations[released[j]];
          }
          // Make the release take effect now: the engine only
          // truncates on `add`, so released bitmaps would sit
          // until the next load. _truncateCache is the engine's
          // own LRU eviction — reserved and not-ready bitmaps
          // are held, everything else over the limit goes.
          try {
            var cache = im._imageCache || im._cache || null;
            if (cache && typeof cache._truncateCache === 'function') cache._truncateCache();
          } catch (e) {}
          send('memory', 'cache sweep: released ' + released.length + ' stale reservation(s), ' + cacheStatsText());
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
          setInterval(sweep, 20000);
          send('memory', 'cache sweeper installed (' + cacheStatsText() + ')');
        } catch (e) { clearInterval(bootTimer); }
      }, 100);
    })();
    """#
}
