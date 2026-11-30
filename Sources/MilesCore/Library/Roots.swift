import Foundation
import GRDB

public struct RootRecord: Equatable, Identifiable, Sendable {
    public var id: Int64
    public var location: VolumeLocation
    public var mode: String
    /// User exclusions (see `Exclusions`). App-owned library packages are always excluded on top of these.
    public var exclusions: [String] = []
    /// Opt-in: also index hidden folders (names starting with a dot) and the home folder's Library (ADR 0022). Off by default.
    public var includeHidden: Bool = false
    /// Folders indexed as one item by the user's choice (IDX-14): patterns, see `FolderItemRules`.
    public var folderItems: [String] = []
    /// Opt-in: download evicted images once to build thumbnails (ADR 0011). Off by default.
    public var fetchOnce: Bool = false
    /// Image standardization rule (ADR 0006). Nil until the user sets one; only a managed root may have one run.
    public var standardization: StandardizationRule? = nil
    /// Days an original stays in the holdback after a standardization run (default 30).
    public var holdbackDays: Int = 30
    /// Opt-in default: send originals to the Trash right after a run, so there is no holdback.
    public var releaseImmediately: Bool = false
    /// AI suggestions at or above this confidence are accepted without review (ADR 0010). Nil: all wait in the review queue.
    public var autoAcceptThreshold: Double? = nil
    /// File kinds the LLM/VLM layer may run on in this root. Empty (the default) means layer 4 is off here.
    public var layer4Kinds: Set<FileKind> = []
    public var isManaged: Bool { mode == "managed" }
}

extension Library {
    /// Folders that hold Miles' own data rather than the user's files: this library's folder (database,
    /// thumbnails, backups, lock), the boot volume's holdback of originals, and other registered libraries' folders
    /// (IDX-8). They are never indexed, even inside a root. A root can never be this library's folder or the holdback.
    /// A drive's holdback is skipped by name (`Exclusions`).
    var ownFolders: [String] { [directory, HoldbackLocator.bootVolumeBase()] + otherLibraryFolders }

