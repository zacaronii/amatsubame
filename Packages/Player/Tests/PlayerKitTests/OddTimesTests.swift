import Foundation
@testable import PlayerKit
import Testing

/// A time that isn't a number (NaN slips past max(_, 0)) or is infinite mustn't stop the app
/// when a subtitle is written out.
@Suite struct OddTimesTests {
    @Test func subtitleTimesOfOddNumbers() {
        #expect(SubtitleFile.srtTime(.nan) == "00:00:00,000")
        #expect(SubtitleFile.srtTime(.infinity) == "00:00:00,000")
        #expect(SubtitleFile.assTime(-.infinity) == "0:00:00.00")
        #expect(SubtitleFile.srtTime(61.5) == "00:01:01,500")
    }
    /// A cue timed "nan", "inf" or past any real length (Double reads all of them) is dropped
    /// when the file is read, before syncing or writing it out turns the time into an Int.
    @Test func cuesWithOddTimesAreDropped() {
        let srt = """
        1
        00:00:nan --> 00:00:02,000
        壊れた

        2
        00:00:01,000 --> inf:00:00,000
        壊れた

        3
        1e300:00:00,000 --> 1e300:00:01,000
        壊れた

        4
        00:00:03,000 --> 00:00:04,000
        普通
        """
        #expect(SubtitleTrack(srt: srt).cues.map(\.text) == ["普通"])
        #expect(SubtitleTrack.seconds("00:01:01,500") == 61.5)
    }
}
