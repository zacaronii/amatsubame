import Foundation
import GRDB

/// The last page shown on this device for a Kavita chapter. Written on every
/// page turn; the outbox carries it to the server.
public struct LocalReadingProgress: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "kavitaReadingProgress"

    public var chapterId: Int
    public var seriesId: Int
    public var volumeId: Int
    public var libraryId: Int
    /// 0-based index of the page on screen.
    public var page: Int
    public var pages: Int
    public var updatedAt: Date
    /// Where on the page, for books: Kavita's `bookScrollId` (an XPath).
    public var scrollId: String?
    /// Characters read in the volume, for books: the reader's own count, so the series page
    /// can show the same percentage as the reader.
    public var characters: Int?

    public init(
        chapterId: Int, seriesId: Int, volumeId: Int, libraryId: Int, page: Int, pages: Int, updatedAt: Date, scrollId: String? = nil,
        characters: Int? = nil
    ) {
        self.chapterId = chapterId
        self.seriesId = seriesId
        self.volumeId = volumeId
        self.libraryId = libraryId
        self.page = page
        self.pages = pages
        self.updatedAt = updatedAt
        self.scrollId = scrollId
        self.characters = characters
    }
}

extension LocalReadingProgress {
    /// Kavita counts pages read: the page on screen, except that reaching the last page counts
    /// all `pages`, which is what marks the chapter read. A book's "pages" are its sections, and
    /// its last one can be long: in it, it's in progress (its place kept), and read only once
    /// its end is reached, saved as one past the last section (`pages`).
    public static func pagesRead(forPage page: Int, pages: Int, isBook: Bool = false) -> Int {
        guard pages > 0 else { return 0 }
        if page >= pages { return pages }
        if page == pages - 1 { return isBook ? pages - 1 : pages }
        return max(page, 0)
    }

    /// Whether this is a book's place: the book reader saves characters read with it (rows
    /// from before it did keep the old rule, the last section read).
    public var isBook: Bool { characters != nil }

    /// This row as Kavita's pages read.
    public var pagesRead: Int { Self.pagesRead(forPage: page, pages: pages, isBook: isBook) }

    /// The one rule for whose place a chapter is at, used by the series page, a reading list and
    /// the reader's start: this device's while it has a change for the chapter (or its series)
    /// not sent yet (`unsent`: waiting, backing off, held or being sent; at a reader's start, only
    /// a change the sender will still send, `KavitaProgressCheck.queuedChangeStillGoes`), so what
    /// was read here offline is what's shown while it waits; whether it reaches Kavita is the
    /// sender's call by when it was made. Otherwise the newer of the two, so a chapter marked
    /// unread (or read less far) elsewhere shows here too. Kavita without a date (never read
    /// there): this device's.
    public static func devicesPlaceWins(localAt: Date?, kavitaAt: Date?, unsent: Bool) -> Bool {
        if unsent { return true }
        guard let kavitaAt else { return true }
        guard let localAt else { return false }
        return localAt > kavitaAt
    }

    /// A chapter's pages read by that rule. Kavita's count without a date (an older cache) can't
    /// be weighed: the larger of the two, as before.
    public static func pagesRead(kavita: Int, kavitaAt: Date?, local: Int, localAt: Date?, pages: Int, unsent: Bool) -> Int {
        let local = min(local, pages)
        if kavitaAt == nil, !unsent { return max(kavita, local) }
        return devicesPlaceWins(localAt: localAt, kavitaAt: kavitaAt, unsent: unsent) ? local : kavita
    }

    /// The outbox keys a change to this chapter's progress is queued under (the chapter's page
    /// turns and marks, and its series' marks).
    public static func progressKeys(chapterId: Int, seriesId: Int) -> [String] {
        ["kavita.chapter.\(chapterId)", "kavita.series.\(seriesId)"]
    }
}

public struct ReadingProgressStore: Sendable {
    public let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    public func progress(chapterId: Int) throws -> LocalReadingProgress? {
        try database.reader.read { try LocalReadingProgress.fetchOne($0, key: chapterId) }
    }

    /// Every chapter of a series read on this device.
    public func progress(seriesId: Int) throws -> [LocalReadingProgress] {
        try database.reader.read { try LocalReadingProgress.filter(Column("seriesId") == seriesId).fetchAll($0) }
    }

    public func save(_ progress: LocalReadingProgress) throws {
        try save(progress, started: ReaderNamespace.workGeneration)
    }

    /// Saves unless work begun under generation `started` was overtaken by a switch; returns
    /// whether it saved.
    @discardableResult
    public func save(_ progress: LocalReadingProgress, started: Int?) throws -> Bool {
        try database.writer.write { db in
            guard try !ReaderNamespace.isStale(db, started: started) else { return false }
            try progress.save(db)
            return true
        }
    }

    /// The active namespace generation (a reader notes it when it opens).
    public func generation() -> Int? {
        try? database.reader.read { try ReaderNamespace.active($0).generation }
    }

    /// The same, read once (before the observation's first value).
    public func places(seriesId: Int) throws -> DevicePlaces {
        try database.reader.read { db in
            DevicePlaces(rows: try LocalReadingProgress.filter(Column("seriesId") == seriesId).fetchAll(db),
                         unsentKeys: try OutboxStore.unsentProgressKeys(db))
        }
    }

    /// A series' progress rows on this device and the progress changes not sent yet, whenever
    /// either changes (a page turned, a mark, a change sent or skipped).
    public func observePlaces(seriesId: Int) -> AsyncThrowingStream<DevicePlaces, any Error> {
        database.values { db in
            DevicePlaces(rows: try LocalReadingProgress.filter(Column("seriesId") == seriesId).fetchAll(db),
                         unsentKeys: try OutboxStore.unsentProgressKeys(db))
        }
    }

    /// Most recently read chapters, one per series, for the offline Continue Reading shelf.
    public func recentlyRead(limit: Int = 20) throws -> [LocalReadingProgress] {
        try database.reader.read { db in
            try LocalReadingProgress.fetchAll(db, sql: """
                SELECT p.* FROM kavitaReadingProgress p
                WHERE p.updatedAt = (SELECT MAX(updatedAt) FROM kavitaReadingProgress WHERE seriesId = p.seriesId)
                ORDER BY p.updatedAt DESC LIMIT ?
                """, arguments: [limit])
        }
    }
}

/// This device's progress rows for a series and the queue's unsent progress keys.
public struct DevicePlaces: Equatable, Sendable {
    public var rows: [LocalReadingProgress]
    public var unsentKeys: Set<String>

    public init(rows: [LocalReadingProgress], unsentKeys: Set<String>) {
        self.rows = rows
        self.unsentKeys = unsentKeys
    }

    /// The chapters with a change not sent yet.
    public func unsentChapters(seriesId: Int) -> Set<Int> {
        if unsentKeys.contains("kavita.series.\(seriesId)") { return Set(rows.map(\.chapterId)) }
        return Set(rows.map(\.chapterId).filter { unsentKeys.contains("kavita.chapter.\($0)") })
    }
}
