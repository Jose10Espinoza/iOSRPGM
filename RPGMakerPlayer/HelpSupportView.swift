import SwiftUI

/// Help & Support: a short FAQ plus a Report Issue button.
/// Reached from the library ⋯ menu (build 81). No account, no
/// server — Report Issue opens the share sheet (see
/// ReportIssueView).
struct HelpSupportView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var showReportIssue = false

    var body: some View {
        NavigationStack {
            List {
                Section("Import a game") {
                    Text("Tap Add Game at the bottom of the library, then Import Archive… for a ZIP, 7z or APK, or Import Folder… for a folder you already extracted. You can also drop a game folder into Games in the Files app.")
                }
                Section("Play a game") {
                    Text("Tap a game to open its detail page, then Play. While playing, the floating ball opens the menu — gamepad, saves, plugins and settings.")
                }
                Section("Saves") {
                    Text("Saves are real files under Documents/Saves/<game>/ — one file per slot, grouped into profiles. Manage Saves on the detail page lists, backs up, imports, shares, and deletes them. Backup All Game Saves in the ⋯ menu zips every game's saves into one file in Documents.")
                }
                Section("Collections") {
                    Text("Group games from the ⋯ menu (New Collection), then filter the library with the chips under the search bar.")
                }
                Section("Mods") {
                    Text("Mods are folders of replacement files in Documents/Mods/<game>/, or global mods per engine. When a game runs, a mod's file is served in place of the game's own file at the same path. The game folder itself is never changed.")
                }
                Section("Lock Game") {
                    Text("A 6-digit passcode per game, set from the long-press menu. A locked game asks for its passcode before it opens.")
                }
                Section("Logs") {
                    Text("The debug log (iOSRPGM-debug.log) and the errors log (iOSRPGM-errors.log) are in Files → iOSRPGM → Documents. There is no in-app log viewer.")
                }
                Section {
                    Button { showReportIssue = true } label: {
                        Label("Report Issue", systemImage: "exclamationmark.bubble")
                    }
                } footer: {
                    Text("Something not working? Send a report with the issue and the logs.")
                }
            }
            .navigationTitle("Help & Support")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $showReportIssue) {
                ReportIssueView(game: nil)
            }
        }
    }
}
