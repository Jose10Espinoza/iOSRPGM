import Foundation

/// Decrypts RPG Maker MV/MZ encrypted assets at import time, so the
/// web view loads plain files and the engine
/// never has to decrypt anything at runtime.
///
/// The format (verified, not guessed):
/// - Each encrypted asset has a 16-byte header prepended, starting
///   with ASCII "RPGMV". The first 16 bytes of the real file are
///   XORed with a 16-byte key; everything past byte 32 is the
///   untouched original.
/// - The key is the hex string in the game's own data/System.json
///   under "encryptionKey" (32 hex chars = 16 bytes), in cleartext.
/// - Extensions: MV .rpgmvp -> .png, .rpgmvo -> .ogg, .rpgmvm -> .m4a;
///   MZ .png_ -> .png, .ogg_ -> .ogg, .m4a_ -> .m4a.
///
/// This step NEVER fails an import: no key, no encrypted files, a
/// malformed System.json, or a single bad file just leaves those
/// files as-is and the import continues. Per-file Data loads are
/// fine (individual assets are small vs the ~9 GB archive); the
/// whole game is never loaded into memory.
enum AssetDecrypter {
    /// What a decryption pass found and did (build 31). The old
    /// log never said whether the decrypter ran on a game at all —
    /// Solgante's log has no decrypter line, so there is no way
    /// to tell whether its assets were decrypted, whether the key
    /// was missing, or whether the game was never encrypted. The
    /// importer logs this report for every import.
    struct DecryptReport {
        /// Whether data/System.json held a valid 32-hex-char key.
        let keyFound: Bool
        /// Files with an encrypted extension found under the root.
        let encryptedFound: Int
        let decryptedImages: Int
        let decryptedAudio: Int
        /// Found but not decrypted: no RPGMV header (already plain,
        /// or not actually encrypted), an image that verified as
        /// neither PNG nor WebP (build 94), or a failed write.
        var skipped: Int { encryptedFound - decryptedImages - decryptedAudio }
        var decrypted: Int { decryptedImages + decryptedAudio }
        /// Build 56: encrypted image files whose decrypted bytes
        /// FAILED the PNG signature check — the decrypter skipped
        /// them silently (counted in `skipped`), so the next log
        /// never named them. A skipped file stays encrypted on
        /// disk, so the engine 404s on its plain name — or, if the
        /// flags were cleared for other files, loads encrypted
        /// bytes that fail to decode. The importer logs these
        /// names so a bad decrypt is visible at import time
        /// instead of surfacing as a runtime "Failed to load".
        /// Paths are relative to the game root; capped at 50.
        var invalidSignatureFiles: [String] = []
    }

    /// Why one file was not decrypted (build 56): the
    /// invalid-signature case used to be invisible, counted in
    /// `skipped` with no name attached.
    private enum DecryptOutcome {
        case decrypted
        case skipped
        case invalidSignature
    }

    /// Decrypts every encrypted asset under `gameRoot` (recursively)
    /// and returns how many files were decrypted. Also clears the
    /// matching hasEncryptedImages / hasEncryptedAudio flags in
    /// data/System.json for the kinds with NO encrypted files
    /// remaining on disk (build 91 — the old rule only cleared
    /// when a file of that kind was actually decrypted, so a game
    /// with the flag on and plain files kept the flag and the
    /// engine threw "Header is wrong" at runtime). The
    /// encryptionKey value itself is left in place.
    @discardableResult
    static func decryptAssets(in gameRoot: URL) -> Int {
        decryptAssetsReporting(in: gameRoot).decrypted
    }

