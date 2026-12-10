import Foundation
import CryptoKit

/// Game locks (build 80): a 6-digit passcode per game, stored as a
/// salted SHA-256 hash — never as plaintext. Keyed by game folder
/// name, so the lock survives an Update Game (build 78 keeps the
/// folder name) and a folder-only delete (build 77: saves are kept
/// so a re-import brings them back; the lock comes back with them).
/// A full delete (GameLibrary.deleteCompletely) removes the lock
/// with the game, so a re-imported copy starts unlocked.
///
/// The store is one JSON file in Documents — GameLocks.json — so
/// a forgotten passcode can still be recovered by deleting the
/// file (or the game's entry in it) in the Files app. There is
/// deliberately no in-app recovery: a passcode you can bypass
/// from inside the app is not a lock.
enum GameLockStore {

    // MARK: - Location

    /// Documents/GameLocks.json — visible in Files, deletable
    /// there. Do not move it into the game folder (Update Game
    /// replaces the folder) or into UserDefaults (not deletable
    /// from Files).
    static var locksURL: URL {
        GameLibrary.documentsDirectory.appendingPathComponent("GameLocks.json")
    }

    /// One game's lock: a random salt and the SHA-256 of
    /// salt + passcode, hex-encoded. The salt is per game so
    /// two games with the same passcode hash differently.
    private struct Lock: Codable {
        var salt: String
        var hash: String
    }

    private static func loadLocks() -> [String: Lock] {
        guard let data = try? Data(contentsOf: locksURL),
              let locks = try? JSONDecoder().decode([String: Lock].self, from: data) else {
            return [:]
        }
        return locks
    }

    private static func saveLocks(_ locks: [String: Lock]) {
        do {
            let data = try JSONEncoder().encode(locks)
            try data.write(to: locksURL, options: .atomic)
        } catch {
            DebugLog.log("locks: couldn't save GameLocks.json (\(error.localizedDescription))")
        }
    }

    private static func hash(passcode: String, salt: String) -> String {
        let digest = SHA256.hash(data: Data((salt + passcode).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Public API

    /// Whether this game is locked.
    static func isLocked(_ game: GameInfo) -> Bool {
        loadLocks()[game.folderName] != nil
    }

    /// Set (or replace) the game's passcode. Generates a fresh
    /// random salt each time, so changing a passcode to the same
    /// digits still changes the stored hash.
    static func setPasscode(_ passcode: String, for game: GameInfo) {
        var locks = loadLocks()
        let salt = UUID().uuidString
        locks[game.folderName] = Lock(salt: salt, hash: hash(passcode: passcode, salt: salt))
        saveLocks(locks)
        DebugLog.log("locks: passcode set for “\(game.title)”")
    }

    /// True when the entered passcode matches the stored hash.
    /// False for an unlocked game (there is nothing to match) and
    /// for a wrong passcode — the caller cannot tell which, and
    /// doesn't need to.
    static func verify(_ passcode: String, for game: GameInfo) -> Bool {
        guard let lock = loadLocks()[game.folderName] else { return false }
        return hash(passcode: passcode, salt: lock.salt) == lock.hash
    }

    /// Remove the game's lock. Called when Jose removes the lock
    /// from the Lock Game screen, and by
    /// GameLibrary.deleteCompletely so a deleted game does not
    /// leave a stale lock behind for a later re-import.
    static func removeLock(for game: GameInfo) {
        var locks = loadLocks()
        guard locks.removeValue(forKey: game.folderName) != nil else { return }
        saveLocks(locks)
        DebugLog.log("locks: lock removed for “\(game.title)”")
    }
}
