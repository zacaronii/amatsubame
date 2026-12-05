import Foundation
import Synchronization
@testable import Core
import Testing

/// Miru's watch list on the device: Jellyfin's list (its Likes), and changes waiting to be sent.
@Suite struct WatchListTests {
    let account = "https://jellyfin.example#viewer"

    func stores(now: @escaping @Sendable () -> Date = Date.init) throws -> (WatchListStore, OutboxStore) {
        let database = try AppDatabase.inMemory()
        return (WatchListStore(database: database, now: now), OutboxStore(database: database))
    }

    func item(_ id: String, _ type: String = "Series") -> WatchListItem { WatchListItem(id: id, name: "Item \(id)", type: type) }
    func ids(_ store: WatchListStore) throws -> [String] { try store.listed(account: account).map(\.id) }

    @Test func aChangeShowsAtOnceAndIsQueuedOnce() throws {
        let (store, outbox) = try stores()
        try store.set(true, item: item("7"), account: account, outbox: outbox)
        #expect(try store.isListed(account: account, itemId: "7"))
        try store.set(true, item: item("7"), account: account, outbox: outbox)
        try store.set(false, item: item("7"), account: account, outbox: outbox)
        try store.set(true, item: item("7"), account: account, outbox: outbox)
        #expect(try outbox.waitingCounts()[.jellyfinWatchList] == 1, "changes to one item share a job")
        #expect(try ids(store) == ["7"])
        #expect(OutboxJobKind.jellyfinWatchList.server == .jellyfin)
    }

    @Test func addedHereComeFirstNewestFirstAndStayFirstOnceSent() throws {
        let clock = Mutex(Date(timeIntervalSince1970: 1_000))
        let (store, outbox) = try stores(now: { clock.withLock { $0 } })
        try store.merge([item("1"), item("2")], account: account)
        try store.set(true, item: item("8", "Movie"), account: account, outbox: outbox)
        clock.withLock { $0 = $0.addingTimeInterval(1) }
        try store.set(true, item: item("9"), account: account, outbox: outbox)
        #expect(try ids(store) == ["9", "8", "1", "2"])
        try store.didSend(try #require(try store.row(account: account, itemId: "8")))
        try store.didSend(try #require(try store.row(account: account, itemId: "9")))
        try outbox.cancelAll(kind: .jellyfinWatchList)
        clock.withLock { $0 = $0.addingTimeInterval(1) }
        try store.merge([item("1"), item("8"), item("2"), item("9")], account: account, listedAt: clock.withLock { $0 })
        #expect(try ids(store) == ["9", "8", "1", "2"], "the date they were added here still orders them")
    }

    @Test func aRefreshDoesntUndoAnUnsentChange() throws {
        let (store, outbox) = try stores()
        try store.merge([item("1"), item("2"), item("3")], account: account)
        try store.set(false, item: item("2"), account: account, outbox: outbox)
        try store.set(true, item: item("9"), account: account, outbox: outbox)
        try store.merge([item("1"), item("2"), item("3")], account: account)
        #expect(try ids(store) == ["9", "1", "3"], "added first, removed stays removed, Jellyfin's order after")
        try store.merge([item("3"), item("1")], account: account)
        #expect(try ids(store) == ["9", "3", "1"], "Jellyfin's list replaces the synced ones")
    }

    @Test func aRefreshUpdatesTheDetails() throws {
        let (store, _) = try stores()
        try store.merge([item("1")], account: account)
        var renamed = item("1")
        renamed.name = "Renamed"
        renamed.imageTag = "tag"
        try store.merge([renamed], account: account)
        #expect(try store.listed(account: account) == [renamed])
    }

    @Test func sentChangesSettle() throws {
        let (store, outbox) = try stores()
        try store.merge([item("1")], account: account)
        try store.set(false, item: item("1"), account: account, outbox: outbox)
        try store.set(true, item: item("5"), account: account, outbox: outbox)
        try store.didSend(try #require(try store.row(account: account, itemId: "1")))
        try store.didSend(try #require(try store.row(account: account, itemId: "5")))
        #expect(try store.row(account: account, itemId: "1")?.state == WatchListRow.State.removed, "kept as removed until a later list")
        #expect(try ids(store) == ["5"])
        #expect(try store.row(account: account, itemId: "5")?.state == WatchListRow.State.synced)
    }

    @Test func aChangeWhileOneWasOnItsWayStaysPending() throws {
        let (store, outbox) = try stores()
        try store.set(true, item: item("5"), account: account, outbox: outbox)
        let sending = try #require(try store.row(account: account, itemId: "5"))
        try store.set(false, item: item("5"), account: account, outbox: outbox)
        try store.didSend(sending)
        #expect(try store.row(account: account, itemId: "5")?.state == WatchListRow.State.pendingRemove)
    }

    @Test func thePagesCheckOnlyFillsWhatIsntPending() throws {
        let (store, outbox) = try stores()
        try store.note(true, item: item("4"), account: account)
        #expect(try store.isListed(account: account, itemId: "4"))
        try store.set(false, item: item("4"), account: account, outbox: outbox)
        try store.note(true, item: item("4"), account: account)
        #expect(try !store.isListed(account: account, itemId: "4"), "the unsent removal wins")
    }

    @Test func accountsAreKeptApart() throws {
        let (store, outbox) = try stores()
        try store.set(true, item: item("1"), account: account, outbox: outbox)
        try store.merge([item("2")], account: "https://other.example#someone")
        #expect(try ids(store) == ["1"])
        #expect(try store.listed(account: "https://other.example#someone").map { $0.id } == ["2"])
    }

    @Test func clearedChangesFollowJellyfinAgainBothWays() throws {
        let (store, outbox) = try stores()
        try store.merge([item("1"), item("2")], account: account)
        try store.set(false, item: item("1"), account: account, outbox: outbox)
        try store.set(true, item: item("3"), account: account, outbox: outbox)
        try outbox.cancelAll(kind: .jellyfinWatchList)
        try store.merge([item("1"), item("2")], account: account)
        #expect(try ids(store) == ["1", "2"], "cleared: Jellyfin's list again, both directions")
    }

    @Test func aListFetchedBeforeAChangesSendDoesntUndoIt() throws {
        let clock = Mutex(Date(timeIntervalSince1970: 1_000))
        let (store, outbox) = try stores(now: { clock.withLock { $0 } })
        try store.merge([item("5")], account: account)
        let listedAt = clock.withLock { $0 }
        clock.withLock { $0 = $0.addingTimeInterval(1) }
        try store.set(false, item: item("5"), account: account, outbox: outbox)
        try store.set(true, item: item("6"), account: account, outbox: outbox)
        try store.didSend(try #require(try store.row(account: account, itemId: "5")))
        try store.didSend(try #require(try store.row(account: account, itemId: "6")))
        try outbox.cancelAll(kind: .jellyfinWatchList)
        try store.merge([item("5")], account: account, listedAt: listedAt)
        #expect(try ids(store) == ["6"], "neither undone")
        clock.withLock { $0 = $0.addingTimeInterval(1) }
        try store.merge([item("6")], account: account, listedAt: clock.withLock { $0 })
        #expect(try ids(store) == ["6"])
        #expect(try store.row(account: account, itemId: "5") == nil, "the removal's record goes")
    }
}
