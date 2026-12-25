import CryptoKit
import Foundation
import GRDB

/// One kind of record kept the same on every device with "Sync with iCloud" (daily goals, reader
/// settings…). It lists what this device has, each record as JSON under a stable id, and applies
/// a record another device changed (nil: it was deleted). Both run inside a database write.
public protocol SyncedCollection: Sendable {
    /// The folder's name for it ("dailyGoals").
    var name: String { get }
    func records(_ db: Database) throws -> [String: Data]
    func apply(id: String, value: Data?, _ db: Database) throws
    /// A record that says nothing yet (every value empty): not an edit while it was never synced.
    func isBlank(_ value: Data) -> Bool
    /// A record that is only what a new row holds (a settings row saved with its defaults, by
    /// Setup or for a setting kept per device): not an edit before the first sync either.
    func isDefault(id: String, value: Data, _ db: Database) throws -> Bool
    /// Whether this device could hold the record now: false for a record of another server
    /// (or of a server this device is signed out of), whose absence here isn't a deletion.
    func holds(id: String, _ db: Database) throws -> Bool
    /// Whether `value`, which differs from the record last synced here (`old`), is an edit. Not
    /// when it only replaces what `old` was about without saying anything yet (Miru's timing
    /// fix: another file picked, at offset 0): the remembered record is forgotten instead, so
    /// another device's record for the new value is taken on the next look.
    func isEdit(_ value: Data, over old: Data) -> Bool
}

public extension SyncedCollection {
    func isBlank(_ value: Data) -> Bool { false }
    func isDefault(id: String, value: Data, _ db: Database) throws -> Bool { false }
    func holds(id: String, _ db: Database) throws -> Bool { true }
    func isEdit(_ value: Data, over old: Data) -> Bool { true }
}

/// One device's records of one collection, as kept in the sync folder (iCloud): like Stats, a
/// device only writes its own file and reads the others', so two devices never edit one file.
public struct RecordSyncFile: Codable, Equatable, Sendable {
    public struct Record: Codable, Equatable, Sendable {
        public var id: String
        /// The record as JSON text; nil for a deletion.
        public var value: String?
        /// Milliseconds since 1970: the newest edit wins.
        public var editedAt: Int64
        public var deleted: Bool
    }

    public var version = 1
    public var app: String
    public var device: String
    public var records: [Record]

    static func name(app: String, device: String) -> String { "\(app)-\(device).json" }
}

/// Keeps synced collections the same on every device: what changed here since the last sync
/// is stamped and written to this device's file; the other devices' newer records are applied.
/// The newest edit wins per record (ties: the larger device id); a deletion is kept as a
/// tombstone for `tombstoneLife`, so it can't come back from a device that hadn't seen it.
public struct RecordSync: Sendable {
    public static let tombstoneLife: TimeInterval = 90 * 24 * 3600

    public let database: AppDatabase
    public let app: String
    public let collections: [any SyncedCollection]
    let now: @Sendable () -> Date

    public init(database: AppDatabase, app: String, collections: [any SyncedCollection], now: @escaping @Sendable () -> Date = Date.init) {
        self.database = database
        self.app = app
        self.collections = collections
        self.now = now
    }

    /// Syncs every collection, each in `root/<collection>`. True when another device's change
    /// was applied here.
    @discardableResult
    public func sync(root: URL, device: String) throws -> Bool {
        // Every collection's edits first: two collections can share a row (Kiku's playback
        // settings and its hidden libraries), and a row one creates while applying isn't an
        // edit of the other's.
        for collection in collections { try noteLocalEdits(collection, device: device) }
        var changed = false
        for collection in collections {
            let folder = StatsSyncFolder(url: root.appending(path: collection.name))
            let entries = try folder.entries()
            if try applyOthers(collection, folder: folder, entries: entries, device: device) { changed = true }
            try export(collection, folder: folder, entries: entries, device: device)
        }
        return changed
    }

