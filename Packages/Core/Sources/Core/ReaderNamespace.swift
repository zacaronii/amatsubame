import CryptoKit
import Foundation
import GRDB
import Synchronization

/// Yomu keeps one Kavita server's local data active at a time: its place in each volume (per
/// account) and its content (page cache, downloads, books, OCR, library cache, per-series
/// settings…), in the usual tables and folders. Signing in to another server (or account) moves
/// the active rows into `archive_<table>` under their key and brings the other's back, in one
/// transaction; files stay where they are: each server has its own root folder (the first one
/// is `ReaderStorage` itself), and the active root is recorded with the rows. Nothing is deleted.
public enum ReaderNamespace {
    /// What a swapped table is keyed by.
    enum Scope { case content, progress }

    struct Swapped {
        let table: String
        let scope: Scope
        /// Only these rows (the table also holds other apps' or global rows).
        let filter: String?
        init(_ table: String, _ scope: Scope, _ filter: String? = nil) {
            self.table = table
            self.scope = scope
            self.filter = filter
        }
    }

    /// The swapped tables, children before their parents (moved out in this order, back in reverse).
    static let swapped: [Swapped] = [
        Swapped("kavitaReadingProgress", .progress),
        Swapped("pageCache", .content), Swapped("ocrPage", .content),
        Swapped("download", .content, "kind = 'kavitaChapter'"), Swapped("autoDownloadSetting", .content),
        Swapped("bookLength", .content), Swapped("readAlongPair", .content),
        Swapped("kavitaChapter", .content), Swapped("kavitaVolume", .content),
        Swapped("kavitaSeries", .content), Swapped("kavitaLibrary", .content),
        Swapped("mangaReaderSettings", .content, "scope LIKE 'kavita.series.%'"),
        Swapped("bookReaderSettings", .content, "scope LIKE 'kavita.series.%'"),
        Swapped("hiddenLibrary", .content), Swapped("pinnedItem", .content),
    ]

    /// The tables a migration that changes a swapped table must change the archive of too
    /// (`ReaderNamespaceTests` compares their columns).
    public static var swappedTables: [String] { swapped.map(\.table) }

    /// Key of what's set aside when the books on this device weren't from the server signed in to.
    public static let unclaimed = "unclaimed"

    /// The active server and account, and where its files are.
    public struct Active: Equatable, Sendable {
        /// `ReaderMarkStore.accountKey` of the account whose places are active; nil: unclaimed
        /// (from before this was kept, signed out at the update with nothing to tell whose).
        public var progressKey: String?
        public var serverKey: String?
        /// The active root, relative to the reader storage folder ("" for itself).
        public var folder: String
        /// Goes up at every switch: work begun before one finds it changed and writes nothing.
        public var generation: Int
    }

