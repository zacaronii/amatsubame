import CoreGraphics
import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// The two-finger tap's limits, in one place to tune: a relaxed tap lands its fingers a little
/// apart in time, drifts a few points, and is over well before the hold for 2× (0.45 s) starts.
enum TwoFingerTapLimits {
    /// The second finger may land this long after the first.
    static let stagger: TimeInterval = 0.15
    /// Each finger may move this far from where it landed.
    static let drift: CGFloat = 15
    /// From the first finger landing to the last lifting.
    static let duration: TimeInterval = 0.4
    /// A one-finger tap (the controls, a lookup) this soon after a two-finger tap was part of it.
    static let suppression: TimeInterval = 0.6
}

/// Decides whether touches make a two-finger tap (kept apart from UIKit so it can be tested with
/// any timing): exactly two fingers, the second within `stagger` of the first, neither moving more
/// than `drift`, both lifted within `duration` of the first landing. Recognised as the last finger
/// lifts, with no wait for a second tap.
struct TwoFingerTapTracker {
    enum State: Equatable { case possible, recognized, failed }

    /// Times right at a limit count as within it.
    static let tolerance: TimeInterval = 0.001

    private(set) var state = State.possible
    private var start: TimeInterval?
    private var origins: [Int: CGPoint] = [:]
    private var lifted: Set<Int> = []

    mutating func began(_ touch: Int, at point: CGPoint, time: TimeInterval) {
        guard state == .possible else { return }
        guard let start else {
            self.start = time
            origins[touch] = point
            return
        }
        // A third finger, a finger that lands after the first one already lifted, or one too late.
        guard origins.count == 1, lifted.isEmpty, time - start <= TwoFingerTapLimits.stagger + Self.tolerance else { return fail() }
        origins[touch] = point
    }

    mutating func moved(_ touch: Int, to point: CGPoint, time: TimeInterval) {
        guard state == .possible, let origin = origins[touch] else { return }
        if hypot(point.x - origin.x, point.y - origin.y) > TwoFingerTapLimits.drift { return fail() }
        if expired(at: time) { fail() }
    }

    mutating func ended(_ touch: Int, at point: CGPoint, time: TimeInterval) {
        guard state == .possible, origins[touch] != nil else { return }
        moved(touch, to: point, time: time)
        guard state == .possible else { return }
        lifted.insert(touch)
        // One finger alone: a one-finger tap, not this.
        if origins.count == 1 { return fail() }
        if lifted.count == 2 { state = expired(at: time) ? .failed : .recognized }
    }

    mutating func cancelled() { fail() }

    /// Called when `duration` has passed since the first finger landed: still not over, so not a tap.
    mutating func timedOut(at time: TimeInterval) {
        if state == .possible, expired(at: time) { fail() }
    }

    private func expired(at time: TimeInterval) -> Bool {
        guard let start else { return false }
        return time - start > TwoFingerTapLimits.duration + Self.tolerance
    }

    private mutating func fail() { state = .failed }
}

extension View {
    /// The player's two-finger tap (iPhone, iPad); nothing on the Mac.
    @ViewBuilder func twoFingerTap(_ action: @escaping () -> Void) -> some View {
        #if os(iOS)
        gesture(TwoFingerTapGesture(action: action))
        #else
        self
        #endif
    }
}

#if os(iOS)
/// UIKit's recogniser around `TwoFingerTapTracker` (UITapGestureRecognizer's own limits can't be
/// changed). It recognises alongside every other gesture and leaves touches to the views, so a
/// one-finger tap on a line or the picture works as before.
final class TwoFingerTapRecognizer: UIGestureRecognizer {
    private var tracker = TwoFingerTapTracker()
    private var timeout: Task<Void, Never>?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    private func key(_ touch: UITouch) -> Int { ObjectIdentifier(touch).hashValue }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        let starting = tracker.state == .possible && timeout == nil
        for touch in touches {
            tracker.began(key(touch), at: touch.location(in: view), time: touch.timestamp)
        }
        if starting, let time = touches.first?.timestamp {
            // Fails once the tap has taken too long, so nothing waits on it.
            timeout = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(TwoFingerTapLimits.duration + 0.02))
                guard let self, !Task.isCancelled else { return }
                tracker.timedOut(at: time + TwoFingerTapLimits.duration + 0.02)
                apply()
            }
        }
        apply()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            tracker.moved(key(touch), to: touch.location(in: view), time: touch.timestamp)
        }
        apply()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            tracker.ended(key(touch), at: touch.location(in: view), time: touch.timestamp)
        }
        apply()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        tracker.cancelled()
        apply()
    }

    private func apply() {
        switch tracker.state {
        case .possible: break
        case .recognized: state = .recognized
        case .failed: state = .failed
        }
    }

    override func reset() {
        super.reset()
        tracker = TwoFingerTapTracker()
        timeout?.cancel()
        timeout = nil
    }
}

/// The two-finger tap as a SwiftUI gesture, for the whole player: the picture, the lines over it
/// and the Lines strip.
struct TwoFingerTapGesture: UIGestureRecognizerRepresentable {
    let action: () -> Void

    func makeUIGestureRecognizer(context: Context) -> TwoFingerTapRecognizer {
        let recognizer = TwoFingerTapRecognizer(target: nil, action: nil)
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: TwoFingerTapRecognizer, context: Context) {
        if recognizer.state == .recognized { action() }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
#endif
