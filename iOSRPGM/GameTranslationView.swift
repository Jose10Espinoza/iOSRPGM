import SwiftUI
import Translation

/// Build 147 — the Translate sheet, opened from the Translation card
/// in Game Settings.
///
/// The sheet itself is iOS-17-safe: the `.translationTask` modifier
/// (iOS 18+) lives in the gated `TranslateGameSheetContent` below,
/// and on iOS 17 the sheet says plainly that translation needs
/// iOS 18. Nothing here creates a `TranslationSession` — the
/// framework hands one to the task closure.
///
/// Flow: the sheet shows the scan result (how much text, what
/// language it looks like) and the honest limits. Tapping
/// "Translate to English" sets the translation configuration, which
/// starts the task: `prepareTranslation()` first (that is what shows
/// the system language-model download sheet when the model isn't
/// installed yet), then the job runs the batches with live progress.
/// Dismissing the sheet cancels the task — the job records the
/// cancellation and nothing is switched on.
struct TranslateGameSheet: View {
    let game: GameInfo

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if #available(iOS 18, *) {
                    TranslateGameSheetContent(game: game)
                } else {
                    ContentUnavailableView(
                        "Translation needs iOS 18",
                        systemImage: "character.bubble",
                        description: Text("This iPhone is on iOS 17. Import-time translation uses the built-in Translation framework, which needs iOS 18 or later — the game still plays in its original language.")
                    )
                }
            }
            .navigationTitle("Translation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }
}

/// The iOS 18 content: status, progress, and the task that does the
/// work. The whole type is gated, so `TranslationSession` and
/// `.translationTask` are only ever referenced in an iOS 18 context.
@available(iOS 18, *)
private struct TranslateGameSheetContent: View {
    let game: GameInfo

    @StateObject private var job = GameTranslationJob()
    @State private var state: GameTranslationState?
    @State private var configuration: TranslationSession.Configuration?
    @State private var taskStarted = false
    @State private var scanning = false

    private var isRunning: Bool {
        job.phase == .preparing || job.phase == .translating || job.phase == .writing
    }

    private var canTranslate: Bool {
        !isRunning && (state?.status == .scanned && (state?.stringCount ?? 0) > 0
            || state?.status == .failed)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                statusSection
                if isRunning || job.phase == .done || job.phase == .failed {
                    progressSection
                }
                if canTranslate {
                    Button {
                        startTranslation()
                    } label: {
                        Label(state?.status == .failed ? "Try translating again" : "Translate to English",
                              systemImage: "character.bubble")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                if state?.status == .translated {
                    Toggle("Play in English", isOn: Binding(
                        get: { state?.enabled ?? false },
                        set: { newValue in
                            GameTranslationStore.setEnabled(newValue, for: game)
                            state = GameTranslationStore.load(game: game)
                        }
                    ))
                    Text("Takes effect the next time you open the game. Switching it off plays the original text again — instantly, nothing is re-translated.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("How it works: the game's dialogue, choices and database names are translated once, on this iPhone, with the built-in Translation framework — no account, no network once the language model is downloaded. The originals are never touched; the translated files live beside them and this toggle picks which set the game loads.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Honest limits: this is literal machine translation with no glossary, so character and place names and game-specific terms can come out literal or inconsistent. Text baked into images, plugin text and voice lines are not translated. The language model downloads once before the first translation (a few hundred MB, on Wi-Fi) — the download prompt appears when you start. Speed is unmeasured: a small game takes minutes, a big game longer.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(16)
        }
        .translationTask(configuration) { session in
            guard !taskStarted else { return }
            taskStarted = true
            do {
                // The download sheet, when the model isn't installed
                // yet — this call is what makes it appear.
                try await session.prepareTranslation()
            } catch {
                job.notePrepareFailed(error, game: game)
                state = GameTranslationStore.load(game: game)
                return
            }
            await job.run(with: session, game: game)
            state = GameTranslationStore.load(game: game)
        }
        .onAppear { refresh() }
    }

    private var statusSection: some View {
        Group {
            if scanning {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Checking this game for non-English text…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else if let state {
                switch state.status {
                case .notScanned:
                    Text("This game hasn't been checked for non-English text yet.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                case .scanned:
                    if state.stringCount > 0 {
                        Text("This game looks like \(state.detectedLanguage ?? "a non-English language") — \(state.stringCount) lines of text in \(state.fileCount) files.")
                            .font(.subheadline)
                    } else {
                        Text("This game looks like it's already in English — no text to translate.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                case .translating:
                    Text("A translation is in progress.")
                        .font(.subheadline)
                case .translated:
                    Text("Translated to English — \(state.translatedStrings) lines in \(state.fileCount) files\(state.translatedAt.map { " on \($0.formatted(date: .abbreviated, time: .omitted))" } ?? "").")
                        .font(.subheadline)
                case .failed:
                    Text(state.errorMessage ?? "Translation failed.")
                        .font(.subheadline)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    private var progressSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isRunning {
                ProgressView(value: Double(job.done), total: Double(max(job.total, 1)))
                Text(job.statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !job.currentFile.isEmpty {
                    Text(job.currentFile)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text("Keep this sheet open until it finishes — closing it cancels the translation.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if job.phase == .done {
                Label(job.statusMessage, systemImage: "checkmark.circle")
                    .font(.subheadline)
                    .foregroundStyle(.green)
                Text("English is switched on — it applies the next time you open the game.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if job.phase == .failed, let error = job.errorMessage {
                Text(error)
                    .font(.subheadline)
                    .foregroundStyle(.red)
            }
        }
    }

    /// Start (or retry) the translation: reset the job's guard,
    /// then set (or invalidate) the configuration — either one
    /// runs the task closure above. Build 148: the configuration
    /// carries the detected language as a CONCRETE source.
    /// prepareTranslation() cannot auto-detect from a nil source —
    /// it has no sample text and throws unableToIdentifyLanguage —
    /// and the scan already knows the language, so pass it.
    private func startTranslation() {
        job.resetForRetry()
        taskStarted = false
        if configuration != nil {
            configuration?.invalidate()
        } else {
            let sourceID = GameTranslationExtractor.languageIdentifier(for: state?.detectedLanguage)
            if sourceID == nil {
                DebugLog.log("translation: no detected language for \"\(game.folderName)\" — starting with an auto-detect source (prepare may fail)")
            }
            configuration = TranslationSession.Configuration(
                source: sourceID.map { Locale.Language(identifier: $0) },
                target: Locale.Language(identifier: "en"))
        }
    }

    /// Load the stored state; when the game has never been scanned
    /// (imported before build 147, or dropped in by hand), run the
    /// read-only scan now and store it, so the sheet can say what
    /// the game looks like.
    private func refresh() {
        state = GameTranslationStore.load(game: game)
        guard state == nil, !scanning else { return }
        scanning = true
        Task.detached {
            let scan = GameTranslationExtractor.scan(game: game)
            var scanned = GameTranslationState.empty
            scanned.status = .scanned
            scanned.detectedLanguage = scan.detectedLanguage
            scanned.stringCount = scan.stringCount
            scanned.fileCount = scan.fileCount
            GameTranslationStore.save(scanned, for: game)
            DebugLog.log("translation scan game=\"\(game.folderName)\" strings=\(scan.stringCount) files=\(scan.fileCount) language=\(scan.detectedLanguage ?? "none")")
            await MainActor.run {
                state = scanned
                scanning = false
            }
        }
    }
}
