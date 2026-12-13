import Core
import Foundation

/// Kiku's Up Next for one podcast library, queued in the outbox as the whole list (coalesced
/// per library: only the latest matters), with the list it was changed from.
public struct AudiobookshelfUpNextPayload: Codable, Equatable, Sendable {
    public var libraryId: String
    public var items: [UpNextItem]
    /// The list as this device last had it from (or sent to) the server, before the changes in
    /// `items`: what was added or removed here is told from what other devices did meanwhile.
    /// Nil in jobs from before: `items` is then the whole list.
    public var base: [UpNextItem]?

    public init(libraryId: String, items: [UpNextItem], base: [UpNextItem]? = nil) {
        self.libraryId = libraryId
        self.items = items
        self.base = base
    }

    /// The base for a new change to `libraryId`'s list: that of the oldest change not yet known
    /// to have arrived (waiting, being sent, or failed), else `current`, the list before this
    /// change. Taking a later list would count an earlier change that never arrived as part of
    /// the server's list, and the merge would take its absence there for another device's removal.
    public static func base(libraryId: String, jobs: [OutboxJob], current: [UpNextItem]) -> [UpNextItem]? {
        let key = AudiobookshelfUpNextPayload(libraryId: libraryId, items: []).coalesceKey
        guard let oldest = jobs
            .filter({ $0.kind == .audiobookshelfUpNext && $0.coalesceKey == key && [.pending, .inFlight, .failed].contains($0.state) })
            .min(by: { ($0.id ?? .max) < ($1.id ?? .max) }) else { return current }
        // A job from before bases: whole lists, so no base now either.
        return (try? oldest.decodePayload(AudiobookshelfUpNextPayload.self))?.base
    }

    /// The refused changes of `libraryId`'s list to drop when a new change is queued: the new
    /// list already holds them, and sent again later, an older list would undo what came since.
    public static func superseded(libraryId: String, jobs: [OutboxJob]) -> [Int64] {
        let key = AudiobookshelfUpNextPayload(libraryId: libraryId, items: []).coalesceKey
        return jobs.filter { $0.kind == .audiobookshelfUpNext && $0.coalesceKey == key && $0.state == .failed }.compactMap(\.id)
    }

    /// What the playlist should hold, from what it holds now (`server`): this device's list, less
    /// what another device removed since `base`, plus what another device added (at the end), less
    /// what was removed here. Without a base, this device's list.
    public func merged(with server: [AudiobookshelfPlaylist.Item], base agreed: [UpNextItem]? = nil) -> [AudiobookshelfPlaylist.Item] {
        let local = items.map { AudiobookshelfPlaylist.Item(libraryItemId: $0.itemId, episodeId: $0.episodeId) }
        guard let base = agreed ?? base else { return local }
        let before = Set(base.map { AudiobookshelfPlaylist.Item(libraryItemId: $0.itemId, episodeId: $0.episodeId) })
        let now = Set(server), here = Set(local)
        var result = local.filter { now.contains($0) || !before.contains($0) }
        for item in server where !before.contains(item) && !here.contains(item) && !result.contains(item) { result.append(item) }
        return result
    }

    public var coalesceKey: String { "abs-upnext:\(libraryId)" }
}

/// Makes the library's "Up Next" playlist on Audiobookshelf hold the queued list, in order,
/// merged with what other devices changed since (`AudiobookshelfUpNextPayload.merged`).
/// The playlist is the one Kiku made (its id kept here), else one of the user's own named
/// "Up Next" in that library, else a new one. Audiobookshelf deletes a playlist when its last
/// item goes and only reorders the same items, so new items go in before old ones come out,
/// then the order is set. Deleted elsewhere meanwhile (404), it's found or made again once in
/// the same send; a second time, the job fails for good rather than looping.
public struct AudiobookshelfUpNextHandler: OutboxHandler {
    public static let playlistName = "Up Next"
    public let kind = OutboxJobKind.audiobookshelfUpNext
    let makeClient: @Sendable () throws -> AudiobookshelfClient?
    let store: UpNextStore

    public init(store: UpNextStore, makeClient: @escaping @Sendable () throws -> AudiobookshelfClient?) {
        self.store = store
        self.makeClient = makeClient
    }

    public func send(_ job: OutboxJob, media: [(field: String, url: URL)]) async throws {
        let payload: AudiobookshelfUpNextPayload
        do {
            payload = try job.decodePayload(AudiobookshelfUpNextPayload.self)
        } catch {
            throw OutboxPermanentFailure("Unreadable Up Next: \(error.localizedDescription)")
        }
        guard let client = try makeClient() else { throw ConnectionError.message("Audiobookshelf isn't set up.") }
        do {
            try await apply(payload, client: client)
        } catch .server(404) {
            // Gone while this ran: start again from no playlist, once.
            try store.setPlaylistId(nil, libraryId: payload.libraryId)
            do {
                try await apply(payload, client: client)
            } catch .server(404) {
                throw OutboxPermanentFailure("Audiobookshelf's Up Next playlist kept disappearing.")
            } catch {
                throw Self.classify(error)
            }
        } catch {
            throw Self.classify(error)
        }
    }

    private func apply(_ payload: AudiobookshelfUpNextPayload, client: AudiobookshelfClient) async throws(ConnectionError) {
        let library = payload.libraryId
        var playlist: AudiobookshelfPlaylist?
        if let id = try? store.playlistId(libraryId: library) { playlist = try await client.playlist(id: id) }
        if playlist == nil {
            playlist = try await client.playlists(libraryId: library).first { $0.name == Self.playlistName }
        }
        // Other devices' changes since the last list both sides agreed on stay (the whole list
        // would undo them). Jobs go one at a time, so that list is current whenever one runs.
        // Once sent, the agreed list is this device's own list, not the merged one: the device
        // doesn't hold what others added until it refreshes, and taking it as agreed would make
        // the next change here remove it from the server.
        let wanted = payload.merged(with: playlist?.items ?? [], base: try? store.agreed(libraryId: library))
        var accepted: [UpNextItem]?
        defer { if let accepted { try? store.setAgreed(accepted, libraryId: library) } }
        guard let playlist else {
            guard !wanted.isEmpty else { accepted = payload.items; return }
            let made = try await client.createPlaylist(libraryId: library, name: Self.playlistName, items: wanted)
            try? store.setPlaylistId(made.id, libraryId: library)
            accepted = payload.items
            return
        }
        try? store.setPlaylistId(playlist.id, libraryId: library)
        let current = playlist.items
        let adding = wanted.filter { !current.contains($0) }
        let removing = current.filter { !wanted.contains($0) }
        if !adding.isEmpty { try await client.addToPlaylist(id: playlist.id, items: adding) }
        if !removing.isEmpty {
            try await client.removeFromPlaylist(id: playlist.id, items: removing)
            // Emptied: Audiobookshelf deleted it.
            if wanted.isEmpty { try? store.setPlaylistId(nil, libraryId: library); accepted = payload.items; return }
        }
        let after = current.filter { wanted.contains($0) } + adding
        if after != wanted { try await client.reorderPlaylist(id: playlist.id, items: wanted) }
        accepted = payload.items
    }

    static func classify(_ error: Error) -> Error {
        if case .server(let status) = error as? ConnectionError, (400..<500).contains(status), status != 408, status != 429 {
            return OutboxPermanentFailure("Audiobookshelf refused the Up Next change (HTTP \(status)).")
        }
        return error
    }
}
