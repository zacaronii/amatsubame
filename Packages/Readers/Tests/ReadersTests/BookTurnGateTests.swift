import Foundation
@testable import Readers
import Testing
import WebKit

/// Page turns while a section opens: BookReader.js waits for the section's fonts and pictures
/// before it has pages, however long that takes, and a turn meanwhile must not go past the
/// section's edge (it would skip the section, or mark the book read in the last one).
@MainActor @Suite struct BookTurnGateTests {
    func section() async throws -> BookWebController {
        let folder = FileManager.default.temporaryDirectory.appending(path: "book-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let paragraphs = (1...40).map { "<p>第\($0)段落の文です。続きの文もあります。</p>" }.joined()
        try Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <html xmlns="http://www.w3.org/1999/xhtml"><head><title>t</title></head><body>\(paragraphs)</body></html>
            """.utf8).write(to: folder.appending(path: "s.xhtml"))
        let controller = BookWebController(folder: folder)
        controller.webView.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        let url = try #require(BookSchemeHandler.url(chapterId: 1, path: "s.xhtml"))
        #expect(await controller.loadAndWait(url))
        return controller
    }

    func js(_ controller: BookWebController, _ script: String) async throws -> Any? {
        try await controller.webView.evaluateJavaScript(script)
    }

    func waitUntil(_ condition: () -> Bool, seconds: Double) async throws -> Bool {
        let end = Date.now.addingTimeInterval(seconds)
        while !condition(), Date.now < end { try await Task.sleep(for: .milliseconds(20)) }
        return condition()
    }

    @Test func turnsBeforeTheSectionHasPagesAreIgnored() async throws {
        let controller = try await section()
        var events: [BookWebEvent] = []
        controller.onEvent = { events.append($0) }
        // A picture that hasn't arrived holds the section's opening until the test lets it load.
        _ = try await js(controller, """
            (() => {
              const img = document.createElement('img');
              img.id = 'held';
              Object.defineProperty(img, 'complete', {get: () => false});
              document.body.appendChild(img);
              window.bookReader.open({layout: 'paged', writingMode: 'horizontal', section: 3}, 'start');
              return true;
            })()
            """)
        try await Task.sleep(for: .milliseconds(50))
        _ = try await js(controller, "window.bookReader.next(); window.bookReader.previous(); window.bookReader.next(); true")
        try await Task.sleep(for: .milliseconds(100))
        #expect(!events.contains { if case .edge = $0 { true } else { false } }, "no edge before the section has pages")

        _ = try await js(controller, "document.getElementById('held').dispatchEvent(new Event('load')); true")
        #expect(try await waitUntil({ events.contains(.ready) }, seconds: 5))
        #expect(try await js(controller, "window.bookReader.page()") as? Int == 0, "opened where asked, not turned")
        // Once it's shown, a turn back from its first page is the section's edge, and says which section.
        _ = try await js(controller, "window.bookReader.previous(); true")
        #expect(try await waitUntil({ events.contains(.edge(forward: false, section: 3)) }, seconds: 2))
    }

    /// The section being left, while the next one loads in its place, doesn't turn either.
    @Test func aHeldPageDoesntTurn() async throws {
        let controller = try await section()
        var events: [BookWebEvent] = []
        controller.onEvent = { events.append($0) }
        _ = try await js(controller, "window.bookReader.open({layout: 'paged', writingMode: 'horizontal', section: 0}, 'end'); true")
        #expect(try await waitUntil({ events.contains(.ready) }, seconds: 5))
        _ = try await js(controller, "window.bookReader.hold(); window.bookReader.next(); true")
        try await Task.sleep(for: .milliseconds(100))
        #expect(!events.contains { if case .edge = $0 { true } else { false } })
    }

    /// A page replaced while it was still opening: it posts no ready, and a ready from another
    /// section than the one now loading is dropped, so the new section stays "loading".
    @Test func aReplacedPagesLateReadyIsntTheNewSections() async throws {
        let controller = try await section()
        var events: [BookWebEvent] = []
        controller.onEvent = { events.append($0) }
        _ = try await js(controller, """
            (() => {
              const img = document.createElement('img');
              img.id = 'held';
              Object.defineProperty(img, 'complete', {get: () => false});
              document.body.appendChild(img);
              window.bookReader.open({layout: 'paged', writingMode: 'horizontal', section: 3}, 'start');
              return true;
            })()
            """)
        try await Task.sleep(for: .milliseconds(50))
        _ = try await js(controller, "window.bookReader.hold(); document.getElementById('held').dispatchEvent(new Event('load')); true")
        try await Task.sleep(for: .milliseconds(300))
        #expect(!events.contains(.ready), "a held page posts no ready")

        controller.expectedSection = 4
        _ = try await js(controller, "window.webkit.messageHandlers.book.postMessage({kind: 'ready', vertical: false, section: 3}); true")
        try await Task.sleep(for: .milliseconds(100))
        #expect(!events.contains(.ready), "another section's ready")
        _ = try await js(controller, "window.webkit.messageHandlers.book.postMessage({kind: 'ready', vertical: false, section: 4}); true")
        #expect(try await waitUntil({ events.contains(.ready) }, seconds: 2))
    }
}
