import Foundation

/// Import-time boot check (build 31).
///
/// A game can import cleanly and still black-screen on boot because
/// it is missing the files the engine needs to show its title: the
/// 4 system SEs the boot preloads (cursor / decision / cancel /
/// buzzer), `img/system/Window.png` (every window draws from it),
/// the title images, or `data/System.json` itself. Solgante proved
/// the gap: it imported fine, then black-screened, and the only
/// trace was 4 SE 404s in the player log — the import had never
/// said anything was missing.
///
/// The check runs at import (ZIP and folder, both branches) and
/// lists what is missing in the import summary AND the debug log.
/// It never fails an import: a game can be missing a sound and
/// still load, and the player-side boot diagnostics (build 31)
/// are what name the cause on device. A file counts as present
/// under ANY form the engine could load — plain `.ogg` / `.m4a`
/// or still-encrypted `.ogg_` / `.m4a_` for audio, `.png` or
/// `.png_` for images — so an encrypted game that hasn't been
/// decrypted yet doesn't false-positive.
enum GameBootCheck {
    /// The files a game needs to boot and show its title that
    /// were not found under any loadable form. Empty when the
    /// game has everything.
    struct Result {
        let missing: [String]
        var isEmpty: Bool { missing.isEmpty }
    }

    /// Audio extensions the engine can load for one SE name, in
    /// the order the engine tries them. MZ picks .ogg when the
    /// browser can play it, .m4a otherwise; the encrypted forms
    /// are what the engine requests while `hasEncryptedAudio`
    /// is still true.
    private static let audioExtensions = ["ogg", "m4a", "ogg_", "m4a_"]
    private static let imageExtensions = ["png", "png_"]

    static func check(gameRoot: URL) -> Result {
        let fm = FileManager.default
        var missing: [String] = []

        func exists(dir: String, base: String, extensions: [String]) -> Bool {
            for ext in extensions {
                let url = gameRoot
                    .appendingPathComponent(dir)
                    .appendingPathComponent(base)
                    .appendingPathExtension(ext)
                if fm.fileExists(atPath: url.path) { return true }
            }
            return false
        }

        // data/System.json itself: without it there is no title,
        // no system sounds, no title images — and the library
        // couldn't have named the game at all.
        let systemURL = gameRoot.appendingPathComponent("data/System.json")
        guard let data = try? Data(contentsOf: systemURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            missing.append("data/System.json")
            return Result(missing: missing)
        }

        // The 4 system SEs the boot preloads (SoundManager.
        // preloadImportantSounds in MZ; the same four names in
        // MV). Their names come from the game's own System.json,
        // not from a hardcoded list — a game that renamed them
        // is checked against its own names.
        if let sounds = json["sounds"] as? [String: Any] {
            for key in ["cursor", "decision", "cancel", "buzzer"] {
                if let entry = sounds[key] as? [String: Any],
                   let name = entry["name"] as? String,
                   !name.isEmpty,
                   !exists(dir: "audio/se", base: name, extensions: audioExtensions) {
                    missing.append("audio/se/\(name) (no .ogg/.m4a/.ogg_/.m4a_)")
                }
            }
        }

        // The window skin: every window in the game draws from
        // it. Missing skin = invisible windows even when the
        // game otherwise loads.
        if !exists(dir: "img/system", base: "Window", extensions: imageExtensions) {
            missing.append("img/system/Window.png")
        }

        // Title images, when the game names them. An empty name
        // means the game shows no title picture (plain colour),
        // which is fine — only a named-but-missing file is a
        // problem.
        if let title1 = json["title1Name"] as? String, !title1.isEmpty,
           !exists(dir: "img/titles1", base: title1, extensions: imageExtensions) {
            missing.append("img/titles1/\(title1).png")
        }
        if let title2 = json["title2Name"] as? String, !title2.isEmpty,
           !exists(dir: "img/titles2", base: title2, extensions: imageExtensions) {
            missing.append("img/titles2/\(title2).png")
        }

        return Result(missing: missing)
    }
}
