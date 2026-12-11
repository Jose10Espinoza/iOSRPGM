import SwiftUI

/// Lock Game (build 80): a 6-digit passcode per game. The passcode
/// itself is never stored — GameLockStore keeps only a salted
/// SHA-256 hash in Documents/GameLocks.json (deletable in Files
/// if the passcode is forgotten; there is no in-app recovery).
///
/// The Lock Game screen (long-press menu) sets, changes, or
/// removes the passcode. PasscodeUnlockView is the prompt shown
/// when Play is tapped on a locked game (GameDetailView) — a
/// correct passcode opens the game for that session only; the
/// game stays locked and asks again next time.
struct LockGameView: View {
    let game: GameInfo

    @Environment(\.dismiss) private var dismiss

    /// What the keypad is collecting right now.
    private enum Step {
        /// No keypad — the manage screen (locked or unlocked).
        case manage
        /// Enter the current passcode, then change or remove.
        case verifyCurrent(VerifyPurpose)
        /// Enter a new passcode.
        case setNew
        /// Enter the new passcode a second time.
        case confirmNew
    }

    private enum VerifyPurpose {
        case change
        case remove
    }

    @State private var step: Step = .manage
    @State private var isLocked = false
    @State private var code = ""
    @State private var pendingNew = ""
    @State private var errorMessage: String?
    @State private var notice: String?

    private var accentGrey: Color { Color(red: 0.227, green: 0.227, blue: 0.235) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Text(game.title)
                    .font(.headline)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.top, 8)

                switch step {
                case .manage:
                    manageView
                case .verifyCurrent(let purpose):
                    PasscodeEntryView(
                        title: "Enter current passcode",
                        subtitle: purpose == .change
                            ? "To change the passcode for this game."
                            : "To remove the lock from this game.",
                        errorMessage: errorMessage,
                        code: $code
                    ) { entered in
                        verifyCurrent(entered, purpose: purpose)
                    }
                    Button("Cancel") { step = .manage }
                        .buttonStyle(.bordered)
                case .setNew:
                    PasscodeEntryView(
                        title: "Choose a passcode",
                        subtitle: "6 digits. You'll need it every time you open this game.",
                        errorMessage: errorMessage,
                        code: $code
                    ) { entered in
                        pendingNew = entered
                        code = ""
                        errorMessage = nil
                        step = .confirmNew
                    }
                    Button("Cancel") { step = .manage }
                        .buttonStyle(.bordered)
                case .confirmNew:
                    PasscodeEntryView(
                        title: "Confirm passcode",
                        subtitle: "Enter the same 6 digits again.",
                        errorMessage: errorMessage,
                        code: $code
                    ) { entered in
                        confirmNew(entered)
                    }
                    Button("Cancel") { step = .manage }
                        .buttonStyle(.bordered)
                }

                if let notice {
                    Text(notice)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                Spacer()
            }
            .padding(20)
            .navigationTitle("Lock Game")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                    }
                }
            }
            .onAppear {
                isLocked = GameLockStore.isLocked(game)
            }
        }
    }

    // MARK: - Manage screen

    @ViewBuilder
    private var manageView: some View {
        Image(systemName: isLocked ? "lock.fill" : "lock.open.fill")
            .font(.system(size: 44))
            .foregroundStyle(accentGrey)
            .padding(.top, 12)
        Text(isLocked
             ? "This game is locked. You'll need the passcode every time you open it."
             : "This game is not locked. Set a passcode to ask for it every time you open the game.")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        if isLocked {
            Button("Change passcode") {
                errorMessage = nil
                code = ""
                step = .verifyCurrent(.change)
            }
            .buttonStyle(.borderedProminent)
            .tint(accentGrey)
            Button("Remove lock", role: .destructive) {
                errorMessage = nil
                code = ""
                step = .verifyCurrent(.remove)
            }
            .buttonStyle(.bordered)
        } else {
            Button("Set a passcode") {
                errorMessage = nil
                code = ""
                step = .setNew
            }
            .buttonStyle(.borderedProminent)
            .tint(accentGrey)
        }
        Text("If you forget the passcode, there is no way to recover it from inside the app.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.top, 8)
    }

    // MARK: - Flow

    private func verifyCurrent(_ entered: String, purpose: VerifyPurpose) {
        guard GameLockStore.verify(entered, for: game) else {
            code = ""
            errorMessage = "Wrong passcode — try again."
            return
        }
        errorMessage = nil
        switch purpose {
        case .change:
            code = ""
            step = .setNew
        case .remove:
            GameLockStore.removeLock(for: game)
            isLocked = false
            code = ""
            notice = "Lock removed."
            step = .manage
        }
    }

    private func confirmNew(_ entered: String) {
        guard entered == pendingNew else {
            pendingNew = ""
            code = ""
            errorMessage = "Passcodes don't match — start again."
            step = .setNew
            return
        }
        GameLockStore.setPasscode(entered, for: game)
        isLocked = true
        pendingNew = ""
        code = ""
        errorMessage = nil
        notice = "Passcode set — this game is now locked."
        step = .manage
    }
}

