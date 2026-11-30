import MilesCore
import Observation
import SwiftUI

@MainActor @Observable
final class ErrorsModel {
    let library: Library
    let fileSystem: FileSystem
    private(set) var failures: [FailedJob] = []
    private(set) var loading = false
    var message: String?
    var preview: ChangePreview?
    private(set) var changedFiles = false

    init(library: Library, fileSystem: FileSystem) {
        self.library = library
        self.fileSystem = fileSystem
    }

    func load() {
        loading = true
        let library = library
        Task {
            let rows = await Task.detached { (try? library.failedJobDetails()) ?? [] }.value
            failures = rows
            loading = false
        }
    }

    /// Runs a change to the job table off the main thread, then reloads.
    private func change(_ done: @escaping @Sendable (Library) throws -> String) {
        let library = library
        Task {
            let result = await Task.detached { Result { try done(library) } }.value
            switch result {
            case .success(let text): message = text
            case .failure(let error): message = error.localizedDescription
            }
            load()
        }
    }

    func retry(_ ids: [Int64]) {
        change { "Queued \(try $0.retryFailedJobs(ids: ids)) again" }
    }

    func clear(_ ids: [Int64]) {
        change { "Cleared \(try $0.clearFailedJobs(ids: ids)) errors" }
    }

    /// Previews moving the failed files to the Trash. Nothing moves until the sheet's button.
    func planTrash(fileIDs: [Int64]) {
        let library = library, fs = fileSystem
        Task {
            let result = await Task.detached { () -> Result<ChangePreview, Error> in
                Result { ChangePreview(trash: try library.planTrash(fileIDs: fileIDs, fileSystem: fs), library: library, fileSystem: fs) }
            }.value
            switch result {
            case .success(let p): preview = p
            case .failure(let error): message = error.localizedDescription
            }
        }
    }

    func previewClosed(changed: Bool) {
        preview = nil
        if changed { changedFiles = true }
        load()
    }
}

/// The background jobs that failed, what they were for and why, with retry, clear and trash.
struct ErrorsView: View {
    @Bindable var model: AppModel
    @State private var errors: ErrorsModel
    @State private var selection: Set<Int64> = []
    let onClose: () -> Void

    init(model: AppModel, library: Library, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
        _errors = State(initialValue: ErrorsModel(library: library, fileSystem: model.fileSystem))
    }

    private struct ErrorGroup: Identifiable {
        var reason: String
        var rows: [FailedJob]
        var id: String { reason }
    }

    private var sections: [ErrorGroup] {
        var order: [String] = []
        var rows: [String: [FailedJob]] = [:]
        for f in errors.failures {
            let key = f.job.error ?? "No reason recorded"
            if rows[key] == nil { order.append(key) }
            rows[key, default: []].append(f)
        }
        return order.map { ErrorGroup(reason: $0, rows: rows[$0] ?? []) }
    }

    private var chosen: [FailedJob] { errors.failures.filter { selection.contains($0.id) } }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Errors").font(.headline)
                if errors.loading { ProgressView().controlSize(.small) }
                Text("\(errors.failures.count.formatted()) failed").foregroundStyle(.secondary)
                if let message = errors.message { Text(message).font(.callout).foregroundStyle(.secondary).lineLimit(1) }
                Spacer()
                Button("Retry All") { errors.retry(errors.failures.map(\.id)); selection = [] }
                    .disabled(errors.failures.isEmpty)
                    .help("Give every failed job another round of attempts")
                Button("Clear All") { errors.clear(errors.failures.map(\.id)); selection = [] }
                    .disabled(errors.failures.isEmpty)
                    .help("Forget these errors. Work that is still due is queued again by the next scan")
                Button("Done") { if errors.changedFiles { model.filesChanged() }; onClose() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            List(selection: $selection) {
                ForEach(sections) { section in
                    Section {
                        ForEach(section.rows) { row in rowView(row) }
                    } header: {
                        sectionHeader(section)
                    }
                }
            }
            .overlay {
                if errors.failures.isEmpty && !errors.loading {
                    ContentUnavailableView("No errors", systemImage: "checkmark.circle", description: Text("Background work that failed shows up here."))
                }
            }
            Divider()
            HStack {
                Text(selection.isEmpty ? "Select errors to act on them." : "\(selection.count.formatted()) selected")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Retry") { errors.retry(Array(selection)); selection = [] }.disabled(selection.isEmpty)
                Button("Clear") { errors.clear(Array(selection)); selection = [] }.disabled(selection.isEmpty)
                Button("Move Files to Trash…", role: .destructive) { errors.planTrash(fileIDs: chosen.compactMap(\.job.fileID)) }
                    .disabled(chosen.compactMap(\.job.fileID).isEmpty)
                    .help("Preview moving the files these errors are about to the Trash")
            }
            .padding(12)
        }
        .frame(minWidth: 760, minHeight: 480)
        .onAppear { errors.load() }
        .onChange(of: selection) { _, _ in
            if model.quickLook.isShowing, let fileID = chosen.first?.job.fileID { showPreview(fileID: fileID) }  // follows the selection
        }
        .onKeyPress(.space) {
            guard let fileID = chosen.first?.job.fileID else { return .ignored }
            preview(fileID: fileID)
            return .handled
        }
        .sheet(item: $errors.preview) { preview in
            ChangePreviewSheet(preview: preview) { result in
                let changed = result?.changedFiles == true
                errors.previewClosed(changed: changed)
                if changed { selection = [] }
                model.finished(result)
            }
        }
    }

    /// Quick Look on the file an error is about (Space or the context menu). Not-downloaded files are not read.
    private func preview(fileID: Int64) {
        if model.quickLook.isShowing { model.quickLook.close(); return }
        showPreview(fileID: fileID)
    }

    private func showPreview(fileID: Int64) {
        let library = errors.library
        Task {
            let found = await Task.detached { () -> IndexedFile? in (try? library.file(id: fileID)) ?? nil }.value
            guard let file = found, file.icloudStatus != "dataless" else { return }
            if let url = await model.localURL(for: file) { model.quickLook.show([url]) }
        }
    }

    private func sectionHeader(_ section: ErrorGroup) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(section.reason).font(.subheadline.bold()).textSelection(.enabled)
            Text("\(section.rows.count.formatted())").foregroundStyle(.secondary)
            Spacer()
            Button("Select These") { selection = Set(section.rows.map(\.id)) }.buttonStyle(.link)
        }
    }

    private func rowView(_ row: FailedJob) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.relativePath ?? "A file that is no longer indexed").lineLimit(1).truncationMode(.middle)
                Text("\(Self.title(row.job.kind)) · tried \(row.job.attempts) times" + (row.fileMissing ? " · file is missing" : ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .tag(row.id)
        .contextMenu {
            if let fileID = row.job.fileID, !row.fileMissing {
                Button("Preview") { preview(fileID: fileID) }
                Divider()
            }
            Button("Retry") { errors.retry([row.id]) }
            Button("Clear") { errors.clear([row.id]) }
            if let fileID = row.job.fileID, !row.fileMissing {
                Button("Move File to Trash…", role: .destructive) { errors.planTrash(fileIDs: [fileID]) }
            }
        }
    }

    static func title(_ kind: JobKind) -> String {
        switch kind {
        case .tagMetadata: "File tags"
        case .tagPathRules: "Folder rule tags"
        case .tagSystemML: "AI: Vision and language"
        case .tagLLM: "AI: language model"
        case .fingerprint: "Image fingerprint"
        case .hashPartial, .hashFull: "Duplicate check"
        default: kind.rawValue
        }
    }
}
