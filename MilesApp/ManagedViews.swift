import MilesCore
import SwiftUI

/// Managed mode for one root (ADR 0001, 0004, 0006): the opt-in switch, the standardization rule and the
/// holdback settings. Re-encoding runs only from the preview sheet.
struct ManagedRootSheet: View {
    @Bindable var model: AppModel
    let rootID: Int64
    let onClose: () -> Void

    @State private var maxMB = ""
    @State private var maxEdge = ""
    @State private var quality = 0.6
    @State private var stripLocation = false
    @State private var holdbackDays = 30
    @State private var releaseImmediately = false
    @State private var loaded = false
    @State private var preview: ChangePreview?
    @State private var working = false

    private var root: RootRecord? { model.roots.first { $0.id == rootID } }

    private var draftRule: StandardizationRule {
        StandardizationRule(maxBytes: Double(maxMB).map { Int64($0 * 1_000_000) }.flatMap { $0 > 0 ? $0 : nil },
                            maxLongEdge: Int(maxEdge).flatMap { $0 > 0 ? $0 : nil },
                            qualityFloor: quality, stripLocation: stripLocation)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                if let root {
                    Section {
                        Toggle("Managed folder", isOn: Binding(get: { root.isManaged }, set: { model.setManaged($0, root: rootID) }))
                        Text(root.isManaged
                             ? "Miles may move, rename and re-encode files here, always after a preview and with undo."
                             : "Unmanaged: Miles only reads this folder. Turn this on to let Miles move, rename and re-encode files in it.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if root.isManaged { managedSections(root) }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Done") { onClose() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(minWidth: 520, minHeight: 460)
        .onAppear(perform: loadDraft)
        .sheet(item: $preview) { preview in
            ChangePreviewSheet(preview: preview) { result in
                self.preview = nil
                model.finished(result)
            }
        }
    }

    @ViewBuilder private func managedSections(_ root: RootRecord) -> some View {
        Section("Standardization rule") {
            TextField("Largest file size (MB)", text: $maxMB, prompt: Text("no limit"))
            TextField("Longest edge (pixels)", text: $maxEdge, prompt: Text("no limit"))
            VStack(alignment: .leading) {
                Slider(value: $quality, in: 0.1...1, step: 0.05) { Text("Lowest quality") }
                Text("Never re-encode below \(Int(quality * 100))% quality. A file that cannot meet the size at that quality is skipped.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle("Remove location from re-encoded photos", isOn: $stripLocation)
            HStack {
                Button("Save Rule") { model.setStandardizationRule(draftRule, root: rootID) }.disabled(!draftRule.isValid)
                Button("Clear Rule") { model.setStandardizationRule(nil, root: rootID); maxMB = ""; maxEdge = "" }.disabled(root.standardization == nil)
                Spacer()
                Button("Preview Re-encoding…") { previewStandardization() }
                    .disabled(root.standardization == nil || working || root.standardization != draftRule)
                    .help(root.standardization == draftRule || root.standardization == nil ? "See what would change. Nothing changes until you apply it" : "Save the rule first")
            }
            if root.standardization != nil && root.standardization != draftRule {
                Text("The rule has unsaved changes.").font(.caption).foregroundStyle(.secondary)
            }
        }
        Section("Originals") {
            Toggle("Send originals to the Trash right after a run", isOn: $releaseImmediately)
                .onChange(of: releaseImmediately) { _, value in if loaded { model.setHoldback(days: nil, releaseImmediately: value, root: rootID) } }
            Stepper("Keep originals \(holdbackDays) days", value: $holdbackDays, in: 0...365)
                .disabled(releaseImmediately)
                .onChange(of: holdbackDays) { _, value in if loaded { model.setHoldback(days: value, releaseImmediately: nil, root: rootID) } }
            Text(releaseImmediately
                 ? "Undo cannot bring originals back after a run. Only the Trash can."
                 : "Originals wait in a holdback outside your folders. Undo restores them until the days pass, then they go to the Trash.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func loadDraft() {
        guard let root, !loaded else { return }
        if let rule = root.standardization {
            maxMB = rule.maxBytes.map { String(Double($0) / 1_000_000) } ?? ""
            maxEdge = rule.maxLongEdge.map(String.init) ?? ""
            quality = rule.qualityFloor
            stripLocation = rule.stripLocation
        }
        holdbackDays = root.holdbackDays
        releaseImmediately = root.releaseImmediately
        loaded = true
    }

    private func previewStandardization() {
        guard let library = model.library else { return }
        let fs = model.fileSystem, id = rootID
        working = true
        Task {
            let result = await Task.detached { () -> Result<ChangePreview, Error> in
                Result {
                    let plan = try library.planStandardization(rootID: id, fileSystem: fs, transcoder: ImageIOTranscoder())
                    return ChangePreview(standardization: plan, library: library, fileSystem: fs)
                }
            }.value
            working = false
            switch result {
            case .success(let p): preview = p
            case .failure(let error): model.errorMessage = error.localizedDescription
            }
        }
    }
}

/// Renames one file, or moves the selected files to a folder, in a managed root. Shows the shared preview first.
struct MoveRenameSheet: View {
    @Bindable var model: AppModel
    let files: [IndexedFile]
    let onClose: () -> Void

    @State private var newName = ""
    @State private var folder = ""
    @State private var targetRootID: Int64?
    @State private var mode = Mode.rename
    @State private var preview: ChangePreview?

    enum Mode: String, CaseIterable { case rename = "Rename", move = "Move" }

    private var managedRoots: [RootRecord] { model.roots.filter(\.isManaged) }
    private var canRename: Bool { files.count == 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(files.count == 1 ? (files[0].relativePath as NSString).lastPathComponent : "\(files.count) files").font(.headline)
            if canRename {
                Picker("", selection: $mode) { ForEach(Mode.allCases, id: \.self) { Text($0.rawValue) } }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 200)
            }
            if mode == .rename && canRename {
                TextField("New name", text: $newName)
                Text("Same folder. A name that already exists is never overwritten.").font(.caption).foregroundStyle(.secondary)
            } else {
                Picker("Folder in", selection: $targetRootID) {
                    ForEach(managedRoots) { root in Text(rootName(root)).tag(Int64?.some(root.id)) }
                }
                TextField("Folder (relative to that folder, blank for its top level)", text: $folder)
                Text("Files keep their names. Moving between drives is not supported yet.").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { onClose() }.keyboardShortcut(.cancelAction)
                Button("Preview…") { makePreview() }.keyboardShortcut(.defaultAction)
                    .disabled(mode == .rename && canRename ? newName.trimmingCharacters(in: .whitespaces).isEmpty : targetRootID == nil)
            }
        }
        .padding(16).frame(width: 480)
        .onAppear {
            newName = files.first.map { ($0.relativePath as NSString).lastPathComponent } ?? ""
            targetRootID = files.first.map(\.rootID).flatMap { id in managedRoots.contains { $0.id == id } ? id : nil } ?? managedRoots.first?.id
            if !canRename { mode = .move }
        }
        .sheet(item: $preview) { preview in
            ChangePreviewSheet(preview: preview) { result in
                self.preview = nil
                model.finished(result)
                if result?.changedFiles == true { onClose() }
            }
        }
    }

    private func rootName(_ root: RootRecord) -> String {
        root.location.resolve(fileSystem: model.fileSystem).map { ($0 as NSString).lastPathComponent } ?? "Drive not mounted"
    }

    private func makePreview() {
        guard let library = model.library else { return }
        let fs = model.fileSystem
        let files = files, name = newName.trimmingCharacters(in: .whitespaces), mode = mode
        let cleanFolder = folder.split(separator: "/").joined(separator: "/")
        let target = targetRootID
        Task {
            let result = await Task.detached { () -> Result<ChangePreview, Error> in
                Result {
                    if mode == .rename && files.count == 1 {
                        let plan = try library.planRename(fileID: files[0].id, to: name, fileSystem: fs)
                        return ChangePreview(moves: plan, title: "Rename file", library: library, fileSystem: fs)
                    }
                    let requests = files.map { file -> MoveRequest in
                        let leaf = (file.relativePath as NSString).lastPathComponent
                        return MoveRequest(fileID: file.id, toRootID: target, toRelativePath: cleanFolder.isEmpty ? leaf : cleanFolder + "/" + leaf)
                    }
                    let plan = try library.planMoves(requests, fileSystem: fs)
                    return ChangePreview(moves: plan, title: "Move files", library: library, fileSystem: fs)
                }
            }.value
            switch result {
            case .success(let p): preview = p
            case .failure(let error): model.errorMessage = error.localizedDescription
            }
        }
    }
}
