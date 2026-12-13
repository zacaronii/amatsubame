import Foundation
@testable import Readers
import Testing
import WebKit

/// A book's own scripts don't run in the reader: they could post the reader's messages (turns,
/// links, taps) or reach the internet. The reader's scripts still do everything they did.
@MainActor @Suite struct BookScriptsTests {
    /// A section with its own inline script (posting a turn to the reader's handler) and onload.
    func section() async throws -> (BookWebController, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "book-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <html xmlns="http://www.w3.org/1999/xhtml"><head><title>t</title>
            <script>window.bookScript = 1; window.webkit.messageHandlers.book.postMessage({kind: 'edge', direction: 'next'});</script>
            </head><body onload="window.bookOnload = 1; window.webkit.messageHandlers.book.postMessage({kind: 'edge', direction: 'previous'})">
            <p id="first">今日は天気がいい。散歩に行こう。</p><p id="second">次の段落です。終わり。</p>
            </body></html>
            """.utf8).write(to: folder.appending(path: "s.xhtml"))
        let controller = BookWebController(folder: folder)
        controller.webView.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        return (controller, try #require(BookSchemeHandler.url(chapterId: 1, path: "s.xhtml")))
    }

    func waitUntil(_ condition: () -> Bool, seconds: Double) async throws -> Bool {
        let end = Date.now.addingTimeInterval(seconds)
        while !condition(), Date.now < end { try await Task.sleep(for: .milliseconds(20)) }
        return condition()
    }

    func edges(_ events: [BookWebEvent]) -> [BookWebEvent] {
        events.filter { if case .edge = $0 { true } else { false } }
    }

    @Test func aBooksOwnScriptsDontRunAndTheReadersDo() async throws {
        let (controller, url) = try await section()
        var events: [BookWebEvent] = []
        controller.onEvent = { events.append($0) }
        controller.load(url, settings: ["layout": "paged", "writingMode": "horizontal"], at: "'start'")
        #expect(try await waitUntil({ events.contains(.ready) }, seconds: 10), "the reader opened the section")
        try await Task.sleep(for: .milliseconds(100))

        // The book's script and onload didn't run, and posted nothing.
        let ran = try await controller.webView.evaluateJavaScript("JSON.stringify([window.bookScript ?? null, window.bookOnload ?? null])") as? String
        #expect(ran == "[null,null]")
        #expect(edges(events).isEmpty, "no turn from the book's script")

        // Evaluating works, and the reader's turns: one page, so on is the edge.
        #expect(await controller.evaluate("window.bookReader.pageCount()") as? Int == 1)
        controller.run("window.bookReader.next()")
        #expect(try await waitUntil({ edges(events) == [.edge(forward: true)] }, seconds: 2))
        controller.run("window.bookReader.previous()")
        #expect(try await waitUntil({ edges(events) == [.edge(forward: true), .edge(forward: false)] }, seconds: 2))

        // A tap on a character reaches the lookup bridge.
        _ = try await controller.webView.evaluateJavaScript("""
            (() => { const t = document.getElementById('second').firstChild; const r = document.createRange();
              r.setStart(t, 1); r.setEnd(t, 2); const b = r.getBoundingClientRect();
              document.getElementById('second').dispatchEvent(new MouseEvent('click', {bubbles: true, clientX: b.left + b.width / 2, clientY: b.top + b.height / 2}));
              return true; })()
            """)
        #expect(try await waitUntil({ events.contains { if case let .tap(text, offset, _) = $0 { text.hasPrefix("次の段落") && offset == 1 } else { false } } }, seconds: 2))

        // Highlights are drawn.
        let shown = try await controller.webView.evaluateJavaScript(
            #"window.bookReader.marks.show([{id: 1, xpath: 'id("first")', endXPath: 'id("first")', text: "天気がいい", color: "red"}])"#) as? [Int]
        #expect(shown == [1])
    }
}
