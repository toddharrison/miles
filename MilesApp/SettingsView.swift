import MilesAI
import MilesCore
import SwiftUI

/// The Settings window (⌘,), where everything that was CLI-only reaches the app (UI-16, APP-2, APP-3): one settings
/// page per folder, the tag vocabulary (folder rules, aliases, implications), and the library's backups and AI.
struct SettingsView: View {
    @Bindable var model: AppModel

    var body: some View {
        TabView(selection: $model.settingsTab) {
            FolderSettings(model: model)
                .tabItem { Label("Folders", systemImage: "folder") }.tag(AppModel.SettingsTab.folders)
            TagSettings(model: model)
                .tabItem { Label("Tags", systemImage: "tag") }.tag(AppModel.SettingsTab.tags)
            LibrarySettings(model: model)
                .tabItem { Label("Library", systemImage: "books.vertical") }.tag(AppModel.SettingsTab.library)
        }
        .frame(width: 760, height: 560)
    }
}

private struct NoLibrary: View {
    var body: some View {
        ContentUnavailableView("No library open", systemImage: "books.vertical",
                               description: Text("Open or create a library in the main window first."))
    }
}

// MARK: Folders (APP-3)

/// Every per-folder setting in one place: what is indexed, iCloud, AI, and changing files.
private struct FolderSettings: View {
    @Bindable var model: AppModel
    @State private var managedRootID: Int64?
    @State private var confirmingRemoval = false

    private var root: RootRecord? { model.roots.first { $0.id == model.settingsRootID } }

    var body: some View {
        if model.library == nil {
            NoLibrary()
        } else {
            HSplitView {
                List(model.roots, selection: $model.settingsRootID) { root in
                    Label(name(root), systemImage: root.isManaged ? "folder.badge.gearshape" : "folder").tag(root.id)
                }
                .frame(minWidth: 180, idealWidth: 200, maxWidth: 260)
                Group {
                    if let root { form(root) }
                    else { ContentUnavailableView("Choose a folder", systemImage: "folder", description: Text("Its settings appear here.")) }
                }
                .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
            }
            .onAppear { if root == nil { model.settingsRootID = model.roots.first?.id } }
            .sheet(item: Binding(get: { managedRootID.map(RootID.init) }, set: { managedRootID = $0?.id })) { item in
                ManagedRootSheet(model: model, rootID: item.id) { managedRootID = nil }
            }
        }
    }

    private struct RootID: Identifiable { let id: Int64 }

    private func form(_ root: RootRecord) -> some View {
        Form {
            Section {
                LabeledContent("Location", value: root.location.resolve(fileSystem: model.fileSystem) ?? "Drive not connected")
            }
            Section("What is indexed") {
                Toggle("Include hidden folders and the home Library", isOn: Binding(get: { root.includeHidden }, set: { model.setIncludeHidden($0, root: root.id) }))
                    .help("Folders whose names start with a dot (.git, .cache) and ~/Library are skipped unless this is on")
                PatternList(title: "Excluded", hint: "A name (node_modules) or a path inside the folder (Raw/Old)", patterns: root.exclusions) {
                    model.setExclusions($0, root: root.id)
                }
                PatternList(title: "Kept as one item", hint: "A name or a path; * and ? match within a name (Games/*)", patterns: root.folderItems) {
                    model.setFolderItemPatterns($0, root: root.id)
                }
            }
            Section("iCloud") {
                Toggle("Download iCloud images once to make their thumbnails", isOn: Binding(get: { root.fetchOnce }, set: { model.setFetchOnce($0, root: root.id) }))
                    .help("Off by default. Large batches ask first")
            }
            Section("On-device AI") {
                ForEach([FileKind.image, FileKind.text], id: \.self) { kind in
                    Toggle("Use the language model on \(kind == .image ? "images" : "text files")", isOn: Binding(
                        get: { root.layer4Kinds.contains(kind) },
                        set: { on in
                            var kinds = root.layer4Kinds
                            if on { kinds.insert(kind) } else { kinds.remove(kind) }
                            model.setLayer4Kinds(kinds, root: root.id)
                        }))
                }
                Picker("Accept suggestions without review", selection: Binding(get: { root.autoAcceptThreshold }, set: { model.setAutoAccept($0, root: root.id) })) {
                    Text("Never").tag(Double?.none)
                    ForEach([0.95, 0.9, 0.8], id: \.self) { Text("At or above \(Int($0 * 100))%").tag(Double?.some($0)) }
                    if let custom = root.autoAcceptThreshold, ![0.95, 0.9, 0.8].contains(custom) {
                        Text("At or above \(Int(custom * 100))%").tag(Double?.some(custom))
                    }
                }
            }
            Section("Changing files") {
                LabeledContent("Managed mode", value: root.isManaged ? "On: Miles may move, rename and re-encode by your rules" : "Off: Miles changes files only when you ask")
                LabeledContent("Originals kept", value: root.releaseImmediately ? "Sent to the Trash at once" : "\(root.holdbackDays) days in the holdback")
                Button(root.isManaged ? "Managed Mode and Holdback…" : "Turn On Managed Mode…") { managedRootID = root.id }
            }
            Section {
                Button("Stop Indexing This Folder…", role: .destructive) { confirmingRemoval = true }
                    .confirmationDialog("Stop indexing \(name(root))?", isPresented: $confirmingRemoval) {
                        Button("Stop Indexing", role: .destructive) { model.removeRoot(root.id); model.settingsRootID = model.roots.first?.id }
                    } message: {
                        Text("Miles forgets this folder's files and their tags. Nothing on disk changes. A backup of Miles' data is taken first.")
                    }
            }
        }
        .formStyle(.grouped)
    }

