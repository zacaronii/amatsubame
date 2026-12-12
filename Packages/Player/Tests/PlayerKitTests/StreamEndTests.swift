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

    /// A seek or skip past the end: mpv's own time is already there while the time last
    /// delivered is still the old one. Tried over a stream (seek to the end, skip over it,
    /// play to it at 2×, three times each): the end came with the new time every time; mpv's
    /// own time is asked for anyway.
    @Test func aSeekPastTheEndIsTheEnd() {
        #expect(!MPVController.streamWasLost(delivered: 60, current: 1439, duration: 1440, isNetworkStream: true))
        #expect(MPVController.streamWasLost(delivered: 60, current: 60.5, duration: 1440, isNetworkStream: true))
        #expect(MPVController.streamWasLost(delivered: 60, current: nil, duration: 1440, isNetworkStream: true))
    }

    /// A file on the device can't lose its connection, and its stated length can be wrong by
    /// more than a few seconds (bad metadata, video shorter than the audio): its end is the end.
    @Test func aFileOnTheDeviceEndsWhereItEnds() {
        #expect(!MPVController.streamWasLost(delivered: 1380, current: 1380, duration: 1440, isNetworkStream: false))
        #expect(MPVController.streamWasLost(delivered: 1380, current: 1380, duration: 1440, isNetworkStream: true))
    }
}
