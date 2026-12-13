import Foundation

// MARK: What's on the watch (docs/KIKU_PLAN.md milestone 2)
// The phone keeps the list of what should be on the watch and sends it whole in its
// application context; the watch downloads what's missing straight from Audiobookshelf and
// removes what's gone from the list. The watch answers with its own context: each item's state
// and its free space.

/// An episode or a book sent to the watch: one audio file on Audiobookshelf.
public struct WatchItem: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var itemId: String
    /// Empty for a book.
    public var episodeId: String
    /// The audio file's inode: `api/items/<itemId>/file/<ino>`.
    public var ino: String
    /// "mp3", "m4a"…: the watch's file name, so AVPlayer knows the format.
    public var fileExtension: String
    public var title: String
    /// The show, or the book's author.
    public var subtitle: String
    public var duration: Double
    /// Bytes, when Audiobookshelf says.
    public var size: Int64?
    public var chapters: [Chapter]
    public var addedAt: Date
    /// Send Now: the phone sends its own download with `transferFile` (for a server the watch
    /// can't reach), so the watch doesn't download it itself.
    public var fromPhone: Bool
    /// Why it's on the watch: nil when you sent it, otherwise the rule that added it (milestone 4).
    public var reason: Reason?
    /// Its transcript's id (`WatchTranscript.id`) when the phone has one and Live Text is on:
    /// the watch fetches it while the phone is near, for Live Text without it (milestone 5).
    public var transcript: String?

    public enum Reason: String, Codable, Sendable {
        /// Sync to Watch Once Started.
        case started
        /// Watch download ahead.
        case ahead
    }

    public struct Chapter: Codable, Equatable, Hashable, Sendable {
        public var title: String
        public var start: Double

        public init(title: String, start: Double) {
            self.title = title
            self.start = start
        }
    }

    public init(itemId: String, episodeId: String, ino: String, fileExtension: String, title: String, subtitle: String,
                duration: Double, size: Int64? = nil, chapters: [Chapter] = [], addedAt: Date, fromPhone: Bool = false, reason: Reason? = nil) {
        self.itemId = itemId
        self.episodeId = episodeId
        self.ino = ino
        self.fileExtension = fileExtension
        self.title = title
        self.subtitle = subtitle
        self.duration = duration
        self.size = size
        self.chapters = chapters
        self.addedAt = addedAt
        self.fromPhone = fromPhone
        self.reason = reason
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        itemId = try container.decode(String.self, forKey: .itemId)
        episodeId = try container.decode(String.self, forKey: .episodeId)
        ino = try container.decode(String.self, forKey: .ino)
        fileExtension = try container.decode(String.self, forKey: .fileExtension)
        title = try container.decode(String.self, forKey: .title)
        subtitle = try container.decode(String.self, forKey: .subtitle)
        duration = try container.decode(Double.self, forKey: .duration)
        size = try container.decodeIfPresent(Int64.self, forKey: .size)
        chapters = try container.decode([Chapter].self, forKey: .chapters)
        addedAt = try container.decode(Date.self, forKey: .addedAt)
        fromPhone = try container.decodeIfPresent(Bool.self, forKey: .fromPhone) ?? false
        reason = try container.decodeIfPresent(Reason.self, forKey: .reason)
        transcript = try container.decodeIfPresent(String.self, forKey: .transcript)
    }

    /// Kiku's progress key, as `WatchNowPlaying.key`.
    public var key: String { episodeId.isEmpty ? itemId : "\(itemId)/\(episodeId)" }
    public var id: String { key }
    /// The file's name on the watch (a key's "/" can't be in one).
    public var fileName: String { "\(key.replacingOccurrences(of: "/", with: "-")).\(fileExtension)" }
    /// The download's path under the server's URL.
    public var downloadPath: String { "api/items/\(itemId)/file/\(ino)" }
}

/// How the watch reaches Audiobookshelf: the server and a bearer token from the phone.
public struct WatchAccess: Codable, Equatable, Sendable {
    public var server: URL
    public var token: String
    /// An API key made for the watch, which doesn't run out. Otherwise the phone's access token
    /// (an hour): the watch asks the phone for a fresh one before downloading.
    public var isAPIKey: Bool
    /// The key's number (API keys): a newer one replaces an older one, never the other way, and
    /// the watch acknowledges each once saved (`WatchCommand.accessSaved`).
    public var version: Int?
    /// When an API key runs out (nil: never, or not said).
    public var keyExpiresAt: Date?

