import MilesCore
import Observation
import SwiftUI

@MainActor @Observable
final class OperationsModel {
    let library: Library
    let fileSystem: FileSystem
    private(set) var batches: [OperationBatchInfo] = []
    private(set) var held: [HeldOriginal] = []
    private(set) var detail: [OperationRecord] = []
    private(set) var busy = false
    private(set) var changedFiles = false
    var message: String?
    var errorMessage: String?

    init(library: Library, fileSystem: FileSystem) {
        self.library = library
        self.fileSystem = fileSystem
    }

    func load() {
        let library = library
        Task {
            let result = await Task.detached { Result { (try library.operationBatches(limit: 100), try library.heldOriginals()) } }.value
            switch result {
            case .success(let (b, h)): batches = b; held = h
            case .failure(let error): errorMessage = error.localizedDescription
            }
        }
    }

    func showDetail(_ batch: String?) {
        guard let batch else { detail = []; return }
        let library = library
        Task {
            let ops = await Task.detached { (try? library.operations(batch: batch, limit: 500)) ?? [] }.value
            detail = ops
        }
    }

    /// Undoes one batch. It stops at the first file it cannot restore safely and says why.
    func undo(_ batch: String) {
        run {
            let library = self.library, fs = self.fileSystem
            let result = try await Task.detached { try library.undoBatch(batch, fileSystem: fs) }.value
            self.message = "Restored \(result.undone) files." + (result.stoppedBecause.map { " Stopped: \($0)" } ?? "")
            self.changedFiles = self.changedFiles || result.undone > 0
        }
    }

    /// Sends held originals to the Trash early. After this the Trash is the last way back.
    func release(batch: String? = nil, operationID: Int64? = nil) {
        run {
            let library = self.library, fs = self.fileSystem
            let result = try await Task.detached {
                try library.releaseOriginals(batch: batch, operationIDs: operationID.map { [$0] }, fileSystem: fs)
            }.value
            self.message = "Sent \(result.released) originals to the Trash." + (result.failures.isEmpty ? "" : " Not released: \(result.failures.joined(separator: "; "))")
        }
    }

    private func run(_ work: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            do { try await work() } catch { errorMessage = error.localizedDescription }
            busy = false
            load()
        }
    }
}

/// What Miles changed in files, newest first, with undo per batch, and the originals waiting in the holdback.
struct OperationsView: View {
    @Bindable var model: AppModel
    @State private var ops: OperationsModel
    @State private var tab = Tab.journal
    @State private var selectedBatch: String?
    @State private var confirmUndo: OperationBatchInfo?
    @State private var confirmRelease: ReleaseRequest?
    let onClose: () -> Void

    enum Tab: String, CaseIterable { case journal = "Changes", holdback = "Holdback" }

    struct ReleaseRequest: Identifiable {
        let id = UUID()
        var batch: String?
        var operationID: Int64?
        var count: Int
    }

    init(model: AppModel, library: Library, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
        _ops = State(initialValue: OperationsModel(library: library, fileSystem: model.fileSystem))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) } }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 220)
                if ops.busy { ProgressView().controlSize(.small) }
                if let message = ops.message { Text(message).font(.callout).foregroundStyle(.secondary).lineLimit(2) }
                Spacer()
                Button("Done") { if ops.changedFiles { model.filesChanged() }; onClose() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            switch tab {
            case .journal: journal
            case .holdback: holdback
            }
        }
        .frame(minWidth: 760, minHeight: 480)
        .onAppear { ops.load() }
        .onChange(of: selectedBatch) { _, batch in ops.showDetail(batch) }
        .confirmationDialog("Undo this batch?", isPresented: Binding(get: { confirmUndo != nil }, set: { if !$0 { confirmUndo = nil } }), presenting: confirmUndo) { info in
            Button("Undo \(info.done) Changes") { ops.undo(info.batch) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Files go back where they were. Miles stops at any file that changed since, and tells you why.")
        }
        .confirmationDialog("Send originals to the Trash now?", isPresented: Binding(get: { confirmRelease != nil }, set: { if !$0 { confirmRelease = nil } }), presenting: confirmRelease) { request in
            Button("Send \(request.count) to Trash", role: .destructive) { ops.release(batch: request.batch, operationID: request.operationID) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This ends Undo for them. After this only the Trash can bring them back.")
        }
        .alert("Something went wrong", isPresented: Binding(get: { ops.errorMessage != nil }, set: { if !$0 { ops.errorMessage = nil } })) {
            Button("OK") { ops.errorMessage = nil }
        } message: { Text(ops.errorMessage ?? "") }
    }

    // MARK: Journal

    private var journal: some View {
        HSplitView {
            List(ops.batches, id: \.batch, selection: $selectedBatch) { info in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(info.createdAt.formatted(date: .abbreviated, time: .shortened))
                        Text("\(info.operations) changes" + (info.undone > 0 ? ", \(info.undone) undone" : ""))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Undo…") { confirmUndo = info }.disabled(!info.canUndo || ops.busy)
                }
                .tag(info.batch)
            }
            .frame(minWidth: 300, idealWidth: 340)
            .overlay { if ops.batches.isEmpty { ContentUnavailableView("No changes yet", systemImage: "clock.arrow.circlepath", description: Text("Everything Miles does to your files is listed here, and can be undone.")) } }
            List(ops.detail) { op in
                VStack(alignment: .leading, spacing: 2) {
                    Label("\(op.kind == .resize ? "Rewritten" : op.kind.rawValue.capitalized): \((op.fromPath as NSString).lastPathComponent)", systemImage: icon(op.kind))
                    Text(op.kind == .move || op.kind == .rename ? "\(op.fromPath) → \(op.toPath)" : op.fromPath)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                    Text(op.state.rawValue + (op.error.map { ": \($0)" } ?? "")).font(.caption2)
                        .foregroundStyle(op.state == .failed ? Color.red : .secondary)
                }
            }
            .frame(minWidth: 300)
            .overlay { if selectedBatch == nil { Text("Select a batch to see its files").foregroundStyle(.secondary) } }
        }
    }

    private func icon(_ kind: OperationKind) -> String {
        switch kind {
        case .trash: "trash"
        case .clone: "square.on.square"
        case .move: "folder"
        case .rename: "pencil"
        case .resize: "arrow.down.right.and.arrow.up.left"
        }
    }

    // MARK: Holdback

    private var holdback: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Originals of re-encoded images wait here until their retention passes, then go to the Trash. Undo restores them until then.")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Release All…") { confirmRelease = ReleaseRequest(count: ops.held.count) }.disabled(ops.held.isEmpty || ops.busy)
            }
            .padding(12)
            Divider()
            List(ops.held, id: \.operationID) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text((item.path as NSString).lastPathComponent)
                        Text(item.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Text(item.holdbackUntil.map { "Held until \($0.formatted(date: .abbreviated, time: .omitted))" } ?? "No expiry")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Release…") { confirmRelease = ReleaseRequest(operationID: item.operationID, count: 1) }.disabled(ops.busy)
                        .help("Send this original to the Trash now. Ends Undo for it")
                }
            }
            .overlay { if ops.held.isEmpty { ContentUnavailableView("Nothing in the holdback", systemImage: "tray") } }
        }
    }
}
