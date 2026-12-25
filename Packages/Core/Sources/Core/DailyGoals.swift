import Foundation
import GRDB

/// A daily goal for an activity (Yomu's reading): so many characters, pages or minutes a day.
/// Kept as a history, each change from the day it was made, so every day counts against the goal
/// it had then; a target of 0 is "off". On this device (Stats settings aren't synced).
public struct DailyGoal: Codable, Equatable, Sendable, FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "dailyGoal"

    public var id: Int64?
    public var kind: ActivitySession.Kind
    public var measure: StatsSummary.Measure
    /// Characters, pages, or minutes for `time`; 0 is no goal.
    public var target: Int
    /// The day it holds from (the start of that day, where it was set).
    public var since: Date
    /// That day as written where it was set ("2026-11-23"): the same day wherever the device goes
    /// later (`since` read in another time zone can fall on the day before or after). Nil on a goal
    /// an older build added; `since` gives its day then.
    public var day: String?

    public init(kind: ActivitySession.Kind, measure: StatsSummary.Measure, target: Int, since: Date, day: String? = nil) {
        self.kind = kind
        self.measure = measure
        self.target = target
        self.since = since
        self.day = day
    }

    public var isOn: Bool { target > 0 }

    /// The goal's day: `day`, or `since`'s day in `calendar` for a goal without one.
    public func dayKey(_ calendar: Calendar) -> String { day ?? Self.dayKey(since, calendar) }

    /// A date's day in `calendar`, as "2026-11-23".
    public static func dayKey(_ date: Date, _ calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

extension StatsSummary.Measure: Codable, DatabaseValueConvertible {}
extension ActivitySession.Kind: DatabaseValueConvertible {}

/// The goals' history and what it says about days.
public struct DailyGoals: Equatable, Sendable {
    /// Oldest first.
    public let history: [DailyGoal]
    public let calendar: Calendar

    public init(history: [DailyGoal], calendar: Calendar = .current) {
        self.history = history.sorted { ($0.dayKey(calendar), $0.since) < ($1.dayKey(calendar), $1.since) }
        self.calendar = calendar
    }

    /// The goal a day had (nil: none, or turned off). Days compare as written ("2026-11-23"), so a
    /// goal keeps its day in another time zone.
    public func goal(on day: Date) -> DailyGoal? {
        let key = DailyGoal.dayKey(day, calendar)
        let goal = history.last { $0.dayKey(calendar) <= key }
        return goal?.isOn == true ? goal : nil
    }

    /// How far the day got, in the goal's measure (minutes for time).
    public func progress(on day: Date, sessions: [ActivitySession], measure: StatsSummary.Measure) -> Int {
        guard let interval = calendar.dateInterval(of: .day, for: day) else { return 0 }
        let today = sessions.filter { interval.contains($0.start) }
        switch measure {
        case .characters: return today.reduce(0) { $0 + $1.characters }
        case .pages: return today.reduce(0) { $0 + $1.pages }
        case .time: return Int(today.reduce(0) { $0 + $1.duration } / 60)
        }
    }

    /// Whether a day met the goal it had.
    public func met(on day: Date, sessions: [ActivitySession]) -> Bool {
        guard let goal = goal(on: day) else { return false }
        return progress(on: day, sessions: sessions, measure: goal.measure) >= goal.target
    }

    /// Days in a row meeting their goals, up to today (today counts once met; until then the
    /// streak runs to yesterday).
    public func streak(sessions: [ActivitySession], now: Date = .now) -> Int {
        var day = calendar.startOfDay(for: now)
        if !met(on: day, sessions: sessions) { day = calendar.date(byAdding: .day, value: -1, to: day) ?? day }
        var count = 0
        while met(on: day, sessions: sessions), count < 3660 {
            count += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return count
    }
}

public struct DailyGoalStore: Sendable {
    let database: AppDatabase
    /// Thread-safe, though not marked Sendable: only the once-a-day note's date is kept in it.
    nonisolated(unsafe) let defaults: UserDefaults

    public init(database: AppDatabase, defaults: UserDefaults = .standard) {
        self.database = database
        self.defaults = defaults
    }

    public func goals(kind: ActivitySession.Kind, calendar: Calendar = .current) throws -> DailyGoals {
        try database.reader.read { db in
            DailyGoals(history: try DailyGoal.filter(Column("kind") == kind).fetchAll(db), calendar: calendar)
        }
    }

    /// Sets today's goal (and on): a change today replaces today's row, so the history keeps
    /// one goal a day. A target of 0 turns it off.
    public func set(kind: ActivitySession.Kind, measure: StatsSummary.Measure, target: Int, now: Date = .now, calendar: Calendar = .current) throws {
        let today = calendar.startOfDay(for: now), key = DailyGoal.dayKey(now, calendar)
        try database.writer.write { db in
            try DailyGoal.filter(Column("kind") == kind && (Column("day") == key || (Column("day") == nil && Column("since") == today))).deleteAll(db)
            var goal = DailyGoal(kind: kind, measure: measure, target: max(target, 0), since: today, day: key)
            try goal.insert(db)
        }
    }

    /// Whether today's goal has just been reached on this device and not yet said: true once a
    /// day (the reader shows "Daily goal reached").
    public func reachedTodayFirstTime(kind: ActivitySession.Kind, log: ActivityLog, now: Date = .now, calendar: Calendar = .current) -> Bool {
        let key = "dailyGoal.reached.\(kind.rawValue)"
        let today = calendar.startOfDay(for: now)
        if let said = defaults.object(forKey: key) as? Date, said >= today { return false }
        guard let goals = try? goals(kind: kind, calendar: calendar), let goal = goals.goal(on: now),
              let sessions = try? log.sessions(kind: kind, since: today, localOnly: true),
              goals.progress(on: now, sessions: sessions, measure: goal.measure) >= goal.target else { return false }
        defaults.set(today, forKey: key)
        return true
    }
}

/// Daily goals with Sync with iCloud: one record per kind and day ("reading/2026-11-23"), so
/// two devices' goals merge by day and each day keeps the goal it had. The days are calendar
/// days where the goal was set (`DailyGoal.day`), whatever time zone the device is in later.
/// The once-a-day "reached" note stays per device.
public struct DailyGoalCollection: SyncedCollection {
    public let name = "dailyGoals"
    let calendar: Calendar

    public init(calendar: Calendar = .current) {
        self.calendar = calendar
    }

    struct Value: Codable {
        var kind: ActivitySession.Kind
        var measure: StatsSummary.Measure
        var target: Int
        var day: String
    }

    func day(_ date: Date) -> String { DailyGoal.dayKey(date, calendar) }

    func date(_ day: String) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    public func records(_ db: Database) throws -> [String: Data] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var result: [String: Data] = [:]
        for goal in try DailyGoal.order(Column("since"), Column("id")).fetchAll(db) {
            let value = Value(kind: goal.kind, measure: goal.measure, target: goal.target, day: goal.dayKey(calendar))
            result["\(goal.kind.rawValue)/\(value.day)"] = try encoder.encode(value)
        }
        return result
    }

    public func apply(id: String, value: Data?, _ db: Database) throws {
        let parts = id.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2, let kind = ActivitySession.Kind(rawValue: parts[0]), let start = date(parts[1]),
              let end = calendar.date(byAdding: .day, value: 1, to: start) else { return }
        // Read before anything goes: a goal this version can't read (a measure a newer version
        // added) leaves the day's goal here as it was, rather than deleting it (which the next
        // sync would send out as this device's deletion).
        var decoded: Value?
        if let value {
            guard let read = try? JSONDecoder().decode(Value.self, from: value), read.kind == kind else { return }
            decoded = read
        }
        try DailyGoal.filter(Column("kind") == kind && (Column("day") == parts[1]
            || (Column("day") == nil && Column("since") >= start && Column("since") < end))).deleteAll(db)
        guard let decoded else { return }
        var goal = DailyGoal(kind: kind, measure: decoded.measure, target: decoded.target, since: start, day: parts[1])
        try goal.insert(db)
    }
}
