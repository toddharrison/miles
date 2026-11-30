import Foundation
import GRDB

/// What part of a root a scan covers.
public enum ScanScope: Equatable, Sendable {
    /// The whole root.
    case full
    /// One path under the root (relative, no leading slash): a file, or a directory and everything below it.
    /// A path that no longer exists means its rows are now missing. Used for file-change events.
    case subtree(String)
}

public struct ScanOptions: Sendable {
    /// How long a file may stay missing before its row is removed (data model: marked, not deleted).
    public var gracePeriod: TimeInterval
    public var now: @Sendable () -> Date
    /// Rows are written in transactions of this many files.
    public var batchSize: Int
    /// Called after each batch is written, with the number of files indexed so far in this scan. May run on any thread.
    public var progress: (@Sendable (Int) -> Void)?
    /// Checked before each directory is read. When it returns true the scan throws `CancellationError`: batches
    /// already written stay, and nothing is marked missing, since the walk did not finish.
    public var isCancelled: (@Sendable () -> Bool)?
    /// The home folder's Library, skipped (by identity) unless the root includes hidden folders (ADR 0022).
    public var homeLibraryPath: String?

    public init(gracePeriod: TimeInterval = 30 * 24 * 3600, batchSize: Int = 1000, now: @escaping @Sendable () -> Date = { Date() },
                progress: (@Sendable (Int) -> Void)? = nil, isCancelled: (@Sendable () -> Bool)? = nil,
                homeLibraryPath: String? = NSHomeDirectory() + "/Library") {
        self.gracePeriod = gracePeriod
        self.batchSize = batchSize
        self.now = now
        self.progress = progress
        self.isCancelled = isCancelled
        self.homeLibraryPath = homeLibraryPath
    }
}

public struct ScanResult: Equatable, Sendable {
    /// False if the root's drive is not mounted or the folder is gone. Nothing was changed.
    public var rootAvailable = true
    public var added = 0
    public var updated = 0
    public var unchanged = 0
    /// Rows re-matched to a moved or renamed file (tags and identity kept).
    public var moved = 0
    public var markedMissing = 0
    public var removed = 0
    /// What the scan covered.
    public var scope: ScanScope = .full
    /// Directories not read: iCloud placeholders, unreadable folders, other volumes. Files under them are left as they were.
    public var skippedDirectories: [String] = []
    /// The skipped directories Miles was not allowed to read, usually for want of Full Disk Access (P-1).
    public var unreadableDirectories: [String] = []
    /// True if so many directories were skipped that missing-file bookkeeping was not attempted.
    public var missingCheckSkipped = false

    /// True if the scan changed the index at all.
    public var hasChanges: Bool { added + updated + moved + markedMissing + removed > 0 }
}

extension Library {
    /// Walks a root (or part of it) and brings the `file` table in line with the disk. Reads metadata only:
    /// never file content (except to re-match a moved file by hash), never an iCloud download, and never
    /// anything that changes a user's files (ADR 0001).
    @discardableResult
    public func scan(rootID: Int64, scope: ScanScope = .full, fileSystem fs: FileSystem,
                     options: ScanOptions = ScanOptions()) throws -> ScanResult {
        try RootScan(library: self, rootID: rootID, scope: scope, fs: fs, options: options).run()
    }
}

private struct PendingEntry {
    var relativePath: String
    var name: String
    var path: String
    var meta: FileMetadata
    /// A folder indexed as one item (ADR 0022).
    var isFolder = false
}

private struct ExistingRow {
    var id: Int64
    var size: Int64
    var modified: Date
    var fileID: Int64
    var volumeID: String
    var icloudStatus: String
    var isFolder: Bool
    var created: Date?
}

private final class RootScan {
    let library: Library
    let rootID: Int64
    let scope: ScanScope
    let fs: FileSystem
    let options: ScanOptions
    let classifier = FileKind.Classifier()

    var result = ScanResult()
    var rootVolumeID = ""
    var rootPath = ""
    var exclusions = Exclusions()
    /// Identities of Miles' own folders (`Library.ownFolders`) that exist. By identity, not path, so a
    /// differently spelled or cased path to the same folder is still recognised.
    var ownFolders: Set<String> = []
    /// Index hidden folders and the home Library in this root (ADR 0022).
    var includeHidden = false
    var homeLibrary: String?
    var folderItems = FolderItemRules()
    var start = Date()
    var mayHaveCandidates = false
    var candidateRootPaths: [Int64: String?] = [:]

