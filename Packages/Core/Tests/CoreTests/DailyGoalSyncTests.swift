@testable import Core
import Foundation
import Testing

@Suite struct DailyGoalSyncTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "DailyGoalSync-\(UUID().uuidString)")
    let start = Date(timeIntervalSince1970: 1_795_651_200)
    typealias Device = SyncedSettingsTests.Device
    typealias Clock = SyncedSettingsTests.Clock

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
