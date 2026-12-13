import Core
import Foundation
import JellyfinKit
@testable import Miru
import Testing

/// After replacing the server's subtitle file, the device's copy names the new file, so the
/// next save replaces that one (the old path is gone, or, worse, the name the next upload gets).
@MainActor @Suite struct SubtitleUploadRecordTests {
    func store(serverPath: String?) throws -> LocalSubtitleStore {
        let store = LocalSubtitleStore(database: try AppDatabase.inMemory())
        try store.save(LocalSubtitle(itemId: "E", source: "jellyfin", fileName: "Japanese", format: "srt", data: Data("1".utf8),
                                     savedAt: Date(timeIntervalSince1970: 1_800_000_000), serverIndex: 3, serverPath: serverPath))
        return store
    }

    @Test func aReplacementRecordsTheNewFilesPath() throws {
        let store = try store(serverPath: "/m/ep.ja.srt")
        PlayerEnvironment.recordSubtitleUpload(
            JellyfinSubtitleUpload(itemId: "E", replacedPath: "/m/ep.ja.srt", newPath: "/m/ep.ja.0.srt"), in: store)
        let saved = try #require(try store.subtitle(itemId: "E"))
        #expect(saved.serverPath == "/m/ep.ja.0.srt")
        #expect(saved.uploadedAt != nil)
    }

    /// The new file wasn't seen (both stay on the server): the old one is still there to replace.
    @Test func anUnseenNewFileKeepsTheOldPath() throws {
        let store = try store(serverPath: "/m/ep.ja.srt")
        PlayerEnvironment.recordSubtitleUpload(JellyfinSubtitleUpload(itemId: "E", replacedPath: "/m/ep.ja.srt", newPath: nil), in: store)
        #expect(try store.subtitle(itemId: "E")?.serverPath == "/m/ep.ja.srt")
    }

    /// Another copy was made meanwhile (another track, another path): it isn't renamed.
    @Test func aCopyOfAnotherFileIsLeftAlone() throws {
        let store = try store(serverPath: "/m/ep.ja.hi.srt")
        PlayerEnvironment.recordSubtitleUpload(
            JellyfinSubtitleUpload(itemId: "E", replacedPath: "/m/ep.ja.srt", newPath: "/m/ep.ja.0.srt"), in: store)
        #expect(try store.subtitle(itemId: "E")?.serverPath == "/m/ep.ja.hi.srt")
    }
}
