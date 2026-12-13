import Foundation

/// When a player (Kiku's, or the watch's own) writes an episode's place, so an old place
/// stamped now doesn't win over a newer one from another device (the watch, the phone,
/// Audiobookshelf's web player).
public enum PlaceRules {
    public struct Place: Equatable, Sendable {
        public var position: Double
        public var updatedAt: Date

        public init(position: Double, updatedAt: Date) {
            self.position = position
            self.updatedAt = updatedAt
        }
    }

    /// Whether closing (or stopping) saves the place: only when it moved since it was loaded or
    /// last saved (`saved` nil: nothing was loaded). Unmoved, saving would stamp the old place now.
    public static func savesOnClose(position: Double, saved: Double?) -> Bool {
        guard let saved, position.isFinite else { return false }
        return abs(position - saved) > 0.5
    }

    /// Before resuming a paused episode: a place saved elsewhere after this player's own last
    /// save (or load), when it's somewhere else; the newest such one.
    public static func newerPlace(than position: Double, savedAt: Date, in places: [Place]) -> Double? {
        guard let newest = places.filter({ $0.updatedAt > savedAt.addingTimeInterval(1) }).max(by: { $0.updatedAt < $1.updatedAt }),
              newest.position.isFinite, abs(newest.position - position) > 1 else { return nil }
        return newest.position
    }
}
