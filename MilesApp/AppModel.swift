import AppKit
import MilesAI
import MilesCore
import Observation

/// App state: the open library, its roots, the current search and the results shown in the grid.
/// All database and filesystem work runs off the main actor; this class only publishes results.
@MainActor @Observable
final class AppModel {
    let fileSystem = RealFileSystem()
    let registry = LibraryRegistry(preferences: UserDefaultsPreferences(UserDefaults(suiteName: "app.miles.Miles") ?? .standard))

    private(set) var library: Library?
    /// Background tagging (layers 1 and 2). Throttled; waits on battery power or a busy Mac (ADR 0003).
    private var jobQueue: JobQueue?
    /// Keeps the index following the disk while the library is open: file events, plus a full pass at open and
    /// every few hours (IDX-5). Every scan, including the Scan button's, runs on its queue, one at a time.
    private var indexer: IndexCoordinator?
    /// A background scan changed the index; the grid and sidebar reload shortly, once for a burst of changes.
    private var indexRefreshScheduled = false
    private var indexContentChanged = false
    // MARK: Main window (UI-13 to UI-17)

    /// Work that replaces the grid in the main window, chosen in the sidebar (UI-13). Nil shows the files.
    enum Workspace: Hashable { case review, duplicates, problems, history }
    var workspace: Workspace?
    /// The duplicates being gone through, kept while the library is open so decisions survive looking elsewhere (UI-6).
    private(set) var duplicates: DuplicatesModel?
    // What the menu bar commands show or hide (UI-14, UI-15).
    var showingInspector = true
    var showingAsk = false
    var showingSaveSearch = false
    var showingMoveRename = false
    var showingTags = false
    /// The grid's thumbnail side in points (UI-17). Remembered on this Mac only, as a viewing preference.
    var thumbnailSize: Double = AppModel.storedThumbnailSize {
        didSet { UserDefaults(suiteName: "app.miles.Miles")?.set(thumbnailSize, forKey: "thumbnailSize") }
    }
    static let thumbnailSizes: ClosedRange<Double> = 64...256
    private static var storedThumbnailSize: Double {
        let stored = UserDefaults(suiteName: "app.miles.Miles")?.double(forKey: "thumbnailSize") ?? 0
        return stored == 0 ? 138 : min(max(stored, thumbnailSizes.lowerBound), thumbnailSizes.upperBound)
    }
    func resizeThumbnails(by step: Double) {
        thumbnailSize = min(max(thumbnailSize + step, Self.thumbnailSizes.lowerBound), Self.thumbnailSizes.upperBound)
    }
    /// The root the Settings window shows, when a folder's context menu asked for it.
    var settingsRootID: Int64? { didSet { if settingsRootID != nil, oldValue != settingsRootID { settingsTab = .folders } } }
    enum SettingsTab: Hashable { case folders, tags, library }
    var settingsTab = SettingsTab.folders
    /// For the sidebar's Duplicates row and the grid's badges (UI-13, UI-17).
    private(set) var duplicateSummary = DuplicateSummary()
    private(set) var filesWithDuplicates: Set<Int64> = []
    private(set) var filesWithSuggestions: Set<Int64> = []
    /// For the Settings window's Library pane (UI-16).
    private(set) var backups: [BackupInfo] = []
    private(set) var aiStatus: [AIPipeline.Status] = []

    /// The sort the search box asks for; the sort menu reads and writes it as a `sort:` term (UI-17).
    var currentSort: QuerySort? { QueryText.sort(in: query) }

    func setSort(_ sort: QuerySort?) {
        query = QueryText.withSort(query, sort)
        refresh()
    }

    func showWorkspace(_ workspace: Workspace) { self.workspace = workspace }

    private func reloadBadges() {
        guard let library else { return }
        Task {
            let (summary, dups, suggested) = await Task.detached {
                ((try? library.duplicateSummary()) ?? DuplicateSummary(), (try? library.fileIDsWithOpenDuplicates()) ?? [],
                 (try? library.fileIDsWithSuggestions()) ?? [])
            }.value
            guard self.library === library else { return }
            duplicateSummary = summary
            if filesWithDuplicates != dups { filesWithDuplicates = dups }
            if filesWithSuggestions != suggested { filesWithSuggestions = suggested }
        }
    }

    // MARK: Settings (UI-16)

    func reloadBackups() {
        backups = ((try? library?.backups()) ?? []).sorted { $0.createdAt > $1.createdAt }
    }

    func reloadAIStatus() {
        let ai = ai
        Task { aiStatus = await ai.status() }
    }

    func backUpNow() {
        guard let library else { return }
        Task {
            let result = await Task.detached { Result { try library.createBackup(kind: .manual) } }.value
            guard self.library === library else { return }
            switch result {
            case .success: show(Notice(message: "Backed up Miles' data (your files are not part of it)."))
            case .failure(let error): fail("back up Miles' data", error)
            }
            reloadBackups()
        }
    }

    /// Restores Miles' data from a snapshot (ADR 0005). Ends what the current data holds, so the caller confirms first.
    /// The library closes, the snapshot is verified and migrated, the current database is kept as a snapshot, and the
    /// library opens again and is scanned, since the index may differ from the disk.
    func restore(_ backup: BackupInfo) {
        guard let library else { return }
        let id = library.id, directory = library.directory, fs = fileSystem
        closeLibrary()
        Task {
            let result = await Task.detached { Result { try LibraryRestore.restore(snapshotPath: backup.path, toLibraryAt: directory, fileSystem: fs) } }.value
            openLibrary(id)
            switch result {
            case .success(let restored):
                show(Notice(message: "Restored Miles' data from \(backup.createdAt.formatted(date: .abbreviated, time: .shortened))"
                            + (restored.migrated ? " and brought it up to date" : "") + ". The data it replaced is kept as a snapshot. Scanning to match your files."))
                scan()
            case .failure(let error): fail("restore the backup", error)
            }
        }
    }

    /// Adds a library folder that is not in this Mac's list yet, such as a portable library on a drive (LIB-7).
    func addExistingLibrary() {
        let panel = NSOpenPanel()
        panel.title = "Add Existing Library"
        panel.message = "Choose a Miles library folder, for example one on a drive you use with another Mac."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Add"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if let open = library, open.directory == url.path { show(Notice(message: "That library is already open.")); return }
        do {
            let found = try Library.open(at: url.path, fileSystem: fileSystem)
            registry.register(found, name: url.lastPathComponent)
            try found.close()
            libraries = registry.libraries
            library?.skipLibraries(in: registry, fileSystem: fileSystem)
            show(Notice(message: "Added \(url.lastPathComponent). Choose it from the library menu to open it."))
        } catch {
            fail("add the library", error)
        }
    }

    func setExclusions(_ patterns: [String], root id: Int64) {
        do { try library?.setExclusions(patterns, forRoot: id); reloadRoots(); rescan(rootID: id, path: "") }
        catch { fail("change the exclusions", error) }
    }

