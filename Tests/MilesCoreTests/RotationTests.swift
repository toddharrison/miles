import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import MilesCore

@Suite("Rotating images on disk (ADR 0018)")
struct RotationTests {
    static func photo(_ w: Int = 4000, _ h: Int = 3000) -> Data { FakeTranscoder.make(width: w, height: h) }

    func rotate(_ e: ManagedTests.Env, _ ids: [Int64], turns: Int = 1, now: Date = Date()) throws -> (RotationPlan, RotationOutcome) {
        let plan = try e.library.planRotation(fileIDs: ids, quarterTurnsClockwise: turns, fileSystem: e.fs, transcoder: e.t)
        return (plan, try e.library.applyRotation(plan, fileSystem: e.fs, transcoder: e.t, holdback: ManagedTests.holdback, now: now))
    }

    @Test func previewChangesNothing() throws {
        let e = try ManagedTests.Env(managed: false, rule: nil)
        e.add("a.jpg", Self.photo()); try e.env.scan()
        let before = try e.bytes("/Fake/photos/a.jpg")
        let plan = try e.library.planRotation(fileIDs: [try e.id("a.jpg")], quarterTurnsClockwise: 1, fileSystem: e.fs, transcoder: e.t)
        #expect(plan.steps.count == 1 && plan.skipped.isEmpty)
        let ops = try e.library.operations()
        #expect(try e.bytes("/Fake/photos/a.jpg") == before && !e.fs.exists("/Fake/holdback") && ops.isEmpty)
    }

    @Test func rotatesInAnUnmanagedRootKeepingTheOriginalAndTags() throws {
        let e = try ManagedTests.Env(managed: false, rule: nil)
        e.add("a.jpg", Self.photo()); try e.env.scan()
        let id = try e.id("a.jpg")
        _ = try e.library.addTag("beach", toFile: id)
        let original = try e.bytes("/Fake/photos/a.jpg")
        let (_, outcome) = try rotate(e, [id])
        #expect(outcome.rotatedFileIDs == [id] && outcome.failures.isEmpty)
        let rotated = try e.bytes("/Fake/photos/a.jpg")
        #expect(rotated != original && e.t.inspect(rotated)?.width == 3000 && e.t.inspect(rotated)?.height == 4000)
        #expect(try e.library.heldOriginals().count == 1)
        #expect(try e.library.tags(forFile: id).map(\.name.display) == ["beach"])   // same row, tags stay
    }

    @Test func rotatingDropsTheStaleThumbnailSoItIsMadeAgain() throws {
        let e = try ManagedTests.Env(managed: false, rule: nil)
        e.add("a.jpg", Self.photo()); try e.env.scan()
        let id = try e.id("a.jpg")
        let path = e.library.thumbnailPath(fileID: id, size: .medium)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: URL(fileURLWithPath: path))
        let file = try #require(try e.library.file(id: id))
        try e.library.database.write { try $0.execute(sql: "INSERT INTO thumbnail (fileID, sourceSize, sourceModified, generatedAt) VALUES (?, ?, ?, ?)", arguments: [id, file.size, file.modified, Date()]) }
        let batch = try #require(try rotate(e, [id]).1.batch)
        #expect(!FileManager.default.fileExists(atPath: path))
        let rows = try e.library.database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM thumbnail WHERE fileID = ?", arguments: [id]) }
        #expect(rows == 0)
        // Undo changes the picture back, so that thumbnail is dropped too.
        try Data("old".utf8).write(to: URL(fileURLWithPath: path))
        _ = try e.library.undoBatch(batch, fileSystem: e.fs)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func aSmallRotationWithTheOriginalHeldAppliesAtOnce() throws {
        let e = try ManagedTests.Env(managed: false, rule: nil)
        e.add("a.jpg", Self.photo()); e.add("b.png", Data("not an image".utf8)); try e.env.scan()
        let one = try e.library.planRotation(fileIDs: [try e.id("a.jpg")], quarterTurnsClockwise: 1, fileSystem: e.fs, transcoder: e.t)
        #expect(one.appliesAtOnce)
        let withSkip = try e.library.planRotation(fileIDs: [try e.id("a.jpg"), try e.id("b.png")], quarterTurnsClockwise: 1, fileSystem: e.fs, transcoder: e.t)
        #expect(!withSkip.skipped.isEmpty && !withSkip.appliesAtOnce)
        try e.library.setHoldback(days: nil, releaseImmediately: true, forRoot: e.env.rootID)
        let released = try e.library.planRotation(fileIDs: [try e.id("a.jpg")], quarterTurnsClockwise: 1, fileSystem: e.fs, transcoder: e.t)
        #expect(released.originalsReleasedImmediately == 1 && !released.appliesAtOnce)
    }

