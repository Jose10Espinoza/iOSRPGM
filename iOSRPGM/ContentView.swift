import SwiftUI

/// App entry point: the library is the whole app. Playing a game is a
/// full-screen cover over it, so quitting a game always returns here.
struct ContentView: View {
    @StateObject private var library = GameLibrary()
    @StateObject private var settings = AppSettings.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        LibraryView(library: library)
            .environmentObject(settings)
            // Build 102: Dark / Light / System. The old Bool
            // could only force Dark or follow the system.
            .preferredColorScheme(settings.appearance.colorScheme)
            // Folders can be added or removed in the Files app while
            // this app is backgrounded, so re-scan every time it comes
            // back to the foreground — not just on first appear.
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    library.ensureDocuments()
                    library.refresh()
                }
            }
    }
}
