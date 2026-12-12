@testable import Core
import Foundation
import GRDB
import Testing

/// Jobs remember the account they were made under: another account signed in holds them
/// (without holding up its own jobs), and signing back in sends them.
@Suite struct OutboxAccountTests {
    struct Progress: Codable { var page: Int }

    func signIn(_ outbox: OutboxStore, _ user: String?, at url: String = "https://k.example") throws {
        try outbox.database.writer.write { db in
            try db.execute(sql: "DELETE FROM serverAccount WHERE kind = 'kavita'")
            if let user {
                try ServerAccount(kind: .kavita, baseURL: URL(string: url)!, username: user).insert(db)
            }
        }
    }

    func outbox() throws -> OutboxStore {
        let outbox = OutboxStore(database: try AppDatabase.inMemory())
        try signIn(outbox, "ann")
        return outbox
    }

    @Test func anotherAccountsJobsWaitWithoutHoldingUpTheirLane() throws {
        let outbox = try outbox()
        let ann = try outbox.enqueue(Progress(page: 1), kind: .kavitaProgress, coalesceKey: "kavita.chapter.7")
        try signIn(outbox, "bob")
        let bob = try outbox.enqueue(Progress(page: 9), kind: .kavitaProgress, coalesceKey: "kavita.chapter.7")
        #expect(ann != bob, "the same chapter id under another account isn't the same job")
        let claimed = try outbox.claimDueJobs(kinds: [.kavitaProgress])
        #expect(claimed.map(\.job.id) == [bob], "bob's goes, ann's waits")
        try outbox.noteHeldJobs(kinds: [.kavitaProgress])
        #expect(try outbox.jobs(states: [.pending]).first { $0.id == ann }?.waitingFor == OutboxStore.otherAccount)
        // Back on ann: hers goes, as she made it.
        try signIn(outbox, "ann")
        try outbox.noteHeldJobs(kinds: [.kavitaProgress])
        #expect(try outbox.jobs(states: [.pending]).first { $0.id == ann }?.waitingFor == nil)
        let again = try outbox.claimDueJobs(kinds: [.kavitaProgress])
        #expect(again.map(\.job.id) == [ann])
        #expect(try JSONDecoder().decode(Progress.self, from: again[0].job.payload).page == 1)
    }

    /// Ann's change is being sent when the account switches and Bob changes the same chapter:
    /// her send failing mustn't drop hers in favour of his.
    @Test func aFailedSendKeepsItsAccountsJob() throws {
        let outbox = try outbox()
        let ann = try outbox.enqueue(Progress(page: 1), kind: .kavitaProgress, coalesceKey: "kavita.chapter.7")
        _ = try outbox.claimDueJobs(kinds: [.kavitaProgress])
        try signIn(outbox, "bob")
        _ = try outbox.enqueue(Progress(page: 9), kind: .kavitaProgress, coalesceKey: "kavita.chapter.7")
        try outbox.markRetry(ann, error: "offline")
        #expect(try outbox.jobs(states: [.pending]).contains { $0.id == ann })
    }

    /// Clearing a chapter's waiting change (marked read or unread) clears the signed-in account's,
    /// not another account's for a chapter with the same id.
    @Test func cancellingLeavesAnotherAccountsJob() throws {
        let outbox = try outbox()
        let ann = try outbox.enqueue(Progress(page: 1), kind: .kavitaProgress, coalesceKey: "kavita.chapter.7")
        try signIn(outbox, "bob")
        let bob = try outbox.enqueue(Progress(page: 9), kind: .kavitaProgress, coalesceKey: "kavita.chapter.7")
        try outbox.database.writer.write { try OutboxStore.cancel($0, coalesceKeys: ["kavita.chapter.7"]) }
        let left = try outbox.jobs(states: [.pending]).map(\.id)
        #expect(left == [ann] && !left.contains(bob))
    }

    @Test func signedOutHoldsTheJobsOfAnAccount() throws {
        let outbox = try outbox()
        _ = try outbox.enqueue(Progress(page: 1), kind: .kavitaProgress)
        try signIn(outbox, nil)
        #expect(try outbox.claimDueJobs(kinds: [.kavitaProgress]).isEmpty)
    }

    /// A held job isn't due as far as retries go: otherwise the worker would wake every second.
    @Test func heldJobsDontScheduleRetries() throws {
        let outbox = try outbox()
        _ = try outbox.enqueue(Progress(page: 1), kind: .kavitaProgress)
        try signIn(outbox, "ann", at: "https://other.example")
        #expect(try outbox.nextAttemptDate(kinds: [.kavitaProgress]) == nil)
    }

    /// Anki cards and jobs from before have no account: they go whoever is signed in.
    @Test func cardsAndOlderJobsGoAsBefore() throws {
        let outbox = try outbox()
        _ = try outbox.enqueue(Progress(page: 1), kind: .ankiNote)
        try outbox.database.writer.write { db in
            var older = OutboxJob(kind: .kavitaProgress, payload: Data("{}".utf8), state: .pending, nextAttemptAt: .distantPast,
                                  createdAt: .distantPast, updatedAt: .distantPast)
            try older.insert(db)
        }
        try signIn(outbox, "bob")
        #expect(try outbox.jobs(states: [.pending]).allSatisfy { $0.account == nil })
        #expect(try outbox.claimDueJobs(kinds: [.ankiNote, .kavitaProgress]).count == 2)
    }

    /// On the app's real database (a pool on disk) with a job left unsent: reading the account
    /// inside the outbox's own reads and writes mustn't open a second one (GRDB stops the app).
    @Test func onARealDatabaseWithAJobLeft() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "outbox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try AppDatabase.onDisk(directory: folder)
        let outbox = OutboxStore(database: database)
        try AccountStore(database: database).save(ServerAccount(kind: .kavita, baseURL: URL(string: "https://k.example")!, username: "ann"))
        _ = try outbox.enqueue(Progress(page: 1), kind: .kavitaProgress, coalesceKey: "kavita.chapter.7")
        #expect(try outbox.nextAttemptDate(kinds: [.kavitaProgress]) != nil)
        try outbox.noteHeldJobs(kinds: [.kavitaProgress])
        try database.writer.write { db in _ = try outbox.enqueue(Progress(page: 2), kind: .kavitaProgress, coalesceKey: "kavita.chapter.7", in: db) }
        #expect(try outbox.claimDueJobs(kinds: [.kavitaProgress]).count == 1)
        #expect(try outbox.hasUnsentProgress(chapterId: 7, seriesId: 1))
    }
}