    /// The server part of an account identity: its address, hashed (a second address of the
    /// same server keeps the first one's identity, so its content too).
    public static func serverKey(of identity: String) -> String {
        let address = identity.lastIndex(of: "#").map { String(identity[..<$0]) } ?? identity
        let normal = address.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return SHA256.hash(data: Data(normal.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public static func active(_ db: Database) throws -> Active {
        guard let row = try Row.fetchOne(db, sql: "SELECT progressKey, serverKey, folder, generation FROM readerNamespace WHERE id = 1") else {
            return Active(progressKey: nil, serverKey: nil, folder: "", generation: 0)
        }
        return Active(progressKey: row["progressKey"], serverKey: row["serverKey"], folder: row["folder"], generation: row["generation"])
    }

    /// Whether anything of Kavita's is on the device (an unclaimed set is only asked about then).
    public static func hasData(_ db: Database) throws -> Bool {
        for item in swapped where item.table != "pinnedItem" {
            if try Int.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM \(item.table.quotedDatabaseIdentifier)\(item.filter.map { " WHERE \($0)" } ?? ""))") == 1 {
                return true
            }
        }
        return false
    }

    /// The account `identity` (its `ReaderMarkStore.accountKey`) owns what's active, as it is:
    /// the unclaimed set was its, or nothing was there.
    public static func claim(_ identity: String, label: String, _ db: Database) throws {
        let current = try active(db)
        let server = serverKey(of: identity)
        try db.execute(sql: "INSERT OR IGNORE INTO readerRoot (serverKey, folder, label) VALUES (?, ?, ?)",
                       arguments: [server, current.folder, label])
        try write(Active(progressKey: identity, serverKey: server, folder: current.folder, generation: current.generation + 1), db)
    }

    /// Switches to the account `identity`: the active server's content and the active account's
    /// places are set aside under their keys, and the new ones' brought back (with their own root
    /// folder, a new one for a server never seen). An unclaimed set is set aside as `unclaimed`.
    /// Returns the new active state.
    @discardableResult
    public static func switchTo(_ identity: String, label: String, _ db: Database) throws -> Active {
        let current = try active(db)
        let oldServer = current.serverKey ?? unclaimed, oldProgress = current.progressKey ?? unclaimed
        if current.serverKey == nil {
            try db.execute(sql: "INSERT OR IGNORE INTO readerRoot (serverKey, folder, label) VALUES (?, ?, '')", arguments: [unclaimed, current.folder])
        }
        let newServer = serverKey(of: identity)
        var folder = current.folder
        if newServer != oldServer {
            try move(.content, out: oldServer, in: newServer, db)
            if let known = try String.fetchOne(db, sql: "SELECT folder FROM readerRoot WHERE serverKey = ?", arguments: [newServer]) {
                folder = known
            } else {
                folder = "Servers/\(newServer)"
                try db.execute(sql: "INSERT INTO readerRoot (serverKey, folder, label) VALUES (?, ?, ?)", arguments: [newServer, folder, label])
            }
        }
        if identity != oldProgress { try move(.progress, out: oldProgress, in: identity, db) }
        // A download under way when its server was set aside stopped writing there: back, it
        // goes in the queue again (not left showing as downloading).
        try db.execute(sql: "UPDATE download SET state = 'queued' WHERE kind = 'kavitaChapter' AND state = 'downloading'")
        let next = Active(progressKey: identity, serverKey: newServer, folder: folder, generation: current.generation + 1)
        try write(next, db)
        return next
    }

    /// A Kavita account saved in this same transaction (`AccountStore.save`): what's active
    /// becomes its, so the account and its local data never disagree, not even after a kill
    /// between two steps. Nil when it already was.
    @discardableResult
    public static func follow(_ account: ServerAccount, _ db: Database) throws -> Active? {
        let identity = ReaderMarkStore.accountKey(account), label = account.baseURL.host() ?? account.baseURL.absoluteString
        let current = try active(db)
        if current.progressKey == identity { return nil }
        // Nothing from before to ask about: this account's from now on.
        if current.serverKey == nil, try !hasData(db) {
            try claim(identity, label: label, db)
            return try active(db)
        }
        return try switchTo(identity, label: label, db)
    }

    /// Whether what's active belongs to `account` (its server and places): nothing reaches Kavita
    /// for the app until it does.
    public static func belongs(to account: ServerAccount, _ db: Database) throws -> Bool {
        try active(db).progressKey == ReaderMarkStore.accountKey(account)
    }

    /// The active generation, for work that fetches and then writes: taken before the request,
    /// handed to the store, which drops the write if a switch came in between. The task's own
    /// (`workGeneration`) when it has one.
    public static func generation(_ database: AppDatabase) -> Int? {
        workGeneration ?? (try? database.reader.read { try active($0).generation })
    }

    /// Whether signing in as `identity` should ask whether this device's earlier books are its:
    /// they're unclaimed (active with data, or set aside as unclaimed) and its server has none yet.
    public static func asksAboutUnclaimed(_ identity: String, _ db: Database) throws -> Bool {
        let current = try active(db)
        if current.serverKey == nil { return try hasData(db) }
        let server = serverKey(of: identity)
        guard server != current.serverKey,
              try String.fetchOne(db, sql: "SELECT folder FROM readerRoot WHERE serverKey = ?", arguments: [server]) == nil else { return false }
        return try String.fetchOne(db, sql: "SELECT folder FROM readerRoot WHERE serverKey = ?", arguments: [unclaimed]) != nil
    }

    /// The earlier books are `identity`'s: active and unclaimed, claimed as they are; set aside
    /// as unclaimed, they become its server's set (brought back by the switch to it).
    public static func adoptUnclaimed(_ identity: String, label: String, _ db: Database) throws {
        let current = try active(db)
        guard current.serverKey != nil else { return try claim(identity, label: label, db) }
        let server = serverKey(of: identity)
        for item in swapped {
            try db.execute(sql: "UPDATE \("archive_\(item.table)".quotedDatabaseIdentifier) SET archiveKey = ? WHERE archiveKey = ?",
                           arguments: [item.scope == .content ? server : identity, unclaimed])
        }
        try db.execute(sql: "UPDATE readerRoot SET serverKey = ?, label = ? WHERE serverKey = ?", arguments: [server, label, unclaimed])
    }

    /// Moves the active rows of `scope` out under `old` and the ones archived under `new` in.
    static func move(_ scope: Scope, out old: String, in new: String, _ db: Database) throws {
        let tables = swapped.filter { $0.scope == scope }
        for item in tables {
            let columns = try db.columns(in: item.table).map { $0.name.quotedDatabaseIdentifier }.joined(separator: ", ")
            let table = item.table.quotedDatabaseIdentifier, archive = "archive_\(item.table)".quotedDatabaseIdentifier
            let filter = item.filter.map { " WHERE \($0)" } ?? ""
            try db.execute(sql: "INSERT INTO \(archive) (archiveKey, \(columns)) SELECT ?, \(columns) FROM \(table)\(filter)", arguments: [old])
            try db.execute(sql: "DELETE FROM \(table)\(filter)")
        }
        for item in tables.reversed() {
            let columns = try db.columns(in: item.table).map { $0.name.quotedDatabaseIdentifier }.joined(separator: ", ")
            let table = item.table.quotedDatabaseIdentifier, archive = "archive_\(item.table)".quotedDatabaseIdentifier
            try db.execute(sql: "INSERT INTO \(table) (\(columns)) SELECT \(columns) FROM \(archive) WHERE archiveKey = ?", arguments: [new])
            try db.execute(sql: "DELETE FROM \(archive) WHERE archiveKey = ?", arguments: [new])
        }
    }

    static func write(_ active: Active, _ db: Database) throws {
        try db.execute(sql: """
            INSERT INTO readerNamespace (id, progressKey, serverKey, folder, generation) VALUES (1, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET progressKey = excluded.progressKey, serverKey = excluded.serverKey,
                folder = excluded.folder, generation = excluded.generation
            """, arguments: [active.progressKey, active.serverKey, active.folder, active.generation])
    }

    /// A server set aside: what it keeps on the device (Settings ▸ Storage lists it, with Remove).
    public struct Archived: Equatable, Sendable, Identifiable {
        public var serverKey: String
        public var folder: String
        /// The server's address, as last signed in to (empty for the unclaimed set).
        public var label: String
        /// Downloaded volumes kept for it.
        public var downloads: Int
        public var id: String { serverKey }
    }

    public static func archived(_ db: Database) throws -> [Archived] {
        let active = try active(db)
        return try Row.fetchAll(db, sql: "SELECT serverKey, folder, label FROM readerRoot ORDER BY label").compactMap { row in
            let key: String = row["serverKey"]
            guard key != active.serverKey else { return nil }
            let downloads = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM archive_download WHERE archiveKey = ? AND state = 'done'", arguments: [key]) ?? 0
            return Archived(serverKey: key, folder: row["folder"], label: row["label"], downloads: downloads)
        }
    }

    /// Removes a set-aside server's content and the places of its accounts; returns its folder
    /// (relative) for the caller to delete. Never the active one.
    public static func remove(_ serverKey: String, _ db: Database) throws -> String? {
        let active = try active(db)
        guard serverKey != active.serverKey,
              let folder = try String.fetchOne(db, sql: "SELECT folder FROM readerRoot WHERE serverKey = ?", arguments: [serverKey]) else { return nil }
        for item in swapped where item.scope == .content {
            try db.execute(sql: "DELETE FROM \("archive_\(item.table)".quotedDatabaseIdentifier) WHERE archiveKey = ?", arguments: [serverKey])
        }
        let progressKeys = try String.fetchAll(db, sql: "SELECT DISTINCT archiveKey FROM archive_kavitaReadingProgress")
            .filter { $0 != unclaimed ? Self.serverKey(of: $0) == serverKey : serverKey == unclaimed }
        for key in progressKeys {
            try db.execute(sql: "DELETE FROM archive_kavitaReadingProgress WHERE archiveKey = ?", arguments: [key])
        }
        try db.execute(sql: "DELETE FROM readerRoot WHERE serverKey = ?", arguments: [serverKey])
        return folder
    }

    /// The migration's tables: the active state, the root folders, and an archive per swapped
    /// table (its columns and a key; no constraints, so rows of every server fit).
    static func createTables(_ db: Database) throws {
        try db.create(table: "readerNamespace") { t in
            t.primaryKey("id", .integer).check { $0 == 1 }
            t.column("progressKey", .text)
            t.column("serverKey", .text)
            t.column("folder", .text).notNull().defaults(to: "")
            t.column("generation", .integer).notNull().defaults(to: 0)
        }
        try db.create(table: "readerRoot") { t in
            t.primaryKey("serverKey", .text)
            t.column("folder", .text).notNull()
            t.column("label", .text).notNull().defaults(to: "")
        }
        for item in swapped {
            try db.execute(sql: "CREATE TABLE \("archive_\(item.table)".quotedDatabaseIdentifier) AS SELECT '' AS archiveKey, * FROM \(item.table.quotedDatabaseIdentifier) WHERE 0")
            try db.execute(sql: "CREATE INDEX \("archive_\(item.table)_key".quotedDatabaseIdentifier) ON \("archive_\(item.table)".quotedDatabaseIdentifier)(archiveKey)")
        }
    }
}

/// A folder that can change while the app runs (Yomu's reader storage follows the active
/// server's root): stores ask it each time instead of keeping a path.
public final class StorageRoot: Sendable {
    private let state: Mutex<(url: URL, generation: Int)>

