import Foundation
import Translation

/// Build 147 — the translation run itself. iOS 18+ ONLY: the whole
/// type is gated with @available(iOS 18, *), and it is only ever
/// referenced from inside an `if #available(iOS 18, *)` branch (the
/// Translate sheet), so the app still compiles and runs on iOS 17
/// with translation simply unavailable there.
///
/// The session comes from SwiftUI's `.translationTask` — the job
/// never creates one. The view calls `session.prepareTranslation()`
/// first (that is what shows the system language-model download
/// sheet when the model isn't installed yet); only then does it
/// call `run(with:session:game:)`.
///
/// Flow: collect all strings -> build the plan (unique translatable
/// segments, deduped globally) -> translate in batches of 100 via
/// `translations(from:)` (responses return in the same order as the
/// requests, so mapping back by index is safe) -> apply per file and
/// write the translated JSON to `data-en/` -> on FULL success set
/// the state to translated and switch the toggle on. On any error or
/// cancellation the run fails and the translation stays disabled —
/// partial files on disk are inert, because the server only serves
/// them when the toggle is on and the state is translated.
///
/// One batch-language caveat (WWDC24 10117): all strings in one
/// batch must be the same language. Games are overwhelmingly one
/// language, batches are per file, and the session auto-detects —
/// a game mixing languages in one file could garble. Documented
/// v1 limit, not a silent assumption.
@available(iOS 18, *)
@MainActor
final class GameTranslationJob: ObservableObject {
    enum Phase {
        case idle
        case preparing
        case translating
        case writing
        case done
        case failed
    }

    /// How many strings per `translations(from:)` call. Large
    /// enough to be efficient, small enough that one failure
    /// doesn't lose much work and progress updates stay live.
    private static let batchSize = 100

    @Published private(set) var phase: Phase = .idle
    /// Segments translated so far.
    @Published private(set) var done = 0
    /// Unique translatable segments in total (from the plan).
    @Published private(set) var total = 0
    /// The file currently being written, for the progress line.
    @Published private(set) var currentFile = ""
    @Published private(set) var statusMessage = ""
    @Published private(set) var errorMessage: String?

    /// The task closure can run more than once if the configuration
    /// is invalidated — a second run while one is in flight (or a
    /// re-run after success) is a no-op.
    private var started = false

    /// Run the whole translation for a game with the session the
    /// view's `.translationTask` provided. Call only after
    /// `prepareTranslation()` — the download sheet must have had
    /// its chance first. Safe to call from the task closure; the
    /// awaits suspend, so the UI stays responsive while the
    /// framework works.
    func run(with session: TranslationSession, game: GameInfo) async {
        guard !started else { return }
        started = true
        errorMessage = nil
        phase = .preparing
        statusMessage = "Counting the text to translate…"
        DebugLog.log("translation game=\"\(game.folderName)\" started")

        // Plan: collect + dedupe. Pure string work over the data
        // files (kilobytes per file) — fast enough to run here.
        let collected = GameTranslationExtractor.collect(from: game.rootURL)
        let plan = GameTranslationExtractor.plan(from: collected)
        total = plan.pieces.count
        guard total > 0 else {
            fail(game: game, message: "No translatable text found in this game — it may already be in English.")
            return
        }
        var state = GameTranslationStore.load(game: game) ?? .empty
        state.status = .translating
        state.detectedLanguage = plan.detectedLanguage
        state.stringCount = plan.pieces.count
        state.fileCount = plan.files.count
        state.translatedStrings = 0
        state.enabled = false
        state.errorMessage = nil
        GameTranslationStore.save(state, for: game)

        // Translate the unique pieces in batches.
        phase = .translating
        var translations: [String: String] = [:]
        translations.reserveCapacity(plan.pieces.count)
        var index = 0
        while index < plan.pieces.count {
            if Task.isCancelled { cancel(game: game, plan: plan); return }
            let end = min(index + Self.batchSize, plan.pieces.count)
            let batch = Array(plan.pieces[index..<end])
            statusMessage = "Translating… \(done) of \(total)"
            do {
                let requests = batch.map { TranslationSession.Request(sourceText: $0) }
                let responses = try await session.translations(from: requests)
                // `translations(from:)` returns responses in the
                // same order as the requests — map back by index.
                for (i, response) in responses.enumerated() {
                    let source = batch[i]
                    let translated = response.targetText
                    // Never blank text out: an empty translation
                    // keeps the original segment.
                    translations[source] = translated.isEmpty ? source : translated
                }
            } catch {
                fail(game: game, message: "Translation failed while translating: \(error.localizedDescription)")
                return
            }
            done = end
            index = end
        }

        // Apply per file and write the translated JSON next to the
        // originals. A file that won't load or won't write fails
        // the run — a partial translation is never enabled.
        phase = .writing
        statusMessage = "Writing the translated files…"
        for file in plan.files {
            if Task.isCancelled { cancel(game: game, plan: plan); return }
            currentFile = file
            guard let json = GameTranslationExtractor.loadMutableJSON(file: file, root: game.rootURL) else {
                fail(game: game, message: "Couldn't read \(file) — the translation was stopped and nothing was switched on.")
                return
            }
            let occurrences = plan.occurrencesByFile[file] ?? []
            var ok = true
            for occurrence in occurrences {
                let translated = GameTranslationExtractor.reassemble(occurrence.text, with: translations)
                if !GameTranslationExtractor.setValue(translated, at: occurrence.path, in: json) {
                    ok = false
                    break
                }
            }
            guard ok else {
                fail(game: game, message: "Couldn't write the translation into \(file) — the translation was stopped and nothing was switched on.")
                return
            }
            let outURL = GameTranslationStore.translationDirectory(for: game)
                .appendingPathComponent(String(file.dropFirst("data/".count)))
            do {
                try GameTranslationExtractor.writeJSON(json, to: outURL)
            } catch {
                fail(game: game, message: "Couldn't save the translated \(file): \(error.localizedDescription)")
                return
            }
        }

        // Full success: mark translated and switch English on.
        var doneState = GameTranslationStore.load(game: game) ?? .empty
        doneState.status = .translated
        doneState.translatedStrings = total
        doneState.translatedAt = Date()
        doneState.enabled = true
        doneState.errorMessage = nil
        GameTranslationStore.save(doneState, for: game)
        phase = .done
        currentFile = ""
        statusMessage = "Done — \(total) lines translated in \(plan.files.count) files."
        DebugLog.log("translation game=\"\(game.folderName)\" done strings=\(total) files=\(plan.files.count) language=\(plan.detectedLanguage ?? "?")")
    }