    /// Build 77: decrypted bytes of ONE file for display (Media
    /// Browser), without touching disk. The import-time decrypter
    /// writes plain files in place; a hand-dropped game was never
    /// imported, so its media may still be encrypted. Returns the
    /// file's data as-is when it is not encrypted (no RPGMV header,
    /// or a plain extension — including MZ's renamed .png_/.ogg_/
    /// .m4a_, which carry plain data). Nil when the file can't be
    /// read, or when the key is missing for an encrypted file.
    static func decryptedData(for url: URL, gameRoot: URL) -> Data? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard plainExtension(for: url) != nil else { return data }
        guard data.count > 32, data.prefix(5) == Data("RPGMV".utf8) else { return data }
        guard let key = encryptionKey(in: gameRoot) else { return nil }
        var plain = Data(capacity: data.count - 16)
        for i in 0..<16 {
            plain.append(data[16 + i] ^ key[i])
        }
        plain.append(data[32...])
        return plain
    }

    /// Build 77: a file URL safe to hand to a share sheet. A plain
    /// file is shared as-is; an encrypted file is shared as a
    /// decrypted temp copy (a raw .rpgmvp is useless to the
    /// recipient). Nil when the file can't be read or decrypted.
    static func shareableURL(for url: URL, gameRoot: URL) -> URL? {
        guard plainExtension(for: url) != nil else { return url }
        guard let data = decryptedData(for: url, gameRoot: gameRoot),
              let plainExt = plainExtension(for: url) else { return nil }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(plainExt)
        do {
            try data.write(to: tmp, options: [.atomic])
        } catch {
            return nil
        }
        return tmp
    }

    /// Same work as `decryptAssets`, plus the report: whether a key
    /// existed, how many encrypted files were found, and how many
    /// were actually decrypted (split by kind). Never fails: no key,
    /// no encrypted files, a malformed System.json, or a single bad
    /// file just leaves those files as-is.
    static func decryptAssetsReporting(in gameRoot: URL) -> DecryptReport {
        guard let key = encryptionKey(in: gameRoot) else {
            let found = encryptedFiles(in: gameRoot)
            // Build 91: even without a key, clear the flags when
            // no encrypted files of that kind remain — a
            // System.json with hasEncryptedAudio: true and plain
            // audio on disk makes the engine request .rpgmvo and
            // throw "Header is wrong" on the plain bytes.
            updateSystemJsonFlags(in: gameRoot, remaining: found)
            return DecryptReport(keyFound: false, encryptedFound: found.count, decryptedImages: 0, decryptedAudio: 0)
        }
        let targets = encryptedFiles(in: gameRoot)
        guard !targets.isEmpty else {
            // Build 91: no encrypted files at all — the flags
            // must still be cleared if they claim encryption,
            // otherwise the engine tries to decrypt plain files
            // at runtime. This is the exact case that broke
            // three MV games (flag on, plain audio, nothing to
            // decrypt, so the old code never ran).
            updateSystemJsonFlags(in: gameRoot, remaining: [])
            return DecryptReport(keyFound: true, encryptedFound: 0, decryptedImages: 0, decryptedAudio: 0)
        }

        var decryptedImages = 0
        var decryptedAudio = 0
        var invalidSignatureFiles: [String] = []
        for file in targets {
            guard let plainExtension = plainExtension(for: file) else { continue }
            let isImage = plainExtension == "png"
            switch decryptFile(file, key: key, plainExtension: plainExtension) {
            case .decrypted:
                if isImage { decryptedImages += 1 } else { decryptedAudio += 1 }
            case .invalidSignature:
                // Build 56: name the file instead of silently
                // counting it in `skipped`. Cap the list at 50
                // so a wholesale bad decrypt can't flood memory.
                if invalidSignatureFiles.count < 50 {
                    let rel = file.path.hasPrefix(gameRoot.path + "/")
                        ? String(file.path.dropFirst(gameRoot.path.count + 1))
                        : file.lastPathComponent
                    invalidSignatureFiles.append(rel)
                }
            case .skipped:
                break
            }
        }
        // Build 91: re-enumerate what is still encrypted on
        // disk (a decrypted file whose original failed to delete
        // still counts as encrypted) and clear the flags only
        // for the kinds with nothing left. The old rule cleared
        // a flag only when its key already existed AND at least
        // one file of that kind was decrypted — so a game with
        // the flag on and plain files (or no files of that kind
        // at all) kept the flag, and the engine threw "Header
        // is wrong" on the plain bytes at runtime.
        let remaining = encryptedFiles(in: gameRoot)
        updateSystemJsonFlags(in: gameRoot, remaining: remaining)
        return DecryptReport(
            keyFound: true, encryptedFound: targets.count,
            decryptedImages: decryptedImages, decryptedAudio: decryptedAudio,
            invalidSignatureFiles: invalidSignatureFiles
        )
    }

    // MARK: - Key

    /// The 16-byte key from data/System.json "encryptionKey"
    /// (32 hex chars). Nil when there is no System.json, no key,
    /// or the key isn't 32 hex chars.
    private static func encryptionKey(in gameRoot: URL) -> [UInt8]? {
        let systemURL = gameRoot.appendingPathComponent("data/System.json")
        guard let data = try? Data(contentsOf: systemURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hex = json["encryptionKey"] as? String
        else { return nil }
        return bytes(fromHex: hex)
    }

    private static func bytes(fromHex hex: String) -> [UInt8]? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count == 32 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)
        var index = clean.startIndex
        for _ in 0..<16 {
            let next = clean.index(index, offsetBy: 2)
            guard let byte = UInt8(clean[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    // MARK: - File discovery

    /// WebP header: "RIFF" + 4-byte size + "WEBP" at bytes 8-11.
    /// Build 94: an MZ game can encrypt a WebP image as .png_,
    /// so the decrypt check accepts it alongside PNG. Only the
    /// header is checked — the engine and the server sniff
    /// (LocalGameServer) validate the rest at serve time.
    static func isWebP(_ data: Data) -> Bool {
        guard data.count >= 12 else { return false }
        return data[0] == 0x52 && data[1] == 0x49 && data[2] == 0x46 && data[3] == 0x46
            && data[8] == 0x57 && data[9] == 0x45 && data[10] == 0x42 && data[11] == 0x50
    }

    /// Encrypted extension -> plain extension.
    private static func plainExtension(for url: URL) -> String? {
        switch url.pathExtension.lowercased() {
        case "rpgmvp", "png_": return "png"
        case "rpgmvo", "ogg_": return "ogg"
        case "rpgmvm", "m4a_": return "m4a"
        default: return nil
        }
    }

    /// All files under `gameRoot` with an encrypted extension.
    /// Collected up front (before any file is deleted) so the
    /// enumeration isn't mutated by the decryption itself.
    private static func encryptedFiles(in gameRoot: URL) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: gameRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        var found: [URL] = []
        for case let url as URL in enumerator {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            guard plainExtension(for: url) != nil else { continue }
            found.append(url)
        }
        return found
    }

    // MARK: - Decryption

    /// Decrypts one file in place: writes the plain file next to it
    /// and deletes the encrypted original. Returns .decrypted only
    /// if the plain file was written. A file whose first bytes
    /// don't start with "RPGMV" is left alone (already plain, or
    /// not actually encrypted). For PNGs, the decrypted bytes must
    /// start with the PNG signature OR the WebP header (build 94:
    /// an MZ game encrypts some WebP images as .png_ — about 12%
    /// sampled, concentrated in CG pictures — and the old
    /// PNG-only check rejected them, so those pictures stayed
    /// encrypted and blank) before the original is replaced — a
    /// failure there is .invalidSignature (build 56), so the
    /// caller can name the file instead of silently counting it
    /// in `skipped`. The decrypted file keeps the .png extension
    /// either way: the server sniffs image content, not the
    /// extension (build 57, and the build 94 WebP sniff), so a
    /// WebP under a .png name is served and decoded as WebP.
    private static func decryptFile(_ url: URL, key: [UInt8], plainExtension: String) -> DecryptOutcome {
        guard let data = try? Data(contentsOf: url), data.count > 32 else { return .skipped }
        // Header is 16 bytes, starting with ASCII "RPGMV".
        guard data.prefix(5) == Data("RPGMV".utf8) else { return .skipped }

        var plain = Data(capacity: data.count - 16)
        // Bytes 16..<32 are the real file's first 16 bytes, XORed
        // with the key; everything from byte 32 on is untouched.
        for i in 0..<16 {
            plain.append(data[16 + i] ^ key[i])
        }
        plain.append(data[32...])

        if plainExtension == "png" {
            let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            guard plain.prefix(8).elementsEqual(pngSignature) || Self.isWebP(plain) else { return .invalidSignature }
        }

        let destination = url.deletingPathExtension().appendingPathExtension(plainExtension)
        do {
            try plain.write(to: destination, options: [.atomic])
        } catch {
            return .skipped
        }
        // Plain file is safely on disk; the encrypted original can go.
        // If deleting it fails, the plain file still wins (the engine
        // is told to load plain files — see updateSystemJsonFlags).
        try? FileManager.default.removeItem(at: url)
        return .decrypted
    }

    // MARK: - System.json flags

    /// Sets hasEncryptedImages / hasEncryptedAudio to false in
    /// data/System.json for the kinds with NO encrypted files
    /// remaining on disk (build 91). A kind with encrypted files
    /// still on disk (decryption failed/skipped, or no key to
    /// decrypt with) is left alone — the engine still needs to
    /// decrypt those. The key is written as false even when it
    /// did not exist in the file before: a missing key reads as
    /// false at runtime, so writing it is an explicit no-op, and
    /// it closes the case where the flag was true while the
    /// files were already plain. A kind already false is not
    /// rewritten. Leaves encryptionKey (and everything else)
    /// untouched. A failed write is swallowed — it must never
    /// fail the import.
    private static func updateSystemJsonFlags(in gameRoot: URL, remaining: [URL]) {
        let systemURL = gameRoot.appendingPathComponent("data/System.json")
        guard let data = try? Data(contentsOf: systemURL),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        let remainingImages = remaining.contains { plainExtension(for: $0) == "png" }
        let remainingAudio = remaining.contains { plainExtension(for: $0) == "ogg" || plainExtension(for: $0) == "m4a" }
        var changed = false
        if !remainingImages, json["hasEncryptedImages"] as? Bool != false {
            json["hasEncryptedImages"] = false
            changed = true
        }
        if !remainingAudio, json["hasEncryptedAudio"] as? Bool != false {
            json["hasEncryptedAudio"] = false
            changed = true
        }
        guard changed else { return }
        guard let out = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted]) else { return }
        try? out.write(to: systemURL, options: [.atomic])
    }
}
