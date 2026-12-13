import Core
import Foundation
import GRDB
import Testing

@Suite struct DatabaseTests {
    @Test func migrationsCreateAllTables() throws {
        let db = try AppDatabase.inMemory()
        let tables = try db.reader.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'grdb_%'")
        }
        // FTS5's own shadow tables (transcriptLine_data, audioSentenceSearch_idx, …) aren't ours to list.
        // Yomu's set-aside servers: an archive per swapped table (`ReaderNamespaceTests` checks their columns).
        #expect(Set(tables.filter { $0.hasPrefix("archive_") }) == Set(ReaderNamespace.swappedTables.map { "archive_\($0)" }))
        #expect(Set(tables.filter { !$0.hasPrefix("transcriptLine_") && !$0.hasPrefix("audioSentenceSearch_") && !$0.hasPrefix("archive_") }) == [
            "readerNamespace", "readerRoot",
            "serverAccount", "knownAccount", "outboxJob", "outboxMedia", "outboxHeld",
            "kavitaLibrary", "kavitaSeries", "kavitaVolume", "kavitaChapter", "jellyfinItem",
            "kavitaReadingProgress", "mangaReaderSettings", "pageCache",
            "dictionary", "audioSource", "lookupHistory", "dictionarySettings", "dictionarySource",
            "ocrPage",
            "ankiSettings",
            "minedWord",
            "bookReaderSettings", "bookFont", "dailyGoal", "syncRecord", "upNextItem", "upNextPlaylist", "seriesPlayerSetting",
            "characterCast", "characterNameMatch", "characterNameOpenSeries", "characterNameSettings",
            "hiddenLibrary",
            "watchProgress", "hiddenJellyfinLibrary",
            "transcript", "transcriptLine",
            "download", "downloadSettings",
            "mediaSegment", "playerSettings",
            "localSubtitle",
            "autoDownloadSetting", "showListenSetting", "statsSyncFile",
            "activitySession", "lookupEvent", "statsState", "lookupCount", "popupSettings", "readerMark", "kavitaFeature", "wantToRead", "kavitaCollection", "kavitaCollectionSeries", "kavitaReadingList", "kavitaReadingListItem", "kavitaReadingListMove", "hachidoriSettings",
            "japaneseOnlyJellyfinLibrary", "jellyfinAudioCheck", "pinnedItem", "wordStatus",
            "audioTranscript", "audioSentence", "audioSentenceSearch", "listenSettings", "audiobookshelfCache", "audioMark", "readAlongPair",
            "bookLength", "kechimochiCache", "audioAutoDownloadSetting", "audioDownloadDeclined", "kikuWatchItem", "kikuWatchListening", "kikuWatchRules", "kikuWatchDeclined", "kikuWatchKeyRevocation",
            "jellyfinWatchList",
        ])
    }

    @Test func onDiskDatabaseReopensWithData() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try OutboxStore(database: try AppDatabase.onDisk(directory: dir)).enqueue(Card(expression: "a"), kind: .ankiNote)
        #expect(try OutboxStore(database: try AppDatabase.onDisk(directory: dir)).summary().pending == 1)
    }

    @Test func accountsRoundTrip() throws {
        let store = AccountStore(database: try AppDatabase.inMemory())
        let account = ServerAccount(
            kind: .jellyfin, baseURL: URL(string: "https://media.example.ts.net")!,
            username: "me", userId: "abc", serverName: "Home", serverVersion: "10.11.0",
            lastCheckedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        try store.save(account)
        #expect(try store.account(.jellyfin) == account)
        #expect(try store.account(.kavita) == nil)
        try store.delete(.jellyfin)
        #expect(try store.account(.jellyfin) == nil)
    }

    /// A demo server's account says so; any other account isn't one.
    @Test func demoAccountsAreMarked() throws {
        let store = AccountStore(database: try AppDatabase.inMemory())
        try store.save(ServerAccount(kind: .kavita, baseURL: URL(string: "https://kavita-demo.example.com")!, isDemo: true))
        try store.save(ServerAccount(kind: .jellyfin, baseURL: URL(string: "https://media.example.ts.net")!))
        #expect(try store.account(.kavita)?.isDemo == true)
        #expect(try store.account(.jellyfin)?.isDemo == false)
    }

    @Test func libraryCacheCascadesFromLibrary() throws {
        let db = try AppDatabase.inMemory()
        let now = Date()
        try db.writer.write { db in
            try KavitaLibraryRecord(id: 1, name: "Manga", type: 0, raw: nil, fetchedAt: now).insert(db)
            try KavitaSeriesRecord(id: 10, libraryId: 1, name: "鉄の時計", sortName: nil, format: 1, pages: 200,
                                   pagesRead: 0, lastReadAt: nil, raw: nil, fetchedAt: now).insert(db)
            try KavitaVolumeRecord(id: 100, seriesId: 10, name: "1", number: 1, pages: 200, pagesRead: 0,
                                   raw: nil, fetchedAt: now).insert(db)
            try KavitaChapterRecord(id: 1000, volumeId: 100, seriesId: 10, title: nil, number: "1", sortOrder: 1,
                                    pages: 200, pagesRead: 0, isSpecial: false, raw: nil, fetchedAt: now).insert(db)
            _ = try KavitaLibraryRecord.deleteOne(db, key: 1)
        }
        #expect(try db.reader.read { try KavitaChapterRecord.fetchCount($0) } == 0)
    }
}

