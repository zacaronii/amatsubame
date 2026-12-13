#if os(iOS)
import AudiobookshelfKit
import Core
import Foundation
@testable import Kiku
import KikuWatchLink
import Testing

/// The watch's Audiobookshelf key on the phone: one new key at a time, the old one revoked only
/// once the watch has saved the new one, failed revocations kept for the same server.
@MainActor @Suite struct WatchKeyTests {
    /// Audiobookshelf as far as keys go (2.36.1's answers, as checked on the demo server).
    final class FakeServer: HTTPTransport, @unchecked Sendable {
        struct State {
            var userType = "admin"
            var createStatus = 200
            var deleteStatus: Int?
            var ignoresExpiry = false
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            /// Live keys: id → the key.
            var keys: [String: String] = [:]
            var made = 0
            var log: [String] = []
            var expiresIn: [Int?] = []
        }
        private let lock = NSLock()
        private var _state = State()
        func with<T>(_ body: (inout State) -> T) -> T { lock.lock(); defer { lock.unlock() }; return body(&_state) }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let path = request.url?.path() ?? ""
            let method = request.httpMethod ?? "GET"
            let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
            let (status, body): (Int, String) = with { state in
                state.log.append("\(method) \(path)")
                switch (method, path) {
                case ("GET", "/api/me"):
                    return (200, #"{"id":"u1","username":"listener","type":"\#(state.userType)","mediaProgress":[]}"#)
                case ("POST", "/api/api-keys"):
                    guard state.createStatus == 200 else { return (state.createStatus, "Forbidden") }
                    let json = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                    let expiresIn = json?["expiresIn"] as? Int
                    state.expiresIn.append(expiresIn)
                    state.made += 1
                    let id = "k\(state.made)", key = "key-\(state.made)"
                    state.keys[id] = key
                    let iso = ISO8601DateFormatter()
                    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                    let expiresAt = expiresIn.flatMap { state.ignoresExpiry ? nil : $0 }
                        .map { "\"\(iso.string(from: state.now.addingTimeInterval(Double($0))))\"" } ?? "null"
                    return (200, #"{"apiKey":{"apiKey":"\#(key)","id":"\#(id)","name":"Kiku on Apple Watch","expiresAt":\#(expiresAt),"userId":"u1","isActive":true,"createdAt":"\#(iso.string(from: state.now))"}}"#)
                case ("DELETE", _) where path.hasPrefix("/api/api-keys/"):
                    if let status = state.deleteStatus { return (status, "") }
                    let id = String(path.dropFirst("/api/api-keys/".count))
                    guard let key = state.keys[id] else { return (404, "Not Found") }
                    guard auth == "Bearer \(key)" else { return (401, "Unauthorized") }
                    state.keys[id] = nil
                    return (200, "OK")
                default:
                    return (404, "")
                }
            }
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    let server = FakeServer()
    let address = URL(string: "https://abs.example")!
    let day: TimeInterval = 86_400

    func environment(token: String = "t") throws -> KikuEnvironment {
        let temp = URL.temporaryDirectory.appending(path: "KikuTests-\(UUID().uuidString)")
        let environment = KikuEnvironment(database: try AppDatabase.inMemory(), secrets: InMemorySecretStore(),
                                          mediaDirectory: temp.appending(path: "Media"), dictionaryDirectory: temp.appending(path: "Dictionaries"),
                                          downloadsDirectory: temp.appending(path: "Downloads"), backgroundDownloads: false,
                                          sendsProgress: false, sendsCards: false, http: HTTPClient(transport: server))
        try signIn(environment, at: address, token: token)
        return environment
    }

    func signIn(_ environment: KikuEnvironment, at url: URL, token: String = "t") throws {
        try environment.common.accounts.save(ServerAccount(kind: .audiobookshelf, baseURL: url, username: "listener", userId: "u1"))
        try environment.common.secrets.setSecret(token, for: .audiobookshelfToken)
    }

    var now: Date { server.with { $0.now } }
    var creates: Int { server.with { $0.log.filter { $0 == "POST /api/api-keys" }.count } }
    var deletes: [String] { server.with { $0.log.filter { $0.hasPrefix("DELETE") } } }
    func pending(_ environment: KikuEnvironment) throws -> [String] {
        try KikuWatchKeyRevocations(database: environment.common.database).all().map(\.keyId)
    }

    @Test func aKeyLastsNinetyDays() async throws {
        let environment = try environment()
        let library = environment.watchLibrary
        let access = try #require(await library.prepareAccess(now: now))
        #expect(server.with { $0.expiresIn } == [90 * 86_400])
        #expect(access.isAPIKey && access.version == 1 && access.token == "key-1")
        #expect(access.keyExpiresAt == now.addingTimeInterval(90 * day))
        #expect(library.accessVersion == 1)
    }

    /// Until the watch confirms it, the same new key goes again: never one per try.
    @Test func oneNewKeyUntilTheWatchConfirmsIt() async throws {
        let environment = try environment()
        let library = environment.watchLibrary
        await library.prepareAccess(now: now)
        await library.prepareAccess(now: now)
        _ = await library.freshAccess()
        #expect(creates == 1)
        #expect(library.accessToDeliver(watchHas: nil)?.token == "key-1")
        #expect(library.accessToDeliver(watchHas: 1)?.token == "key-1", "sent again until confirmed")
        await library.accessSaved(1)
        #expect(library.accessToDeliver(watchHas: 1) == nil, "confirmed and the watch has it")
        #expect(library.accessToDeliver(watchHas: 0)?.token == "key-1", "a watch that lost it gets it again")
        #expect(deletes.isEmpty, "nothing before it to revoke")
    }

    /// An install from before keys ran out: its key is replaced, and revoked only once the
    /// watch has saved the new one.
    @Test func theOldNeverEndingKeyIsReplacedThenRevoked() async throws {
        let environment = try environment()
        server.with { $0.keys["old"] = "old-key" }
        let old = #"{"id":"old","token":"old-key","server":"https://abs.example","userId":"u1"}"#
        try environment.common.secrets.setSecret(old, for: WatchLibraryModel.apiKeySecret)
        let library = WatchLibraryModel(environment: environment)
        #expect(library.accessVersion == 0, "the watch's old key, before numbers")

        let access = try #require(await library.prepareAccess(now: now))
        #expect(access.token == "key-1" && access.version == 1)
        #expect(deletes.isEmpty && server.with { $0.keys["old"] } != nil, "the watch hasn't saved the new one yet")
        await library.accessSaved(7)
        #expect(deletes.isEmpty, "not the key on its way")
        await library.accessSaved(1)
        #expect(deletes == ["DELETE /api/api-keys/old"] && server.with { $0.keys["old"] } == nil)
        #expect(try pending(environment).isEmpty)
        // A late second confirmation changes nothing.
        await library.accessSaved(1)
        #expect(deletes.count == 1 && creates == 1)
    }

    /// Replaced once under 60 of its 90 days are left; the one before stays until confirmed.
    @Test func aKeyIsReplacedWithSixtyDaysLeft() async throws {
        let environment = try environment()
        let library = environment.watchLibrary
        await library.prepareAccess(now: now)
        await library.accessSaved(1)
        await library.prepareAccess(now: now.addingTimeInterval(29 * day))
        #expect(creates == 1)
        let renewed = try #require(await library.prepareAccess(now: now.addingTimeInterval(31 * day)))
        #expect(creates == 2 && renewed.version == 2)
        #expect(server.with { $0.keys["k1"] } != nil)
        await library.accessSaved(2)
        #expect(server.with { $0.keys["k1"] } == nil && server.with { $0.keys["k2"] } != nil)
    }

    /// A server that ignores `expiresIn` (no end in its answer): replaced on the same schedule.
    @Test func aKeyWithoutAnEndIsReplacedOnTheSameSchedule() async throws {
        server.with { $0.ignoresExpiry = true }
        let environment = try environment()
        let library = environment.watchLibrary
        let first = try #require(await library.prepareAccess(now: now))
        #expect(first.keyExpiresAt == nil && first.lasts(at: now.addingTimeInterval(365 * day)))
        await library.accessSaved(1)
        await library.prepareAccess(now: now.addingTimeInterval(29 * day))
        #expect(creates == 1)
        await library.prepareAccess(now: now.addingTimeInterval(31 * day))
        #expect(creates == 2)
    }

    /// A revocation that fails is kept (the key in the Keychain, its id and server in the
    /// database) and tried again at the next sign-in to that server only; gone once the server
    /// says so (2xx, 404, or 401: expired or gone already).
    @Test func aFailedRevocationWaitsForTheSameServer() async throws {
        let environment = try environment()
        let library = environment.watchLibrary
        await library.prepareAccess(now: now)
        await library.accessSaved(1)
        server.with { $0.deleteStatus = 502 }
        try environment.common.accounts.delete(.audiobookshelf)
        await library.signedOut()
        #expect(deletes == ["DELETE /api/api-keys/k1"], "revoked first thing")
        #expect(try pending(environment) == ["k1"])
        #expect(try environment.common.secrets.secret(for: WatchLibraryModel.revokeSecret("k1")) == "key-1")
        #expect(library.accessVersion == nil, "signed out: the watch forgets its token")

        // Another server: not sent there.
        server.with { $0.deleteStatus = nil }
        try signIn(environment, at: URL(string: "https://other.example")!)
        await library.revokePending()
        #expect(deletes.count == 1)
        try environment.common.accounts.delete(.audiobookshelf)

        // The same server again: revoked, and forgotten.
        try signIn(environment, at: address)
        await library.revokePending()
        #expect(deletes.count == 2 && server.with { $0.keys["k1"] } == nil)
        #expect(try pending(environment).isEmpty)
        #expect(try environment.common.secrets.secret(for: WatchLibraryModel.revokeSecret("k1")) == nil)
    }

    @Test func aRefusedOrMissingKeyEndsTheRevocation() async throws {
        for status in [401, 404] {
            let environment = try environment()
            let library = environment.watchLibrary
            await library.prepareAccess(now: now)
            await library.accessSaved(1)
            server.with { $0.deleteStatus = status }
            await library.signedOut()
            #expect(try pending(environment).isEmpty, "\(status) ends it")
            server.with { $0.deleteStatus = nil }
        }
    }

    /// Anyone but an admin can't make keys: the watch gets the phone's access token (never its
    /// refresh token), and the phone doesn't ask again for that sign-in.
    @Test func someoneWhoIsntAnAdminGetsThePhonesToken() async throws {
        server.with { $0.userType = "user" }
        let payload = Data(#"{"exp":\#(Int(Date.now.timeIntervalSince1970) + 3600)}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        let environment = try environment(token: "h.\(payload).s")
        try environment.common.secrets.setSecret("refresh-token", for: .audiobookshelfRefreshToken)
        let library = environment.watchLibrary
        let access = try #require(await library.prepareAccess(now: now))
        #expect(!access.isAPIKey && access.token == "h.\(payload).s")
        #expect(library.accessVersion == 0 && creates == 0)
        await library.prepareAccess(now: now)
        #expect(server.with { $0.log.filter { $0 == "GET /api/me" }.count } == 1, "asked once for this sign-in")
        // The token goes once each time it changes, not over and over.
        let first = try #require(library.accessToDeliver(watchHas: nil))
        library.delivered(first)
        #expect(library.accessToDeliver(watchHas: 0) == nil)
    }

    /// Listening and places made on the watch while its key was spent travel by WatchConnectivity,
    /// never with the key: they're applied when they arrive, before or after the renewal.
    @Test func listeningFromASpentKeysWatchStillCounts() async throws {
        let environment = try environment()
        let library = environment.watchLibrary
        await library.prepareAccess(now: now)
        await library.accessSaved(1)
        let item = WatchItem(itemId: "show", episodeId: "ep", ino: "1", fileExtension: "mp3", title: "Episode",
                             subtitle: "Show", duration: 1800, addedAt: now)
        var stretch = WatchListening(id: "s1", item: item, position: 100, rate: 1, at: now.addingTimeInterval(91 * day))
        stretch.add(60, at: 160, rate: 1, on: now.addingTimeInterval(91 * day + 60))
        // The key ran out days ago; the phone renews it as the watch comes back.
        await library.prepareAccess(now: now.addingTimeInterval(92 * day))
        #expect(library.apply([stretch], now: now.addingTimeInterval(92 * day))["s1"] == stretch.endedAt)
        await library.accessSaved(2)
        #expect(try environment.common.activity.sessions(kind: .listening).map(\.seconds) == [60])
        #expect(environment.library.progress["show/ep"]?.currentTime == 160)
    }

    /// An admin the server still refuses (403): remembered too, and the token serves.
    @Test func aForbiddenKeyIsRemembered() async throws {
        server.with { $0.createStatus = 403 }
        let environment = try environment()
        let library = environment.watchLibrary
        await library.prepareAccess(now: now)
        await library.prepareAccess(now: now)
        #expect(creates == 1)
    }
}
#endif
