import AudiobookshelfKit
import Foundation
@testable import Kiku
import Testing

/// A stream that stopped is loaded again with a renewed sign-in, but not once the player was
/// closed while the renewal was on its way.
@MainActor @Suite struct StreamRecoveryTests {
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var isOpen = false
        private(set) var asked = false

        func wait() async {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    asked = true
                    if isOpen { continuation.resume() } else { self.continuation = continuation }
                }
            }
        }

        func open() {
            let waiting = lock.withLock {
                isOpen = true
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume()
        }
    }

    func entry() throws -> EpisodeEntry {
        let json = #"{"id":"ep","libraryItemId":"show","title":"Episode","duration":1800,"audioFile":{"ino":"1","duration":1800}}"#
        return EpisodeEntry(episode: try JSONDecoder().decode(AudiobookshelfEpisode.self, from: Data(json.utf8)), showTitle: "Show")
    }

    @Test func aStreamRenewedAfterClosingIsNotLoaded() async throws {
        let environment = KikuEnvironment.preview()
        let model = PlaybackModel(entry: try entry(), environment: environment)
        let gate = Gate()
        model.renewsStreamForTests = {
            await gate.wait()
            return (URL(string: "https://audiobookshelf.example.invalid/audio.mp3")!, [:])
        }
        model.audio.pauseWithError("The stream stopped.")
        model.audio.onFailure?()
        for _ in 0..<1000 where !gate.asked { await Task.yield() }
        #expect(gate.asked)
        model.close()
        gate.open()
        for _ in 0..<50 { await Task.yield() }
        // Loading the stream again would clear the error (and take over the Lock Screen).
        #expect(model.audio.failure == "The stream stopped.")
        withExtendedLifetime(environment) {}
    }
}
