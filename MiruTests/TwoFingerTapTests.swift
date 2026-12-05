import CoreGraphics
import Foundation
@testable import Miru
import Testing

/// The two-finger tap's rules, at the timings and drifts a relaxed tap really has.
@MainActor @Suite struct TwoFingerTapTests {
    let a = CGPoint(x: 100, y: 200), b = CGPoint(x: 160, y: 210)

    /// Two fingers: the second lands `stagger` after the first, each drifts `drift` points, and both
    /// lift by `length` after the first landed (the first lifts a little before the second).
    func tap(stagger: TimeInterval = 0, drift: CGFloat = 0, length: TimeInterval = 0.12) -> TwoFingerTapTracker.State {
        var tracker = TwoFingerTapTracker()
        tracker.began(1, at: a, time: 10)
        tracker.began(2, at: b, time: 10 + stagger)
        let moved = { (p: CGPoint) in CGPoint(x: p.x + drift * 0.6, y: p.y + drift * 0.8) }
        tracker.moved(1, to: moved(a), time: 10 + stagger + 0.01)
        tracker.moved(2, to: moved(b), time: 10 + stagger + 0.01)
        tracker.ended(1, at: moved(a), time: 10 + max(length - 0.02, stagger + 0.01))
        tracker.ended(2, at: moved(b), time: 10 + length)
        return tracker.state
    }

    @Test(arguments: [0.0, 0.05, 0.1, 0.15]) func fingersLandingApartStillTap(stagger: TimeInterval) {
        #expect(tap(stagger: stagger, length: stagger + 0.1) == .recognized)
    }

    @Test func aSecondFingerTooLateIsntOne() {
        #expect(tap(stagger: 0.2, length: 0.3) == .failed)
    }

    @Test(arguments: [0.0, 8, 15]) func aLittleDriftStillTaps(drift: CGFloat) {
        #expect(tap(drift: drift) == .recognized)
    }

    @Test func movingFurtherIsAPinchOrADrag() {
        #expect(tap(drift: 25) == .failed)
    }

    @Test(arguments: [0.1, 0.3, 0.38]) func aTapUpToTheLimitCounts(length: TimeInterval) {
        #expect(tap(length: length) == .recognized)
    }

    @Test func aLongerPressIsntATap() {
        #expect(tap(length: 0.5) == .failed, "and the hold for 2× (0.45 s) can have it")
        var tracker = TwoFingerTapTracker()
        tracker.began(1, at: a, time: 0)
        tracker.began(2, at: b, time: 0.05)
        tracker.timedOut(at: 0.42)
        #expect(tracker.state == .failed, "fails while still held, so nothing waits on it")
    }

    @Test func aThirdFingerIsntOne() {
        var tracker = TwoFingerTapTracker()
        tracker.began(1, at: a, time: 0)
        tracker.began(2, at: b, time: 0.02)
        tracker.began(3, at: CGPoint(x: 220, y: 200), time: 0.04)
        #expect(tracker.state == .failed)
    }

    @Test func oneFingerLiftingBeforeTheOtherLandsIsTwoTaps() {
        var tracker = TwoFingerTapTracker()
        tracker.began(1, at: a, time: 0)
        tracker.ended(1, at: a, time: 0.06)
        #expect(tracker.state == .failed, "a one-finger tap fails it at once")
        var late = TwoFingerTapTracker()
        late.began(1, at: a, time: 0)
        late.ended(1, at: a, time: 0.06)
        late.began(2, at: b, time: 0.1)
        #expect(late.state == .failed)
    }

    @Test func theLimitsStayUnderTheHold() {
        #expect(TwoFingerTapLimits.duration == 0.4)
        #expect(TwoFingerTapLimits.duration < 0.45)
        #expect(TwoFingerTapLimits.stagger == 0.15 && TwoFingerTapLimits.drift == 15)
    }
}
