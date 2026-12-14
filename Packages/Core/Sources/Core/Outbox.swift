import Foundation
import GRDB

public enum OutboxJobKind: String, Codable, CaseIterable, Sendable, DatabaseValueConvertible {
    case ankiNote, kavitaProgress, jellyfinProgress, jellyfinSubtitle, audiobookshelfProgress
    /// An item marked watched or unwatched by hand (`JellyfinPlayedPayload`).
    case jellyfinPlayed
    /// A listening session for Audiobookshelf's stats (`AudiobookshelfSessionPayload`).
    case audiobookshelfSession
    /// Lookups to count on a linked Hachidori host (`HostLookupCountJob`).
    case hachidoriLookupCount
    /// A word marked known or ignored (or cleared) to tell the Hachidori host (`WordStatusJob`).
    case hachidoriWordStatus
    /// A Yomu bookmark or highlight to bring up to date on Kavita (`ReaderMarkJob`).
    case kavitaReaderMark
    /// A series added to or removed from Kavita's Want to Read (`WantToReadJob`).
    case kavitaWantToRead
    /// A Kavita collection made or deleted, or a series added to or taken out of one (`CollectionJob`).
    case kavitaCollection
    /// A Kavita reading list made or deleted, an item added or taken out, or a move (`ReadingListJob`).
    case kavitaReadingList
    /// Kiku's Up Next for a podcast library, as a whole list to make Audiobookshelf's "Up Next"
    /// playlist match (`AudiobookshelfUpNextPayload`).
    case audiobookshelfUpNext
    /// A show or film added to or removed from Miru's watch list (Jellyfin's Likes; `WatchListJob`).
    case jellyfinWatchList
}

extension OutboxJobKind {
    /// The server a job writes to (nil: a Hachidori host, linked rather than signed in).
    public var server: ServerKind? {
        switch self {
        case .ankiNote: .anki
        case .kavitaProgress, .kavitaReaderMark, .kavitaWantToRead, .kavitaCollection, .kavitaReadingList: .kavita
        case .jellyfinProgress, .jellyfinSubtitle, .jellyfinPlayed, .jellyfinWatchList: .jellyfin
        case .audiobookshelfProgress, .audiobookshelfSession, .audiobookshelfUpNext: .audiobookshelf
        case .hachidoriLookupCount, .hachidoriWordStatus: nil
        }
    }
}

public enum OutboxJobState: String, Codable, Sendable, DatabaseValueConvertible {
    /// Waiting to be sent (possibly backing off until `nextAttemptAt`).
    case pending
    /// Claimed by the worker; reset to pending on launch in case the app died mid-send.
    case inFlight
    case sent
    /// Needs user action (retry or edit). Never deleted automatically.
    case failed
}

public struct OutboxJob: Codable, Equatable, Identifiable, Sendable, FetchableRecord, MutablePersistableRecord {
    public var id: Int64?
    public var kind: OutboxJobKind
    public var coalesceKey: String?
    public var payload: Data
    public var state: OutboxJobState
    public var attempts: Int
    public var lastError: String?
    /// Set while the job waits for another one (`OutboxWait`): not a failure, and no attempt.
    public var waitingFor: String?
    public var nextAttemptAt: Date
    public var createdAt: Date
    public var updatedAt: Date
    /// The account it was made under (`ReaderMarkStore.accountKey`; nil for Anki, Hachidori and
    /// jobs from before): sent only while that account is signed in, held otherwise.
    public var account: String?

    public static let media = hasMany(OutboxMedia.self, using: OutboxMedia.jobForeignKey)

    public init(
        id: Int64? = nil, kind: OutboxJobKind, coalesceKey: String? = nil, payload: Data, state: OutboxJobState,
        attempts: Int = 0, lastError: String? = nil, waitingFor: String? = nil, nextAttemptAt: Date, createdAt: Date, updatedAt: Date,
        account: String? = nil
    ) {
        self.account = account
        self.id = id
        self.kind = kind
        self.coalesceKey = coalesceKey
        self.payload = payload
        self.state = state
        self.attempts = attempts
        self.lastError = lastError
        self.waitingFor = waitingFor
        self.nextAttemptAt = nextAttemptAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }

    public func decodePayload<P: Decodable>(_ type: P.Type) throws -> P {
        try JSONDecoder().decode(P.self, from: payload)
    }
}

