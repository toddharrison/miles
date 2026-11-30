import Foundation
import Testing
@testable import MilesCore

/// Deciding duplicate groups first and applying every decision in one previewed batch (UI-6), and exact copies
/// grouped by the folders they sit in (UI-9).
@Suite("Duplicate decisions in one batch")
struct DuplicateBatchTests {
    typealias Env = DuplicateTests.Env
    static func bytes(_ text: String, _ count: Int) -> Data { DuplicateTests.bytes(text, count: count) }

    /// Two exact groups (a, b and c, d) and a similar pair (p, q) with fingerprints one bit apart.
    func makeEnv() async throws -> Env {
        let e = try Env()
        e.add("x/a.jpg", Self.bytes("one", 100)); e.add("y/a.jpg", Self.bytes("one", 100))
        e.add("x/c.jpg", Self.bytes("two", 200)); e.add("y/c.jpg", Self.bytes("two", 200))
        e.add("p.jpg", Self.bytes("pp", 50)); e.add("q.jpg", Self.bytes("qqq", 60))
        try await e.hashEverything()
        for (name, hash) in [("p.jpg", UInt64(8)), ("q.jpg", UInt64(9))] {
            let file = try #require(try e.library.file(id: try e.id(name)))
            try e.library.storeFingerprint(hash, algorithm: DifferenceHasher().algorithm, fileID: file.id, size: file.size, modified: file.modified)
        }
        try e.library.refreshNearDuplicateGroups()
        return e
    }

    func near(_ e: Env) throws -> DuplicateGroup { try #require(try e.library.duplicateGroups().first { $0.kind == .near }) }

    @Test func manyDecisionsArePlannedTogetherAndAppliedAsOneUndoableBatch() async throws {
        let e = try await makeEnv()
        let a = try e.group(containing: "x/a.jpg"), c = try e.group(containing: "x/c.jpg"), n = try near(e)
        try e.library.addTag("trip", toFile: try e.id("y/a.jpg"))
        let decisions = [
            DuplicateDecision(groupID: a.id, choice: .keep(try e.id("x/a.jpg"), .trash), mergeTags: true),
            DuplicateDecision(groupID: c.id, choice: .keepAll, mergeTags: true),
            DuplicateDecision(groupID: n.id, choice: .keep(try e.id("p.jpg"), .trash), mergeTags: false),
        ]
        let plan = try e.library.planDuplicateDecisions(decisions, fileSystem: e.fs)
        #expect(plan.steps.map(\.path).sorted() == ["/Fake/photos/q.jpg", "/Fake/photos/y/a.jpg"])
        #expect(plan.bytesFreed == 160 && plan.reviewedGroupIDs == [c.id] && plan.refused.isEmpty)
        #expect(plan.tagsToMerge == ["general:trip"])
        #expect(e.fs.exists("/Fake/photos/y/a.jpg"), "planning changes nothing")

        let outcome = try e.library.applyDuplicateDecisions(plan, fileSystem: e.fs)
        #expect(outcome.failures.isEmpty && outcome.resolvedFileIDs.count == 2 && outcome.tagsMerged == 1)
        #expect(!e.fs.exists("/Fake/photos/y/a.jpg") && !e.fs.exists("/Fake/photos/q.jpg"))
        let batch = try #require(outcome.batch)
        #expect(try e.library.operations(batch: batch).count == 2, "one batch for every decision")
        #expect(try e.library.duplicateGroup(id: c.id)?.status == .reviewed)
        #expect(try e.library.tags(forFile: try e.id("x/a.jpg")).map(\.name.description) == ["general:trip"])

        _ = try e.library.undoBatch(batch, fileSystem: e.fs)
        #expect(e.fs.exists("/Fake/photos/y/a.jpg") && e.fs.exists("/Fake/photos/q.jpg"))
    }

    @Test func aCopyKeptByOneDecisionIsNeverTrashedByAnother() async throws {
        let e = try await makeEnv()
        let a = try e.group(containing: "x/a.jpg")
        let pa = try e.id("p.jpg")
        // A similar-image decision that would trash x/a.jpg, which the exact decision keeps. Build the conflict by hand.
        let decisions = [
            DuplicateDecision(groupID: a.id, choice: .keep(try e.id("x/a.jpg"), .trash), mergeTags: false),
            DuplicateDecision(groupID: a.id, choice: .keep(try e.id("y/a.jpg"), .trash), mergeTags: false),
            DuplicateDecision(groupID: try near(e).id, choice: .keep(pa, .trash), mergeTags: false),
        ]
        let plan = try e.library.planDuplicateDecisions(decisions, fileSystem: e.fs)
        // The second decision for the same group is refused rather than trashing the copy the first one keeps.
        #expect(plan.refused.map(\.groupID) == [a.id])
        #expect(plan.steps.map(\.path).sorted() == ["/Fake/photos/q.jpg", "/Fake/photos/y/a.jpg"])
        #expect(!plan.steps.contains { $0.fileID == (try? e.id("x/a.jpg")) })
    }

    @Test func aDecisionThatCannotBePlannedIsRefusedAndTheRestStillPlan() async throws {
        let e = try await makeEnv()
        let a = try e.group(containing: "x/a.jpg")
        let decisions = [
            DuplicateDecision(groupID: 9_999, choice: .keep(1, .trash), mergeTags: false),
            DuplicateDecision(groupID: a.id, choice: .keep(try e.id("p.jpg"), .trash), mergeTags: false),   // not in the group
            DuplicateDecision(groupID: try near(e).id, choice: .keep(try e.id("p.jpg"), .clone), mergeTags: false),
            DuplicateDecision(groupID: try e.group(containing: "x/c.jpg").id, choice: .keep(try e.id("y/c.jpg"), .trash), mergeTags: false),
        ]
        let plan = try e.library.planDuplicateDecisions(decisions, fileSystem: e.fs)
        #expect(plan.refused.count == 3)
        #expect(plan.refused.contains { $0.reason.contains("clone") }, "similar images are never cloned")
        #expect(plan.steps.map(\.path) == ["/Fake/photos/x/c.jpg"])
    }

    @Test func exactCopiesAreGroupedByTheFoldersTheyAreIn() async throws {
        let e = try await makeEnv()
        e.add("z/solo.jpg", Self.bytes("three", 300)); e.add("z/solo2.jpg", Self.bytes("three", 300))   // same folder: not a pair
        try await e.hashEverything()
        let groups = try e.library.duplicateGroups()
        let pairs = Library.folderPairs(in: groups)
        let pair = try #require(pairs.first)
        #expect(pairs.count == 1)
        #expect(pair.first == FolderRef(rootID: e.env.rootID, path: "x") && pair.second == FolderRef(rootID: e.env.rootID, path: "y"))
        #expect(pair.groupIDs.count == 2 && pair.bytes == 300)

        let decisions = pair.decisions(keeping: pair.second, action: .trash, mergeTags: true, groups: groups)
        #expect(decisions.count == 2)
        let plan = try e.library.planDuplicateDecisions(decisions, fileSystem: e.fs)
        #expect(plan.steps.map(\.path).sorted() == ["/Fake/photos/x/a.jpg", "/Fake/photos/x/c.jpg"])
        #expect(Library.folderPairs(in: groups, minimumShared: 3).isEmpty)
    }
}