    public init(_ url: URL, generation: Int = 0) {
        state = Mutex((url, generation))
    }

    public var current: URL { state.withLock { $0.url } }

    /// The namespace generation this root is for (what the app has caught up with).
    public var generation: Int { state.withLock { $0.generation } }

    public func set(_ new: URL, generation: Int? = nil) {
        state.withLock { $0 = (new, generation ?? $0.generation) }
    }
}

public extension ReaderNamespace {
    /// The namespace generation the current work began under (`run(generation:)`): its writes
    /// are dropped once a switch has moved on.
    @TaskLocal static var workGeneration: Int?

    /// Whether a write from work begun under generation `started` (`workGeneration`, read before
    /// the write: the database's queue doesn't see the task's values) comes after a switch, to be
    /// dropped. Untagged work (nil) always writes.
    static func isStale(_ db: Database, started: Int?) throws -> Bool {
        guard let started else { return false }
        return try active(db).generation != started
    }

    /// Runs `work` tagged with the active generation: its writes through the swapped stores are
    /// dropped if a switch comes first.
    static func run<T>(generation: Int, isolation: isolated (any Actor)? = #isolation,
                       _ work: () async throws -> T) async rethrows -> T {
        try await $workGeneration.withValue(generation, operation: work, isolation: isolation)
    }
}