@Suite struct ServerURLTests {
    @Test(arguments: [
        ("https://kavita.example.ts.net/", "https://kavita.example.ts.net"),
        ("  http://192.168.1.5:5000 ", "http://192.168.1.5:5000"),
        ("https://home.example.com/jellyfin//", "https://home.example.com/jellyfin"),
    ])
    func parsesAndNormalizes(input: String, expected: String) throws {
        #expect(try ServerURL.parse(input).absoluteString == expected)
    }

    @Test(arguments: ["", "kavita.local", "ftp://host", "https://", "https://host?x=1"])
    func rejectsInvalid(input: String) {
        #expect(throws: ConnectionError.invalidURL) { try ServerURL.parse(input) }
    }
}

@Suite struct SecretStoreTests {
    @Test func inMemoryStoreSetsAndClears() throws {
        let store = InMemorySecretStore()
        try store.setSecret("k", for: .kavitaAuthKey)
        #expect(try store.secret(for: .kavitaAuthKey) == "k")
        try store.setSecret("", for: .kavitaAuthKey)
        #expect(try store.secret(for: .kavitaAuthKey) == nil)
    }
}

@Suite struct CancellationTests {
    @Test func cancelledRequestsAreRecognised() {
        #expect(CancellationError().isCancellation)
        #expect(ConnectionError.cancelled.isCancellation)
        #expect(ConnectionError(URLError(.cancelled)).isCancellation)
        #expect(URLError(.cancelled).isCancellation)
        #expect(!ConnectionError.timeout.isCancellation)
        #expect(!URLError(.notConnectedToInternet).isCancellation)
    }
}

/// The shared setup's database is used by several processes: a write while another holds the
/// lock waits for it instead of failing at once.
@Suite struct SharedDatabaseLockTests {
    @Test func aWriteWaitsForAnotherConnectionsLock() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "busy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try AppDatabase.onDisk(directory: folder, shared: true)
        let second = try AppDatabase.onDisk(directory: folder, shared: true)
        let holding = Task.detached {
            try first.writer.write { db in
                try db.execute(sql: "INSERT INTO outboxHeld (kind, since) VALUES ('kavitaProgress', ?)", arguments: [Date()])
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        try await second.writer.write { db in
            try db.execute(sql: "INSERT INTO outboxHeld (kind, since) VALUES ('jellyfinProgress', ?)", arguments: [Date()])
        }
        try await holding.value
        #expect(try await second.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM outboxHeld") } == 2)
    }
}