    init(library: Library, rootID: Int64, scope: ScanScope, fs: FileSystem, options: ScanOptions) {
        self.library = library
        self.rootID = rootID
        self.scope = scope
        self.fs = fs
        self.options = options
        result.scope = scope
    }

    // MARK: Run

    func run() throws -> ScanResult {
        guard let row = try library.database.read({ db in
            try Row.fetchOne(db, sql: "SELECT volumeID, relativePath, exclusions, includeHidden, folderItems FROM root WHERE id = ?", arguments: [rootID])
        }) else { throw LibraryError.invalidRoot("root \(rootID)") }

        let location = VolumeLocation(volumeID: row["volumeID"], relativePath: row["relativePath"])
        exclusions = Exclusions.decode(row["exclusions"])
        includeHidden = row["includeHidden"]
        folderItems = FolderItemRules.decode(row["folderItems"])
        rootVolumeID = location.volumeID

        var startRelative = ""
        if case .subtree(let sub) = scope {
            let parts = sub.split(separator: "/").filter { $0 != "." }
            guard !parts.contains("..") else { throw LibraryError.invalidRoot(sub) }
            startRelative = parts.joined(separator: "/")
        }

        // A root whose drive is unmounted or whose folder is gone is unavailable, not empty.
        // Marking its files missing here would be wrong, so change nothing.
        guard let path = location.resolve(fileSystem: fs),
              let rootMeta = try? fs.metadata(at: path), rootMeta.isDirectory, !rootMeta.isSymlink,
              fs.volume(containing: path)?.id == location.volumeID else {
            result.rootAvailable = false
            return result
        }
        rootPath = path
        ownFolders = Set(library.ownFolders.compactMap { try? fs.metadata(at: $0) }.filter(\.isDirectory).map(Self.identity))
        if !includeHidden, let home = options.homeLibraryPath, let meta = try? fs.metadata(at: home), meta.isDirectory {
            homeLibrary = Self.identity(meta)
        }
        return try walk(startRelative: startRelative)
    }

    private static func identity(_ meta: FileMetadata) -> String { "\(meta.volumeID):\(meta.fileID)" }

    private enum FolderRule { case walk, skip, oneItem }

    /// What the scan does with a folder below the root (ADR 0022): apps and Miles' own folders are never
    /// indexed, hidden folders and the home Library only when the root includes them, packages and folders the
    /// user marked are one item.
    private func rule(forFolder name: String, at relativePath: String, _ meta: FileMetadata) -> FolderRule {
        let id = Self.identity(meta)
        if ownFolders.contains(id) || Exclusions.isApplicationBundle(name: name) { return .skip }
        if !includeHidden && (name.hasPrefix(".") || id == homeLibrary) { return .skip }
        if Exclusions.isPackage(name: name, metadata: meta) || folderItems.match(name: name, relativePath: relativePath) != nil { return .oneItem }
        return .walk
    }

    private func folderItem(relativePath: String, name: String, path: String, meta: FileMetadata) -> PendingEntry {
        var meta = meta
        meta.size = 0       // not walked into, so its parts are not added up
        return PendingEntry(relativePath: relativePath, name: name, path: path, meta: meta, isFolder: true)
    }

