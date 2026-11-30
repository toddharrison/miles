import Foundation

/// One decision about one duplicate group, recorded while the user goes through the groups and applied later with
/// the others in one previewed batch (UI-6, ADR 0007: "per group or per batch"). Nothing changes when one is made.
public struct DuplicateDecision: Equatable, Sendable {
    public enum Choice: Equatable, Sendable {
        /// Keep this copy. The group's other copies go to the Trash, or (exact groups only) become clones of it.
        case keep(Int64, ResolutionAction)
        /// Leave every copy and mark the group reviewed ("keep all", or "not duplicates" for similar images).
        case keepAll
    }

    public var groupID: Int64
    public var choice: Choice
    /// The kept copy gains the accepted tags of the copies that go.
    public var mergeTags: Bool

    public init(groupID: Int64, choice: Choice, mergeTags: Bool) {
        self.groupID = groupID
        self.choice = choice
        self.mergeTags = mergeTags
    }

    public var keptFileID: Int64? { if case .keep(let id, _) = choice { id } else { nil } }
}

/// Every decision of a session, planned together: what would change, what is skipped, and what cannot be done.
public struct DuplicateBatchPlan: Sendable {
    /// Exact groups.
    public let resolutions: [ResolutionPlan]
    /// Similar-image groups, each a trash plan that keeps the chosen image (ADR 0020).
    public let trashes: [(groupID: Int64, plan: TrashPlan)]
    /// Groups to mark reviewed with every copy left in place.
    public let reviewedGroupIDs: [Int64]
    /// Decisions that cannot be carried out, with the reason. Nothing of theirs is in the plan.
    public let refused: [(groupID: Int64, reason: String)]

    public var steps: [PlannedStep] { resolutions.flatMap(\.steps) + trashes.flatMap(\.plan.steps) }
    public var skipped: [(fileID: Int64, path: String, reason: String)] { resolutions.flatMap(\.skipped) + trashes.flatMap(\.plan.skipped) }
    public var bytesFreed: Int64 { steps.reduce(0) { $0 + $1.bytes } }
    public var tagsToMerge: [String] { Array(Set(resolutions.flatMap(\.tagsToMerge) + trashes.flatMap(\.plan.tagsToMerge))).sorted() }
    public var isEmpty: Bool { steps.isEmpty && reviewedGroupIDs.isEmpty }
}

/// Two folders whose files are exact copies of each other, such as a folder and its backup (UI-9). Built from exact
/// groups of exactly two copies that sit in two different folders. Keeping one side decides all of them at once;
/// Miles never chooses the side.
public struct DuplicateFolderPair: Equatable, Identifiable, Sendable {
    public var first: FolderRef
    public var second: FolderRef
    public var groupIDs: [Int64]
    /// Space freed by keeping either side: one copy per group.
    public var bytes: Int64
    public var id: String { "\(first.rootID):\(first.path)|\(second.rootID):\(second.path)" }

    /// One decision per group, keeping the copy in `side`.
    public func decisions(keeping side: FolderRef, action: ResolutionAction, mergeTags: Bool, groups: [DuplicateGroup]) -> [DuplicateDecision] {
        let wanted = Set(groupIDs)
        return groups.filter { wanted.contains($0.id) }.compactMap { group in
            group.members.first { Library.folder(of: $0) == side }.map {
                DuplicateDecision(groupID: group.id, choice: .keep($0.id, action), mergeTags: mergeTags)
            }
        }
    }
}

extension Library {
    /// The folder a copy is in, relative to its root.
    public static func folder(of member: DuplicateMember) -> FolderRef {
        FolderRef(rootID: member.rootID, path: (member.relativePath as NSString).deletingLastPathComponent)
    }

