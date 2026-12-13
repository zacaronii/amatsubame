@testable import Core
import Foundation
import GRDB
import Testing

/// Yomu's Kavita data, one server active at a time: a switch sets the active server's content
/// and the active account's places aside and brings the other's back, all of it, in one write.
@Suite struct ReaderNamespaceTests {
    let home = "https://home.example#ann", outside = "https://outside.example#ann", other = "https://friend.example#carl"

    func database() throws -> AppDatabase { try AppDatabase.inMemory() }

    /// One server's worth of rows: a place, a cached page, a download (and a Kiku one beside it,
    /// not Yomu's), the library chain, a series' and the global reader settings, a hidden library, a pin.
    func fill(_ db: Database, chapter: Int, page: Int) throws {
        try db.execute(sql: "INSERT INTO kavitaReadingProgress (chapterId, seriesId, volumeId, libraryId, page, pages, updatedAt) VALUES (?, 1, 1, 1, ?, 20, ?)",
                       arguments: [chapter, page, Date()])
        try db.execute(sql: "INSERT INTO pageCache (key, chapterId, page, filename, bytes, lastAccessAt, pinned) VALUES (?, ?, 0, ?, 10, ?, 1)",
                       arguments: ["kavita.\(chapter).0", chapter, "\(chapter)-0.bin", Date()])
        try db.execute(sql: "INSERT INTO download (kind, itemKey, seriesKey, seriesTitle, title, state, createdAt) VALUES ('kavitaChapter', ?, '1', 'Series', 'Vol', 'done', ?)",
                       arguments: [String(chapter), Date()])
        try db.execute(sql: "INSERT INTO kavitaLibrary (id, name, type, raw, fetchedAt) VALUES (1, 'Manga', 0, x'7b7d', ?)", arguments: [Date()])
        try db.execute(sql: "INSERT INTO mangaReaderSettings (scope, settings) VALUES ('kavita.series.1', x'7b7d')")
        try db.execute(sql: "INSERT INTO hiddenLibrary (libraryId) VALUES (?)", arguments: [chapter])
        try db.execute(sql: "INSERT INTO pinnedItem (id, kind, title, pinnedAt) VALUES ('1', 'series', 'Series', ?)", arguments: [Date()])
    }

    func snapshot(_ db: Database) throws -> [String: [[String]]] {
        var result: [String: [[String]]] = [:]
        for table in ReaderNamespace.swappedTables + ["download"] {
            result[table] = try Row.fetchAll(db, sql: "SELECT * FROM \(table.quotedDatabaseIdentifier) ORDER BY 1").map { row in
                row.databaseValues.map { $0.description }
            }
        }
        return result
    }

    /// A migration that changes a swapped table must change its archive too.
    @Test func everyArchiveHasItsTablesColumns() throws {
        try database().reader.read { (db: Database) throws in
            for table in ReaderNamespace.swappedTables {
                let columns = try db.columns(in: table).map(\.name)
                let archived = try db.columns(in: "archive_\(table)").map(\.name)
                #expect(archived == ["archiveKey"] + columns, "\(table): its archive has to follow its columns")
            }
        }
    }

    @Test func aSwitchAndBackBringsEverythingBack() throws {
        let database = try database()
        try database.writer.write { (db: Database) throws in
            try ReaderNamespace.claim(home, label: "home.example", db)
            try fill(db, chapter: 7, page: 4)
            try db.execute(sql: "INSERT INTO download (kind, itemKey, seriesTitle, title, state, createdAt) VALUES ('audiobookshelfEpisode', 'x/y', 'Show', 'Ep', 'done', ?)",
                           arguments: [Date()])
            try db.execute(sql: "INSERT INTO mangaReaderSettings (scope, settings) VALUES ('global', x'7b7d')")
        }
        let before = try database.reader.read { try snapshot($0) }
        let away = try database.writer.write { db in try ReaderNamespace.switchTo(other, label: "friend.example", db) }
        #expect(away.folder == "Servers/\(ReaderNamespace.serverKey(of: other))", "a new server's own root")
        try database.reader.read { (db: Database) throws in
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM kavitaReadingProgress") == 0)
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM download") == 1, "Kiku's download isn't Yomu's to set aside")
            #expect(try String.fetchAll(db, sql: "SELECT scope FROM mangaReaderSettings") == ["global"])
        }
        // The other server's own rows meanwhile, set aside in turn.
        try database.writer.write { try fill($0, chapter: 7, page: 15) }
        let back = try database.writer.write { db in try ReaderNamespace.switchTo(home, label: "home.example", db) }
        #expect(back.folder == "", "the first server's root is the storage folder itself")
        #expect(try database.reader.read { try snapshot($0) } == before)
    }

