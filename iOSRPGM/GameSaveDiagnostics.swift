import Foundation

/// Title-screen save check (build 39).
///
/// Jose's 2026-12-07 ~23:19 PST report: the save import
/// "lets me import them but doesn't actually let me click
/// continue in game" — the title screen's Continue is visibly
/// dimmed (video workspace/user/media_library/video/8a/8a435172b5dbf752fa136895d7e7f12bed3d85a0d0b40d84b3e16e897fe7b978.mp4,
/// frames f028/f030: NEW GAME bright, CONTINUE grey) with 43
/// saves in the "Import Saves" profile, including slots 1-8.
///
/// The game (MV) enables Continue iff
/// `DataManager.isAnySavefileExists()` — existence of "RPG
/// File1".."RPG File20" in localStorage. It does NOT validate
/// values for that check, so a dimmed Continue means the
/// playable slots are absent or empty in localStorage — never
/// "the values are the wrong encoding" (that only breaks Load,
/// not Continue). The two proven causes are fixed in
/// SaveStore: the import built "RPGMV FileN" keys no engine
/// reads (rule 4 trusted the MV badge), and slots above 20
/// were never remapped into the playable range — plus the sync
/// write could fail partway on the ~5 MB localStorage quota
/// (a 43-save profile is ~13 MB) and leave a random subset.
///
/// This file is the proof, not the fix: one snippet, evaluated
/// in the game page once Scene_Title is up (GamePlayer
/// calls it from the boot-state hook), that asks the GAME what
/// it sees — its own `isAnySavefileExists()`, the slot lists
/// as they actually are in localStorage, and a per-key
/// decompress+parse with the engine's own LZString (the value
/// check is limited to real save keys — "RPG FileN", "RPG
/// Global", "RPG GlobalData" — so plugin keys like "RPG
/// FileRPG drill_global" are never falsely flagged). One log
/// line, `saves: title continue=...`, is what the next log
/// proves the fix with. It never writes anything.
///
/// Build 42: the boolean lied (log
/// workspace/user/files/iOSRPGM-debug-e92c246e.log, a game session
/// 2026-12-08T17:34:44–17:35:56Z). The video proves Continue
/// works on device — Continue is bright (measured: the brightest
/// text on the title screen), taps through to chapter/volume
/// select, loads the map — but the diagnostic said
/// `continue=false` three times while LISTING 36 file slots
/// (12 in-range, 24 above-20). Reproduced in the harness
/// (shape 2): the boolean read the MAP ONLY, through the
/// shimmed `StorageManager.exists` — which, when the map is
/// ready, returns `key in map` with NO localStorage fallback —
/// while the slot lists read the UNION of localStorage and the
/// map. When the two stores disagree (the map serving one
/// profile's files while localStorage holds stale keys from
/// another profile/session — the session's persist line names
/// profile "Saves", not "Import Saves"), the line lists slots
/// it then says don't enable Continue. The boolean is now the
/// UNION predicate — any in-range slot present in EITHER store
/// — which is what the player can actually load (the shim's
/// `load` DOES fall back to localStorage for a slot the map
/// never had; that is why Jose's Continue tap loaded the map)
/// and what the slot lists on the same line describe. The live
/// `isAnySavefileExists()` value is still reported, as
/// `engine=`, so a divergence between the engine's predicate
/// and the union stays visible and named instead of silent —
/// it points at the shim's `exists` having no localStorage
/// fallback, a backend wart for a later build (NOT changed
/// here: the diagnostic only, no backend or game change).
/// `lsOnly=` / `mapOnly=` name the slots that live in exactly
/// one store, so the next log shows a profile mismatch
/// directly instead of needing a repro to infer it.
enum GameSaveDiagnostics {
    /// Evaluated in the game page (DataManager + LZString are
    /// the engine's own globals there). Returns a JSON string:
    /// { continue: Bool, engine: Bool, slotsInRange: [Int],
    /// slotsAbove: [Int], lsOnly: [Int], mapOnly: [Int],
    /// bad: ["key (kind)", ...], mzZip: [String],
    /// globalInfo: Int, lsGlobal: Bool, mapGlobal: Bool,
    /// continueError?: String, error?: String }.
    ///
    /// Build 155: `mzZip` lists keys whose value is an MZ
    /// pako-deflated save (recognised by trial-inflate when
    /// window.pako exists, else by the zlib header) — they are
    /// NOT bad, and are reported separately instead of as
    /// decompress-null.
    ///
    /// Build 40: the key/value source is the UNION of
    /// localStorage and the backend map
    /// (window.__iosrpgmSaveMap) — file slots live in the map
    /// and the shim clears them from localStorage, so reading
    /// localStorage alone would report empty slots even when
    /// Continue is on. The map wins for a key it holds.
    ///
    /// Build 42: `continue` is the UNION predicate (any
    /// in-range slot in either store), NOT the live
    /// `isAnySavefileExists()` — that call is reported
    /// separately as `engine`. Presence-only, like the
    /// engine's own check: a slot with a bad value still
    /// counts (its problem is reported in `bad`, not by
    /// hiding the slot).
    ///
    /// Build 45: backup keys ("RPG FileNbak") are excluded
    /// from the slot lists — they are backups, not playable
    /// saves, and counting one as its slot duplicated slot 5
    /// in the 20:25 log ("5, 5", lsOnly=[5]) when File5 lived
    /// in the map and File5bak in localStorage. Slot numbers
    /// are deduped as well. `globalInfo` is the count of
    /// truthy entries in DataManager._globalInfo — what the
    /// engine's Continue check actually sees (-1 when
    /// unavailable). `lsGlobal` / `mapGlobal` say whether the
    /// global info reached localStorage / was served by the
    /// backend map, so the next log shows which leg of the
    /// build 45 fix carried the headers.
    static let titleCheckScript = """
    (function () {
      try {
        var out = { continue: false, engine: false, slotsInRange: [], slotsAbove: [], lsOnly: [], mapOnly: [], bad: [], mzZip: [], globalInfo: -1, lsGlobal: false, mapGlobal: false,
          // Build 49 (Issue 1): the isThisGameFile diagnostic —
          // the values that decide whether stock MV counts a
          // save as this game's file. globalId is
          // DataManager._globalId ('RPGMV'); gameTitle is
          // $dataSystem.gameTitle; isLocalMode is
          // StorageManager.isLocalMode(); headerKeys /
          // headerGlobalId / headerTitle describe
          // loadGlobalInfo()[8]; isThisGameFile8 is the live
          // check for slot 8. On MZ there is no isThisGameFile
          // (null) and the header comes from _globalInfo.
          globalId: '', gameTitle: '', isLocalMode: null, headerKeys: [], headerGlobalId: null, headerTitle: null, isThisGameFile8: null };
        try {
          if (typeof window.DataManager !== 'undefined' && DataManager.isAnySavefileExists) {
            out.engine = !!DataManager.isAnySavefileExists();
          } else {
            out.continueError = 'DataManager.isAnySavefileExists missing';
          }
        } catch (e) { out.continueError = String(e); }
        try {
          var map = (window.__iosrpgmSaveMapReady && window.__iosrpgmSaveMap) ? window.__iosrpgmSaveMap : {};
          var keys = Object.keys(window.localStorage);
          for (var k2 in map) { if (keys.indexOf(k2) === -1) keys.push(k2); }
          // Build 49: trigger the lazy load first. MV's
          // loadGlobalInfo is lazy and cached — reading
          // _globalInfo without calling it first returns
          // undefined when nothing has asked yet, which is
          // why the device log read globalInfo=-1 even
          // though the headers exist. On MZ loadGlobalInfo
          // is async (returns a Promise); calling it is
          // harmless there — _globalInfo is already loaded
          // by Scene_Boot by title time.
          try {
            if (typeof window.DataManager !== 'undefined' && typeof DataManager.loadGlobalInfo === 'function') {
              try { DataManager.loadGlobalInfo(); } catch (e4) {}
            }
          } catch (e5) {}
          try {
            if (typeof window.DataManager !== 'undefined' && DataManager._globalInfo) {
              var gi = DataManager._globalInfo;
              var gc = 0;
              for (var gi2 = 0; gi2 < gi.length; gi2++) { if (gi[gi2]) gc++; }
              out.globalInfo = gc;
            }
          } catch (e3) {}
          // Build 49 (Issue 1): the isThisGameFile values.
          try {
            if (typeof window.DataManager !== 'undefined') {
              try { if (typeof DataManager._globalId !== 'undefined') out.globalId = String(DataManager._globalId); } catch (e6) {}
              try { if (typeof window.$dataSystem !== 'undefined' && $dataSystem.gameTitle) out.gameTitle = String($dataSystem.gameTitle); } catch (e7) {}
              try { if (typeof window.StorageManager !== 'undefined' && typeof StorageManager.isLocalMode === 'function') out.isLocalMode = !!StorageManager.isLocalMode(); } catch (e8) {}
              try {
                var gi8src = null;
                if (DataManager._globalInfo && typeof DataManager._globalInfo.length === 'number') gi8src = DataManager._globalInfo;
                else if (typeof DataManager.loadGlobalInfo === 'function') {
                  var r8 = DataManager.loadGlobalInfo();
                  if (r8 && typeof r8.length === 'number') gi8src = r8;
                }
                if (gi8src && gi8src[8]) {
                  out.headerKeys = Object.keys(gi8src[8]);
                  if (typeof gi8src[8].globalId !== 'undefined') out.headerGlobalId = String(gi8src[8].globalId);
                  if (typeof gi8src[8].title !== 'undefined') out.headerTitle = String(gi8src[8].title);
                }
              } catch (e9) {}
              try { if (typeof DataManager.isThisGameFile === 'function') out.isThisGameFile8 = !!DataManager.isThisGameFile(8); } catch (e10) {}
            }
          } catch (e11) {}
          out.lsGlobal = window.localStorage.getItem('RPG Global') !== null || window.localStorage.getItem('RPG GlobalData') !== null;
          out.mapGlobal = !!(window.__iosrpgmSaveMapGlobals && window.__iosrpgmSaveMapGlobals.length > 0);
          for (var i = 0; i < keys.length; i++) {
            var k = keys[i];
            var m = /^RPG File(\\d+)(bak)?$/.exec(k);
            if (m && m[2] === 'bak') continue;
            var isSave = !!m || k === 'RPG Global' || k === 'RPG GlobalData';
            if (!isSave) continue;
            if (m) {
              var n = parseInt(m[1], 10);
              if (n >= 1 && n <= 20) { if (out.slotsInRange.indexOf(n) === -1) out.slotsInRange.push(n); }
              else if (n > 20) { if (out.slotsAbove.indexOf(n) === -1) out.slotsAbove.push(n); }
              var inMap = (k in map);
              var inLS = window.localStorage.getItem(k) !== null;
              if (inLS && !inMap) { if (out.lsOnly.indexOf(n) === -1) out.lsOnly.push(n); }
              else if (inMap && !inLS) { if (out.mapOnly.indexOf(n) === -1) out.mapOnly.push(n); }
            }
            var v = (k in map) ? map[k] : window.localStorage.getItem(k);
            if (v === null || v === undefined || v === '') { out.bad.push(k + ' (empty)'); continue; }
            // Build 155: an MZ save is pako-deflated, not
            // LZString — recognising it keeps the check from
            // flagging every MZ slot decompress-null. When pako
            // is present (MZ pages) trial-inflate and require
            // parseable JSON; when it is absent, a valid zlib
            // header (0x78 + the mod-31 checksum) counts as
            // mz-zip. A pako value is NOT bad.
            var isMzZip = false;
            try {
              if (typeof v === 'string' && v.charCodeAt(0) === 0x78) {
                if (typeof window.pako !== 'undefined' && pako.inflate) {
                  try {
                    var mzJson = pako.inflate(v, { to: 'string' });
                    if (mzJson) { JSON.parse(mzJson); isMzZip = true; }
                  } catch (eMz) { isMzZip = false; }
                } else if (v.length >= 2 && ((0x78 * 256 + v.charCodeAt(1)) % 31) === 0) {
                  isMzZip = true;
                }
              }
            } catch (eMz2) { isMzZip = false; }
            if (isMzZip) { out.mzZip.push(k); continue; }
            try {
              var json = (typeof window.LZString !== 'undefined') ? LZString.decompressFromBase64(v) : null;
              if (json === null || json === '') { out.bad.push(k + ' (decompress-null)'); continue; }
              JSON.parse(json);
            } catch (e2) { out.bad.push(k + ' (parse-fail)'); }
          }
          out.continue = out.slotsInRange.length > 0;
        } catch (e) { out.error = String(e); }
        out.slotsInRange.sort(function (a, b) { return a - b; });
        out.slotsAbove.sort(function (a, b) { return a - b; });
        out.lsOnly.sort(function (a, b) { return a - b; });
        out.mapOnly.sort(function (a, b) { return a - b; });
        return JSON.stringify(out);
      } catch (e) { return JSON.stringify({ error: String(e) }); }
    })()
    """
}