    func setFolderItemPatterns(_ patterns: [String], root id: Int64) {
        do { try library?.setFolderItemPatterns(patterns, forRoot: id); reloadRoots(); rescan(rootID: id, path: "") }
        catch { fail("change the folders kept as one item", error) }
    }

    /// The file kinds the on-device language model may read in a root; empty turns it off (ADR 0010, AUT-5).
    func setLayer4Kinds(_ kinds: Set<FileKind>, root id: Int64) {
        do {
            try library?.setLayer4Kinds(kinds, forRoot: id)
            reloadRoots()
            if !kinds.isEmpty { queueAIWork() }
        } catch {
            fail("change the language model setting", error)
        }
    }

    /// Runs `change` on the library and reports a failure as `action`. For the Settings window's small edits.
    @discardableResult
    func edit(_ action: String, _ change: (Library) throws -> Void) -> Bool {
        guard let library else { return false }
        do { try change(library); return true }
        catch { fail(action, error); return false }
    }

    /// Folder rules changed: their tags are due again on the files they cover (ADR 0014).
    func rulesChanged() { queueAIWork() }

    /// Per root, the folders the last scans could not read, usually for want of Full Disk Access (P-1).
    private(set) var unreadableFolders: [Int64: [String]] = [:]
    /// A root whose unreadable folders are being shown. Set by the user, or once per root per session when they first appear.
    var accessProblemRootID: Int64?
    private var accessProblemShown: Set<Int64> = []
    /// Looks for new AI suggestions while the background queue works.
    private var suggestionPoll: Task<Void, Never>?
    private(set) var libraryName: String?
    private(set) var libraries: [LibraryRecord] = []
    private(set) var roots: [RootRecord] = []
    private(set) var files: [IndexedFile] = []
    private(set) var totalFiles = 0
    /// Bumped whenever thumbnails may have changed, so the grid drops its in-memory images.
    private(set) var thumbnailGeneration = 0
    private(set) var status: String?
    /// Fraction done (0...1) of the current scan step, or nil when the work has no known total.
    private(set) var progress: Double?
    /// On-device AI providers (ADR 0003, 0015). Which are usable is decided when the queue starts.
    let ai = AIPipeline()
    /// AI suggestions waiting for the user (ADR 0010).
    private(set) var suggestionCount = 0
    private(set) var suggestions: [Suggestion] = []
    var reviewSort = ReviewSort.confidence { didSet { if oldValue != reviewSort { reloadSuggestions() } } }
    /// Namespaces that have pending suggestions, for the review sort menu.
    private(set) var suggestionNamespaces: [String] = []
    /// What the on-device model wrote for the last plain-language search, shown for the user to check before it runs (ADR 0015).
    var translation: QueryTranslation?
    private(set) var translating = false
    /// A fetch-once batch that is large enough to need the user's approval (ADR 0011).
    var pendingFetch: FetchPlan?
    /// A problem to report. It goes to the bar at the bottom of the window, not an alert, since nothing needs
    /// the user to act on it at once (UI-18). Prefer `fail(_:_:)`, which says what failed.
    var errorMessage: String? {
        didSet { if let message = errorMessage { errorMessage = nil; show(Notice(message: message, isWarning: true)) } }
    }

    /// Reports that an action failed, saying which action and why (UI-18).
    func fail(_ action: String, _ error: Error) {
        show(Notice(message: "Could not \(action): \(error.localizedDescription)", isWarning: true))
    }
    /// Why the wanted library is not open (drive not connected, locked, newer schema), shown in place of the grid (ADR 0012).
    private(set) var unavailable: (libraryName: String, availability: LibraryAvailability)?
    /// A lock Miles cannot show to be dead. Opening waits for the user's explicit confirmation.
    var pendingTakeOver: LibraryRecord?
    /// A library the user asked to delete, waiting for them to choose what happens to its folder.
    var pendingLibraryDeletion: LibraryRecord?
    /// The library the user wants open; retried when a drive mounts.
    private var wantedLibraryID: UUID?

    /// The folders under every root, for the sidebar tree. Rebuilt from the index (never from the disk) whenever roots change or a scan ends.
    private(set) var folderTree: [FolderNode] = []
    /// Which folders the grid and search show (ADR 0017). Remembered per library, so the view is as it was left.
    private(set) var folderFilter = FolderFilter()
    var folderSummary: FolderFilter.Summary { folderFilter.summary(of: folderTree) }

    /// A folder inside the selected root whose files (and those below it) the grid shows. Nil shows the whole root.
    private(set) var selectedFolderPath: String?

    var selectedRootID: Int64? { didSet { if oldValue != selectedRootID { if !keepFolder { selectedFolderPath = nil }; refresh() } } }
    private var keepFolder = false
    var query = "" {
        didSet {
            if let saved = activeSaved, saved.query != query { activeSaved = nil }
            // Clearing the box (its x button, or deleting the text) shows everything again without a submit.
            if query.isEmpty, !oldValue.isEmpty { refresh() }
        }
    }
    /// The saved search whose query is in the search box, so the sidebar can highlight it. Editing the text clears it.
    private(set) var activeSaved: SavedSearch?
    private(set) var savedSearches: [SavedSearch] = []
    /// The parser's message for the query in the search box, shown inline. The grid keeps the last good results.
    private(set) var queryError: String?
    private(set) var searchHistory: [String] = UserDefaults(suiteName: "app.miles.Miles")?.stringArray(forKey: "searchHistory") ?? []

    // Selection, tags and the tag browser
    var selectedFileIDs: Set<Int64> = [] {
        didSet {
            guard oldValue != selectedFileIDs else { return }
            loadSelectionTags()
            if quickLook.isShowing { showQuickLookSelection() }  // the open preview follows the selection
        }
    }
    private(set) var selectionTags: [SelectionTag] = []
    /// False when too many files are selected to list their tags one by one.
    private(set) var selectionTagsListed = true
    private(set) var tagBusy = false
    /// Every tag with its file count: the tag browser and autocomplete.
    private(set) var allTags: [TagInfo] = []

    // Background work
    private(set) var waitingJobs: [JobGroup: Int] = [:]
    /// Background jobs that gave up, for the status bar's errors button.
    private(set) var failedJobCount = 0
    /// The most jobs waiting at once since the queue was last empty. Finished jobs are deleted, so this is the
    /// denominator for the queue's progress bar.
    private var queuePeak = 0
    /// How much of the current batch of background work is done, or nil when nothing is waiting.
    var queueProgress: Double? {
        let waiting = waitingJobs.values.reduce(0, +)
        return waiting > 0 && queuePeak > 0 ? 1 - Double(waiting) / Double(queuePeak) : nil
    }
    private(set) var queuePaused = false
    /// Why the queue is waiting on its own (battery, busy Mac), or nil. Shown in the status bar.
    private(set) var queueWaitReason: String?
    /// True once the user chose Run Anyway: the queue ignores battery and load until the library closes.
    private(set) var queueOverride = false
    private let queueConditions = AppQueueConditions()
    private var thumbnailGenerator: ThumbnailGenerator?
    private var statusPoll: Task<Void, Never>?
    let quickLook = QuickLook()

