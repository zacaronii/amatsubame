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
        #expect(events == [.processEnded])
    }
}