/// The prompt shown when Play is tapped on a locked game
/// (GameDetailView). A correct passcode calls onUnlock; a wrong
/// one shows an error and stays on the prompt. The game stays
/// locked — this unlocks one session only.
struct PasscodeUnlockView: View {
    let game: GameInfo
    var onUnlock: () -> Void
    var onCancel: () -> Void

    @State private var code = ""
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Text(game.title)
                    .font(.headline)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.top, 8)
                PasscodeEntryView(
                    title: "Enter passcode",
                    subtitle: "This game is locked.",
                    errorMessage: errorMessage,
                    code: $code
                ) { entered in
                    if GameLockStore.verify(entered, for: game) {
                        onUnlock()
                    } else {
                        code = ""
                        errorMessage = "Wrong passcode — try again."
                    }
                }
                Button("Cancel") { onCancel() }
                    .buttonStyle(.bordered)
                Spacer()
            }
            .padding(20)
            .navigationTitle("Locked Game")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// A 6-digit entry: six dots plus a numeric keypad (1–9, 0, and
/// a delete key). Calls onComplete once 6 digits are in — after
/// a short beat so the sixth dot visibly fills first. The parent
/// clears `code` (on error) or dismisses (on success); the keypad
/// itself never decides what a code means.
struct PasscodeEntryView: View {
    let title: String
    let subtitle: String?
    let errorMessage: String?
    @Binding var code: String
    var onComplete: (String) -> Void

    var body: some View {
        VStack(spacing: 24) {
            VStack(spacing: 6) {
                Text(title)
                    .font(.title3.weight(.semibold))
                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            HStack(spacing: 14) {
                ForEach(0..<6) { index in
                    Circle()
                        .frame(width: 14, height: 14)
                        .foregroundStyle(index < code.count ? .primary : .quaternary)
                }
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.subheadline)
                    .foregroundStyle(.red)
            }
            PasscodeKeypad(code: $code)
        }
        .onChange(of: code) { _, newValue in
            guard newValue.count == 6 else { return }
            let entered = newValue
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                // The parent clears the code on a wrong entry;
                // only fire if all 6 digits are still there.
                if code.count == 6 { onComplete(entered) }
            }
        }
    }
}

/// The keypad itself: 1–9 in three rows, then blank, 0, delete.
/// Ignores input once 6 digits are in (the entry view is about
/// to call onComplete); the parent clears the code to re-enable.
///
/// The rows are built by a helper, not a nested ForEach with
/// arithmetic — the nested version failed the type-checker
/// ("unable to type-check this expression in reasonable time",
/// same as build 78's LibraryView body).
private struct PasscodeKeypad: View {
    @Binding var code: String

    var body: some View {
        VStack(spacing: 12) {
            keyRow(["1", "2", "3"])
            keyRow(["4", "5", "6"])
            keyRow(["7", "8", "9"])
            HStack(spacing: 20) {
                // Blank slot keeps 0 centred under 8.
                Color.clear.frame(width: 72, height: 72)
                keyButton("0")
                deleteButton
            }
        }
    }

    private func keyRow(_ digits: [String]) -> some View {
        HStack(spacing: 20) {
            ForEach(digits, id: \.self) { digit in
                keyButton(digit)
            }
        }
    }

    private var deleteButton: some View {
        Button {
            if !code.isEmpty { code.removeLast() }
        } label: {
            Image(systemName: "delete.left")
                .font(.title2)
                .frame(width: 72, height: 72)
                .background(.quaternary, in: Circle())
        }
        .buttonStyle(.plain)
    }

    private func keyButton(_ digit: String) -> some View {
        Button {
            guard code.count < 6 else { return }
            code.append(digit)
        } label: {
            Text(digit)
                .font(.title)
                .frame(width: 72, height: 72)
                .background(.quaternary, in: Circle())
        }
        .buttonStyle(.plain)
    }
}