    private func name(_ root: RootRecord) -> String {
        root.location.resolve(fileSystem: model.fileSystem).map { ($0 as NSString).lastPathComponent } ?? "Drive not connected"
    }
}

/// A short editable list of patterns. Every change is saved at once and the folder is scanned again.
private struct PatternList: View {
    let title: String
    let hint: String
    let patterns: [String]
    let onChange: ([String]) -> Void
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
            if patterns.isEmpty { Text("None").foregroundStyle(.secondary).font(.callout) }
            ForEach(patterns, id: \.self) { pattern in
                HStack {
                    Text(pattern).font(.callout.monospaced())
                    Spacer()
                    Button { onChange(patterns.filter { $0 != pattern }) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help("Remove")
                }
            }
            HStack {
                TextField(hint, text: $draft).onSubmit(add)
                Button("Add", action: add).disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private func add() {
        let value = draft.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return }
        onChange(patterns + [value])
        draft = ""
    }
}

// MARK: Tags (AUT-2, TAG-7)

private struct TagSettings: View {
    @Bindable var model: AppModel
    @State private var ruleRootID: Int64?
    @State private var rules: [TagRuleRecord] = []
    @State private var aliases: [TagAlias] = []
    @State private var implications: [TagImplication] = []
    @State private var pattern = ""
    @State private var ruleTag = ""
    @State private var alias = ""
    @State private var aliasTarget = ""
    @State private var implying = ""
    @State private var implied = ""

