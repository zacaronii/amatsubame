import Foundation

/// Hides the player's controls a while after the last activity (#354). Each `schedule` starts
/// over; when the time comes, `mayHide` is asked again, so something that began meanwhile (a menu
/// opened, the Subtitles sheet, a pause) keeps them up. Hiding the controls removes the options
/// button, and with it any menu open from it.
@MainActor final class ControlsHideTimer {
    private let delay: Duration
    private var task: Task<Void, Never>?

    init(delay: Duration = .seconds(3)) {
        self.delay = delay
    }

    var isPending: Bool { task != nil }

    func schedule(mayHide: @escaping @MainActor () -> Bool, hide: @escaping @MainActor () -> Void) {
        task?.cancel()
        task = Task { [delay] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            task = nil
            if mayHide() { hide() }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}
