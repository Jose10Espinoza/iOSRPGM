import SwiftUI

/// Report an issue: describe it, optionally attach the logs, and
/// send it through the system share sheet. There is no backend,
/// no account, and no server — the sheet says so honestly. The
/// report is a text file in tmp plus the two log files in
/// Documents when the toggle is on. Reuses the existing
/// ShareSheet (ManageSavesView.swift) — never redeclare it
/// (build 77).
struct ReportIssueView: View {
    /// The game the report is about, or nil when sent from Help &
    /// Support with no game in context.
    let game: GameInfo?

    @Environment(\.dismiss) private var dismiss

    @State private var issueText = ""
    @State private var includeLog = true
    @State private var shareURLs: [URL] = []
    @State private var showShare = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let game {
                        LabeledContent("Game", value: game.title)
                    }
                    LabeledContent("Build", value: AppBuildInfo.buildLabel)
                }
                Section {
                    TextEditor(text: $issueText)
                        .frame(minHeight: 140)
                } header: {
                    Text("Describe the issue")
                }
                Section {
                    Toggle("Include debug log", isOn: $includeLog)
                } footer: {
                    Text("Attaches iOSRPGM-debug.log and iOSRPGM-errors.log from Documents, so the report shows what happened.")
                }
                Section {
                    Button("Send") { send() }
                        .frame(maxWidth: .infinity)
                } footer: {
                    Text("This opens the share sheet so you can send the report — by Mail, Messages, or any app you choose. Nothing is uploaded by iOSRPGM itself.")
                }
                if let message {
                    Section {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Report Issue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .sheet(isPresented: $showShare) {
                ShareSheet(urls: shareURLs)
            }
        }
    }

    private func send() {
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        var lines = [
            "iOSRPGM issue report",
            "Build: \(AppBuildInfo.buildLabel)",
            "Date: \(Date())",
        ]
        if let game {
            lines.append("Game: \(game.title) (\(game.folderName))")
        }
        lines.append("")
        lines.append("Issue:")
        let trimmed = issueText.trimmingCharacters(in: .whitespacesAndNewlines)
        lines.append(trimmed.isEmpty ? "(no description given)" : trimmed)
        let report = lines.joined(separator: "\n")
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("iOSRPGM-issue-report-\(stamp).txt")
        do {
            try report.write(to: tmp, atomically: true, encoding: .utf8)
        } catch {
            message = "Couldn't write the report: \(error.localizedDescription)"
            return
        }
        var urls = [tmp]
        if includeLog {
            // Flush queued lines first (build 140: logging is
            // async), so the attached logs hold everything.
            DebugLog.flush()
            if FileManager.default.fileExists(atPath: DebugLog.url.path) {
                urls.append(DebugLog.url)
            }
            if FileManager.default.fileExists(atPath: DebugLog.errorURL.path) {
                urls.append(DebugLog.errorURL)
            }
        }
        shareURLs = urls
        showShare = true
    }
}
