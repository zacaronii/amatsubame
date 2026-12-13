#if os(iOS)
import Foundation
import JellyfinKit
@testable import Miru
import PlayerKit
import Testing

/// In picture in picture AVPlayer plays and mpv waits, paused: AirPods and Lock Screen presses
/// go to the small window's player, never to mpv (which would play the sound a second time).
@MainActor @Suite struct PictureInPictureRemoteTests {
    func pictureInPicture() async throws -> (PlaybackModel, FakeEngine, PictureInPictureHandoffTests.FakePlayer) {
        let engine = FakeEngine()
        let model = PlaybackModel(session: PlaybackSession(itemId: "episode", title: "Episode 1"),
                                  environment: PlayerEnvironment.preview(), engine: engine)
        let item = try JellyfinClient.decoder.decode(JellyfinItem.self, from: Data(
            #"{"Id":"episode","Name":"Episode 1","Type":"Episode","RunTimeTicks":900000000}"#.utf8))
        await model.openedForTests(item)
        engine.hasStarted = true
        engine.isPaused = false
        let player = PictureInPictureHandoffTests.FakePlayer()
        model.pictureInPictureForTests(player)
        player.play(rate: 1)
        return (model, engine, player)
    }

    @Test func playPauseGoesToTheSmallWindow() async throws {
        let (model, engine, player) = try await pictureInPicture()
        await model.remoteToggle()
        #expect(!player.isPlaying, "the small window paused")
        #expect(engine.isPaused, "mpv stays paused")
        await model.remoteToggle()
        #expect(player.isPlaying, "the small window plays again")
        #expect(engine.isPaused, "mpv doesn't play along")
        model.remotePause()
        #expect(!player.isPlaying && engine.isPaused)
        await model.remotePlay()
        #expect(player.isPlaying && engine.isPaused)
    }

    /// Next line and the line before would seek (and play) mpv, which isn't showing.
    @Test func linePressesLeaveMpvAlone() async throws {
        let (model, engine, player) = try await pictureInPicture()
        model.useSubtitlesForTests(SubtitleTrack(srt: "1\n00:00:01,000 --> 00:00:02,000\nあ\n\n2\n00:00:05,000 --> 00:00:06,000\nい\n"))
        engine.timePosition = 3
        model.remoteLineBefore()
        #expect(engine.isPaused, "mpv doesn't play along")
        #expect(engine.timePosition == 3)
        #expect(player.isPlaying)
    }
}
#endif
