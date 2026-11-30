import MilesCore
import SwiftUI

/// What an action on files would do, shown before anything changes when it is large, partly skipped or hard to undo
/// (ADR 0023). Every such action goes through this one sheet: one sentence with the decision, what is skipped and
/// why, then the files, folded away. Nothing is applied until the user presses the apply button, and the plan is
/// checked again when it is applied. A small, fully undoable plan (`appliesAtOnce`) skips the sheet.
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
        /// The journal batch, when Undo can still bring everything back.
        var undoBatch: String?
        /// The Edit menu's name for the action ("Undo Move to Trash").
        var actionName = "Change Files"
        /// A caution to show with the result, when the sheet that would have said it was skipped.
        var help: String?
    }

    let id = UUID()
    /// The decision, with its count: "Move 3 files to the Trash".
    var title: String
    var steps: [Step]
    var skipped: [Skip] = []
    /// Space the plan frees. Nil when it does not apply to the action (a move frees nothing).
    var bytesSaved: Int64?
    /// Cautions the user should read before applying (holdback, undo limits).
    var notes: [String] = []
    var applyTitle: String
    var destructive = false
    /// Small, nothing skipped and fully undoable: run it at once and report it with Undo (ADR 0023).
    var appliesAtOnce = false
    var apply: @Sendable () async throws -> Result

    var isEmpty: Bool { steps.isEmpty }

    /// One sentence leading the sheet: the decision, the space it frees and what it leaves alone (UI-5).
    var headline: String {
        var text = title
        if let saved = bytesSaved, saved > 0 { text += ", freeing about \(Self.megabytes(saved))" }
        if !skipped.isEmpty { text += "; \(Self.count(skipped.count, "file", "files")) skipped" }
        return text
    }

    static func count(_ n: Int, _ singular: String, _ plural: String) -> String { "\(n.formatted()) \(n == 1 ? singular : plural)" }
}

struct ChangePreviewSheet: View {
    let preview: ChangePreview
    /// Called when the sheet closes: with what happened, or nil when the user cancelled.
    let onClose: (ChangePreview.Result?) -> Void