    /// The outside address of the home server goes by the home identity: nothing is swapped,
    /// the books and places are there at both.
    @Test func twoAddressesOfOneServerShareEverything() throws {
        let database = try database()
        try database.writer.write { (db: Database) throws in
            try ReaderNamespace.claim(home, label: "home.example", db)
            try fill(db, chapter: 7, page: 4)
        }
        let identityAtOutside = home   // what Same Server gives the outside address
        let active = try database.writer.write { db in try ReaderNamespace.switchTo(identityAtOutside, label: "outside.example", db) }
        #expect(active.folder == "")
        #expect(try database.reader.read { try Int.fetchOne($0, sql: "SELECT page FROM kavitaReadingProgress WHERE chapterId = 7") } == 4)
        // A different identity (Another Server) is another server.
        try database.writer.write { db in try ReaderNamespace.switchTo(outside, label: "outside.example", db) }
        #expect(try database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM kavitaReadingProgress") } == 0)
    }

    /// Another account on the same server: only the places change, the content stays.
    @Test func anotherAccountOnTheSameServerSwapsOnlyPlaces() throws {
        let database = try database()
        try database.writer.write { (db: Database) throws in
            try ReaderNamespace.claim(home, label: "home.example", db)
            try fill(db, chapter: 7, page: 4)
            try ReaderNamespace.switchTo("https://home.example#bob", label: "home.example", db)
        }
        try database.reader.read { (db: Database) throws in
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM kavitaReadingProgress") == 0)
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pageCache") == 1, "the downloaded pages are the server's")
        }
    }

    /// Trying the demo and coming back returns everything exactly.
    @Test func theDemoAndBack() throws {
        let database = try database()
        try database.writer.write { (db: Database) throws in
            try ReaderNamespace.claim(home, label: "home.example", db)
            try fill(db, chapter: 7, page: 4)
        }
        let before = try database.reader.read { try snapshot($0) }
        try database.writer.write { (db: Database) throws in
            try ReaderNamespace.switchTo("https://kavita-demo.example#demo", label: "kavita-demo.example", db)
            try fill(db, chapter: 7, page: 1)
            try ReaderNamespace.switchTo(home, label: "home.example", db)
        }
        #expect(try database.reader.read { try snapshot($0) } == before)
    }

    /// Unclaimed (from before, nothing to tell whose): "not this server's" sets it aside as such,
    /// where it stays (listed); "this server's" claims it as it is.
    @Test func anUnclaimedSetIsSetAsideOrClaimed() throws {
        let database = try database()
        try database.writer.write { (db: Database) throws in
            try fill(db, chapter: 7, page: 4)
            #expect(try ReaderNamespace.active(db).serverKey == nil && ReaderNamespace.hasData(db))
            try ReaderNamespace.switchTo(other, label: "friend.example", db)
            #expect(try ReaderNamespace.archived(db).map(\.serverKey) == [ReaderNamespace.unclaimed])
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM archive_kavitaReadingProgress WHERE archiveKey = ?", arguments: [ReaderNamespace.unclaimed]) == 1)
        }
        let claimed = try AppDatabase.inMemory()
        try claimed.writer.write { (db: Database) throws in
            try fill(db, chapter: 7, page: 4)
            try ReaderNamespace.claim(home, label: "home.example", db)
            #expect(try Int.fetchOne(db, sql: "SELECT page FROM kavitaReadingProgress") == 4)
        }
    }

    /// A set-aside server is listed with its downloads, and Remove takes its rows (the caller its folder).
    @Test func anArchivedServerIsListedAndRemoved() throws {
        let database = try database()
        try database.writer.write { (db: Database) throws in
            try ReaderNamespace.claim(home, label: "home.example", db)
            try fill(db, chapter: 7, page: 4)
            try ReaderNamespace.switchTo(other, label: "friend.example", db)
            let archived = try ReaderNamespace.archived(db)
            #expect(archived.map(\.label) == ["home.example"] && archived.first?.downloads == 1 && archived.first?.folder == "")
            #expect(try ReaderNamespace.remove(ReaderNamespace.serverKey(of: other), db) == nil, "never the active one")
            #expect(try ReaderNamespace.remove(ReaderNamespace.serverKey(of: home), db) == "")
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM archive_kavitaReadingProgress") == 0)
            #expect(try ReaderNamespace.archived(db).isEmpty)
        }
    }

