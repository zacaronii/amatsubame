import Foundation
import GRDB

/// What the device keeps of a show or film on the watch list, so the row can show it (offline
/// too, and before Jellyfin has an addition).
public struct WatchListItem: Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var name: String
    /// Jellyfin's type: "Series" or "Movie" (other apps may also add "Season" or "Episode").
    public var type: String
    public var productionYear: Int?
    /// The poster's image tag, when it has one.
    public var imageTag: String?
    /// For a season or episode another app added: its show.
    public var seriesId: String?
    public var seriesName: String?
    /// Jellyfin's watched mark, and a show's unwatched episodes, as last listed.
    public var played: Bool?
    public var unplayedItemCount: Int?

    public init(id: String, name: String, type: String, productionYear: Int? = nil, imageTag: String? = nil,
                seriesId: String? = nil, seriesName: String? = nil, played: Bool? = nil, unplayedItemCount: Int? = nil) {
        self.id = id
        self.name = name
        self.type = type
        self.productionYear = productionYear
        self.imageTag = imageTag
        self.seriesId = seriesId
        self.seriesName = seriesName
        self.played = played
        self.unplayedItemCount = unplayedItemCount
    }
}

/// An item on Miru's watch list (Jellyfin's per-user Likes flag, which other Jellyfin apps also
/// use as their watch list), as this device knows it per Jellyfin account: Jellyfin's list, plus
/// the changes not sent yet.
public struct WatchListRow: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "jellyfinWatchList"

    public enum State: String, Codable, Sendable, DatabaseValueConvertible {
        case synced
        /// Added here, not on Jellyfin yet.
        case pendingAdd
        /// Removed here, not on Jellyfin yet.
        case pendingRemove
        /// Removed on Jellyfin by this device: kept until a list fetched after that no longer has
        /// it, so an older list doesn't bring it back.
        case removed
    }

    /// `ReaderMarkStore.accountKey` of the Jellyfin account.
    public var account: String
    public var itemId: String
    public var state: State
    /// Its place in Jellyfin's list (newest in the library first).
    public var position: Int
    /// Goes up with every change here, so a send that raced another change can tell.
    public var revision: Int
    /// When it last changed here (a change, or Jellyfin taking one).
    public var updatedAt: Date
    /// When it was added from this device: those come first, newest first (Jellyfin keeps no date).
    public var addedAt: Date?
    public var item: WatchListItem

    public var isListed: Bool { state == .synced || state == .pendingAdd }
}

/// The outbox job that brings one item's watch list mark on Jellyfin up to date with its row.
public struct WatchListJob: Codable, Equatable, Sendable {
    public var account: String
    public var itemId: String

    public init(account: String, itemId: String) {
        self.account = account
        self.itemId = itemId
    }

    public var coalesceKey: String { "jellyfinWatchList:\(account):\(itemId)" }
}

public struct WatchListStore: Sendable {
    public let database: AppDatabase
    let now: @Sendable () -> Date

    public init(database: AppDatabase, now: @escaping @Sendable () -> Date = Date.init) {
        self.database = database
        self.now = now
    }

    /// The account's watch list in the row's order: what was added from this device first (newest
    /// first), then Jellyfin's order.
    public func observe(account: String) -> AsyncThrowingStream<[WatchListItem], any Error> {
        database.values { try Self.listed($0, account: account).map(\.item) }
    }

    public func listed(account: String) throws -> [WatchListItem] {
        try database.reader.read { try Self.listed($0, account: account).map(\.item) }
    }

    static func listed(_ db: Database, account: String) throws -> [WatchListRow] {
        let rows = try WatchListRow.filter(Column("account") == account).fetchAll(db).filter(\.isListed)
        let added = rows.filter { $0.addedAt != nil }.sorted { $0.addedAt! > $1.addedAt! }
        let listed = rows.filter { $0.addedAt == nil }.sorted { $0.position < $1.position }
        return added + listed
    }

    public func row(account: String, itemId: String) throws -> WatchListRow? {
        try database.reader.read { try WatchListRow.fetchOne($0, key: ["account": account, "itemId": itemId]) }
    }

    /// Whether the item is on the account's watch list on this device.
    public func isListed(account: String, itemId: String) throws -> Bool {
        try row(account: account, itemId: itemId)?.isListed ?? false
    }

    /// Whether the item is on the list, as it changes.
    public func observeIsListed(account: String, itemId: String) -> AsyncThrowingStream<Bool, any Error> {
        database.values { try WatchListRow.fetchOne($0, key: ["account": account, "itemId": itemId])?.isListed ?? false }
    }

