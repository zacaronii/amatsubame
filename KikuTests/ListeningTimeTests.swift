import AudiobookshelfKit
import Foundation
@testable import Kiku
import Testing

/// Listening time is time spent listening (as the watch counts it, and as Stats' sessions and
/// Audiobookshelf's timeListening read it), not the length of audio played: ten minutes of
/// audio at 2× is five minutes of listening.
@MainActor @Suite struct ListeningTimeTests {
    @Test func listeningAtDoubleSpeedCountsTheTimeSpent() throws {
        let json = #"{"id":"ep","libraryItemId":"show","title":"Episode","duration":1800,"audioFile":{"ino":"1","duration":1800}}"#
        let entry = EpisodeEntry(episode: try JSONDecoder().decode(AudiobookshelfEpisode.self, from: Data(json.utf8)), showTitle: "Show")
        let environment = KikuEnvironment.preview()
        let model = PlaybackModel(entry: entry, environment: environment)
        model.audio.rate = 2
        model.audio.play()
        // The player's ticks: every quarter second of the audio's time, 10 s of it.
        for step in 0...40 { model.audio.onTick?(Double(step) * 0.25) }
        model.close()
        let seconds = try environment.common.activity.sessions(kind: .listening).reduce(0) { $0 + $1.seconds }
        #expect(abs(seconds - 5) < 0.01, "\(seconds)")
    }
}
