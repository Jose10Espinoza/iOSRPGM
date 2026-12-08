import Foundation

/// Title-screen save check (build 39).
///
/// Jose's 2026-12-07 ~23:19 PST report: the RPGPlayer import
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
enum GameSaveDiagnostics {
    /// Evaluated in the game page (DataManager + LZString are
    /// the engine's own globals there). Returns a JSON string:
    /// { continue: Bool, slotsInRange: [Int], slotsAbove:
    /// [Int], bad: ["key (kind)", ...], continueError?: String,
    /// error?: String }.
    ///
    /// Build 40: the key/value source is the UNION of
    /// localStorage and the backend map
    /// (window.__iosrpgmSaveMap) — file slots live in the map
    /// and the shim clears them from localStorage, so reading
    /// localStorage alone would report empty slots even when
    /// Continue is on. The map wins for a key it holds; the
    /// `continue` bool already goes through the shimmed
    /// StorageManager.exists, so it sees the map too.
    static let titleCheckScript = """
    (function () {
      try {
        var out = { continue: false, slotsInRange: [], slotsAbove: [], bad: [] };
        try {
          if (typeof window.DataManager !== 'undefined' && DataManager.isAnySavefileExists) {
            out.continue = !!DataManager.isAnySavefileExists();
          } else {
            out.continueError = 'DataManager.isAnySavefileExists missing';
          }
        } catch (e) { out.continueError = String(e); }
        try {
          var map = (window.__iosrpgmSaveMapReady && window.__iosrpgmSaveMap) ? window.__iosrpgmSaveMap : {};
          var keys = Object.keys(window.localStorage);
          for (var k2 in map) { if (keys.indexOf(k2) === -1) keys.push(k2); }
          for (var i = 0; i < keys.length; i++) {
            var k = keys[i];
            var m = /^RPG File(\\d+)(bak)?$/.exec(k);
            var isSave = !!m || k === 'RPG Global' || k === 'RPG GlobalData';
            if (!isSave) continue;
            if (m) {
              var n = parseInt(m[1], 10);
              if (n >= 1 && n <= 20) out.slotsInRange.push(n);
              else if (n > 20) out.slotsAbove.push(n);
            }
            var v = (k in map) ? map[k] : window.localStorage.getItem(k);
            if (v === null || v === undefined || v === '') { out.bad.push(k + ' (empty)'); continue; }
            try {
              var json = (typeof window.LZString !== 'undefined') ? LZString.decompressFromBase64(v) : null;
              if (json === null || json === '') { out.bad.push(k + ' (decompress-null)'); continue; }
              JSON.parse(json);
            } catch (e2) { out.bad.push(k + ' (parse-fail)'); }
          }
        } catch (e) { out.error = String(e); }
        out.slotsInRange.sort(function (a, b) { return a - b; });
        out.slotsAbove.sort(function (a, b) { return a - b; });
        return JSON.stringify(out);
      } catch (e) { return JSON.stringify({ error: String(e) }); }
    })()
    """
}
