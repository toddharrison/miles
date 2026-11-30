import CryptoKit
import Foundation

/// One image in a rotation preview.
public struct PlannedRotation: Equatable, Sendable {
    public var fileID: Int64
    public var path: String
    public var oldBytes: Int64
    public var newBytes: Int64
    /// Hash of the content that was previewed. Apply refuses a file that no longer matches it.
    public var originalHash: Data
    /// The file's root sends originals to the Trash right after the run, so undo will not restore this one.
    public var releasesOriginalImmediately: Bool
}

/// The preview of rotating images (ADR 0018). Nothing has changed when you hold one.
public struct RotationPlan: Sendable {
    public let quarterTurnsClockwise: Int
    public let steps: [PlannedRotation]
    public let skipped: [(fileID: Int64, path: String, reason: String)]
    public var isEmpty: Bool { steps.isEmpty }
    /// How many originals go straight to the Trash rather than waiting in the holdback. The preview must say so (ADR 0006).
    public var originalsReleasedImmediately: Int { steps.filter(\.releasesOriginalImmediately).count }
    /// Up to 20 images, nothing skipped, every original kept in the holdback: it applies at once and is reported with
    /// Undo (ADR 0023). A root that releases originals immediately is previewed, since Undo could not bring them back.
    public var appliesAtOnce: Bool {
        (1...TrashPlan.atOnceLimit).contains(steps.count) && skipped.isEmpty && originalsReleasedImmediately == 0
    }
}

public struct RotationOutcome: Sendable {
    public var batch: String?
    public var rotatedFileIDs: [Int64] = []
    public var failures: [(fileID: Int64, reason: String)] = []
    /// Originals sent to the Trash because the root releases immediately.
    public var released = 0
}

extension Library {
    static let maxRotationBatch = 500

    /// Previews turning images. Reads each local image to check it can be turned losslessly; changes nothing and
    /// never downloads. Allowed in any root: it is an explicit, previewed, journaled user action (ADR 0007, 0018).
    public func planRotation(fileIDs: [Int64], quarterTurnsClockwise turns: Int, fileSystem fs: FileSystem,
                             transcoder: ImageTranscoder) throws -> RotationPlan {
        var steps: [PlannedRotation] = []
        var skipped: [(fileID: Int64, path: String, reason: String)] = []
        guard turns % 4 != 0 else { return RotationPlan(quarterTurnsClockwise: turns, steps: [], skipped: []) }
        let releasing = Set(try roots().filter(\.releaseImmediately).map(\.id))
        var seen = Set<Int64>()
        let fileIDs = fileIDs.filter { seen.insert($0).inserted }
        for id in fileIDs.prefix(Self.maxRotationBatch) {
            guard let file = try file(id: id) else { skipped.append((id, "file \(id)", "not indexed")); continue }
            let name = file.relativePath
            guard file.missingSince == nil else { skipped.append((id, name, "missing")); continue }
            guard file.kind == FileKind.image.rawValue else { skipped.append((id, name, "not an image")); continue }
            let notDownloaded = "not downloaded; Miles does not download files to act on them"
            guard file.icloudStatus == "local" else { skipped.append((id, name, notDownloaded)); continue }
            guard let path = try? absolutePath(of: file, fileSystem: fs), let live = try? fs.metadata(at: path),
                  !live.isDirectory, !live.isSymlink else {
                skipped.append((id, name, "cannot be read (is the drive connected?)")); continue
            }
            // The index may be behind the disk: reading a file iCloud has evicted since the last scan would download it.
            guard !live.isDataless else { skipped.append((id, name, notDownloaded)); continue }
            guard let data = try? fs.readFile(at: path) else {
                skipped.append((id, name, "cannot be read (is the drive connected?)")); continue
            }
            do {
                let out = try transcoder.rotated(data, quarterTurnsClockwise: turns)
                steps.append(PlannedRotation(fileID: id, path: path, oldBytes: Int64(data.count), newBytes: Int64(out.count),
                                             originalHash: Data(SHA256.hash(data: data)),
                                             releasesOriginalImmediately: releasing.contains(file.rootID)))
            } catch {
                skipped.append((id, name, "this format cannot be turned without re-encoding"))
            }
        }
        if fileIDs.count > Self.maxRotationBatch {
            skipped.append((0, "\(fileIDs.count - Self.maxRotationBatch) more files", "rotate at most \(Self.maxRotationBatch) at a time"))
        }
        return RotationPlan(quarterTurnsClockwise: turns, steps: steps, skipped: skipped)
    }

    /// Runs a previewed rotation. Each file is verified again just before it is touched, rotated, and swapped in
    /// with its original moved to the holdback, for the retention its root sets. Each file succeeds or fails alone.
    /// Journaled first and undoable until the original is released.
    public func applyRotation(_ plan: RotationPlan, fileSystem fs: FileSystem, transcoder: ImageTranscoder,
                              holdback: HoldbackLocator, now: Date = Date()) throws -> RotationOutcome {
        var outcome = RotationOutcome()
        guard !plan.steps.isEmpty else { return outcome }
        if plan.steps.count > 1 { _ = try backupBeforeBulkOperation(now: now) }   // refuses to go on if the backup fails
        let roots = try roots()
        let batch = UUID().uuidString
        var releaseNow: [Int64] = []
        for step in plan.steps {
            do {
                guard let row = try file(id: step.fileID), let root = roots.first(where: { $0.id == row.rootID }) else {
                    throw OperationError.refused("file \(step.fileID) is not indexed")
                }
                // What was previewed is what happens: a root switched to immediate release since then does not apply here.
                let immediate = step.releasesOriginalImmediately
                let until = immediate ? now : now.addingTimeInterval(TimeInterval(root.holdbackDays) * 86_400)
                let file = try verifiedFile(id: step.fileID, expectedHash: step.originalHash, fileSystem: fs)
                guard let volume = fs.volume(containing: file.path) else { throw OperationError.refused("the drive holding \(file.path) is not available") }
                let out: Data
                do { out = try transcoder.rotated(try fs.readFile(at: file.path), quarterTurnsClockwise: plan.quarterTurnsClockwise) }
                catch { throw OperationError.refused("could not turn \(file.path) without re-encoding") }
                let opID = try replaceKeepingOriginal(file, with: out, volume: volume, batch: batch, holdback: holdback, holdbackUntil: until, fileSystem: fs, now: now)
                if immediate { releaseNow.append(opID) }
                outcome.rotatedFileIDs.append(step.fileID)
            } catch {
                outcome.failures.append((step.fileID, error.localizedDescription))
            }
        }
        if try !operations(batch: batch, limit: 1).isEmpty { outcome.batch = batch }
        if !releaseNow.isEmpty { outcome.released = try releaseOriginals(operationIDs: releaseNow, fileSystem: fs, now: now).released }
        try refreshDuplicateGroups()
        return outcome
    }
}
