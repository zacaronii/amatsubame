import Foundation
import GRDB

public enum ServerKind: String, Codable, CaseIterable, Sendable, DatabaseValueConvertible {
    case kavita, jellyfin, anki
    /// Kiku: podcasts and audiobooks, and the Kaku transcriber beside it.
    case audiobookshelf, kaku
}

/// Non-secret connection details for one server. Secrets live in `SecretStore`.
public struct ServerAccount: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public var kind: ServerKind
    public var baseURL: URL
    public var username: String?
    public var userId: String?
    public var serverName: String?
    public var serverVersion: String?
    public var lastCheckedAt: Date?
    /// A public demo server shared by everyone trying the apps: nothing is written to it
    /// (reading, watching and listening places, marks, lists stay on this device).
    public var isDemo = false
    /// The account key this account is known by when it isn't its own address's: the same
    /// server signed in to at a new address keeps the old address's key, so what's stored and
    /// waiting under it stays this account's (`ReaderMarkStore.accountKey`).
    public var identityKey: String?

    public init(
        kind: ServerKind,
        baseURL: URL,
        username: String? = nil,
        userId: String? = nil,
        serverName: String? = nil,
        serverVersion: String? = nil,
        lastCheckedAt: Date? = nil,
        isDemo: Bool = false,
        identityKey: String? = nil
    ) {
        self.identityKey = identityKey
        self.kind = kind
        self.baseURL = baseURL
        self.username = username
        self.userId = userId
        self.serverName = serverName
        self.serverVersion = serverVersion
        self.lastCheckedAt = lastCheckedAt
        self.isDemo = isDemo
    }
}

public struct AccountStore: Sendable {
    public let database: AppDatabase
    /// The shared setup's database, when the app shares its setup: the AnkiConnect account
    /// (`SharedSetup.sharedServerKinds`) lives there instead.
    public let shared: AppDatabase?

    public init(database: AppDatabase, shared: AppDatabase? = nil) {
        self.database = database
        self.shared = shared
    }

    private func database(for kind: ServerKind) -> AppDatabase {
        SharedSetup.sharedServerKinds.contains(kind) ? (shared ?? database) : database
    }

    public func account(_ kind: ServerKind) throws -> ServerAccount? {
        try database(for: kind).reader.read { try ServerAccount.fetchOne($0, key: kind.rawValue) }
    }

    public func save(_ account: ServerAccount) throws {
        try save(account, installId: nil, answeredOther: nil)
    }

    /// Saves the account and remembers it as the last of its kind (`KnownAccount`; not a demo
    /// account, so trying the demo doesn't make the own server's next new address unknown).
    /// `answeredOther`: "Another Server" was the answer (nil: as it was).
    public func save(_ account: ServerAccount, installId: String?, answeredOther: Bool? = nil) throws {
        try database(for: account.kind).writer.write { db in
            let before = try KikuHiddenLibraries.before(account, db)
            try account.save(db)
            try KikuHiddenLibraries.follow(account, from: before, db)
            if account.kind != .anki, !account.isDemo {
                try AccountIdentity.note(account, installId: installId, answeredOther: answeredOther, db)
            }
            // Yomu's local data follows the Kavita account in this same transaction.
            if account.kind == .kavita, let saved = try ServerAccount.fetchOne(db, key: account.kind.rawValue) {
                try ReaderNamespace.follow(saved, db)
            }
        }
    }

    /// How `account` relates to the last account of its kind (before saving it).
    public func change(to account: ServerAccount, installId: String?) throws -> AccountChange {
        try database(for: account.kind).reader.read { try AccountIdentity.change(to: account, installId: installId, $0) }
    }

    /// Signs out: the account goes; its address stays known (a new address can still be the
    /// same server), marked so that what was answered for it is asked again there.
    public func delete(_ kind: ServerKind) throws {
        try database(for: kind).writer.write { db in
            if let account = try ServerAccount.fetchOne(db, key: kind.rawValue) { try AccountIdentity.signedOut(account, db) }
            _ = try ServerAccount.deleteOne(db, key: kind.rawValue)
        }
    }

    /// The app's own accounts (without the shared kinds when sharing); see `observeShared`.
    public func observeAll() -> AsyncThrowingStream<[ServerKind: ServerAccount], any Error> {
        let excluded = shared == nil ? [] : SharedSetup.sharedServerKinds.map(\.rawValue)
        return database.values { db in
            Dictionary(uniqueKeysWithValues: try ServerAccount.fetchAll(db).filter { !excluded.contains($0.kind.rawValue) }.map { ($0.kind, $0) })
        }
    }

    /// The shared accounts (AnkiConnect), when sharing; empty otherwise.
    public func observeShared() -> AsyncThrowingStream<[ServerKind: ServerAccount], any Error> {
        guard let shared else { return AsyncThrowingStream { $0.yield([:]); $0.finish() } }
        let kinds = SharedSetup.sharedServerKinds.map(\.rawValue)
        return shared.values { db in
            Dictionary(uniqueKeysWithValues: try ServerAccount.fetchAll(db).filter { kinds.contains($0.kind.rawValue) }.map { ($0.kind, $0) })
        }
    }
}
