import Core
import Foundation
import GRDB
import Synchronization
import Testing

/// A controllable clock for backoff and retention tests.
final class TestClock: Sendable {
    private let current = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    var now: Date { current.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { current.withLock { $0 += seconds } }
}

struct Progress: Codable, Equatable {
    var chapterId: Int
    var page: Int
}

struct Card: Codable, Equatable {
    var expression: String
}

@Suite struct OutboxStoreTests {
    let clock = TestClock()
    let store: OutboxStore

    init() throws {
        let clock = clock
        store = OutboxStore(database: try AppDatabase.inMemory(), now: { clock.now })
    }

    @Test func waitingIsCountedAndClearedByKind() throws {
        _ = try store.enqueue(Card(expression: "食べる"), kind: .ankiNote)
        _ = try store.enqueue(Card(expression: "飲む"), kind: .ankiNote)
        _ = try store.enqueue(Progress(chapterId: 1, page: 2), kind: .kavitaProgress, coalesceKey: "kavita.chapter.1")
        _ = try store.enqueue(Progress(chapterId: 2, page: 5), kind: .kavitaProgress, coalesceKey: "kavita.chapter.2")
        #expect(try store.waitingCounts() == [.ankiNote: 2, .kavitaProgress: 2])
        #expect(try store.cancelAll(kind: .kavitaProgress) == 2)
        #expect(try store.waitingCounts() == [.ankiNote: 2])
    }

    @Test func enqueuedJobIsPendingAndDue() throws {
        let id = try store.enqueue(Card(expression: "食べる"), kind: .ankiNote)
        let claimed = try store.claimDueJobs(kinds: [.ankiNote])
        #expect(claimed.map(\.job.id) == [id])
        #expect(claimed[0].job.state == .inFlight)
        #expect(try claimed[0].job.decodePayload(Card.self) == Card(expression: "食べる"))
    }

    @Test func progressForSameKeyCollapsesToNewest() throws {
        let first = try store.enqueue(Progress(chapterId: 1, page: 3), kind: .kavitaProgress, coalesceKey: "kavita.chapter.1")
        let second = try store.enqueue(Progress(chapterId: 1, page: 5), kind: .kavitaProgress, coalesceKey: "kavita.chapter.1")
        try store.enqueue(Progress(chapterId: 2, page: 1), kind: .kavitaProgress, coalesceKey: "kavita.chapter.2")

        #expect(first == second)
        let pending = try store.jobs(states: [.pending])
        #expect(pending.count == 2)
        let chapter1 = try #require(pending.first { $0.coalesceKey == "kavita.chapter.1" })
        #expect(try chapter1.decodePayload(Progress.self).page == 5)
    }

    @Test func coalescingResetsBackoff() throws {
        let id = try store.enqueue(Progress(chapterId: 1, page: 3), kind: .kavitaProgress, coalesceKey: "k")
        _ = try store.claimDueJobs(kinds: [.kavitaProgress])
        try store.markRetry(id, error: "offline")
        try store.enqueue(Progress(chapterId: 1, page: 4), kind: .kavitaProgress, coalesceKey: "k")

        let job = try #require(try store.jobs(states: [.pending]).first)
        #expect(job.attempts == 0)
        #expect(job.lastError == nil)
        #expect(job.nextAttemptAt == clock.now)
    }

    @Test func newProgressWhileInFlightIsQueuedBehindIt() throws {
        let first = try store.enqueue(Progress(chapterId: 1, page: 3), kind: .kavitaProgress, coalesceKey: "k")
        _ = try store.claimDueJobs(kinds: [.kavitaProgress])
        let second = try store.enqueue(Progress(chapterId: 1, page: 9), kind: .kavitaProgress, coalesceKey: "k")
        #expect(first != second)

        // The in-flight send fails: the stale job is dropped, the newer one survives.
        try store.markRetry(first, error: "offline")
        let remaining = try store.jobs(states: [.pending, .inFlight, .failed])
        #expect(remaining.map(\.id) == [second])
        #expect(try remaining[0].decodePayload(Progress.self).page == 9)
    }