public struct OutboxMedia: Codable, Equatable, Identifiable, Sendable, FetchableRecord, MutablePersistableRecord {
    public var id: Int64?
    public var jobId: Int64
    /// The Anki media slot, e.g. `picture` or `audio`.
    public var field: String
    /// Path relative to the outbox media directory.
    public var filename: String

    static let jobForeignKey = ForeignKey(["jobId"])

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

public struct OutboxMediaInput: Sendable, Equatable {
    public var field: String
    public var filename: String
    public init(field: String, filename: String) {
        self.field = field
        self.filename = filename
    }
}

public struct ClaimedJob: Sendable, Equatable {
    public var job: OutboxJob
    public var media: [OutboxMedia]
}

public struct OutboxSummary: Equatable, Sendable {
    public var pending: Int
    public var failed: Int
    public init(pending: Int, failed: Int) {
        self.pending = pending
        self.failed = failed
    }
    public static let empty = OutboxSummary(pending: 0, failed: 0)
}

public enum OutboxError: Error, Equatable {
    /// Coalesced jobs replace each other, which would orphan media files.
    case mediaNotAllowedForCoalescedJobs
    case jobNotFound
}

/// Database operations for the outbox. Every network write in the app is
/// enqueued here and delivered later by `OutboxWorker`.
public struct OutboxStore: Sendable {
    public static let maxBackoff: TimeInterval = 6 * 60 * 60
    public static let sentProgressRetention: TimeInterval = 7 * 24 * 60 * 60

    public let database: AppDatabase
    public let now: @Sendable () -> Date

    public init(database: AppDatabase, now: @escaping @Sendable () -> Date = Date.init) {
        self.database = database
        self.now = now
    }

    /// The signed-in account of each server (`ReaderMarkStore.accountKey`), read in the
    /// transaction already open (a second read on the same database would stop GRDB). The
    /// servers' accounts are in this database; only AnkiConnect's may be in the shared setup,
    /// and cards have no account.
    static func signedIn(_ db: Database) throws -> [ServerKind: String] {
        Dictionary(try ServerAccount.fetchAll(db).map { ($0.kind, ReaderMarkStore.accountKey($0)) }, uniquingKeysWith: { a, _ in a })
    }

    /// The account a job of this kind is made under now: none for Anki (a card made for one Anki
    /// is still wanted in another) or kinds without a server.
    static func account(for kind: OutboxJobKind, in accounts: [ServerKind: String]) -> String? {
        guard let server = kind.server, server != .anki else { return nil }
        return accounts[server]
    }

    /// The SQL condition for jobs of `kind` that belong to who's signed in (no account, or the
    /// signed-in one).
    static func ofSignedIn(_ kind: OutboxJobKind, _ db: Database) throws -> SQLExpression {
        guard let account = account(for: kind, in: try signedIn(db)) else { return Column("account") == nil }
        return Column("account") == nil || Column("account") == account
    }

    /// Message on a job made under another account than the one signed in.
    public static let otherAccount = "Made while signed in to another account: sent once you're back on it."

    /// Whether a job belongs to who's signed in: made under no account, or the one signed in.
    static func isSendable(_ job: OutboxJob, _ accounts: [ServerKind: String]) -> Bool {
        job.account == nil || job.account == account(for: job.kind, in: accounts)
    }

    /// The shortest wait `markWaiting` schedules.
    public static let minimumWait: TimeInterval = 1

    /// In an outbox several processes use (`AppDatabase.isShared`: Hiku and its extension), how
    /// long a job can be in flight before it's taken for one a process left behind (it ended
    /// mid-send): until then, the other process may still be sending it. An outbox only one
    /// process uses takes back everything in flight at launch.
    public static let staleInFlight: TimeInterval = 5 * 60
    /// A claim this far in the future means the clock was set back: taken as stale, not waited for.
    static let clockSlack: TimeInterval = 60

    /// Delay before the next attempt after `attempts` failures: 30s, 60s, 120s… capped at 6h.
    public static func backoff(afterAttempts attempts: Int) -> TimeInterval {
        let exponent = Double(max(attempts - 1, 0))
        return min(30 * pow(2, exponent), maxBackoff)
    }

