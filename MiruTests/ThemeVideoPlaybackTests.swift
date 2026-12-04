import Core
import Foundation
import JellyfinKit
@testable import Miru
import Testing

/// An opening or ending plays as an extra: nothing is sent to Jellyfin or kept on the device
/// (so no Continue Watching or watched mark), nothing goes to Stats, and nothing follows it.
@MainActor @Suite struct ThemeVideoPlaybackTests {
    func item(_ id: String, _ name: String, type: String) throws -> JellyfinItem {
        try JellyfinClient.decoder.decode(JellyfinItem.self, from: Data(
            #"{"Id":"\#(id)","Name":"\#(name)","Type":"\#(type)","SeriesId":"series","SeriesName":"Show","RunTimeTicks":900000000}"#.utf8))
    }

    /// Plays 30 seconds, jumps ahead, plays on, and closes: what an episode would report.
    func watch(_ session: PlaybackSession, _ item: JellyfinItem) async -> (PlaybackModel, PlayerEnvironment) {
        let environment = PlayerEnvironment.preview()
        let engine = FakeEngine()
        engine.duration = 90
        let model = PlaybackModel(session: session, environment: environment, engine: engine)
        await model.openedForTests(item)
        engine.hasStarted = true
        engine.isPaused = false
        for time in stride(from: 1.0, through: 30, by: 1) { engine.play(to: time, model) }
        engine.seek(to: 60, model)
        for time in stride(from: 61.0, through: 75, by: 1) { engine.play(to: time, model) }
        model.close()
        return (model, environment)
    }

    func progressReports(_ environment: PlayerEnvironment) throws -> Int {
        try environment.common.outbox.jobs(states: [.pending, .inFlight, .failed]).filter { $0.kind == .jellyfinProgress }.count
    }

    /// A session saved by the version before extras (window restoration keeps them) has no
    /// isExtra key: it still decodes, as an ordinary episode; a new one keeps its flag.
    @Test func aSessionSavedBeforeExtrasStillDecodes() throws {
        let old = #"{"itemId":"episode","title":"Show · S1E1 · Episode 1","following":["next"],"startAt":12.5}"#
        let session = try JSONDecoder().decode(PlaybackSession.self, from: Data(old.utf8))
        #expect(session.itemId == "episode" && session.following == ["next"] && session.startAt == 12.5)
        #expect(!session.isExtra)
        let bare = try JSONDecoder().decode(PlaybackSession.self, from: Data(#"{"itemId":"episode","title":"Episode 1"}"#.utf8))
        #expect(bare.following.isEmpty && bare.startAt == nil && !bare.isExtra)
        let extra = PlaybackSession(extra: try item("op1", "Opening", type: "Video"), of: try item("series", "Show", type: "Series"))
        let again = try JSONDecoder().decode(PlaybackSession.self, from: try JSONEncoder().encode(extra))
        #expect(again == extra && again.isExtra)
    }

    @Test func anEpisodeKeepsAndSendsItsProgress() async throws {
        let episode = try item("episode", "Episode 1", type: "Episode")
        let (_, environment) = await watch(PlaybackSession(item: episode), episode)
        #expect(try progressReports(environment) > 0)
        #expect(try environment.watchProgress.progress(itemId: "episode") != nil)
        #expect(try !environment.common.activity.sessions(kind: .watching).isEmpty)
    }

    @Test func aThemeVideoKeepsAndSendsNothing() async throws {
        let series = try item("series", "Show", type: "Series")
        let opening = try item("theme-op1", "Opening", type: "Video")
        let session = PlaybackSession(extra: opening, of: series)
        #expect(session.isExtra)
        #expect(session.title == "Show · Opening")
        #expect(session.following.isEmpty)
        let (model, environment) = await watch(session, opening)
        #expect(try progressReports(environment) == 0, "nothing to Jellyfin")
        #expect(try environment.watchProgress.progress(itemId: "theme-op1") == nil, "no resume point or Continue Watching")
        #expect(try environment.common.activity.sessions(kind: .watching).isEmpty, "not in Stats")
        #expect(model.upNext == nil)
        #expect(model.nextItemId == nil)
        #expect(!model.showsEndCard, "it just ends")
    }
}
