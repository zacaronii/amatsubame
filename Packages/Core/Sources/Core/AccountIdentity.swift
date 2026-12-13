import Foundation
import GRDB

/// The last account this device signed in with on each kind of server, kept through signing
/// out: what a new sign-in is compared with (the same account again, the same server at a new
/// address, or another one).
public struct KnownAccount: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "knownAccount"
    public var kind: ServerKind
    /// `ReaderMarkStore.accountKey`: what queued changes and per-account rows are stored under.
    public var accountKey: String
    public var baseURL: URL
    public var username: String?
    /// Kavita's install id, when the account could read it (admins only).
    public var installId: String?
    public var updatedAt: Date
}

/// How a new sign-in relates to the last account on that kind of server.
public enum AccountChange: Equatable, Sendable {
    /// Nothing known before (a first sign-in).
    case first
    /// The same account as before.
    case same
    /// The same server at a new address: the install ids say so.
    case newAddress(from: KnownAccount)
    /// The same username at a new address, nothing to tell them apart: ask.
    case maybeNewAddress(from: KnownAccount)
    /// Another server or user.
    case other(from: KnownAccount)
}

public enum AccountIdentity {
    /// How `account` relates to the last account of its kind.
    public static func change(to account: ServerAccount, installId: String?, _ db: Database) throws -> AccountChange {
        guard let known = try KnownAccount.fetchOne(db, key: account.kind.rawValue) else { return .first }
        if known.accountKey == ReaderMarkStore.accountKey(account) { return .same }
        guard let username = account.username, username == known.username, !sameAddress(known.baseURL, account.baseURL) else {
            return .other(from: known)
        }
        if let before = known.installId, let now = installId {
            return before == now ? .newAddress(from: known) : .other(from: known)
        }
        return .maybeNewAddress(from: known)
    }

    /// The same server at a new address: everything stored under the old account key (queued
    /// changes, reader marks, lists, Want to Read, collections, the watch list) moves to the new.
    public static func rekey(from old: String, to new: String, _ db: Database) throws {
        guard old != new else { return }
        for table in try tablesWithAccount(db) {
            try db.execute(sql: "UPDATE \(table.quotedDatabaseIdentifier) SET account = ? WHERE account = ?", arguments: [new, old])
        }
    }

    /// Remembers `account` as the last of its kind (kept when signing out).
    public static func note(_ account: ServerAccount, installId: String?, now: Date = Date(), _ db: Database) throws {
        let known = try KnownAccount.fetchOne(db, key: account.kind.rawValue)
        // The install id of the same account stays known when this sign-in couldn't read it.
        let keepsId = known?.accountKey == ReaderMarkStore.accountKey(account) ? known?.installId : nil
        try KnownAccount(kind: account.kind, accountKey: ReaderMarkStore.accountKey(account), baseURL: account.baseURL,
                         username: account.username, installId: installId ?? keepsId, updatedAt: now).save(db)
    }

    /// The tables with an `account` column (per-account rows and the outbox).
    static func tablesWithAccount(_ db: Database) throws -> [String] {
        let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'grdb_%'")
        return try tables.filter { try db.columns(in: $0).contains { $0.name == "account" } }
    }

    static func sameAddress(_ a: URL, _ b: URL) -> Bool {
        let normal = { (url: URL) in url.absoluteString.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        return normal(a) == normal(b)
    }

    /// Before the first sign-in after updating (signed out then): the account the stored rows
    /// were made under, from the account keys they carry ("<address>#<user>"), the most used.
    static func seed(kind: ServerKind, tables: [String], _ db: Database) throws -> KnownAccount? {
        var counts: [String: Int] = [:]
        for table in tables where try db.tableExists(table) {
            for row in try Row.fetchAll(db, sql: "SELECT account, COUNT(*) AS n FROM \(table.quotedDatabaseIdentifier) GROUP BY account") {
                counts[row["account"], default: 0] += row["n"] as Int
            }
        }
        guard let key = counts.max(by: { $0.value < $1.value })?.key, let hash = key.lastIndex(of: "#"),
              let url = URL(string: String(key[..<hash])), url.scheme != nil else { return nil }
        let user = String(key[key.index(after: hash)...])
        return KnownAccount(kind: kind, accountKey: key, baseURL: url, username: user.isEmpty ? nil : user, installId: nil, updatedAt: Date())
    }
}
