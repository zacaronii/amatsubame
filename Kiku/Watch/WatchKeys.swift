#if os(iOS)
import Foundation
import KikuWatchLink

/// The phone's Audiobookshelf keys for the watch, kept in the Keychain as one JSON: the key the
/// watch has confirmed saving (`current`) and a newer one on its way (`next`). The new one is
/// made once and sent again until the watch confirms it; only then is the one before revoked.
struct WatchKeys: Codable, Equatable {
    struct Key: Codable, Equatable {
        var id: String
        var token: String
        /// The address it was made at.
        var server: URL
        var userId: String
        /// The server's identity (`ReaderMarkStore.accountKey`): a revocation that fails waits
        /// for a sign-in to this same server. Nil for a key from before keys ran out.
        var serverIdentity: String?
        /// Its number: the watch never takes an older one over a newer. Nil before numbers.
        var version: Int?
        var createdAt: Date?
        /// Nil: it doesn't run out (made before keys did, or the server ignored `expiresIn`).
        var expiresAt: Date?

        var access: WatchAccess {
            WatchAccess(server: server, token: token, isAPIKey: true, version: version ?? 0, keyExpiresAt: expiresAt)
        }

        /// Made for this account: its identity when known, else (a key from before) its address and user.
        func belongs(to identity: String, userId: String?, baseURL: URL) -> Bool {
            guard self.userId == userId else { return false }
            if let serverIdentity { return serverIdentity == identity }
            return server == baseURL
        }
    }

    var current: Key?
    var next: Key?

    /// Today's store, or the one before keys ran out (a single key, which the watch has).
    static func decoded(_ json: String) -> WatchKeys {
        let data = Data(json.utf8)
        if let old = try? JSONDecoder().decode(Key.self, from: data) { return WatchKeys(current: old) }
        return (try? JSONDecoder().decode(WatchKeys.self, from: data)) ?? WatchKeys()
    }

    var json: String? {
        guard current != nil || next != nil, let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// What the watch should have: the new key until it's confirmed.
    var toSend: Key? { next ?? current }

    var nextVersion: Int { max(current?.version ?? 0, next?.version ?? 0) + 1 }

    /// Time for a new key: none yet, or the current one is due (`WatchKeyPolicy`). Never while
    /// one is on its way.
    func needsNew(at date: Date) -> Bool {
        guard next == nil else { return false }
        guard let current else { return true }
        return WatchKeyPolicy.needsRenewal(createdAt: current.createdAt, expiresAt: current.expiresAt, at: date)
    }

    /// Keys made for another account or server leave the store (to be revoked); a key from
    /// before that is this account's takes its identity.
    mutating func removeKeys(notFor identity: String, userId: String?, baseURL: URL) -> [Key] {
        var gone: [Key] = []
        for path in [\WatchKeys.current, \WatchKeys.next] {
            guard var key = self[keyPath: path] else { continue }
            if key.belongs(to: identity, userId: userId, baseURL: baseURL) {
                if key.serverIdentity == nil { key.serverIdentity = identity }
                self[keyPath: path] = key
            } else {
                gone.append(key)
                self[keyPath: path] = nil
            }
        }
        return gone
    }

    /// The watch saved key `version`: if it's the new one, it becomes current, and the one
    /// before is returned to revoke. Anything else (an older one, the same one again) changes nothing.
    mutating func confirmed(_ version: Int) -> (confirmed: Bool, replaced: Key?) {
        guard let next, next.version == version else { return (false, nil) }
        let replaced = current
        current = next
        self.next = nil
        return (true, replaced)
    }
}
#endif
