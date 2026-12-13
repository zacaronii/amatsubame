import Foundation
import GRDB

/// Identifies one cached page image (or per-chapter metadata, using a negative page).
public struct PageCacheKey: Hashable, Sendable, CustomStringConvertible {
    public var chapterId: Int
    public var page: Int

    public init(chapterId: Int, page: Int) {
        self.chapterId = chapterId
        self.page = page
    }

    /// Page dimensions for a chapter, cached so the reader can lay out offline.
    public static func dimensions(chapterId: Int) -> PageCacheKey {
        PageCacheKey(chapterId: chapterId, page: -1)
    }

    public var description: String { "kavita.\(chapterId).\(page)" }
}

struct PageCacheEntry: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "pageCache"
    var key: String
    var chapterId: Int
    var page: Int
    var filename: String
    var bytes: Int
    var lastAccessAt: Date
    var pinned: Bool
}

/// Disk cache for page images with an LRU index in SQLite. Pinned entries
/// (downloaded volumes) are never evicted or cleared.
public struct PageCacheStore: Sendable {
    public static let defaultLimit = 1024 * 1024 * 1024

    public let database: AppDatabase
    /// Where the files are: a folder, or the active server's root (Yomu) and its `Pages` folder.
    public let root: StorageRoot
    private let subfolder: String?
    public let limitBytes: Int
    public let now: @Sendable () -> Date

    public var directory: URL { subfolder.map { root.current.appending(path: $0) } ?? root.current }

    public init(
        database: AppDatabase,
        directory: URL,
        limitBytes: Int = PageCacheStore.defaultLimit,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.init(database: database, root: StorageRoot(directory), subfolder: nil, limitBytes: limitBytes, now: now)
    }

    /// In `root`'s `Pages` folder, wherever the root moves.
    public init(database: AppDatabase, root: StorageRoot, limitBytes: Int = PageCacheStore.defaultLimit,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.init(database: database, root: root, subfolder: "Pages", limitBytes: limitBytes, now: now)
    }

    private init(database: AppDatabase, root: StorageRoot, subfolder: String?, limitBytes: Int, now: @escaping @Sendable () -> Date) {
        self.database = database
        self.root = root
        self.subfolder = subfolder
        self.limitBytes = limitBytes
        self.now = now
    }

    private func fileURL(_ filename: String) -> URL {
        directory.appending(path: filename)
    }

    /// Returns cached data and marks it recently used. Drops index rows whose file vanished.
    public func data(for key: PageCacheKey) -> Data? {
        let id = key.description
        guard let entry = try? database.reader.read({ try PageCacheEntry.fetchOne($0, key: id) }) else { return nil }
        guard let data = try? Data(contentsOf: fileURL(entry.filename)) else {
            _ = try? database.writer.write { try PageCacheEntry.deleteOne($0, key: id) }
            return nil
        }
        let now = now()
        try? database.writer.write { db in
            try db.execute(sql: "UPDATE pageCache SET lastAccessAt = ? WHERE key = ?", arguments: [now, id])
        }
        return data
    }

    public func contains(_ key: PageCacheKey) -> Bool {
        (try? database.reader.read { try PageCacheEntry.exists($0, key: key.description) }) ?? false
    }

    /// The active generation, to hand back to `store` after a fetch (`ReaderNamespace.generation`).
    public func generation() -> Int? { ReaderNamespace.generation(database) }