    /// Adds the item to the watch list or removes it, at once here, and queues it for Jellyfin.
    public func set(_ listed: Bool, item: WatchListItem, account: String, outbox: OutboxStore) throws {
        try database.writer.write { db in
            var row = try WatchListRow.fetchOne(db, key: ["account": account, "itemId": item.id])
                ?? WatchListRow(account: account, itemId: item.id, state: .removed, position: 0, revision: 0, updatedAt: now(), item: item)
            guard row.isListed != listed else { return }
            row.state = listed ? .pendingAdd : .pendingRemove
            row.revision += 1
            row.updatedAt = now()
            row.addedAt = listed ? now() : nil
            row.item = item
            try row.save(db)
            // The job in the same write (`outbox` is on this database): a refresh never sees the
            // change without it.
            let job = WatchListJob(account: account, itemId: item.id)
            try outbox.enqueue(job, kind: .jellyfinWatchList, coalesceKey: job.coalesceKey, in: db)
        }
    }

    /// After Jellyfin took the change. A change made meanwhile keeps its own state (its job
    /// follows). Stamped, so a list fetched before this doesn't undo it.
    public func didSend(_ sent: WatchListRow) throws {
        try database.writer.write { db in
            guard var row = try WatchListRow.fetchOne(db, key: ["account": sent.account, "itemId": sent.itemId]),
                  row.revision == sent.revision, row.state == .pendingAdd || row.state == .pendingRemove else { return }
            row.state = row.state == .pendingRemove ? .removed : .synced
            row.updatedAt = now()
            try row.update(db)
        }
    }

    /// Rows whose change still has a job waiting for it (waiting, sending, or failed and listed).
    /// A pending row without one (its job cleared in Waiting to Sync) no longer outranks Jellyfin.
    static func waiting(_ db: Database, _ rows: [WatchListRow]) throws -> Set<String> {
        let pending = rows.filter { $0.state == .pendingAdd || $0.state == .pendingRemove }
        guard !pending.isEmpty else { return [] }
        let keys = try OutboxStore.queuedKeys(db, kind: .jellyfinWatchList)
        return Set(pending.filter { keys.contains(WatchListJob(account: $0.account, itemId: $0.itemId).coalesceKey) }.map(\.itemId))
    }

    /// Jellyfin's whole list for the account (in the libraries Miru shows), in its order, fetched
    /// at `listedAt`. Changes still waiting to be sent stay as they are, and so does a change
    /// Jellyfin took after the list was fetched; everything else follows the list.
    public func merge(_ items: [WatchListItem], account: String, listedAt: Date? = nil) throws {
        try database.writer.write { db in
            let rows = Dictionary(try WatchListRow.filter(Column("account") == account).fetchAll(db).map { ($0.itemId, $0) },
                                  uniquingKeysWith: { first, _ in first })
            var listed: [String: (Int, WatchListItem)] = [:]
            for (position, item) in items.enumerated() where listed[item.id] == nil { listed[item.id] = (position, item) }
            let waiting = try Self.waiting(db, Array(rows.values))
            func kept(_ row: WatchListRow) -> Bool {
                waiting.contains(row.itemId) || (row.state != .pendingAdd && row.state != .pendingRemove && listedAt.map { row.updatedAt > $0 } == true)
            }
            for row in rows.values where !kept(row) && listed[row.itemId] == nil { try row.delete(db) }
            for (itemId, (position, item)) in listed {
                if var row = rows[itemId], kept(row) {
                    // Still newer here, but Jellyfin's details are fresher.
                    row.item = item
                    try row.update(db)
                    continue
                }
                var row = rows[itemId]
                    ?? WatchListRow(account: account, itemId: itemId, state: .synced, position: position, revision: 0, updatedAt: now(), item: item)
                row.position = position
                row.state = .synced
                row.item = item
                try row.save(db)
            }
        }
    }

    /// What Jellyfin says about one item, asked at `askedAt` (its page, when it opens), unless a
    /// change of it is still waiting or was taken by Jellyfin since.
    public func note(_ listed: Bool, item: WatchListItem, account: String, askedAt: Date? = nil) throws {
        try database.writer.write { db in
            let row = try WatchListRow.fetchOne(db, key: ["account": account, "itemId": item.id])
            if let row {
                if try !Self.waiting(db, [row]).isEmpty { return }
                if row.state == .synced || row.state == .removed, let askedAt, row.updatedAt > askedAt { return }
            }
            if listed {
                var row = row ?? WatchListRow(account: account, itemId: item.id, state: .synced, position: -1, revision: 0, updatedAt: now(), item: item)
                row.state = .synced
                row.item = item
                try row.save(db)
            } else if let row {
                try row.delete(db)
            }
        }
    }
}
