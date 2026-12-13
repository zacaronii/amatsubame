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
}