    /// The language model couldn't be prepared before any
    /// translation ran (the `prepareTranslation()` call in the
    /// task closure). Same shape as a run failure, but nothing was
    /// translated at all — the state goes to failed with the
    /// reason, and the sheet offers a retry. Build 148: the reason
    /// names the actual TranslationError case instead of guessing
    /// a declined download (that guess was wrong on build 147 —
    /// the model was installed and the cause was a nil source),
    /// and the raw error is logged so the log alone identifies it.
    func notePrepareFailed(_ error: Error, game: GameInfo) {
        DebugLog.log("translation prepare error game=\"\(game.folderName)\": \(String(describing: error))")
        fail(game: game, message: "The language model couldn't be prepared: \(Self.prepareFailureReason(error)). Translate again to retry.")
    }

    /// A precise reason for a prepare failure. The framework's
    /// localizedDescription is the generic "Unable to Translate"
    /// for most cases, so match the known TranslationError cases
    /// explicitly; anything else falls back to that description.
    private static func prepareFailureReason(_ error: Error) -> String {
        if TranslationError.unableToIdentifyLanguage ~= error {
            return "the source language couldn't be identified (the translation was started without a known source language)"
        }
        // notInstalled only exists in iOS 26+ — gate it, or the
        // iOS-18 build fails to compile.
        if #available(iOS 26, *) {
            if TranslationError.notInstalled ~= error {
                return "the language model isn't installed — download it in Settings → Apps → Translate → Downloaded Languages, then retry"
            }
        }
        if TranslationError.unsupportedLanguagePairing ~= error {
            return "this language pair isn't supported"
        }
        if TranslationError.unsupportedSourceLanguage ~= error {
            return "the source language isn't supported"
        }
        if TranslationError.unsupportedTargetLanguage ~= error {
            return "English isn't supported as a target language"
        }
        return error.localizedDescription
    }

    /// Ready the job for another attempt after a failure or a
    /// cancellation: clear the started guard and the progress, so
    /// the next configuration change runs `run` again from scratch.
    func resetForRetry() {
        started = false
        phase = .idle
        done = 0
        total = 0
        currentFile = ""
        statusMessage = ""
        errorMessage = nil
    }

    /// Record a failure: the state goes back to failed with the
    /// reason, the toggle stays off, and the sheet shows the
    /// error with a retry. Partial files on disk are inert.
    private func fail(game: GameInfo, message: String) {
        errorMessage = message
        phase = .failed
        statusMessage = ""
        var state = GameTranslationStore.load(game: game) ?? .empty
        state.status = .failed
        state.enabled = false
        state.errorMessage = message
        GameTranslationStore.save(state, for: game)
        DebugLog.log("translation game=\"\(game.folderName)\" failed: \(message)")
    }

    /// The sheet was dismissed mid-run (the translationTask was
    /// cancelled). Go back to the scanned state — no complete
    /// translation, toggle off, nothing changed. The user can
    /// translate again; the run restarts from scratch.
    private func cancel(game: GameInfo, plan: GameTranslationExtractor.Plan) {
        phase = .failed
        errorMessage = "Cancelled — nothing was switched on. The originals are untouched; translate again to retry."
        statusMessage = ""
        var state = GameTranslationStore.load(game: game) ?? .empty
        state.status = .scanned
        state.detectedLanguage = plan.detectedLanguage
        state.stringCount = plan.pieces.count
        state.fileCount = plan.files.count
        state.translatedStrings = 0
        state.enabled = false
        state.errorMessage = nil
        GameTranslationStore.save(state, for: game)
        DebugLog.log("translation game=\"\(game.folderName)\" cancelled at \(done)/\(total)")
    }
}
