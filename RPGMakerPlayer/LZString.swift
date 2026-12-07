import Foundation

/// LZString.compressToBase64 — the compression RPG Maker MV/MZ
/// localStorage values use (the engine's StorageManager writes
/// `LZString.compressToBase64(json)` and reads it back with
/// `decompressFromBase64`).
///
/// Why this exists: an imported save file is not always already in
/// that form. RPGPlayer's backups store the raw localStorage value
/// (already LZString), but some exports store plain JSON instead —
/// and a plain-JSON value in localStorage is unreadable to the
/// engine (its decompress returns null and the save silently fails
/// to load). SaveStore detects plain JSON (leading `{` or `[`) and
/// compresses it with this before writing it into a profile.
///
/// Transliteration of pieroxy/lz-string 1.5.0's `_compress(input,
/// 6, base64)` + the `res.length % 4` padding — verified on the VM
/// against the canonical library (npm lz-string@1.5.0):
/// byte-identical `compressToBase64` output on 14 cases (empty,
/// ASCII, JSON, repetitive, Japanese, emoji/surrogate pairs,
/// 5,000-char input), and the canonical `decompressFromBase64`
/// round-trips the output back to the original. The one bug found
/// while verifying (the 16-bit fresh-char marker was written twice)
/// is fixed and covered by the Japanese/emoji cases.
///
/// Works on UTF-16 code units (like JS strings): a surrogate pair
/// is two units, exactly as the JS library sees it. lz-string
/// 1.4.0's changelog notes old and new versions can decompress
/// each other's output, so this is readable by whatever lz-string
/// version a game ships.
enum LZString {
    private static let keyStrBase64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/="

    /// Compress `input` to the base64 form the engine stores.
    static func compressToBase64(_ input: String) -> String {
        let res = compress(Array(input.utf16), bitsPerChar: 6) { index in
            let i = keyStrBase64.index(keyStrBase64.startIndex, offsetBy: index)
            return keyStrBase64[i]
        }
        switch res.count % 4 {
        case 0: return res
        case 1: return res + "==="
        case 2: return res + "=="
        default: return res + "="
        }
    }

    /// The `_compress` core: an LZW-style dictionary coder that
    /// emits `bitsPerChar`-bit groups through `getCharFromInt`.
    /// Dictionary keys are UTF-16 code-unit sequences (`w` / `wc`
    /// in the JS original).
    private static func compress(_ input: [UInt16], bitsPerChar: Int, getCharFromInt: (Int) -> Character) -> String {
        var dictionary: [[UInt16]: Int] = [:]
        var dictionaryToCreate: Set<[UInt16]> = []
        var w: [UInt16] = []
        var enlargeIn = 2 // Compensate for the first entry, which should not count.
        var dictSize = 3
        var numBits = 2
        var data: [Character] = []
        var dataVal = 0
        var dataPosition = 0

        func writeBits(_ value: Int, _ count: Int) {
            var v = value
            for _ in 0..<count {
                dataVal = (dataVal << 1) | (v & 1)
                if dataPosition == bitsPerChar - 1 {
                    dataPosition = 0
                    data.append(getCharFromInt(dataVal))
                    dataVal = 0
                } else {
                    dataPosition += 1
                }
                v = v >> 1
            }
        }

        /// Emit `w` (called when `w + c` is new, and once for the
        /// trailing `w`): a fresh single character costs a 0-flag
        /// in numBits bits plus the code in 8 bits (<256) or a
        /// 1-flag plus the code in 16 bits (>=256); a known string
        /// costs its dictionary code in numBits bits. Each emission
        /// consumes one enlargeIn step.
        func outputW() {
            if dictionaryToCreate.contains(w) {
                let code = Int(w[0])
                if code < 256 {
                    writeBits(0, numBits)
                    writeBits(code, 8)
                } else {
                    // The 16-bit marker is the value 1 written over
                    // numBits bits, LSB-first (first bit 1, the
                    // rest 0) — a single sequence, not two.
                    writeBits(1, numBits)
                    writeBits(code, 16)
                }
                enlargeIn -= 1
                if enlargeIn == 0 {
                    enlargeIn = 1 << numBits
                    numBits += 1
                }
                dictionaryToCreate.remove(w)
            } else {
                writeBits(dictionary[w]!, numBits)
            }
            enlargeIn -= 1
            if enlargeIn == 0 {
                enlargeIn = 1 << numBits
                numBits += 1
            }
        }

        for unit in input {
            let c: [UInt16] = [unit]
            if dictionary[c] == nil {
                dictionary[c] = dictSize
                dictSize += 1
                dictionaryToCreate.insert(c)
            }
            let wc = w + c
            if dictionary[wc] != nil {
                w = wc
            } else {
                outputW()
                dictionary[wc] = dictSize
                dictSize += 1
                w = c
            }
        }
        if !w.isEmpty { outputW() }
        // End-of-stream marker: value 2 in numBits bits.
        writeBits(2, numBits)
        // Flush the last char.
        while true {
            dataVal = dataVal << 1
            if dataPosition == bitsPerChar - 1 {
                data.append(getCharFromInt(dataVal))
                break
            }
            dataPosition += 1
        }
        return String(data)
    }
}
