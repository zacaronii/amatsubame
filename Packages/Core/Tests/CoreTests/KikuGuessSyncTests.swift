@testable import Core
import Foundation
import Testing

/// Kiku Setup's guess at the hidden libraries (`ListenSettings.saveLibraryGuess`): marked unedited,
/// and never written over a list a sync pass applied.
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
        try ListenSettings.saveLibraryGuess(hidden: ids, device.database)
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

    /// A pass that applied the other device's list while Setup was open (the app put away and
    /// back) comes first: the guess doesn't overwrite it, and nothing goes out.
    @Test func theGuessAfterAPassAppliedTheChosenListLeavesIt() throws {
        let a = try kiku("aaaa"), b = try kiku("bbbb")
        var settings = ListenSettings.load(a.database)
        settings.hiddenLibraries = ["picked"]
        try settings.save(a.database)
        try a.sync(folder, at: start)
        try b.sync(folder, at: start.addingTimeInterval(86_400))
        #expect(ListenSettings.load(b.database).hiddenLibraries == ["picked"], "the pass applied a's list")
        #expect(try !ListenSettings.saveLibraryGuess(hidden: ["guessed"], b.database), "the guess isn't written")
        try b.sync(folder, at: start.addingTimeInterval(86_460))
        try a.sync(folder, at: start.addingTimeInterval(86_520))
        #expect(ListenSettings.load(a.database).hiddenLibraries == ["picked"])
        #expect(ListenSettings.load(b.database).hiddenLibraries == ["picked"])
    }

    /// A list cleared on the other device is a choice too: the guess doesn't fill it.
    @Test func theGuessDoesntFillAListClearedElsewhere() throws {
        let a = try kiku("aaaa"), b = try kiku("bbbb")
        var settings = ListenSettings.load(a.database)
        settings.hiddenLibraries = ["picked"]
        try settings.save(a.database)
        try a.sync(folder, at: start)
        settings.hiddenLibraries = []
        try settings.save(a.database)
        try a.sync(folder, at: start.addingTimeInterval(60))
        try b.sync(folder, at: start.addingTimeInterval(86_400))
        #expect(try !ListenSettings.saveLibraryGuess(hidden: ["guessed"], b.database))
        #expect(ListenSettings.load(b.database).hiddenLibraries.isEmpty)
    }

    /// With nothing synced yet, the guess is written (and still not sent: the first test).
    @Test func theGuessIsWrittenWhenNothingSynced() throws {
        let b = try kiku("bbbb")
        #expect(try ListenSettings.saveLibraryGuess(hidden: ["guessed"], b.database))
        #expect(ListenSettings.load(b.database).hiddenLibraries == ["guessed"])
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

    /// A pass that brought only the other device's playback settings (its list was never set)
    /// creates the row here with an empty list: that isn't a list for the server, so the guess
    /// is still written.
    @Test func theGuessIsWrittenAfterAPassThatOnlyBroughtPlaybackSettings() throws {
        let a = try kiku("aaaa"), b = try kiku("bbbb")
        try ListenSettings(skipBackward: 10, speed: 1.5).save(a.database)
        try a.sync(folder, at: start)
        try b.sync(folder, at: start.addingTimeInterval(86_400))
        #expect(ListenSettings.load(b.database).speed == 1.5, "the pass brought a's playback settings")
        #expect(try ListenSettings.saveLibraryGuess(hidden: ["english"], b.database))
        #expect(ListenSettings.load(b.database).hiddenLibraries == ["english"])
    }
}
