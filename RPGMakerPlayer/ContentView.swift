import SwiftUI

/// App entry point: the library is the whole app. Playing a game is a
/// full-screen cover over it, so quitting a game always returns here.
struct ContentView: View {
    @StateObject private var library = GameLibrary()

    var body: some View {
        LibraryView(library: library)
    }
}