    @State private var running = false
    @State private var result: ChangePreview.Result?
    @State private var errorText: String?
    @State private var showingFiles = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(preview.headline).font(.headline)
                ForEach(preview.notes, id: \.self) { Label($0, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary) }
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
        .frame(minWidth: 620, minHeight: 360)
        .interactiveDismissDisabled(running)
    }

    private var list: some View {
        List {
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
            Section {
                if preview.steps.isEmpty {
                    Text("Nothing would change.").foregroundStyle(.secondary)
                } else {
                    DisclosureGroup("Files that will change (\(preview.steps.count.formatted()))", isExpanded: $showingFiles) {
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
                }
            }
        }
    }

    /// Shown only when something failed; a clean run closes the sheet and reports in the window's bar (UI-3).
    private func resultView(_ result: ChangePreview.Result) -> some View {
        List {
            Section { Label(result.message, systemImage: "exclamationmark.triangle") }
            Section("Not changed") { ForEach(result.failures, id: \.self) { Text($0).font(.callout) } }
        }
    }

    private var footer: some View {
        HStack {
            if let errorText { Label(errorText, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout).lineLimit(3).textSelection(.enabled) }
            Spacer()
            if running { ProgressView().controlSize(.small) }
            if let result {
                Button("Done") { onClose(result) }.keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel") { onClose(nil) }.keyboardShortcut(.cancelAction).disabled(running)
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
            do {
                let outcome = try await preview.apply()
                if outcome.failures.isEmpty { onClose(outcome) } else { result = outcome }
            } catch {
                errorText = error.localizedDescription
            }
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
        let copies = ChangePreview.count(plan.steps.count, "extra copy", "extra copies")
        var notes = plan.action == .trash
            ? ["Extra copies go to the Trash. Undo puts them back while they are still there."]
            : ["Each extra copy becomes an APFS clone of the kept one: both paths stay valid and the space is reclaimed."]
        if !plan.tagsToMerge.isEmpty { notes.append("The kept copy gains these tags: \(plan.tagsToMerge.joined(separator: ", ")).") }
        self.init(
            title: plan.action == .clone ? "Replace \(copies) with clones" : "Move \(copies) to the Trash",
            steps: plan.steps.map { Step(systemImage: plan.action == .clone ? "square.on.square" : "trash", title: $0.path, detail: $0.summary) },
            skipped: plan.skipped.map { Skip(title: $0.path, reason: $0.reason) },
            bytesSaved: plan.bytesFreed,
            notes: notes,
            applyTitle: verb,
            destructive: plan.action == .trash,
            apply: {
                let outcome = try await Task.detached { try library.applyResolution(plan, fileSystem: fs) }.value
                var message = plan.action == .clone
                    ? "Replaced \(ChangePreview.count(outcome.resolvedFileIDs.count, "copy", "copies")) with clones."
                    : "Moved \(ChangePreview.count(outcome.resolvedFileIDs.count, "copy", "copies")) to the Trash."
                if outcome.tagsMerged > 0 { message += " \(ChangePreview.count(outcome.tagsMerged, "tag", "tags")) merged." }
                return Result(message: message, failures: outcome.failures.map { "File \($0.fileID): \($0.reason)" },
                              changedFiles: !outcome.resolvedFileIDs.isEmpty, undoBatch: outcome.batch, actionName: "Resolve Duplicates")
            })
    }

    /// Every decision made while going through duplicate groups, applied in one batch (UI-6). Merging tags is stated
    /// here, since it is on by default (UI-12).
    init(decisions plan: DuplicateBatchPlan, library: Library, fileSystem fs: FileSystem) {
        let trashed = plan.steps.filter { $0.kind == .trash }.count
        let cloned = plan.steps.filter { $0.kind == .clone }.count
        var parts: [String] = []
        if trashed > 0 { parts.append("move \(ChangePreview.count(trashed, "copy", "copies")) to the Trash") }
        if cloned > 0 { parts.append("replace \(ChangePreview.count(cloned, "copy", "copies")) with clones") }
        if !plan.reviewedGroupIDs.isEmpty { parts.append("leave \(ChangePreview.count(plan.reviewedGroupIDs.count, "group", "groups")) as they are") }
        let sentence = parts.isEmpty ? "Nothing to do" : parts.joined(separator: ", ")
        var notes: [String] = []
        if trashed > 0 { notes.append("Copies go to the Trash. One Undo puts the whole batch back while they are still there.") }
        if cloned > 0 { notes.append("A clone keeps its path valid and shares the kept copy's storage.") }
        let merging = plan.resolutions.contains(where: \.mergeTags) || plan.trashes.contains { $0.plan.mergeTagsInto != nil }
        if !plan.tagsToMerge.isEmpty {
            let shown = plan.tagsToMerge.prefix(12).joined(separator: ", ") + (plan.tagsToMerge.count > 12 ? " and \(plan.tagsToMerge.count - 12) more" : "")
            notes.append("Tags are merged: the kept copies gain \(shown).")
        } else if merging {
            notes.append("Tags are merged, but the copies that go have no tags the kept ones lack.")
        } else {
            notes.append("Tags are not merged: tags only on the copies that go are lost with them.")
        }
        if plan.steps.count > 1 { notes.append("A backup of Miles' own data is taken first.") }
        var steps = plan.steps.map { Step(systemImage: $0.kind == .clone ? "square.on.square" : "trash", title: $0.path, detail: $0.summary) }
        steps += plan.reviewedGroupIDs.map { Step(systemImage: "checkmark.circle", title: "Group \($0)", detail: "keep every copy and mark the group reviewed") }
        self.init(
            title: sentence.prefix(1).uppercased() + sentence.dropFirst(),
            steps: steps,
            skipped: plan.skipped.map { Skip(title: $0.path, reason: $0.reason) } + plan.refused.map { Skip(title: "Group \($0.groupID)", reason: $0.reason) },
            bytesSaved: plan.bytesFreed,
            notes: notes,
            applyTitle: "Apply",
            destructive: trashed > 0,
            apply: {
                let outcome = try await Task.detached { try library.applyDuplicateDecisions(plan, fileSystem: fs) }.value
                var message = "Applied the decisions"
                if !outcome.resolvedFileIDs.isEmpty { message += ": \(ChangePreview.count(outcome.resolvedFileIDs.count, "copy", "copies")) done" }
                message += "."
                if outcome.tagsMerged > 0 { message += " \(ChangePreview.count(outcome.tagsMerged, "tag", "tags")) merged." }
                return Result(message: message, failures: outcome.failures.map { "File \($0.fileID): \($0.reason)" },
                              changedFiles: !outcome.resolvedFileIDs.isEmpty, undoBatch: outcome.batch, actionName: "Resolve Duplicates")
            })
    }

    /// Chosen files moved to the Trash (ADR 0020).
    init(trash plan: TrashPlan, library: Library, fileSystem fs: FileSystem) {
        var notes = ["The files go to the Trash. Undo puts them back while they are still there."]
        if !plan.tagsToMerge.isEmpty { notes.append("The kept file gains these tags: \(plan.tagsToMerge.joined(separator: ", ")).") }
        if plan.steps.count > 1 { notes.append("A backup of Miles' own data is taken first.") }
        self.init(
            title: plan.steps.count == 1 ? "Move this file to the Trash" : "Move \(plan.steps.count.formatted()) files to the Trash",
            steps: plan.steps.map { Step(systemImage: "trash", title: $0.path, detail: $0.summary) },
            skipped: plan.skipped.map { Skip(title: $0.path, reason: $0.reason) },
            bytesSaved: plan.bytesFreed,
            notes: notes,
            applyTitle: "Move to Trash",
            destructive: true,
            appliesAtOnce: plan.appliesAtOnce,
            apply: {
                let outcome = try await Task.detached { try library.applyTrash(plan, fileSystem: fs) }.value
                var message = "Moved \(ChangePreview.count(outcome.resolvedFileIDs.count, "file", "files")) to the Trash."
                if outcome.tagsMerged > 0 { message += " \(ChangePreview.count(outcome.tagsMerged, "tag", "tags")) merged." }
                return Result(message: message, failures: outcome.failures.map { "File \($0.fileID): \($0.reason)" },
                              changedFiles: !outcome.resolvedFileIDs.isEmpty, undoBatch: outcome.batch, actionName: "Move to Trash")
            })
    }

    /// A standardization plan (ADR 0006).
    init(standardization plan: StandardizationPlan, library: Library, fileSystem fs: FileSystem) {
        var notes = [plan.releasesImmediately
            ? "This folder sends originals to the Trash right after the run, so Undo will not bring them back. Only the Trash can."
            : "Originals wait in the holdback for \(plan.holdbackDays) days. Undo restores them until then."]
        if plan.steps.count > 1 { notes.append("A backup of Miles' own data is taken first.") }
        self.init(
            title: "Re-encode \(ChangePreview.count(plan.steps.count, "image", "images")) to the folder's rule"
                + (plan.alreadyCompliant > 0 ? " (\(plan.alreadyCompliant.formatted()) already comply)" : ""),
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
                var message = "Re-encoded \(ChangePreview.count(outcome.resizedFileIDs.count, "image", "images")), \(ChangePreview.megabytes(outcome.bytesFreed)) freed."
                if outcome.released > 0 { message += " \(outcome.released.formatted()) originals sent to the Trash." }
                return Result(message: message, failures: outcome.failures.map { "File \($0.fileID): \($0.reason)" },
                              changedFiles: !outcome.resizedFileIDs.isEmpty,
                              undoBatch: outcome.released == 0 ? outcome.batch : nil, actionName: "Re-encode Images")
            })
    }

    /// A move or rename plan in a managed root (ADR 0004).
    init(moves plan: MovePlan, title: String, library: Library, fileSystem fs: FileSystem) {
        self.init(
            title: title,
            steps: plan.steps.map { Step(systemImage: $0.kind == .rename ? "pencil" : "folder", title: $0.fromPath, detail: "to \($0.toPath)") },
            skipped: plan.skipped.map { Skip(title: "File \($0.fileID)", reason: $0.reason) },
            bytesSaved: nil,
            notes: ["Nothing is overwritten. Undo puts the files back."],
            applyTitle: plan.steps.count == 1 ? "Apply" : "Apply \(plan.steps.count) Changes",
            apply: {
                let outcome = try await Task.detached { try library.applyMoves(plan, fileSystem: fs) }.value
                return Result(message: "Changed \(ChangePreview.count(outcome.movedFileIDs.count, "file", "files")).",
                              failures: outcome.failures.map { "File \($0.fileID): \($0.reason)" },
                              changedFiles: !outcome.movedFileIDs.isEmpty, undoBatch: outcome.batch, actionName: title)
            })
    }

    /// Turning images on disk (ADR 0018). Only the recorded orientation changes, so there is no quality loss.
    init(rotation plan: RotationPlan, library: Library, fileSystem fs: FileSystem) {
        let direction = plan.quarterTurnsClockwise == 1 ? "right" : plan.quarterTurnsClockwise == -1 ? "left" : "180°"
        let immediate = plan.originalsReleasedImmediately
        let originals = immediate == 0
            ? "The original waits in the holdback for the folder's retention. Undo restores it until then."
            : immediate == plan.steps.count
            ? "The folder sends originals to the Trash right after the run, so Undo will not bring them back. Only the Trash can."
            : "\(immediate) of these are in a folder that sends originals to the Trash right after the run: for those, only the Trash can bring the original back. The rest wait in the holdback, and Undo restores them."
        self.init(
            title: "Rotate \(ChangePreview.count(plan.steps.count, "image", "images")) \(direction)",
            steps: plan.steps.map { Step(systemImage: plan.quarterTurnsClockwise < 0 ? "rotate.left" : "rotate.right", title: $0.path, detail: "") },
            skipped: plan.skipped.map { Skip(title: $0.path, reason: $0.reason) },
            bytesSaved: nil,
            notes: ["This changes the files on disk. Only the orientation they record changes; the pixels are not re-encoded.",
                    originals,
                    "Apps that ignore the orientation setting will still show the old direction."],
            applyTitle: plan.steps.count == 1 ? "Rotate" : "Rotate \(plan.steps.count) Images",
            appliesAtOnce: plan.appliesAtOnce,
            apply: {
                let outcome = try await Task.detached {
                    try library.applyRotation(plan, fileSystem: fs, transcoder: ImageIOTranscoder(), holdback: .standard(libraryID: library.id))
                }.value
                var message = "Rotated \(ChangePreview.count(outcome.rotatedFileIDs.count, "image", "images")) \(direction)."
                if outcome.released > 0 { message += " Originals sent to the Trash." }
                return Result(message: message, failures: outcome.failures.map { "File \($0.fileID): \($0.reason)" },
                              changedFiles: !outcome.rotatedFileIDs.isEmpty, undoBatch: outcome.released == 0 ? outcome.batch : nil,
                              actionName: "Rotate", help: "Apps that ignore the orientation setting will still show the old direction.")
            })
    }
}
