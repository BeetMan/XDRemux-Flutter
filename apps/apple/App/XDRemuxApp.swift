import SwiftUI

@main
struct XDRemuxApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        #if os(macOS)
        // Wide enough for the split view's two-column detail (800pt) next to
        // the sidebar, so a new window does not open in the stacked layout;
        // tall enough for the tallest sheet (the round-trip flow, 800pt).
        .defaultSize(width: 1280, height: 880)
        #endif
    }
}
