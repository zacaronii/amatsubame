import Foundation
import JellyfinKit
import Observation

/// Remove from Continue Watching: the tile goes at once, and for a few seconds Undo brings it
/// back before anything is sent. Then the resume point is cleared on Jellyfin with a playback
/// stop at 0, which keeps Played, the play count and the last-played date as they were (core
/// Jellyfin has no "hide from Resume", and setting the user data needs a permission most users
/// don't have).
@MainActor @Observable
final class ContinueWatchingRemoval {
    /// Jellyfin marks an item played when a stop is reported for something shorter than this
    /// (or with no runtime), so those never get the action.
    static let minimumRuntime: TimeInterval = 5 * 60
    static let undoWindow: Duration = .seconds(5)

    /// Offered only where the stop can't mark the item played: an episode or film with a resume
    /// point and a known runtime of five minutes or more.
    static func canRemove(_ item: JellyfinItem) -> Bool {
        guard item.type == "Episode" || item.type == "Movie" else { return false }
        guard let resume = item.resumePosition, resume > 0 else { return false }
        return (item.duration ?? 0) >= minimumRuntime
    }

    /// The report that clears the resume point: a stop at 0, for the item's own media source.
    static func report(for item: JellyfinItem, at date: Date) -> JellyfinProgressPayload {
        JellyfinProgressPayload(itemId: item.id, mediaSourceId: item.mediaSources?.first?.id ?? item.id,
                                playSessionId: nil, positionTicks: 0, event: .stopped, reportedAt: date)
    }

    /// The removal waiting out its Undo window (one at a time: a second one sends the first).
    private(set) var pending: JellyfinItem?
    /// Removed this session: kept out of the lists until Jellyfin's answer no longer has them.
    private(set) var removedIds: Set<String> = []
    private let send: (JellyfinItem) -> Void
    private let undoWindow: Duration
    private var timer: Task<Void, Never>?

    init(undoWindow: Duration = ContinueWatchingRemoval.undoWindow, send: @escaping (JellyfinItem) -> Void) {
        self.undoWindow = undoWindow
        self.send = send
    }

    func remove(_ item: JellyfinItem) {
        guard Self.canRemove(item) else { return }
        commit()
        removedIds.insert(item.id)
        pending = item
        timer = Task { [weak self, undoWindow] in
            try? await Task.sleep(for: undoWindow)
            guard !Task.isCancelled else { return }
            self?.commit()
        }
    }

    func undo() {
        guard let pending else { return }
        timer?.cancel()
        timer = nil
        removedIds.remove(pending.id)
        self.pending = nil
    }

    /// Sends the waiting removal now (the Undo window closed, another removal came, or the app
    /// is going to the background, where the timer might not get to run).
    func commit() {
        timer?.cancel()
        timer = nil
        guard let pending else { return }
        self.pending = nil
        send(pending)
    }

    /// Jellyfin answered without them: nothing more to hide.
    func forget(_ itemIds: some Sequence<String>) {
        removedIds.subtract(itemIds)
    }
}