    @discardableResult
    public func enqueue(
        _ payload: some Encodable,
        kind: OutboxJobKind,
        coalesceKey: String? = nil,
        media: [OutboxMediaInput] = [],
        notBefore: Date? = nil
    ) throws -> Int64 {
        try enqueue(kind: kind, payload: JSONEncoder().encode(payload), coalesceKey: coalesceKey, media: media, notBefore: notBefore)
    }

    /// Adds a job. If `coalesceKey` matches a job that is still pending, that job
    /// takes the new payload instead (newest progress wins). A job already in
    /// flight is left alone and a new pending job is added behind it.
    /// `notBefore` holds the job back (e.g. a few seconds so a mined card can be undone).
    @discardableResult
    public func enqueue(
        kind: OutboxJobKind,
        payload: Data,
        coalesceKey: String? = nil,
        media: [OutboxMediaInput] = [],
        notBefore: Date? = nil
    ) throws -> Int64 {
        if coalesceKey != nil && !media.isEmpty {
            throw OutboxError.mediaNotAllowedForCoalescedJobs
        }
        let now = now()
        return try database.writer.write { db in
            try Self.insert(db, kind: kind, payload: payload, coalesceKey: coalesceKey, media: media, notBefore: notBefore, now: now,
                            account: Self.account(for: kind, in: Self.signedIn(db)))
        }
    }

    /// Adds a job inside a write already open on this outbox's database, so a row and the job
    /// that sends it are saved together (a refresh can never see one without the other).
    @discardableResult
    public func enqueue(_ payload: some Encodable, kind: OutboxJobKind, coalesceKey: String, in db: Database) throws -> Int64 {
        try Self.insert(db, kind: kind, payload: JSONEncoder().encode(payload), coalesceKey: coalesceKey, media: [], notBefore: nil, now: now(),
                        account: Self.account(for: kind, in: Self.signedIn(db)))
    }

    private static func insert(_ db: Database, kind: OutboxJobKind, payload: Data, coalesceKey: String?, media: [OutboxMediaInput],
                               notBefore: Date?, now: Date, account: String?) throws -> Int64 {
        // Only a waiting job of the same account takes the new payload (another server's item
        // can have the same id).
        if let coalesceKey,
           var existing = try OutboxJob
               .filter(Column("coalesceKey") == coalesceKey && Column("state") == OutboxJobState.pending && Column("account") == account)
               .fetchOne(db) {
            existing.payload = payload
            existing.attempts = 0
            existing.lastError = nil
            existing.waitingFor = nil
            existing.nextAttemptAt = now
            existing.updatedAt = now
            try existing.update(db)
            return existing.id!
        }
        var job = OutboxJob(
            kind: kind, coalesceKey: coalesceKey, payload: payload, state: .pending,
            attempts: 0, lastError: nil, nextAttemptAt: max(notBefore ?? now, now), createdAt: now, updatedAt: now, account: account
        )
        try job.insert(db)
        for item in media {
            var row = OutboxMedia(jobId: job.id!, field: item.field, filename: item.filename)
            try row.insert(db)
        }
        return job.id!
    }

    /// Atomically marks due pending jobs of the given kinds as in flight and returns them, oldest first.
    public func claimDueJobs(kinds: Set<OutboxJobKind>, limit: Int = 20) throws -> [ClaimedJob] {
        guard !kinds.isEmpty else { return [] }
        // What's due is judged by the time itself: rounded down, a job enqueued in the same
        // millisecond (stored rounded to the nearest one, which can be the next) wasn't yet.
        let clock = now()
        // To the millisecond, as the database keeps it: the claim's mark (`ClaimedJob.job.updatedAt`).
        let now = Date(timeIntervalSince1970: (clock.timeIntervalSince1970 * 1000).rounded(.down) / 1000)
        let shared = database.isShared
        return try database.writer.write { db in
            // In a shared outbox, a job left in flight by a process that ended goes again (or goes
            // away, when a later one with its key exists).
            if shared { try Self.takeBackStale(db, now: now) }
            // A job of another account is held and passed over: it doesn't stop this account's.
            let jobs = try OutboxJob
                .filter(Column("state") == OutboxJobState.pending)
                .filter(Column("nextAttemptAt") <= clock)
                .filter(kinds.map(\.rawValue).contains(Column("kind")))
                .order(Column("createdAt"), Column("id"))
                .fetchAll(db)
            let accounts = try Self.signedIn(db)
            let sendable = jobs.filter { Self.isSendable($0, accounts) }.prefix(limit)
            return try sendable.map { job in
                var claimed = job
                claimed.state = .inFlight
                claimed.updatedAt = now
                try claimed.update(db)
                let media = try OutboxMedia.filter(Column("jobId") == job.id!).order(Column("id")).fetchAll(db)
                return ClaimedJob(job: claimed, media: media)
            }
        }
    }