    /// Rows set aside aren't deletions to sync: the series' reader settings stay on the other
    /// device, and come back here unchanged (no edit either way).
    @Test func setAsideRowsArentSyncedAsDeletions() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ns-sync-\(UUID().uuidString)")
        let a = try database(), b = try database()
        for d in [a, b] {
            try d.writer.write { (db: Database) throws in
                try db.execute(sql: "INSERT INTO serverAccount (kind, baseURL, username) VALUES ('kavita', 'https://home.example', 'ann')")
                try ReaderNamespace.claim(home, label: "home.example", db)
            }
        }
        try a.writer.write { try $0.execute(sql: "INSERT INTO mangaReaderSettings (scope, settings) VALUES ('kavita.series.1', x'7b2261223a317d')") }
        let sync = { (d: AppDatabase, device: String, at: TimeInterval) in
            try RecordSync(database: d, app: "yomu", collections: [TableCollection.mangaReaderSettings], now: { Date(timeIntervalSince1970: at) })
                .sync(root: folder, device: device)
        }
        try sync(a, "aaaa", 1_000)
        try sync(b, "bbbb", 1_010)
        try a.writer.write { (db: Database) throws in
            try db.execute(sql: "UPDATE serverAccount SET baseURL = 'https://friend.example', username = 'carl'")
            try ReaderNamespace.switchTo(other, label: "friend.example", db)
        }
        try sync(a, "aaaa", 1_020)
        try sync(b, "bbbb", 1_030)
        #expect(try b.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM mangaReaderSettings WHERE scope = 'kavita.series.1'") } == 1)
        try a.writer.write { (db: Database) throws in
            try db.execute(sql: "UPDATE serverAccount SET baseURL = 'https://home.example', username = 'ann'")
            try ReaderNamespace.switchTo(home, label: "home.example", db)
        }
        #expect(try !sync(a, "aaaa", 1_040), "nothing new to take")
        #expect(try a.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM syncRecord WHERE deleted") } == 0)
    }

    /// Work begun for one server (a download, a refresh, the reader) that answers after a switch
    /// writes nothing: not its page into the new server's folder, not its place, not its progress.
    @Test func aLateAnswerAfterASwitchWritesNothing() async throws {
        let database = try database()
        let folder = FileManager.default.temporaryDirectory.appending(path: "ns-root-\(UUID().uuidString)")
        let root = StorageRoot(folder)
        let pages = PageCacheStore(database: database, root: root)
        let started = try await database.writer.write { db in
            try ReaderNamespace.claim(home, label: "home.example", db)
            return try ReaderNamespace.active(db).generation
        }
        try await ReaderNamespace.run(generation: started) {
            try pages.store(Data("home's page".utf8), for: PageCacheKey(chapterId: 7, page: 0))
            // The switch comes while the work goes on…
            let next = try await database.writer.write { db in try ReaderNamespace.switchTo(other, label: "friend.example", db) }
            root.set(folder.appending(path: next.folder))
            try pages.store(Data("late".utf8), for: PageCacheKey(chapterId: 8, page: 0))
            try ReadingProgressStore(database: database).save(LocalReadingProgress(chapterId: 8, seriesId: 1, volumeId: 1, libraryId: 1, page: 3, pages: 20, updatedAt: Date()))
        }
        try await database.reader.read { (db: Database) throws in
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pageCache") == 0, "nothing of the old server's in the new one")
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM kavitaReadingProgress") == 0)
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM archive_pageCache") == 1, "what came before the switch is set aside with it")
        }
        let newRoot = folder.appending(path: "Servers/\(ReaderNamespace.serverKey(of: other))/Pages")
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: newRoot.path(percentEncoded: false))) ?? []).isEmpty)
        // Untagged work (and work begun after the switch) writes as usual.
        try pages.store(Data("new".utf8), for: PageCacheKey(chapterId: 8, page: 0))
        #expect(try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM pageCache") } == 1)
    }

    /// A download under way when its server was set aside comes back queued, not stuck as
    /// downloading (its writes after the switch were dropped).
    @Test func aDownloadUnderWayComesBackQueued() throws {
        let database = try database()
        try database.writer.write { (db: Database) throws in
            try ReaderNamespace.claim(home, label: "home.example", db)
            try db.execute(sql: "INSERT INTO download (kind, itemKey, seriesTitle, title, state, createdAt) VALUES ('kavitaChapter', '7', 'S', 'Vol', 'downloading', ?)", arguments: [Date()])
            try ReaderNamespace.switchTo(other, label: "friend.example", db)
            try ReaderNamespace.switchTo(home, label: "home.example", db)
            #expect(try String.fetchOne(db, sql: "SELECT state FROM download WHERE itemKey = '7'") == "queued")
        }
    }

    /// A switch is one transaction: one that can't finish (here an archive table missing) changes
    /// nothing, the active rows and state are as before; there's nothing to settle at the next start.
    @Test func aSwitchThatFailsChangesNothing() throws {
        let database = try database()
        try database.writer.write { (db: Database) throws in
            try ReaderNamespace.claim(home, label: "home.example", db)
            try fill(db, chapter: 7, page: 4)
        }
        let before = try database.reader.read { try snapshot($0) }
        let active = try database.reader.read { try ReaderNamespace.active($0) }
        try database.writer.write { try $0.execute(sql: "ALTER TABLE archive_pinnedItem RENAME TO archive_pinnedItem_gone") }
        #expect(throws: (any Error).self) {
            try database.writer.write { db in try ReaderNamespace.switchTo(other, label: "friend.example", db) }
        }
        try database.writer.write { try $0.execute(sql: "ALTER TABLE archive_pinnedItem_gone RENAME TO archive_pinnedItem") }
        #expect(try database.reader.read { try snapshot($0) } == before)
        #expect(try database.reader.read { try ReaderNamespace.active($0) } == active)
    }

    /// Signing in to Kavita switches in the same transaction as the account is saved: the account
    /// and the local data never disagree, not even after a kill straight after the save.
    @Test func savingAKavitaAccountSwitchesInTheSameTransaction() throws {
        let database = try database()
        let accounts = AccountStore(database: database)
        try accounts.save(ServerAccount(kind: .kavita, baseURL: URL(string: "https://home.example")!, username: "ann"))
        var active = try database.reader.read { try ReaderNamespace.active($0) }
        #expect(active.progressKey == home)
        try database.writer.write { try fill($0, chapter: 7, page: 3) }
        try accounts.save(ServerAccount(kind: .kavita, baseURL: URL(string: "https://friend.example")!, username: "carl"))
        active = try database.reader.read { try ReaderNamespace.active($0) }
        #expect(active.progressKey == other && active.folder.hasPrefix("Servers/"))
        #expect(try database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM pageCache") } == 0)
        // The settings sync's server key and the local data moved together.
        #expect(try database.reader.read { try SyncServerKey.kavita($0) } != nil)
        let account = try #require(try accounts.account(.kavita))
        #expect(try database.reader.read { try ReaderNamespace.belongs(to: account, $0) })
        // Saving the same account again changes nothing.
        try accounts.save(account)
        #expect(try database.reader.read { try ReaderNamespace.active($0).generation } == active.generation)
    }

    /// A fetch that began before a switch hands back its generation: what it brings is dropped,
    /// and so is a pin of the other server's chapter of that number.
    @Test func writesBegunBeforeASwitchAreDropped() throws {
        let database = try database()
        try database.writer.write { try ReaderNamespace.claim(home, label: "home", $0) }
        let folder = FileManager.default.temporaryDirectory.appending(path: "pages-\(UUID().uuidString)")
        let cache = PageCacheStore(database: database, root: StorageRoot(folder))
        let started = cache.generation()
        try database.writer.write { _ = try ReaderNamespace.switchTo(other, label: "friend", $0) }
        try cache.store(Data([1, 2, 3]), for: PageCacheKey(chapterId: 7, page: 0), started: started)
        #expect(!cache.contains(PageCacheKey(chapterId: 7, page: 0)))
        try cache.store(Data([1, 2, 3]), for: PageCacheKey(chapterId: 7, page: 0), started: cache.generation())
        try cache.setPinned(chapterId: 7, true, started: started)
        #expect(try database.reader.read { try Bool.fetchOne($0, sql: "SELECT pinned FROM pageCache WHERE chapterId = 7") } == false)

        let pairs = ReadAlongStore(database: database)
        try database.writer.write { db in
            try db.execute(sql: "INSERT INTO readAlongPair (chapterId, itemId, bookTitle, createdAt) VALUES (7, 'book', 'Book', ?)", arguments: [Date()])
        }
        let beforeAlignment = pairs.generation()
        try database.writer.write { _ = try ReaderNamespace.switchTo(home, label: "home", $0) }
        try database.writer.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO readAlongPair (chapterId, itemId, bookTitle, createdAt) VALUES (7, 'book', 'Book', ?)", arguments: [Date()])
        }
        // Minutes of matching that end after the switch: not saved on this server's chapter 7.
        try pairs.saveAlignment(chapterId: 7, cues: Data([1]), version: 1, fingerprint: nil, matched: 1, total: 1, at: Date(),
                                started: beforeAlignment)
        #expect(try database.reader.read { try Data.fetchOne($0, sql: "SELECT cues FROM readAlongPair WHERE chapterId = 7") } == nil)
        try pairs.saveAlignment(chapterId: 7, cues: Data([1]), version: 1, fingerprint: nil, matched: 1, total: 1, at: Date(),
                                started: pairs.generation())
        #expect(try database.reader.read { try Data.fetchOne($0, sql: "SELECT cues FROM readAlongPair WHERE chapterId = 7") } == Data([1]))
    }
}