    nonisolated private static let resultLimit = 50_000

    init() {
        pruneDeletedLibraries()
        libraries = registry.libraries
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.closeLibrary() }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.driveMounted() }
        }
        workspace.addObserver(forName: NSWorkspace.willUnmountNotification, object: nil, queue: .main) { [weak self] note in
            let device = note.userInfo?["NSDevicePath"] as? String
            MainActor.assumeIsolated { self?.driveWillUnmount(devicePath: device) }
        }
        workspace.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { try? self?.indexer?.refreshWatches() }
        }
        if let id = registry.defaultLibraryID { openLibrary(id) }
    }

    /// Drops libraries whose folder was deleted or moved by hand: the drive is mounted but no library is there. Only the
    /// registry entry goes. A library on a drive that is not connected stays, since it may come back.
    private func pruneDeletedLibraries() {
        for record in registry.libraries {
            if case .notALibrary = registry.availability(of: record, fileSystem: fileSystem) { registry.unregister(record.id) }
        }
    }

    /// A drive appeared: reopen the wanted library if that is what was missing, and rescan roots that came back.
    private func driveMounted() {
        if library == nil, let id = wantedLibraryID, unavailable?.availability == .driveNotMounted {
            openLibrary(id)
        } else if library != nil {
            reloadRoots()
            // A library on the drive that just appeared is skipped from now on (IDX-8).
            library?.skipLibraries(in: registry, fileSystem: fileSystem)
            try? indexer?.refreshWatches()
            if roots.contains(where: { $0.location.resolve(fileSystem: fileSystem) != nil }) { scan() }
        }
    }

    /// The library's own drive is being ejected: close it first so the database and lock are left clean on the drive.
    private func driveWillUnmount(devicePath: String?) {
        guard let library, let url = devicePath,
              library.directory == url || library.directory.hasPrefix(url + "/") else { return }
        let name = libraryName ?? "Library"
        closeLibrary()
        unavailable = (name, .driveNotMounted)
    }

    // MARK: Libraries

    /// Opens a library, or says why it cannot be. `takeOver` is only passed after the user confirmed a lock.
    func openLibrary(_ id: UUID, takeOver: Bool = false) {
        closeLibrary()
        wantedLibraryID = id
        unavailable = nil
        if let record = registry.libraries.first(where: { $0.id == id }) {
            let availability = registry.availability(of: record, fileSystem: fileSystem)
            if !availability.canOpen && !(takeOver && availability.needsTakeOverConfirmation) {
                unavailable = (record.name, availability)
                libraryName = record.name
                if availability.needsTakeOverConfirmation { pendingTakeOver = record }
                return
            }
        }
        do {
            let opened = try registry.open(id, fileSystem: fileSystem, takeOverLock: takeOver)
            library = opened
            libraryName = registry.libraries.first { $0.id == id }?.name
            try? registry.setDefault(id)
            selectedFolderPath = nil
            selectedRootID = nil
            opened.removeObsoleteThumbnailSizes()
            thumbnailGenerator = ThumbnailGenerator(service: ThumbnailService(library: opened, fileSystem: fileSystem))
            reloadRoots()
            refresh()
            reloadSavedSearches()
            reloadTags()
            runScheduledBackup()
            startJobQueue(for: opened)
            startIndexing(for: opened)
            duplicates = DuplicatesModel(library: opened, fileSystem: fileSystem)
            reloadBackups()
            opened.skipLibraries(in: registry, fileSystem: fileSystem)
        } catch {
            fail("open the library", error)
        }
    }

    /// Takes the daily snapshot of Miles' own data when one is due (ADR 0005). A failed backup is shown, not swallowed.
    private func runScheduledBackup() {
        guard let library else { return }
        Task {
            let error = await Task.detached { () -> String? in
                do { _ = try library.runScheduledBackupIfDue(); return nil }
                catch { return "Backup failed: \(error.localizedDescription)" }
            }.value
            if let error, self.library === library { errorMessage = error }
        }
    }

    func createLibrary() {
        let panel = NSSavePanel()
        panel.title = "New Miles Library"
        panel.message = "Choose where to keep the library folder. It must be on a local disk, not in iCloud."
        panel.nameFieldStringValue = "Miles Library"
        panel.prompt = "Create"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        closeLibrary()
        do {
            let created = try Library.create(at: url.path, fileSystem: fileSystem)
            registry.register(created, name: url.lastPathComponent)
            try? registry.setDefault(created.id)
            library = created
            thumbnailGenerator = ThumbnailGenerator(service: ThumbnailService(library: created, fileSystem: fileSystem))
            libraryName = url.lastPathComponent
            libraries = registry.libraries
            selectedRootID = nil
            reloadRoots()
            refresh()
            reloadSavedSearches()
            reloadTags()
            startJobQueue(for: created)
            startIndexing(for: created)
            duplicates = DuplicatesModel(library: created, fileSystem: fileSystem)
            reloadBackups()
            created.skipLibraries(in: registry, fileSystem: fileSystem)
        } catch {
            fail("create the library", error)
        }
    }

    /// Queues whatever tagging is due, then works through it in the background.
    private func startJobQueue(for library: Library) {
        let fs = fileSystem
        let ai = ai
        Task {
            // Only layers with a usable provider get handlers and jobs; layer 4 also needs a root that turned it on.
            let handlers = await ai.allHandlers(library: library, fileSystem: fs)
            let versions = await ai.layerVersions()
            guard self.library === library else { return }
            let queue = JobQueue(library: library, handlers: handlers, conditions: queueConditions)
            jobQueue = queue
            queuePaused = false
            Task.detached {
                _ = try? library.recoverInterruptedOperations(fileSystem: fs)
                // Originals past the retention the user set go to the Trash. Only Miles' own holdback copies are touched.
                _ = try? library.releaseExpiredHoldbacks(fileSystem: fs)
                _ = try? library.enqueueDueJobs(ai: versions)
                queue.start()
            }
        }
        reloadSuggestions()
        statusPoll?.cancel()
        statusPoll = Task { [weak self] in
            while !Task.isCancelled {
                await self?.reloadWaitingJobs()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        suggestionPoll?.cancel()
        suggestionPoll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                self?.reloadSuggestions()
            }
        }
    }

    /// Watches every root and reconciles them all once now, in the background, to catch what changed while
    /// Miles was closed. A scan that changed something queues the work it makes due and reloads the views.
    private func startIndexing(for library: Library) {
        let coordinator = IndexCoordinator(library: library, fileSystem: fileSystem, source: FSEventsChangeSource())
        coordinator.onScan = { [weak self] rootID, result in
            Task { @MainActor in self?.indexScanned(rootID: rootID, result: result, in: library) }
        }
        do { try coordinator.start() }
        catch { errorMessage = "Miles cannot watch your folders for changes: \(error.localizedDescription). Use Scan to update the index." }
        indexer = coordinator
    }

    private func indexScanned(rootID: Int64, result: ScanResult, in library: Library) {
        guard self.library === library, result.rootAvailable else { return }
        recordUnreadable(rootID: rootID, result: result)
        if result.hasChanges { indexChanged(in: library, contentChanged: result.updated + result.moved > 0) }
    }

    /// A full scan replaces what is known about a root; a subtree scan replaces only what lies under its path.
    private func recordUnreadable(rootID: Int64, result: ScanResult) {
        var list = unreadableFolders[rootID] ?? []
        switch result.scope {
        case .full: list = result.unreadableDirectories
        case .subtree(let path):
            list.removeAll { $0 == path || $0.hasPrefix(path + "/") }
            list = (list + result.unreadableDirectories).sorted()
        }
        let hadNone = unreadableFolders[rootID]?.isEmpty ?? true
        unreadableFolders[rootID] = list.isEmpty ? nil : list
        if hadNone, !list.isEmpty, accessProblemRootID == nil, accessProblemShown.insert(rootID).inserted { accessProblemRootID = rootID }
    }

    /// System Settings, Privacy & Security, Full Disk Access.
    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") { NSWorkspace.shared.open(url) }
    }

    // MARK: Folders kept as one item (IDX-14)

    /// Keeps a folder as one item: one entry, tagged like a file, its contents no longer indexed. Unmarking it within the
    /// grace period brings its files back with their tags.
    func markFolderAsOneItem(_ ref: FolderRef) {
        guard let library, !ref.path.isEmpty else { return }
        do { try library.markFolderAsOneItem(rootID: ref.rootID, relativePath: ref.path) }
        catch { fail("keep the folder as one item", error); return }
        if let folder = selectedFolderPath, folder == ref.path || folder.hasPrefix(ref.path + "/") { selectRoot(ref.rootID) }
        rescan(rootID: ref.rootID, path: ref.path)
    }

    /// Indexes a marked folder's contents again.
    func unmarkFolderItem(_ file: IndexedFile) {
        guard let library else { return }
        do { try library.unmarkFolderItem(rootID: file.rootID, relativePath: file.relativePath) }
        catch { fail("index the folder's contents again", error); return }
        rescan(rootID: file.rootID, path: file.relativePath)
    }

    /// Scans one path now, through the coordinator. The views reload when its result arrives.
    private func rescan(rootID: Int64, path: String) {
        guard let indexer, let library else { return }
        reloadRoots()
        Task {
            let error = await Task.detached { () -> String? in
                do { try indexer.scanNow(rootID: rootID, scope: .subtree(path)); return nil }
                catch { return error.localizedDescription }
            }.value
            if self.library === library, let error { errorMessage = error }
        }
    }

    private func indexChanged(in library: Library, contentChanged: Bool) {
        guard self.library === library else { return }
        indexContentChanged = indexContentChanged || contentChanged
        guard !indexRefreshScheduled else { return }
        indexRefreshScheduled = true
        Task {
            try? await Task.sleep(for: .seconds(1))
            guard self.library === library else { return }
            indexRefreshScheduled = false
            // The Scan button's own scan reloads everything when it ends.
            guard status == nil else { return }
            if indexContentChanged { thumbnailGeneration += 1 }
            indexContentChanged = false
            reloadRoots()
            reloadTags()
            refresh()
            queueAIWork()
        }
    }

    /// Deletes a library the user chose. Only Miles' own library folder (index, tags, backups) can go, and only to the
    /// Trash. Indexed files are never touched. Anything that fails leaves the library registered.
    func deleteLibrary(_ record: LibraryRecord, moveFolderToTrash: Bool) {
        pendingLibraryDeletion = nil
        let wasOpen = library?.id == record.id || wantedLibraryID == record.id
        if wasOpen {
            closeLibrary()
            wantedLibraryID = nil
            unavailable = nil
            libraryName = nil
        }
        if moveFolderToTrash {
            guard let path = registry.path(of: record, fileSystem: fileSystem) else {
                errorMessage = "\(record.name) is on a drive that is not connected, so its folder cannot be moved to the Trash. Connect the drive, or remove it from the list only."
                return
            }
            do { _ = try fileSystem.trash(at: path) }
            catch {
                errorMessage = "Could not move \(record.name) to the Trash: \(error.localizedDescription)"
                return
            }
        }
        registry.unregister(record.id)
        libraries = registry.libraries
        library?.skipLibraries(in: registry, fileSystem: fileSystem)
        if wasOpen, let next = registry.defaultLibraryID { openLibrary(next) }
    }

    func retryWanted() {
        if let id = wantedLibraryID { openLibrary(id) }
    }

    func confirmTakeOver() {
        guard let record = pendingTakeOver else { return }
        pendingTakeOver = nil
        openLibrary(record.id, takeOver: true)
    }

    func closeLibrary() {
        suggestionPoll?.cancel()
        suggestionPoll = nil
        statusPoll?.cancel()
        statusPoll = nil
        quickLook.close()
        thumbnailGenerator = nil
        // Waits for a scan in progress to stop, so nothing writes to the database after it closes.
        indexer?.stop()
        indexer = nil
        indexRefreshScheduled = false
        indexContentChanged = false
        unreadableFolders = [:]
        if let duplicates { undoManager?.removeAllActions(withTarget: duplicates) }
        duplicates = nil
        workspace = nil
        backups = []
        duplicateSummary = DuplicateSummary()
        filesWithDuplicates = []
        filesWithSuggestions = []
        // Undo entries name batches of this library; another library's journal does not have them.
        undoManager?.removeAllActions(withTarget: self)
        notice = nil
        accessProblemRootID = nil
        accessProblemShown = []
        jobQueue?.stop()
        jobQueue = nil
        try? library?.close()
        library = nil
        roots = []
        folderTree = []
        folderFilter = FolderFilter()
        files = []
        totalFiles = 0
        suggestions = []
        suggestionCount = 0
        translation = nil
        selectedFileIDs = []
        selectionTags = []
        allTags = []
        savedSearches = []
        activeSaved = nil
        queryError = nil
        waitingJobs = [:]
        failedJobCount = 0
        queuePeak = 0
        queuePaused = false
        queueWaitReason = nil
        queueOverride = false
        queueConditions.ignore = false
    }

    // MARK: Roots

    func addRoot() {
        guard let library else { return }
        let panel = NSOpenPanel()
        panel.title = "Add Folder"
        panel.message = "Miles indexes the folder in place. It never moves or changes your files."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Add"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try library.addRoot(at: url.path, fileSystem: fileSystem, registry: registry)
            reloadRoots()
            try? indexer?.refreshWatches()
            scan()
        } catch {
            fail("add the folder", error)
        }
    }

    func removeRoot(_ id: Int64) {
        guard let library else { return }
        do {
            try library.removeRoot(id: id)
            unreadableFolders[id] = nil
            if selectedRootID == id { selectedRootID = nil }
            reloadRoots()
            try? indexer?.refreshWatches()
            refresh()
        } catch {
            fail("stop indexing the folder", error)
        }
    }

    func setFetchOnce(_ enabled: Bool, root id: Int64) {
        do {
            try library?.setFetchOnce(enabled, forRoot: id)
            reloadRoots()
        } catch {
            fail("change fetch-once", error)
        }
    }

    /// Hidden folders and the home Library are skipped unless a root opts in (ADR 0022). Rescans so the change shows at once.
    func setIncludeHidden(_ include: Bool, root id: Int64) {
        do {
            try library?.setIncludeHidden(include, forRoot: id)
            reloadRoots()
            scan()
        } catch {
            fail("change hidden folders", error)
        }
    }

    func setAutoAccept(_ threshold: Double?, root id: Int64) {
        do {
            try library?.setAutoAcceptThreshold(threshold, forRoot: id)
            reloadRoots()
        } catch {
            fail("change auto-accept", error)
        }
    }

    /// Managed mode is per root and opt-in (ADR 0001, 0004).
    func setManaged(_ managed: Bool, root id: Int64) {
        do { try library?.setManaged(managed, forRoot: id); reloadRoots() }
        catch { fail("change managed mode", error) }
    }

    func setStandardizationRule(_ rule: StandardizationRule?, root id: Int64) {
        do { try library?.setStandardizationRule(rule, forRoot: id); reloadRoots() }
        catch { fail("save the standardization rule", error) }
    }

    func setHoldback(days: Int?, releaseImmediately: Bool?, root id: Int64) {
        do { try library?.setHoldback(days: days, releaseImmediately: releaseImmediately, forRoot: id); reloadRoots() }
        catch { fail("change the holdback", error) }
    }

    /// Files were moved, renamed, trashed or re-encoded by an operation: reload everything that shows them.
    func filesChanged() {
        thumbnailGeneration += 1
        reloadRoots()
        reloadTags()
        refresh()
    }

    /// A preview waiting for the user to apply or cancel (rotation). The sheet shows it.
    var pendingPreview: ChangePreview?

    // MARK: Results and Undo (ADR 0023)

    /// What the last change to files did, shown in the bar at the bottom of the window with its Undo.
    struct Notice: Identifiable, Equatable {
        let id = UUID()
        var message: String
        var isWarning = false
        /// The batch the bar's Undo takes back. Nil when there is nothing (left) to undo.
        var undoBatch: String?
        var help: String?
    }
    private(set) var notice: Notice?
    private var noticeExpiry: Task<Void, Never>?
    /// The window's undo manager, so ⌘Z and Edit > Undo take back Miles' last change to files.
    weak var undoManager: UndoManager?

    /// A change to files finished, from a preview sheet or at once. Reports it with Undo and reloads. Nil: cancelled.
    func finished(_ result: ChangePreview.Result?) {
        guard let result else { return }
        let failed = result.failures.count
        var message = result.message
        if failed > 0 { message += " \(ChangePreview.count(failed, "file was", "files were")) not changed." }
        show(Notice(message: message, isWarning: failed > 0, undoBatch: result.undoBatch, help: result.help))
        if let batch = result.undoBatch, let undoManager {
            undoManager.registerUndo(withTarget: self) { model in MainActor.assumeIsolated { model.undoBatch(batch) } }
            undoManager.setActionName(result.actionName)
        }
        if result.changedFiles { filesChanged() }
    }

    /// Takes a batch back at once and says what happened. Undo is the safe direction, so it never asks (UI-4).
    func undoBatch(_ batch: String) {
        guard let library else { return }
        let fs = fileSystem
        Task {
            let result = await Task.detached { Result { try library.undoBatch(batch, fileSystem: fs) } }.value
            guard self.library === library else { return }
            switch result {
            case .success(let undo):
                var message = undo.undone == 0 && undo.stoppedBecause == nil
                    ? "That change was already undone."
                    : "Undid \(ChangePreview.count(undo.undone, "change", "changes"))."
                if let reason = undo.stoppedBecause { message += " Stopped: \(reason)" }
                show(Notice(message: message, isWarning: undo.stoppedBecause != nil))
                if undo.undone > 0 { filesChanged() }
            case .failure(let error):
                show(Notice(message: "Could not undo: \(error.localizedDescription)", isWarning: true))
            }
        }
    }

    func dismissNotice() { notice = nil }

    private func show(_ new: Notice) {
        notice = new
        noticeExpiry?.cancel()
        noticeExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(new.isWarning ? 30 : 12))
            guard !Task.isCancelled, self?.notice?.id == new.id else { return }
            self?.notice = nil
        }
    }

    /// Runs a plan at once when it is small, complete and fully undoable (ADR 0023); otherwise opens the preview sheet.
    private func applyOrPreview(_ preview: ChangePreview, library: Library) {
        guard preview.appliesAtOnce else { pendingPreview = preview; return }
        Task {
            do {
                let result = try await preview.apply()
                if self.library === library { finished(result) }
            } catch {
                if self.library === library { show(Notice(message: error.localizedDescription, isWarning: true)) }
            }
        }
    }

    /// Moves the selected files to the Trash (ADR 0020, 0023): at once with Undo when it is up to 20 files and nothing is
    /// skipped, otherwise after the preview.
    func trashSelection() {
        guard let library, !selectedFileIDs.isEmpty else { return }
        let ids = selectedFiles.map(\.id)
        let fs = fileSystem
        Task {
            let result = await Task.detached { () -> Result<ChangePreview, Error> in
                Result { ChangePreview(trash: try library.planTrash(fileIDs: ids, fileSystem: fs), library: library, fileSystem: fs) }
            }.value
            guard self.library === library else { return }
            switch result {
            case .success(let p): applyOrPreview(p, library: library)
            case .failure(let error): fail("prepare moving the files to the Trash", error)
            }
        }
    }

    /// Turns the selected images on disk: at once with Undo when it is small and the originals are held, otherwise
    /// after the preview (ADR 0018, 0023).
    func rotateSelection(quarterTurnsClockwise turns: Int) {
        guard let library, !selectedFileIDs.isEmpty else { return }
        let ids = selectedFiles.filter { $0.kind == FileKind.image.rawValue }.map(\.id)
        guard !ids.isEmpty else { errorMessage = "Select one or more images to rotate."; return }
        let fs = fileSystem
        Task {
            let result = await Task.detached { () -> Result<ChangePreview, Error> in
                Result {
                    let plan = try library.planRotation(fileIDs: ids, quarterTurnsClockwise: turns, fileSystem: fs, transcoder: ImageIOTranscoder())
                    return ChangePreview(rotation: plan, library: library, fileSystem: fs)
                }
            }.value
            guard self.library === library else { return }
            switch result {
            case .success(let p): applyOrPreview(p, library: library)
            case .failure(let error): fail("prepare the rotation", error)
            }
        }
    }

    /// True when every selected file is in a managed root, so move and rename are allowed.
    var selectionIsManaged: Bool {
        let managed = Set(roots.filter(\.isManaged).map(\.id))
        let chosen = selectedFiles
        return !chosen.isEmpty && chosen.allSatisfy { managed.contains($0.rootID) }
    }

    private func reloadRoots() {
        roots = (try? library?.roots()) ?? []
        libraries = registry.libraries
        folderFilter = (try? library?.folderFilter()) ?? FolderFilter()
        reloadFolderTree()
    }

    private func reloadFolderTree() {
        guard let library else { return }
        Task {
            let tree = await Task.detached { (try? library.folderTree()) ?? [] }.value
            if self.library === library { folderTree = tree }
        }
    }

    /// A click on a folder's checkbox. The choice is saved with the library and the grid is refreshed.
    func toggleFolder(_ node: FolderNode) {
        var updated = folderFilter
        updated.toggle(node)
        applyFolderFilter(updated)
    }

    func showAllFolders() { applyFolderFilter(FolderFilter()) }

    private func applyFolderFilter(_ filter: FolderFilter) {
        guard let library, filter != folderFilter else { return }
        folderFilter = filter
        do { try library.setFolderFilter(filter) } catch { fail("save the folder view", error) }
        refresh()
    }

    // MARK: Scan and thumbnails

    /// Scans every root, builds thumbnails for local images (never downloading), then runs any
    /// opted-in fetch-once roots. Large fetch batches wait for approval in `pendingFetch`.
    func scan() {
        guard let library, let indexer, status == nil else { return }
        status = "Scanning…"
        let fs = fileSystem
        let ids = roots.map(\.id)
        let ai = ai
        progress = nil
        let report: @Sendable (String, Double?) -> Void = { [weak self] text, fraction in
            Task { @MainActor in
                guard let self, self.status != nil else { return }
                self.status = text
                self.progress = fraction
            }
        }
        Task {
            let versions = await ai.layerVersions()
            let outcome = await Task.detached { () -> (pending: FetchPlan?, error: String?) in
                var pending: FetchPlan?
                do {
                    for (n, id) in ids.enumerated() {
                        let folder = ids.count > 1 ? " (folder \(n + 1) of \(ids.count))" : ""
                        report("Scanning\(folder)…", nil)
                        let progress: @Sendable (Int) -> Void = { count in report("Scanning\(folder): \(count.formatted()) files indexed", nil) }
                        // Through the coordinator, so it never runs alongside a background scan of the same root.
                        try indexer.scanNow(rootID: id, progress: progress)
                    }
                    report("Queuing background work…", nil)
                    try library.enqueueDueJobs(ai: versions)
                    let service = ThumbnailService(library: library, fileSystem: fs)
                    for root in try library.roots() where root.fetchOnce {
                        do { _ = try service.fetchOnce(rootID: root.id) }
                        catch let ThumbnailError.needsApproval(plan) { pending = pending ?? plan }
                    }
                    return (pending, nil)
                } catch {
                    return (pending, error.localizedDescription)
                }
            }.value
            guard self.library === library else { return }
            status = nil
            progress = nil
            errorMessage = outcome.error
            pendingFetch = outcome.pending
            thumbnailGeneration += 1
            reloadRoots()
            refresh()
        }
    }

    /// Thumbnails are made only when a cell comes into view; nothing is made in advance.
    /// Makes one file's thumbnail now, for a cell that is on screen. True when a thumbnail file exists afterwards.
    func ensureThumbnail(_ fileID: Int64) async -> Bool {
        guard let generator = thumbnailGenerator else { return false }
        switch await generator.ensure(fileID: fileID) {
        case .generated, .upToDate: return true
        default: return false
        }
    }

    func approvePendingFetch() {
        guard let library, let plan = pendingFetch else { return }
        pendingFetch = nil
        status = "Fetching \(plan.fileCount) files for thumbnails…"
        let fs = fileSystem
        Task {
            let error = await Task.detached { () -> String? in
                do { _ = try ThumbnailService(library: library, fileSystem: fs).fetchOnce(rootID: plan.rootID, approvedCount: plan.fileCount); return nil }
                catch { return error.localizedDescription }
            }.value
            guard self.library === library else { return }
            status = nil
            errorMessage = error
            thumbnailGeneration += 1
        }
    }

    // MARK: AI suggestions and plain-language search

    /// Queues AI work that is due (for example after layer 4 was turned on for a root). The queue picks it up.
    private func queueAIWork() {
        guard let library else { return }
        let ai = ai
        Task {
            let versions = await ai.layerVersions()
            await Task.detached { _ = try? library.enqueueDueJobs(ai: versions) }.value
        }
    }

    /// Runs file tags, folder rules and the AI layers again for the selected files. Pending suggestions are
    /// replaced; user tags and earlier accept/reject choices stay.
    func reanalyzeSelection() {
        guard let library, !selectedFileIDs.isEmpty else { return }
        let ids = Array(selectedFileIDs)
        let ai = ai
        Task {
            let versions = await ai.layerVersions()
            let result = await Task.detached { Result { try library.rerunTagging(fileIDs: ids, ai: versions) } }.value
            guard self.library === library else { return }
            switch result {
            case .success: jobQueue?.start()
            case .failure(let error): fail("analyze the files again", error)
            }
        }
    }

    func reloadSuggestions() {
        guard let library else { return }
        Task {
            let sort = reviewSort
            let result = await Task.detached { () -> ([Suggestion], Int, [String])? in
                guard let list = try? library.reviewQueue(files: sort, fileLimit: 300), let count = try? library.suggestionCount() else { return nil }
                return (list, count, ((try? library.suggestionNamespaces()) ?? []).map(\.name))
            }.value
            guard self.library === library, let (list, count, namespaces) = result else { return }
            suggestions = list
            if suggestionCount != count { suggestionCount = count; reloadBadges() }
            suggestionNamespaces = namespaces
        }
    }

    func decide(_ suggestion: Suggestion, accept: Bool) {
        guard let library else { return }
        do {
            if accept { try library.acceptSuggestion(fileID: suggestion.fileID, tag: suggestion.tag) }
            else { try library.rejectSuggestion(fileID: suggestion.fileID, tag: suggestion.tag) }
            suggestions.removeAll { $0.id == suggestion.id }
            suggestionCount = max(suggestionCount - 1, 0)
            if accept { refresh() }
        } catch {
            fail("save the review decision", error)
            reloadSuggestions()
        }
    }

    /// Accepts or rejects every pending suggestion for one file, after the user looked at it.
    func decideAll(_ list: [Suggestion], accept: Bool) {
        guard let library else { return }
        do {
            for s in list {
                if accept { try library.acceptSuggestion(fileID: s.fileID, tag: s.tag) }
                else { try library.rejectSuggestion(fileID: s.fileID, tag: s.tag) }
            }
            let done = Set(list.map(\.id))
            suggestions.removeAll { done.contains($0.id) }
            suggestionCount = max(suggestionCount - list.count, 0)
            if accept { refresh(); reloadTags() }
        } catch {
            fail("save the review decisions", error)
            reloadSuggestions()
        }
    }

    func acceptAll(minConfidence: Double) {
        do {
            _ = try library?.acceptSuggestions(minConfidence: minConfidence)
            reloadSuggestions()
            refresh()
        } catch {
            fail("accept the suggestions", error)
        }
    }

    /// Asks the on-device model for a query. Nothing runs until the user accepts the query shown (`runTranslation`).
    func translate(_ request: String) {
        guard let library, !request.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        translating = true
        translation = nil
        let ai = ai
        Task {
            let result = await Task.detached { () -> Result<QueryTranslation, Error> in
                do { return .success(try await QueryTranslator(provider: ai.translator).translate(request, in: library)) }
                catch { return .failure(error) }
            }.value
            guard self.library === library else { return }
            translating = false
            switch result {
            case .success(let t): translation = t
            case .failure(let error): fail("write a search from your words", error)
            }
        }
    }

    /// Runs the translated query (as the user may have edited it) in the search box.
    func runTranslation(_ edited: String) {
        query = edited
        translation = nil
        refresh()
    }

    // MARK: Search

    /// Runs the search box text. A malformed query shows its parse error inline; there is no loose-text fallback (ADR 0009).
    func refresh() {
        guard let library else { return }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let rootID = selectedRootID
        let under = selectedFolderPath
        let folders = folderFilter
        Task {
            let result = await Task.detached { () -> Result<([IndexedFile], Int), Error> in
                Result {
                    let found = text.isEmpty
                        ? try library.files(rootID: rootID, folders: folders, underFolder: under, limit: Self.resultLimit)
                        : try library.search(text, folders: folders, limit: Self.resultLimit).filter { (rootID == nil || $0.rootID == rootID) && (under == nil || $0.relativePath.hasPrefix(under! + "/")) }
                    return (found, try library.fileCount())
                }
            }.value
            guard self.library === library, text == query.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            switch result {
            case .success(let (found, total)):
                files = found
                totalFiles = total
                reloadBadges()
                queryError = nil
                let present = Set(found.map(\.id))
                if !selectedFileIDs.isSubset(of: present) { selectedFileIDs.formIntersection(present) }
                if !text.isEmpty { remember(text) }
            case .failure(let error):
                // A query the parser refused is the user's to fix, so it is shown by the search box, not as an alert.
                if error is QueryError { queryError = error.localizedDescription }
                else { fail("search", error) }
            }
        }
    }

    private func remember(_ text: String) {
        guard searchHistory.first != text else { return }
        searchHistory = Array(([text] + searchHistory.filter { $0 != text }).prefix(15))
        UserDefaults(suiteName: "app.miles.Miles")?.set(searchHistory, forKey: "searchHistory")
    }

    // MARK: Saved searches and the tag browser

    func reloadSavedSearches() {
        savedSearches = (try? library?.savedSearches()) ?? []
    }

    func saveCurrentSearch(named name: String) {
        guard let library else { return }
        do {
            activeSaved = try library.saveSearch(name: name, query: query.trimmingCharacters(in: .whitespacesAndNewlines))
            reloadSavedSearches()
        } catch {
            fail("save the search", error)
        }
    }

    func deleteSavedSearch(_ saved: SavedSearch) {
        do {
            try library?.deleteSavedSearch(name: saved.name)
            if activeSaved?.id == saved.id { activeSaved = nil }
            reloadSavedSearches()
        } catch {
            fail("delete the saved search", error)
        }
    }

    /// Runs a saved search from the sidebar. It searches all folders; the stored query may name a root itself.
    func run(_ saved: SavedSearch) {
        workspace = nil
        query = saved.query
        activeSaved = saved
        if selectedRootID != nil { selectedRootID = nil } else { refresh() }
    }

    /// Picks a folder in the sidebar. Leaving a saved search keeps its query in the box for the user to edit.
    func selectRoot(_ id: Int64?) {
        workspace = nil
        let wasSaved = activeSaved != nil
        let wasFolder = selectedFolderPath != nil
        activeSaved = nil
        selectedFolderPath = nil
        if selectedRootID != id { selectedRootID = id } else if wasSaved || wasFolder { refresh() }
    }

    /// Shows one folder and everything below it, like selecting a root does. The checkboxes are untouched.
    func selectFolder(_ ref: FolderRef) {
        workspace = nil
        let wasSaved = activeSaved != nil
        activeSaved = nil
        let path = ref.path.isEmpty ? nil : ref.path
        if path == nil { selectRoot(ref.rootID); return }
        let changed = selectedFolderPath != path || selectedRootID != ref.rootID
        selectedFolderPath = path
        keepFolder = true
        defer { keepFolder = false }
        if selectedRootID != ref.rootID { selectedRootID = ref.rootID } else if changed || wasSaved { refresh() }
    }

    /// Searches for one tag, as the tag browser asks.
    func search(tag: TagName) {
        query = Self.searchText(for: tag)
        if selectedRootID != nil { selectedRootID = nil } else { refresh() }
    }

    static func searchText(for tag: TagName) -> String {
        func quoted(_ v: String) -> String {
            v.contains(where: { $0.isWhitespace || $0 == "(" || $0 == ")" || $0 == "\"" || $0 == ":" })
                ? "\"" + v.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" : v
        }
        return tag.display == tag.value ? quoted(tag.value) : "\(tag.namespace):\(quoted(tag.value))"
    }

    func reloadTags() {
        guard let library else { return }
        Task {
            let tags = await Task.detached { (try? library.allTags()) ?? [] }.value
            guard self.library === library else { return }
            allTags = tags
        }
    }

    // MARK: Tagging selected files

    /// Tags on the selected files, with how many of them carry each one.
    private func loadSelectionTags() {
        guard let library else { return }
        let selected = selectedFileIDs
        guard !selected.isEmpty else { selectionTags = []; selectionTagsListed = true; return }
        guard selected.count <= Self.tagListLimit else { selectionTags = []; selectionTagsListed = false; return }
        selectionTagsListed = true
        Task {
            let result = await Task.detached { () -> [SelectionTag] in
                var merged: [String: SelectionTag] = [:]
                for id in selected {
                    for info in (try? library.tags(forFile: id)) ?? [] {
                        let key = info.name.description
                        if var existing = merged[key] {
                            existing.count += 1
                            if existing.source != info.source { existing.source = "mixed" }
                            merged[key] = existing
                        } else {
                            merged[key] = SelectionTag(name: info.name, count: 1, source: info.source, status: info.status, confidence: info.confidence)
                        }
                    }
                }
                return merged.values.sorted { $0.name.description < $1.name.description }
            }.value
            guard self.library === library, selectedFileIDs == selected else { return }
            selectionTags = result
        }
    }

    nonisolated private static let tagListLimit = 2_000

    func addTag(_ text: String) {
        changeTags { library, id in _ = try library.addTag(text, toFile: id) }
    }

    func removeTag(_ name: TagName) {
        changeTags { library, id in _ = try library.removeTag(name.description, fromFile: id) }
    }

    private func changeTags(_ change: @escaping @Sendable (Library, Int64) throws -> Void) {
        guard let library, !selectedFileIDs.isEmpty, !tagBusy else { return }
        let ids = Array(selectedFileIDs)
        tagBusy = true
        Task {
            let error = await Task.detached { () -> String? in
                do { for id in ids { try change(library, id) }; return nil }
                catch { return error.localizedDescription }
            }.value
            tagBusy = false
            guard self.library === library else { return }
            errorMessage = error
            loadSelectionTags()
            reloadTags()
            refresh()
        }
    }

    // MARK: Background work

    private func reloadWaitingJobs() async {
        guard let library else { return }
        let (counts, failed) = await Task.detached { ((try? library.waitingJobCountsByKind()) ?? [:], (try? library.jobCounts().failed) ?? 0) }.value
        guard self.library === library else { return }
        if failed != failedJobCount { failedJobCount = failed }
        var grouped: [JobGroup: Int] = [:]
        for (kind, n) in counts { grouped[JobGroup(kind), default: 0] += n }
        if grouped != waitingJobs { waitingJobs = grouped }
        let reason = grouped.isEmpty ? nil : queueConditions.lastReason
        if reason != queueWaitReason { queueWaitReason = reason }
        let waiting = grouped.values.reduce(0, +)
        queuePeak = waiting == 0 ? 0 : max(queuePeak, waiting)
    }

    /// Stops the background queue between jobs. Queued work stays in the database; Resume picks it up.
    func pauseQueue() {
        jobQueue?.stop()
        queuePaused = true
    }

    /// Works through the queue even on battery or when the Mac is busy. Reset when the library closes.
    func runQueueAnyway() {
        queueConditions.ignore = true
        queueOverride = true
        queueWaitReason = nil
    }

    func resumeQueue() {
        guard let queue = jobQueue else { return }
        queuePaused = false
        Task.detached { queue.start() }
    }

    // MARK: Files

    func thumbnailPath(for fileID: Int64) -> String {
        library?.thumbnailPath(fileID: fileID, size: .medium) ?? ""
    }

    /// Opens a file on the user's action. An evicted iCloud file is downloaded first (ADR 0011).
    func open(_ file: IndexedFile) {
        guard let library else { return }
        let placeholder = file.icloudStatus == "dataless"
        if placeholder { status = "Downloading \((file.relativePath as NSString).lastPathComponent)…" }
        let fs = fileSystem
        Task {
            let result = await Task.detached { () -> Result<String, Error> in
                Result { try ThumbnailService(library: library, fileSystem: fs).prepareToOpen(fileID: file.id) }
            }.value
            guard self.library === library else { return }
            status = nil
            switch result {
            case .success(let path):
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
                if placeholder { thumbnailGeneration += 1; refresh() }
            case .failure(let error):
                fail("open the file", error)
            }
        }
    }

    /// Where a file is on disk, for previewing. Nil when it cannot be found. Never downloads.
    func localURL(for file: IndexedFile) async -> URL? {
        guard let library else { return nil }
        let fs = fileSystem
        return await Task.detached { (try? library.absolutePath(of: file, fileSystem: fs)).map { URL(fileURLWithPath: $0) } }.value
    }

    /// Downloads one iCloud file because the user asked to preview it (ADR 0011), without opening it in another app.
    func download(_ file: IndexedFile) {
        guard let library else { return }
        status = "Downloading \((file.relativePath as NSString).lastPathComponent)…"
        let fs = fileSystem
        Task {
            let error = await Task.detached { () -> String? in
                do { _ = try ThumbnailService(library: library, fileSystem: fs).prepareToOpen(fileID: file.id); return nil }
                catch { return error.localizedDescription }
            }.value
            guard self.library === library else { return }
            status = nil
            errorMessage = error
            thumbnailGeneration += 1
            refresh()
        }
    }

    /// The selected files, in grid order.
    var selectedFiles: [IndexedFile] { files.filter { selectedFileIDs.contains($0.id) } }

    func openSelection() {
        for file in selectedFiles.prefix(10) { open(file) }
    }

    /// Shows the files in Finder. Revealing never downloads an iCloud file.
    func revealSelection() {
        guard let library else { return }
        let chosen = selectedFiles
        let fs = fileSystem
        Task {
            let urls = await Task.detached { chosen.compactMap { try? library.absolutePath(of: $0, fileSystem: fs) }.map { URL(fileURLWithPath: $0) } }.value
            guard self.library === library else { return }
            if urls.isEmpty { errorMessage = "Miles cannot find these files. Is their drive connected?" }
            else { NSWorkspace.shared.activateFileViewerSelecting(urls) }
        }
    }

    /// Quick Look on the selection. Files that are not downloaded are skipped: previewing must not download (ADR 0011).
    func quickLookSelection() {
        if quickLook.isShowing { quickLook.close(); return }
        showQuickLookSelection(reportUndownloaded: true)
    }

    private func showQuickLookSelection(reportUndownloaded: Bool = false) {
        guard let library else { return }
        let chosen = selectedFiles.prefix(200)
        let fs = fileSystem
        Task {
            let urls = await Task.detached { () -> [URL] in
                chosen.filter { $0.icloudStatus != "dataless" }
                    .compactMap { try? library.absolutePath(of: $0, fileSystem: fs) }
                    .map { URL(fileURLWithPath: $0) }
            }.value
            guard self.library === library else { return }
            if urls.isEmpty {
                if reportUndownloaded, !chosen.isEmpty { errorMessage = "These files are not downloaded. Open one to download it, then preview it." }
            } else {
                quickLook.show(urls)
            }
        }
    }
}

