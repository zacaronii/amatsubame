@testable import Core
import Foundation
import GRDB
import Synchronization
import Testing

/// Jobs remember the account they were made under: another account signed in holds them
/// (without holding up its own jobs), and signing back in sends them.
@Suite struct OutboxAccountTests {
    final class SignedIn: Sendable {
        let account = Mutex<String?>("https://k.example#ann")
        func set(_ value: String?) { account.withLock { $0 = value } }
    }

    func store(_ signedIn: SignedIn) throws -> OutboxStore {
        OutboxStore(database: try AppDatabase.inMemory(), account: { kind in kind == .kavita ? signedIn.account.withLock { $0 } : nil })
    }

    struct Progress: Codable { var page: Int }

    @Test func anotherAccountsJobsWaitWithoutHoldingUpTheirLane() throws {
        let signedIn = SignedIn()
        let outbox = try store(signedIn)
        let ann = try outbox.enqueue(Progress(page: 1), kind: .kavitaProgress, coalesceKey: "kavita.chapter.7")
        signedIn.set("https://k.example#bob")
        let bob = try outbox.enqueue(Progress(page: 9), kind: .kavitaProgress, coalesceKey: "kavita.chapter.7")
        #expect(ann != bob, "the same chapter id under another account isn't the same job")
        let claimed = try outbox.claimDueJobs(kinds: [.kavitaProgress])
        #expect(claimed.map(\.job.id) == [bob], "bob's goes, ann's waits")
        try outbox.noteHeldJobs(kinds: [.kavitaProgress])
        let held = try #require(try outbox.jobs(states: [.pending]).first { $0.id == ann })
        #expect(held.waitingFor == OutboxStore.otherAccount)
        // Back on ann: hers goes, as she made it.
        signedIn.set("https://k.example#ann")
        try outbox.noteHeldJobs(kinds: [.kavitaProgress])
        #expect(try outbox.jobs(states: [.pending]).first { $0.id == ann }?.waitingFor == nil)
        let again = try outbox.claimDueJobs(kinds: [.kavitaProgress])
        #expect(again.map(\.job.id) == [ann])
        #expect(try JSONDecoder().decode(Progress.self, from: again[0].job.payload).page == 1)
    }

    @Test func signedOutHoldsTheJobsOfAnAccount() throws {
        let signedIn = SignedIn()
        let outbox = try store(signedIn)
        _ = try outbox.enqueue(Progress(page: 1), kind: .kavitaProgress)
        signedIn.set(nil)
        #expect(try outbox.claimDueJobs(kinds: [.kavitaProgress]).isEmpty)
    }

    /// A held job isn't due as far as retries go: otherwise the worker would wake every second.
    @Test func heldJobsDontScheduleRetries() throws {
        let signedIn = SignedIn()
        let outbox = try store(signedIn)
        _ = try outbox.enqueue(Progress(page: 1), kind: .kavitaProgress)
        signedIn.set("https://other.example#ann")
        #expect(try outbox.nextAttemptDate(kinds: [.kavitaProgress]) == nil)
    }

    /// Anki cards and jobs from before have no account: they go whoever is signed in.
    @Test func cardsAndOlderJobsGoAsBefore() throws {
        let signedIn = SignedIn()
        let outbox = try store(signedIn)
        _ = try outbox.enqueue(Progress(page: 1), kind: .ankiNote)
        try outbox.database.writer.write { db in
            var older = OutboxJob(kind: .kavitaProgress, payload: Data("{}".utf8), state: .pending, nextAttemptAt: .distantPast,
                                  createdAt: .distantPast, updatedAt: .distantPast)
            try older.insert(db)
        }
        signedIn.set("https://k.example#bob")
        #expect(try outbox.jobs(states: [.pending]).allSatisfy { $0.account == nil })
        #expect(try outbox.claimDueJobs(kinds: [.ankiNote, .kavitaProgress]).count == 2)
    }
}
