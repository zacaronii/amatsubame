import Core
import Foundation

// Miru's watch list is Jellyfin's per-user Likes flag, which KefinTweaks, Jellyfin Enhanced,
// Pelagica and Streamyfin's watchlist filter also use, so it works on any server with no plugin.
// From Jellyfin 12.4's source (UserLibraryController, UserItemData): `POST
// /UserItems/{id}/Rating?likes=true` stores a rating of 10; `DELETE` clears it (Likes null,
// rather than `likes=false`, which would record a dislike); both need only a signed-in user.
// Checked live on Jellyfin 12.4 as a normal user (2026-12-04): both answer 200 for a film, show,
// season and episode; after DELETE, `Likes` is missing from UserData; `Filters=Likes` lists
// exactly the liked items and keeps to the user's libraries. (`/Items?ids=` doesn't keep to
// them, so it isn't used.)

public extension JellyfinItem {
    /// What the watch list keeps of the item.
    var watchListItem: WatchListItem {
        WatchListItem(id: id, name: name, type: type, productionYear: productionYear, imageTag: imageTags?["Primary"],
                      seriesId: seriesId, seriesName: seriesName, played: userData?.played, unplayedItemCount: userData?.unplayedItemCount)
    }

    /// Miru adds shows and films; an episode's (or season's) menu adds its show.
    var watchListTarget: WatchListItem? {
        switch type {
        case "Series", "Movie": return watchListItem
        case "Episode", "Season":
            guard let seriesId else { return nil }
            return WatchListItem(id: seriesId, name: seriesName ?? name, type: "Series", imageTag: seriesPrimaryImageTag)
        default: return nil
        }
    }
}

public extension WatchListItem {
    /// Enough of a Jellyfin item to open its page.
    var jellyfinItem: JellyfinItem {
        var item = JellyfinItem(id: id, name: name, type: type)
        item.productionYear = productionYear
        item.imageTags = imageTag.map { ["Primary": $0] }
        item.seriesId = seriesId
        item.seriesName = seriesName
        if played != nil || unplayedItemCount != nil {
            item.userData = JellyfinUserData(played: played, unplayedItemCount: unplayedItemCount)
        }
        return item
    }
}

public extension JellyfinClient {
    /// Call only from the outbox handler.
    func setWatchListed(itemId: String, _ listed: Bool) async throws(ConnectionError) {
        guard let userId else { throw .message("Not signed in to Jellyfin.") }
        var url = baseURL.appending(path: "UserItems/\(itemId)/Rating")
        url.append(queryItems: [URLQueryItem(name: "userId", value: userId)] + (listed ? [URLQueryItem(name: "likes", value: "true")] : []))
        var request = URLRequest(url: url)
        request.httpMethod = listed ? "POST" : "DELETE"
        _ = try await http.send(authorize(request))
    }
}

/// Sends one item's watch list change (`WatchListRow`), as it is when the job runs.
public struct JellyfinWatchListHandler: OutboxHandler {
    public let kind = OutboxJobKind.jellyfinWatchList
    let store: WatchListStore
    let account: @Sendable () -> String?
    let makeClient: @Sendable () throws -> JellyfinClient?

    public init(store: WatchListStore, account: @escaping @Sendable () -> String?, makeClient: @escaping @Sendable () throws -> JellyfinClient?) {
        self.store = store
        self.account = account
        self.makeClient = makeClient
    }

    public func send(_ job: OutboxJob, media: [(field: String, url: URL)]) async throws {
        let payload: WatchListJob
        do {
            payload = try job.decodePayload(WatchListJob.self)
        } catch {
            throw OutboxPermanentFailure("Unreadable watch list change: \(error.localizedDescription)")
        }
        // Only a change still to be sent (a job run again after the app died mid-way finds its
        // row settled, and sends nothing).
        guard let row = try store.row(account: payload.account, itemId: payload.itemId),
              row.state == .pendingAdd || row.state == .pendingRemove else { return }
        guard let client = try makeClient() else { throw ConnectionError.message("Jellyfin isn't set up.") }
        // Changed while signed in to another Jellyfin account: it waits for that one.
        if let current = account(), current != row.account {
            throw ConnectionError.message("This belongs to another Jellyfin account.")
        }
        do {
            try await client.setWatchListed(itemId: row.itemId, row.isListed)
        } catch {
            if case .server(let status) = error, (400..<500).contains(status), status != 408, status != 429 {
                throw OutboxPermanentFailure("Jellyfin refused the watch list change (HTTP \(status)).")
            }
            throw error
        }
        try store.didSend(row)
    }
}

/// Fetches the account's watch list from Jellyfin and brings the device's copy up to date.
public struct JellyfinWatchListSync: Sendable {
    let client: JellyfinClient
    let store: WatchListStore
    let account: String

    public init(client: JellyfinClient, store: WatchListStore, account: String) {
        self.client = client
        self.store = store
        self.account = account
    }

    /// The whole list, from the libraries in `libraryIds` (nil: every library, when none is
    /// hidden), newest in the library first.
    public func refresh(libraryIds: [String]?) async throws {
        // Changes Jellyfin takes while the list is on its way stay as they are.
        let listedAt = Date()
        let items: [JellyfinItem]
        if let libraryIds {
            items = try await withThrowingTaskGroup(of: (Int, [JellyfinItem]).self) { group in
                for (index, id) in libraryIds.enumerated() {
                    group.addTask { (index, try await client.watchList(libraryId: id)) }
                }
                var pages = [[JellyfinItem]](repeating: [], count: libraryIds.count)
                for try await (index, page) in group { pages[index] = page }
                // Newest in the library first, across the libraries too.
                return pages.flatMap { $0 }.sorted { ($0.dateCreated ?? .distantPast) > ($1.dateCreated ?? .distantPast) }
            }
        } else {
            items = try await client.watchList()
        }
        try store.merge(items.map(\.watchListItem), account: account, listedAt: listedAt)
    }

    /// One item (its page, when it opens), from the item as Jellyfin just sent it.
    public func note(_ item: JellyfinItem, askedAt: Date) throws {
        guard item.type == "Series" || item.type == "Movie" else { return }
        try store.note(item.userData?.likes == true, item: item.watchListItem, account: account, askedAt: askedAt)
    }
}
