import Core
import Foundation
import JellyfinKit
@testable import Miru
import PlayerKit
import Testing

/// A transport that holds each request until `release()`, so a test can change what's
/// playing while a fetch is on its way.
final class GatedTransport: HTTPTransport, @unchecked Sendable {
    private let body: String
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    private var received = 0

    init(body: String) { self.body = body }

    var requestCount: Int { lock.withLock { received } }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        await withCheckedContinuation { continuation in
            lock.withLock {
                received += 1
                if isOpen { continuation.resume() } else { waiting.append(continuation) }
            }
        }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }

    func release() {
        let resumed = lock.withLock {
            isOpen = true
            defer { waiting = [] }
            return waiting
        }
        resumed.forEach { $0.resume() }
    }

    /// Waits (a bounded number of turns) until a request has arrived.
    func arrived() async -> Bool {
        for _ in 0..<1000 where requestCount == 0 { await Task.yield() }
        return requestCount > 0
    }
}

/// What comes back late from the server mustn't land on what's playing now: another episode,
/// or a file picked meanwhile.
@MainActor @Suite struct LateResultsTests {
    let serverLines = "1\n00:00:01,000 --> 00:00:02,000\n前の話\n"

    func item(_ id: String) throws -> JellyfinItem {
        try JellyfinClient.decoder.decode(JellyfinItem.self, from: Data(
            #"{"Id":"\#(id)","Name":"Episode \#(id)","Type":"Episode","SeriesId":"series","SeriesName":"Show","RunTimeTicks":14400000000}"#.utf8))
    }

    func model(_ transport: GatedTransport) async throws -> (PlaybackModel, PlayerEnvironment) {
        let environment = PlayerEnvironment.preview()
        let model = PlaybackModel(session: PlaybackSession(itemId: "A", title: "A"), environment: environment, engine: FakeEngine())
        await model.openedForTests(try item("A"))
        let client = JellyfinClient(baseURL: URL(string: "https://jellyfin.example.invalid")!,
                                    identity: JellyfinClientIdentity(device: "d", deviceId: "i", version: "1"),
                                    accessToken: "t", userId: "U", http: HTTPClient(transport: transport))
        model.useServerForTests(client, streams: [JellyfinMediaStream(index: 3, type: "Subtitle", language: "jpn", codec: "subrip")],
                                subtitleIndex: 3)
        return (model, environment)
    }

    /// Retime pressed, then the next episode started before the server's copy came back:
    /// the old episode's lines aren't put on screen (or kept) for the new one.
    @Test func aServerCopyArrivingAfterTheNextEpisodeStartedIsDropped() async throws {
        let transport = GatedTransport(body: serverLines)
        let (model, environment) = try await model(transport)
        let copying = Task { await model.copyServerSubtitle() }
        #expect(await transport.arrived())
        await model.openedForTests(try item("B"))
        let next = SubtitleTrack(srt: "1\n00:00:01,000 --> 00:00:02,000\n次の話\n")
        model.useSubtitlesForTests(next)
        transport.release()
        _ = await copying.value
        #expect(model.subtitles?.cues.map(\.text) == ["次の話"])
        #expect(!model.usesLocalSubtitle)
        #expect(try environment.localSubtitles.subtitle(itemId: "A") == nil)
        #expect(try environment.localSubtitles.subtitle(itemId: "B") == nil)
    }

    /// A server track asked for, then a Jimaku file picked before it arrived: the file stays.
    @Test func aServerTrackArrivingAfterAFileWasPickedDoesNotReplaceIt() async throws {
        let transport = GatedTransport(body: serverLines)
        let (model, _) = try await model(transport)
        let switching = Task { await model.chooseSubtitles(serverIndex: 3) }
        #expect(await transport.arrived())
        let text = "1\n00:00:01,000 --> 00:00:02,000\nジマクの字幕\n"
        model.useSubtitle(PickedSubtitle(fileName: "picked.srt", data: Data(text.utf8), format: .srt, track: SubtitleTrack(srt: text)))
        transport.release()
        await switching.value
        #expect(model.subtitles?.cues.map(\.text) == ["ジマクの字幕"])
        #expect(model.usesLocalSubtitle)
    }
}
