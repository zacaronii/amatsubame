import Core
import Foundation
@testable import Readers
import Testing
import WebKit

/// WebKit's page process can end (memory pressure, a crash): the page goes blank and nothing
/// answers. A load being waited for fails; a page shown is reported, for the reader to load
/// it again.
@MainActor @Suite struct BookWebProcessTests {
    func controller() throws -> (BookWebController, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "book-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("<html><body><p>本文です。</p></body></html>".utf8).write(to: folder.appending(path: "s.xhtml"))
        let url = try #require(BookSchemeHandler.url(chapterId: 1, path: "s.xhtml"))
        return (BookWebController(folder: folder), url)
    }

    @Test func aLoadBeingWaitedForFails() async throws {
        let (controller, url) = try controller()
        let waiting = Task { await controller.loadAndWait(url) }
        await Task.yield()
        controller.webViewWebContentProcessDidTerminate(controller.webView)
        #expect(await waiting.value == false)
    }

    @Test func aShownPageIsReported() throws {
        let (controller, _) = try controller()
        var events: [BookWebEvent] = []
        controller.onEvent = { events.append($0) }
        controller.webViewWebContentProcessDidTerminate(controller.webView)
        #expect(events == [.processEnded(opening: nil)])
    }

    /// Mid-load (paging back into a section, opening at its end): the place it was to open at
    /// comes with the report, not the last section's.
    @Test func midLoadThePlaceItWasToOpenAtComesAlong() throws {
        let (controller, url) = try controller()
        var events: [BookWebEvent] = []
        controller.onEvent = { events.append($0) }
        controller.load(url, settings: [:], at: "'end'")
        controller.webViewWebContentProcessDidTerminate(controller.webView)
        #expect(events == [.processEnded(opening: "'end'")])
    }

    /// A section that keeps ending the page isn't loaded again and again: the second end within
    /// 30 s stops, with Retry; the facing page likewise; another section, or later, goes on.
    @Test func aSectionThatKeepsEndingItStops() throws {
        let database = try AppDatabase.inMemory()
        let chapter = ReaderChapter(chapterId: 359, volumeId: 359, seriesId: 34, libraryId: 4, pages: 3, title: "1", seriesTitle: "そら")
        let model = BookReaderModel(
            chapter: chapter, nextChapter: nil,
            repository: BookRepository(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)) { _ in Data() },
            settingsStore: BookReaderSettingsStore(database: database), progressStore: ReadingProgressStore(database: database),
            outbox: OutboxStore(database: database), lookup: nil, serverProgress: { _ in throw URLError(.notConnectedToInternet) }, syncNow: {}
        )
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(model.noteProcessEnd(companion: false, now: start))
        #expect(!model.noteProcessEnd(companion: false, now: start.addingTimeInterval(10)), "again within 30 s: stop")
        #expect(model.noteProcessEnd(companion: false, now: start.addingTimeInterval(60)), "later: goes on")
        #expect(model.noteProcessEnd(companion: true, now: start.addingTimeInterval(61)), "the facing page counts its own")
        model.handle(.processEnded(opening: nil))
        model.handle(.processEnded(opening: nil))
        model.handle(.processEnded(opening: nil))
        guard case .failed = model.state else { Issue.record("stopped with a message: \(model.state)"); return }
    }
}
