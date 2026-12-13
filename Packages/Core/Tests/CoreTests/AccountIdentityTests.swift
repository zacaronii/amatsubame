@testable import Core
import Foundation
import GRDB
import Testing

/// A new sign-in compared with the last account of its kind (kept through signing out): the
/// same server at a new address keeps the old address's account key, so what's stored and
/// waiting under it stays its own.
@Suite struct AccountIdentityTests {
    func account(_ url: String, _ user: String?, identity: String? = nil, demo: Bool = false) -> ServerAccount {
        ServerAccount(kind: .kavita, baseURL: URL(string: url)!, username: user, isDemo: demo, identityKey: identity)
    }

    func wantToRead(_ account: String, _ seriesId: Int, at date: Date = Date(), _ db: Database) throws {
        try db.execute(sql: "INSERT INTO wantToRead (account, seriesId, state, updatedAt) VALUES (?, ?, 'synced', ?)",
                       arguments: [account, seriesId, date])
    }

    func known(_ database: AppDatabase) throws -> KnownAccount {
        try #require(try database.reader.read { try KnownAccount.fetchOne($0, key: "kavita") })
    }

    @Test func howASignInRelatesToTheLastOne() throws {
        let database = try AppDatabase.inMemory()
        let accounts = AccountStore(database: database)
        #expect(try accounts.change(to: account("https://lan.example", "ann"), installId: nil) == .first)
        try accounts.save(account("https://lan.example", "ann"), installId: nil)
        let lan = try known(database)
        #expect(try accounts.change(to: account("https://lan.example", "ann"), installId: nil) == .same(lan))
        #expect(try accounts.change(to: account("https://public.example", "ann"), installId: nil) == .maybeNewAddress(lan))
        #expect(try accounts.change(to: account("https://public.example", "bob"), installId: nil) == .other(lan))
        // Signing out keeps it.
        try accounts.delete(.kavita)
        #expect(try accounts.change(to: account("https://lan.example", "ann"), installId: nil) == .same(lan))
    }

    @Test func installIdsDecideForAdmins() throws {
        let database = try AppDatabase.inMemory()
        let accounts = AccountStore(database: database)
        try accounts.save(account("https://lan.example", "ann"), installId: "install-1")
        try accounts.save(account("https://lan.example", "ann"), installId: nil)
        let lan = try known(database)
        #expect(lan.installId == "install-1", "kept when a sign-in couldn't read it")
        #expect(try accounts.change(to: account("https://public.example", "ann"), installId: "install-1") == .newAddress(lan))
        #expect(try accounts.change(to: account("https://public.example", "ann"), installId: "install-2") == .other(lan))
    }

    /// Same server: the new address takes the old key, so the waiting change (payload, coalesce
    /// key and all) and the rows are its own as they are. Both addresses having rows already
    /// changes nothing: nothing is rewritten.
    @Test func theSameServerAtANewAddressKeepsItsKey() throws {
        let database = try AppDatabase.inMemory()
        let accounts = AccountStore(database: database)
        let outbox = OutboxStore(database: database)
        let lanKey = ReaderMarkStore.addressKey(account("https://lan.example", "ann"))
        let webKey = ReaderMarkStore.addressKey(account("https://public.example", "ann"))
        try database.writer.write { db in
            try wantToRead(lanKey, 3, db)
            try wantToRead(webKey, 3, db)
        }
        try accounts.save(account("https://lan.example", "ann"), installId: nil)
        _ = try outbox.enqueue(WantToReadJob(account: lanKey, seriesId: 3), kind: .kavitaWantToRead,
                               coalesceKey: WantToReadJob(account: lanKey, seriesId: 3).coalesceKey)
        let lan = try known(database)
        let web = account("https://public.example", "ann", identity: AccountIdentity.identity(of: account("https://public.example", "ann"), as: lan))
        #expect(web.identityKey == lanKey)
        try accounts.save(web, installId: nil)
        #expect(try outbox.claimDueJobs(kinds: [.kavitaWantToRead]).count == 1, "its job goes from the new address")
        #expect(try known(database).accountKey == lanKey && known(database).baseURL.absoluteString == "https://public.example")
        // The old address again is the same account, nothing to ask.
        #expect(try accounts.change(to: account("https://lan.example", "ann"), installId: nil) == .same(try known(database)))
    }

    /// Another server (No): a fresh key; signing in at the old address again finds the old rows.
    @Test func noIsUndoneBySigningInAtTheOldAddress() throws {
        let database = try AppDatabase.inMemory()
        let accounts = AccountStore(database: database)
        let outbox = OutboxStore(database: database)
        try accounts.save(account("https://lan.example", "ann"), installId: nil)
        _ = try outbox.enqueue(["page": 4], kind: .kavitaProgress, coalesceKey: "kavita.chapter.7")
        try accounts.save(account("https://public.example", "ann"), installId: nil)
        #expect(try outbox.claimDueJobs(kinds: [.kavitaProgress]).isEmpty)
        try accounts.save(account("https://lan.example", "ann"), installId: nil)
        #expect(try outbox.claimDueJobs(kinds: [.kavitaProgress]).count == 1)
    }

    /// Trying the demo doesn't replace the remembered own server.
    @Test func theDemoIsntRemembered() throws {
        let database = try AppDatabase.inMemory()
        let accounts = AccountStore(database: database)
        try accounts.save(account("https://lan.example", "ann"), installId: nil)
        try accounts.save(account("https://demo.example", "demo", demo: true), installId: nil)
        #expect(try known(database).baseURL.absoluteString == "https://lan.example")
    }

    /// Signed out while updating: the last account comes from the account keys stored rows carry,
    /// the most recently used one when the rows have a date.
    @Test func signedOutTheOldAccountComesFromStoredRows() throws {
        let database = try AppDatabase.inMemory()
        let lan = ReaderMarkStore.addressKey(account("https://lan.example", "ann"))
        let web = ReaderMarkStore.addressKey(account("https://public.example", "ann"))
        try database.writer.write { db in
            try wantToRead(lan, 3, at: Date(timeIntervalSince1970: 1_000), db)
            try wantToRead(lan, 4, at: Date(timeIntervalSince1970: 2_000), db)
            try wantToRead(web, 5, at: Date(timeIntervalSince1970: 3_000), db)
            let seeded = try #require(try AccountIdentity.seed(kind: .kavita, tables: ["wantToRead", "readerMark"], db))
            #expect(seeded.accountKey == web && seeded.username == "ann", "the most recent, not the most used")
        }
    }
}
