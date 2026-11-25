import MilesCore
import SwiftUI

/// What a bulk action would do, shown before anything changes. Every action that touches files goes through
/// this one sheet: counts, the steps, what is skipped and why, and the bytes saved. Nothing is applied until the
/// user presses the apply button, and the plan is checked again when it is applied.
struct ChangePreview: Identifiable {
    struct Step: Identifiable {
        let id = UUID()
        var systemImage: String
        var title: String
        var detail: String
    }

    struct Skip: Identifiable {
        let id = UUID()
        var title: String
        var reason: String
    }

    /// What happened when the plan ran.
    struct Result: Sendable {
        var message: String
        var failures: [String] = []
        /// True when at least one file changed, so the app should refresh.
        var changedFiles = false
    }

    let id = UUID()
    var title: String
    /// One line of counts, for example "3 to re-encode, 2 already compliant".
    var summary: String
    var steps: [Step]
    var skipped: [Skip] = []
    /// Space the plan frees. Nil when it does not apply to the action (a move frees nothing).
    var bytesSaved: Int64?
    /// Cautions the user should read before applying (holdback, undo limits).
    var notes: [String] = []
    var applyTitle: String
    var destructive = false
    var apply: @Sendable () async throws -> Result

    var isEmpty: Bool { steps.isEmpty }
}

struct ChangePreviewSheet: View {
    let preview: ChangePreview
    /// Called with true when files changed, when the sheet closes.
    let onClose: (Bool) -> Void