    /// Exact copies grouped by the two folders they are in, most space first. Pairs sharing fewer than `minimumShared`
    /// files are left out, since a single shared file is better decided on its own.
    public static func folderPairs(in groups: [DuplicateGroup], minimumShared: Int = 2) -> [DuplicateFolderPair] {
        var pairs: [String: DuplicateFolderPair] = [:]
        for group in groups where group.kind == .exact && group.members.count == 2 {
            let a = folder(of: group.members[0]), b = folder(of: group.members[1])
            guard a != b else { continue }
            let (first, second) = (a.rootID, a.path) < (b.rootID, b.path) ? (a, b) : (b, a)
            var pair = DuplicateFolderPair(first: first, second: second, groupIDs: [], bytes: 0)
            pair = pairs[pair.id] ?? pair
            pair.groupIDs.append(group.id)
            pair.bytes += group.members[0].size
            pairs[pair.id] = pair
        }
        return pairs.values.filter { $0.groupIDs.count >= minimumShared }
            .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.id < $1.id }
    }

    /// Plans every decision. Reads the index and the disk's metadata; changes nothing and reads no file content.
    /// A decision that cannot be carried out is refused with its reason and the rest still plan. One decision per
    /// group counts (later ones are refused), and a copy one decision keeps is never trashed by another.
    public func planDuplicateDecisions(_ decisions: [DuplicateDecision], fileSystem fs: FileSystem) throws -> DuplicateBatchPlan {
        var resolutions: [ResolutionPlan] = []
        var trashes: [(groupID: Int64, plan: TrashPlan)] = []
        var reviewed: [Int64] = []
        var refused: [(groupID: Int64, reason: String)] = []
        var decided = Set<Int64>()
        var kept = Set<Int64>()
        var going = Set<Int64>()

        for decision in decisions {
            guard decided.insert(decision.groupID).inserted else {
                refused.append((decision.groupID, "this group was already decided in this batch")); continue
            }
            do {
                guard let group = try duplicateGroup(id: decision.groupID) else { throw DuplicateError.noSuchGroup(decision.groupID) }
                guard case .keep(let keep, let action) = decision.choice, action != .keepAll else {
                    reviewed.append(group.id); continue
                }
                guard group.members.contains(where: { $0.id == keep }) else {
                    throw OperationError.refused("file \(keep) is not in this group")
                }
                guard !going.contains(keep) else { throw OperationError.refused("another decision in this batch trashes the copy to keep") }
                let others = group.members.map(\.id).filter { $0 != keep }
                guard !others.contains(where: kept.contains) else {
                    throw OperationError.refused("another decision in this batch keeps one of the copies this one would trash")
                }
                switch group.kind {
                case .exact:
                    let plan = try planResolution(groupID: group.id, action: action, keep: keep, mergeTags: decision.mergeTags, fileSystem: fs)
                    resolutions.append(plan)
                    going.formUnion(plan.steps.map(\.fileID))
                case .near:
                    guard action == .trash else { throw OperationError.refused("similar images are never replaced with a clone: their content differs") }
                    let plan = try planTrash(fileIDs: others, keeping: keep, mergeTagsInto: decision.mergeTags ? keep : nil, fileSystem: fs)
                    trashes.append((group.id, plan))
                    going.formUnion(plan.steps.map(\.fileID))
                }
                kept.insert(keep)
            } catch {
                refused.append((decision.groupID, error.localizedDescription))
            }
        }
        return DuplicateBatchPlan(resolutions: resolutions, trashes: trashes, reviewedGroupIDs: reviewed, refused: refused)
    }

    /// Applies a planned batch as one journal batch, so one Undo takes it all back. A `pre-bulk` snapshot is taken
    /// first when more than one file changes. Each group's kept copy is verified before any of its other copies go;
    /// a group whose kept copy fails is left untouched and reported, and the others carry on.
    public func applyDuplicateDecisions(_ plan: DuplicateBatchPlan, fileSystem fs: FileSystem, now: Date = Date()) throws -> ResolutionOutcome {
        var outcome = ResolutionOutcome()
        for id in plan.reviewedGroupIDs { try setDuplicateGroupReviewed(id, reviewed: true, now: now) }
        guard !plan.steps.isEmpty else { return outcome }
        if plan.steps.count > 1 { _ = try backupBeforeBulkOperation(now: now) }
        let batch = UUID().uuidString
        var clonedKeeps: [Int64] = []
        for resolution in plan.resolutions where !resolution.steps.isEmpty {
            let before = outcome.failures.count
            do { try runResolution(resolution, batch: batch, fileSystem: fs, now: now, into: &outcome) }
            catch { outcome.failures += resolution.steps.map { ($0.fileID, error.localizedDescription) } }
            if resolution.action == .clone, outcome.failures.count == before, let keep = resolution.keepFileID { clonedKeeps.append(keep) }
        }
        for (_, trash) in plan.trashes where !trash.steps.isEmpty {
            do {
                if let keep = trash.keepFileID { try verifyKeptCopy(id: keep, check: .contentIfKnown, fileSystem: fs) }
                try runTrash(trash, batch: batch, fileSystem: fs, now: now, into: &outcome)
            } catch {
                outcome.failures += trash.steps.map { ($0.fileID, error.localizedDescription) }
            }
        }
        if try !operations(batch: batch, limit: 1).isEmpty { outcome.batch = batch }
        try refreshDuplicateGroups()
        // Clones leave every path in place, so a fully cloned group stays; it is decided, so it is reviewed.
        for keep in clonedKeeps {
            if let group = try duplicateGroups(includeReviewed: true).first(where: { $0.members.contains { $0.id == keep } }) {
                try setDuplicateGroupReviewed(group.id, reviewed: true, now: now)
            }
        }
        return outcome
    }
}