    @Test func cardsAreNeverCollapsed() throws {
        try store.enqueue(Card(expression: "食べる"), kind: .ankiNote)
        try store.enqueue(Card(expression: "食べる"), kind: .ankiNote)
        #expect(try store.jobs(states: [.pending]).count == 2)
    }

    @Test func coalescedJobsCannotCarryMedia() {
        #expect(throws: OutboxError.mediaNotAllowedForCoalescedJobs) {
            try store.enqueue(
                Progress(chapterId: 1, page: 1), kind: .kavitaProgress, coalesceKey: "k",
                media: [OutboxMediaInput(field: "picture", filename: "a.jpg")]
            )
        }
    }

    @Test func retryBacksOffExponentiallyWithCap() throws {
        #expect(OutboxStore.backoff(afterAttempts: 1) == 30)
        #expect(OutboxStore.backoff(afterAttempts: 2) == 60)
        #expect(OutboxStore.backoff(afterAttempts: 5) == 480)
        #expect(OutboxStore.backoff(afterAttempts: 40) == OutboxStore.maxBackoff)

        let id = try store.enqueue(Card(expression: "a"), kind: .ankiNote)
        _ = try store.claimDueJobs(kinds: [.ankiNote])
        try store.markRetry(id, error: "offline")

        #expect(try store.claimDueJobs(kinds: [.ankiNote]).isEmpty)
        clock.advance(29)
        #expect(try store.claimDueJobs(kinds: [.ankiNote]).isEmpty)
        clock.advance(1)
        let claimed = try store.claimDueJobs(kinds: [.ankiNote])
        #expect(claimed.first?.job.attempts == 1)
        #expect(claimed.first?.job.lastError == "offline")
    }

    @Test func failedCardsStayUntilRetriedByUser() throws {
        let id = try store.enqueue(Card(expression: "a"), kind: .ankiNote)
        _ = try store.claimDueJobs(kinds: [.ankiNote])
        try store.markFailed(id, error: "cannot create note because it is empty")

        clock.advance(365 * 24 * 3600)
        try store.pruneSentProgress()
        #expect(try store.claimDueJobs(kinds: [.ankiNote]).isEmpty)
        #expect(try store.summary() == OutboxSummary(pending: 0, failed: 1))

        try store.retryNow(id)
        #expect(try store.claimDueJobs(kinds: [.ankiNote]).map(\.job.id) == [id])
    }

    @Test func inFlightJobsResetOnLaunch() throws {
        let id = try store.enqueue(Card(expression: "a"), kind: .ankiNote)
        _ = try store.claimDueJobs(kinds: [.ankiNote])
        #expect(try store.claimDueJobs(kinds: [.ankiNote]).isEmpty)

        #expect(try store.resetInFlight() == 1)
        #expect(try store.claimDueJobs(kinds: [.ankiNote]).map(\.job.id) == [id])
    }

    /// An Up Next list refused for good while a newer one waits is dropped (sent later, it would
    /// undo the newer one); other kinds keep a failed job for the user.
    @Test func aRefusedUpNextListGivesWayToANewerOne() throws {
        let old = try store.enqueue(Progress(chapterId: 1, page: 1), kind: .audiobookshelfUpNext, coalesceKey: "abs-upnext:lib")
        _ = try store.claimDueJobs(kinds: [.audiobookshelfUpNext])
        let newer = try store.enqueue(Progress(chapterId: 1, page: 2), kind: .audiobookshelfUpNext, coalesceKey: "abs-upnext:lib")
        try store.markFailed(old, error: "refused")
        #expect(try store.jobs(states: [.failed]).isEmpty)
        #expect(try store.jobs(states: [.pending]).map(\.id) == [newer])

        let card = try store.enqueue(Progress(chapterId: 2, page: 1), kind: .kavitaProgress, coalesceKey: "k")
        _ = try store.claimDueJobs(kinds: [.kavitaProgress])
        try store.enqueue(Progress(chapterId: 2, page: 2), kind: .kavitaProgress, coalesceKey: "k")
        try store.markFailed(card, error: "refused")
        #expect(try store.jobs(states: [.failed]).map(\.id) == [card])
    }

