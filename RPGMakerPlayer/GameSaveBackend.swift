import Foundation

/// File-backed save backend (build 40).
///
/// The problem (log workspace/user/files/iOSRPGM-debug-6baa4a61.log,
/// session 2026-12-08T08:11:42–08:15:49Z): a 43-save profile is
/// ~13 MB on disk, but localStorage holds ~5 MB per origin. The
/// build 39 chunked write still failed at chunk 6/10 with
/// QuotaExceededError — only 25/43 keys landed, the remapped
/// above-20 saves never made it in, and Continue stayed
/// unproven. Chunking around the quota cannot fix a quota: the
/// big values have to live somewhere else.
///
/// The backend: the profile's file-slot values ("RPG FileN")
/// live in an in-memory JS map on the game page, served from the
/// profile files by the localhost server
/// (GET /__iosrpgm_saves), and the engine's StorageManager
/// web-storage methods are shimmed to use that map instead of
/// localStorage. There is no quota on the map. Everything else
/// keeps living in localStorage exactly as today:
///   - config keys ('RPGMV Config' / 'RPG Config' / ...) —
///     ConfigManager reads/writes localStorage directly.
///   - globals ("RPG Global", "RPG GlobalData") and Drill's
///     global keys (drill_*, "RPG FileRPG drill_*") — small
///     (bytes to a few KB), and Drill's global-save code reads
///     localStorage DIRECTLY (Drill_CoreOfGlobalSave.js
///     drill_COGS_saveToWebStorage / loadFromWebStorage call
///     localStorage.setItem/getItem, bypassing StorageManager),
///     so moving them to the map would break Drill's reads.
///   - "RPG File5bak" and other non-slot keys — small, and
///     their reader is unknown, so they stay where they were.
///
/// Only "^RPG File\\d+$" (the big slot values, ~300 KB each)
/// goes to the map. The shim is the engine's own methods,
/// wrapped: saveToWebStorage / loadFromWebStorage /
/// removeFromWebStorage / exists, with keys computed by the
/// game's own webStorageKey (so whatever override produces
/// "RPG FileN" is honoured — the shim never guesses the key
/// shape). A save posts the key+value to native (rpgConsole
/// kind 'save') and native writes the profile file immediately,
/// so a crash cannot lose it; the exit export merges the map
/// back into the profile files as a safety net.
///
/// Safety:
/// - The map is fetched with a SYNCHRONOUS XHR at document
///   start, before any game code runs, so the game can never
///   read saves before the map exists. The fetch is same-origin
///   (relative URL), localhost, ~13 MB — a few hundred ms
///   against a ~12 s game load. If the fetch fails (no server,
///   file-URL fallback), the shim still installs with an empty
///   map and every read AND write falls back to localStorage —
///   the old behaviour, never a broken game.
/// - The shim only clears the map's own keys from localStorage,
///   and only after a successful fetch, so a stale copy can
///   never shadow the map — and a slot the map never had
///   (an older session's localStorage-only save) is never
///   cleared, because the shim's load falls back to
///   localStorage for it.
/// - The shim never writes game state, never touches the
///   choice fallback, plugin scanner, video observer, or
///   memory diagnostics. It never restores plugin statuses.
enum GameSaveBackend {
    /// The save-map JSON for the server endpoint: the active
    /// profile's file-slot values (normalized to the Base64
    /// form the engine reads), as {"RPG File1": "<value>", ...}.
    /// Returns nil when there are no file-slot values (the
    /// endpoint then answers 503 and the page falls back to
    /// localStorage). Read fresh from disk on every call so a
    /// save persisted mid-session is served on the next load.
    static func saveMapJSON(game: GameInfo, profile: String) -> (json: String, count: Int)? {
        var values: [String: String] = [:]
        for file in SaveStore.saveFiles(for: game, profile: profile) where SaveStore.isMapKey(file.key) {
            guard let raw = try? String(contentsOf: file.url, encoding: .utf8) else { continue }
            values[file.key] = SaveStore.normalizedSaveValue(raw).value
        }
        guard !values.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: values),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return (json, values.count)
    }

    /// Injected at document start, after the rotation script.
    /// Fetches the backend map, clears its keys from
    /// localStorage, and shims StorageManager. Everything is
    /// guarded: no throw ever escapes, and any failure leaves
    /// the game on plain localStorage.
    ///
    /// Written as a Swift raw string (#"""..."""#) so the JS
    /// regexes (\\d) and escapes need no doubling — a doubled
    /// backslash in a normal Swift string was the build 37
    /// near-miss (a single-backslash regex would have failed
    /// the build).
    static let script = #"""
    (function () {
      function send(kind, msg) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: kind, message: String(msg), source: '', line: 0
          });
        } catch (e) {}
      }
      function isMapKey(k) { return /^RPG File\d+$/.test(k); }

      // The backend map: file-slot values ("RPG FileN") only.
      window.__iosrpgmSaveMap = {};
      window.__iosrpgmSaveMapReady = false;

      // Fetch the map BEFORE any game code runs: a synchronous
      // XHR at document start. The game page is served from the
      // localhost server, so a relative URL is same-origin. The
      // preload page has no saves to load — skip it (its
      // localStorage is the sync's, not the game's).
      try {
        var path = (window.location && window.location.pathname) ? window.location.pathname : '';
        if (path.indexOf('__iosrpgm_preload') === -1) {
          var xhr = new XMLHttpRequest();
          xhr.open('GET', '/__iosrpgm_saves', false);
          xhr.send(null);
          if (xhr.status === 200 && xhr.responseText) {
            var data = JSON.parse(xhr.responseText);
            var n = 0;
            for (var k in data) {
              if (isMapKey(k)) { window.__iosrpgmSaveMap[k] = data[k]; n++; }
            }
            window.__iosrpgmSaveMapReady = true;
            // The map is the source of truth now: drop exactly
            // the keys the map HOLDS from localStorage, so a
            // stale copy can never shadow it. A slot the map
            // never had (an older session's save, localStorage-
            // only) is NOT removed — the shim's load falls back
            // to localStorage for it, and clearing it would
            // wipe the only copy. Config keys, globals and
            // Drill keys stay — they are not map keys.
            try {
              var keys = Object.keys(window.localStorage);
              for (var i = 0; i < keys.length; i++) {
                if (Object.prototype.hasOwnProperty.call(window.__iosrpgmSaveMap, keys[i])) {
                  window.localStorage.removeItem(keys[i]);
                }
              }
            } catch (e2) {}
            send('saves', 'backend map loaded ' + n + ' file slot(s)');
          } else {
            send('saves', 'backend map unavailable (HTTP ' + xhr.status + ') — saves fall back to localStorage');
          }
        }
      } catch (e) {
        send('saves', 'backend map fetch failed (' + e + ') — saves fall back to localStorage');
      }

      // Export helper for the native exit export: the map's
      // entries as JSON. Missing (preload page) means '{}'.
      window.__iosrpgmSaveMapExport = function () {
        try { return JSON.stringify(window.__iosrpgmSaveMap || {}); } catch (e) { return '{}'; }
      };

      // Shim StorageManager once it exists. The game's
      // webStorageKey computes the key (whatever override
      // produces "RPG FileN" is honoured); only map keys are
      // redirected — config keys and everything else call the
      // original methods untouched.
      var shimInstalled = false;
      var shimTries = 0;
      var shimTimer = setInterval(function () {
        shimTries++;
        try {
          if (typeof window.StorageManager === 'undefined' || !StorageManager.saveToWebStorage ||
              !StorageManager.loadFromWebStorage) {
            if (shimTries >= 200) clearInterval(shimTimer);
            return;
          }
          clearInterval(shimTimer);
          if (shimInstalled) return;
          shimInstalled = true;
          installShim(0);
        } catch (e) { clearInterval(shimTimer); }
      }, 100);

      function installShim(attempt) {
        try {
          var SM = window.StorageManager;
          var origSave = SM.saveToWebStorage;
          var origLoad = SM.loadFromWebStorage;
          var origRemove = SM.removeFromWebStorage;
          var origExists = SM.exists;
          if (!origSave || !origLoad) {
            send('saves', 'backend shim skipped (StorageManager methods missing)');
            return;
          }
          var wrappedSave, wrappedLoad;
          function keyFor(id) {
            try { return SM.webStorageKey ? SM.webStorageKey(id) : null; } catch (e) { return null; }
          }
          function persist(op, key, value) {
            try {
              window.webkit.messageHandlers.rpgConsole.postMessage({
                kind: 'save',
                message: JSON.stringify({ op: op, key: key, value: value || '' }),
                source: '', line: 0
              });
            } catch (e) {}
          }
          wrappedSave = SM.saveToWebStorage = function (savefileId, json) {
            try {
              var key = keyFor(savefileId);
              // Only when the map loaded: if the fetch failed,
              // the map is empty and a save must go to the
              // original (localStorage) so the session stays
              // consistent — a map save with an unready map
              // would be invisible to load (which falls back
              // to localStorage) until the next reload.
              if (key && isMapKey(key) && window.__iosrpgmSaveMapReady) {
                var value = '';
                try {
                  value = (typeof window.LZString !== 'undefined')
                    ? LZString.compressToBase64(json) : json;
                } catch (e) { value = json; }
                window.__iosrpgmSaveMap[key] = value;
                persist('set', key, value);
                return;
              }
            } catch (e) {}
            return origSave.apply(this, arguments);
          };
          wrappedLoad = SM.loadFromWebStorage = function (savefileId) {
            try {
              var key = keyFor(savefileId);
              if (key && isMapKey(key) && window.__iosrpgmSaveMapReady) {
                var v = window.__iosrpgmSaveMap[key];
                if (v === undefined || v === null) {
                  // A slot the map never had (an older session's
                  // save): fall back to localStorage.
                  return origLoad.apply(this, arguments);
                }
                try {
                  return (typeof window.LZString !== 'undefined')
                    ? LZString.decompressFromBase64(v) : null;
                } catch (e) { return null; }
              }
            } catch (e) {}
            return origLoad.apply(this, arguments);
          };
          SM.removeFromWebStorage = function (savefileId) {
            try {
              var key = keyFor(savefileId);
              if (key && isMapKey(key) && window.__iosrpgmSaveMapReady) {
                delete window.__iosrpgmSaveMap[key];
                persist('remove', key, '');
              }
            } catch (e) {}
            if (typeof origRemove === 'function') return origRemove.apply(this, arguments);
          };
          SM.exists = function (savefileId) {
            try {
              var key = keyFor(savefileId);
              if (key && isMapKey(key) && window.__iosrpgmSaveMapReady) {
                return (key in window.__iosrpgmSaveMap);
              }
            } catch (e) {}
            if (typeof origExists === 'function') return origExists.apply(this, arguments);
            return false;
          };
          send('saves', 'backend shim installed (StorageManager save/load/exists/remove)');
          // Re-wrap guard: a plugin loaded after us could replace
          // the methods. Check once after 3 s; if they were
          // replaced, wrap the current ones (once only).
          if (attempt < 1) {
            setTimeout(function () {
              try {
                if (SM.saveToWebStorage !== wrappedSave || SM.loadFromWebStorage !== wrappedLoad) {
                  send('saves', 'backend shim replaced by a plugin — re-wrapping');
                  installShim(attempt + 1);
                }
              } catch (e) {}
            }, 3000);
          }
        } catch (e) {
          send('saves', 'backend shim failed (' + e + ') — saves fall back to localStorage');
        }
      }
    })();
    """#
}
