import AudiobookshelfKit
import Core
import CoreTestSupport
import Foundation
import Testing

func fixture(_ name: String) throws -> Data { try Fixture.data(name, in: .module) }

@Suite struct AudiobookshelfClientTests {
    let base = URL(string: "https://abs.example.ts.net")!

    func client(_ transport: StubTransport, token: String? = "tok", refresh: String? = nil) throws -> (AudiobookshelfClient, InMemorySecretStore) {
        let secrets = InMemorySecretStore()
        if let token { try secrets.setSecret(token, for: .audiobookshelfToken) }
        if let refresh { try secrets.setSecret(refresh, for: .audiobookshelfRefreshToken) }
        return (AudiobookshelfClient(baseURL: base, tokens: AudiobookshelfTokens(secrets: secrets), http: HTTPClient(transport: transport)), secrets)
    }

    @Test func statusIdentifiesTheServer() async throws {
        let transport = StubTransport(routes: ["/status": (200, try fixture("status.json"))])
        #expect(try await client(transport).0.status().serverVersion == "2.36.1")
        let other = StubTransport(routes: ["/status": (200, Data(#"{"app":"jellyfin","serverVersion":"1"}"#.utf8))])
        await #expect(throws: ConnectionError.notThisService("Expected an Audiobookshelf server.")) { try await client(other).0.status() }
    }

    /// One progress record the app can't read (a null, a field from another version) doesn't
    /// fail the sign-in: it's left out, and the rest are kept.
    @Test func anOddProgressRecordDoesntFailTheSignIn() async throws {
        let answer = #"{"user":{"id":"u1","username":"ann","mediaProgress":[{"id":null,"progress":null},{"libraryItemId":"show","episodeId":"ep","duration":60,"progress":0.5,"currentTime":30,"isFinished":false,"lastUpdate":1}],"accessToken":"a","refreshToken":"r"}}"#
        let transport = StubTransport(routes: ["/login": (200, Data(answer.utf8))])
        let user = try await AudiobookshelfClient(baseURL: base, http: HTTPClient(transport: transport)).login(username: "ann", password: "pw")
        #expect(user.accessToken == "a")
        #expect(user.mediaProgress.map(\.key) == ["show/ep"])
    }

    /// Signing out ends only this session: the refresh token in its header, no allDevices, a
    /// short wait, and any answer (or none) is fine.
    @Test func logoutEndsOnlyThisSession() async throws {
        let transport = StubTransport { _ in (500, Data()) }
        await AudiobookshelfClient(baseURL: base, http: HTTPClient(transport: transport)).logout(refreshToken: "r1")
        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "POST" && request.url?.path() == "/logout")
        #expect(request.url?.query() == nil, "never allDevices")
        #expect(request.value(forHTTPHeaderField: "x-refresh-token") == "r1")
        #expect(request.timeoutInterval <= 5)
    }

    @Test func loginAsksForTokens() async throws {
        let transport = StubTransport(routes: ["/login": (200, try fixture("login.json"))])
        let user = try await AudiobookshelfClient(baseURL: base, http: HTTPClient(transport: transport)).login(username: "listener", password: "pw")
        #expect(user.accessToken == "REDACTED-access" && user.refreshToken == "REDACTED-refresh")
        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "POST" && request.value(forHTTPHeaderField: "x-return-tokens") == "true")
        #expect(try request.jsonBody()["username"] as? String == "listener")
    }

    @Test func decodesLibrariesShowsAndEpisodes() async throws {
        let transport = StubTransport(routes: [
            "/api/libraries": (200, try fixture("libraries.json")),
            "/items": (200, try fixture("library-items.json")),
            "/recent-episodes": (200, try fixture("recent-episodes.json")),
            "/api/me/items-in-progress": (200, try fixture("items-in-progress.json")),
            "/api/me": (200, try fixture("me.json")),
        ])
        let (client, _) = try client(transport)
        let libraries = try await client.libraries()
        #expect(libraries.map(\.mediaType) == [.book, .podcast, .book])
        let shows = try await client.items(libraryId: "lib", pageSize: 3)
        #expect(shows.first?.title == "Sample Show A" && (shows.first?.media.numEpisodes ?? 0) > 0)
        let recent = try await client.recentEpisodes(libraryId: "lib", limit: 3)
        #expect(recent.count == 3 && recent.allSatisfy { $0.podcast != nil && $0.audioFile?.ino.isEmpty == false })
        // The extension comes from the file name, never the "MP2/3 (…)" format description.
        #expect(recent.allSatisfy { $0.audioFile?.fileExtension == "mp3" })
        let inProgress = try await client.itemsInProgress()
        #expect(inProgress.first?.recentEpisode != nil)
        let me = try await client.me()
        #expect(me.mediaProgress.allSatisfy { $0.episodeId != nil })
        #expect(transport.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer tok" })
    }

    /// Kiku on Apple Watch's key: shape from Audiobookshelf 2.36.1 (scrubbed).
    @Test func makesAndRevokesAnAPIKey() async throws {
        let transport = StubTransport(routes: [
            "/api/api-keys/00000000-0000-4000-8000-0000000000a1": (200, Data("OK".utf8)),
            "/api/api-keys": (200, try fixture("api-key-created.json")),
        ])
        let (client, _) = try client(transport)
        let key = try await client.createAPIKey(name: "Kiku on Apple Watch", userId: "u1")
        #expect(key.apiKey == "REDACTED-api-key" && key.name == "Kiku on Apple Watch")
        let create = try #require(transport.requests.first)
        #expect(create.httpMethod == "POST")
        #expect(try create.jsonBody()["userId"] as? String == "u1" && create.jsonBody()["isActive"] as? Bool == true)
        try await client.deleteAPIKey(id: key.id)
        #expect(transport.requests.last?.httpMethod == "DELETE")
        #expect(try await client.bearerToken() == "tok")
    }

    /// A key that runs out: `expiresIn` in seconds, and `expiresAt` back as Audiobookshelf 2.36.1
    /// writes it (milliseconds, exactly `createdAt` + `expiresIn`).
    @Test func aKeyThatRunsOut() async throws {
        let answer = #"{"apiKey":{"apiKey":"REDACTED-api-key","id":"k2","name":"Kiku on Apple Watch","expiresAt":"2026-04-01T00:00:00.500Z","userId":"u1","isActive":true,"createdByUserId":"u1","createdAt":"2026-01-01T00:00:00.500Z","updatedAt":"2026-01-01T00:00:00.500Z"}}"#
        let transport = StubTransport(routes: ["/api/api-keys": (200, Data(answer.utf8))])
        let (client, _) = try client(transport)
        let key = try await client.createAPIKey(name: "Kiku on Apple Watch", userId: "u1", expiresIn: 90 * 86_400)
        #expect(try transport.requests.first?.jsonBody()["expiresIn"] as? Int == 90 * 86_400)
        let created = try #require(key.createdAt), expires = try #require(key.expiresAt)
        #expect(expires.timeIntervalSince(created) == 90 * 86_400)
        // No expiry (or a server that ignored it): null.
        let never = try await self.client(StubTransport(routes: ["/api/api-keys": (200, try fixture("api-key-created.json"))])).0
            .createAPIKey(name: "Kiku on Apple Watch", userId: "u1", expiresIn: 90 * 86_400)
        #expect(never.expiresAt == nil && never.createdAt != nil)
    }

    /// Anyone but an admin gets 403 for a key: said as such, not as a lost sign-in.
    @Test func aNonAdminsKeyIsForbidden() async throws {
        let (client, _) = try client(StubTransport(routes: ["/api/api-keys": (403, Data("Forbidden".utf8))]))
        await #expect(throws: ConnectionError.server(status: 403)) {
            try await client.createAPIKey(name: "Kiku on Apple Watch", userId: "u1", expiresIn: 60)
        }
    }

    /// Revoking with the key itself: done once the key is gone (2xx, 404, 401), else kept.
    @Test func revokingWithTheKeyItself() async throws {
        let base = URL(string: "https://abs.example")!
        for (status, done) in [(200, true), (404, true), (401, true), (403, false), (500, false), (502, false)] {
            let transport = StubTransport { _ in (status, Data()) }
            #expect(await AudiobookshelfClient.revokeAPIKey(id: "k1", key: "the-key", baseURL: base, http: HTTPClient(transport: transport)) == done)
            #expect(transport.requests.first?.httpMethod == "DELETE")
            #expect(transport.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer the-key")
            #expect(transport.requests.first?.url?.path() == "/api/api-keys/k1")
        }
        let offline = StubTransport { _ in throw URLError(.notConnectedToInternet) }
        #expect(await AudiobookshelfClient.revokeAPIKey(id: "k1", key: "the-key", baseURL: base, http: HTTPClient(transport: offline)) == false)
    }

    @Test func expandedItemHasItsEpisodes() async throws {
        let transport = StubTransport(routes: ["/api/items/show": (200, try fixture("item.json"))])
        let item = try await client(transport).0.item(id: "show")
        let episode = try #require(item.media.episodes?.first)
        #expect(episode.length ?? 0 > 0 && episode.publishedDate != nil)
        #expect(transport.requests.first?.url?.query() == "expanded=1")
    }

    @Test func expiredTokenIsRefreshedOnce() async throws {
        let transport = StubTransport { request in
            switch request.url?.path() {
            case "/auth/refresh": (200, try fixture("login.json"))
            case "/api/libraries": request.value(forHTTPHeaderField: "Authorization") == "Bearer REDACTED-access"
                ? (200, try fixture("libraries.json")) : (401, Data())
            default: (404, Data())
            }
        }
        let (client, secrets) = try client(transport, token: "old", refresh: "r1")
        #expect(try await client.libraries().count == 3)
        #expect(try secrets.secret(for: .audiobookshelfToken) == "REDACTED-access")
        #expect(try secrets.secret(for: .audiobookshelfRefreshToken) == "REDACTED-refresh")
        #expect(transport.requests.map { $0.url!.path() } == ["/api/libraries", "/auth/refresh", "/api/libraries"])
        #expect(transport.requests[1].value(forHTTPHeaderField: "x-refresh-token") == "r1")
    }

    /// The server has switched to the new pair, so the new refresh token is saved first: a save
    /// that fails after it leaves the old access token (renewed again next time), not the old
    /// refresh token, which dies ten minutes later and would sign out.
    @Test func theNewRefreshTokenIsSavedFirst() async throws {
        let secrets = FailingAccessSave()
        try secrets.inner.setSecret("old", for: .audiobookshelfToken)
        try secrets.inner.setSecret("r1", for: .audiobookshelfRefreshToken)
        let transport = StubTransport { request in
            request.url?.path() == "/auth/refresh" ? (200, try fixture("login.json")) : (401, Data())
        }
        let client = AudiobookshelfClient(baseURL: base, tokens: AudiobookshelfTokens(secrets: secrets), http: HTTPClient(transport: transport))
        _ = try? await client.libraries()
        #expect(try secrets.inner.secret(for: .audiobookshelfRefreshToken) == "REDACTED-refresh")
    }

    /// A refresh answered 403 or 5xx (a proxy in front, the server down) is a server problem,
    /// said as such, not a lost sign-in; the tokens stay.
    @Test func aServerProblemOnRefreshIsSaidAsSuch() async throws {
        for status in [403, 502] {
            let transport = StubTransport { request in (request.url?.path() == "/auth/refresh" ? status : 401, Data()) }
            let (client, secrets) = try client(transport, token: "old", refresh: "r1")
            await #expect(throws: ConnectionError.server(status: status)) { try await client.libraries() }
            #expect(try secrets.secret(for: .audiobookshelfRefreshToken) == "r1")
        }
    }

    @Test func anAPIKeyWithoutRefreshStaysUnauthorized() async throws {
        let transport = StubTransport { _ in (401, Data()) }
        await #expect(throws: ConnectionError.unauthorized) { try await client(transport).0.libraries() }
        #expect(transport.requests.count == 1)
    }

    @Test func aRefusedRefreshEndsTheSessionButKeepsTheAccount() async throws {
        let transport = StubTransport { _ in (401, Data(#"{"error":"Invalid refresh token"}"#.utf8)) }
        let (client, secrets) = try client(transport, token: "old", refresh: "r1")
        await #expect(throws: ConnectionError.sessionExpired) { try await client.libraries() }
        #expect(try secrets.secret(for: .audiobookshelfToken) == nil)
        #expect(try secrets.secret(for: .audiobookshelfRefreshToken) == nil)
        #expect(transport.requests.map { $0.url!.path() } == ["/api/libraries", "/auth/refresh"])
        // From then on it says so without asking the server.
        await #expect(throws: ConnectionError.sessionExpired) { try await client.libraries() }
        #expect(transport.requests.count == 2)
    }

    @Test func aRefreshTokenSavedMeanwhileIsTriedBeforeGivingUp() async throws {
        let secrets = InMemorySecretStore()
        try secrets.setSecret("old", for: .audiobookshelfToken)
        try secrets.setSecret("r1", for: .audiobookshelfRefreshToken)
        let transport = StubTransport { request in
            switch (request.url?.path(), request.value(forHTTPHeaderField: "x-refresh-token")) {
            case ("/auth/refresh", "r1"):
                // Another refresh finished and saved its token while this one was on its way.
                try secrets.setSecret("r2", for: .audiobookshelfRefreshToken)
                return (401, Data())
            case ("/auth/refresh", "r2"): return (200, try fixture("login.json"))
            case ("/api/libraries", _):
                return request.value(forHTTPHeaderField: "Authorization") == "Bearer REDACTED-access"
                    ? (200, try fixture("libraries.json")) : (401, Data())
            default: return (404, Data())
            }
        }
        let client = AudiobookshelfClient(baseURL: base, tokens: AudiobookshelfTokens(secrets: secrets), http: HTTPClient(transport: transport))
        #expect(try await client.libraries().count == 3)
        #expect(try secrets.secret(for: .audiobookshelfRefreshToken) == "REDACTED-refresh")
    }

    /// The refresh answer's user has a field Kiku doesn't read that's null (listening progress):
    /// the new pair is kept all the same (the server has already switched to it).
    @Test func aRefreshAnswerIsReadForItsTokensOnly() async throws {
        let answer = #"{"user":{"id":"u1","username":"ann","mediaProgress":[{"id":null,"progress":null}],"accessToken":"new-access","refreshToken":"new-refresh"}}"#
        let transport = StubTransport { request in
            switch request.url?.path() {
            case "/auth/refresh": (200, Data(answer.utf8))
            case "/api/libraries": request.value(forHTTPHeaderField: "Authorization") == "Bearer new-access"
                ? (200, try fixture("libraries.json")) : (401, Data())
            default: (404, Data())
            }
        }
        let (client, secrets) = try client(transport, token: "old", refresh: "r1")
        #expect(try await client.libraries().count == 3)
        #expect(try secrets.secret(for: .audiobookshelfRefreshToken) == "new-refresh")
    }

    /// A 403 is no access (or a proxy's answer): not renewed. And a 403 on the refresh itself
    /// (a proxy in front) leaves the sign-in alone; only a 401 there ends it.
    @Test func aForbiddenAnswerIsntAnExpiredToken() async throws {
        let forbidden = StubTransport { _ in (403, Data()) }
        let (client, secrets) = try client(forbidden, token: "old", refresh: "r1")
        await #expect(throws: ConnectionError.unauthorized) { try await client.libraries() }
        #expect(forbidden.requests.map { $0.url!.path() } == ["/api/libraries"])
        #expect(try secrets.secret(for: .audiobookshelfToken) == "old")

        let proxied = StubTransport { request in request.url?.path() == "/auth/refresh" ? (403, Data()) : (401, Data()) }
        let (other, otherSecrets) = try self.client(proxied, token: "old", refresh: "r1")
        await #expect(throws: ConnectionError.self) { try await other.libraries() }
        #expect(try otherSecrets.secret(for: .audiobookshelfToken) == "old")
        #expect(try otherSecrets.secret(for: .audiobookshelfRefreshToken) == "r1")
    }

    /// Signed out, or signed in again, while a refresh was on its way: its answer doesn't put the
    /// old session back over that.
    @Test func aRefreshOverTakenBySigningOutOrInDoesntWrite() async throws {
        let secrets = InMemorySecretStore()
        try secrets.setSecret("old", for: .audiobookshelfToken)
        try secrets.setSecret("r1", for: .audiobookshelfRefreshToken)
        let transport = StubTransport { request in
            switch request.url?.path() {
            case "/auth/refresh":
                // Signed in again meanwhile.
                try secrets.setSecret("fresh", for: .audiobookshelfToken)
                try secrets.setSecret("fresh-refresh", for: .audiobookshelfRefreshToken)
                return (200, try fixture("login.json"))
            case "/api/libraries":
                return ["Bearer fresh"].contains(request.value(forHTTPHeaderField: "Authorization") ?? "")
                    ? (200, try fixture("libraries.json")) : (401, Data())
            default: return (404, Data())
            }
        }
        let client = AudiobookshelfClient(baseURL: base, tokens: AudiobookshelfTokens(secrets: secrets), http: HTTPClient(transport: transport))
        #expect(try await client.libraries().count == 3, "goes on with the new sign-in")
        #expect(try secrets.secret(for: .audiobookshelfRefreshToken) == "fresh-refresh")

        let signedOut = InMemorySecretStore()
        try signedOut.setSecret("old", for: .audiobookshelfToken)
        try signedOut.setSecret("r1", for: .audiobookshelfRefreshToken)
        let outTransport = StubTransport { request in
            if request.url?.path() == "/auth/refresh" {
                try signedOut.setSecret(nil, for: .audiobookshelfToken)
                try signedOut.setSecret(nil, for: .audiobookshelfRefreshToken)
                return (200, try fixture("login.json"))
            }
            return (401, Data())
        }
        let outClient = AudiobookshelfClient(baseURL: base, tokens: AudiobookshelfTokens(secrets: signedOut), http: HTTPClient(transport: outTransport))
        await #expect(throws: ConnectionError.sessionExpired) { try await outClient.libraries() }
        #expect(try signedOut.secret(for: .audiobookshelfToken) == nil, "signed out stays signed out")
    }

    @Test func anUnreachableRefreshKeepsTheSignIn() async throws {
        let transport = StubTransport { request in
            if request.url?.path() == "/auth/refresh" { throw URLError(.notConnectedToInternet) }
            return (401, Data())
        }
        let (client, secrets) = try client(transport, token: "old", refresh: "r1")
        await #expect { try await client.libraries() } throws: { error in
            if case .unreachable = error as? ConnectionError { true } else { false }
        }
        #expect(try secrets.secret(for: .audiobookshelfToken) == "old")
        #expect(try secrets.secret(for: .audiobookshelfRefreshToken) == "r1")
    }

    @Test func aStreamWhoseRefreshIsRefusedSaysTheSessionExpired() async throws {
        let transport = StubTransport { _ in (401, Data()) }
        let (client, _) = try client(transport, token: jwt(expiring: .now.addingTimeInterval(60)), refresh: "r1")
        await #expect(throws: ConnectionError.sessionExpired) { try await client.audioRequest(itemId: "show", ino: "123") }
    }

    @Test func aRefreshTokenWithUnderAWeekLeftIsRenewedInTheForeground() async throws {
        let transport = StubTransport { request in
            request.url?.path() == "/auth/refresh" ? (200, try fixture("login.json")) : (404, Data())
        }
        let secrets = InMemorySecretStore()
        let tokens = AudiobookshelfTokens(secrets: secrets)
        let http = HTTPClient(transport: transport)
        try secrets.setSecret(jwt(expiring: .now.addingTimeInterval(20 * 86400)), for: .audiobookshelfRefreshToken)
        await tokens.renewIfAging(baseURL: base, http: http)
        #expect(transport.requests.isEmpty, "three weeks left: nothing to do")
        try secrets.setSecret(jwt(expiring: .now.addingTimeInterval(3 * 86400)), for: .audiobookshelfRefreshToken)
        await tokens.renewIfAging(baseURL: base, http: http)
        #expect(transport.requests.map { $0.url!.path() } == ["/auth/refresh"])
        #expect(try secrets.secret(for: .audiobookshelfRefreshToken) == "REDACTED-refresh")
        // An API key has no refresh token: nothing to renew.
        try secrets.setSecret(nil, for: .audiobookshelfRefreshToken)
        await tokens.renewIfAging(baseURL: base, http: http)
        #expect(transport.requests.count == 1)
    }

    @Test func signedMediaRequests() async throws {
        let (client, _) = try client(StubTransport { _ in (200, Data()) })
        let audio = try await client.audioRequest(itemId: "show", ino: "123")
        #expect(audio.url?.path() == "/api/items/show/file/123")
        #expect(audio.value(forHTTPHeaderField: "Authorization") == "Bearer tok")
        #expect(audio.url?.query() == nil)
        #expect(try await client.coverRequest(itemId: "show").url?.query() == "width=400")
    }

    /// A JWT whose payload says when it runs out (header and signature don't matter here).
    func jwt(expiring date: Date) -> String {
        let payload = Data(#"{"exp":\#(Int(date.timeIntervalSince1970))}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        return "header.\(payload).signature"
    }

    @Test func aStreamGetsATokenThatLasts() async throws {
        let transport = StubTransport { request in
            request.url?.path() == "/auth/refresh" ? (200, try fixture("login.json")) : (404, Data())
        }
        let (client, _) = try client(transport, token: jwt(expiring: .now.addingTimeInterval(60)), refresh: "r1")
        let audio = try await client.audioRequest(itemId: "show", ino: "123")
        #expect(audio.value(forHTTPHeaderField: "Authorization") == "Bearer REDACTED-access")
        #expect(transport.requests.map { $0.url!.path() } == ["/auth/refresh"])
    }

    @Test func aTokenWithTimeLeftIsKept() async throws {
        let token = jwt(expiring: .now.addingTimeInterval(3600))
        let transport = StubTransport { _ in (404, Data()) }
        let (client, _) = try client(transport, token: token, refresh: "r1")
        #expect(try await client.audioRequest(itemId: "show", ino: "123").value(forHTTPHeaderField: "Authorization") == "Bearer \(token)")
        #expect(transport.requests.isEmpty)
    }
}

@Suite struct AudiobookshelfProgressHandlerTests {
    let base = URL(string: "https://abs.example.ts.net")!
    let date = Date(timeIntervalSince1970: 1_793_400_000)

    func job(_ payload: AudiobookshelfProgressPayload) throws -> OutboxJob {
        OutboxJob(id: 1, kind: .audiobookshelfProgress, coalesceKey: payload.coalesceKey, payload: try JSONEncoder().encode(payload),
                  state: .inFlight, attempts: 0, lastError: nil, nextAttemptAt: date, createdAt: date, updatedAt: date)
    }

    func handler(_ transport: StubTransport, now: Date) throws -> AudiobookshelfProgressHandler {
        let secrets = InMemorySecretStore()
        try secrets.setSecret("tok", for: .audiobookshelfToken)
        let client = AudiobookshelfClient(baseURL: base, tokens: AudiobookshelfTokens(secrets: secrets), http: HTTPClient(transport: transport))
        return AudiobookshelfProgressHandler(makeClient: { client }, now: { now })
    }

    func payload(at time: Date) -> AudiobookshelfProgressPayload {
        AudiobookshelfProgressPayload(itemId: "show", episodeId: "ep", currentTime: 600, duration: 1800, isFinished: false, reportedAt: time)
    }

    @Test func sendsThePosition() async throws {
        let transport = StubTransport { _ in (200, Data()) }
        try await handler(transport, now: date).send(try job(payload(at: date)), media: [])
        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "PATCH" && request.url?.path() == "/api/me/progress/show/ep")
        let body = try request.jsonBody()
        #expect(body["currentTime"] as? Double == 600 && body["duration"] as? Double == 1800)
        #expect(abs((body["progress"] as? Double ?? 0) - 1.0 / 3) < 0.001 && body["isFinished"] as? Bool == false)
    }

    @Test func aLatePositionLosesToANewerOneOnTheServer() async throws {
        let newer = date.addingTimeInterval(60).timeIntervalSince1970 * 1000
        let transport = StubTransport { request in
            request.httpMethod == "GET"
                ? (200, Data(#"{"libraryItemId":"show","episodeId":"ep","duration":1800,"progress":0.5,"currentTime":900,"isFinished":false,"lastUpdate":\#(newer)}"#.utf8))
                : (200, Data())
        }
        try await handler(transport, now: date.addingTimeInterval(3600)).send(try job(payload(at: date)), media: [])
        #expect(transport.requests.map(\.httpMethod) == ["GET"])
    }

    @Test func aLatePositionStillGoesWhenItIsNewest() async throws {
        let transport = StubTransport { request in request.httpMethod == "GET" ? (404, Data()) : (200, Data()) }
        try await handler(transport, now: date.addingTimeInterval(3600)).send(try job(payload(at: date)), media: [])
        #expect(transport.requests.map(\.httpMethod) == ["GET", "PATCH"])
    }

    @Test func rejectedIsPermanent() async throws {
        let transport = StubTransport { _ in (400, Data()) }
        await #expect(throws: OutboxPermanentFailure.self) { try await handler(transport, now: date).send(try job(payload(at: date)), media: []) }
    }
}

@Suite struct AudiobookshelfBookTests {
    let base = URL(string: "https://abs.example.ts.net")!

    @Test func decodesABookWithChaptersAndTracks() async throws {
        let transport = StubTransport(routes: ["/api/items/book-1": (200, try fixture("book.json")),
                                               "/api/me/progress/book-1": (200, Data(#"{"libraryItemId":"book-1","episodeId":null,"duration":23652.2,"progress":0.17,"currentTime":4069,"isFinished":false,"lastUpdate":1793900000000}"#.utf8))])
        let secrets = InMemorySecretStore()
        try secrets.setSecret("tok", for: .audiobookshelfToken)
        let client = AudiobookshelfClient(baseURL: base, tokens: AudiobookshelfTokens(secrets: secrets), http: HTTPClient(transport: transport))
        let book = try await client.item(id: "book-1")
        #expect(book.isBook && book.title == "テストの本")
        #expect(book.media.metadata.authorName == "著者" && book.media.metadata.narratorName == "朗読者")
        #expect(book.media.chapters?.map(\.title) == ["第0章", "第1章", "第2章"])
        #expect(book.media.tracks?.first?.ino == "310" && book.media.tracks?.first?.startOffset == 0)
        #expect((book.media.duration ?? 0) > 23_000)
        let whole = try #require(AudiobookshelfEpisode.wholeBook(book))
        #expect(whole.key == "book-1" && whole.audioFile?.ino == "310" && whole.audioFile?.fileExtension == "m4a")
        #expect(whole.length == book.media.duration && whole.title == "テストの本")
        // A book's progress has no episode: the key and the path are the item alone.
        let progress = try #require(try await client.progress(itemId: "book-1", episodeId: ""))
        #expect(progress.key == "book-1" && AudiobookshelfProgress.key(itemId: "book-1", episodeId: "") == "book-1")
        try await client.updateProgress(itemId: "book-1", episodeId: "", .init(currentTime: 10, duration: 100, isFinished: false))
        #expect(transport.requests.last?.url?.path() == "/api/me/progress/book-1" && transport.requests.last?.httpMethod == "PATCH")
    }
}

@Suite struct KakuClientTests {
    let base = URL(string: "https://kaku.example.ts.net")!

    func client(_ transport: StubTransport) -> KakuClient { KakuClient(baseURL: base, token: "kt", http: HTTPClient(transport: transport)) }

    @Test func transcriptReadyPendingOrMissing() async throws {
        let transport = StubTransport { request in
            switch request.url?.path() {
            case "/transcripts/show/ep1": (200, try fixture("kaku-transcript.json"))
            case "/transcripts/show/ep2": (202, try fixture("kaku-job.json"))
            default: (404, Data(#"{"detail":"none"}"#.utf8))
            }
        }
        let client = client(transport)
        guard case .ready(let transcript) = try await client.transcript(itemId: "show", episodeId: "ep1") else { Issue.record("not ready"); return }
        #expect(transcript.sentences.map(\.text) == ["それでは、本編をどうぞ。", "よろしくお願いします。"])
        #expect(transcript.sentences[0].words[1].start == 26.5 && transcript.source.fingerprint == "11:22:33.0")
        // What made it and when, for the player's Transcript menu.
        #expect(transcript.source.model == "large-v3" && transcript.source.kaku == "1.1.0")
        #expect(transcript.source.created == Date(timeIntervalSince1970: 1_793_867_403))
        guard case .pending(let job) = try await client.transcript(itemId: "show", episodeId: "ep2") else { Issue.record("not pending"); return }
        #expect(job.state == .queued && job.position == 1)
        #expect(try await client.transcript(itemId: "show", episodeId: "ep3") == .missing)
        #expect(transport.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer kt" })
    }

    @Test func requestsAJobAndReadsStatuses() async throws {
        let transport = StubTransport { request in
            switch request.url?.path() {
            case "/jobs": (202, try fixture("kaku-job.json"))
            case "/transcripts/status": (200, Data(#"{"statuses":{"show/ep1":"done","show/ep2":"queued","show/ep3":"missing"}}"#.utf8))
            default: (404, Data())
            }
        }
        let client = client(transport)
        #expect(try await client.requestJob(itemId: "show", episodeId: "ep2")?.state == .queued)
        #expect(try transport.requests[0].jsonBody()["episodeId"] as? String == "ep2")
        #expect(try transport.requests[0].jsonBody()["force"] == nil, "an ordinary request doesn't force")
        // Transcribe Again (Kaku 1.6).
        try await client.requestJob(itemId: "show", episodeId: "ep2", force: true)
        #expect(try transport.requests[1].jsonBody()["force"] as? Bool == true)
        let statuses = try await client.status([("show", "ep1"), ("show", "ep2"), ("show", "ep3")])
        #expect(statuses == ["show/ep1": .done, "show/ep2": .queued, "show/ep3": .missing])
        let sent = try transport.requests[2].jsonBody()["episodes"] as? [[String: String]]
        #expect(sent?.count == 3 && sent?.first?["itemId"] == "show")
    }

    @Test func booksAndClipsUseTheItemAlone() async throws {
        let transport = StubTransport { request in
            switch request.url?.path() {
            case "/transcripts/book-1": (200, try fixture("kaku-transcript.json"))
            case "/clips/book-1", "/clips/show/ep1": (200, Data("m4a".utf8))
            default: (404, Data())
            }
        }
        let client = client(transport)
        guard case .ready = try await client.transcript(itemId: "book-1", episodeId: "") else { Issue.record("not ready"); return }
        #expect(try await client.clip(itemId: "book-1", episodeId: "", start: 99.75, end: 106.25) == Data("m4a".utf8))
        let query = try #require(transport.requests.last?.url?.query())
        #expect(query == "start=99.750&end=106.250")
        #expect(try await client.clip(itemId: "show", episodeId: "ep1", start: 1, end: 2) == Data("m4a".utf8))
    }

    @Test func theServerScreenReadsTheQueueAndLibraries() async throws {
        let transport = StubTransport { request in
            switch (request.httpMethod, request.url?.path()) {
            case (_, "/jobs"): (200, try fixture("kaku-jobs.json"))
            case (_, "/libraries"): (200, try fixture("kaku-libraries.json"))
            case (_, "/jellyfin/jobs"): (200, Data(#"{"jobs":[{"itemId":"jf-9","state":"queued","position":0}]}"#.utf8))
            default: (404, Data())
            }
        }
        let client = client(transport)
        let queue = try await client.queue(limit: 5)
        #expect(queue.running?.progress == 0.62 && queue.queued.map(\.title) == ["A book", "#4"] && queue.queuedCount == 14)
        #expect(queue.failed[0].isJellyfin && queue.estimatedSeconds == 1373)
        #expect(transport.requests[0].url?.query() == "limit=5")
        let libraries = try await client.libraries()
        #expect(libraries.libraries.map(\.enabled) == [true, true, false])
        #expect(libraries.libraries[0].progress?.counts.total == 111 && libraries.jellyfin?.counts.failed == 1)
        _ = try await client.setLibraries(enabled: ["lib"])
        #expect(transport.requests.last?.httpMethod == "PUT")
        #expect(try transport.requests.last?.jsonBody()["enabled"] as? [String] == ["lib"])
        // A failed Jellyfin job is asked for again by its Jellyfin id.
        try await client.retry(queue.failed[0])
        #expect(try transport.requests.last?.jsonBody()["itemIds"] as? [String] == ["jf-9"])
        // An older Kaku (no counts): the libraries still read.
        let old = try JSONDecoder().decode(KakuLibraries.self, from: Data(#"{"libraries":[{"id":"l","name":"P","mediaType":"podcast","enabled":true}]}"#.utf8))
        #expect(old.libraries[0].progress == nil && old.jellyfin == nil)
    }

    @Test func jellyfinSubtitlesOnRequest() async throws {
        let transport = StubTransport { request in
            switch request.url?.path() {
            case "/jellyfin/jobs": (200, try fixture("kaku-jellyfin-jobs.json"))
            case "/jellyfin/transcripts/jf-1": (200, Data("1\n00:00:09,010 --> 00:00:12,270\nついに。\n".utf8))
            case "/jellyfin/transcripts/jf-2": (202, Data(#"{"itemId":"jf-2","state":"running","progress":0.05,"error":null,"position":0}"#.utf8))
            case "/jellyfin/transcripts/status": (200, Data(#"{"statuses":{"jf-1":"done","jf-2":"running"}}"#.utf8))
            default: (404, Data())
            }
        }
        let client = client(transport)
        let jobs = try await client.requestJellyfin(["jf-1", "jf-2", "jf-3"])
        #expect(jobs.map(\.state) == [.done, .queued, .unavailable])
        #expect(jobs[1].position == 0 && jobs[2].error == "This episode has no Japanese audio track.")
        #expect(try transport.requests[0].jsonBody()["itemIds"] as? [String] == ["jf-1", "jf-2", "jf-3"])
        guard case .ready(let srt) = try await client.jellyfinSubtitles(itemId: "jf-1") else { Issue.record("not ready"); return }
        #expect(srt.hasPrefix("1\n00:00:09,010"))
        #expect(transport.requests.last?.url?.query() == "format=srt")
        guard case .pending(let job) = try await client.jellyfinSubtitles(itemId: "jf-2") else { Issue.record("not pending"); return }
        #expect(job.state == .running && job.progress == 0.05)
        #expect(try await client.jellyfinSubtitles(itemId: "jf-9") == .missing)
        #expect(try await client.jellyfinStatus(["jf-1", "jf-2"]) == ["jf-1": .done, "jf-2": .running])
    }

    @Test func wrongTokenIsUnauthorized() async throws {
        let transport = StubTransport { _ in (401, Data()) }
        await #expect(throws: ConnectionError.unauthorized) { try await client(transport).transcript(itemId: "a", episodeId: "b") }
    }
}

@Suite struct AudiobookshelfSessionTests {
    @Test func aSessionHasAudiobookshelfsFields() throws {
        let device = AudiobookshelfDeviceInfo(deviceId: "d", clientName: "Kiku", clientVersion: "0.4.0", model: "iPhone16,2")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        // 2026-11-18 23:30 in Tokyo, 14:30 UTC.
        let start = Date(timeIntervalSince1970: 1_795_012_200)
        let session = AudiobookshelfSessionPayload(
            id: "s", libraryItemId: "li", episodeId: "", mediaType: "book", duration: 100, deviceInfo: device,
            startTime: 5, currentTime: 9, timeListening: 4, startedAt: start, updatedAt: start + 4, calendar: calendar)
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as? [String: Any])
        #expect(json["episodeId"] == nil)
        #expect(json["date"] as? String == "2026-11-18")
        #expect(json["dayOfWeek"] as? String == "Wednesday")
        #expect(json["startedAt"] as? Int64 == 1_795_012_200_000)
        #expect(json["updatedAt"] as? Int64 == 1_795_012_204_000)
        #expect(json["playMethod"] as? Int == 3)
        #expect((json["deviceInfo"] as? [String: Any])?["clientName"] as? String == "Kiku")
    }

    @Test func anUntitledEpisodeSessionGetsItsEpisodesTitle() async throws {
        let date = Date(timeIntervalSince1970: 1_795_012_200)
        let item = "00000000-0000-4000-8000-000000000007"
        let session = AudiobookshelfSessionPayload(
            id: "s", libraryItemId: item, episodeId: "00000000-0000-4000-8000-00000000000e", mediaType: "podcast", duration: 0,
            deviceInfo: AudiobookshelfDeviceInfo(deviceId: "d", clientName: "Kiku", clientVersion: "0", model: "m"),
            startTime: 0, currentTime: 0, timeListening: 60, startedAt: date, updatedAt: date + 60)
        let show = try fixture("item.json")
        let transport = StubTransport { request in
            request.httpMethod == "GET" ? (200, show) : (200, Data(#"{"results":[{"id":"s","success":true}]}"#.utf8))
        }
        let secrets = InMemorySecretStore()
        try secrets.setSecret("tok", for: .audiobookshelfToken)
        let client = AudiobookshelfClient(baseURL: URL(string: "https://abs.example.ts.net")!, tokens: AudiobookshelfTokens(secrets: secrets),
                                          http: HTTPClient(transport: transport))
        let job = OutboxJob(id: 1, kind: .audiobookshelfSession, coalesceKey: session.coalesceKey, payload: try JSONEncoder().encode(session),
                            state: .inFlight, attempts: 0, lastError: nil, nextAttemptAt: date, createdAt: date, updatedAt: date)
        try await AudiobookshelfSessionHandler(makeClient: { client }).send(job, media: [])
        #expect(transport.requests.map { $0.url?.path() } == ["/api/items/\(item)", "/api/session/local-all"])
        let sent = try #require((try transport.requests[1].jsonBody()["sessions"] as? [[String: Any]])?.first)
        #expect(sent["displayTitle"] as? String == "第2回 サンプルエピソード")
    }
}

/// A Keychain whose access-token save fails (the refresh token's works).
final class FailingAccessSave: SecretStore, @unchecked Sendable {
    let inner = InMemorySecretStore()
    struct Failed: Error {}
    func secret(for key: SecretKey) throws -> String? { try inner.secret(for: key) }
    func setSecret(_ value: String?, for key: SecretKey) throws {
        if key == .audiobookshelfToken, value != nil { throw Failed() }
        try inner.setSecret(value, for: key)
    }
}