    /// Remembers the collection's records not yet synced (but those in `except`) as never
    /// edited: any other device's record wins over them, and they're not sent. For rows nobody
    /// chose, like a fresh install's first-install popup settings. A blank record (Kiku's empty
    /// hidden-library list in a settings row another collection just applied) isn't remembered,
    /// as `noteLocalEdits` doesn't stamp one: remembered, it would read as a list for the server
    /// that synced, and Kiku Setup's guess would skip it.
    static func markUnedited(_ collection: any SyncedCollection, except: Set<String>, _ db: Database) throws {
        let known = Set(try String.fetchAll(db, sql: "SELECT id FROM syncRecord WHERE collection = ?", arguments: [collection.name]))
        for (id, value) in try collection.records(db) where !known.contains(id) && !except.contains(id) && !collection.isBlank(value) {
            try SyncRecord(collection: collection.name, id: id, value: value, editedAt: 0, deleted: false, device: "").save(db)
        }
    }

    /// `markUnedited` for one collection in its own write: for an app's guess nobody chose, like
    /// Kiku Setup's hidden libraries (Japanese-sounding names shown, the rest hidden), so the
    /// list chosen on another device wins over it and the guess isn't sent.
    public static func markUnedited(_ collection: any SyncedCollection, in database: AppDatabase) throws {
        try database.writer.write { try markUnedited(collection, except: [], $0) }
    }

    /// Whether a file in the folder is another device's of this app.
    func isOthers(_ name: String, device: String) -> Bool {
        name.hasPrefix("\(app)-") && name != RecordSyncFile.name(app: app, device: device)
    }

    /// Compares what the collection holds with what was last synced: a new or changed record is
    /// this device's edit, stamped now (never before an edit already seen, whatever the clock
    /// says); a missing one is deleted, unless it belongs to a server this device isn't on now
    /// (signed out, or another address): that one is kept as it was.
    func noteLocalEdits(_ collection: any SyncedCollection, device: String) throws {
        try database.writer.write { db in
            let current = try collection.records(db)
            let known = try SyncRecord.filter(Column("collection") == collection.name).fetchAll(db)
            // A blank record never synced (an address never set, Kiku's hidden libraries on a
            // server new to this device) isn't an edit: stamped now, it would clear what another
            // device set. Once synced, clearing one is. Before the first sync, nor is a record at
            // its defaults (a new device's settings row); afterwards, going back to defaults is.
            let first = known.isEmpty
            var stamp = try Self.stamp(db, now: now())
            func next() -> Int64 { defer { stamp += 1 }; return stamp }
            var seen = Set<String>()
            for record in known {
                seen.insert(record.id)
                if let value = current[record.id] {
                    guard record.deleted || record.value != value else { continue }
                    if !record.deleted, let old = record.value, Self.onlyAdds(value, to: old) {
                        // Only keys the remembered value didn't have (a column an update added,
                        // at its default): not an edit. Remembered with them, unstamped, so a
                        // later change of them is one.
                        var kept = record
                        kept.value = value
                        try kept.save(db)
                        continue
                    }
                    if !record.deleted, let old = record.value, !collection.isEdit(value, over: old) {
                        try record.delete(db)
                        continue
                    }
                    try SyncRecord(collection: collection.name, id: record.id, value: value, editedAt: next(), deleted: false, device: device).save(db)
                } else if !record.deleted, try collection.holds(id: record.id, db) {
                    try SyncRecord(collection: collection.name, id: record.id, value: nil, editedAt: next(), deleted: true, device: device).save(db)
                }
            }
            for (id, value) in current where !seen.contains(id) && !collection.isBlank(value) {
                if first, try collection.isDefault(id: id, value: value, db) { continue }
                try SyncRecord(collection: collection.name, id: id, value: value, editedAt: next(), deleted: false, device: device).save(db)
            }
        }
    }

    /// Whether `new` is `old` with keys added and nothing else changed (both JSON objects).
    static func onlyAdds(_ new: Data, to old: Data) -> Bool {
        guard let new = try? JSONSerialization.jsonObject(with: new) as? [String: Any],
              let old = try? JSONSerialization.jsonObject(with: old) as? [String: Any],
              new.count > old.count, old.keys.allSatisfy({ new[$0] != nil }) else { return false }
        return NSDictionary(dictionary: new.filter { old[$0.key] != nil }).isEqual(to: old)
    }