    var body: some View {
        if model.library == nil {
            NoLibrary()
        } else {
            Form {
                Section {
                    Picker("Folder", selection: $ruleRootID) {
                        ForEach(model.roots) { root in
                            Text(root.location.resolve(fileSystem: model.fileSystem).map { ($0 as NSString).lastPathComponent } ?? "Drive not connected").tag(Int64?.some(root.id))
                        }
                    }
                    ForEach(rules) { rule in
                        HStack {
                            Text(rule.pattern).font(.callout.monospaced())
                            Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            Text(rule.tag).font(.callout.monospaced())
                            Spacer()
                            Button { change("remove the rule") { try $0.removeTagRule(id: rule.id) } } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                        }
                    }
                    HStack {
                        TextField("Folder pattern (Games/*)", text: $pattern)
                        TextField("Tag (game:{1})", text: $ruleTag)
                        Button("Add") {
                            guard let id = ruleRootID else { return }
                            change("add the rule") { _ = try $0.addTagRule(rootID: id, pattern: pattern, tag: ruleTag) }
                            pattern = ""; ruleTag = ""
                        }
                        .disabled(ruleRootID == nil || pattern.isEmpty || ruleTag.isEmpty)
                    }
                } header: {
                    Text("Folder rules")
                } footer: {
                    Text("Files in matching folders get the tag. * captures a folder name into {1}, {2}; ** matches any number of folders.")
                        .foregroundStyle(.secondary)
                }
                Section {
                    ForEach(aliases, id: \.alias) { a in
                        HStack {
                            Text(a.alias.display).font(.callout.monospaced())
                            Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            Text(a.tag.display).font(.callout.monospaced())
                            Spacer()
                            Button { change("remove the alias") { try $0.removeAlias(a.alias.description) } } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                        }
                    }
                    HStack {
                        TextField("Alias (kitty)", text: $alias)
                        TextField("Stands for the tag (animal:cat)", text: $aliasTarget)
                        Button("Add") { change("add the alias") { try $0.setAlias(alias, for: aliasTarget) }; alias = ""; aliasTarget = "" }
                            .disabled(alias.isEmpty || aliasTarget.isEmpty)
                    }
                } header: {
                    Text("Aliases")
                } footer: {
                    Text("Another name for an existing tag: searching or tagging with the alias uses the tag.").foregroundStyle(.secondary)
                }
                Section {
                    ForEach(implications, id: \.self.description) { i in
                        HStack {
                            Text(i.tag.display).font(.callout.monospaced())
                            Text("implies").foregroundStyle(.secondary)
                            Text(i.implies.display).font(.callout.monospaced())
                            Spacer()
                            Button { change("remove the implication") { try $0.removeImplication(i.tag.description, implies: i.implies.description) } } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    HStack {
                        TextField("Tag (animal:cat)", text: $implying)
                        TextField("Implies (animal)", text: $implied)
                        Button("Add") { change("add the implication") { try $0.addImplication(implying, implies: implied) }; implying = ""; implied = "" }
                            .disabled(implying.isEmpty || implied.isEmpty)
                    }
                } header: {
                    Text("Implications")
                } footer: {
                    Text("A search for the implied tag also finds files with the first one.").foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .onAppear { if ruleRootID == nil { ruleRootID = model.roots.first?.id }; reload() }
            .onChange(of: ruleRootID) { _, _ in reload() }
        }
    }

    private func change(_ action: String, _ body: (Library) throws -> Void) {
        if model.edit(action, body) { model.rulesChanged(); model.reloadTags() }
        reload()
    }

    private func reload() {
        guard let library = model.library else { return }
        rules = ruleRootID.map { (try? library.tagRules(rootID: $0)) ?? [] } ?? []
        aliases = (try? library.aliases()) ?? []
        implications = (try? library.implications()) ?? []
    }
}

extension TagImplication {
    fileprivate var description: String { "\(tag.description)>\(implies.description)" }
}

// MARK: Library (BAK-5, AUT-9, LIB-7)

private struct LibrarySettings: View {
    @Bindable var model: AppModel
    @State private var restoring: BackupInfo?

    var body: some View {
        Form {
            Section("Library") {
                if let library = model.library {
                    LabeledContent("Name", value: model.libraryName ?? "Library")
                    LabeledContent("Location", value: library.directory)
                }
                Button("Add Existing Library…") { model.addExistingLibrary() }
                    .help("Add a library folder this Mac does not list yet, such as a portable library on a drive")
            }
            if model.library != nil {
                Section {
                    LabeledContent("Last backup", value: model.backups.first.map { "\($0.createdAt.formatted(date: .abbreviated, time: .shortened)) (\(Self.kind($0.kind)))" } ?? "None yet")
                    Button("Back Up Now") { model.backUpNow() }
                    ForEach(model.backups) { backup in
                        HStack {
                            Text(backup.createdAt.formatted(date: .abbreviated, time: .shortened))
                            Text(Self.kind(backup.kind)).foregroundStyle(.secondary)
                            Spacer()
                            Text(ChangePreview.megabytes(backup.size)).foregroundStyle(.secondary).font(.caption)
                            Button("Restore…") { restoring = backup }
                        }
                    }
                } header: {
                    Text("Backups of Miles' data")
                } footer: {
                    Text("Snapshots of the index, tags, rules and saved searches, taken daily and before risky changes. Your files are not backed up.")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                if model.aiStatus.isEmpty { ProgressView().controlSize(.small) }
                ForEach(Array(model.aiStatus.enumerated()), id: \.offset) { _, status in
                    LabeledContent("\(Self.layerName(status.layer)): \(status.provider.model)") {
                        switch status.availability {
                        case .available: Label("Available", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        case .unavailable(let why): Label(why, systemImage: "xmark.circle").foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("On-device AI")
            } footer: {
                Text("Everything runs on this Mac. Nothing is sent anywhere.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { model.reloadBackups(); model.reloadAIStatus() }
        .confirmationDialog("Restore Miles' data from \(restoring?.createdAt.formatted(date: .abbreviated, time: .shortened) ?? "")?",
                            isPresented: Binding(get: { restoring != nil }, set: { if !$0 { restoring = nil } }), titleVisibility: .visible,
                            presenting: restoring) { backup in
            Button("Restore", role: .destructive) { model.restore(backup); restoring = nil }
        } message: { _ in
            Text("Tags, rules, saved searches and the index go back to how they were then; anything since is lost from Miles. The data it replaces is kept as a snapshot, so you can restore that one to go back. Your files are not touched.")
        }
    }

    static func kind(_ kind: BackupKind) -> String {
        switch kind {
        case .scheduled: "daily"
        case .manual: "by you"
        case .preMigration: "before an update"
        case .preBulk: "before a bulk change"
        case .preRestore: "before a restore"
        }
    }

    static func layerName(_ layer: TagLayer) -> String {
        switch layer {
        case .systemML: "Image and text analysis"
        case .llm: "Language model"
        case .metadata: "File details"
        case .pathRules: "Folder rules"
        }
    }
}
