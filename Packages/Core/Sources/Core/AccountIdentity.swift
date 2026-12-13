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

/// How a new sign-in relates to the last account on that kind of server. The known account
/// rides along: its key is the one a same-server sign-in keeps (`ServerAccount.identityKey`).
public enum AccountChange: Equatable, Sendable {
    /// Nothing known before (a first sign-in).
    case first
    /// The same account as before (at its address, or its known one again).
    case same(KnownAccount)
    /// The same server at a new address: the install ids say so.
    case newAddress(KnownAccount)
    /// The same username at a new address, nothing to tell them apart: ask.
    case maybeNewAddress(KnownAccount)
    /// Another server or user.
    case other(KnownAccount)
}

public enum AccountIdentity {
    /// How `account` relates to the last account of its kind.
    public static func change(to account: ServerAccount, installId: String?, _ db: Database) throws -> AccountChange {
        guard let known = try KnownAccount.fetchOne(db, key: account.kind.rawValue) else { return .first }
        let sameUser = account.username != nil && account.username == known.username
        if known.accountKey == ReaderMarkStore.addressKey(account) || sameUser && sameAddress(known.baseURL, account.baseURL) {
            return .same(known)
        }
        guard sameUser else { return .other(known) }
        if let before = known.installId, let now = installId {
            return before == now ? .newAddress(known) : .other(known)
        }
        return .maybeNewAddress(known)
    }

    /// The identity a sign-in as the known account takes: its key, unless that's the new
    /// address's own.
    public static func identity(of account: ServerAccount, as known: KnownAccount) -> String? {
        known.accountKey == ReaderMarkStore.addressKey(account) ? nil : known.accountKey
    }

    /// Remembers `account` as the last of its kind (kept when signing out).
    public static func note(_ account: ServerAccount, installId: String?, now: Date = Date(), _ db: Database) throws {
        let key = ReaderMarkStore.accountKey(account)
        let known = try KnownAccount.fetchOne(db, key: account.kind.rawValue)
        // The install id of the same account stays known when this sign-in couldn't read it.
        let keepsId = known?.accountKey == key ? known?.installId : nil
        try KnownAccount(kind: account.kind, accountKey: key, baseURL: account.baseURL,
                         username: account.username, installId: installId ?? keepsId, updatedAt: now).save(db)
    }

    static func sameAddress(_ a: URL, _ b: URL) -> Bool {
        let normal = { (url: URL) in url.absoluteString.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        return normal(a) == normal(b)
    }

    /// Before the first sign-in after updating (signed out then): the account the stored rows
    /// were made under, from the account keys they carry ("<address>#<user>"): the one used most
    /// recently where the rows have a date, else the one used most.
    static func seed(kind: ServerKind, tables: [String], _ db: Database) throws -> KnownAccount? {
        var latest: [String: Date] = [:], counts: [String: Int] = [:]
        for table in tables where try db.tableExists(table) {
            let dated = try db.columns(in: table).contains { $0.name == "updatedAt" }
            let sql = "SELECT account, COUNT(*) AS n\(dated ? ", MAX(updatedAt) AS at" : "") FROM \(table.quotedDatabaseIdentifier) GROUP BY account"
            for row in try Row.fetchAll(db, sql: sql) {
                let key: String = row["account"]
                counts[key, default: 0] += row["n"] as Int
                if dated, let at = Date.fromDatabaseValue(row["at"] as DatabaseValue) { latest[key] = max(latest[key] ?? .distantPast, at) }
            }
        }
        let key = latest.max(by: { $0.value < $1.value })?.key ?? counts.max(by: { $0.value < $1.value })?.key
        guard let key, let hash = key.lastIndex(of: "#"), let url = URL(string: String(key[..<hash])), url.scheme != nil else { return nil }
        let user = String(key[key.index(after: hash)...])
        return KnownAccount(kind: kind, accountKey: key, baseURL: url, username: user.isEmpty ? nil : user, installId: nil, updatedAt: Date())
    }
}
