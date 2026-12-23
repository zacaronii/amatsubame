@testable import Core
import Foundation
import Testing

/// Kiku's hidden libraries go with their Audiobookshelf server (docs/shared.md).
@Suite struct KikuHiddenLibrariesSyncTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "KikuHiddenLibraries-\(UUID().uuidString)")
    let start = Date(timeIntervalSince1970: 1_795_651_200)
    typealias Device = SyncedSettingsTests.Device
    typealias Clock = SyncedSettingsTests.Clock

    func kiku(_ id: String) -> Device {
        Device(id: id, app: "kiku", clock: Clock(start), collections: [TableCollection.listenSettings, TableCollection.kikuHiddenLibraries])
    }
    func signIn(_ device: Device, _ url: String, identity: String? = nil) throws {
        try AccountStore(database: device.database)
            .save(ServerAccount(kind: .audiobookshelf, baseURL: URL(string: url)!, username: "user", identityKey: identity))
    }
    func hide(_ device: Device, _ ids: [String]) throws {
        var settings = ListenSettings.load(device.database)
        settings.hiddenLibraries = ids
        try settings.save(device.database)
    }
    func hidden(_ device: Device) -> [String] { ListenSettings.load(device.database).hiddenLibraries }
    func file(_ device: Device) throws -> RecordSyncFile {
        try JSONDecoder().decode(RecordSyncFile.self, from: Data(contentsOf: folder.appending(path: "kikuHiddenLibraries/kiku-\(device.id).json")))
    }

    /// A device that signs in to another server doesn't carry its list there over that server's.
    @Test func theListDoesntFollowADeviceToAnotherServer() throws {
        let a = kiku("aaaa"), b = kiku("bbbb")
        try signIn(a, "https://two.example"); try signIn(b, "https://one.example")
        try hide(a, ["lib-two-en"]); try hide(b, ["lib-one-en"])
        try a.sync(folder, at: start)
        try b.sync(folder, at: start.addingTimeInterval(10))
        try signIn(b, "https://two.example")
        try b.sync(folder, at: start.addingTimeInterval(60))
        try a.sync(folder, at: start.addingTimeInterval(120))
        #expect(hidden(a) == ["lib-two-en"], "server two keeps its list")
        #expect(hidden(b) == ["lib-two-en"], "b takes server two's list")
    }

    /// Away to another server and back: nobody's list is wiped.
    @Test func goingToAnotherServerAndBackWipesNothing() throws {
        let a = kiku("aaaa"), b = kiku("bbbb")
        try signIn(a, "https://two.example"); try signIn(b, "https://two.example")
        try hide(a, ["x"])
        try a.sync(folder, at: start)
        try b.sync(folder, at: start.addingTimeInterval(10))
        try signIn(a, "https://one.example")
        try a.sync(folder, at: start.addingTimeInterval(20))
        try signIn(a, "https://two.example")
        try a.sync(folder, at: start.addingTimeInterval(30))
        try b.sync(folder, at: start.addingTimeInterval(40))
        #expect(hidden(a) == ["x"], "a finds its list again")
        #expect(hidden(b) == ["x"], "b's list isn't wiped")
    }

    /// A new address of the same server (the sign-in says so) keeps the list.
    @Test func aNewAddressOfTheSameServerKeepsTheList() throws {
        let a = kiku("aaaa")
        try signIn(a, "https://home.example")
        try hide(a, ["x"])
        try a.sync(folder, at: start)
        try signIn(a, "https://away.example", identity: "https://home.example#user")
        #expect(hidden(a) == ["x"])
    }

    /// On its own on a server new to it, a device's list starts empty and nothing goes out.
    @Test func aFreshServerStartsEmptyAndSendsNothing() throws {
        let a = kiku("aaaa")
        try signIn(a, "https://one.example")
        try hide(a, ["x"])
        try a.sync(folder, at: start)
        try signIn(a, "https://two.example")
        try a.sync(folder, at: start.addingTimeInterval(60))
        #expect(hidden(a).isEmpty)
        let ids = try file(a).records.map(\.id)
        #expect(ids.count == 1 && ids.allSatisfy { !$0.hasSuffix("@\(try! twoKey(a))") }, "only server one's list is in the file: \(ids)")
    }
    func twoKey(_ device: Device) throws -> String {
        try device.database.reader.read { try SyncServerKey.server(.audiobookshelf, $0) }!
    }

    /// Never-synced blank records aren't sent on any sync now, not only the first: a mark made
    /// later, with no note, still goes out (marks are never blank).
    @Test func aMarkMadeAfterTheFirstSyncStillGoesOut() throws {
        let a = Device(id: "aaaa", app: "kiku", clock: Clock(start), collections: [TableCollection.audioMarks])
        let b = Device(id: "bbbb", app: "kiku", clock: Clock(start), collections: [TableCollection.audioMarks])
        _ = try AudioMarkStore(database: a.database, now: { start }).add(AudioMark(itemId: "s", episodeId: "e", showTitle: "t", episodeTitle: "e",
                                                                                  time: 1, createdAt: start, source: .player))
        try a.sync(folder, at: start)
        _ = try AudioMarkStore(database: a.database, now: { start }).add(AudioMark(itemId: "s", episodeId: "e", showTitle: "t", episodeTitle: "e",
                                                                                  time: 2, createdAt: start, source: .player))
        try a.sync(folder, at: start.addingTimeInterval(60))
        try b.sync(folder, at: start.addingTimeInterval(120))
        let count = try b.database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM audioMark") }
        #expect(count == 2)
    }
}