    public init(server: URL, token: String, isAPIKey: Bool, version: Int? = nil, keyExpiresAt: Date? = nil) {
        self.server = server
        self.token = token
        self.isAPIKey = isAPIKey
        self.version = version
        self.keyExpiresAt = keyExpiresAt
    }

    /// Whether the watch takes `new` over what it has: another server or kind of token, or a key
    /// that isn't older (a late copy of an older key is ignored).
    public static func takes(_ new: WatchAccess, over current: WatchAccess?) -> Bool {
        guard let current, current.server == new.server, current.isAPIKey, new.isAPIKey,
              let had = current.version, let now = new.version else { return true }
        return now >= had
    }

    /// What the watch reports having (`WatchInventory.accessVersion`): the key's number, 0 for a
    /// token or a key from before numbers.
    public var reportedVersion: Int { isAPIKey ? (version ?? 0) : 0 }

    /// An API key past its end: the watch can't download with it until the phone renews it.
    public func keyExpired(at date: Date = Date()) -> Bool {
        isAPIKey && (keyExpiresAt.map { $0 <= date } ?? false)
    }

    /// A signed request for an item's audio.
    public func request(for item: WatchItem) -> URLRequest {
        var request = URLRequest(url: server.appending(path: item.downloadPath))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// When a JWT access token runs out (nil for an API key, or one that doesn't say).
    public var expiry: Date? {
        guard !isAPIKey else { return nil }
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = json["exp"] as? Double else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    /// A signed request for an item's cover, small enough for Now Playing.
    public func coverRequest(itemId: String) -> URLRequest {
        var components = URLComponents(url: server.appending(path: "api/items/\(itemId)/cover"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "width", value: "200"), URLQueryItem(name: "format", value: "jpeg")]
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Good for at least `margin` more (a download can start a while after it's queued).
    public func lasts(_ margin: TimeInterval = 10 * 60, at date: Date = .now) -> Bool {
        guard let end = isAPIKey ? keyExpiresAt : expiry else { return true }
        return end > date.addingTimeInterval(margin)
    }

    /// Why the watch's downloads wait, when they can't start: signed out on the phone, a key
    /// that ran out (only the phone can renew it), or a token the phone has to refresh.
    public static func waitingMessage(_ access: WatchAccess?, at date: Date = .now) -> String {
        guard let access else { return "Sign in to Audiobookshelf in Kiku on your iPhone" }
        return access.keyExpired(at: date) ? "Open Kiku on your iPhone to renew" : "Waiting for your iPhone"
    }
}

/// How long the watch's API key lasts, and when the phone replaces it: a key runs out after 90
/// days and is replaced once under 60 are left, so a watch that meets its phone now and then
/// never gets near the end, and a key that leaks still dies by itself. A key without an end (made
/// before keys ran out, or by a server that ignored `expiresIn`) is replaced on the same
/// schedule, counted from when it was made; one without even that, at once.
public enum WatchKeyPolicy {
    public static let lifetime: TimeInterval = 90 * 86_400
    public static let renewWithin: TimeInterval = 60 * 86_400

    public static func needsRenewal(createdAt: Date?, expiresAt: Date?, at date: Date = .now) -> Bool {
        guard let createdAt else { return true }
        let end = expiresAt ?? createdAt.addingTimeInterval(lifetime)
        return end.timeIntervalSince(date) < renewWithin
    }
}

/// A place in an item, and when it was there: the newer of the phone's and the watch's wins.
public struct WatchPlace: Codable, Equatable, Sendable {
    public var position: Double
    public var updatedAt: Date

    public init(position: Double, updatedAt: Date) {
        self.position = position
        self.updatedAt = updatedAt
    }
}

/// The phone's list for the watch, and how to download it. No access: signed out on the phone,
/// so the watch forgets its token (its downloads stay until removed).
public struct WatchLibrary: Codable, Equatable, Sendable {
    public var items: [WatchItem]
    /// Not sent any more (it'd stay on disk in the context): the key goes by message
    /// (`WatchMessages.userInfo(access:)`, `WatchCommand.freshAccess`).
    public var access: WatchAccess?
    /// The key the watch should have: nil when signed out on the phone (the watch forgets its
    /// token), 0 for the phone's own access token, else the key's `version`.
    public var accessVersion: Int?
    /// Where the phone (or Audiobookshelf) last was in each item, by key: the watch starts there
    /// unless it played the item more recently itself.
    public var places: [String: WatchPlace]
    /// The watch's listening the phone has applied: each id with the `endedAt` of the version it
    /// has. The watch drops a stretch once this covers it (the latest few hundred).
    public var acknowledged: [String: Date]

    public init(items: [WatchItem] = [], access: WatchAccess? = nil, accessVersion: Int? = nil, places: [String: WatchPlace] = [:],
                acknowledged: [String: Date] = [:]) {
        self.items = items
        self.access = access
        self.accessVersion = accessVersion
        self.places = places
        self.acknowledged = acknowledged
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        items = try container.decode([WatchItem].self, forKey: .items)
        access = try container.decodeIfPresent(WatchAccess.self, forKey: .access)
        accessVersion = try container.decodeIfPresent(Int.self, forKey: .accessVersion)
        places = try container.decodeIfPresent([String: WatchPlace].self, forKey: .places) ?? [:]
        acknowledged = try container.decodeIfPresent([String: Date].self, forKey: .acknowledged) ?? [:]
    }
}

/// Where one item is on the watch.
public struct WatchItemStatus: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        /// Queued: watchOS starts it when it chooses (most readily on the charger).
        case waiting
        case downloading
        case ready
        case failed
    }

    public var state: State
    public var bytesDone: Int64
    public var bytesTotal: Int64?
    /// Why it failed, or what it's waiting for ("Waiting for your iPhone").
    public var message: String?
    /// What Audiobookshelf answered when the download failed: a 404 has the phone look the
    /// item up again (its file may have changed since).
    public var httpStatus: Int?

    public init(state: State, bytesDone: Int64 = 0, bytesTotal: Int64? = nil, message: String? = nil, httpStatus: Int? = nil) {
        self.state = state
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
        self.message = message
        self.httpStatus = httpStatus
    }

    public var fraction: Double? {
        guard let bytesTotal, bytesTotal > 0 else { return nil }
        return min(Double(bytesDone) / Double(bytesTotal), 1)
    }

    /// "Waiting", "40%", "Ready · 52 MB", "Failed: …".
    public var text: String {
        switch state {
        case .waiting: message ?? "Waiting"
        case .downloading: fraction.map { "\(Int(($0 * 100).rounded(.down)))%" } ?? "Downloading"
        case .ready: bytesDone > 0 ? "Ready · \(Self.size(bytesDone))" : "Ready"
        case .failed: message.map { "Failed: \($0)" } ?? "Failed"
        }
    }

    /// "52 MB", "1.2 GB".
    public static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// The watch's answer to the library: each item's state by key, and its free space.
public struct WatchInventory: Codable, Equatable, Sendable {
    public var items: [String: WatchItemStatus]
    public var freeBytes: Int64?
    public var updatedAt: Date
    /// The access the watch has saved: its key's `version`, 0 for the phone's own token, nil for
    /// none. The phone sends its key again while this is behind.
    public var accessVersion: Int?

    public init(items: [String: WatchItemStatus] = [:], freeBytes: Int64? = nil, updatedAt: Date, accessVersion: Int? = nil) {
        self.items = items
        self.freeBytes = freeBytes
        self.updatedAt = updatedAt
        self.accessVersion = accessVersion
    }

    /// The same states and roughly the same free space: not worth sending again. Progress is
    /// sent in steps of 10%, so the phone's list moves without a message per chunk.
    public func matches(_ other: WatchInventory) -> Bool {
        guard items.keys == other.items.keys, accessVersion == other.accessVersion else { return false }
        for (key, status) in items {
            guard let theirs = other.items[key], theirs.state == status.state, theirs.message == status.message,
                  Self.step(status) == Self.step(theirs) else { return false }
        }
        let free = (freeBytes ?? 0) / 50_000_000, theirFree = (other.freeBytes ?? 0) / 50_000_000
        return free == theirFree
    }

    private static func step(_ status: WatchItemStatus) -> Int {
        Int(((status.fraction ?? 0) * 10).rounded(.down))
    }
}

// MARK: Listening back to the phone (docs/KIKU_PLAN.md milestone 3)

/// One stretch of listening on the watch to one item: like a Stats session, a pause longer than
/// `WatchListening.gap` or another item starts the next. It's kept on the watch, and sent again
/// as it grows, until the phone acknowledges the version it has (`WatchLibrary.acknowledged`).
/// Its id is also the Audiobookshelf session's.
public struct WatchListening: Codable, Equatable, Sendable, Identifiable {
    /// Five minutes, as the phone's Stats count a session.
    public static let gap: TimeInterval = 5 * 60

    public var id: String
    public var itemId: String
    public var episodeId: String
    public var title: String
    public var duration: Double
    public var startPosition: Double
    public var endPosition: Double
    /// Real playback, at any speed (not seeks).
    public var seconds: Double
    public var rate: Double
    public var startedAt: Date
    public var endedAt: Date
    /// It played to the end.
    public var finished: Bool

    public init(id: String = UUID().uuidString.lowercased(), item: WatchItem, position: Double, rate: Double, at date: Date) {
        self.id = id
        itemId = item.itemId
        episodeId = item.episodeId
        title = item.title
        duration = item.duration
        startPosition = position
        endPosition = position
        seconds = 0
        self.rate = rate
        startedAt = date
        endedAt = date
        finished = false
    }

    public var key: String { episodeId.isEmpty ? itemId : "\(itemId)/\(episodeId)" }

    /// Whether more listening to `key` at `date` belongs to this stretch.
    public func continues(_ key: String, at date: Date) -> Bool {
        self.key == key && date.timeIntervalSince(endedAt) <= Self.gap
    }

    /// Whether the phone has this version: `applied` is the `endedAt` it has for this id. The
    /// phone keeps it in its database to the millisecond, so a finer end still matches.
    public func isAcknowledged(by applied: Date) -> Bool {
        applied >= endedAt.addingTimeInterval(-0.001)
    }

    /// `seconds` more of playback, now at `position`.
    public mutating func add(_ seconds: Double, at position: Double, rate: Double, on date: Date, finished: Bool = false) {
        self.seconds += max(seconds, 0)
        endPosition = position
        self.rate = rate
        endedAt = max(endedAt, date)
        if finished { self.finished = true }
    }
}

public extension WatchMessages {
    /// The watch's unacknowledged listening, sent with `transferUserInfo` (and `sendMessage`
    /// when the phone is near, for Sync Now).
    static func userInfo(listening: [WatchListening]) -> [String: Any] { encode(listening, as: "watchListening") }
    static func listening(from userInfo: [String: Any]) -> [WatchListening]? { decode(userInfo, "watchListening") }

    /// The phone's answer to listening sent with `sendMessage`: what it has applied.
    static func message(acknowledged: [String: Date]) -> [String: Any] { encode(acknowledged, as: "acknowledged") }

    /// The watch's key, queued for it when it's out of reach (not the context, which stays on disk).
    static func userInfo(access: WatchAccess) -> [String: Any] { encode(access, as: "watchAccess") }
    static func access(from userInfo: [String: Any]) -> WatchAccess? { decode(userInfo, "watchAccess") }
    /// Whether a queued transfer carries the watch's key (an older one is cancelled for a newer).
    static func carriesAccess(_ userInfo: [String: Any]) -> Bool { userInfo["watchAccess"] != nil }
    static func acknowledged(from message: [String: Any]) -> [String: Date]? { decode(message, "acknowledged") }

    /// Send Now: the metadata of the phone's `transferFile`, naming the item it is.
    static func metadata(fileFor key: String) -> [String: Any] { ["watchFile": key] }
    static func fileKey(from metadata: [String: Any]?) -> String? { metadata?["watchFile"] as? String }
}
