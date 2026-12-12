@testable import PlayerKit
import Foundation
import Testing

/// Closing the player while mpv is busy telling it things: its events are read on their own
/// queue, and shutting down mustn't free mpv under a read (the thread sanitizer caught it).
@MainActor @Suite struct MPVShutdownTests {
    @Test func shuttingDownWhileEventsArriveIsSafe() async throws {
        for _ in 0..<25 {
            let mpv = MPVController()
            mpv.load("av://lavfi:testsrc=duration=5:size=64x36:rate=30")
            mpv.setPaused(false)
            try await Task.sleep(for: .milliseconds(Int.random(in: 0...40)))
            mpv.shutdown()
            mpv.shutdown()
        }
    }
}
