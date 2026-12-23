@testable import Core
import Foundation
import Testing

/// Kiku Setup's guess at the hidden libraries is marked unedited (`RecordSync.markUnedited`).
@Suite struct KikuGuessSyncTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "KikuGuess-\(UUID().uuidString)")
    let start = Date(timeIntervalSince1970: 1_795_651_200)
    typealias Device = SyncedSettingsTests.Device
    typealias Clock = SyncedSettingsTests.Clock

    func kiku(_ id: String) throws -> Device {
        let device = Device(id: id, app: "kiku", clock: Clock(start), collections: [TableCollection.listenSettings, TableCollection.kikuHiddenLibraries])
        try AccountStore(database: device.database).save(ServerAccount(kind: .audiobookshelf, baseURL: URL(string: "https://abs.example")!, username: "user"))
        return device
    }
    func guess(_ device: Device, _ ids: [String]) throws {
        var settings = ListenSettings.load(device.database)
        settings.hiddenLibraries = ids
        try settings.save(device.database)
        try RecordSync.markUnedited(TableCollection.kikuHiddenLibraries, in: device.database)
    }

    /// A new device's guess doesn't replace the list chosen on the first one.
    @Test func theGuessOnANewDeviceDoesntReplaceTheChosenList() throws {
        let a = try kiku("aaaa"), b = try kiku("bbbb")
        var settings = ListenSettings.load(a.database)
        settings.hiddenLibraries = ["picked"]
        try settings.save(a.database)
        try a.sync(folder, at: start)
        try guess(b, ["guessed"])
        try b.sync(folder, at: start.addingTimeInterval(86_400))
        try a.sync(folder, at: start.addingTimeInterval(86_460))
        #expect(ListenSettings.load(a.database).hiddenLibraries == ["picked"])
        #expect(ListenSettings.load(b.database).hiddenLibraries == ["picked"])
    }

    /// Changed by hand after the guess, the list is an edit and goes out.
    @Test func aChoiceAfterTheGuessGoesOut() throws {
        let a = try kiku("aaaa"), b = try kiku("bbbb")
        try guess(a, ["guessed"])
        try a.sync(folder, at: start)
        var settings = ListenSettings.load(a.database)
        settings.hiddenLibraries = ["guessed", "chosen"]
        try settings.save(a.database)
        try a.sync(folder, at: start.addingTimeInterval(60))
        try b.sync(folder, at: start.addingTimeInterval(120))
        #expect(ListenSettings.load(b.database).hiddenLibraries == ["guessed", "chosen"])
    }
}
