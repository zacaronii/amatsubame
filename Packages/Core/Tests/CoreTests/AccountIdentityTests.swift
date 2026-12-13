@testable import Core
import Foundation
import GRDB
import Testing

/// A new sign-in compared with the last account of its kind (kept through signing out): the
/// same server at a new address moves what's stored under the old account key along.
@Suite struct AccountIdentityTests {
    func account(_ url: String, _ user: String?) -> ServerAccount {
        ServerAccount(kind: .kavita, baseURL: URL(string: url)!, username: user)
    }

    func wantToRead(_ account: String, _ seriesId: Int, _ db: Database) throws {
        try db.execute(sql: "INSERT INTO wantToRead (account, seriesId, state, updatedAt) VALUES (?, ?, 'synced', ?)",
                       arguments: [account, seriesId, Date()])
    }

    @Test func howASignInRelatesToTheLastOne() throws {
        let database = try AppDatabase.inMemory()
        let accounts = AccountStore(database: database)
        #expect(try accounts.change(to: account("https://lan.example", "ann"), installId: nil) == .first)
        try accounts.save(account("https://lan.example", "ann"), installId: nil, movingFrom: nil)
        let known = try #require(try database.reader.read { try KnownAccount.fetchOne($0, key: "kavita") })
        #expect(try accounts.change(to: account("https://lan.example", "ann"), installId: nil) == .same)
        #expect(try accounts.change(to: account("https://public.example", "ann"), installId: nil) == .maybeNewAddress(from: known))
        #expect(try accounts.change(to: account("https://public.example", "bob"), installId: nil) == .other(from: known))
        // Signing out keeps it.
        try accounts.delete(.kavita)
        #expect(try accounts.change(to: account("https://lan.example", "ann"), installId: nil) == .same)
    }

    @Test func installIdsDecideForAdmins() throws {
        let database = try AppDatabase.inMemory()
        let accounts = AccountStore(database: database)
        try accounts.save(account("https://lan.example", "ann"), installId: "install-1", movingFrom: nil)
        // Signed in again without being able to read it: still known.
        try accounts.save(account("https://lan.example", "ann"), installId: nil, movingFrom: nil)
        let known = try #require(try database.reader.read { try KnownAccount.fetchOne($0, key: "kavita") })
        #expect(known.installId == "install-1")
        #expect(try accounts.change(to: account("https://public.example", "ann"), installId: "install-1") == .newAddress(from: known))
        #expect(try accounts.change(to: account("https://public.example", "ann"), installId: "install-2") == .other(from: known))
    }

    /// Yes to "the same server": waiting changes and per-account rows move to the new address,
    /// so they go from there. No leaves them for the old address, where signing in again finds them.
    @Test func theSameServerAtANewAddressTakesItsWaitingChanges() throws {
        let database = try AppDatabase.inMemory()
        let accounts = AccountStore(database: database)
        let outbox = OutboxStore(database: database)
        let lan = account("https://lan.example", "ann"), web = account("https://public.example", "ann")
        try accounts.save(lan, installId: nil, movingFrom: nil)
        _ = try outbox.enqueue(["page": 4], kind: .kavitaProgress, coalesceKey: "kavita.chapter.7")
        try database.writer.write { try wantToRead(ReaderMarkStore.accountKey(lan), 3, $0) }

        // No: held for the old address.
        try accounts.save(web, installId: nil, movingFrom: nil)
        #expect(try outbox.claimDueJobs(kinds: [.kavitaProgress]).isEmpty)
        // Back on the old address: it goes.
        try accounts.save(lan, installId: nil, movingFrom: nil)
        let claimed = try outbox.claimDueJobs(kinds: [.kavitaProgress])
        #expect(claimed.count == 1)
        try outbox.markRetry(claimed[0].job.id!, error: "offline")
        try database.writer.write { try $0.execute(sql: "UPDATE outboxJob SET nextAttemptAt = 0") }

        // Yes: it moves along and goes from the new address.
        try accounts.save(web, installId: nil, movingFrom: ReaderMarkStore.accountKey(lan))
        #expect(try outbox.claimDueJobs(kinds: [.kavitaProgress]).count == 1)
        #expect(try database.reader.read { try String.fetchAll($0, sql: "SELECT account FROM wantToRead") } == [ReaderMarkStore.accountKey(web)])
    }

    /// Signed out while updating: the last account comes from the account keys stored rows carry.
    @Test func signedOutTheOldAccountComesFromStoredRows() throws {
        let database = try AppDatabase.inMemory()
        let key = ReaderMarkStore.accountKey(account("https://lan.example", "ann"))
        try database.writer.write { db in
            try wantToRead(key, 3, db)
            try wantToRead(key, 4, db)
            let seeded = try #require(try AccountIdentity.seed(kind: .kavita, tables: ["wantToRead", "readerMark"], db))
            #expect(seeded.accountKey == key && seeded.username == "ann" && seeded.baseURL.absoluteString == "https://lan.example")
        }
    }
}