    /// The edit time for a new edit: now, or just after the newest edit seen if that's later
    /// (another device's clock ahead of this one's).
    static func stamp(_ db: Database, now: Date) throws -> Int64 {
        let newest = try Int64.fetchOne(db, sql: "SELECT MAX(ABS(editedAt)) FROM syncRecord") ?? 0
        return max(Int64(now.timeIntervalSince1970 * 1000), newest + 1)
    }

    /// Applies the other devices' records that are newer than what's here.
    func applyOthers(_ collection: any SyncedCollection, folder: StatsSyncFolder, entries: [StatsSyncFolder.Entry], device: String) throws -> Bool {
        let own = RecordSyncFile.name(app: app, device: device)
        var files: [RecordSyncFile] = []
        var complete = true
        for entry in entries where entry.isCurrent && entry.name != own && entry.name.hasPrefix("\(app)-") {
            guard let file = try? JSONDecoder().decode(RecordSyncFile.self, from: folder.read(entry.name)),
                  file.app == app, file.device != device, entry.name == RecordSyncFile.name(app: file.app, device: file.device) else {
                complete = false
                continue
            }
            files.append(file)
        }
        if entries.contains(where: { !$0.isCurrent && isOthers($0.name, device: device) }) { complete = false }
        let cutoff = Int64((now().timeIntervalSince1970 - Self.tombstoneLife) * 1000)
        // Old tombstones go (from here, and so from this device's file), but only once no other
        // device's file still holds the record: one that never syncs again (a replaced phone)
        // would bring it back. Not while a file couldn't be read.
        let held = Set(files.flatMap { $0.records.filter { !$0.deleted }.map(\.id) })
        if complete {
            try database.writer.write { db in
                let old = try SyncRecord.filter(Column("collection") == collection.name && Column("deleted") == true && Column("editedAt") < cutoff).fetchAll(db)
                for record in old where !held.contains(record.id) { try record.delete(db) }
            }
        }
        guard !files.isEmpty else { return false }
        return try database.writer.write { db in
            var applied = false
            // A row this collection's records make in another's table (Kiku's playback settings,
            // with their defaults, when its hidden libraries arrive first) isn't an edit there:
            // remembered as never edited, its defaults don't go out as the newest settings.
            let others = collections.filter { $0.name != collection.name }
            let before = try others.map { Set(try $0.records(db).keys) }
            for file in files {
                for record in file.records {
                    // A record this device can't hold now (signed out, another address) waits:
                    // remembered, a deletion would read as this device's new edit once it's
                    // back on that server. It's newer than what's remembered and applied then.
                    guard try collection.holds(id: record.id, db) else { continue }
                    // An expired tombstone is still taken while another file holds the record.
                    if record.deleted, record.editedAt < cutoff, !held.contains(record.id) { continue }
                    let incoming = SyncRecord(collection: collection.name, id: record.id, value: record.value.map { Data($0.utf8) },
                                              editedAt: record.editedAt, deleted: record.deleted, device: file.device)
                    let here = try SyncRecord.fetchOne(db, key: ["collection": collection.name, "id": record.id])
                    guard here.map({ Self.isNewer(incoming, than: $0) }) ?? true else { continue }
                    var kept: SyncRecord?
                    try db.inSavepoint {
                        try collection.apply(id: record.id, value: record.deleted ? nil : incoming.value, db)
                        // Kept as the collection now writes it, so the next look for local edits finds none.
                        var keep = incoming
                        if !record.deleted {
                            // A record this device doesn't take (a series of another server) is left
                            // out: remembered, it would read as deleted here and go out as a deletion.
                            guard let value = try collection.records(db)[record.id] else { return .commit }
                            keep.value = value
                            // Only partly taken (a column or a value from a newer build): remembered
                            // as partly applied, so the record is taken again after an update. Taken
                            // again with nothing more to take, nothing changed.
                            if let sent = incoming.value, !Self.covers(value, sent) {
                                keep.editedAt = -incoming.editedAt
                                if here == keep { return .rollback }
                            }
                        }
                        kept = keep
                        return .commit
                    }
                    guard let kept else { continue }
                    try kept.save(db)
                    applied = true
                }
            }
            if applied {
                for (other, keys) in zip(others, before) { try Self.markUnedited(other, except: keys, db) }
            }
            return applied
        }
    }

