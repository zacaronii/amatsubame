import Core
import Foundation

// Verified against Audiobookshelf 2.36.1 (2026-11-05):
// - `GET /status` is anonymous: app, serverVersion.
// - `POST /login` {username, password} with `x-return-tokens: true` returns user.accessToken
//   (an hour) and user.refreshToken (30 days); bad credentials are 401.
// - `POST /auth/refresh` with `x-refresh-token` returns new ones the same way.
// - An API key (Settings ▸ API Keys) works as a bearer token too, without refresh.
// - Audio files answer byte ranges (206), so they stream.

/// The bearer token in use and, after a sign-in, how to renew it. Shared by every client
/// made from the same account so a refresh happens once.
public actor AudiobookshelfTokens {
    private let secrets: any SecretStore
    private var refreshing: Task<String, any Error>?

    public init(secrets: any SecretStore) {
        self.secrets = secrets
    }

    func current() throws -> String? {
        try secrets.secret(for: .audiobookshelfToken)
    }

    /// The token, renewed first when it runs out within five minutes: an audio stream keeps the
    /// token it started with, so it must last. Kept as it is when renewing fails, unless the
    /// server refused the sign-in itself (`.sessionExpired`).
    func fresh(baseURL: URL, http: HTTPClient) async throws -> String? {
        guard let token = try current() else { return nil }
        guard let expiry = Self.expiry(token), expiry < .now.addingTimeInterval(5 * 60) else { return token }
        do {
            return try await refresh(baseURL: baseURL, http: http) ?? token
        } catch ConnectionError.sessionExpired {
            throw ConnectionError.sessionExpired
        } catch {
            return token
        }
    }

    /// Renews the sign-in while the app is open when the refresh token has under a week left
    /// (Audiobookshelf's last 30 days from the latest refresh), so a session left unused for
    /// weeks doesn't run out. Failures wait for the next time.
    public func renewIfAging(baseURL: URL, http: HTTPClient, now: Date = .now) async {
        guard let refreshToken = try? secrets.secret(for: .audiobookshelfRefreshToken),
              let expiry = Self.expiry(refreshToken), expiry < now.addingTimeInterval(Self.renewWithin) else { return }
        _ = try? await refresh(baseURL: baseURL, http: http)
    }

    static let renewWithin: TimeInterval = 7 * 24 * 3600

    /// When a JWT access token runs out (its `exp`); nil for one that doesn't say (an API key).
    static func expiry(_ token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = claims["exp"] as? Double else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    /// Swaps the refresh token for a new pair; nil when there's none (an API key).
    ///
    /// Each refresh replaces the refresh token on the server (the old one works for ten more
    /// minutes), so the new one must be saved even if the app is sent to the background
    /// meanwhile: the request runs as an expiring activity. When the server refuses the token,
    /// one saved since (by a refresh that finished meanwhile) is tried before giving up; then
    /// the tokens are removed, the account stays, and `.sessionExpired` says to sign in again.
    func refresh(baseURL: URL, http: HTTPClient) async throws -> String? {
        if let refreshing { return try await refreshing.value }
        guard let refreshToken = try secrets.secret(for: .audiobookshelfRefreshToken) else { return nil }
        let task = Task { [secrets] () async throws -> String in
            try await BackgroundActivity.run("Renewing the Audiobookshelf sign-in") {
                var sent = refreshToken
                for attempt in 0..<2 {
                    do {
                        return try await Self.renew(sent, baseURL: baseURL, http: http, secrets: secrets)
                    } catch ConnectionError.unauthorized {
                        let stored = try secrets.secret(for: .audiobookshelfRefreshToken)
                        if attempt == 0, let stored, stored != sent {
                            sent = stored
                            continue
                        }
                        // Only the tokens this refresh was about: a sign-in meanwhile stays.
                        if stored == sent {
                            try secrets.setSecret(nil, for: .audiobookshelfToken)
                            try secrets.setSecret(nil, for: .audiobookshelfRefreshToken)
                        }
                        throw ConnectionError.sessionExpired
                    }
                }
                throw ConnectionError.sessionExpired
            }
        }
        refreshing = task
        defer { refreshing = nil }
        return try await task.value
    }

    /// The refresh answer's tokens, and nothing else of the user: a field of it Kiku doesn't
    /// read (a null in its listening progress) mustn't lose the new pair the server has already
    /// switched to.
    struct RefreshAnswer: Decodable {
        struct User: Decodable {
            var accessToken: String?
            var refreshToken: String?
        }
        var user: User
    }

    /// One `POST /auth/refresh`, keeping the new pair. Only a 401 is the token refused; a 403 or
    /// another answer (a proxy in front) is a server problem that leaves the sign-in alone.
    private static func renew(_ refreshToken: String, baseURL: URL, http: HTTPClient,
                              secrets: any SecretStore) async throws(ConnectionError) -> String {
        var request = URLRequest(url: baseURL.appending(path: "auth/refresh"))
        request.httpMethod = "POST"
        request.setValue(refreshToken, forHTTPHeaderField: "x-refresh-token")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let result = try await http.sendRaw(request)
        switch result.response.statusCode {
        case 200..<300: break
        case 401: throw .unauthorized
        case let status: throw .server(status: status)
        }
        let user: RefreshAnswer.User
        do {
            user = try JSONDecoder().decode(RefreshAnswer.self, from: result.data).user
        } catch {
            throw .unexpectedResponse(String(describing: error))
        }
        guard let access = user.accessToken else { throw .unexpectedResponse("No access token in the refresh answer.") }
        do {
            // Signed out, or signed in again, while this refresh was out: that stands.
            guard try secrets.secret(for: .audiobookshelfRefreshToken) == refreshToken else {
                guard let current = try secrets.secret(for: .audiobookshelfToken) else { throw ConnectionError.sessionExpired }
                return current
            }
            // The refresh token first: the server has switched to it, and the old one dies in ten
            // minutes. If the access token's save then fails, the old one is renewed next time.
            if let next = user.refreshToken { try secrets.setSecret(next, for: .audiobookshelfRefreshToken) }
            try secrets.setSecret(access, for: .audiobookshelfToken)
        } catch let error as ConnectionError {
            throw error
        } catch {
            throw .message(error.localizedDescription)
        }
        return access
    }
}

public struct AudiobookshelfClient: Sendable {
    public let baseURL: URL
    public let http: HTTPClient
    /// Nil for sign-in only.
    let tokens: AudiobookshelfTokens?

    public init(baseURL: URL, tokens: AudiobookshelfTokens? = nil, http: HTTPClient = HTTPClient()) {
        self.baseURL = baseURL
        self.tokens = tokens
        self.http = http
    }

    // MARK: Signing in

    public func status() async throws(ConnectionError) -> AudiobookshelfStatus {
        let status: AudiobookshelfStatus
        do {
            status = try await http.decode(AudiobookshelfStatus.self, from: .get(baseURL.appending(path: "status")))
        } catch .unexpectedResponse, .server(status: 404) {
            throw .notThisService("Expected an Audiobookshelf server.")
        }
        guard status.app == nil || status.app == "audiobookshelf" else { throw .notThisService("Expected an Audiobookshelf server.") }
        return status
    }

    /// Signs in; the answer carries the access and refresh tokens to keep.
    public func login(username: String, password: String) async throws(ConnectionError) -> AudiobookshelfUser {
        struct Body: Encodable {
            var username: String
            var password: String
        }
        var request: URLRequest
        do {
            request = try .json("POST", baseURL.appending(path: "login"), body: Body(username: username, password: password))
        } catch {
            throw .message(error.localizedDescription)
        }
        request.setValue("true", forHTTPHeaderField: "x-return-tokens")
        return try await http.decode(AudiobookshelfLogin.self, from: request).user
    }

    /// Ends this sign-in's session on the server (`POST /logout` with the refresh token in
    /// `x-refresh-token`; from Audiobookshelf's Auth.js). Only that session: never `allDevices`,
    /// which would sign the user's other devices out. Best effort, with a short wait: the
    /// answer doesn't matter, and a server without the header ignores it.
    public func logout(refreshToken: String) async {
        var request = URLRequest(url: baseURL.appending(path: "logout"), timeoutInterval: Self.logoutTimeout)
        request.httpMethod = "POST"
        request.setValue(refreshToken, forHTTPHeaderField: "x-refresh-token")
        _ = try? await http.sendRaw(request)
    }

    static let logoutTimeout: TimeInterval = 4

    // MARK: Browsing

    public func me() async throws(ConnectionError) -> AudiobookshelfUser {
        try await get(AudiobookshelfUser.self, "api/me")
    }

    public func libraries() async throws(ConnectionError) -> [AudiobookshelfLibrary] {
        try await get(AudiobookshelfLibraries.self, "api/libraries").libraries
    }

    /// Every show in a library, a page at a time.
    public func items(libraryId: String, pageSize: Int = 200) async throws(ConnectionError) -> [AudiobookshelfItem] {
        var items: [AudiobookshelfItem] = []
        var page = 0
        while true {
            let answer = try await get(AudiobookshelfItemPage.self, "api/libraries/\(libraryId)/items",
                                       query: [URLQueryItem(name: "limit", value: "\(pageSize)"), URLQueryItem(name: "page", value: "\(page)")])
            items += answer.results
            page += 1
            if answer.results.isEmpty || items.count >= answer.total { return items }
        }
    }

    /// One show with all its episodes.
    public func item(id: String) async throws(ConnectionError) -> AudiobookshelfItem {
        try await get(AudiobookshelfItem.self, "api/items/\(id)", query: [URLQueryItem(name: "expanded", value: "1")])
    }

    /// The newest episodes in a podcast library, with their show.
    public func recentEpisodes(libraryId: String, limit: Int = 25) async throws(ConnectionError) -> [AudiobookshelfEpisode] {
        try await get(AudiobookshelfEpisodes.self, "api/libraries/\(libraryId)/recent-episodes",
                      query: [URLQueryItem(name: "limit", value: "\(limit)")]).episodes
    }

    /// Shows with an episode in progress, the most recent first.
    public func itemsInProgress(limit: Int = 25) async throws(ConnectionError) -> [AudiobookshelfItem] {
        try await get(AudiobookshelfItemsInProgress.self, "api/me/items-in-progress",
                      query: [URLQueryItem(name: "limit", value: "\(limit)")]).libraryItems
    }

    /// The listener's place in one episode (or a book, with an empty episode id); nil when it was never started.
    public func progress(itemId: String, episodeId: String) async throws(ConnectionError) -> AudiobookshelfProgress? {
        do {
            return try await get(AudiobookshelfProgress.self, "api/me/progress/\(AudiobookshelfProgress.path(itemId: itemId, episodeId: episodeId))")
        } catch .server(status: 404) {
            return nil
        }
    }

    // MARK: Media

    /// The cover, signed (for `AsyncImage`-style loaders that take a request).
    public func coverRequest(itemId: String, width: Int = 400) async throws(ConnectionError) -> URLRequest {
        try await authorized(URLRequest(url: url("api/items/\(itemId)/cover", query: [URLQueryItem(name: "width", value: "\(width)")])))
    }

    /// An episode's audio file, signed: streams with AVPlayer (byte ranges) or downloads.
    public func audioRequest(itemId: String, ino: String) async throws(ConnectionError) -> URLRequest {
        try await authorized(URLRequest(url: url("api/items/\(itemId)/file/\(ino)")))
    }

    // MARK: Progress

    public struct ProgressUpdate: Codable, Equatable, Sendable {
        public var currentTime: Double
        public var duration: Double
        public var progress: Double
        public var isFinished: Bool

        public init(currentTime: Double, duration: Double, isFinished: Bool) {
            self.currentTime = currentTime
            self.duration = duration
            progress = duration > 0 ? min(max(currentTime / duration, 0), 1) : 0
            self.isFinished = isFinished
        }
    }

    public func updateProgress(itemId: String, episodeId: String, _ update: ProgressUpdate) async throws(ConnectionError) {
        let request: URLRequest
        do {
            request = try .json("PATCH", url("api/me/progress/\(AudiobookshelfProgress.path(itemId: itemId, episodeId: episodeId))"), body: update)
        } catch {
            throw .message(error.localizedDescription)
        }
        _ = try await send(request)
    }

    // MARK: Playlists (Kiku's Up Next)

    /// The user's playlists in a library (`{results, total, …}`).
    public func playlists(libraryId: String) async throws(ConnectionError) -> [AudiobookshelfPlaylist] {
        struct Page: Decodable { var results: [AudiobookshelfPlaylist] }
        return try await get(Page.self, "api/libraries/\(libraryId)/playlists").results
    }

    /// A playlist, or nil when it's gone (deleted elsewhere, or emptied: Audiobookshelf deletes
    /// a playlist when its last item is removed).
    public func playlist(id: String) async throws(ConnectionError) -> AudiobookshelfPlaylist? {
        do {
            return try await get(AudiobookshelfPlaylist.self, "api/playlists/\(id)")
        } catch .server(404) {
            return nil
        }
    }

    public func createPlaylist(libraryId: String, name: String, items: [AudiobookshelfPlaylist.Item]) async throws(ConnectionError) -> AudiobookshelfPlaylist {
        struct Body: Encodable { var libraryId: String; var name: String; var items: [AudiobookshelfPlaylist.Item] }
        return try await sendDecoding(AudiobookshelfPlaylist.self, try json("POST", "api/playlists", Body(libraryId: libraryId, name: name, items: items)))
    }

    public func addToPlaylist(id: String, items: [AudiobookshelfPlaylist.Item]) async throws(ConnectionError) {
        struct Body: Encodable { var items: [AudiobookshelfPlaylist.Item] }
        _ = try await send(try json("POST", "api/playlists/\(id)/batch/add", Body(items: items)))
    }

    /// Removing every item deletes the playlist on the server.
    public func removeFromPlaylist(id: String, items: [AudiobookshelfPlaylist.Item]) async throws(ConnectionError) {
        struct Body: Encodable { var items: [AudiobookshelfPlaylist.Item] }
        _ = try await send(try json("POST", "api/playlists/\(id)/batch/remove", Body(items: items)))
    }

    /// Puts the playlist's items in this order (the same items: another set is refused).
    public func reorderPlaylist(id: String, items: [AudiobookshelfPlaylist.Item]) async throws(ConnectionError) {
        struct Body: Encodable { var items: [AudiobookshelfPlaylist.Item] }
        _ = try await send(try json("PATCH", "api/playlists/\(id)", Body(items: items)))
    }

    private func json(_ method: String, _ path: String, _ body: some Encodable) throws(ConnectionError) -> URLRequest {
        do {
            return try .json(method, url(path), body: body)
        } catch {
            throw .message(error.localizedDescription)
        }
    }

    // MARK: Access for Kiku on Apple Watch

    /// A token that lasts at least the next five minutes (renewed first if it doesn't): an
    /// access token runs out after an hour, an API key never.
    public func bearerToken() async throws(ConnectionError) -> String {
        guard let token = try await authorized(URLRequest(url: baseURL)).value(forHTTPHeaderField: "Authorization")?
            .replacingOccurrences(of: "Bearer ", with: "") else { throw .unauthorized }
        return token
    }

    /// An API key of the signed-in user's own, running out after `expiresIn` seconds (nil: never).
    /// Admins only: anyone else gets `.server(status: 403)` (not `.unauthorized`, which would
    /// read as a lost sign-in). `POST /api/api-keys` answers `{apiKey: {id, name, apiKey,
    /// expiresAt, createdAt, …}}`, `expiresAt` null when it never runs out (also on a server
    /// that ignores `expiresIn`).
    public func createAPIKey(name: String, userId: String, expiresIn: Int? = nil) async throws(ConnectionError) -> AudiobookshelfAPIKey {
        struct Body: Encodable { var name: String; var userId: String; var isActive = true; var expiresIn: Int? }
        struct Answer: Decodable { var apiKey: AudiobookshelfAPIKey }
        let request: URLRequest
        do {
            request = try .json("POST", url("api/api-keys"), body: Body(name: name, userId: userId, expiresIn: expiresIn))
        } catch {
            throw .message(error.localizedDescription)
        }
        let result = try await send(request, forbidden: .server(status: 403))
        do {
            return try Self.keyDecoder.decode(Answer.self, from: result.data).apiKey
        } catch {
            throw .unexpectedResponse(String(describing: error))
        }
    }

    /// Dates as Audiobookshelf writes them, with or without milliseconds.
    static let keyDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            let withFraction = ISO8601DateFormatter()
            withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = withFraction.date(from: text) ?? ISO8601DateFormatter().date(from: text) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a date: \(text)"))
        }
        return decoder
    }()

    /// Revokes an API key with the key itself (deleting keys needs an admin's rights, which the
    /// key carries, so it works while the phone is signed out). Done when the key is gone: 2xx,
    /// 404 (gone already) or 401 (expired or gone); otherwise it's to be tried again.
    public static func revokeAPIKey(id: String, key: String, baseURL: URL, http: HTTPClient) async -> Bool {
        var request = URLRequest(url: baseURL.appending(path: "api/api-keys/\(id)"))
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        guard let status = try? await http.sendRaw(request).response.statusCode else { return false }
        return (200..<300).contains(status) || status == 404 || status == 401
    }

    /// Revokes an API key (it answers 200 with a plain "OK").
    public func deleteAPIKey(id: String) async throws(ConnectionError) {
        var request = URLRequest(url: url("api/api-keys/\(id)"))
        request.httpMethod = "DELETE"
        _ = try await send(request)
    }

    // MARK: Plumbing

    func url(_ path: String, query: [URLQueryItem] = []) -> URL {
        let url = baseURL.appending(path: path)
        return query.isEmpty ? url : url.appending(queryItems: query)
    }

    private func get<T: Decodable>(_ type: T.Type, _ path: String, query: [URLQueryItem] = []) async throws(ConnectionError) -> T {
        try await sendDecoding(type, .get(url(path, query: query)))
    }

    func sendDecoding<T: Decodable>(_ type: T.Type, _ request: URLRequest) async throws(ConnectionError) -> T {
        let result = try await send(request)
        do {
            return try JSONDecoder().decode(T.self, from: result.data)
        } catch {
            throw .unexpectedResponse(String(describing: error))
        }
    }

    private func authorized(_ request: URLRequest) async throws(ConnectionError) -> URLRequest {
        var request = request
        let token: String?
        do {
            token = try await tokens?.fresh(baseURL: baseURL, http: http)
        } catch let error as ConnectionError {
            throw error
        } catch {
            throw .message(error.localizedDescription)
        }
        // Signed in with tokens that are now gone: only a refused refresh removes them while the
        // account stays (signing out removes both).
        guard let token else { throw tokens == nil ? .unauthorized : .sessionExpired }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Sends with the current token; an expired one (401) is refreshed once and the request
    /// retried. A 403 is no access (or a proxy's answer), not a reason to renew.
    private func send(_ request: URLRequest, forbidden: ConnectionError = .unauthorized) async throws(ConnectionError) -> HTTPResponse {
        let first = try await http.sendRaw(authorized(request))
        switch first.response.statusCode {
        case 200..<300: return first
        case 401: break
        case 403: throw forbidden
        case let status: throw .server(status: status)
        }
        let renewed: String?
        do {
            renewed = try await tokens?.refresh(baseURL: baseURL, http: http)
        } catch let error as ConnectionError {
            // As it is: a refused sign-in (`.sessionExpired`), the network, or the server's own
            // answer (a 403 or 5xx from a proxy in front isn't a sign-in problem).
            throw error
        } catch {
            throw .message(error.localizedDescription)
        }
        guard let renewed else { throw .unauthorized }
        var retry = request
        retry.setValue("Bearer \(renewed)", forHTTPHeaderField: "Authorization")
        return try await http.send(retry)
    }
}
