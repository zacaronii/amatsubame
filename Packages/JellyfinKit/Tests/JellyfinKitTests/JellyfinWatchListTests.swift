import Core
import CoreTestSupport
import Foundation
import Testing
@testable import JellyfinKit

/// The watch list: Jellyfin's Likes, set with `UserItems/{id}/Rating` and listed with
/// `Filters=Likes`.
@Suite struct JellyfinWatchListTests {
    let account = "https://jellyfin.example.ts.net#viewer"

    func fixture(_ name: String) throws -> Data { try Fixture.data(name, in: .module) }

    func client(_ transport: StubTransport) -> JellyfinClient {
        JellyfinClient(baseURL: URL(string: "https://jellyfin.example.ts.net")!,
                       identity: JellyfinClientIdentity(device: "iPhone", deviceId: "d", version: "1"),
                       accessToken: "tok", userId: "U1", http: HTTPClient(transport: transport))
    }

    func query(_ request: URLRequest) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }

    @Test func listsTheLikedShowsFilmsAndWhatOtherAppsAdded() async throws {
        let transport = StubTransport(routes: ["/Items": (200, try fixture("watch-list.json"))])
        let items = try await client(transport).watchList(libraryId: "L1")
        #expect(items.map(\.type) == ["Movie", "Series", "Season", "Episode"])
        #expect(items.allSatisfy { $0.userData?.likes == true })
        let sent = query(try #require(transport.requests.first))
        #expect(sent["filters"] == "Likes" && sent["recursive"] == "true" && sent["parentId"] == "L1" && sent["userId"] == "U1")
        #expect(sent["includeItemTypes"] == "Series,Movie,Season,Episode")
        // A season or episode on the list opens as its show from Miru's menus.
        #expect(items[2].watchListTarget?.id == items[2].seriesId && items[2].watchListTarget?.type == "Series")
        #expect(items[0].watchListTarget == items[0].watchListItem)
    }

    @Test func addsWithLikesAndRemovesWithDelete() async throws {
        let transport = StubTransport { _ in (200, try fixture("user-item-rating.json")) }
        let jellyfin = client(transport)
        try await jellyfin.setWatchListed(itemId: "item1", true)
        try await jellyfin.setWatchListed(itemId: "item1", false)
        #expect(transport.requests.map(\.httpMethod) == ["POST", "DELETE"])
        #expect(transport.requests.allSatisfy { $0.url?.path() == "/UserItems/item1/Rating" })
        #expect(query(transport.requests[0]) == ["userId": "U1", "likes": "true"])
        #expect(query(transport.requests[1]) == ["userId": "U1"], "a removal clears the flag rather than recording a dislike")
    }

    @Test func theHandlerSendsTheRowAsItIsAndSettlesIt() async throws {
        let database = try AppDatabase.inMemory()
        let store = WatchListStore(database: database), outbox = OutboxStore(database: database)
        let transport = StubTransport { _ in (200, try fixture("user-item-rating.json")) }
        let handler = JellyfinWatchListHandler(store: store, account: { account }, makeClient: { client(transport) })
        let film = WatchListItem(id: "F", name: "Film", type: "Movie")
        try store.set(true, item: film, account: account, outbox: outbox)
        try store.set(false, item: film, account: account, outbox: outbox)
        try store.set(true, item: film, account: account, outbox: outbox)
        let job = try #require(try outbox.claimDueJobs(kinds: [.jellyfinWatchList], limit: 1).first?.job)
        try await handler.send(job, media: [])
        #expect(transport.requests.map(\.httpMethod) == ["POST"], "one request, for where it ended up")
        #expect(try store.row(account: account, itemId: "F")?.state == .synced)
        // Run again (the app died before the job was marked sent): nothing more is sent.
        try await handler.send(job, media: [])
        #expect(transport.requests.count == 1)
    }

    @Test func aRefusedChangeFailsForGood() async throws {
        let database = try AppDatabase.inMemory()
        let store = WatchListStore(database: database), outbox = OutboxStore(database: database)
        let handler = JellyfinWatchListHandler(store: store, account: { account }, makeClient: { client(StubTransport { _ in (404, Data()) }) })
        try store.set(true, item: WatchListItem(id: "gone", name: "Gone", type: "Series"), account: account, outbox: outbox)
        let job = try #require(try outbox.claimDueJobs(kinds: [.jellyfinWatchList], limit: 1).first?.job)
        await #expect(throws: OutboxPermanentFailure.self) { try await handler.send(job, media: []) }
    }

    @Test func anotherAccountsChangeWaits() async throws {
        let database = try AppDatabase.inMemory()
        let store = WatchListStore(database: database), outbox = OutboxStore(database: database)
        let transport = StubTransport { _ in (200, Data("{}".utf8)) }
        let handler = JellyfinWatchListHandler(store: store, account: { "https://other.example#someone" }, makeClient: { client(transport) })
        try store.set(true, item: WatchListItem(id: "S", name: "Show", type: "Series"), account: account, outbox: outbox)
        let job = try #require(try outbox.claimDueJobs(kinds: [.jellyfinWatchList], limit: 1).first?.job)
        await #expect(throws: ConnectionError.self) { try await handler.send(job, media: []) }
        #expect(transport.requests.isEmpty)
    }

    @Test func theRefreshAsksOnlyTheShownLibraries() async throws {
        let database = try AppDatabase.inMemory()
        let store = WatchListStore(database: database)
        let transport = StubTransport { request in
            let parent = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "parentId" }?.value
            return (200, parent == "L1" ? try fixture("watch-list.json") : Data(#"{"Items":[],"TotalRecordCount":0}"#.utf8))
        }
        try await JellyfinWatchListSync(client: client(transport), store: store, account: account).refresh(libraryIds: ["L1", "L2"])
        #expect(transport.requests.count == 2)
        #expect(try store.listed(account: account).map(\.type) == ["Movie", "Series", "Season", "Episode"], "newest in the library first")
    }
}
