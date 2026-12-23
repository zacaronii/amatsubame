@testable import Core
import Foundation
import GRDB
import Testing

/// A new device's settings row at its defaults (saved by Setup, or for a setting kept per device)
/// isn't an edit before its first sync: the settings chosen on the other devices win. Settings
/// actually chosen still go out.
@Suite struct NewDeviceSyncTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "NewDeviceSync-\(UUID().uuidString)")
    let start = Date(timeIntervalSince1970: 1_795_651_200)
    typealias Device = SyncedSettingsTests.Device
    typealias Clock = SyncedSettingsTests.Clock

    func kiku(_ id: String) -> Device {
        Device(id: id, app: "kiku", clock: Clock(start), collections: [TableCollection.listenSettings, TableCollection.kikuHiddenLibraries])
    }
    func miru(_ id: String) -> Device {
        Device(id: id, app: "miru", clock: Clock(start), collections: [TableCollection.playerSettings])
    }
    func audiobookshelf(_ device: Device, _ url: String) throws {
        try device.database.writer.write {
            try $0.execute(sql: "INSERT OR REPLACE INTO serverAccount (kind, baseURL) VALUES ('audiobookshelf', ?)", arguments: [url])
        }
    }

    /// Kiku's Setup saves the playback settings row (defaults) for its library guess: on a new
    /// device that row mustn't replace the settings chosen on the first one.
    @Test func setupDefaultsOnANewDeviceDontReplaceTheSettings() throws {
        let a = kiku("aaaa"), b = kiku("bbbb")
        try audiobookshelf(a, "https://abs.example"); try audiobookshelf(b, "https://abs.example")
        try ListenSettings(skipBackward: 10, skipForward: 45, speed: 1.5).save(a.database)
        try a.sync(folder, at: start)
        try ListenSettings(hiddenLibraries: ["guessed"]).save(b.database)
        try b.sync(folder, at: start.addingTimeInterval(86_400))
        try a.sync(folder, at: start.addingTimeInterval(86_460))
        let onA = ListenSettings.load(a.database), onB = ListenSettings.load(b.database)
        #expect(onB.speed == 1.5 && onB.skipBackward == 10, "the new device takes the first one's settings")
        #expect(onA.speed == 1.5 && onA.skipBackward == 10, "the first device keeps its settings")
    }

    /// Miru saves its whole settings row when a stream quality (kept per device) is picked.
    @Test func aPerDeviceSettingOnANewDeviceDoesntReplaceTheSettings() throws {
        let a = miru("aaaa"), b = miru("bbbb")
        try a.database.writer.write { var s = PlayerSettings(); s.speed = 1.25; s.concealsSubtitles = true; try s.save($0) }
        try a.sync(folder, at: start)
        try b.database.writer.write { var s = PlayerSettings(); s.maxStreamBitrate = 2_000_000; try s.save($0) }
        try b.sync(folder, at: start.addingTimeInterval(60))
        try a.sync(folder, at: start.addingTimeInterval(120))
        let onA = try #require(try a.database.reader.read { try PlayerSettings.fetchOne($0) })
        let onB = try #require(try b.database.reader.read { try PlayerSettings.fetchOne($0) })
        #expect(onA.speed == 1.25 && onA.concealsSubtitles, "the first device keeps its settings")
        #expect(onB.speed == 1.25 && onB.concealsSubtitles, "the new device takes them")
        #expect(onB.maxStreamBitrate == 2_000_000, "the new device keeps its own stream quality")
    }

    /// The reverse: a device with nobody else to sync with still sends its own settings, and a
    /// device that comes later takes them.
    @Test func aDeviceOnItsOwnStillSendsItsSettings() throws {
        let a = kiku("aaaa"), b = kiku("bbbb")
        try audiobookshelf(a, "https://abs.example"); try audiobookshelf(b, "https://abs.example")
        try ListenSettings(skipBackward: 10, speed: 1.5).save(a.database)
        try a.sync(folder, at: start)
        try b.sync(folder, at: start.addingTimeInterval(60))
        #expect(ListenSettings.load(b.database).speed == 1.5)
        #expect(ListenSettings.load(b.database).skipBackward == 10)
        // And a's later change still goes out.
        try ListenSettings(skipBackward: 10, speed: 2).save(a.database)
        try a.sync(folder, at: start.addingTimeInterval(120))
        try b.sync(folder, at: start.addingTimeInterval(180))
        #expect(ListenSettings.load(b.database).speed == 2)
    }

    /// A new device's own change after its first sync is an edit like any other.
    @Test func aNewDevicesLaterChangeGoesOut() throws {
        let a = kiku("aaaa"), b = kiku("bbbb")
        try audiobookshelf(a, "https://abs.example"); try audiobookshelf(b, "https://abs.example")
        try ListenSettings(speed: 1.5).save(a.database)
        try a.sync(folder, at: start)
        try ListenSettings().save(b.database)
        try b.sync(folder, at: start.addingTimeInterval(60))
        var onB = ListenSettings.load(b.database)
        onB.speed = 1.75
        try onB.save(b.database)
        try b.sync(folder, at: start.addingTimeInterval(120))
        try a.sync(folder, at: start.addingTimeInterval(180))
        #expect(ListenSettings.load(a.database).speed == 1.75)
    }

    /// Known limit (docs/shared.md): a new device whose settings were changed and then set back
    /// to the defaults before its first sync can't be told from one never touched, so the other
    /// devices' settings win there too.
    @Test func settingsPutBackToTheDefaultsBeforeTheFirstSyncAreTakenFromTheOthers() throws {
        let a = kiku("aaaa"), b = kiku("bbbb")
        try audiobookshelf(a, "https://abs.example"); try audiobookshelf(b, "https://abs.example")
        try ListenSettings(speed: 1.5).save(a.database)
        try a.sync(folder, at: start)
        try ListenSettings(speed: 2).save(b.database)
        try ListenSettings().save(b.database)    // back to the defaults by hand
        try b.sync(folder, at: start.addingTimeInterval(60))
        try a.sync(folder, at: start.addingTimeInterval(120))
        #expect(ListenSettings.load(b.database).speed == 1.5, "b takes a's settings")
        #expect(ListenSettings.load(a.database).speed == 1.5, "a keeps its own")
    }
}
