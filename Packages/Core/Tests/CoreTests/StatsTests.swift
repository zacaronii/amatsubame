import Core
import Foundation
import GRDB
import Testing

@Suite struct StatsTests {
    let book = ActivitySubject(kind: .reading, seriesKey: "12", seriesTitle: "そら ソラ 空 ガーデン", itemKey: "359")
    let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Chicago")!
        return calendar
    }()

    func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!
    }

    @Test func activityExtendsASessionUntilAPause() throws {
        let log = ActivityLog(database: try AppDatabase.inMemory())
        try log.record(book, at: date(4, 20, 0), characters: 100)
        try log.record(book, at: date(4, 20, 4), characters: 50)
        try log.record(book, at: date(4, 20, 30), characters: 10)
        let sessions = try log.sessions(kind: .reading)
        #expect(sessions.count == 2)
        #expect(sessions[0].characters == 150 && sessions[0].duration == 240)
        #expect(sessions[1].characters == 10)
    }

    @Test func summaryBarsStreakAndSeries() throws {
        let log = ActivityLog(database: try AppDatabase.inMemory())
        for day in [2, 3, 4] {
            try log.record(book, at: date(day, 20, 0), characters: day * 100)
            try log.record(book, at: date(day, 20, 3), characters: 0)
        }
        try log.record(ActivitySubject(kind: .reading, seriesKey: "5", seriesTitle: "鉄の時計", itemKey: "88"), at: date(4, 9), pages: 12)
        try log.recordLookup(at: date(4, 21))
        try log.recordLookup(at: date(1, 9))
        let summary = StatsSummary.make(
            kind: .reading, period: .week, sessions: try log.sessions(kind: .reading), lookups: try log.lookupDates(),
            cards: [date(4, 21), date(1, 1)], ownCards: [MinedCardStat(date: date(4, 21), seriesTitle: "そら ソラ 空 ガーデン")],
            now: date(4, 22), calendar: calendar)
        #expect(summary.bars.count == 7 && summary.bars.last?.isCurrent == true && summary.bars.last?.value == 400)
        #expect(summary.total == 900)
        #expect(summary.streak == 3)
        #expect(summary.seconds == 540)
        #expect(summary.lookups == 2 && summary.cards == 2)
        let sora = try #require(summary.series.first)
        #expect(sora.title == "そら ソラ 空 ガーデン" && sora.characters == 900 && sora.cards == 1 && sora.items == 1)
        #expect(summary.series.last?.pages == 12)
    }

    /// Reading can be counted in time or pages too, so manga (no characters) shows up (#146).
    @Test func readingByTimeOrPagesCountsManga() throws {
        let log = ActivityLog(database: try AppDatabase.inMemory())
        let manga = ActivitySubject(kind: .reading, seriesKey: "5", seriesTitle: "鉄の時計", itemKey: "88")
        try log.record(book, at: date(4, 20, 0), characters: 300)
        try log.record(book, at: date(4, 20, 2), characters: 0)
        try log.record(manga, at: date(4, 9, 0), pages: 2)
        try log.record(manga, at: date(4, 9, 4), pages: 10)
        func summary(_ measure: StatsSummary.Measure?) throws -> StatsSummary {
            StatsSummary.make(kind: .reading, period: .week, measure: measure, sessions: try log.sessions(kind: .reading),
                              lookups: [], cards: [], ownCards: [], now: date(4, 22), calendar: calendar)
        }
        let time = try summary(.time)
        #expect(time.total == 360 && time.bars.last?.value == 360 && time.series.first?.title == "鉄の時計")
        let pages = try summary(.pages)
        #expect(pages.total == 12 && pages.series.first?.pages == 12)
        let characters = try summary(nil)
        #expect(characters.measure == .characters && characters.total == 300 && characters.series.first?.characters == 300)
        #expect(characters.characters == 300 && characters.pages == 12 && characters.seconds == 360)
    }

    @Test func streakAllowsNothingYetToday() {
        let sessions = [3, 2].map { ActivitySession(kind: .watching, seriesKey: "s", seriesTitle: "S", itemKey: "e\($0)",
                                                    start: date($0, 20), end: date($0, 21), seconds: 1200) }
        let summary = StatsSummary.make(kind: .watching, period: .month, sessions: sessions, lookups: [], cards: [], ownCards: [],
                                        now: date(4, 8), calendar: calendar)
        #expect(summary.streak == 2)
        #expect(summary.items == 2 && summary.total == 2400 && summary.bars.count == 30)
    }

    @Test func readingSpeedNeedsEnoughReading() throws {
        let log = ActivityLog(database: try AppDatabase.inMemory())
        try log.record(book, at: date(4, 20, 0), characters: 100)
        try log.record(book, at: date(4, 20, 4), characters: 900)
        #expect(try log.readingSpeed(seriesKey: "12") == nil, "1,000 characters in 4 minutes isn't enough")
        for minute in stride(from: 5, through: 15, by: 2) {
            try log.record(book, at: date(4, 20, minute), characters: 400)
        }
        let speed = try #require(try log.readingSpeed(seriesKey: "12"))
        #expect(abs(speed - 3400.0 / 900) < 0.01)
        let other = ActivitySubject(kind: .reading, seriesKey: "99", seriesTitle: "New", itemKey: "1")
        try log.record(other, at: date(5, 9), characters: 50)
        #expect(try log.readingSpeed(seriesKey: "99") == speed, "a new book uses all reading")
        #expect(ActivityLog.timeLeft(characters: 90_000, speed: 4) == "~6 h left")
        #expect(ActivityLog.timeLeft(characters: 6000, speed: 4) == "~25 min left")
        #expect(ActivityLog.timeLeft(characters: 0, speed: 4) == nil)
    }

    @Test func olderBookSettingsKeepFuriganaFromTheBook() throws {
        let old = #"{"layout":"paged","fontSize":22}"#
        let settings = try JSONDecoder().decode(BookReaderSettings.self, from: Data(old.utf8))
        #expect(settings.furigana == .book && settings.fontSize == 22)
    }

    @Test func savedStateRoundTrips() throws {
        let log = ActivityLog(database: try AppDatabase.inMemory())
        try log.saveAnkiNoteIds([1_793_449_611_446])
        try log.saveKechimochiURL("https://kechimochi.example")
        #expect(try log.cachedAnkiNoteIds() == [1_793_449_611_446])
        #expect(try log.kechimochiURL() == "https://kechimochi.example")
    }

    @Test func kechimochiAnswersAreKeptWithTheirTime() throws {
        let log = ActivityLog(database: try AppDatabase.inMemory())
        let then = Date(timeIntervalSince1970: 1_794_000_000)
        #expect(try log.kechimochiCache("snapshot") == nil)
        try log.saveKechimochiCache("snapshot", data: Data("a".utf8), at: then)
        try log.saveKechimochiCache("snapshot", data: Data("b".utf8), at: then.addingTimeInterval(60))
        let cached = try #require(try log.kechimochiCache("snapshot"))
        #expect(cached.data == Data("b".utf8) && cached.fetchedAt == then.addingTimeInterval(60))
    }
}

