import Foundation

/// MIT licensed — Copyright (c) 2013 pieroxy. A Swift transliteration
/// of pieroxy/lz-string 1.5.0 (https://github.com/pieroxy/lz-string);
/// see ATTRIBUTIONS.md at the repo root for the full MIT license text.
///
/// LZString.compressToBase64 — the compression RPG Maker MV/MZ
/// localStorage values use (the engine's StorageManager writes
/// `LZString.compressToBase64(json)` and reads it back with
/// `decompressFromBase64`).
///
/// Why this exists: an imported save file is not always already in
/// that form. Backups from other apps store the raw localStorage value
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
    private static let keyStrBase64Units = Array(keyStrBase64.utf16)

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

    // MARK: - Decompress (build 39)

    /// Decompress a base64 LZString value — the form the engine
    /// stores in localStorage and reads back with
    /// `LZString.decompressFromBase64`. Returns nil when the value
    /// is not valid LZString (the engine would read it as null
    /// and the save would silently fail to load). Returns "" for
    /// an empty input, matching the canonical library.
    ///
    /// Transliteration of pieroxy/lz-string 1.5.0's `_decompress`
    /// with `resetValue: 32` and `getNextValue` =
    /// `keyStrBase64.indexOf(charAt(index))` (past the end reads
    /// as 0, an unknown character as -1 — both mirrored exactly,
    /// because the bit reader treats them the way JS does).
    /// Verified the same way the compressor was: a JS mirror of
    /// this exact code, run in Node against canonical
    /// lz-string@1.5.0 on real MV save values (see
    /// hidden_files/save-import-harness-39.js).
    static func decompressFromBase64(_ input: String) -> String? {
        guard !input.isEmpty else { return "" }
        let units = Array(input.utf16)
        return decompress(length: units.count, resetValue: 32) { index in
            guard index < units.count else { return 0 }
            let unit = units[index]
            // "=" is the last alphabet character (index 64).
            return keyStrBase64Units.firstIndex(of: unit) ?? -1
        }
    }

    /// Decompress a UTF16 LZString value (`compressToUTF16` form).
    /// Backups from other apps may store saves in this form instead of
    /// base64 — the engine's `decompressFromBase64` returns null
    /// for them, so the import/sync converts them to base64
    /// (see SaveStore.normalizedSaveValue). Same `_decompress`
    /// core with `resetValue: 16384` (2^14, the top bit of a
    /// 15-bit group) and `getNextValue` = `charCodeAt(index) - 32`
    /// — the compressor adds 32 to every 15-bit group, and the
    /// canonical reader subtracts it before reading the bits.
    /// (An earlier draft used 32768 with no subtraction, which
    /// the harness caught: it looped forever on every UTF16
    /// value.) Past the end reads as 0, matching JS's
    /// NaN-becomes-0 in the bitwise read.
    static func decompressFromUTF16(_ input: String) -> String? {
        guard !input.isEmpty else { return "" }
        let units = Array(input.utf16)
        return decompress(length: units.count, resetValue: 16384) { index in
            guard index < units.count else { return 0 }
            return Int(units[index]) - 32
        }
    }

    /// The `_decompress` core: an LZW-style dictionary decoder
    /// that reads `bitsPerChar`-sized groups through
    /// `getNextValue`, LSB-first, with the dictionary growing
    /// exactly as the compressor's does (`enlargeIn` /
    /// `numBits`). Dictionary entries are UTF-16 code-unit
    /// sequences, like the compressor's. Returns nil only where
    /// the canonical returns null (a code that is neither a
    /// known entry nor the next dictionary index); returns ""
    /// where the canonical returns "" (end-of-stream marker, or
    /// the input running out mid-stream).
    private static func decompress(length: Int, resetValue: Int, getNextValue: (Int) -> Int) -> String? {
        var dictionary: [Int: [UInt16]] = [:]
        var enlargeIn = 4
        var dictSize = 4
        var numBits = 3
        var w: [UInt16] = []
        var result: [[UInt16]] = []
        var dataVal = getNextValue(0)
        var dataPosition = resetValue
        var dataIndex = 1

        /// Read `count` bits LSB-first out of the stream. Mirrors
        /// the canonical's inlined loop: the position mask halves
        /// each read and reloads the next value when it hits 0.
        func readBits(_ count: Int) -> Int {
            var bits = 0
            let maxpower = 1 << count
            var power = 1
            while power != maxpower {
                let resb = dataVal & dataPosition
                dataPosition >>= 1
                if dataPosition == 0 {
                    dataPosition = resetValue
                    dataVal = getNextValue(dataIndex)
                    dataIndex += 1
                }
                if resb > 0 { bits |= power }
                power <<= 1
            }
            return bits
        }

        // First character: a 2-bit control code (0 = fresh char
        // in 8 bits, 1 = fresh char in 16 bits, 2 = empty).
        let first = readBits(2)
        let firstChar: UInt16
        switch first {
        case 0:
            firstChar = UInt16(readBits(8))
        case 1:
            firstChar = UInt16(readBits(16))
        case 2:
            return ""
        default:
            return nil
        }
        dictionary[3] = [firstChar]
        w = [firstChar]
        result.append([firstChar])

        while true {
            if dataIndex > length { return "" }
            let bits = readBits(numBits)
            let code: Int
            switch bits {
            case 0:
                // Fresh single character in 8 bits: it becomes
                // the next dictionary entry, and the code to
                // look up is that entry's index.
                dictionary[dictSize] = [UInt16(readBits(8))]
                dictSize += 1
                enlargeIn -= 1
                code = dictSize - 1
            case 1:
                // Fresh single character in 16 bits: same.
                dictionary[dictSize] = [UInt16(readBits(16))]
                dictSize += 1
                enlargeIn -= 1
                code = dictSize - 1
            case 2:
                // End-of-stream marker.
                return String(decoding: result.flatMap { $0 }, as: UTF16.self)
            default:
                code = bits
            }
            if enlargeIn == 0 {
                enlargeIn = 1 << numBits
                numBits += 1
            }
            let entry: [UInt16]
            if let known = dictionary[code] {
                entry = known
            } else if code == dictSize {
                // The code being defined right now: w plus its
                // own first character.
                entry = w + [w[0]]
            } else {
                return nil
            }
            result.append(entry)
            // Add w + entry's first character to the dictionary.
            dictionary[dictSize] = w + [entry[0]]
            dictSize += 1
            enlargeIn -= 1
            if enlargeIn == 0 {
                enlargeIn = 1 << numBits
                numBits += 1
            }
            w = entry
        }
    }
}