    /// A record remembered as partly applied (`editedAt` negated: a newer build's record this one
    /// couldn't take whole) loses to that same record too, so it's taken again after an update.
    static func isNewer(_ a: SyncRecord, than b: SyncRecord) -> Bool {
        if b.editedAt < 0 {
            let stamp = -b.editedAt
            return a.editedAt != stamp ? a.editedAt > stamp : a.device >= b.device
        }
        return a.editedAt != b.editedAt ? a.editedAt > b.editedAt : a.device > b.device
    }

    /// Whether `taken` (the record as this device now writes it) holds everything `sent` said:
    /// every key of a JSON object with the same value, or the same bytes otherwise.
    static func covers(_ taken: Data, _ sent: Data) -> Bool {
        guard taken != sent else { return true }
        guard let taken = try? JSONSerialization.jsonObject(with: taken) as? [String: Any],
              let sent = try? JSONSerialization.jsonObject(with: sent) as? [String: Any] else { return false }
        return sent.allSatisfy { key, value in taken[key].map { NSDictionary(dictionary: [key: $0]).isEqual(to: [key: value]) } ?? false }
    }

    /// Writes this device's file: the records whose newest edit was made here (another
    /// device's newer edit is in its own file).
    func export(_ collection: any SyncedCollection, folder: StatsSyncFolder, entries: [StatsSyncFolder.Entry], device: String) throws {
        let name = RecordSyncFile.name(app: app, device: device)
        let records = try database.reader.read { db in
            try SyncRecord.filter(Column("collection") == collection.name && Column("device") == device).order(Column("id")).fetchAll(db)
        }
        let file = RecordSyncFile(app: app, device: device, records: records.map {
            .init(id: $0.id, value: $0.value.map { String(decoding: $0, as: UTF8.self) }, editedAt: $0.editedAt, deleted: $0.deleted)
        })
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(file)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let key = "sync/\(collection.name)/\(name)"
        let saved = try database.reader.read { try String.fetchOne($0, sql: "SELECT token FROM statsSyncFile WHERE name = ?", arguments: [key]) }
        if saved == hash, entries.contains(where: { $0.name == name }) { return }
        try folder.write(data, to: name)
        try database.writer.write { db in
            try db.execute(sql: "INSERT INTO statsSyncFile (name, token) VALUES (?, ?) ON CONFLICT(name) DO UPDATE SET token = excluded.token",
                           arguments: [key, hash])
        }
    }
}

public extension RecordSync {
    /// The shared setup's records (the popup's settings): every app sharing the setup, on every
    /// device, reads them, and each app writes its own file ("setup-<app>-<device>"). Skipped
    /// while Hachidori is linked: its own settings are the popup's then, synced by it.
    @discardableResult
    static func syncSharedSetup(_ setup: AppDatabase, root: URL, app: String, device: String,
                                now: @escaping @Sendable () -> Date = Date.init) throws -> Bool {
        let linked = try setup.reader.read { try HachidoriSettings.fetchOne($0)?.enabled == true }
        guard !linked else { return false }
        return try RecordSync(database: setup, app: "setup", collections: [TableCollection.popupSettings], now: now)
            .sync(root: root, device: "\(app)-\(device)")
    }
}

/// A synced record as last merged here: its value, its newest edit and the device that made it.
struct SyncRecord: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "syncRecord"
    var collection: String
    var id: String
    var value: Data?
    var editedAt: Int64
    var deleted: Bool
    var device: String
}
