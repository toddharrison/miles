import SwiftUI
import MilesCore

/// App shell: library picker, folder list, search bar and the thumbnail grid (PLAN.md Step 3).
@main
struct MilesApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
        }
        // A window rather than a sheet, so it can be resized and made full screen to see more tags at once.
        Window("Review Suggestions", id: "review") {
            ReviewQueueView(model: model)
        }
        .defaultSize(width: 1100, height: 760)
    }
}
