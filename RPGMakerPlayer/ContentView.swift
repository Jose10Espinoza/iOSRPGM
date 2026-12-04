import SwiftUI

/// App entry point: the library is the whole app. Playing a game is a
/// full-screen cover over it, so quitting a game always returns here.
struct ContentView: View {
    @StateObject private var library = GameLibrary()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        LibraryView(library: library)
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
