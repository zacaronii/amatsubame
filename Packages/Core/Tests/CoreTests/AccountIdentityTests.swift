@testable import Core
import Foundation
import GRDB
import Testing

/// Every address signed in at is remembered with the identity (account key) it goes by: a new
/// address of the same server keeps the old one's key, so what's stored and waiting under it
/// stays its own, through visits to other servers.
@Suite struct AccountIdentityTests {
    enum Answer { case same, other }

    func account(_ url: String, _ user: String?, demo: Bool = false) -> ServerAccount {
        ServerAccount(kind: .kavita, baseURL: URL(string: url)!, username: user, isDemo: demo)
    }

    /// Signs in as `ServerSettingsModel.saveAccount` does; `answer` is what's said if asked
    /// (nil: it mustn't be asked). Returns the key the account goes by.
    @discardableResult
    func signIn(_ accounts: AccountStore, _ url: String, _ user: String, installId: String? = nil, demo: Bool = false,
                answer: Answer? = nil, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
        var new = account(url, user, demo: demo)
        var answeredOther: Bool?
        if !demo {
            switch try accounts.change(to: new, installId: installId) {
            case .known(let known), .newAddress(let known):
                #expect(answer == nil, "not asked", sourceLocation: sourceLocation)
                new.identityKey = AccountIdentity.identity(of: new, as: known)
            case .maybeNewAddress(let known):
                #expect(answer != nil, "asked about \(known.baseURL)", sourceLocation: sourceLocation)
                if answer == .same { new.identityKey = AccountIdentity.identity(of: new, as: known) }
                answeredOther = answer == .other
            case .first, .other:
                #expect(answer == nil, "not asked", sourceLocation: sourceLocation)
                answeredOther = false
            }
        }
        try accounts.save(new, installId: installId, answeredOther: answeredOther)
        return ReaderMarkStore.accountKey(new)
    }

    func store() throws -> (AccountStore, AppDatabase) {
        let database = try AppDatabase.inMemory()
        return (AccountStore(database: database), database)
    }

    let a = "https://home.example", b = "https://outside.example", c = "https://friend.example"
    var keyA: String { ReaderMarkStore.addressKey(account(a, "ann")) }

    @Test func howASignInRelatesToTheKnownAddresses() throws {
        let (accounts, _) = try store()
        #expect(try accounts.change(to: account(a, "ann"), installId: nil) == .first)
        try signIn(accounts, a, "ann")
        guard case .known = try accounts.change(to: account(a, "ann"), installId: nil) else { Issue.record("A is known"); return }
        guard case .maybeNewAddress = try accounts.change(to: account(b, "ann"), installId: nil) else { Issue.record("B: ask"); return }
        #expect(try accounts.change(to: account(b, "bob"), installId: nil) == .other)
    }

    @Test func installIdsDecideForAdmins() throws {
        let (accounts, _) = try store()
        try signIn(accounts, a, "ann", installId: "install-1")
        try signIn(accounts, a, "ann")
        #expect(try signIn(accounts, b, "ann", installId: "install-1") == keyA, "the same install: no question")
        let (others, _) = try store()
        try signIn(others, a, "ann", installId: "install-1")
        #expect(try signIn(others, b, "ann", installId: "install-2") != keyA, "another install: no question either")
    }

    /// A, B the same server, another server C with another user, back to B: B is still A's.
    @Test func aVisitElsewhereDoesntForgetAnAddress() throws {
        let (accounts, _) = try store()
        try signIn(accounts, a, "ann")
        #expect(try signIn(accounts, b, "ann", answer: .same) == keyA)
        try signIn(accounts, c, "carl")
        #expect(try signIn(accounts, b, "ann") == keyA, "no question, A's key")
    }

    /// The same, with one username everywhere: C is asked about and is another server; B is
    /// still A's, and C isn't asked about again.
    @Test func oneUsernameEverywhere() throws {
        let (accounts, _) = try store()
        try signIn(accounts, a, "ann")
        try signIn(accounts, b, "ann", answer: .same)
        let keyC = try signIn(accounts, c, "ann", answer: .other)
        #expect(keyC != keyA)
        #expect(try signIn(accounts, b, "ann") == keyA)
        #expect(try signIn(accounts, c, "ann") == keyC, "another server, remembered")
    }

    /// Trying the demo in between changes nothing.
    @Test func aDemoInBetween() throws {
        let (accounts, database) = try store()
        try signIn(accounts, a, "ann")
        try signIn(accounts, b, "ann", answer: .same)
        try signIn(accounts, "https://demo.example", "demo", demo: true)
        #expect(try signIn(accounts, b, "ann") == keyA)
        #expect(try database.reader.read { try KnownAccount.fetchCount($0) } == 2, "the demo isn't remembered")
    }

    /// Same Server with rows under both addresses already: nothing is rewritten, the job made
    /// at A goes from B.
    @Test func theSameServerKeepsItsWaitingChanges() throws {
        let (accounts, database) = try store()
        let outbox = OutboxStore(database: database)
        let keyB = ReaderMarkStore.addressKey(account(b, "ann"))
        try database.writer.write { db in
            for key in [keyA, keyB] {
                try db.execute(sql: "INSERT INTO wantToRead (account, seriesId, state, updatedAt) VALUES (?, 3, 'synced', ?)", arguments: [key, Date()])
            }
        }
        try signIn(accounts, a, "ann")
        let job = WantToReadJob(account: keyA, seriesId: 3)
        _ = try outbox.enqueue(job, kind: .kavitaWantToRead, coalesceKey: job.coalesceKey)
        try signIn(accounts, b, "ann", answer: .same)
        #expect(try outbox.claimDueJobs(kinds: [.kavitaWantToRead]).count == 1)
    }

