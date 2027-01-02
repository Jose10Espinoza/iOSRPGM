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
///   map; reads fall back to localStorage, and slot writes go
///   to localStorage AND are still posted to native for file
///   persistence (build 154) — the old behaviour for reads,
///   never a broken game.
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
    /// Build 154: returns a map even when the profile has no
    /// file-slot values (an empty map plus the title) — the
    /// endpoint then answers 200 and the page gets map mode on
    /// the very first launch. Returning nil for an empty profile
    /// used to 503 the endpoint, which left every fresh game on
    /// localStorage-only saves: the shim only persists slot
    /// saves when the map is ready, so they never reached a
    /// profile file, and the next launch's sync wiped them from
    /// localStorage. Nil now only means "no game open" (the
    /// provider itself is nil). Read fresh from disk on every
    /// call so a save persisted mid-session is served on the
    /// next load.
    ///
    /// Build 45: the two global keys ("RPG Global", "RPG
    /// GlobalData") ride along, and so does the game title
    /// under "__iosrpgmTitle". The engine's Continue check
    /// (DataManager.isAnySavefileExists) reads _globalInfo,
    /// loaded once at boot from localStorage's global key —
    /// NOT the slot map — so a profile whose slots are all in
    /// the map still greys Continue when its global info never
    /// reaches localStorage. That is exactly Jose's imported
    /// saves: their headers live in the "Import Saves"
    /// profile's global file while the game launches with a
    /// profile whose global file never got them (the 20:25 log:
    /// continue=true, engine=false, all 36 slots mapOnly).
    /// Serving the globals here lets the shim mirror them into
    /// localStorage at document start, before the engine reads
    /// them — and when a profile has slots but its global file
    /// is missing or unreadable, the SERVER synthesises minimal
    /// headers from the slot list (using the title) and serves
    /// the valid Base64 value (build 47: the build 45 JS
    /// synthesis did this at document start, where LZString
    /// is not loaded yet, and wrote plain JSON the engine
    /// reads as null). Continue works and the exit export heals
    /// the profile file. The title is a
    /// non-slot key: the exit export and the title diagnostic
    /// both ignore it (they filter by isMapKey / the slot
    /// regex). `count` is the file-slot count (the log line
    /// "backend map loaded N file slot(s)").
    static func saveMapJSON(game: GameInfo, profile: String) -> (json: String, count: Int)? {
        let files = SaveStore.saveFiles(for: game, profile: profile)
        // Build 45 — cache the built JSON. The map is fetched on
        // every page load, and building it re-reads every slot
        // file and re-runs the LZString decompress-verify per
        // file (a ~5 MB profile costs the better part of a
        // second in the harness). The JSON is a pure function
        // of the profile files + the game title, so it is
        // cached under a fingerprint of (key, size, mtime) per
        // file: any persist/remove/import/export changes a
        // file's size or mtime (writes are atomic, so mtime
        // moves) or the file list, and the fingerprint changes
        // with it. The sidecar is not in the fingerprint — it
        // only affects Manage Saves display names, never the
        // map. Capped at 8 entries so the cache cannot grow
        // without bound (one entry is ~5 MB of JSON).
        let fingerprint = files.map {
            "\($0.key)|\($0.size)|\($0.modified.timeIntervalSince1970)"
        }.joined(separator: ";") + "|title=\(game.title)"
        let cacheKey = "\(game.folderName)|\(profile)"
        if let cached = mapCache[cacheKey], cached.fingerprint == fingerprint {
            return (cached.json, cached.count)
        }
        var values: [String: String] = [:]
        var slots = 0
        for file in files {
            guard SaveStore.isMapKey(file.key)
                || file.key == "RPG Global" || file.key == "RPG GlobalData" else { continue }
            guard let raw = try? String(contentsOf: file.url, encoding: .utf8) else { continue }
            // Build 155: the map serves each engine the form it
            // reads. MV reads LZString; MZ reads pako. A pako
            // value is already right; an LZString-form value (a
            // server-synthesised global, a plain-JSON import
            // normalised to LZString, or an MV-format value in
            // an MZ profile) is deflated to pako here, in Swift
            // — the MZ game page has no LZString (MZ ships no
            // lz-string.js), so the JS shim cannot convert it
            // there. On any failure the LZString value is kept
            // (the JS backstop handles it when window.LZString
            // exists, else it falls back — no worse than today).
            let (norm, form) = SaveStore.normalizedSaveValue(raw)
            var v = norm
            let isLZForm = form == "lzstring" || form == "plain JSON → LZString" || form == "UTF16 → LZString"
            if game.engine == .mz, isLZForm,
               let json = LZString.decompressFromBase64(norm),
               let pako = SaveStore.pakoDeflatedString(json) {
                v = pako
            }
            values[file.key] = v
            if SaveStore.isMapKey(file.key) { slots += 1 }
        }
        // Build 47 — server-side global synthesis, and never
        // serve an unreadable global. The engine's global key
        // must decompress to a JSON array (the _globalInfo
        // headers, index = slot number); when it is missing or
        // unreadable and the profile has slots, synthesise
        // headers for the in-range map slots HERE, in Swift,
        // and serve the valid Base64 value. The build 45 JS
        // synthesis did this at document start — but
        // window.LZString is not loaded yet at document start
        // (lz-string.js loads with the game scripts), so its
        // guard fell back to PLAIN JSON and overwrote the valid
        // mirrored global with a value the engine's
        // decompressFromBase64 reads as null: _globalInfo stayed
        // empty, engine=false, and the exit export then
        // persisted the plain JSON into the profile file, so
        // the failure repeated every launch (the 21:14 device
        // log: bad=[RPG Global (decompress-null)]). Doing it
        // here removes the JS LZString dependency entirely:
        // the mirror only ever copies a valid Base64 value. A
        // valid global is never overwritten — only a missing or
        // unreadable one is synthesised, and the exit export
        // heals the profile file from the mirrored value. An
        // unreadable non-engine global (Drill's on MV) is
        // dropped from the map, never mirrored as garbage.
        let engineKey = SaveStore.engineGlobalKey(game: game)
        for gk in ["RPG Global", "RPG GlobalData"] {
            if let v = values[gk], !Self.validGlobalJSONValue(v) {
                values.removeValue(forKey: gk)
            }
        }
        if slots > 0 && !Self.validGlobalInfoValue(values[engineKey]) {
            var headers: [Any] = [NSNull()]
            for _ in 1...20 { headers.append(NSNull()) }
            var made = 0
            for key in values.keys where SaveStore.isMapKey(key) {
                guard let n = SaveStore.slotNumber(of: key), (1...20).contains(n) else { continue }
                headers[n] = [
                    // Build 49: a synthesised header must pass
                    // the stock MV isThisGameFile check, which
                    // outside local mode requires
                    // header.globalId === 'RPGMV' &&
                    // header.title === $dataSystem.gameTitle.
                    // Build 47's headers carried no globalId, so
                    // even a synthesised header could never make
                    // Continue bright. The title is the library
                    // title — read from the same data/System.json
                    // gameTitle the engine loads as $dataSystem.
                    "globalId": "RPGMV",
                    "title": game.title,
                    "characters": [String](),
                    "faces": [String](),
                    "playtime": "0:00",
                    "timestamp": Int(Date().timeIntervalSince1970 * 1000),
                ] as [String: Any]
                made += 1
            }
            if made > 0,
               let data = try? JSONSerialization.data(withJSONObject: headers),
               let json = String(data: data, encoding: .utf8) {
                // Build 155: the synthesised global is served in
                // the form the engine reads — pako for MZ (which
                // has no LZString), LZString for MV. Fall back to
                // LZString when deflate fails.
                if game.engine == .mz, let pako = SaveStore.pakoDeflatedString(json) {
                    values[engineKey] = pako
                } else {
                    values[engineKey] = LZString.compressToBase64(json)
                }
                DebugLog.log("saves: backend map synthesised global info for \(made) slot(s) (profile global missing/unreadable)")
            }
        }
        // Build 154: an empty profile is still a map (see the
        // doc comment above) — do not return nil here. The
        // endpoint answers 200 with just the title, the shim
        // gets map mode on the first launch, and the first slot
        // save goes straight to a profile file.
        values["__iosrpgmTitle"] = game.title
        guard let data = try? JSONSerialization.data(withJSONObject: values),
              let json = String(data: data, encoding: .utf8) else { return nil }
        if mapCache.count >= 8 { mapCache.removeAll() }
        mapCache[cacheKey] = (fingerprint: fingerprint, json: json, count: slots)
        return (json, slots)
    }

    /// True when a stored global value is one the engine can
    /// read: it decompresses from Base64-LZString to a JSON
    /// array (the _globalInfo headers, index = slot number).
    /// A plain-JSON string, an unknown encoding, or a JSON
    /// object all fail — the engine's loadGlobalInfo would
    /// read them as null (decompress) or crash on .some.
    /// Build 155: an MZ global is pako-deflated, not LZString,
    /// so it is accepted when it inflates to a JSON array.
    private static func validGlobalInfoValue(_ value: String?) -> Bool {
        guard let value, !value.isEmpty else { return false }
        if let json = LZString.decompressFromBase64(value),
           let data = json.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data),
           parsed is [Any] {
            return true
        }
        if let json = SaveStore.pakoInflatedJSON(value),
           let data = json.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data),
           parsed is [Any] {
            return true
        }
        return false
    }

    /// True when a stored global value decompresses to any
    /// valid JSON (used for the non-engine global key, whose
    /// shape is the plugin's own — an object for Drill's
    /// GlobalData — not the engine's header array).
    /// Build 155: also accepts a pako-deflated (MZ) value.
    private static func validGlobalJSONValue(_ value: String) -> Bool {
        if let json = LZString.decompressFromBase64(value),
           let data = json.data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: data)) != nil {
            return true
        }
        if let json = SaveStore.pakoInflatedJSON(value),
           let data = json.data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: data)) != nil {
            return true
        }
        return false
    }

    /// Build 45: the save-map JSON cache (see saveMapJSON).
    /// Process-lifetime; the fingerprint, not the entry's age,
    /// decides whether it is still valid.
    private static var mapCache: [String: (fingerprint: String, json: String, count: Int)] = [:]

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

      // The backend map: file-slot values ("RPG FileN") plus the
      // two global keys (build 155 — the MZ bridge reads saves
      // from the map, never localStorage, so the globals must
      // ride here too; the MV shim only redirects map keys, so
      // this changes nothing for MV, and the exit export
      // filters to map keys, so the globals are never
      // double-written). Added after the localStorage clear
      // below, so the clear never removes the mirrored globals.
      window.__iosrpgmSaveMap = {};
      window.__iosrpgmSaveMapReady = false;
      // The global keys the map RESPONSE carried (build 45).
      // The map object itself holds file slots only (the
      // load/save shim only handles those); the globals are
      // mirrored to localStorage below. This list lets the
      // title check report which leg carried the headers.
      window.__iosrpgmSaveMapGlobals = [];

      // Fetch the map BEFORE any game code runs: a synchronous
      // XHR at document start. The game page is served from the
      // localhost server, so a relative URL is same-origin. The
      // preload page has no saves to load — skip it (its
      // localStorage is the sync's, not the game's).
      try {
        var path = (window.location && window.location.pathname) ? window.location.pathname : '';
        if (path.indexOf('__iosrpgm_preload') === -1) {
          var fetchStart = Date.now();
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
            var fetchMs = Date.now() - fetchStart;
            send('saves', 'backend map loaded ' + n + ' file slot(s) in ' + fetchMs + ' ms');
            // Globals (build 45): the profile's global info
            // rides in the same response. Mirror it into
            // localStorage so the engine's loadGlobalInfo
            // (which reads localStorage's global key, not the
            // map) and Drill's direct localStorage reads see
            // the profile's current headers. localStorage is
            // per-origin and can be empty after a port change
            // or a fresh install; the map is served from the
            // profile files and is always current.
            var globalKeys = ['RPG Global', 'RPG GlobalData'];
            var mirrored = [];
            for (var gi = 0; gi < globalKeys.length; gi++) {
              var gk = globalKeys[gi];
              if (data[gk] !== undefined && data[gk] !== null && data[gk] !== '') {
                try { window.localStorage.setItem(gk, data[gk]); mirrored.push(gk); } catch (e3) {}
              }
            }
            if (mirrored.length > 0) send('saves', 'backend globals mirrored to localStorage: ' + mirrored.join(', '));
            // Build 155: the globals ALSO ride in the map object
            // (see the comment where it is created), so the MZ
            // bridge can serve them. Added after the clear above.
            for (var gi2 = 0; gi2 < globalKeys.length; gi2++) {
              var gk2 = globalKeys[gi2];
              if (data[gk2] !== undefined && data[gk2] !== null && data[gk2] !== '') {
                window.__iosrpgmSaveMap[gk2] = data[gk2];
              }
            }
            window.__iosrpgmSaveMapGlobals = mirrored;
            // Build 47: NO header synthesis here. The global
            // info is synthesised server-side, in saveMapJSON
            // (Swift LZString), and arrives in this response
            // as a valid Base64 value the mirror above copies
            // verbatim. The build 45 synthesis ran here, at
            // document start — but window.LZString is not
            // loaded yet at document start, so its guard fell
            // back to PLAIN JSON and overwrote the valid
            // mirrored global with a value the engine reads as
            // null (the 21:14 device log: bad=[RPG Global
            // (decompress-null)]). Nothing at document start
            // may call LZString.
          } else {
            send('saves', 'backend map unavailable (HTTP ' + xhr.status + ') — saves fall back to localStorage');
          }
        }
      } catch (e) {
        send('saves', 'backend map fetch failed (' + e + ') — saves fall back to localStorage');
      }

      // The engine warns 'Save data too big!' when a save's
      // uncompressed JSON is >= 200,000 chars — a localStorage
      // quota heuristic (build 45: the warning's provenance is
      // MV's saveGameWithoutRescue; the save still proceeds).
      // File slots are file-backed here, so the warning is a
      // false alarm for them; silence exactly that string while
      // the backend map is ready (globals are small and never
      // trigger it). When the map is NOT ready the save goes to
      // localStorage, where the quota is real, so the warning
      // is left alone. Logged once per session so the log
      // still shows it was suppressed.
      var tooBigLogged = false;
      // Build 154: a slot save persisted to the profile file
      // while the map was NOT ready is logged once per session
      // (see wrappedSave) — the native "persisted key" line
      // already logs every save, this one names the fallback.
      var mapDownPersistLogged = false;
      try {
        if (typeof console !== 'undefined' && console.warn) {
          var origWarn = console.warn;
          console.warn = function () {
            try {
              var msg = arguments.length ? String(arguments[0]) : '';
              if (msg === 'Save data too big!' && window.__iosrpgmSaveMapReady) {
                if (!tooBigLogged) {
                  tooBigLogged = true;
                  send('saves', 'save-data-too-big warning suppressed (backend stores the save)');
                }
                return;
              }
            } catch (e10) {}
            return origWarn.apply(console, arguments);
          };
        }
      } catch (e11) {}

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

      // Build 49 — MV isThisGameFile override (Issue 1).
      // Stock MV, outside local (NW.js) mode, only counts a
      // save as this game's file when header.globalId ===
      // 'RPGMV' && header.title === $dataSystem.gameTitle.
      // Imported saves — and build 47's synthesised headers,
      // which carried no globalId — fail that check even though
      // the slots are real and loadable, so Continue stays
      // greyed, the Save list stays dimmed and Load stays
      // disabled, while local mode skips the check
      // entirely. Override it with the local-mode rule (a
      // header exists => this game's file), which is exactly
      // what the engine does under NW.js. MV-only by
      // construction: MZ has no isThisGameFile, so the feature
      // check finds nothing to override there. Never forces
      // isLocalMode() true — that would switch StorageManager
      // to file/NW.js paths. A separate poll from the shim
      // above, so it installs even when the shim is skipped
      // (MZ, where saveToWebStorage does not exist).
      var gameFileOverrideInstalled = false;
      var gameFileOverrideTries = 0;
      var gameFileOverrideTimer = setInterval(function () {
        gameFileOverrideTries++;
        try {
          if (typeof window.DataManager === 'undefined' || typeof DataManager.isThisGameFile !== 'function') {
            if (gameFileOverrideTries >= 300) clearInterval(gameFileOverrideTimer);
            return;
          }
          clearInterval(gameFileOverrideTimer);
          if (gameFileOverrideInstalled || DataManager.__iosrpgmGameFileFixed) return;
          gameFileOverrideInstalled = true;
          DataManager.__iosrpgmGameFileFixed = true;
          var origIsThisGameFile = DataManager.isThisGameFile;
          DataManager.isThisGameFile = function (savefileId) {
            try {
              var gi = DataManager.loadGlobalInfo();
              if (gi && gi[savefileId]) return true;
              // The cached global may predate the save shim.
              // loadGlobalInfo prunes headers whose slot
              // StorageManager.exists() cannot see, and before
              // the shim installs that is localStorage-only — a
              // map slot looks absent and its header is deleted
              // from the cache. If the slot exists NOW
              // (shim-aware) but has no header, reload the
              // global once so the prune runs against the shim.
              // At most one reload per page load.
              try {
                if (!DataManager.__iosrpgmGameFileReloaded &&
                    typeof StorageManager !== 'undefined' && StorageManager.exists &&
                    StorageManager.exists(savefileId) && DataManager._globalInfo) {
                  DataManager.__iosrpgmGameFileReloaded = true;
                  DataManager._globalInfo = null;
                  gi = DataManager.loadGlobalInfo();
                  return !!(gi && gi[savefileId]);
                }
              } catch (e3) {}
              return false;
            } catch (e) {
              try { return origIsThisGameFile.apply(this, arguments); } catch (e2) { return false; }
            }
          };
          send('saves', 'isThisGameFile override installed (MV local-mode rule: a header exists => this game file)');
        } catch (e) { clearInterval(gameFileOverrideTimer); }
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
            var key = null;
            try { key = keyFor(savefileId); } catch (e) {}
            if (key && isMapKey(key) && window.__iosrpgmSaveMapReady) {
              try {
                var value = '';
                try {
                  value = (typeof window.LZString !== 'undefined')
                    ? LZString.compressToBase64(json) : json;
                } catch (e2) { value = json; }
                window.__iosrpgmSaveMap[key] = value;
                persist('set', key, value);
              } catch (e3) {}
              return;
            }
            var result = origSave.apply(this, arguments);
            // Build 154: a slot save when the map is NOT ready
            // (a failed fetch / file-URL load — the endpoint
            // itself no longer 503s for an empty profile) still
            // persists to the profile file. The old code only
            // wrote localStorage here, so the save never reached
            // a file and the next launch's sync wiped it from
            // localStorage when the profile had any files. The
            // load still reads localStorage in-session (the
            // fallback below), so the session stays consistent,
            // and the file is the durable copy for the next
            // launch. Read back from localStorage so the posted
            // value is exactly what the engine stored — the
            // same pattern as the global path below. Also put
            // it in the in-memory map so the exit export sees it.
            if (key && isMapKey(key)) {
              try {
                var sv = window.localStorage.getItem(key);
                if (sv !== null) {
                  window.__iosrpgmSaveMap[key] = sv;
                  persist('set', key, sv);
                  if (!mapDownPersistLogged) {
                    mapDownPersistLogged = true;
                    send('saves', 'slot save persisted to profile file without backend map (map not ready)');
                  }
                }
              } catch (e5) {}
            }
            // Build 45: a global save (saveGlobalInfo -> save(0))
            // also persists to the profile file, so the next
            // launch's map fetch serves the current headers.
            // Read back from localStorage so the posted value is
            // exactly what the engine stored.
            if (key && (key === 'RPG Global' || key === 'RPG GlobalData')) {
              try {
                var gv = window.localStorage.getItem(key);
                if (gv !== null) persist('set', key, gv);
              } catch (e4) {}
            }
            return result;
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
              if (key && isMapKey(key)) {
                delete window.__iosrpgmSaveMap[key];
                // Build 154: post the remove even when the map
                // is not ready (see wrappedSave) — a slot the
                // game deleted must leave the profile file too,
                // or the next launch would resurrect it.
                persist('remove', key, '');
              }
            } catch (e) {}
            // Build 45: a global removal also removes the
            // profile file, mirroring the save path above.
            try {
              var rkey = keyFor(savefileId);
              if (rkey && (rkey === 'RPG Global' || rkey === 'RPG GlobalData')) persist('remove', rkey, '');
            } catch (e5) {}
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

      // Build 155 — MZ save bridge. MZ (unlike MV) stores saves
      // in localForage (IndexedDB) as pako-deflated strings, via
      // StorageManager.saveToForage / loadFromForage /
      // removeForage / forageExists — the MV web-storage methods
      // do not exist there, so the MV shim above never installs
      // on MZ and the backend map is never read. Wrap the forage
      // methods so map values reach the engine, mirroring the MV
      // shim's discipline: the map is the source of truth, the
      // engine's own store is the fallback for keys the map never
      // had, and a save always lands in the profile file
      // (persist) as well as localForage when the map is down.
      // Never touches localForage directly, and never wraps
      // updateForageKeys (it runs at Scene_Boot.create before
      // the database loads, so $dataSystem is unavailable, and
      // _forageKeys is only ever read by forageExists — which is
      // wrapped here).
      function mzPersist(op, key, value) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: 'save',
            message: JSON.stringify({ op: op, key: key, value: value || '' }),
            source: '', line: 0
          });
        } catch (e) {}
      }
      // MZ saveName ("fileN" / "global") -> the app's map key.
      function mzAppKey(saveName) {
        if (typeof saveName !== 'string') return null;
        var m = /^file(\d+)$/.exec(saveName);
        if (m) return 'RPG File' + m[1];
        if (saveName === 'global') return 'RPG GlobalData';
        return null;
      }
      // Convert a map value to the pako zip string the MZ
      // engine's zipToJson inflates. (a) Already pako: first
      // byte 0x78 and it trial-inflates — return as-is. (a2)
      // Build 156: base64-encoded pako — decode, trial-inflate,
      // return the decoded pako string. (b) LZString base64 (a
      // server-synthesised global from before build 155, or an
      // MV-format value): decompress to JSON, re-deflate — only
      // when window.LZString exists (MZ pages normally lack it;
      // the server converts for MZ, so this is a backstop). (c)
      // Plain JSON: deflate it. Anything else: null, and the
      // caller falls back to the engine's own store. Never
      // throws. Sets mzLastZipVia so the load wrapper can log
      // which branch answered.
      var mzLastZipVia = 'null';
      function mzZipForMapValue(v) {
        if (v === null || v === undefined || v === '') { mzLastZipVia = 'null'; return null; }
        try {
          if (typeof v === 'string' && v.charCodeAt(0) === 0x78 && typeof window.pako !== 'undefined' && pako.inflate) {
            try {
              var inflated = pako.inflate(v, { to: 'string' });
              if (inflated) { mzLastZipVia = 'pako'; return v; }
            } catch (e2) { /* not a valid pako stream — try the other forms */ }
          }
        } catch (e3) {}
        // Build 156 (a2): base64-encoded pako. A save stored as
        // base64 of the zlib stream (not raw pako) reaches here
        // only after the raw-pako trial inflate failed. Decode
        // with atob, check the 0x78 header, trial-inflate, and
        // return the DECODED pako string (what zipToJson
        // inflates). A raw pako value never reaches this branch
        // (it returns from (a) above), and a non-pako base64
        // value fails the header/inflate check and falls through.
        try {
          if (typeof window.pako !== 'undefined' && pako.inflate && typeof v === 'string') {
            var b64 = String(v).trim();
            if (b64.length >= 4 && b64.length % 4 === 0 && /^[A-Za-z0-9+/]+={0,2}$/.test(b64)) {
              var b64bytes = atob(b64);
              if (b64bytes.length >= 2 && b64bytes.charCodeAt(0) === 0x78) {
                var b64inflated = pako.inflate(b64bytes, { to: 'string' });
                if (b64inflated) { mzLastZipVia = 'base64pako'; return b64bytes; }
              }
            }
          }
        } catch (eB) {}
        try {
          if (typeof window.LZString !== 'undefined' && LZString.decompressFromBase64 && typeof window.pako !== 'undefined' && pako.deflate) {
            var json = LZString.decompressFromBase64(v);
            if (json) { mzLastZipVia = 'lzstring'; return pako.deflate(json, { to: 'string', level: 1 }); }
          }
        } catch (e4) {}
        try {
          if (typeof window.pako !== 'undefined' && pako.deflate) {
            var t = String(v).replace(/^\s+|\s+$/g, '');
            if (t.charAt(0) === '{' || t.charAt(0) === '[') {
              JSON.parse(t);
              mzLastZipVia = 'json';
              return pako.deflate(t, { to: 'string', level: 1 });
            }
          }
        } catch (e5) {}
        mzLastZipVia = 'null';
        return null;
      }
      // Build 156 — diagnostic logging for the MZ load path.
      // One line per loadFromForage call for a map key
      // ("global" / "fileN") and per forageExists call, each
      // capped at 25 per session so the 150-message JS log cap
      // is not blown. Never logs values — only keys, booleans,
      // first byte, and lengths.
      var mzLoadLogged = 0;
      var mzForageExistsLogged = 0;
      function mzLogLoad(saveName, mapHit, via, firstByte, valLen) {
        try {
          if (mzLoadLogged >= 25) return;
          mzLoadLogged++;
          var fb = firstByte < 0 ? '-1' : ('0x' + firstByte.toString(16));
          send('saves', 'mz load ' + saveName + ' mapHit=' + (mapHit ? 'yes' : 'no') + ' via=' + via + ' firstByte=' + fb + ' len=' + valLen);
        } catch (e) {}
      }
      var mzShimInstalled = false;
      var mzShimTries = 0;
      var mzMapDownPersistLogged = false;
      var mzShimTimer = setInterval(function () {
        mzShimTries++;
        try {
          if (typeof window.StorageManager === 'undefined' || !StorageManager.loadFromForage ||
              !StorageManager.saveToForage) {
            if (mzShimTries >= 200) clearInterval(mzShimTimer);
            return;
          }
          clearInterval(mzShimTimer);
          if (mzShimInstalled) return;
          mzShimInstalled = true;
          installMzShim(0);
        } catch (e) { clearInterval(mzShimTimer); }
      }, 100);

      function installMzShim(attempt) {
        try {
          var SM = window.StorageManager;
          var origForageLoad = SM.loadFromForage;
          var origForageSave = SM.saveToForage;
          var origForageRemove = SM.removeForage;
          var origForageExists = SM.forageExists;
          if (!origForageLoad || !origForageSave) {
            send('saves', 'MZ save bridge skipped (StorageManager forage methods missing)');
            return;
          }
          var wrappedForageLoad, wrappedForageSave;
          wrappedForageLoad = SM.loadFromForage = function (saveName) {
            try {
              var key = mzAppKey(saveName);
              if (key && window.__iosrpgmSaveMapReady) {
                var v = window.__iosrpgmSaveMap[key];
                if (v === undefined || v === null) {
                  // The global may ride under the MV key in an
                  // older profile — try it before falling back.
                  if (saveName === 'global') {
                    v = window.__iosrpgmSaveMap['RPG Global'];
                  }
                  if (v === undefined || v === null) {
                    // A slot the map never had (a pre-155 save
                    // that lives only in IndexedDB): fall back
                    // to the engine's own store.
                    mzLogLoad(saveName, false, 'no-map-key', -1, -1);
                    return origForageLoad.apply(this, arguments);
                  }
                }
                var mzFirstByte = -1, mzValLen = -1;
                try {
                  if (typeof v === 'string' && v.length) { mzFirstByte = v.charCodeAt(0); mzValLen = v.length; }
                } catch (e9) {}
                var zip = mzZipForMapValue(v);
                if (zip !== null) {
                  mzLogLoad(saveName, true, mzLastZipVia, mzFirstByte, mzValLen);
                  return Promise.resolve(zip);
                }
                mzLogLoad(saveName, true, 'fallback', mzFirstByte, mzValLen);
                return origForageLoad.apply(this, arguments);
              } else if (key) {
                // A map key, but the map is not ready: fall back.
                mzLogLoad(saveName, false, 'map-not-ready', -1, -1);
              }
            } catch (e) {}
            return origForageLoad.apply(this, arguments);
          };
          wrappedForageSave = SM.saveToForage = function (saveName, zip) {
            var key = null;
            try { key = mzAppKey(saveName); } catch (e) {}
            if (key && window.__iosrpgmSaveMapReady) {
              try {
                window.__iosrpgmSaveMap[key] = zip;
                mzPersist('set', key, zip);
                // The global ALSO lives in localStorage (the
                // build-45 mirror), and the exit export writes
                // the localStorage global over the profile file
                // — so keep it current, or a mid-session global
                // save would be clobbered at exit by the stale
                // mirrored copy. Slots never go to localStorage
                // (the map is their source of truth).
                if (saveName === 'global') {
                  try { window.localStorage.setItem('RPG GlobalData', zip); } catch (e6) {}
                }
              } catch (e2) {}
              return Promise.resolve();
            }
            var result = origForageSave.apply(this, arguments);
            // Build 155 (the build-154 pattern, for MZ): a slot
            // save when the map is NOT ready still persists to
            // the profile file. The zip arg IS exactly what the
            // engine stores, so it is posted directly — no
            // read-back is needed. Also put it in the in-memory
            // map so the exit export sees it.
            if (key) {
              try {
                window.__iosrpgmSaveMap[key] = zip;
                mzPersist('set', key, zip);
                if (saveName === 'global') {
                  try { window.localStorage.setItem('RPG GlobalData', zip); } catch (e7) {}
                }
                if (!mzMapDownPersistLogged) {
                  mzMapDownPersistLogged = true;
                  send('saves', 'slot save persisted to profile file without backend map (MZ, map not ready)');
                }
              } catch (e3) {}
            }
            return result;
          };
          SM.removeForage = function (saveName) {
            try {
              var key = mzAppKey(saveName);
              if (key) {
                delete window.__iosrpgmSaveMap[key];
                mzPersist('remove', key, '');
              }
            } catch (e) {}
            if (typeof origForageRemove === 'function') return origForageRemove.apply(this, arguments);
            return Promise.resolve();
          };
          SM.forageExists = function (saveName) {
            try {
              var key = mzAppKey(saveName);
              if (key && window.__iosrpgmSaveMapReady) {
                // Map first; the original (IndexedDB) second, so
                // a pre-155 save that lives only in IndexedDB
                // stays visible. Unlike MV's exists, which has
                // no fallback — that wart is not copied here,
                // because pre-155 MZ saves live ONLY in IndexedDB
                // and must not be hidden.
                var mzExResult = false, mzExSrc = 'none';
                if (key in window.__iosrpgmSaveMap) { mzExResult = true; mzExSrc = 'map'; }
                else if (saveName === 'global' && ('RPG Global' in window.__iosrpgmSaveMap)) { mzExResult = true; mzExSrc = 'map'; }
                else if (typeof origForageExists === 'function') {
                  mzExResult = !!origForageExists.apply(this, arguments);
                  mzExSrc = mzExResult ? 'orig' : 'none';
                }
                if (mzForageExistsLogged < 25) {
                  mzForageExistsLogged++;
                  send('saves', 'mz forageExists ' + saveName + ' -> ' + (mzExResult ? 'true' : 'false') + ' (' + mzExSrc + ')');
                }
                return mzExResult;
              }
            } catch (e) {}
            if (typeof origForageExists === 'function') return !!origForageExists.apply(this, arguments);
            return false;
          };
          // Build 156 — report the map state at install time, so
          // the log shows whether the bridge could see the
          // imported saves at all, and whether pako is present.
          var mzMapKeys = 0, mzFileSlots = 0, mzHasGlobalData = false;
          try {
            var mzMk = Object.keys(window.__iosrpgmSaveMap || {});
            mzMapKeys = mzMk.length;
            for (var mzKi = 0; mzKi < mzMk.length; mzKi++) {
              if (isMapKey(mzMk[mzKi])) mzFileSlots++;
              if (mzMk[mzKi] === 'RPG GlobalData') mzHasGlobalData = true;
            }
          } catch (e10) {}
          var mzHasPako = (typeof window.pako !== 'undefined' && window.pako && !!window.pako.inflate);
          send('saves', 'MZ save bridge installed (StorageManager forage save/load/exists/remove) mapKeys=' + mzMapKeys + ' globalData=' + (mzHasGlobalData ? 'yes' : 'no') + ' fileSlots=' + mzFileSlots + ' pako=' + (mzHasPako ? 'yes' : 'no'));
          // Re-wrap guard: a plugin loaded after us could replace
          // the methods. Check once after 3 s; if they were
          // replaced, wrap the current ones (once only).
          if (attempt < 1) {
            setTimeout(function () {
              try {
                if (SM.loadFromForage !== wrappedForageLoad || SM.saveToForage !== wrappedForageSave) {
                  send('saves', 'MZ save bridge replaced by a plugin — re-wrapping');
                  installMzShim(attempt + 1);
                }
              } catch (e) {}
            }, 3000);
          }
        } catch (e) {
          send('saves', 'MZ save bridge failed (' + e + ') — saves fall back to localForage');
        }
      }
    })();
    """#
}
