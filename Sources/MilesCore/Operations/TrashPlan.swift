import Foundation
import GRDB

/// The preview of moving chosen files to the Trash (ADR 0020). Nothing has changed when you hold one. Like a
/// duplicate resolution it is made by `planTrash`, run by `applyTrash`, journaled and undoable (ADR 0004).
public struct TrashPlan: Sendable {
    public let steps: [PlannedStep]
    public let skipped: [(fileID: Int64, path: String, reason: String)]
    /// The file the user is keeping in place of the trashed ones ("use this one"), if there is one. Apply
    /// refuses to trash anything unless it is still there as indexed.
    public let keepFileID: Int64?
    /// A file that receives the accepted tags of the trashed ones, if the user asked for that.
    public let mergeTagsInto: Int64?
    public let tagsToMerge: [String]

    public var bytesFreed: Int64 { steps.reduce(0) { $0 + $1.bytes } }
    public var isEmpty: Bool { steps.isEmpty }

    /// At most this many files are changed at once, with Undo, instead of after a preview (ADR 0023).
    public static let atOnceLimit = 20

    /// A plain trash of up to 20 chosen files with nothing skipped: it applies at once and is reported with Undo
    /// (ADR 0023). Keeping a copy or merging tags makes it a duplicate decision, which is previewed.
    public var appliesAtOnce: Bool {
        (1...Self.atOnceLimit).contains(steps.count) && skipped.isEmpty && keepFileID == nil && mergeTagsInto == nil
    }
}

extension Library {
    /// Previews trashing `fileIDs`. Only local files that are at their indexed path are included; the rest are skipped with a reason.
    /// `keeping` names the copy the user chose to keep instead (it defaults to the file receiving the tags): it can
    /// never be in the plan, and it must be on disk as indexed, now and again when the plan is applied.
    /// Reads the index and the disk's metadata; changes nothing and reads no file content.
    public func planTrash(fileIDs: [Int64], keeping keep: Int64? = nil, mergeTagsInto target: Int64? = nil,
                          fileSystem fs: FileSystem) throws -> TrashPlan {
        var seen = Set<Int64>()
        var steps: [PlannedStep] = []
        var skipped: [(fileID: Int64, path: String, reason: String)] = []
        for id in fileIDs where seen.insert(id).inserted {
            guard let file = try file(id: id) else { skipped.append((id, "file \(id)", "not indexed")); continue }
            guard file.missingSince == nil else { skipped.append((id, file.relativePath, "already missing")); continue }
            guard let path = try? absolutePath(of: file, fileSystem: fs) else { skipped.append((id, file.relativePath, "its drive is not available")); continue }
            guard !file.isFolder else {
                skipped.append((id, path, "a folder Miles keeps as one item; Miles does not move folders to the Trash")); continue
            }
            guard let live = try? fs.metadata(at: path), !live.isDirectory, !live.isSymlink else {
                skipped.append((id, path, "no longer at its indexed path; scan again")); continue
            }
            guard file.icloudStatus == "local", !live.isDataless else {
                skipped.append((id, path, "not downloaded (Miles never downloads files to act on them)")); continue
            }
            steps.append(PlannedStep(kind: .trash, fileID: id, path: path, summary: "move to the Trash", bytes: file.size))
        }
        if let target, seen.contains(target) { throw OperationError.refused("the file that receives the tags cannot also be trashed") }
        let kept = keep ?? target
        if let kept {
            guard !seen.contains(kept) else { throw OperationError.refused("the file to keep cannot also be trashed") }
            try verifyKeptCopy(id: kept, check: .metadata, fileSystem: fs)
        }
        let tags = try target.map { try tagsToMerge(from: steps.map(\.fileID), into: $0) } ?? []
        return TrashPlan(steps: steps, skipped: skipped, keepFileID: kept, mergeTagsInto: target, tagsToMerge: tags)
    }

    /// Runs a previewed plan. Each file is checked again just before it moves; a failure never stops the others.
    /// A file with no recorded content hash gets one first, so the check compares against what was there when the user chose.
    public func applyTrash(_ plan: TrashPlan, fileSystem fs: FileSystem, now: Date = Date()) throws -> ResolutionOutcome {
        var outcome = ResolutionOutcome()
        guard !plan.steps.isEmpty else { return outcome }
        // Similar images are not copies of each other, so the one being kept is checked before any other goes.
        if let keep = plan.keepFileID { try verifyKeptCopy(id: keep, check: .contentIfKnown, fileSystem: fs) }
        if plan.steps.count > 1 { _ = try backupBeforeBulkOperation(now: now) }
        let batch = UUID().uuidString
        try runTrash(plan, batch: batch, fileSystem: fs, now: now, into: &outcome)
        if !outcome.resolvedFileIDs.isEmpty || !outcome.failures.isEmpty { outcome.batch = batch }
        if outcome.batch != nil, try operations(batch: batch, limit: 1).isEmpty { outcome.batch = nil }
        try refreshDuplicateGroups()
        return outcome
    }

    /// The journaled part of a trash plan, inside a batch the caller owns. The kept copy, if any, must already have
    /// been verified. Takes no backup and does not refresh the groups.
    func runTrash(_ plan: TrashPlan, batch: String, fileSystem fs: FileSystem, now: Date, into outcome: inout ResolutionOutcome) throws {
        for step in plan.steps where step.fileID != plan.keepFileID {
            do {
                try recordFullHashIfMissing(fileID: step.fileID, fileSystem: fs)
                _ = try performTrash(fileID: step.fileID, batch: batch, fileSystem: fs, now: now)
                if let target = plan.mergeTagsInto { outcome.tagsMerged += try mergeTags(from: step.fileID, into: target) }
                outcome.resolvedFileIDs.append(step.fileID)
            } catch {
                outcome.failures.append((step.fileID, error.localizedDescription))
            }
        }
    }

    /// Hashes a local, unchanged file whose full hash is not recorded yet.
    private func recordFullHashIfMissing(fileID: Int64, fileSystem fs: FileSystem) throws {
        guard let row = try database.read({ db in
            try Row.fetchOne(db, sql: "SELECT size, modified, fullHash FROM file WHERE id = ?", arguments: [fileID])
        }), (row["fullHash"] as Data?) == nil, let file = try file(id: fileID) else { return }
        let size: Int64 = row["size"], modified: Date = row["modified"]
        let path = try absolutePath(of: file, fileSystem: fs)
        guard let live = try? fs.metadata(at: path), !live.isDataless, live.size == size, abs(live.modified.timeIntervalSince(modified)) < 0.01,
              let hash = ContentHash.full(of: path, fileSystem: fs) else { return }
        try database.write { db in
            try db.execute(sql: "UPDATE file SET fullHash = ? WHERE id = ? AND size = ? AND modified = ?", arguments: [hash, fileID, size, modified])
        }
    }
}
