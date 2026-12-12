@testable import PlayerKit
import Testing

/// mpv says a file ended both at its end and when a stream stops for good (the connection
/// dropped and the cache ran out, checked with mpv streaming from a server stopped mid-way):
/// only the first is the end.
@Suite struct StreamEndTests {
    @Test func onlyNearTheDurationIsTheEnd() {
        #expect(MPVController.isAtTheEnd(time: 1438, duration: 1440))
        #expect(MPVController.isAtTheEnd(time: 1440, duration: 1440))
        #expect(!MPVController.isAtTheEnd(time: 33, duration: 300), "the stream ran dry a third of the way in")
        #expect(!MPVController.isAtTheEnd(time: 1430, duration: 1440))
    }

    @Test func withoutALengthAnyEndCounts() {
        #expect(MPVController.isAtTheEnd(time: 120, duration: 0), "a live stream")
        #expect(MPVController.isAtTheEnd(time: 120, duration: .nan))
    }
}