    /// When the earliest backing-off job of these kinds becomes due.
    public func nextAttemptDate(kinds: Set<OutboxJobKind>) throws -> Date? {
        guard !kinds.isEmpty else { return nil }
        return try database.reader.read { db in
            let accounts = try Self.signedIn(db)
            let due = try OutboxJob
                .filter(Column("state") == OutboxJobState.pending)
                .filter(kinds.map(\.rawValue).contains(Column("kind")))
                .fetchAll(db)
                .filter { Self.isSendable($0, accounts) }
                .map(\.nextAttemptAt)
                .min()
            guard database.isShared else { return due }
            // A send cut off in another process: due again once it's stale.
            let now = now()
            let stale = try OutboxJob
                .filter(Column("state") == OutboxJobState.inFlight)
                .filter(kinds.map(\.rawValue).contains(Column("kind")))
                .fetchAll(db)
                .map { $0.updatedAt > now.addingTimeInterval(Self.clockSlack) ? now : $0.updatedAt.addingTimeInterval(Self.staleInFlight) }
                .min()
            return [due, stale].compactMap { $0 }.min()
        }
    }

    /// Says on the jobs of these kinds made under another account why they wait (the queue
    /// shows it), and takes it off those that can go again.
    public func noteHeldJobs(kinds: Set<OutboxJobKind>) throws {
        guard !kinds.isEmpty else { return }
        try database.writer.write { db in
            let jobs = try OutboxJob
                .filter(Column("state") == OutboxJobState.pending)
                .filter(kinds.map(\.rawValue).contains(Column("kind")))
                .fetchAll(db)
            let accounts = try Self.signedIn(db)
            for var job in jobs {
                let held = !Self.isSendable(job, accounts)
                if held, job.waitingFor != Self.otherAccount {
                    job.waitingFor = Self.otherAccount
                    try job.update(db)
                } else if !held, job.waitingFor == Self.otherAccount {
                    job.waitingFor = nil
                    try job.update(db)
                }
            }
        }
    }

    /// Marks a job sent and removes its media rows. Returns the media filenames
    /// so the caller can delete the files. `notice` stays on it (in `lastError`) for the queue.
    @discardableResult
    public func markSent(_ id: Int64, notice: String? = nil) throws -> [String] {
        let now = now()
        return try database.writer.write { db in
            guard var job = try OutboxJob.fetchOne(db, key: id) else { throw OutboxError.jobNotFound }
            job.state = .sent
            job.lastError = notice
            job.waitingFor = nil
            job.updatedAt = now
            try job.update(db)
            let media = try OutboxMedia.filter(Column("jobId") == id).fetchAll(db)
            _ = try OutboxMedia.filter(Column("jobId") == id).deleteAll(db)
            return media.map(\.filename)
        }
    }

    /// Records a transient failure and schedules the next attempt with backoff.
    public func markRetry(_ id: Int64, error: String, claimedAt claim: Date? = nil) throws {
        let now = now()
        try database.writer.write { db in
            guard var job = try OutboxJob.fetchOne(db, key: id) else { throw OutboxError.jobNotFound }
            // Taken back since (by another process, maybe sent): not this send's to change.
            guard Self.isStillClaimed(job, by: claim) else { return }
            job.attempts += 1
            job.lastError = error
            job.waitingFor = nil
            job.updatedAt = now
            job.nextAttemptAt = now.addingTimeInterval(Self.backoff(afterAttempts: job.attempts))
            try returnToPending(&job, db)
        }
    }

