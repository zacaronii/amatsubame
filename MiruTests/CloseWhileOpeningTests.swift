import Core
import Foundation
import JellyfinKit
@testable import Miru
import Testing

/// Closing the player while an episode is still being fetched: what comes back afterwards
/// starts no stream and reports no session to Jellyfin.
@MainActor @Suite struct CloseWhileOpeningTests {
    /// A Jellyfin that holds every answer until `release`.
    final class HeldJellyfin: HTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var released = false
        private var asked = 0

        func release() { lock.withLock { released = true } }
        var requests: Int { lock.withLock { asked } }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            lock.withLock { asked += 1 }
            while !lock.withLock({ released }) { try await Task.sleep(for: .milliseconds(10)) }
            let url = request.url!
            let body = url.path().hasSuffix("/PlaybackInfo")
                ? #"{"MediaSources":[{"Id":"source","Container":"mkv"}],"PlaySessionId":"play-session"}"#
                : #"{"Id":"episode","Name":"Episode 1","Type":"Episode","SeriesId":"series","SeriesName":"Show","RunTimeTicks":900000000}"#
            return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    @Test func closingWhileTheEpisodeOpensStartsNothing() async throws {
        let jellyfin = HeldJellyfin()
        let temp = URL.temporaryDirectory.appending(path: "CloseWhileOpening-\(UUID().uuidString)")
        let environment = PlayerEnvironment(
            database: try AppDatabase.inMemory(), secrets: InMemorySecretStore(),
            mediaDirectory: temp.appending(path: "Media"), dictionaryDirectory: temp.appending(path: "Dictionaries"),
            downloadsDirectory: temp.appending(path: "Downloads"), backgroundDownloads: false,
            sendsProgress: false, sendsCards: false, http: HTTPClient(transport: jellyfin))
        try environment.common.secrets.setSecret("token", for: .jellyfinAccessToken)
        try environment.common.accounts.save(ServerAccount(kind: .jellyfin, baseURL: URL(string: "https://jellyfin.test.invalid")!,
                                                           username: "user", userId: "user", serverName: "Test"))
        let engine = FakeEngine()
        let model = PlaybackModel(session: PlaybackSession(itemId: "episode", title: "Episode 1"), environment: environment, engine: engine)
        let opening = Task { await model.open() }
        for _ in 0..<200 where jellyfin.requests == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(jellyfin.requests > 0, "the episode is being fetched")
        model.close()
        jellyfin.release()
        await opening.value
        #expect(engine.loaded.isEmpty, "no stream after the player closed")
        let reports = try environment.common.outbox.jobs(states: [.pending, .inFlight, .failed]).filter { $0.kind == .jellyfinProgress }
        #expect(reports.isEmpty, "no Jellyfin session after the player closed")
        #expect(model.item == nil)
    }
}