/// A tag on the selected files and how many of them carry it.
struct SelectionTag: Identifiable, Equatable, Sendable {
    var name: TagName
    var count: Int
    var source: String
    var status: String
    var confidence: Double?
    var id: String { name.description }
}

/// What a waiting background job is for, as the status bar says it.
enum JobGroup: String, CaseIterable, Sendable {
    case tagging = "tagging", ai = "AI", duplicates = "duplicate checks", other = "other"

    init(_ kind: JobKind) {
        switch kind {
        case .tagMetadata, .tagPathRules: self = .tagging
        case .tagSystemML, .tagLLM: self = .ai
        case .fingerprint, .hashPartial, .hashFull: self = .duplicates
        default: self = .other
        }
    }
}

/// The queue's throttle (ADR 0003) plus what the status bar needs: the last reason it waited, and the user's override.
final class AppQueueConditions: QueueConditions, @unchecked Sendable {
    private let lock = NSLock()
    private var _ignore = false
    private var _last: String?
    var ignore: Bool { get { lock.withLock { _ignore } } set { lock.withLock { _ignore = newValue; if newValue { _last = nil } } } }
    var lastReason: String? { lock.withLock { _last } }

    func pauseReason() -> String? {
        let reason = ignore ? nil : SystemConditions().pauseReason()
        lock.withLock { _last = reason }
        return reason
    }
}
