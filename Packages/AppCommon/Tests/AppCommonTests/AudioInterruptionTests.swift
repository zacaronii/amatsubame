@testable import AppCommon
import Testing

/// After a call, the audio plays on only if it was playing when the call came, not when it
/// had been paused by hand (or never started).
@MainActor @Suite struct AudioInterruptionTests {
    @Test func pausedByHandStaysPausedAfterACall() {
        let player = AudioPlayer()
        player.play()
        player.pause()
        player.interruptionEnded(shouldResume: true)
        #expect(!player.isPlaying)
    }

    @Test func notStartedStaysSilentAfterACall() {
        let player = AudioPlayer()
        player.interruptionEnded(shouldResume: true)
        #expect(!player.isPlaying)
    }

    @Test func playingPlaysOnAfterACall() {
        let player = AudioPlayer()
        player.play()
        player.interruptionEnded(shouldResume: true)
        #expect(player.isPlaying)
        player.pause()
    }
}
