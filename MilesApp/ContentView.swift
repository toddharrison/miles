import MilesCore
import SwiftUI

struct ContentView: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow
    /// The window's undo manager: Miles registers each change to files with it, so ⌘Z takes the last one back (ADR 0023).
    @Environment(\.undoManager) private var undoManager
    @State private var showingAsk = false
    @State private var showingInspector = true
    @State private var showingTags = false
    @State private var showingDuplicates = false
    @State private var showingOperations = false
    @State private var showingErrors = false
    @State private var managedRootID: Int64?
    @State private var showingMoveRename = false
    @State private var showingSaveSearch = false
    @State private var savedName = ""

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 180, ideal: 220)
        } detail: {
            detail
        }
        .frame(minWidth: 760, minHeight: 480)
        .onAppear { model.undoManager = undoManager }
        .onChange(of: undoManager) { _, manager in model.undoManager = manager }
        .animation(.default, value: model.notice)
        .sheet(isPresented: $showingAsk) { AskView(model: model) }
        .sheet(isPresented: $showingDuplicates) {
            if let library = model.library { DuplicatesView(model: model, library: library) { showingDuplicates = false } }
        }
        .sheet(isPresented: $showingErrors) {
            if let library = model.library { ErrorsView(model: model, library: library) { showingErrors = false } }
        }
        .sheet(isPresented: $showingOperations) {
            if let library = model.library { OperationsView(model: model, library: library) { showingOperations = false } }
        }
        .sheet(item: Binding(get: { managedRootID.map(RootSheetID.init) }, set: { managedRootID = $0?.id })) { item in
            ManagedRootSheet(model: model, rootID: item.id) { managedRootID = nil }
        }
        .sheet(item: $model.pendingPreview) { preview in
            ChangePreviewSheet(preview: preview) { result in
                model.pendingPreview = nil
                model.finished(result)
            }
        }
        .sheet(isPresented: $showingMoveRename) {
            MoveRenameSheet(model: model, files: model.selectedFiles) { showingMoveRename = false }
        }
        .alert("Something went wrong", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .confirmationDialog("Delete \(model.pendingLibraryDeletion?.name ?? "library")?",
                            isPresented: Binding(get: { model.pendingLibraryDeletion != nil }, set: { if !$0 { model.pendingLibraryDeletion = nil } }),
                            titleVisibility: .visible, presenting: model.pendingLibraryDeletion) { record in
            Button("Move Library Folder to Trash", role: .destructive) { model.deleteLibrary(record, moveFolderToTrash: true) }
            Button("Remove from List Only") { model.deleteLibrary(record, moveFolderToTrash: false) }
            Button("Cancel", role: .cancel) { model.pendingLibraryDeletion = nil }
        } message: { _ in
            Text("Your indexed files are never touched. The library folder holds Miles' index, tags, saved searches and backups. Moving it to the Trash loses them unless you put the folder back. Removing it from the list keeps the folder.")
        }
        .alert("Miles cannot read some folders", isPresented: Binding(get: { model.accessProblemRootID != nil }, set: { if !$0 { model.accessProblemRootID = nil } })) {
            Button("Open Privacy & Security") { model.openFullDiskAccessSettings(); model.accessProblemRootID = nil }
            Button("OK", role: .cancel) { model.accessProblemRootID = nil }
        } message: {
            Text(accessProblemMessage)
        }
        .alert("Library is open elsewhere", isPresented: Binding(get: { model.pendingTakeOver != nil }, set: { if !$0 { model.pendingTakeOver = nil } })) {
            Button("Take Over", role: .destructive) { model.confirmTakeOver() }
            Button("Cancel", role: .cancel) { model.pendingTakeOver = nil }
        } message: {
            Text("Only take over if you are sure no other Mac or copy of Miles has this library open. Two openers at once can corrupt it. A crash on another Mac leaves this lock behind.")
        }
        .alert("Download files to build thumbnails?", isPresented: Binding(get: { model.pendingFetch != nil }, set: { if !$0 { model.pendingFetch = nil } })) {
            Button("Download") { model.approvePendingFetch() }
            Button("Not Now", role: .cancel) { model.pendingFetch = nil }
        } message: {
            if let plan = model.pendingFetch {
                Text("\(plan.fileCount) iCloud files (\(ByteCountFormatter.string(fromByteCount: plan.totalBytes, countStyle: .file))) would be downloaded once, then left for macOS to evict. This uses bandwidth and disk space.")
            }
        }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        List(selection: sidebarSelection) {
            Section("Library") {
                libraryMenu
            }
            Section("Folders") {
                Label("All files", systemImage: "photo.on.rectangle")
                    .tag(SidebarItem.all)
                ForEach(model.roots) { root in
                    rootRow(root)
                }
            }
            if !model.savedSearches.isEmpty {
                Section("Saved Searches") {
                    ForEach(model.savedSearches, id: \.id) { saved in
                        Label(saved.name, systemImage: "magnifyingglass")
                            .tag(SidebarItem.saved(saved.id))
                            .help(saved.query)
                            .contextMenu { Button("Delete Saved Search", role: .destructive) { model.deleteSavedSearch(saved) } }
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem {
                Button("Add Folder", systemImage: "plus") { model.addRoot() }
                    .disabled(model.library == nil)
                    .help("Index a folder in place. Miles never moves or changes its files")
            }
        }
    }

    private var accessProblemMessage: String {
        guard let id = model.accessProblemRootID, let root = model.roots.first(where: { $0.id == id }),
              let folders = model.unreadableFolders[id] else { return "" }
        let shown = folders.prefix(8).map { $0.isEmpty ? "(the folder itself)" : $0 }.joined(separator: "\n")
        let more = folders.count > 8 ? "\nand \(folders.count - 8) more" : ""
        return "In \(rootName(root)), Miles was not allowed to read:\n\n\(shown)\(more)\n\nTheir files are left in the index as they were. To index them, give Miles Full Disk Access in System Settings > Privacy & Security, then scan again."
    }

    private func rootName(_ root: RootRecord) -> String {
        root.location.resolve(fileSystem: model.fileSystem).map { ($0 as NSString).lastPathComponent } ?? "Drive not mounted"
    }

    /// A root with its folder tree under it. Selecting the root shows just that root; each folder's checkbox
    /// shows or hides it in the grid and in search (view only, ADR 0017).
    @ViewBuilder private func rootRow(_ root: RootRecord) -> some View {
        let node = model.folderTree.first { $0.ref.rootID == root.id }
        let label = HStack(spacing: 6) {
            if let node { FolderCheckbox(model: model, node: node) }
            Label(rootName(root), systemImage: "folder")
            if let unreadable = model.unreadableFolders[root.id] {
                Spacer(minLength: 4)
                Button { model.accessProblemRootID = root.id } label: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                }
                .buttonStyle(.borderless)
                .help("Miles could not read \(unreadable.count == 1 ? "1 folder" : "\(unreadable.count) folders") here. Click for details")
            }
        }
        .contextMenu { rootMenu(root) }
        if let node, !node.children.isEmpty {
            DisclosureGroup {
                ForEach(node.children) { FolderTreeRow(model: model, node: $0) }
            } label: { label.tag(SidebarItem.root(root.id)) }
        } else {
            label.tag(SidebarItem.root(root.id))
        }
    }

    @ViewBuilder private func rootMenu(_ root: RootRecord) -> some View {
        Toggle("Fetch iCloud files once for thumbnails", isOn: Binding(
            get: { root.fetchOnce }, set: { model.setFetchOnce($0, root: root.id) }))
        Toggle("Include hidden folders and the home Library", isOn: Binding(
            get: { root.includeHidden }, set: { model.setIncludeHidden($0, root: root.id) }))
        Toggle("Use the on-device language model on images and text (off by default)", isOn: Binding(
            get: { !root.layer4Kinds.isEmpty }, set: { model.setLayer4($0, root: root.id) }))
        Menu("Accept AI suggestions automatically") {
            Button("Never (review every suggestion)") { model.setAutoAccept(nil, root: root.id) }
            ForEach([0.95, 0.9, 0.8], id: \.self) { value in
                Button("At or above \(Int(value * 100))%") { model.setAutoAccept(value, root: root.id) }
            }
        }
        Button(root.isManaged ? "Managed Folder Settings…" : "Managed Mode…") { managedRootID = root.id }
        if model.unreadableFolders[root.id] != nil {
            Button("Folders Miles Cannot Read…") { model.accessProblemRootID = root.id }
        }
        Divider()
        Button("Stop Indexing This Folder", role: .destructive) { model.removeRoot(root.id) }
    }

    private struct RootSheetID: Identifiable { let id: Int64 }

    enum SidebarItem: Hashable { case all, root(Int64), folder(FolderRef), saved(Int64) }

    private var sidebarSelection: Binding<SidebarItem?> {
        Binding {
            if let saved = model.activeSaved { return .saved(saved.id) }
            if let id = model.selectedRootID, let path = model.selectedFolderPath { return .folder(FolderRef(rootID: id, path: path)) }
            return model.selectedRootID.map { .root($0) } ?? .all
        } set: { item in
            switch item {
            case .saved(let id): if let saved = model.savedSearches.first(where: { $0.id == id }) { model.run(saved) }
            case .root(let id): model.selectRoot(id)
            case .folder(let ref): model.selectFolder(ref)
            case .all, nil: model.selectRoot(nil)
            }
        }
    }

    private var libraryMenu: some View {
        Menu {
            ForEach(model.libraries) { record in
                Button(record.name) { model.openLibrary(record.id) }
            }
            if !model.libraries.isEmpty { Divider() }
            Button("New Library…") { model.createLibrary() }
            if !model.libraries.isEmpty {
                Menu("Delete Library") {
                    ForEach(model.libraries) { record in
                        Button(record.name) { model.pendingLibraryDeletion = record }
                    }
                }
            }
        } label: {
            Label(model.libraryName ?? "Choose a library", systemImage: "books.vertical")
        }
        .menuStyle(.borderlessButton)
        .help("Switch library, create a new one, or delete one")
    }

    // MARK: Detail

    @ViewBuilder private var detail: some View {
        if model.library == nil, let unavailable = model.unavailable {
            ContentUnavailableView {
                Label("\(unavailable.libraryName) is unavailable", systemImage: unavailable.availability == .driveNotMounted ? "externaldrive.badge.xmark" : "exclamationmark.triangle")
            } description: {
                Text(unavailable.availability.message(libraryName: unavailable.libraryName))
            } actions: {
                if case .newerSchema = unavailable.availability {} else {
                    Button("Try Again") { model.retryWanted() }
                }
            }
        } else if model.library == nil {
            ContentUnavailableView {
                Label("No library open", systemImage: "books.vertical")
            } description: {
                Text("A library holds Miles' index and tags. Your files stay where they are.")
            } actions: {
                Button("New Library…") { model.createLibrary() }
            }
        } else if model.roots.isEmpty {
            ContentUnavailableView {
                Label("No folders yet", systemImage: "folder.badge.plus")
            } description: {
                Text("Add a folder to index it in place. Miles never moves or changes your files.")
            } actions: {
                Button("Add Folder…") { model.addRoot() }
            }
        } else {
            VStack(spacing: 0) {
                if let error = model.queryError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red).font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.red.opacity(0.08))
                        .textSelection(.enabled)
                    Divider()
                }
                ThumbnailGrid(files: model.files, generation: model.thumbnailGeneration,
                              thumbnailPath: { model.thumbnailPath(for: $0) }, ensureThumbnail: { await model.ensureThumbnail($0) },
                              selection: model.selectedFileIDs, onSelect: { model.selectedFileIDs = $0 },
                              onOpen: { model.open($0) }, onOpenSelection: { model.openSelection() },
                              onReveal: { model.revealSelection() }, onTrash: { model.trashSelection() }, onQuickLook: { model.quickLookSelection() })
                if let notice = model.notice { noticeBar(notice) }
                Divider()
                statusBar
            }
            .searchable(text: $model.query, prompt: "Search: cat or dog, \"text\", type:image, size:>5mb")
            .searchSuggestions {
                ForEach(QueryCompletion.suggestions(for: model.query, tags: model.allTags), id: \.self) { completion in
                    Text(completion).searchCompletion(completion)
                }
                ForEach(model.searchHistory.filter { model.query.isEmpty || ($0.localizedCaseInsensitiveContains(model.query) && $0 != model.query) }, id: \.self) { past in
                    Label(past, systemImage: "clock").searchCompletion(past)
                }
            }
            .onSubmit(of: .search) { model.refresh() }
            .inspector(isPresented: $showingInspector) { InspectorView(model: model) }
            .alert("Save Search", isPresented: $showingSaveSearch) {
                TextField("Name", text: $savedName)
                Button("Save") { model.saveCurrentSearch(named: savedName) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Saves \"\(model.query)\". It runs again with whatever matches then, including later tag changes.")
            }
            .toolbar {
                ToolbarItemGroup {
                    Button("Open", systemImage: "arrow.up.forward.app") { model.openSelection() }
                        .keyboardShortcut("o").disabled(model.selectedFileIDs.isEmpty)
                        .help("Open the selected files (⌘O). An iCloud file is downloaded first")
                    Button("Reveal in Finder", systemImage: "folder") { model.revealSelection() }
                        .keyboardShortcut("r", modifiers: [.command, .shift]).disabled(model.selectedFileIDs.isEmpty)
                        .help("Show the selected files in Finder (⇧⌘R)")
                    Button("Move to Trash", systemImage: "trash") { model.trashSelection() }
                        .keyboardShortcut(.delete, modifiers: .command).disabled(model.selectedFileIDs.isEmpty)
                        .help("Move the selected files to the Trash (⌘Delete). Up to 20 go at once, with Undo (⌘Z); more, or any Miles must skip, show a preview first")
                    Button("Rotate Left", systemImage: "rotate.left") { model.rotateSelection(quarterTurnsClockwise: -1) }
                        .keyboardShortcut("l", modifiers: [.command, .option]).disabled(model.selectedFileIDs.isEmpty)
                        .help("Rotate the selected images left on disk (⌥⌘L). Up to 20 turn at once, with Undo (⌘Z); more show a preview first")
                    Button("Rotate Right", systemImage: "rotate.right") { model.rotateSelection(quarterTurnsClockwise: 1) }
                        .keyboardShortcut("r", modifiers: [.command, .option]).disabled(model.selectedFileIDs.isEmpty)
                        .help("Rotate the selected images right on disk (⌥⌘R). Up to 20 turn at once, with Undo (⌘Z); more show a preview first")
                    Button("Analyze Again", systemImage: "wand.and.sparkles") { model.reanalyzeSelection() }
                        .disabled(model.selectedFileIDs.isEmpty)
                        .help("Run tags and AI on the selected files again. New suggestions replace pending ones; your tags and choices stay")
                    Button("Quick Look", systemImage: "eye") { model.quickLookSelection() }
                        .keyboardShortcut("y").disabled(model.selectedFileIDs.isEmpty)
                        .help("Preview the selected files (Space or ⌘Y). Files not downloaded from iCloud are skipped")
                }
                ToolbarItemGroup {
                    Button("Rename or Move", systemImage: "folder.badge.gearshape") { showingMoveRename = true }
                        .disabled(!model.selectionIsManaged)
                        .help("Rename or move the selected files. Only in managed folders; you see a preview first")
                    Button("Duplicates", systemImage: "square.on.square") { showingDuplicates = true }
                        .help("Find exact and similar copies, and choose what happens to them")
                    Button("Operations", systemImage: "clock.arrow.circlepath") { showingOperations = true }
                        .help("Changes Miles made to your files, with undo, and originals waiting in the holdback")
                }
                ToolbarItem {
                    Button("Save Search", systemImage: "bookmark") { savedName = ""; showingSaveSearch = true }
                        .disabled(model.query.trimmingCharacters(in: .whitespaces).isEmpty || model.queryError != nil)
                        .help("Save the current search under a name, in the sidebar")
                }
                ToolbarItem {
                    Button("Browse Tags", systemImage: "tag") { showingTags = true }
                        .help("List every tag with its file count; click one to search for it")
                        .popover(isPresented: $showingTags) { TagBrowserView(model: model, isPresented: $showingTags) }
                }
                ToolbarItem {
                    Button("Inspector", systemImage: "sidebar.trailing") { showingInspector.toggle() }
                        .help("Show or hide the tag inspector")
                }
                ToolbarItem {
                    Button("Ask in Plain Language", systemImage: "sparkles") { showingAsk = true }
                        .help("Describe what you want in words; the on-device model writes the search for you to check")
                }
                ToolbarItem {
                    Button("Review \(model.suggestionCount) Suggestions", systemImage: "checklist") { openWindow(id: "review") }
                        .badge(model.suggestionCount)
                        .disabled(model.suggestionCount == 0)
                        .help("Accept or reject tags the on-device AI suggested")
                }
                ToolbarItem {
                    Button("Scan Folders", systemImage: "arrow.clockwise") { model.scan() }
                        .disabled(model.status != nil)
                        .help("Look for new, changed and missing files in every folder, then build thumbnails")
                }
            }
        }
    }

    /// The result of the last change to files, with its Undo (ADR 0023). Errors say what failed (UI-18).
    private func noticeBar(_ notice: AppModel.Notice) -> some View {
        HStack(spacing: 8) {
            Image(systemName: notice.isWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(notice.isWarning ? .yellow : .green)
            Text(notice.message).font(.callout).lineLimit(2).textSelection(.enabled)
                .help(notice.help ?? notice.message)
            Spacer()
            if let batch = notice.undoBatch {
                Button("Undo") { model.dismissNotice(); model.undoBatch(batch) }
                    .help("Take this change back (⌘Z)")
            }
            Button { model.dismissNotice() } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless).help("Dismiss")
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.bar)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var statusBar: some View {
        HStack {
            if model.status != nil {
                if let fraction = model.progress {
                    ProgressView(value: fraction).frame(width: 140)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            Text(model.status ?? summary).foregroundStyle(.secondary).font(.callout)
            if model.folderFilter.isActive {
                let folders = model.folderSummary
                Button("\(folders.shown) of \(folders.total) folders · Show All") { model.showAllFolders() }
                    .buttonStyle(.link).font(.callout)
                    .help("Some folders are unchecked in the sidebar and hidden from the grid and search. Click to show them all")
            }
            Spacer()
            if model.selectedFileIDs.count > 1 {
                Text("\(model.selectedFileIDs.count.formatted()) selected").foregroundStyle(.secondary).font(.callout)
            }
            queueStatus
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    /// Background tagging, AI and duplicate hashing, with pause and resume. A scan runs to completion once started.
    @ViewBuilder private var queueStatus: some View {
        let total = model.waitingJobs.values.reduce(0, +)
        if model.failedJobCount > 0 {
            Button("\(model.failedJobCount.formatted()) failed", systemImage: "exclamationmark.triangle") { showingErrors = true }
                .buttonStyle(.link).font(.callout).foregroundStyle(.orange)
                .help("Background work that failed, and why")
        }
        if total > 0 || model.queuePaused {
            let parts = JobGroup.allCases.compactMap { group in
                model.waitingJobs[group].map { "\($0.formatted()) \(group.rawValue)" }
            }
            Text((model.queuePaused ? "Paused: " : "Working: ") + (parts.isEmpty ? "nothing waiting" : parts.joined(separator: ", ")))
                .foregroundStyle(.secondary).font(.callout)
            if !model.queuePaused, let reason = model.queueWaitReason {
                Text("waiting: \(reason)").foregroundStyle(.orange).font(.callout)
                Button("Run Anyway") { model.runQueueAnyway() }
                    .buttonStyle(.link).font(.callout)
                    .help("Background work waits on battery power, Low Power Mode, a hot or busy Mac. This runs it now")
            } else if !model.queuePaused, let fraction = model.queueProgress {
                ProgressView(value: fraction).frame(width: 100)
                    .help("\(Int(fraction * 100))% of the current batch of background work")
            } else if !model.queuePaused && total > 0 {
                ProgressView().controlSize(.small)
            }
            Button(model.queuePaused ? "Resume" : "Pause", systemImage: model.queuePaused ? "play.fill" : "pause.fill") {
                if model.queuePaused { model.resumeQueue() } else { model.pauseQueue() }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .help(model.queuePaused ? "Resume background work" : "Pause background work")
        }
    }

    private var summary: String {
        let shown = model.files.count
        return shown == model.totalFiles ? "\(shown) files" : "\(shown) of \(model.totalFiles) files"
    }
}

/// A folder checkbox: all, none or mixed (some folders below are unchecked).
private struct FolderCheckbox: View {
    let model: AppModel
    let node: FolderNode

    var body: some View {
        let state = model.folderFilter.state(of: node)
        Button {
            model.toggleFolder(node)
        } label: {
            Image(systemName: state == .on ? "checkmark.square.fill" : state == .mixed ? "minus.square.fill" : "square")
                .foregroundStyle(state == .off ? Color.secondary : Color.accentColor)
        }
        .buttonStyle(.plain)
        .help(state == .on ? "Hide this folder and the ones below it from the grid and search" : "Show this folder and the ones below it")
    }
}

/// A folder below a root: checkbox, name and file count, with its own subfolders under a disclosure triangle.
private struct FolderTreeRow: View {
    let model: AppModel
    let node: FolderNode

    var body: some View {
        if node.children.isEmpty {
            row.tag(ContentView.SidebarItem.folder(node.ref))
        } else {
            DisclosureGroup { ForEach(node.children) { FolderTreeRow(model: model, node: $0) } } label: { row.tag(ContentView.SidebarItem.folder(node.ref)) }
        }
    }

    private var row: some View {
        HStack(spacing: 6) {
            FolderCheckbox(model: model, node: node)
            Label(node.name, systemImage: "folder")
            Spacer(minLength: 4)
            if node.fileCount > 0 { Text(node.fileCount.formatted()).font(.caption).foregroundStyle(.tertiary) }
        }
        .contextMenu {
            Button("Keep as One Item") { model.markFolderAsOneItem(node.ref) }
                .help("Index this folder as one entry you can tag, and stop indexing what is inside it")
        }
    }
}