@Suite struct StatsSyncTests {
    private func folder() throws -> StatsSyncFolder {
        StatsSyncFolder(url: FileManager.default.temporaryDirectory.appending(path: "stats-sync-\(UUID().uuidString)"))
    }

    private let book = ActivitySubject(kind: .reading, seriesKey: "s1", seriesTitle: "A Book", itemKey: "c1")
    private func day(_ month: Int, _ day: Int, hour: Int = 12) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour))!
    }

    @Test func twoDevicesSeeEachOthersActivityOnce() throws {
        let folder = try folder()
        let phone = try AppDatabase.inMemory(), pad = try AppDatabase.inMemory()
        try ActivityLog(database: phone).record(book, at: day(10, 30), characters: 500)
        try ActivityLog(database: phone).record(book, at: day(11, 2), characters: 300)
        try ActivityLog(database: phone).recordLookup(at: day(11, 2))
        try ActivityLog(database: pad).record(book, at: day(11, 3), characters: 200)

        #expect(try StatsSync(database: phone).sync(with: folder) == false)
        #expect(try StatsSync(database: pad).sync(with: folder) == true)
        #expect(try StatsSync(database: phone).sync(with: folder) == true)
        // Again and again: nothing new, nothing counted twice.
        #expect(try StatsSync(database: pad).sync(with: folder) == false)
        #expect(try StatsSync(database: phone).sync(with: folder) == false)

        for database in [phone, pad] {
            let log = ActivityLog(database: database)
            #expect(try log.sessions(kind: .reading).map(\.characters).sorted() == [200, 300, 500])
            #expect(try log.lookupDates().count == 1)
        }
        #expect(try ActivityLog(database: pad).sessions(kind: .reading, localOnly: true).map(\.characters) == [200])
        // One file a device a month.
        #expect(try folder.entries().count == 3)
    }

    @Test func aSessionThatGrowsIsReplacedNotAdded() throws {
        let folder = try folder()
        let phone = try AppDatabase.inMemory(), pad = try AppDatabase.inMemory()
        try ActivityLog(database: phone).record(book, at: day(11, 2), characters: 300)
        try StatsSync(database: phone).sync(with: folder)
        try StatsSync(database: pad).sync(with: folder)
        // The same sitting goes on, on the phone.
        try ActivityLog(database: phone).record(book, at: day(11, 2).addingTimeInterval(60), characters: 100)
        // (A file's date is its token: make sure the rewrite gets a later one.)
        Thread.sleep(forTimeInterval: 0.05)
        try StatsSync(database: phone).sync(with: folder)
        #expect(try StatsSync(database: pad).sync(with: folder) == true)
        #expect(try ActivityLog(database: pad).sessions(kind: .reading).map(\.characters) == [400])
    }

    @Test func readingOnThisDeviceDoesNotAddToAnotherDevicesSession() throws {
        let folder = try folder()
        let phone = try AppDatabase.inMemory(), pad = try AppDatabase.inMemory()
        try ActivityLog(database: phone).record(book, at: day(11, 2), characters: 300)
        try StatsSync(database: phone).sync(with: folder)
        try StatsSync(database: pad).sync(with: folder)
        // A minute later, the same chapter on the iPad.
        try ActivityLog(database: pad).record(book, at: day(11, 2).addingTimeInterval(60), characters: 50)
        #expect(try ActivityLog(database: pad).sessions(kind: .reading).map(\.characters).sorted() == [50, 300])
        try StatsSync(database: pad).sync(with: folder)
        try StatsSync(database: phone).sync(with: folder)
        #expect(try ActivityLog(database: phone).sessions(kind: .reading).map(\.characters).sorted() == [50, 300])
    }

    @Test func aDatabaseCopiedToAnotherDeviceStartsUnderANewName() throws {
        let folder = try folder()
        let database = try AppDatabase.inMemory()
        try ActivityLog(database: database).record(book, at: day(11, 2), characters: 300)
        let sync = StatsSync(database: database)
        let old = try sync.deviceID(hardware: "old-phone")
        try sync.sync(with: folder, hardware: "old-phone")
        #expect(try sync.deviceID(hardware: "old-phone") == old)
        #expect(try sync.deviceID() == old)

        // Restored onto a new phone: what was logged stays the old phone's.
        try sync.sync(with: folder, hardware: "new-phone")
        let new = try sync.deviceID(hardware: "new-phone")
        #expect(new != old)
        try ActivityLog(database: database).record(book, at: day(11, 5), characters: 80)
        try sync.sync(with: folder, hardware: "new-phone")
        #expect(try ActivityLog(database: database).sessions(kind: .reading).map(\.characters).sorted() == [80, 300])
        #expect(try ActivityLog(database: database).sessions(kind: .reading, localOnly: true).map(\.characters) == [80])

        // A third device counts each once.
        let pad = try AppDatabase.inMemory()
        try StatsSync(database: pad).sync(with: folder)
        #expect(try ActivityLog(database: pad).sessions(kind: .reading).map(\.characters).sorted() == [80, 300])
    }

    /// Restored onto a new phone from a backup taken after the old phone's last sync: what it
    /// logged since then (never sent) isn't lost; it's the new phone's now, and goes out from it.
    @Test func aRestoredDatabaseKeepsWhatTheOldDeviceHadntSent() throws {
        let folder = try folder()
        let database = try AppDatabase.inMemory()
        let log = ActivityLog(database: database)
        try log.record(book, at: day(11, 2), characters: 300)
        try log.recordLookup(at: day(11, 2))
        let sync = StatsSync(database: database)
        try sync.sync(with: folder, hardware: "old-phone")
        try log.record(book, at: day(11, 3), characters: 700)
        try log.recordLookup(at: day(11, 3))

        try sync.sync(with: folder, hardware: "new-phone")
        #expect(try log.sessions(kind: .reading).map(\.characters).sorted() == [300, 700])
        #expect(try log.sessions(kind: .reading, localOnly: true).map(\.characters) == [700])
        let lookups = try database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM lookupEvent") }
        #expect(lookups == 2)

        try sync.sync(with: folder, hardware: "new-phone")
        let pad = try AppDatabase.inMemory()
        try StatsSync(database: pad).sync(with: folder)
        #expect(try ActivityLog(database: pad).sessions(kind: .reading).map(\.characters).sorted() == [300, 700], "another device counts each once")
    }

    /// The old phone, opened once more after the restore, sends what it hadn't: counted once.
    @Test func whatTheOldDeviceSendsAfterTheRestoreIsCountedOnce() throws {
        let folder = try folder()
        let old = try AppDatabase.inMemory()
        try ActivityLog(database: old).record(book, at: day(11, 2), characters: 300)
        try StatsSync(database: old).sync(with: folder, hardware: "old-phone")
        try ActivityLog(database: old).record(book, at: day(11, 3), characters: 700)
        // The backup: a copy of the old phone's database as it is now.
        let new = try AppDatabase.inMemory()
        try old.writer.read { from in try new.writer.write { to in
            for table in ["activitySession", "lookupEvent", "statsState", "statsSyncFile"] {
                for row in try Row.fetchAll(from, sql: "SELECT * FROM \(table)") {
                    let columns = row.columnNames.map { $0.quotedDatabaseIdentifier }.joined(separator: ", ")
                    let marks = Array(repeating: "?", count: row.count).joined(separator: ", ")
                    try to.execute(sql: "INSERT OR REPLACE INTO \(table) (\(columns)) VALUES (\(marks))",
                                   arguments: StatementArguments(row.databaseValues))
                }
            }
        } }
        try StatsSync(database: new).sync(with: folder, hardware: "new-phone")
        try StatsSync(database: old).sync(with: folder, hardware: "old-phone")
        try StatsSync(database: new).sync(with: folder, hardware: "new-phone")
        try StatsSync(database: new).sync(with: folder, hardware: "new-phone")
        #expect(try ActivityLog(database: new).sessions(kind: .reading).map(\.characters).sorted() == [300, 700])
        let pad = try AppDatabase.inMemory()
        try StatsSync(database: pad).sync(with: folder)
        #expect(try ActivityLog(database: pad).sessions(kind: .reading).map(\.characters).sorted() == [300, 700])
    }

    /// A backup: a copy of `from`'s stats as they are now.
    func backup(of from: AppDatabase) throws -> AppDatabase {
        let copy = try AppDatabase.inMemory()
        try from.writer.read { source in try copy.writer.write { to in
            for table in ["activitySession", "lookupEvent", "statsState", "statsSyncFile"] {
                for row in try Row.fetchAll(source, sql: "SELECT * FROM \(table)") {
                    let columns = row.columnNames.map { $0.quotedDatabaseIdentifier }.joined(separator: ", ")
                    let marks = Array(repeating: "?", count: row.count).joined(separator: ", ")
                    try to.execute(sql: "INSERT OR REPLACE INTO \(table) (\(columns)) VALUES (\(marks))",
                                   arguments: StatementArguments(row.databaseValues))
                }
            }
        } }
        return copy
    }

    /// The backup caught a session the old phone went on with afterwards (and sent longer): the
    /// restored copy is that same session, counted once, at its longer length.
    @Test func aSessionTheOldDeviceExtendedAfterTheBackupIsCountedOnce() throws {
        let folder = try folder()
        let old = try AppDatabase.inMemory()
        // The old phone has synced before (an earlier sitting).
        try ActivityLog(database: old).record(book, at: day(11, 1), characters: 50)
        try StatsSync(database: old).sync(with: folder, hardware: "old-phone")
        try ActivityLog(database: old).record(book, at: day(11, 2), characters: 300)
        let new = try backup(of: old)
        try ActivityLog(database: old).record(book, at: day(11, 2).addingTimeInterval(60), characters: 100)
        Thread.sleep(forTimeInterval: 0.05)
        try StatsSync(database: old).sync(with: folder, hardware: "old-phone")
        try StatsSync(database: new).sync(with: folder, hardware: "new-phone")
        try StatsSync(database: new).sync(with: folder, hardware: "new-phone")
        #expect(try ActivityLog(database: new).sessions(kind: .reading).map(\.characters).sorted() == [50, 400])
        let pad = try AppDatabase.inMemory()
        try StatsSync(database: pad).sync(with: folder)
        #expect(try ActivityLog(database: pad).sessions(kind: .reading).map(\.characters).sorted() == [50, 400], "another device counts it once")
    }

    /// The backup holds a session longer than the old phone sent: only the part never sent is
    /// the new phone's; sent later by the old phone after all, it's counted once.
    @Test func aSessionLongerInTheBackupThanItWasSentKeepsOnlyTheUnsentPart() throws {
        let folder = try folder()
        let old = try AppDatabase.inMemory()
        try ActivityLog(database: old).record(book, at: day(11, 2), characters: 300)
        try StatsSync(database: old).sync(with: folder, hardware: "old-phone")
        try ActivityLog(database: old).record(book, at: day(11, 2).addingTimeInterval(60), characters: 100)
        let new = try backup(of: old)
        try StatsSync(database: new).sync(with: folder, hardware: "new-phone")
        try StatsSync(database: new).sync(with: folder, hardware: "new-phone")
        #expect(try ActivityLog(database: new).sessions(kind: .reading).map(\.characters).sorted() == [100, 300])
        let pad = try AppDatabase.inMemory()
        try StatsSync(database: pad).sync(with: folder)
        #expect(try ActivityLog(database: pad).sessions(kind: .reading).map(\.characters).reduce(0, +) == 400)
        // The old phone, opened once more, sends the whole session.
        Thread.sleep(forTimeInterval: 0.05)
        try StatsSync(database: old).sync(with: folder, hardware: "old-phone")
        try StatsSync(database: new).sync(with: folder, hardware: "new-phone")
        #expect(try ActivityLog(database: new).sessions(kind: .reading).map(\.characters).reduce(0, +) == 400)
    }

    @Test func otherFilesInTheFolderAreLeftAlone() throws {
        let folder = try folder()
        try folder.write(Data("hello".utf8), to: "notes.txt")
        try folder.write(Data("{".utf8), to: "abc_2026-11.json")
        let database = try AppDatabase.inMemory()
        #expect(try StatsSync(database: database).sync(with: folder) == false)
        #expect(try ActivityLog(database: database).sessions(kind: .reading).isEmpty)
    }
}
