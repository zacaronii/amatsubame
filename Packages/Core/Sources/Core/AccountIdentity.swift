import Foundation
import GRDB

/// An address this device has signed in at, with the account key it goes by there (its own,
/// or another address's when it's the same server), kept through signing out at other
/// addresses: what a new sign-in is compared with.
public struct KnownAccount: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "knownAccount"
    public var kind: ServerKind
    /// `ReaderMarkStore.addressKey`: the address and user.
    public var addressKey: String
    /// `ReaderMarkStore.accountKey` there: what queued changes and per-account rows are stored under.
    public var identityKey: String
    public var baseURL: URL
    public var username: String?
    /// Kavita's install id, when the account could read it (admins only).
    public var installId: String?
    public var updatedAt: Date
    /// "Another Server" was the answer for this address.
    public var answeredOther = false
    /// Signed out here since: what was answered for it is asked again here.
    public var signedOutAt: Date?

    /// Whether signing in here again asks again: signed out, after an answer (it went by
    /// another address's key, or was another server). Its own key is nothing to ask about.
    var asksAgain: Bool { signedOutAt != nil && (answeredOther || identityKey != addressKey) }
}

/// How a new sign-in relates to the addresses known for its kind of server.
public enum AccountChange: Equatable, Sendable {
    /// Nothing known before (a first sign-in).
    case first
    /// An address signed in at before: it goes by the identity it had.
    case known(KnownAccount)
    /// A new address of a known server: the install ids say so.
    case newAddress(KnownAccount)
    /// A new address with the username of a known one, nothing to tell them apart: ask about it.
    case maybeNewAddress(KnownAccount)
    /// Another server or user.
    case other
}

public enum AccountIdentity {
    /// How `account` relates to the known addresses of its kind.
    public static func change(to account: ServerAccount, installId: String?, _ db: Database) throws -> AccountChange {
        let known = try KnownAccount.filter(Column("kind") == account.kind.rawValue).order(Column("updatedAt").desc).fetchAll(db)
        guard !known.isEmpty else { return .first }
        let address = ReaderMarkStore.addressKey(account)
        let here = known.first { $0.addressKey == address }
        if let here, !here.asksAgain { return .known(here) }
        guard let username = account.username else { return here.map { .known($0) } ?? .other }
        // The same username elsewhere (not this address itself), unless the install ids say it's
        // another server.
        let candidates = known.filter {
            $0.addressKey != address && $0.username == username && !($0.installId != nil && installId != nil && $0.installId != installId)
        }
        if let installId, let match = candidates.first(where: { $0.installId == installId }) { return .newAddress(match) }
        if let latest = candidates.first { return .maybeNewAddress(latest) }
        return here.map { .known($0) } ?? .other
    }

    /// The identity a sign-in takes as `known`: its key, unless that's the address's own.
    public static func identity(of account: ServerAccount, as known: KnownAccount) -> String? {
        known.identityKey == ReaderMarkStore.addressKey(account) ? nil : known.identityKey
    }

    /// Remembers the account's address with the identity it goes by there (kept when signing
    /// out elsewhere; "another server" is remembered too, so it isn't asked about again).
    /// `answeredOther`: "Another Server" was the answer (nil: as it was).
    public static func note(_ account: ServerAccount, installId: String?, answeredOther: Bool? = nil, now: Date = Date(), _ db: Database) throws {
        let address = ReaderMarkStore.addressKey(account)
        let known = try KnownAccount.fetchOne(db, key: ["kind": account.kind.rawValue, "addressKey": address])
        let identity = ReaderMarkStore.accountKey(account)
        try KnownAccount(kind: account.kind, addressKey: address, identityKey: identity, baseURL: account.baseURL,
                         username: account.username, installId: installId ?? known?.installId, updatedAt: now,
                         answeredOther: answeredOther ?? (identity == address && known?.answeredOther == true),
                         signedOutAt: nil).save(db)
    }

    /// Signing out at the account's address: kept, marked so its answer is asked again there.
    static func signedOut(_ account: ServerAccount, now: Date = Date(), _ db: Database) throws {
        try db.execute(sql: "UPDATE knownAccount SET signedOutAt = ? WHERE kind = ? AND addressKey = ?",
                       arguments: [now, account.kind.rawValue, ReaderMarkStore.addressKey(account)])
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
        return KnownAccount(kind: kind, addressKey: key, identityKey: key, baseURL: url, username: user.isEmpty ? nil : user,
                            installId: nil, updatedAt: Date())
    }
}