    @Test func undoPutsTheOriginalBack() throws {
        let e = try ManagedTests.Env(managed: false, rule: nil)
        e.add("a.jpg", Self.photo()); try e.env.scan()
        let original = try e.bytes("/Fake/photos/a.jpg")
        let batch = try #require(try rotate(e, [try e.id("a.jpg")]).1.batch)
        let undo = try e.library.undoBatch(batch, fileSystem: e.fs)
        #expect(undo.undone == 1)
        #expect(try e.bytes("/Fake/photos/a.jpg") == original)
    }

    @Test func rootThatReleasesImmediatelySendsTheOriginalToTheTrash() throws {
        let e = try ManagedTests.Env(managed: false, rule: nil)
        try e.library.setHoldback(days: nil, releaseImmediately: true, forRoot: e.env.rootID)
        e.add("a.jpg", Self.photo()); try e.env.scan()
        let (plan, outcome) = try rotate(e, [try e.id("a.jpg")])
        let held = try e.library.heldOriginals()
        #expect(outcome.released == 1 && held.isEmpty)
        #expect(plan.originalsReleasedImmediately == 1, "the preview must be able to say undo will not bring the original back")
    }

    @Test func thePreviewKnowsWhenOriginalsAreHeld() throws {
        let e = try ManagedTests.Env(managed: false, rule: nil)
        e.add("a.jpg", Self.photo()); try e.env.scan()
        let plan = try e.library.planRotation(fileIDs: [try e.id("a.jpg")], quarterTurnsClockwise: 1, fileSystem: e.fs, transcoder: e.t)
        #expect(plan.originalsReleasedImmediately == 0 && plan.steps.first?.releasesOriginalImmediately == false)
    }

    @Test func skipsWhatCannotBeTurnedLosslesslyAndSaysWhy() throws {
        let e = try ManagedTests.Env(managed: false, rule: nil)
        e.add("raw.jpg", FakeTranscoder.make(width: 4000, height: 3000, format: "jpeg", raw: true))
        e.add("anim.jpg", FakeTranscoder.make(width: 4000, height: 3000, frames: 12))
        e.add("note.txt", Data("hello".utf8))
        try e.env.scan()
        let ids = try ["raw.jpg", "anim.jpg", "note.txt"].map { try e.id($0) }
        let plan = try e.library.planRotation(fileIDs: ids, quarterTurnsClockwise: 1, fileSystem: e.fs, transcoder: e.t)
        #expect(plan.steps.isEmpty && plan.skipped.count == 3)
        #expect(plan.skipped.contains { $0.reason == "not an image" })
    }

    @Test func aFileEvictedSinceTheLastScanIsSkippedAndNeverDownloaded() throws {
        let e = try ManagedTests.Env(managed: false, rule: nil)
        e.add("a.jpg", Self.photo()); try e.env.scan()
        e.fs.setDataless("/Fake/photos/a.jpg")   // iCloud evicted it; the index still says local
        let plan = try e.library.planRotation(fileIDs: [try e.id("a.jpg")], quarterTurnsClockwise: 1, fileSystem: e.fs, transcoder: e.t)
        #expect(plan.steps.isEmpty && plan.skipped.first?.reason.contains("not downloaded") == true)
        #expect(e.fs.downloads.isEmpty, "a preview must not read a placeholder's content")
    }

