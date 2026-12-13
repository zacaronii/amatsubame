import Core
import Foundation
import Synchronization

/// What Jellyfin answered as an item's last-played time right after this device's own late
/// report or mark: a later late one for the same item that finds that time on the server
/// wasn't overtaken by another device, only by this one.
public final class JellyfinOwnReports: Sendable {
    public static let shared = JellyfinOwnReports()
    private let lastPlayed = Mutex<[String: Date]>([:])

    public init() {}

    func note(_ date: Date?, itemId: String) {
        lastPlayed.withLock { $0[itemId] = date }
    }

    /// Whether `played` is the time this device's own late report left on the server.
    func isOwn(_ played: Date, itemId: String) -> Bool {
        lastPlayed.withLock { $0[itemId].map { abs($0.timeIntervalSince(played)) < 0.001 } ?? false }
    }

    /// Newer wins: whether Jellyfin has the item played after `date` by another device.
    func playedElsewhere(after date: Date, itemId: String, client: JellyfinClient) async throws(ConnectionError) -> Bool {
        guard let played = try await client.item(id: itemId).userData?.lastPlayedDate, played > date else { return false }
        return !isOwn(played, itemId: itemId)
    }

    /// Remembers the item's last-played time after this device's own late report.
    func noteAfterSending(itemId: String, client: JellyfinClient) async {
        note(try? await client.item(id: itemId).userData?.lastPlayedDate, itemId: itemId)
    }
}

/// Delivers queued playback reports to Jellyfin.
public struct JellyfinProgressHandler: OutboxHandler {
    public let kind = OutboxJobKind.jellyfinProgress
    /// Built per send so changes in Settings take effect; nil when Jellyfin isn't set up.
    let makeClient: @Sendable () throws -> JellyfinClient?
    let now: @Sendable () -> Date
    let own: JellyfinOwnReports
    /// Reports older than this (queued while offline) are checked against the server first.
    static let staleAfter: TimeInterval = 120

    public init(makeClient: @escaping @Sendable () throws -> JellyfinClient?, now: @escaping @Sendable () -> Date = Date.init,
                own: JellyfinOwnReports = .shared) {
        self.makeClient = makeClient
        self.now = now
        self.own = own
    }

    public func send(_ job: OutboxJob, media: [(field: String, url: URL)]) async throws {
        var payload: JellyfinProgressPayload
        do {
            payload = try job.decodePayload(JellyfinProgressPayload.self)
        } catch {
            throw OutboxPermanentFailure("Unreadable playback report: \(error.localizedDescription)")
        }
        guard let client = try makeClient() else {
            throw ConnectionError.message("Jellyfin isn't set up.")
        }
        do {
            let reportedAt = payload.reportedAt ?? job.updatedAt
            guard now().timeIntervalSince(reportedAt) > Self.staleAfter else {
                try await client.report(payload)
                return
            }
            // The session is long over (sent late: offline, or the app was asleep). Only its
            // place still matters, as a stop: starts and pauses would revive a session Jellyfin
            // has closed. A time update is the last place known when the app was stopped before
            // its stop report, so it goes as a stop too (not one at the start: that would
            // clear the resume point).
            switch payload.event {
            case .stopped: break
            case .progress where payload.positionTicks > 0: payload.event = .stopped
            default: return
            }
            // Newer wins: if this was watched elsewhere after the report was made, drop it. A
            // newer time left by this device's own late report (an earlier offline session)
            // doesn't count.
            if try await own.playedElsewhere(after: reportedAt, itemId: payload.itemId, client: client) { return }
            try await client.report(payload)
            await own.noteAfterSending(itemId: payload.itemId, client: client)
        } catch let error {
            if case .server(let status) = error, (400..<500).contains(status), status != 408, status != 429 {
                throw OutboxPermanentFailure("Jellyfin rejected the playback report (HTTP \(status)).")
            }
            throw error
        }
    }
}