    /// The job waits for another one to go first (`OutboxWait`): looked at again after `delay`
    /// (at least `minimumWait`, so a lane never claims it again at once and spins), with no
    /// attempt counted, so a long wait never grows its back-off and never reads as a failure.
    public func markWaiting(_ id: Int64, for reason: String, after delay: TimeInterval, claimedAt claim: Date? = nil) throws {
        let delay = max(delay, Self.minimumWait)
        let now = now()
        try database.writer.write { db in
            guard var job = try OutboxJob.fetchOne(db, key: id) else { throw OutboxError.jobNotFound }
            // Taken back since (by another process, maybe sent): not this send's to change.
            guard Self.isStillClaimed(job, by: claim) else { return }
            job.waitingFor = reason
            job.updatedAt = now
            job.nextAttemptAt = now.addingTimeInterval(delay)
            try returnToPending(&job, db)
        }
    }

    /// Records a failure that needs the user (bad field mapping, rejected note…).
    public func markFailed(_ id: Int64, error: String, claimedAt claim: Date? = nil) throws {
        let now = now()
        try database.writer.write { db in
            guard var job = try OutboxJob.fetchOne(db, key: id) else { throw OutboxError.jobNotFound }
            // Taken back since (by another process, maybe sent): not this send's to change.
            guard Self.isStillClaimed(job, by: claim) else { return }
            // Kiku's Up Next sends whole lists: one refused for good while a newer list waits is
            // dropped (sent later, its old list would undo what was added since).
            if job.kind == .audiobookshelfUpNext, let key = job.coalesceKey,
               try OutboxJob.filter(Column("coalesceKey") == key && Column("account") == job.account && Column("id") > id
                                    && Column("state") == OutboxJobState.pending).fetchCount(db) > 0 {
                try job.delete(db)
                return
            }
            job.attempts += 1
            job.lastError = error
            job.waitingFor = nil
            job.state = .failed
            job.updatedAt = now
            try job.update(db)
        }
    }

    /// User-initiated retry of a failed (or backing-off) job: due immediately.
    public func retryNow(_ id: Int64) throws {
        let now = now()
        try database.writer.write { db in
            guard var job = try OutboxJob.fetchOne(db, key: id) else { throw OutboxError.jobNotFound }
            guard job.state == .failed || job.state == .pending else { return }
            job.nextAttemptAt = now
            job.updatedAt = now
            try returnToPending(&job, db)
        }
    }

    /// Deletes a job that hasn't been sent (Undo, or deleting a card in the queue).
    /// Returns its media filenames so the caller can delete the files; nil if the job
    /// is already in flight or sent.
    public func cancel(_ id: Int64) throws -> [String]? {
        try database.writer.write { db in
            guard let job = try OutboxJob.fetchOne(db, key: id) else { throw OutboxError.jobNotFound }
            guard job.state == .pending || job.state == .failed else { return nil }
            let media = try OutboxMedia.filter(Column("jobId") == id).fetchAll(db)
            try job.delete(db)
            return media.map(\.filename)
        }
    }

    /// Replaces an unsent job's payload (editing a queued card). Returns false if it's in flight or sent.
    @discardableResult
    public func updatePayload(_ id: Int64, payload: Data) throws -> Bool {
        let now = now()
        return try database.writer.write { db in
            guard var job = try OutboxJob.fetchOne(db, key: id) else { throw OutboxError.jobNotFound }
            guard job.state == .pending || job.state == .failed else { return false }
            job.payload = payload
            job.updatedAt = now
            try job.update(db)
            return true
        }
    }

    /// Records how far a job in flight got (a count sent one lookup at a time), so a retry
    /// sends only the rest.
    public func saveProgress(_ id: Int64, payload: Data) throws {
        let now = now()
        try database.writer.write { db in
            guard var job = try OutboxJob.fetchOne(db, key: id) else { throw OutboxError.jobNotFound }
            job.payload = payload
            job.updatedAt = now
            try job.update(db)
        }
    }

    public func job(_ id: Int64) throws -> ClaimedJob? {
        try database.reader.read { db in
            guard let job = try OutboxJob.fetchOne(db, key: id) else { return nil }
            return ClaimedJob(job: job, media: try OutboxMedia.filter(Column("jobId") == id).order(Column("id")).fetchAll(db))
        }
    }

    /// Makes every backing-off job due now (the user tapped Sync Now, or the network came back).
    /// Jobs still inside a `notBefore` hold (a card's undo window) aren't touched.
    @discardableResult
    public func retryWaitingNow() throws -> Int {
        let now = now()
        return try database.writer.write { db in
            try OutboxJob
                .filter(Column("state") == OutboxJobState.pending)
                .filter(Column("attempts") > 0)
                .filter(Column("nextAttemptAt") > now)
                .updateAll(db, Column("nextAttemptAt").set(to: now))
        }
    }