    /// True if `path` is one of Miles' own folders or inside one. Paths are compared in canonical form.
    func isInsideOwnFolder(_ path: String) -> Bool {
        let path = normalizedEventPath(path)
        return ownFolders.map(normalizedEventPath).contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// Registers a directory as an unmanaged root (ADR 0001). Refuses a root that overlaps, is nested
    /// in, or contains any existing root, in this library or in any other registered library
    /// (ADR 0012). If another library cannot be read, the root is refused rather than risk an overlap.
    @discardableResult
    public func addRoot(at path: String, fileSystem fs: FileSystem, registry: LibraryRegistry) throws -> RootRecord {
        let path = canonicalPath(path)
        guard let meta = try? fs.metadata(at: path), meta.isDirectory else { throw LibraryError.invalidRoot(path) }
        // A root may contain an app-owned library (it is skipped) but never be one or sit inside one (ADR 0004).
        guard !Exclusions.isInsideAppOwnedPackage(path) else { throw LibraryError.appOwnedLibrary(path) }
        // A root may contain the library folder (the scanner skips it) but never be it or sit inside it.
        guard !isInsideOwnFolder(path) else { throw LibraryError.insideMilesData(path) }
        guard let candidate = VolumeLocation.make(path: path, fileSystem: fs) else {
            throw LibraryError.locationUnavailable(path)
        }

        for existing in try roots() where existing.location.overlaps(candidate) {
            throw LibraryError.overlappingRoot(candidate: path, existing: existing.location.relativePath, inLibrary: nil)
        }
        for other in try registry.rootsOfOtherLibraries(excluding: id, fileSystem: fs) where other.location.overlaps(candidate) {
            throw LibraryError.overlappingRoot(candidate: path, existing: other.location.relativePath, inLibrary: other.library)
        }

        let id = try database.write { db -> Int64 in
            try db.execute(sql: "INSERT INTO root (volumeID, relativePath, mode, createdAt) VALUES (?, ?, 'unmanaged', ?)",
                           arguments: [candidate.volumeID, candidate.relativePath, Date()])
            return db.lastInsertedRowID
        }
        return RootRecord(id: id, location: candidate, mode: "unmanaged")
    }

    public func roots() throws -> [RootRecord] {
        try database.read { db in
            try Row.fetchAll(db, sql: "SELECT id, volumeID, relativePath, mode, exclusions, includeHidden, folderItems, fetchOnce, standardization, holdbackDays, releaseImmediately, autoAcceptThreshold, layer4Kinds FROM root ORDER BY id").map {
                RootRecord(id: $0["id"], location: VolumeLocation(volumeID: $0["volumeID"], relativePath: $0["relativePath"]),
                           mode: $0["mode"], exclusions: Exclusions.decode($0["exclusions"]).userPatterns, includeHidden: $0["includeHidden"],
                           folderItems: FolderItemRules.decode($0["folderItems"]).patterns,
                           fetchOnce: $0["fetchOnce"], standardization: StandardizationRule.decode($0["standardization"]),
                           holdbackDays: $0["holdbackDays"], releaseImmediately: $0["releaseImmediately"],
                           autoAcceptThreshold: $0["autoAcceptThreshold"], layer4Kinds: Self.decodeKinds($0["layer4Kinds"]))
            }
        }
    }

    /// Stops indexing a root and forgets its file records (cascade). Only Miles' own index data is
    /// removed; nothing on disk is touched. Returns how many file records were dropped.
    @discardableResult
    public func removeRoot(id rootID: Int64) throws -> Int {
        // Dropping a root cascades to its files and their tags: a bulk change to Miles' data (ADR 0005).
        // The snapshot is taken only when there is something to lose, and a failed snapshot stops the removal.
        let hasRecords = try database.read { try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM file WHERE rootID = ?)", arguments: [rootID]) } ?? false
        if hasRecords { try backupBeforeBulkOperation() }
        return try database.write { db in
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM root WHERE id = ?)", arguments: [rootID]) == true else {
                throw LibraryError.invalidRoot("root \(rootID)")
            }
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM file WHERE rootID = ?", arguments: [rootID]) ?? 0
            try db.execute(sql: "DELETE FROM root WHERE id = ?", arguments: [rootID])
            return count
        }
    }

    /// Replaces a root's user exclusions. Files already indexed under a newly excluded path are not
    /// seen by the next scan, so they become missing and are removed after the grace period.
    public func setExclusions(_ patterns: [String], forRoot rootID: Int64) throws {
        let json = Exclusions(userPatterns: patterns).json
        try database.write { db in
            try db.execute(sql: "UPDATE root SET exclusions = ? WHERE id = ?", arguments: [json, rootID])
            guard db.changesCount == 1 else { throw LibraryError.invalidRoot("root \(rootID)") }
        }
    }

    /// Replaces the patterns of folders a root keeps as one item (IDX-14). The next scan applies them: a newly matched
    /// folder gets one row and its files are marked missing; a folder no longer matched has its contents indexed again.
    public func setFolderItemPatterns(_ patterns: [String], forRoot rootID: Int64) throws {
        try database.write { db in
            try db.execute(sql: "UPDATE root SET folderItems = ? WHERE id = ?", arguments: [FolderItemRules(patterns: patterns).json, rootID])
            guard db.changesCount == 1 else { throw LibraryError.invalidRoot("root \(rootID)") }
        }
    }

    /// Marks one folder, by its path relative to the root, as one item. Scan that path afterwards to apply it.
    public func markFolderAsOneItem(rootID: Int64, relativePath: String) throws {
        guard let path = Self.cleanRelativePath(relativePath) else { throw LibraryError.invalidRoot(relativePath) }
        guard let root = try roots().first(where: { $0.id == rootID }) else { throw LibraryError.invalidRoot("root \(rootID)") }
        try setFolderItemPatterns(root.folderItems + [FolderItemRules.exactPattern(path)], forRoot: rootID)
    }

    /// Undoes `markFolderAsOneItem`. Refuses a folder that a broader pattern matches, or that was never marked.
    /// Scan that path afterwards to index its contents again.
    public func unmarkFolderItem(rootID: Int64, relativePath: String) throws {
        guard let root = try roots().first(where: { $0.id == rootID }) else { throw LibraryError.invalidRoot("root \(rootID)") }
        let exact = FolderItemRules.exactPattern(relativePath)
        if root.folderItems.contains(exact) {
            try setFolderItemPatterns(root.folderItems.filter { $0 != exact }, forRoot: rootID)
            return
        }
        let name = (relativePath as NSString).lastPathComponent
        if let pattern = FolderItemRules(patterns: root.folderItems).match(name: name, relativePath: relativePath) {
            throw LibraryError.folderItemByRule(path: relativePath, pattern: pattern)
        }
        throw LibraryError.notMarkedAsOneItem(relativePath)
    }

    /// Turns indexing of hidden folders and the home Library on or off for a root (ADR 0022). The next scan
    /// applies it: folders newly skipped have their files marked missing, as an exclusion's are.
    public func setIncludeHidden(_ include: Bool, forRoot rootID: Int64) throws {
        try database.write { db in
            try db.execute(sql: "UPDATE root SET includeHidden = ? WHERE id = ?", arguments: [include, rootID])
            guard db.changesCount == 1 else { throw LibraryError.invalidRoot("root \(rootID)") }
        }
    }
}