    @State private var running = false
    @State private var result: ChangePreview.Result?
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(preview.title).font(.headline)
                Text(preview.summary).foregroundStyle(.secondary)
                if let saved = preview.bytesSaved, saved > 0 {
                    Text("Frees about \(ByteCountFormatter.string(fromByteCount: saved, countStyle: .file))")
                        .font(.callout.weight(.medium))
                }
            }
            .padding(12)
            Divider()
            if let result {
                resultView(result)
            } else {
                list
            }
            Divider()
            footer
        }
        .frame(minWidth: 620, minHeight: 440)
        .interactiveDismissDisabled(running)
    }

    private var list: some View {
        List {
            if !preview.notes.isEmpty {
                Section {
                    ForEach(preview.notes, id: \.self) { Label($0, systemImage: "info.circle").font(.callout) }
                }
            }
            Section("Will change (\(preview.steps.count.formatted()))") {
                if preview.steps.isEmpty { Text("Nothing would change.").foregroundStyle(.secondary) }
                ForEach(preview.steps.prefix(Self.listLimit)) { step in
                    VStack(alignment: .leading, spacing: 2) {
                        Label(step.title, systemImage: step.systemImage).lineLimit(2).truncationMode(.middle)
                        if !step.detail.isEmpty { Text(step.detail).font(.caption).foregroundStyle(.secondary).padding(.leading, 22) }
                    }
                }
                if preview.steps.count > Self.listLimit {
                    Text("and \((preview.steps.count - Self.listLimit).formatted()) more").foregroundStyle(.secondary)
                }
            }
            if !preview.skipped.isEmpty {
                Section("Skipped (\(preview.skipped.count.formatted())), left exactly as they are") {
                    ForEach(preview.skipped.prefix(Self.listLimit)) { skip in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(skip.title).lineLimit(1).truncationMode(.middle)
                            Text(skip.reason).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if preview.skipped.count > Self.listLimit {
                        Text("and \((preview.skipped.count - Self.listLimit).formatted()) more").foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func resultView(_ result: ChangePreview.Result) -> some View {
        List {
            Section { Label(result.message, systemImage: result.failures.isEmpty ? "checkmark.circle" : "exclamationmark.triangle") }
            if !result.failures.isEmpty {
                Section("Not changed") { ForEach(result.failures, id: \.self) { Text($0).font(.callout) } }
            }
        }
    }

    private var footer: some View {
        HStack {
            if let errorText { Label(errorText, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout).lineLimit(3).textSelection(.enabled) }
            Spacer()
            if running { ProgressView().controlSize(.small) }
            if let result {
                Button("Done") { onClose(result.changedFiles) }.keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel") { onClose(false) }.keyboardShortcut(.cancelAction).disabled(running)
                Button(preview.applyTitle, role: preview.destructive ? .destructive : nil) { run() }
                    .keyboardShortcut(.defaultAction).disabled(preview.isEmpty || running)
            }
        }
        .padding(12)
    }

    private func run() {
        running = true
        errorText = nil
        Task {
            do { result = try await preview.apply() }
            catch { errorText = error.localizedDescription }
            running = false
        }
    }

    private static let listLimit = 500
}

extension ChangePreview {
    static func megabytes(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    /// A duplicate resolution plan (ADR 0004, 0007).
    init(resolution plan: ResolutionPlan, library: Library, fileSystem fs: FileSystem) {
        let verb = plan.action == .clone ? "Replace with a clone" : "Move to Trash"
        var notes = plan.action == .trash
            ? ["Extra copies go to the Trash. Undo from the Operations list puts them back while they are still there."]
            : ["Each extra copy becomes an APFS clone of the kept one: both paths stay valid and the space is reclaimed."]
        if !plan.tagsToMerge.isEmpty { notes.append("The kept copy gains these tags: \(plan.tagsToMerge.joined(separator: ", ")).") }
        self.init(
            title: plan.action == .clone ? "Replace duplicates with clones" : "Move duplicates to the Trash",
            summary: "\(plan.steps.count) of the extra copies, \(plan.skipped.count) skipped",
            steps: plan.steps.map { Step(systemImage: plan.action == .clone ? "square.on.square" : "trash", title: $0.path, detail: $0.summary) },
            skipped: plan.skipped.map { Skip(title: $0.path, reason: $0.reason) },
            bytesSaved: plan.bytesFreed,
            notes: notes,
            applyTitle: verb,
            destructive: plan.action == .trash,
            apply: {
                let outcome = try await Task.detached { try library.applyResolution(plan, fileSystem: fs) }.value
                var message = "\(outcome.resolvedFileIDs.count) copies done."
                if outcome.tagsMerged > 0 { message += " \(outcome.tagsMerged) tags merged." }
                if outcome.batch != nil { message += " Undo it from the Operations list." }
                return Result(message: message, failures: outcome.failures.map { "File \($0.fileID): \($0.reason)" },
                              changedFiles: !outcome.resolvedFileIDs.isEmpty)
            })
    }

    /// Chosen files moved to the Trash (ADR 0020).
    init(trash plan: TrashPlan, library: Library, fileSystem fs: FileSystem) {
        var notes = ["The files go to the Trash. Undo from the Operations list puts them back while they are still there."]
        if !plan.tagsToMerge.isEmpty { notes.append("The kept file gains these tags: \(plan.tagsToMerge.joined(separator: ", ")).") }
        if plan.steps.count > 1 { notes.append("A backup of Miles' own data is taken first.") }
        self.init(
            title: plan.steps.count == 1 ? "Move this file to the Trash" : "Move \(plan.steps.count) files to the Trash",
            summary: "\(plan.steps.count) to move, \(plan.skipped.count) skipped",
            steps: plan.steps.map { Step(systemImage: "trash", title: $0.path, detail: $0.summary) },
            skipped: plan.skipped.map { Skip(title: $0.path, reason: $0.reason) },
            bytesSaved: plan.bytesFreed,
            notes: notes,
            applyTitle: "Move to Trash",
            destructive: true,
            apply: {
                let outcome = try await Task.detached { try library.applyTrash(plan, fileSystem: fs) }.value
                var message = "\(outcome.resolvedFileIDs.count) moved to the Trash."
                if outcome.tagsMerged > 0 { message += " \(outcome.tagsMerged) tags merged." }
                if outcome.batch != nil { message += " Undo it from the Operations list." }
                return Result(message: message, failures: outcome.failures.map { "File \($0.fileID): \($0.reason)" },
                              changedFiles: !outcome.resolvedFileIDs.isEmpty)
            })
    }

    /// A standardization plan (ADR 0006).
    init(standardization plan: StandardizationPlan, library: Library, fileSystem fs: FileSystem) {
        var notes = [plan.releasesImmediately
            ? "This folder sends originals to the Trash right after the run, so Undo will not bring them back. Only the Trash can."
            : "Originals wait in the holdback for \(plan.holdbackDays) days. Undo restores them until then."]
        if plan.steps.count > 1 { notes.append("A backup of Miles' own data is taken first.") }
        self.init(
            title: "Re-encode images to the folder's rule",
            summary: "\(plan.steps.count) to re-encode, \(plan.alreadyCompliant) already compliant, \(plan.skipped.count) skipped",
            steps: plan.steps.map { Step(systemImage: "arrow.down.right.and.arrow.up.left", title: $0.path, detail: $0.summary) },
            skipped: plan.skipped.map { Skip(title: $0.path, reason: $0.reason) },
            bytesSaved: plan.bytesFreed,
            notes: notes,
            applyTitle: "Re-encode \(plan.steps.count) Images",
            destructive: false,
            apply: {
                let outcome = try await Task.detached {
                    try library.applyStandardization(plan, fileSystem: fs, transcoder: ImageIOTranscoder(),
                                                     holdback: .standard(libraryID: library.id))
                }.value
                var message = "\(outcome.resizedFileIDs.count) images re-encoded, \(ChangePreview.megabytes(outcome.bytesFreed)) freed."
                message += outcome.released > 0 ? " \(outcome.released) originals sent to the Trash." : " Undo it from the Operations list."
                return Result(message: message, failures: outcome.failures.map { "File \($0.fileID): \($0.reason)" },
                              changedFiles: !outcome.resizedFileIDs.isEmpty)
            })
    }

    /// A move or rename plan in a managed root (ADR 0004).
    init(moves plan: MovePlan, title: String, library: Library, fileSystem fs: FileSystem) {
        self.init(
            title: title,
            summary: "\(plan.steps.count) to change, \(plan.skipped.count) skipped",
            steps: plan.steps.map { Step(systemImage: $0.kind == .rename ? "pencil" : "folder", title: $0.fromPath, detail: "to \($0.toPath)") },
            skipped: plan.skipped.map { Skip(title: "File \($0.fileID)", reason: $0.reason) },
            bytesSaved: nil,
            notes: ["Nothing is overwritten. Undo it from the Operations list."],
            applyTitle: plan.steps.count == 1 ? "Apply" : "Apply \(plan.steps.count) Changes",
            apply: {
                let outcome = try await Task.detached { try library.applyMoves(plan, fileSystem: fs) }.value
                return Result(message: "\(outcome.movedFileIDs.count) files changed. Undo it from the Operations list.",
                              failures: outcome.failures.map { "File \($0.fileID): \($0.reason)" },
                              changedFiles: !outcome.movedFileIDs.isEmpty)
            })
    }

    /// Turning images on disk (ADR 0018). Only the recorded orientation changes, so there is no quality loss.
    init(rotation plan: RotationPlan, library: Library, fileSystem fs: FileSystem) {
        let direction = plan.quarterTurnsClockwise == 1 ? "right" : plan.quarterTurnsClockwise == -1 ? "left" : "180°"
        let immediate = plan.originalsReleasedImmediately
        let originals = immediate == 0
            ? "The original waits in the holdback for the folder's retention. Undo from the Operations list restores it until then."
            : immediate == plan.steps.count
            ? "The folder sends originals to the Trash right after the run, so Undo will not bring them back. Only the Trash can."
            : "\(immediate) of these are in a folder that sends originals to the Trash right after the run: for those, only the Trash can bring the original back. The rest wait in the holdback, and Undo restores them."
        self.init(
            title: plan.quarterTurnsClockwise.magnitude == 2 ? "Rotate images 180°" : "Rotate images \(direction)",
            summary: "\(plan.steps.count) to rotate, \(plan.skipped.count) skipped",
            steps: plan.steps.map { Step(systemImage: plan.quarterTurnsClockwise < 0 ? "rotate.left" : "rotate.right", title: $0.path, detail: "") },
            skipped: plan.skipped.map { Skip(title: $0.path, reason: $0.reason) },
            bytesSaved: nil,
            notes: ["This changes the files on disk. Only the orientation they record changes; the pixels are not re-encoded.",
                    originals,
                    "Apps that ignore the orientation setting will still show the old direction."],
            applyTitle: plan.steps.count == 1 ? "Rotate" : "Rotate \(plan.steps.count) Images",
            apply: {
                let outcome = try await Task.detached {
                    try library.applyRotation(plan, fileSystem: fs, transcoder: ImageIOTranscoder(), holdback: .standard(libraryID: library.id))
                }.value
                var message = "\(outcome.rotatedFileIDs.count) images rotated."
                message += outcome.released > 0 ? " Originals sent to the Trash." : " Undo it from the Operations list."
                return Result(message: message, failures: outcome.failures.map { "File \($0.fileID): \($0.reason)" },
                              changedFiles: !outcome.rotatedFileIDs.isEmpty)
            })
    }
}