    @Test func theSameFileAskedForTwiceIsRotatedOnce() throws {
        let e = try ManagedTests.Env(managed: false, rule: nil)
        e.add("a.jpg", Self.photo()); try e.env.scan()
        let id = try e.id("a.jpg")
        let (plan, outcome) = try rotate(e, [id, id])
        #expect(plan.steps.count == 1 && outcome.rotatedFileIDs == [id] && outcome.failures.isEmpty)
    }

    @Test func refusesAFileThatChangedSinceThePreview() throws {
        let e = try ManagedTests.Env(managed: false, rule: nil)
        e.add("a.jpg", Self.photo()); try e.env.scan()
        let plan = try e.library.planRotation(fileIDs: [try e.id("a.jpg")], quarterTurnsClockwise: 1, fileSystem: e.fs, transcoder: e.t)
        let edited = Self.photo(100, 50)
        e.fs.overwrite("/Fake/photos/a.jpg", with: edited, modified: Date(timeIntervalSince1970: 5))
        let outcome = try e.library.applyRotation(plan, fileSystem: e.fs, transcoder: e.t, holdback: ManagedTests.holdback)
        #expect(outcome.rotatedFileIDs.isEmpty && outcome.failures.count == 1)
        #expect(try e.bytes("/Fake/photos/a.jpg") == edited)
    }

    @Test func fourQuarterTurnsIsNothingToDo() throws {
        let e = try ManagedTests.Env(managed: false, rule: nil)
        e.add("a.jpg", Self.photo()); try e.env.scan()
        #expect(try e.library.planRotation(fileIDs: [try e.id("a.jpg")], quarterTurnsClockwise: 4, fileSystem: e.fs, transcoder: e.t).isEmpty)
    }

    // MARK: Orientation arithmetic and the real ImageIO transcoder

    @Test func orientationTurnsCycleAndInvert() {
        for start in 1...8 {
            #expect(ImageOrientation.rotated(start, quarterTurnsClockwise: 4) == start)
            let there = ImageOrientation.rotated(start, quarterTurnsClockwise: 1)
            #expect(ImageOrientation.rotated(there, quarterTurnsClockwise: -1) == start)
            #expect(ImageOrientation.rotated(start, quarterTurnsClockwise: 2) == ImageOrientation.rotated(ImageOrientation.rotated(start, quarterTurnsClockwise: 1), quarterTurnsClockwise: 1))
        }
        #expect(ImageOrientation.rotated(1, quarterTurnsClockwise: 1) == 6)
        #expect(ImageOrientation.rotated(1, quarterTurnsClockwise: -1) == 8)
    }

    static func realImage(_ type: UTType) throws -> Data {
        let context = try #require(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        let out = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(dest))
        return out as Data
    }

    @Test(arguments: [UTType.jpeg, UTType.png]) func imageIORotatesByOrientationOnlyAndKeepsPixels(type: UTType) throws {
        let data = try Self.realImage(type)
        let t = ImageIOTranscoder()
        let once = try t.rotated(data, quarterTurnsClockwise: 1)
        func orientation(_ d: Data) -> Int? {
            CGImageSourceCreateWithData(d as CFData, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }?[kCGImagePropertyOrientation] as? Int
        }
        #expect(orientation(once) == 6)
        #expect(t.inspect(once)?.width == 40 && t.inspect(once)?.height == 20)   // pixels untouched
        #expect(orientation(try t.rotated(once, quarterTurnsClockwise: -1)) ?? 1 == 1)
        #expect(orientation(try t.rotated(once, quarterTurnsClockwise: 1)) == 3)
    }
}
