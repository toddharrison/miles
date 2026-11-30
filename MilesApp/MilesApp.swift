import SwiftUI
import MilesCore

/// App shell: one main window (files, review, duplicates, problems and history live there, UI-13), the menu bar
/// (UI-15) and the Settings window (UI-16).
@main
struct MilesApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
        }
        .commands { MilesCommands(model: model) }
        Settings {
            SettingsView(model: model)
        }
    }
}

/// The menu bar. Actions on the selection live here with their shortcuts, rather than in the toolbar (UI-14, UI-15).
/// Undo is the standard Edit > Undo: Miles registers each change to files, and each duplicate decision, with it.
struct MilesCommands: Commands {
    let model: AppModel

    private var noSelection: Bool { model.selectedFileIDs.isEmpty || model.workspace != nil }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Library…") { model.createLibrary() }
            Button("Add Existing Library…") { model.addExistingLibrary() }
            Divider()
            Button("Add Folder…") { model.addRoot() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(model.library == nil)
        }
        CommandGroup(after: .newItem) {
            Divider()
            Button("Open") { model.openSelection() }.keyboardShortcut("o").disabled(noSelection)
            Button("Reveal in Finder") { model.revealSelection() }.keyboardShortcut("r", modifiers: [.command, .shift]).disabled(noSelection)
            Button("Quick Look") { model.quickLookSelection() }.keyboardShortcut("y").disabled(noSelection)
            Divider()
            Button("Rename or Move…") { model.showingMoveRename = true }.disabled(noSelection || !model.selectionIsManaged)
            Button("Move to Trash") { model.trashSelection() }.keyboardShortcut(.delete, modifiers: .command).disabled(noSelection)
            Divider()
            Button("Save Search…") { model.showingSaveSearch = true }
                .keyboardShortcut("s")
                .disabled(model.query.trimmingCharacters(in: .whitespaces).isEmpty || model.queryError != nil)
        }
        CommandGroup(after: .toolbar) {
            Menu("Sort By") {
                Button("Folder Order") { model.setSort(nil) }
                ForEach(ContentView.sortKeys, id: \.self) { key in
                    Button(ContentView.sortName(key)) {
                        model.setSort(QuerySort(key: key, descending: key == .date || key == .created || key == .size))
                    }
                }
            }
            Button("Larger Thumbnails") { model.resizeThumbnails(by: 32) }.keyboardShortcut("+")
            Button("Smaller Thumbnails") { model.resizeThumbnails(by: -32) }.keyboardShortcut("-")
            Button(model.showingInspector ? "Hide Inspector" : "Show Inspector") { model.showingInspector.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .option])
            Button("Browse Tags…") { model.showingTags = true }.keyboardShortcut("t", modifiers: [.command, .shift])
            Button("Ask in Plain Language…") { model.showingAsk = true }.keyboardShortcut("k")
            Divider()
            Button("Files") { model.selectRoot(model.selectedRootID) }.keyboardShortcut("1")
            Button("Review") { model.showWorkspace(.review) }.keyboardShortcut("2").disabled(model.library == nil)
            Button("Duplicates") { model.showWorkspace(.duplicates) }.keyboardShortcut("3").disabled(model.library == nil)
            Button("Problems") { model.showWorkspace(.problems) }.keyboardShortcut("4").disabled(model.library == nil)
            Button("History") { model.showWorkspace(.history) }.keyboardShortcut("5").disabled(model.library == nil)
        }
        CommandMenu("Image") {
            Button("Rotate Left") { model.rotateSelection(quarterTurnsClockwise: -1) }.keyboardShortcut("l", modifiers: [.command, .option]).disabled(noSelection)
            Button("Rotate Right") { model.rotateSelection(quarterTurnsClockwise: 1) }.keyboardShortcut("r", modifiers: [.command, .option]).disabled(noSelection)
            Divider()
            Button("Analyze Again") { model.reanalyzeSelection() }.disabled(noSelection)
        }
        CommandMenu("Library") {
            // Live indexing keeps the index current (IDX-5), so a full scan is a command, not a toolbar button.
            Button("Scan Now") { model.scan() }.keyboardShortcut("r").disabled(model.library == nil || model.status != nil)
            Divider()
            Button("Back Up Now") { model.backUpNow() }.disabled(model.library == nil)
            OpenSettingsButton(title: "Restore…") { model.settingsTab = .library }.disabled(model.library == nil)
        }
    }
}

/// A menu item that opens the Settings window, after setting what it should show.
private struct OpenSettingsButton: View {
    @Environment(\.openSettings) private var openSettings
    let title: String
    let prepare: () -> Void

    var body: some View {
        Button(title) { prepare(); openSettings() }
    }
}