    /// Crash recovery: what a previous run left in flight goes back to pending, or away when a
    /// later job with its key exists (sent ones included: the old one mustn't overtake it). In a
    /// shared outbox only jobs in flight longer than `staleInFlight` (another process may be
    /// sending the rest).
    @discardableResult
    public func resetInFlight() throws -> Int {
        let now = now(), shared = database.isShared
        return try database.writer.write { db in
            if shared { return try Self.takeBackStale(db, now: now) }
            var count = 0
            for var job in try OutboxJob.filter(Column("state") == OutboxJobState.inFlight).fetchAll(db) {
                try Self.takeBack(&job, db, now: now)
                count += 1
            }
            return count
        }
    }

    /// Takes back the jobs in flight longer than `staleInFlight` (or claimed "in the future": the
    /// clock was set back). Returns how many.
    @discardableResult
    static func takeBackStale(_ db: Database, now: Date) throws -> Int {
        var count = 0
        for var job in try OutboxJob.filter(Column("state") == OutboxJobState.inFlight).fetchAll(db)
        where job.updatedAt < now.addingTimeInterval(-staleInFlight) || job.updatedAt > now.addingTimeInterval(clockSlack) {
            try takeBack(&job, db, now: now)
            count += 1
        }
        return count
    }

    /// A job back from flight: gone when a later one with its key (and account) exists, in any
    /// state but failed, else pending again.
    private static func takeBack(_ job: inout OutboxJob, _ db: Database, now: Date) throws {
        if let key = job.coalesceKey,
           try OutboxJob
               .filter(Column("coalesceKey") == key && Column("account") == job.account && Column("id") > job.id!)
               .filter([OutboxJobState.pending, .inFlight, .sent].map(\.rawValue).contains(Column("state")))
               .fetchCount(db) > 0 {
            try job.delete(db)
            return
        }
        job.state = .pending
        // It was due when claimed: due now, even with the clock set back since.
        job.nextAttemptAt = min(job.nextAttemptAt, now)
        try job.update(db)
    }

    /// Whether `job` is still the claim made at `claim` (nil: no check, as before claims had marks).
    static func isStillClaimed(_ job: OutboxJob, by claim: Date?) -> Bool {
        guard let claim else { return true }
        return job.state == .inFlight && abs(job.updatedAt.timeIntervalSince(claim)) < 0.001
    }

    /// The coalesce keys of reading progress changes not sent yet: waiting, backing off, held or
    /// being sent (one that failed for good no longer counts).
    public static func unsentProgressKeys(_ db: Database) throws -> Set<String> {
        Set(try String?.fetchAll(db, OutboxJob.select(Column("coalesceKey"))
            .filter(Column("kind") == OutboxJobKind.kavitaProgress
                    && [OutboxJobState.pending.rawValue, OutboxJobState.inFlight.rawValue].contains(Column("state")))
            .filter(try ofSignedIn(.kavitaProgress, db)))
            .compactMap(\.self))
    }

    public func unsentProgressKeys() throws -> Set<String> {
        try database.reader.read { try Self.unsentProgressKeys($0) }
    }

    /// The progress jobs with these keys not sent yet (as `unsentProgressKeys`).
    public func unsentProgressJobs(coalesceKeys: [String]) throws -> [OutboxJob] {
        try database.reader.read { db in
            try OutboxJob.filter(Column("kind") == OutboxJobKind.kavitaProgress && coalesceKeys.contains(Column("coalesceKey"))
                                 && [OutboxJobState.pending.rawValue, OutboxJobState.inFlight.rawValue].contains(Column("state")))
                .filter(try Self.ofSignedIn(.kavitaProgress, db))
                .fetchAll(db)
        }
    }

    /// Whether this chapter has a progress change not sent yet (`LocalReadingProgress.progressKeys`).
    public func hasUnsentProgress(chapterId: Int, seriesId: Int) throws -> Bool {
        let keys = try unsentProgressKeys()
        return LocalReadingProgress.progressKeys(chapterId: chapterId, seriesId: seriesId).contains(where: keys.contains)
    }