    /// `started`: the generation the fetch began under; the page is dropped if a switch came since.
    public func store(_ data: Data, for key: PageCacheKey, pinned: Bool = false,
                      started: Int? = ReaderNamespace.workGeneration) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let filename = "\(key.chapterId)-\(key.page).bin"
        // Written beside, and moved into place with its row only if the work is still the active
        // server's (a page of a server switched away from mustn't replace this one's).
        let staged = fileURL(".\(filename).\(UUID().uuidString)")
        try data.write(to: staged, options: .atomic)
        defer { try? FileManager.default.removeItem(at: staged) }
        let now = now()
        try database.writer.write { db in
            guard try !ReaderNamespace.isStale(db, started: started) else { return }
            _ = try FileManager.default.replaceItemAt(fileURL(filename), withItemAt: staged)
            // Re-storing a downloaded page keeps it downloaded.
            let wasPinned = try Bool.fetchOne(db, sql: "SELECT pinned FROM pageCache WHERE key = ?", arguments: [key.description]) ?? false
            let entry = PageCacheEntry(
                key: key.description, chapterId: key.chapterId, page: key.page, filename: filename,
                bytes: data.count, lastAccessAt: now, pinned: pinned || wasPinned
            )
            try entry.save(db)
        }
        try evictIfNeeded()
    }

    /// Deletes least recently used unpinned entries until the unpinned total fits the limit.
    public func evictIfNeeded() throws {
        let doomed: [PageCacheEntry] = try database.writer.write { db in
            var total = try Int.fetchOne(db, sql: "SELECT COALESCE(SUM(bytes), 0) FROM pageCache WHERE pinned = 0") ?? 0
            guard total > limitBytes else { return [] }
            var doomed: [PageCacheEntry] = []
            let cursor = try PageCacheEntry
                .filter(Column("pinned") == false)
                .order(Column("lastAccessAt"), Column("key"))
                .fetchCursor(db)
            while total > limitBytes, let entry = try cursor.next() {
                doomed.append(entry)
                total -= entry.bytes
            }
            _ = try PageCacheEntry.deleteAll(db, keys: doomed.map(\.key))
            return doomed
        }
        for entry in doomed {
            try? FileManager.default.removeItem(at: fileURL(entry.filename))
        }
    }

    public func totalBytes() throws -> Int {
        try database.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COALESCE(SUM(bytes), 0) FROM pageCache") ?? 0
        }
    }

    /// Bytes of cached pages that aren't downloads (what "Clear" would free).
    public func unpinnedBytes() throws -> Int {
        try database.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COALESCE(SUM(bytes), 0) FROM pageCache WHERE pinned = 0") ?? 0
        }
    }

    /// Bytes stored for one chapter (pages and metadata).
    public func bytes(chapterId: Int) throws -> Int {
        try database.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COALESCE(SUM(bytes), 0) FROM pageCache WHERE chapterId = ?", arguments: [chapterId]) ?? 0
        }
    }

    /// Pages of a chapter already on the device (metadata entries excluded).
    public func cachedPages(chapterId: Int) throws -> Set<Int> {
        try database.reader.read { db in
            Set(try Int.fetchAll(db, sql: "SELECT page FROM pageCache WHERE chapterId = ? AND page >= 0", arguments: [chapterId]))
        }
    }

    /// Marks a chapter's cached entries as downloaded (never evicted) or back to ordinary cache.
    /// Not after a switch (`started`): it would pin the other server's chapter of that number.
    public func setPinned(chapterId: Int, _ pinned: Bool, started: Int? = ReaderNamespace.workGeneration) throws {
        try database.writer.write { db in
            guard try !ReaderNamespace.isStale(db, started: started) else { return }
            try db.execute(sql: "UPDATE pageCache SET pinned = ? WHERE chapterId = ?", arguments: [pinned, chapterId])
        }
        if !pinned { try evictIfNeeded() }
    }

    /// Deletes a chapter's entries, downloaded or not.
    public func remove(chapterId: Int) throws {
        let doomed: [PageCacheEntry] = try database.writer.write { db in
            let entries = try PageCacheEntry.filter(Column("chapterId") == chapterId).fetchAll(db)
            _ = try PageCacheEntry.filter(Column("chapterId") == chapterId).deleteAll(db)
            return entries
        }
        for entry in doomed {
            try? FileManager.default.removeItem(at: fileURL(entry.filename))
        }
    }

    /// Removes every unpinned entry.
    public func clear() throws {
        let doomed: [PageCacheEntry] = try database.writer.write { db in
            let entries = try PageCacheEntry.filter(Column("pinned") == false).fetchAll(db)
            _ = try PageCacheEntry.filter(Column("pinned") == false).deleteAll(db)
            return entries
        }
        for entry in doomed {
            try? FileManager.default.removeItem(at: fileURL(entry.filename))
        }
    }
}