    /// An outbox several processes use (Hiku and its extension).
    func sharedStore() throws -> OutboxStore {
        let clock = clock
        return OutboxStore(database: try AppDatabase(DatabaseQueue(), isShared: true), now: { clock.now })
    }

    /// In a shared outbox a job left in flight goes back only once it's been in flight a while:
    /// the other process may be sending it right now. Claiming takes it back too, without a launch.
    @Test func aSharedOutboxTakesBackOnlyStaleJobs() throws {
        let store = try sharedStore()
        let id = try store.enqueue(Card(expression: "a"), kind: .ankiNote)
        _ = try store.claimDueJobs(kinds: [.ankiNote])
        clock.advance(60)
        #expect(try store.resetInFlight() == 0, "another process may be sending it")
        #expect(try store.claimDueJobs(kinds: [.ankiNote]).isEmpty)
        clock.advance(OutboxStore.staleInFlight)
        #expect(try store.claimDueJobs(kinds: [.ankiNote]).map(\.job.id) == [id])
    }

    /// A send cut off in another process has a time to be tried again, so the worker wakes for it.
    @Test func aCutOffSendHasATimeToWakeFor() throws {
        let store = try sharedStore()
        try store.enqueue(Card(expression: "a"), kind: .ankiNote)
        let claimed = try #require(try store.claimDueJobs(kinds: [.ankiNote]).first)
        #expect(try store.nextAttemptDate(kinds: [.ankiNote]) == claimed.job.updatedAt.addingTimeInterval(OutboxStore.staleInFlight))
    }

    /// Taken back, an old job never overtakes a later one with its key, even one already sent:
    /// it goes away (page 10 cut off, page 50 sent, page 10 must not follow).
    @Test func aStaleJobDoesntOvertakeALaterOne() throws {
        for shared in [true, false] {
            let store = shared ? try sharedStore() : self.store
            let old = try store.enqueue(Progress(chapterId: 1, page: 10), kind: .kavitaProgress, coalesceKey: "c1")
            _ = try store.claimDueJobs(kinds: [.kavitaProgress])
            clock.advance(60)
            let later = try store.enqueue(Progress(chapterId: 1, page: 50), kind: .kavitaProgress, coalesceKey: "c1")
            #expect(try store.claimDueJobs(kinds: [.kavitaProgress]).map(\.job.id) == [later])
            try store.markSent(later)
            clock.advance(OutboxStore.staleInFlight)
            if !shared { try store.resetInFlight() }
            #expect(try store.claimDueJobs(kinds: [.kavitaProgress]).isEmpty)
            #expect(try store.jobs(states: [.pending, .inFlight]).allSatisfy { $0.id != old }, "shared: \(shared)")
        }
    }

    /// A send's outcome lands only on its own claim: once the job was taken back and claimed
    /// again (by another process), a late failure from the first doesn't touch it.
    @Test func aLateOutcomeChangesOnlyItsOwnClaim() throws {
        let store = try sharedStore()
        let id = try store.enqueue(Card(expression: "a"), kind: .ankiNote)
        let first = try #require(try store.claimDueJobs(kinds: [.ankiNote]).first)
        clock.advance(OutboxStore.staleInFlight + 1)
        let second = try #require(try store.claimDueJobs(kinds: [.ankiNote]).first)
        try store.markFailed(id, error: "Already in Anki.", claimedAt: first.job.updatedAt)
        try store.markWaiting(id, for: "later", after: 60, claimedAt: first.job.updatedAt)
        #expect(try store.jobs(states: [.inFlight]).map(\.id) == [id], "the second claim is still sending it")
        try store.markRetry(id, error: "timed out", claimedAt: second.job.updatedAt)
        #expect(try store.jobs(states: [.pending]).first { $0.id == id }?.lastError == "timed out")
    }