    /// The last job with one of these coalesce keys that was sent (kept `sentProgressRetention`),
    /// leaving out `job` itself.
    public func lastSent(coalesceKeys: [String], kind: OutboxJobKind, excluding job: Int64?) throws -> OutboxJob? {
        try database.reader.read { db in
            try OutboxJob.filter(Column("kind") == kind && coalesceKeys.contains(Column("coalesceKey")) && Column("state") == OutboxJobState.sent)
                .filter(try Self.ofSignedIn(kind, db))
                .filter(Column("id") != (job ?? -1))
                .order(Column("updatedAt").desc, Column("id").desc).fetchOne(db)
        }
    }

    /// Deletes sent progress jobs older than the retention window. Sent cards are kept as history.
    @discardableResult
    public func pruneSentProgress() throws -> Int {
        let cutoff = now().addingTimeInterval(-Self.sentProgressRetention)
        return try database.writer.write { db in
            try OutboxJob
                .filter(Column("state") == OutboxJobState.sent)
                .filter(Column("kind") != OutboxJobKind.ankiNote)
                .filter(Column("updatedAt") < cutoff)
                .deleteAll(db)
        }
    }

    public func jobs(states: Set<OutboxJobState>) throws -> [OutboxJob] {
        try database.reader.read { db in
            try OutboxJob
                .filter(states.map(\.rawValue).contains(Column("state")))
                .order(Column("createdAt").desc, Column("id").desc)
                .fetchAll(db)
        }
    }

    /// What's waiting to send (pending, in flight or failed), by kind: Settings' status card
    /// and Advanced ▸ Waiting to Sync.
    public func waitingCounts() throws -> [OutboxJobKind: Int] {
        try database.reader.read(Self.fetchWaitingCounts)
    }

    public func observeWaitingCounts() -> AsyncThrowingStream<[OutboxJobKind: Int], any Error> {
        database.values(Self.fetchWaitingCounts)
    }