    /// Another Server at B, then back at A: A's waiting change goes. Signing out at B forgets
    /// its answer, so B is asked about again (the way back from a wrong answer).
    @Test func anotherServerIsUndone() throws {
        let (accounts, database) = try store()
        let outbox = OutboxStore(database: database)
        try signIn(accounts, a, "ann")
        _ = try outbox.enqueue(["page": 4], kind: .kavitaProgress, coalesceKey: "kavita.chapter.7")
        try signIn(accounts, b, "ann", answer: .other)
        #expect(try outbox.claimDueJobs(kinds: [.kavitaProgress]).isEmpty)
        try accounts.delete(.kavita)
        #expect(try signIn(accounts, b, "ann", answer: .same) == keyA, "asked again after signing out at B")
        #expect(try outbox.claimDueJobs(kinds: [.kavitaProgress]).count == 1)
    }

    /// Signing out at A, then in at B: A is still known, so B is asked about, and Same Server
    /// sends what waited under A.
    @Test func signingOutFirstKeepsTheLink() throws {
        let (accounts, database) = try store()
        let outbox = OutboxStore(database: database)
        try signIn(accounts, a, "ann")
        _ = try outbox.enqueue(["page": 4], kind: .kavitaProgress, coalesceKey: "kavita.chapter.7")
        try accounts.delete(.kavita)
        #expect(try signIn(accounts, b, "ann", answer: .same) == keyA)
        #expect(try outbox.claimDueJobs(kinds: [.kavitaProgress]).count == 1)
    }

    /// Signing out and in at the same address that goes by its own key: nothing to ask.
    @Test func signingOutAndInAtTheSameAddress() throws {
        let (accounts, _) = try store()
        try signIn(accounts, a, "ann")
        try accounts.delete(.kavita)
        #expect(try signIn(accounts, a, "ann") == keyA)
    }

    /// B went by A's key: signed out at B and back, it's asked about A again (not about B itself),
    /// and Cancel would leave the old answer.
    @Test func anAnsweredAddressIsAskedAgainAfterSigningOut() throws {
        let (accounts, database) = try store()
        try signIn(accounts, a, "ann")
        try signIn(accounts, b, "ann", answer: .same)
        try accounts.delete(.kavita)
        guard case .maybeNewAddress(let about) = try accounts.change(to: account(b, "ann"), installId: nil) else {
            Issue.record("asked again"); return
        }
        #expect(about.baseURL.absoluteString == a)
        // Cancelled: nothing saved, B still goes by A's key when answered later.
        let row = try database.reader.read { try KnownAccount.fetchOne($0, key: ["kind": "kavita", "addressKey": ReaderMarkStore.addressKey(account(b, "ann"))]) }
        #expect(row?.identityKey == keyA)
        #expect(try signIn(accounts, b, "ann", answer: .same) == keyA)
    }

    /// The row seeded at the update (signed out then) works the same: a new address is asked
    /// about it, and after signing in and out there too.
    @Test func aSeededRowKeepsTheLink() throws {
        let (accounts, database) = try store()
        try database.writer.write { db in
            try db.execute(sql: "INSERT INTO wantToRead (account, seriesId, state, updatedAt) VALUES (?, 3, 'synced', ?)", arguments: [keyA, Date()])
            try AccountIdentity.seed(kind: .kavita, tables: ["wantToRead"], db)?.insert(db)
        }
        #expect(try signIn(accounts, b, "ann", answer: .same) == keyA)
        let (fresh, freshDatabase) = try store()
        try freshDatabase.writer.write { db in
            try db.execute(sql: "INSERT INTO wantToRead (account, seriesId, state, updatedAt) VALUES (?, 3, 'synced', ?)", arguments: [keyA, Date()])
            try AccountIdentity.seed(kind: .kavita, tables: ["wantToRead"], db)?.insert(db)
        }
        try signIn(fresh, a, "ann")
        try fresh.delete(.kavita)
        #expect(try signIn(fresh, b, "ann", answer: .same) == keyA)
    }

    /// Signed out while updating: the last account comes from the account keys stored rows carry,
    /// the most recently used one when the rows have a date.
    @Test func signedOutTheOldAccountComesFromStoredRows() throws {
        let (_, database) = try store()
        let web = ReaderMarkStore.addressKey(account(b, "ann"))
        try database.writer.write { db in
            for (key, series, at) in [(keyA, 3, 1_000.0), (keyA, 4, 2_000), (web, 5, 3_000)] {
                try db.execute(sql: "INSERT INTO wantToRead (account, seriesId, state, updatedAt) VALUES (?, ?, 'synced', ?)",
                               arguments: [key, series, Date(timeIntervalSince1970: at)])
            }
            let seeded = try #require(try AccountIdentity.seed(kind: .kavita, tables: ["wantToRead", "readerMark"], db))
            #expect(seeded.identityKey == web && seeded.username == "ann", "the most recent, not the most used")
        }
    }
}
