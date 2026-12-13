#if os(iOS)
import AVFoundation
import Foundation
import JellyfinKit
@testable import Miru
import Testing

/// A call pauses the video and, if it was playing and the system says so, it plays on after;
/// headphones unplugged pause it, as other apps do.
@MainActor @Suite struct AudioSessionEventsTests {
    func playing() async throws -> (PlaybackModel, FakeEngine) {
        let engine = FakeEngine()
        let model = PlaybackModel(session: PlaybackSession(itemId: "episode", title: "Episode 1"),
                                  environment: PlayerEnvironment.preview(), engine: engine)
        let item = try JellyfinClient.decoder.decode(JellyfinItem.self, from: Data(
            #"{"Id":"episode","Name":"Episode 1","Type":"Episode","RunTimeTicks":900000000}"#.utf8))
        await model.openedForTests(item)
        engine.hasStarted = true
        engine.isPaused = false
        return (model, engine)
    }

    func interruption(_ type: AVAudioSession.InterruptionType, shouldResume: Bool = false) -> Notification {
        var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
        if type == .ended { info[AVAudioSessionInterruptionOptionKey] = shouldResume ? AVAudioSession.InterruptionOptions.shouldResume.rawValue : 0 }
        return Notification(name: AVAudioSession.interruptionNotification, object: nil, userInfo: info)
    }

    @Test func aCallPausesAndPlaysOnAfter() async throws {
        let (model, engine) = try await playing()
        model.audioInterrupted(interruption(.began))
        #expect(engine.isPaused, "paused for the call")
        await model.audioInterruptionEnded(shouldResume: true)
        #expect(!engine.isPaused, "plays on after it")
    }

    @Test func staysPausedWhenTheSystemDoesntSayResume() async throws {
        let (model, engine) = try await playing()
        model.audioInterruptionBegan()
        await model.audioInterruptionEnded(shouldResume: false)
        #expect(engine.isPaused)
    }

    @Test func pausedBeforeTheCallStaysPaused() async throws {
        let (model, engine) = try await playing()
        engine.isPaused = true
        model.audioInterruptionBegan()
        await model.audioInterruptionEnded(shouldResume: true)
        #expect(engine.isPaused)
    }

    @Test func headphonesUnpluggedPause() async throws {
        let (model, engine) = try await playing()
        model.audioRouteChanged(reason: .newDeviceAvailable, previousOutputs: [.builtInSpeaker])
        #expect(!engine.isPaused, "headphones plugged in: plays on")
        model.audioRouteChanged(reason: .oldDeviceUnavailable, previousOutputs: [.headphones])
        #expect(engine.isPaused, "unplugged: paused")
    }

    /// Unplugged during a call: it doesn't start again out loud when the call ends.
    @Test func unpluggedDuringACallStaysPaused() async throws {
        let (model, engine) = try await playing()
        model.audioInterruptionBegan()
        model.audioRouteChanged(reason: .oldDeviceUnavailable, previousOutputs: [.bluetoothA2DP])
        await model.audioInterruptionEnded(shouldResume: true)
        #expect(engine.isPaused)
    }

    @Test func whichRouteChangesPause() {
        let pauses = PlaybackModel.pausesForRouteChange
        #expect(pauses(.oldDeviceUnavailable, [.headphones]))
        #expect(pauses(.oldDeviceUnavailable, [.bluetoothA2DP]))
        #expect(pauses(.oldDeviceUnavailable, [.bluetoothLE]))
        #expect(pauses(.oldDeviceUnavailable, [.bluetoothHFP]))
        #expect(!pauses(.oldDeviceUnavailable, [.builtInSpeaker]))
        #expect(!pauses(.newDeviceAvailable, [.headphones]))
        #expect(!pauses(.categoryChange, [.bluetoothA2DP]))
    }
}
#endif