    @Sendable private static func fetchWaitingCounts(_ db: Database) throws -> [OutboxJobKind: Int] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT kind, COUNT(*) AS count FROM outboxJob WHERE state IN (?, ?, ?) GROUP BY kind
            """, arguments: [OutboxJobState.pending.rawValue, OutboxJobState.inFlight.rawValue, OutboxJobState.failed.rawValue])
        var counts: [OutboxJobKind: Int] = [:]
        for row in rows {
            if let kind = OutboxJobKind(rawValue: row["kind"]) { counts[kind] = row["count"] }
        }
        return counts
    }

    /// The coalesce keys of a kind's jobs still to be sent (waiting, sending or failed and listed).
    static func queuedKeys(_ db: Database, kind: OutboxJobKind) throws -> Set<String> {
        let keys = try String?.fetchAll(db, OutboxJob
            .select(Column("coalesceKey"))
            .filter(Column("kind") == kind)
            .filter([OutboxJobState.pending.rawValue, OutboxJobState.inFlight.rawValue, OutboxJobState.failed.rawValue].contains(Column("state"))))
        return Set(keys.compactMap(\.self))
    }

    /// The coalesce keys of a kind's jobs still to be sent: waiting or being sent (not failed).
    static func sendingKeys(_ db: Database, kind: OutboxJobKind) throws -> Set<String> {
        Set(try String?.fetchAll(db, OutboxJob.select(Column("coalesceKey"))
            .filter(Column("kind") == kind && [OutboxJobState.pending.rawValue, OutboxJobState.inFlight.rawValue].contains(Column("state"))))
            .compactMap(\.self))
    }

    /// The coalesce keys of a kind's jobs waiting (not yet being sent).
    static func pendingKeys(_ db: Database, kind: OutboxJobKind) throws -> Set<String> {
        Set(try String?.fetchAll(db, OutboxJob.select(Column("coalesceKey"))
            .filter(Column("kind") == kind && Column("state") == OutboxJobState.pending)).compactMap(\.self))
    }

    /// Deletes the unsent jobs with these coalesce keys, inside a write (a jobs' row removed with
    /// them). One being sent is left to finish; it finds its row gone.
    public static func cancel(_ db: Database, coalesceKeys keys: [String]) throws {
        guard !keys.isEmpty else { return }
        // Only the signed-in account's (another account's waiting change for an item with the same
        // id is that account's).
        let accounts = try signedIn(db)
        for job in try OutboxJob
            .filter(keys.contains(Column("coalesceKey")))
            .filter([OutboxJobState.pending.rawValue, OutboxJobState.failed.rawValue].contains(Column("state")))
            .fetchAll(db) where isSendable(job, accounts) {
            try job.delete(db)
        }
    }

    /// Deletes every unsent job of a progress kind (Advanced ▸ Waiting to Sync ▸ Clear).
    /// Cards go through `MiningService.cancel`, which also removes their media.
    @discardableResult
    public func cancelAll(kind: OutboxJobKind) throws -> Int {
        precondition(kind != .ankiNote, "cards are cancelled one by one with their media")
        return try database.writer.write { db in
            try OutboxJob
                .filter(Column("kind") == kind)
                .filter([OutboxJobState.pending.rawValue, OutboxJobState.failed.rawValue].contains(Column("state")))
                .deleteAll(db)
        }
    }

    /// The kinds kept on the device, unsent: writes to a demo server. Kept in the database so
    /// they're held from launch, before the accounts are read.
    public func heldKinds() throws -> Set<OutboxJobKind> {
        try database.reader.read { db in
            Set(try String.fetchAll(db, sql: "SELECT kind FROM outboxHeld").compactMap(OutboxJobKind.init(rawValue:)))
        }
    }

    /// Holds `kinds` from now on (a kind already held keeps its start). Kinds held until now and
    /// not any more are a demo server left behind: the jobs written while it was held are
    /// deleted, never sent (they name the demo server's items, which would be wrong on any
    /// other). Jobs from before, for the user's own server, stay queued. Returns how many were
    /// discarded.
    @discardableResult
    public func setHeld(_ kinds: Set<OutboxJobKind>) throws -> Int {
        let now = now()
        return try database.writer.write { db in
            var since: [OutboxJobKind: Date] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT kind, since FROM outboxHeld") {
                if let kind = OutboxJobKind(rawValue: row["kind"]) { since[kind] = row["since"] }
            }
            var discarded = 0
            for (kind, start) in since where !kinds.contains(kind) {
                // Written or rewritten (coalesced) since the hold began.
                discarded += try OutboxJob.filter(Column("kind") == kind && Column("updatedAt") >= start).deleteAll(db)
            }
            try db.execute(sql: "DELETE FROM outboxHeld")
            for kind in kinds {
                try db.execute(sql: "INSERT INTO outboxHeld (kind, since) VALUES (?, ?)", arguments: [kind.rawValue, since[kind] ?? now])
            }
            return discarded
        }
    }

    public func summary() throws -> OutboxSummary {
        try database.reader.read(Self.fetchSummary)
    }

    public func observeSummary() -> AsyncThrowingStream<OutboxSummary, any Error> {
        database.values(Self.fetchSummary)
    }

    public func observeJobs(states: Set<OutboxJobState>) -> AsyncThrowingStream<[OutboxJob], any Error> {
        database.values { db in
            try OutboxJob
                .filter(states.map(\.rawValue).contains(Column("state")))
                .order(Column("createdAt").desc, Column("id").desc)
                .fetchAll(db)
        }
    }

    @Sendable private static func fetchSummary(_ db: Database) throws -> OutboxSummary {
        OutboxSummary(
            pending: try OutboxJob
                .filter([OutboxJobState.pending.rawValue, OutboxJobState.inFlight.rawValue].contains(Column("state")))
                .fetchCount(db),
            failed: try OutboxJob.filter(Column("state") == OutboxJobState.failed).fetchCount(db)
        )
    }

    /// Moves a job back to pending. If another pending job already holds its
    /// coalesce key (newer progress enqueued meanwhile), the newer one wins and
    /// this one is dropped. Jobs without a key (cards) are never dropped.
    private func returnToPending(_ job: inout OutboxJob, _ db: Database) throws {
        if let key = job.coalesceKey,
           try OutboxJob
               .filter(Column("coalesceKey") == key && Column("state") == OutboxJobState.pending && Column("account") == job.account)
               .filter(Column("id") != job.id!)
               .fetchCount(db) > 0 {
            try job.delete(db)
            return
        }
        job.state = .pending
        try job.update(db)
    }
}
