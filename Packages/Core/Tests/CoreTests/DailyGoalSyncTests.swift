@testable import Core
import Foundation
import Testing

@Suite struct DailyGoalSyncTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "DailyGoalSync-\(UUID().uuidString)")
    let start = Date(timeIntervalSince1970: 1_795_651_200)
    typealias Device = SyncedSettingsTests.Device
    typealias Clock = SyncedSettingsTests.Clock

    static func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    /// A goal set on 11-23 in Central Time is still 11-23's after the device goes to Pacific Time
    /// (or Tokyo): it isn't deleted and sent again as 11-22's, and the other device keeps its day.
    @Test func aGoalKeepsItsDayAfterTheDeviceChangesTimeZone() throws {
        let central = Self.calendar("America/Chicago"), pacific = Self.calendar("America/Los_Angeles"), tokyo = Self.calendar("Asia/Tokyo")
        let a = Device(id: "aaaa", app: "yomu", clock: Clock(start), collections: [DailyGoalCollection(calendar: central)])
        let b = Device(id: "bbbb", app: "yomu", clock: Clock(start), collections: [DailyGoalCollection(calendar: central)])
        let set = try #require(central.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 9)))
        try DailyGoalStore(database: a.database).set(kind: .reading, measure: .characters, target: 5000, now: set, calendar: central)
        try a.sync(folder, at: set)
        try b.sync(folder, at: set.addingTimeInterval(60))
        // a is opened again two days later in Pacific Time.
        let later = set.addingTimeInterval(2 * 86_400)
        try RecordSync(database: a.database, app: "yomu", collections: [DailyGoalCollection(calendar: pacific)], now: { later })
            .sync(root: folder, device: a.id)
        try b.sync(folder, at: later.addingTimeInterval(60))
        let ids = { (d: Device, calendar: Calendar) in try d.database.reader.read { try DailyGoalCollection(calendar: calendar).records($0).keys.sorted() } }
        #expect(try ids(a, pacific) == ["reading/2026-11-23"], "still 11-23's in Pacific Time")
        #expect(try ids(b, central) == ["reading/2026-11-23"], "the other device keeps its day")
        let mine = try JSONDecoder().decode(RecordSyncFile.self, from: Data(contentsOf: folder.appending(path: "dailyGoals/yomu-aaaa.json")))
        #expect(!mine.records.contains { $0.deleted }, "nothing deleted and sent again")
        // The goal holds from 11-23 wherever the device is.
        for calendar in [pacific, tokyo] {
            let goals = try DailyGoalStore(database: a.database).goals(kind: .reading, calendar: calendar)
            let day = { (d: Int) in calendar.date(from: DateComponents(year: 2026, month: 11, day: d, hour: 12))! }
            #expect(goals.goal(on: day(23))?.target == 5000, "11-23 in \(calendar.timeZone.identifier)")
            #expect(goals.goal(on: day(22)) == nil, "not 11-22 in \(calendar.timeZone.identifier)")
        }
    }

    /// A goal from a newer version with a measure this one doesn't know leaves the day's goal
    /// here as it was, and no deletion of it goes out.
    @Test func aGoalThisVersionCantReadDeletesNothing() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let a = Device(id: "aaaa", app: "yomu", clock: Clock(start), collections: [DailyGoalCollection(calendar: calendar)])
        try DailyGoalStore(database: a.database).set(kind: .reading, measure: .characters, target: 5000, now: start, calendar: calendar)
        try a.sync(folder, at: start)
        let day = DailyGoalCollection(calendar: calendar).day(calendar.startOfDay(for: start))
        let file = RecordSyncFile(app: "yomu", device: "zzzz", records: [.init(
            id: "reading/\(day)", value: #"{"day":"\#(day)","kind":"reading","measure":"sentences","target":40}"#,
            editedAt: Int64(start.timeIntervalSince1970 * 1000) + 5000, deleted: false)])
        try JSONEncoder().encode(file).write(to: folder.appending(path: "dailyGoals/yomu-zzzz.json"))
        try a.sync(folder, at: start.addingTimeInterval(60))
        try a.sync(folder, at: start.addingTimeInterval(120))
        let mine = try JSONDecoder().decode(RecordSyncFile.self, from: Data(contentsOf: folder.appending(path: "dailyGoals/yomu-aaaa.json")))
        #expect(!mine.records.contains { $0.deleted }, "no deletion of the newer device's goal goes out")
        let goals = try DailyGoalStore(database: a.database).goals(kind: .reading, calendar: calendar)
        #expect(goals.history.count == 1 && goals.history.first?.target == 5000, "the day's goal stays as it was")
    }
}