extension Library {
    static func decodeKinds(_ json: String?) -> Set<FileKind> {
        guard let json, let data = json.data(using: .utf8), let names = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(names.compactMap(FileKind.init(rawValue:)))
    }

    /// Sets (or with nil clears) the confidence above which AI suggestions in this root are accepted without review.
    public func setAutoAcceptThreshold(_ threshold: Double?, forRoot rootID: Int64) throws {
        if let threshold, !(0...1).contains(threshold) { throw SuggestionError.invalidThreshold(threshold) }
        try database.write { db in
            try db.execute(sql: "UPDATE root SET autoAcceptThreshold = ? WHERE id = ?", arguments: [threshold, rootID])
            guard db.changesCount == 1 else { throw LibraryError.invalidRoot("root \(rootID)") }
        }
    }

    /// Chooses which file kinds the LLM/VLM layer may run on in a root. Empty turns layer 4 off there (ADR 0010).
    public func setLayer4Kinds(_ kinds: Set<FileKind>, forRoot rootID: Int64) throws {
        let json = String(decoding: try JSONEncoder().encode(kinds.map(\.rawValue).sorted()), as: UTF8.self)
        try database.write { db in
            try db.execute(sql: "UPDATE root SET layer4Kinds = ? WHERE id = ?", arguments: [json, rootID])
            guard db.changesCount == 1 else { throw LibraryError.invalidRoot("root \(rootID)") }
        }
    }
}

public struct IndexedFile: Equatable, Identifiable, Sendable {
    public var id: Int64
    public var rootID: Int64
    public var relativePath: String
    public var size: Int64
    public var modified: Date
    public var kind: String?
    public var icloudStatus: String
    public var missingSince: Date?
    /// A folder indexed as one item (a package, ADR 0022). Its size is 0 and nothing reads its content.
    public var isFolder: Bool = false
    /// When the file was created, if the filesystem records it (IDX-9).
    public var created: Date? = nil
}

extension Library {
    /// Indexed files, ordered by root then path. Missing files are left out unless asked for.
    public func files(rootID: Int64? = nil, includeMissing: Bool = false, folders: FolderFilter = FolderFilter(), underFolder: String? = nil, limit: Int? = nil) throws -> [IndexedFile] {
        try database.read { db in
            var sql = "SELECT \(Self.indexedFileColumns) FROM file WHERE 1=1"
            var args: [DatabaseValueConvertible] = []
            if let rootID { sql += " AND rootID = ?"; args.append(rootID) }
            // Files in this folder and below, by exact prefix (no LIKE, so `%` and `_` in names are safe).
            if let folder = underFolder, !folder.isEmpty {
                let prefix = folder + "/"
                sql += " AND substr(relativePath, 1, ?) = ?"
                args += [prefix.unicodeScalars.count, prefix] as [DatabaseValueConvertible]
            }
            if !includeMissing { sql += " AND missingSince IS NULL" }
            if let clause = folders.sqlClause() { sql += " AND " + clause.sql; args += clause.arguments }
            sql += " ORDER BY rootID, relativePath"
            if let limit { sql += " LIMIT ?"; args.append(limit) }
            return try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args)).map(Self.indexedFile)
        }
    }

    public func fileCount(rootID: Int64? = nil, includeMissing: Bool = false) throws -> Int {
        try database.read { db in
            var sql = "SELECT COUNT(*) FROM file WHERE 1=1"
            var args: [DatabaseValueConvertible] = []
            if let rootID { sql += " AND rootID = ?"; args.append(rootID) }
            if !includeMissing { sql += " AND missingSince IS NULL" }
            return try Int.fetchOne(db, sql: sql, arguments: StatementArguments(args)) ?? 0
        }
    }
}