    /// The clock set back: a claim "in the future" is taken back, not waited out.
    @Test func aClockSetBackDoesntStrandAJob() throws {
        let store = try sharedStore()
        let id = try store.enqueue(Card(expression: "a"), kind: .ankiNote)
        _ = try store.claimDueJobs(kinds: [.ankiNote])
        clock.advance(-3600)
        #expect(try store.claimDueJobs(kinds: [.ankiNote]).map(\.job.id) == [id])
    }

    /// A job enqueued in the same millisecond as the claim is due: where the database's date text
    /// rounds to the nearest millisecond (x.0009 kept as the next one), judged by the claim time
    /// rounded down it looked a millisecond early and waited for the worker's next wake.
    @Test(arguments: [0.0009, 0.0004, 0.0])
    func aJobEnqueuedInTheClaimsMillisecondIsDue(fraction: Double) throws {
        let clock = TestClock()
        clock.advance(fraction)
        let store = OutboxStore(database: try AppDatabase.inMemory(), now: { clock.now })
        let id = try store.enqueue(Progress(chapterId: 1, page: 1), kind: .kavitaProgress, coalesceKey: "c1")
        #expect(try store.claimDueJobs(kinds: [.kavitaProgress]).map(\.job.id) == [id])
    }

    @Test func claimOnlyReturnsRequestedKinds() throws {
        try store.enqueue(Card(expression: "a"), kind: .ankiNote)
        try store.enqueue(Progress(chapterId: 1, page: 1), kind: .kavitaProgress, coalesceKey: "k")
        #expect(try store.claimDueJobs(kinds: []).isEmpty)
        #expect(try store.claimDueJobs(kinds: [.kavitaProgress]).map(\.job.kind) == [.kavitaProgress])
        #expect(try store.jobs(states: [.pending]).map(\.kind) == [.ankiNote])
    }

    @Test func claimReturnsOldestFirst() throws {
        let a = try store.enqueue(Card(expression: "a"), kind: .ankiNote)
        clock.advance(1)
        let b = try store.enqueue(Card(expression: "b"), kind: .ankiNote)
        #expect(try store.claimDueJobs(kinds: [.ankiNote]).map(\.job.id) == [a, b])
    }

    @Test func sentReturnsMediaFilenamesAndKeepsCardHistory() throws {
        let id = try store.enqueue(
            Card(expression: "a"), kind: .ankiNote,
            media: [OutboxMediaInput(field: "picture", filename: "p.webp"), OutboxMediaInput(field: "audio", filename: "s.mp3")]
        )
        let claimed = try store.claimDueJobs(kinds: [.ankiNote])
        #expect(claimed[0].media.map(\.field) == ["picture", "audio"])

        #expect(try store.markSent(id) == ["p.webp", "s.mp3"])
        clock.advance(30 * 24 * 3600)
        try store.pruneSentProgress()
        #expect(try store.jobs(states: [.sent]).map(\.id) == [id])
    }

    @Test func sentProgressIsPrunedAfterRetention() throws {
        let id = try store.enqueue(Progress(chapterId: 1, page: 1), kind: .kavitaProgress, coalesceKey: "k")
        _ = try store.claimDueJobs(kinds: [.kavitaProgress])
        try store.markSent(id)

        clock.advance(OutboxStore.sentProgressRetention - 1)
        #expect(try store.pruneSentProgress() == 0)
        clock.advance(2)
        #expect(try store.pruneSentProgress() == 1)
    }

    @Test func summaryCountsInFlightAsPending() throws {
        try store.enqueue(Card(expression: "a"), kind: .ankiNote)
        try store.enqueue(Card(expression: "b"), kind: .ankiNote)
        _ = try store.claimDueJobs(kinds: [.ankiNote], limit: 1)
        #expect(try store.summary() == OutboxSummary(pending: 2, failed: 0))
    }
}

@Suite struct ObservationTests {
    @Test func summaryStreamEmitsOnChange() async throws {
        let store = OutboxStore(database: try AppDatabase.inMemory())
        var iterator = store.observeSummary().makeAsyncIterator()
        #expect(try await iterator.next() == .empty)
        try store.enqueue(Card(expression: "a"), kind: .ankiNote)
        #expect(try await iterator.next() == OutboxSummary(pending: 1, failed: 0))
    }
}