    private func walk(startRelative: String) throws -> ScanResult {
        start = library.scanClock.next(after: options.now())
        mayHaveCandidates = try library.database.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM file WHERE lastSeen < ?)", arguments: [start]) ?? false
        }

        // Nothing under an excluded path is ever indexed, whatever started the scan: nor inside Miles' own data (its
        // database writes report as file events here), an app or a skipped hidden folder. A change inside a package
        // rescans the package's own row.
        var startRelative = startRelative
        var startIsFolderItem = false
        if !startRelative.isEmpty {
            var prefix = ""
            for component in startRelative.split(separator: "/") {
                prefix += (prefix.isEmpty ? "" : "/") + component
                let name = String(component)
                if exclusions.excludes(name: name, relativePath: prefix) { return result }
                guard let meta = try? fs.metadata(at: rootPath + "/" + prefix), meta.isDirectory, !meta.isSymlink else { continue }
                switch rule(forFolder: name, at: prefix, meta) {
                case .skip: return result
                case .oneItem: startRelative = prefix; startIsFolderItem = true
                case .walk: continue
                }
                break
            }
        }

        var skipped: [String] = []
        var unreadable: [String] = []
        func skip(_ relative: String, _ error: Error) {
            skipped.append(relative)
            if case FileSystemError.permissionDenied = error { unreadable.append(relative) }
        }
        var filesWritten = 0
        var buffer: [PendingEntry] = []
        let startPath = startRelative.isEmpty ? rootPath : rootPath + "/" + startRelative

        func flush() throws {
            guard !buffer.isEmpty else { return }
            let batch = buffer
            buffer.removeAll(keepingCapacity: true)
            try library.database.write { db in try self.write(batch, in: db) }
            filesWritten += batch.count
            options.progress?(filesWritten)
        }

        // The starting point (the root, a subtree directory, or a single file) is the first work item.
        var stack: [(path: String, relative: String)] = []
        do {
            let meta = try fs.metadata(at: startPath)
            if meta.isSymlink {
                // Not indexed, not followed.
            } else if meta.isDirectory && startIsFolderItem {
                buffer.append(folderItem(relativePath: startRelative, name: (startPath as NSString).lastPathComponent, path: startPath, meta: meta))
            } else if meta.isDirectory {
                if meta.isDataless || meta.volumeID != rootVolumeID { skipped.append(startRelative) }
                else { stack.append((startPath, startRelative)) }
            } else {
                let name = (startPath as NSString).lastPathComponent
                if !Exclusions.isIgnoredFileName(name) {
                    buffer.append(PendingEntry(relativePath: startRelative, name: name, path: startPath, meta: meta))
                }
            }
        } catch FileSystemError.notFound {
            // Gone: its rows become missing below.
        } catch {
            skip(startRelative, error)
        }

        while let (dir, relDir) = stack.popLast() {
            try Task.checkCancellation()
            if options.isCancelled?() == true { throw CancellationError() }
            let names: [String]
            do { names = try fs.contentsOfDirectory(at: dir) }
            catch FileSystemError.notFound { continue }
            catch { skip(relDir, error); continue }

            for name in names {
                if Exclusions.isIgnoredFileName(name) { continue }
                let path = dir + "/" + name
                let rel = relDir.isEmpty ? name : relDir + "/" + name
                if exclusions.excludes(name: name, relativePath: rel) { continue }
                let meta: FileMetadata
                do { meta = try fs.metadata(at: path) }
                catch FileSystemError.notFound { continue }
                catch { skip(rel, error); continue }
                if meta.isSymlink { continue }
                if meta.isDirectory {
                    // Another volume is not this root's.
                    if meta.volumeID != rootVolumeID { skipped.append(rel); continue }
                    switch rule(forFolder: name, at: rel, meta) {
                    case .skip:
                        continue
                    case .oneItem:
                        buffer.append(folderItem(relativePath: rel, name: name, path: path, meta: meta))
                        if buffer.count >= options.batchSize { try flush() }
                    case .walk:
                        // Listing a dataless directory could download it.
                        if meta.isDataless { skipped.append(rel) } else { stack.append((path, rel)) }
                    }
                } else {
                    buffer.append(PendingEntry(relativePath: rel, name: name, path: path, meta: meta))
                    if buffer.count >= options.batchSize { try flush() }
                }
            }
        }
        try flush()

        result.skippedDirectories = skipped.sorted()
        result.unreadableDirectories = unreadable.sorted()
        try markAndRemoveMissing(startRelative: startRelative, skipped: skipped)
        return result
    }

    // MARK: Writing a batch

    private func write(_ batch: [PendingEntry], in db: Database) throws {
        var existing: [String: ExistingRow] = [:]
        for chunk in batch.chunked(into: 500) {
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            var args: [DatabaseValueConvertible] = [rootID]
            args.append(contentsOf: chunk.map(\.relativePath))
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, relativePath, size, modified, fileID, volumeID, icloudStatus, isFolder, created
                FROM file WHERE rootID = ? AND relativePath IN (\(marks))
                """, arguments: StatementArguments(args))
            for row in rows {
                existing[row["relativePath"]] = ExistingRow(
                    id: row["id"], size: row["size"], modified: row["modified"],
                    fileID: row["fileID"], volumeID: row["volumeID"], icloudStatus: row["icloudStatus"], isFolder: row["isFolder"],
                    created: row["created"])
            }
        }

        var unchangedIDs: [Int64] = []
        for entry in batch {
            let status = entry.meta.isDataless ? "dataless" : "local"
            let kind = classifier.kind(forFileName: entry.name).rawValue
            let fileID = Int64(bitPattern: entry.meta.fileID)

            if let row = existing[entry.relativePath] {
                let sameContent = row.size == entry.meta.size
                    && abs(row.modified.timeIntervalSince(entry.meta.modified)) < 0.002
                    && row.fileID == fileID && row.volumeID == entry.meta.volumeID
                // A row indexed before creation dates were gets one now, without counting as changed content.
                let sameCreated = row.created == nil ? entry.meta.created == nil
                    : entry.meta.created.map { abs($0.timeIntervalSince(row.created!)) < 0.002 } ?? false
                if sameContent && row.icloudStatus == status && row.isFolder == entry.isFolder && sameCreated {
                    unchangedIDs.append(row.id)
                    result.unchanged += 1
                } else {
                    try updateRow(db, id: row.id, entry: entry, kind: kind, status: status, fileID: fileID,
                                  clearHashes: !sameContent || entry.isFolder)
                    result.updated += 1
                }
                continue
            }

            if mayHaveCandidates, let moved = try rematch(db, entry: entry) {
                try db.execute(sql: """
                    UPDATE file SET rootID = ?, relativePath = ?, volumeID = ?, fileID = ?, size = ?, modified = ?, kind = ?,
                        icloudStatus = ?, isFolder = ?, created = ?, lastSeen = ?, missingSince = NULL,
                        partialHash = CASE WHEN ? THEN partialHash END, fullHash = CASE WHEN ? THEN fullHash END
                    WHERE id = ?
                    """, arguments: [rootID, entry.relativePath, entry.meta.volumeID, fileID, entry.meta.size, entry.meta.modified,
                                     kind, status, entry.isFolder, entry.meta.created, start, moved.contentUnchanged && !entry.isFolder,
                                     moved.contentUnchanged && !entry.isFolder, moved.id])
                result.moved += 1
                continue
            }

            try db.execute(sql: """
                INSERT INTO file (rootID, relativePath, volumeID, fileID, size, modified, kind, icloudStatus, isFolder, created, firstSeen, lastSeen)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [rootID, entry.relativePath, entry.meta.volumeID, fileID, entry.meta.size, entry.meta.modified,
                                 kind, status, entry.isFolder, entry.meta.created, start, start])
            result.added += 1
        }

        for chunk in unchangedIDs.chunked(into: 500) {
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            var args: [DatabaseValueConvertible] = [start]
            args.append(contentsOf: chunk.map { $0 as DatabaseValueConvertible })
            // A file that reappeared at its old path is no longer missing.
            try db.execute(sql: "UPDATE file SET lastSeen = ?, missingSince = NULL WHERE id IN (\(marks))",
                           arguments: StatementArguments(args))
        }
    }

    private func updateRow(_ db: Database, id: Int64, entry: PendingEntry, kind: String, status: String,
                           fileID: Int64, clearHashes: Bool) throws {
        try db.execute(sql: """
            UPDATE file SET volumeID = ?, fileID = ?, size = ?, modified = ?, kind = ?, icloudStatus = ?, isFolder = ?, created = ?,
                lastSeen = ?, missingSince = NULL,
                partialHash = CASE WHEN ? THEN NULL ELSE partialHash END,
                fullHash = CASE WHEN ? THEN NULL ELSE fullHash END
            WHERE id = ?
            """, arguments: [entry.meta.volumeID, fileID, entry.meta.size, entry.meta.modified, kind, status, entry.isFolder, entry.meta.created, start,
                             clearHashes, clearHashes, id])
    }

    // MARK: Re-matching moved and renamed files

    private struct Match { var id: Int64; var contentUnchanged: Bool }

    /// A row not seen in this scan whose old path no longer exists, matching the new file by volume and
    /// file ID first, then by content hash (ADR 0001). Candidates on an unmounted drive are ignored:
    /// they have not vanished, we just cannot see them.
    private func rematch(_ db: Database, entry: PendingEntry) throws -> Match? {
        let fileID = Int64(bitPattern: entry.meta.fileID)

        let byIdentity = try Row.fetchAll(db, sql: """
            SELECT id, rootID, relativePath, size, modified FROM file
            WHERE volumeID = ? AND fileID = ? AND lastSeen < ?
            """, arguments: [entry.meta.volumeID, fileID, start])
        for row in byIdentity where hasVanished(db, rootID: row["rootID"], relativePath: row["relativePath"]) {
            let unchanged = (row["size"] as Int64) == entry.meta.size
                && abs((row["modified"] as Date).timeIntervalSince(entry.meta.modified)) < 0.002
            return Match(id: row["id"], contentUnchanged: unchanged)
        }

        // By content: only for readable local files with candidates of the same size that already have a hash.
        guard !entry.isFolder, !entry.meta.isDataless, entry.meta.size > 0 else { return nil }
        let bySize = try Row.fetchAll(db, sql: """
            SELECT id, rootID, relativePath, fullHash FROM file
            WHERE size = ? AND fullHash IS NOT NULL AND lastSeen < ?
            """, arguments: [entry.meta.size, start])
        let vanished = bySize.filter { hasVanished(db, rootID: $0["rootID"], relativePath: $0["relativePath"]) }
        guard !vanished.isEmpty, let hash = ContentHash.full(of: entry.path, fileSystem: fs) else { return nil }
        let same = vanished.filter { ($0["fullHash"] as Data) == hash }
        // Several vanished copies with this content: which one moved is a guess, so do not guess.
        guard same.count == 1 else { return nil }
        return Match(id: same[0]["id"], contentUnchanged: true)
    }

    private func hasVanished(_ db: Database, rootID candidateRoot: Int64, relativePath: String) -> Bool {
        guard let base = rootPathForCandidate(db, candidateRoot) else { return false }
        return !fs.exists(base + "/" + relativePath)
    }

    private func rootPathForCandidate(_ db: Database, _ id: Int64) -> String? {
        if let cached = candidateRootPaths[id] { return cached }
        var resolved: String?
        if id == rootID {
            resolved = rootPath
        } else if let row = try? Row.fetchOne(db, sql: "SELECT volumeID, relativePath FROM root WHERE id = ?", arguments: [id]) {
            resolved = VolumeLocation(volumeID: row["volumeID"], relativePath: row["relativePath"]).resolve(fileSystem: fs)
        }
        candidateRootPaths[id] = .some(resolved)
        return resolved
    }

    // MARK: Missing files

    private func markAndRemoveMissing(startRelative: String, skipped: [String]) throws {
        // Too many unreadable directories to express in one statement: leave missing-file bookkeeping alone.
        guard skipped.count <= 400 else { result.missingCheckSkipped = true; return }

        var unseen = "rootID = ? AND lastSeen < ?"
        var args: [DatabaseValueConvertible] = [rootID, start]
        if !startRelative.isEmpty {
            let prefix = startRelative + "/"
            unseen += " AND (relativePath = ? OR substr(relativePath, 1, ?) = ?)"
            args += [startRelative, prefix.unicodeScalars.count, prefix]
        }
        // Rows under a directory we did not read are unknown, not missing. Prefix match is
        // case-sensitive (substr, not LIKE) so a case-sensitive volume is not misread.
        for dir in skipped {
            if dir.isEmpty { result.missingCheckSkipped = true; return }
            let prefix = dir + "/"
            unseen += " AND NOT (relativePath = ? OR substr(relativePath, 1, ?) = ?)"
            args += [dir, prefix.unicodeScalars.count, prefix]
        }

        let cutoff = start.addingTimeInterval(-options.gracePeriod)
        try library.database.write { db in
            try db.execute(sql: "UPDATE file SET missingSince = ? WHERE \(unseen) AND missingSince IS NULL",
                           arguments: StatementArguments([start] + args))
            result.markedMissing = db.changesCount
            try db.execute(sql: "DELETE FROM file WHERE \(unseen) AND missingSince IS NOT NULL AND missingSince < ?",
                           arguments: StatementArguments(args + [cutoff]))
            result.removed = db.changesCount
        }
    }
}

extension Array {
    fileprivate func chunked(into size: Int) -> [ArraySlice<Element>] {
        stride(from: 0, to: count, by: size).map { self[$0 ..< Swift.min($0 + size, count)] }
    }
}

/// Hands out scan start times that strictly increase. Rows are marked seen with the scan's start
/// time (stored to the millisecond), so two scans in the same millisecond, as event-driven rescans
/// can be, must not share one or the second would treat the first's rows as already seen.
final class ScanClock: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast

    func next(after now: Date) -> Date {
        lock.withLock {
            let value = max(now, last.addingTimeInterval(0.002))
            last = value
            return value
        }
    }
}
