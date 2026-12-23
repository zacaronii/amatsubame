import Foundation
import Network
@testable import Readers
import Testing
import WebKit

/// BookReader.js opening a section: it waits for the section's pictures before laying it out,
/// and what happens meanwhile. A picture is held back by a test image that says it isn't
/// loaded yet and loads only when the test says so.
@MainActor @Suite(.timeLimit(.minutes(3))) struct BookOpeningTests {
    /// How the last web view was hosted ("window", or why not), named with slow openings.
    static var hosting = ""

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
        Self.hosting = BookTestWindow.host(controller.webView)
        let url = try #require(BookSchemeHandler.url(chapterId: 1, path: "s.xhtml"))
        #expect(await controller.loadAndWait(url))
        return controller
    }

    /// Adds a picture that isn't loaded until `release()`, then opens the section (not awaited).
    func openWithAHeldPicture(_ controller: BookWebController, settings: String) async throws {
        _ = try await controller.webView.evaluateJavaScript("""
            (() => {
              const img = document.createElement('img');
              img.id = 'held';
              Object.defineProperty(img, 'complete', {get: () => false});
              document.body.appendChild(img);
              window.bookReader.open(\(settings), 'start');
              return true;
            })()
            """)
    }

    func release(_ controller: BookWebController) async throws {
        _ = try await controller.webView.evaluateJavaScript("document.getElementById('held').dispatchEvent(new Event('load')); true")
    }

    func waitUntilReady(_ ready: () -> Bool, seconds: Double) async throws -> Bool {
        let end = Date.now.addingTimeInterval(seconds)
        while !ready(), Date.now < end { try await Task.sleep(for: .milliseconds(20)) }
        return ready()
    }

    /// Waits for the section to open. Without the held picture arriving, opening rests on the
    /// page's own timer (`pictureWait`, 1.5 s). A web view in no window has its timers throttled,
    /// even suspended: on CI's slow runners one didn't fire for 45 s, though the page answered
    /// at once when the test called it. The web view is in a window where the tests can have one
    /// (`BookTestWindow`: on macOS); where they can't (the iOS Simulator, a package's tests
    /// having no app), the page is called once a second while it opens, a no-op that keeps its
    /// process running. The open itself still comes only from the reader's own timer. A slow
    /// one is named in the log, to keep "late" apart from "never".
    func waitUntilOpened(_ controller: BookWebController, _ ready: () -> Bool, _ test: String = #function) async throws -> Bool {
        let start = Date.now
        let end = start.addingTimeInterval(45)
        var called = start
        while !ready(), Date.now < end {
            if Self.hosting != "window", Date.now.timeIntervalSince(called) >= 1 {
                called = .now
                _ = try? await controller.webView.evaluateJavaScript("0")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let opened = ready()
        let took = Date.now.timeIntervalSince(start)
        if took > 5 || ProcessInfo.processInfo.environment["BOOK_TESTS_TIMES"] == "1" {
            print("BookOpeningTests.\(test): \(opened ? "opened" : "not opened") after \(String(format: "%.1f", took)) s (\(Self.hosting))")
        }
        return opened
    }

    /// Scrolls to `y` and returns once the page has had the scroll event (the reader takes its
    /// scroll anchor there; WebKit sends it at its next rendering update, which a slow runner can
    /// put after whatever the test does next).
    func scroll(_ controller: BookWebController, to y: Int) async throws {
        _ = try await controller.webView.callAsyncJavaScript("""
            return await new Promise((done) => {
              window.addEventListener('scroll', () => done(true), {once: true});
              window.scrollTo(0, y);
            });
            """, arguments: ["y": y], contentWorld: .page)
    }

    /// A settings change (a bigger font) while the section's pictures load is applied when it
    /// opens; before, the reader failed on the empty page list and the change was lost.
    @Test func aSettingsChangeWhilePicturesLoadIsKept() async throws {
        let controller = try await section()
        var ready = false
        controller.onEvent = { if $0 == .ready { ready = true } }
        try await openWithAHeldPicture(controller, settings: "{layout: 'paged', writingMode: 'horizontal', fontSize: 20}")
        try await Task.sleep(for: .milliseconds(50))
        #expect(!ready, "still waiting for the picture")
        _ = try await controller.webView.evaluateJavaScript("window.bookReader.update({layout: 'paged', writingMode: 'horizontal', fontSize: 40}); true")
        try await release(controller)
        #expect(try await waitUntilReady({ ready }, seconds: 15))
        let size = try await controller.webView.evaluateJavaScript(
            "getComputedStyle(document.documentElement).getPropertyValue('--kb-font-size').trim()") as? String
        #expect(size == "40px")
        let pages = try await controller.webView.evaluateJavaScript("window.bookReader.pageCount()") as? Int ?? 0
        #expect(pages > 1)
    }

    /// A picture that takes long to arrive (one from the internet, or one that never loads)
    /// doesn't keep the section hidden: it opens after a short wait, and is laid out again,
    /// at the same place, once the picture arrives.
    @Test func aSlowPictureDoesntKeepTheSectionHidden() async throws {
        let controller = try await section()
        var ready = false
        var positions = 0
        controller.onEvent = { event in
            if event == .ready { ready = true }
            if case .position = event { positions += 1 }
        }
        try await openWithAHeldPicture(controller, settings: "{layout: 'paged', writingMode: 'horizontal', fontSize: 20}")
        #expect(try await waitUntilOpened(controller, { ready }), "opened without the picture")
        let shown = positions
        try await release(controller)
        #expect(try await waitUntilReady({ positions > shown }, seconds: 15), "laid out again once it arrived")
    }

    /// A section whose text is in <div>s (no paragraph to name), with a picture at its start.
    func divSection(tag: String = "div") async throws -> BookWebController {
        let folder = FileManager.default.temporaryDirectory.appending(path: "book-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lines = (1...80).map { $0 == 40 ? "<\(tag)><span id=\"m\">印</span>第\($0)行の文です。続きの文もあります。</\(tag)>" : "<\(tag)>第\($0)行の文です。続きの文もあります。</\(tag)>" }.joined()
        try Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <html xmlns="http://www.w3.org/1999/xhtml"><head><title>t</title></head><body>\(lines)</body></html>
            """.utf8).write(to: folder.appending(path: "s.xhtml"))
        let controller = BookWebController(folder: folder)
        controller.webView.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        Self.hosting = BookTestWindow.host(controller.webView)
        let url = try #require(BookSchemeHandler.url(chapterId: 1, path: "s.xhtml"))
        #expect(await controller.loadAndWait(url))
        return controller
    }

    /// The held picture, placed at the section's start, arrives 300 points tall.
    func arrive(_ controller: BookWebController) async throws {
        _ = try await controller.webView.evaluateJavaScript("""
            (() => { const img = document.getElementById('held');
              document.body.insertBefore(img, document.body.firstChild);
              img.style.cssText = 'display: block; width: 50px; height: 300px';
              img.dispatchEvent(new Event('load')); return true; })()
            """)
    }

    /// A late picture lays the section out again on the same text, even with nothing but <div>s
    /// to name the place; that report is the page's, not the reader's, so it isn't recorded.
    @Test func aLatePictureKeepsThePlaceInPagedText() async throws {
        let controller = try await divSection()
        var positions: [(characters: Int, relaid: Bool)] = []
        var ready = false
        controller.onEvent = { event in
            if event == .ready { ready = true }
            if case let .position(_, _, _, _, characters, _, _, _, _, relaid) = event { positions.append((characters, relaid)) }
        }
        try await openWithAHeldPicture(controller, settings: "{layout: 'paged', writingMode: 'horizontal', fontSize: 20}")
        #expect(try await waitUntilOpened(controller, { ready }))
        _ = try await controller.webView.evaluateJavaScript("for (let i = 0; i < 4; i++) window.bookReader.next(); true")
        let place = try #require(positions.last).characters
        #expect(place > 0, "turned into the section")
        let count = positions.count
        try await arrive(controller)
        #expect(try await waitUntilReady({ positions.count > count }, seconds: 15), "laid out again")
        // The page shown holds the same character (its new start may be a little before it).
        let shown = try #require(positions.last).characters
        let onePage = positions[1].characters - positions[0].characters
        #expect(shown <= place && place - shown < onePage, "the same text: \(positions)")
        #expect(positions.last?.relaid == true, "the page's own report")
    }

    /// Scrolling: a picture arriving above the place doesn't move the text being read, mid-scroll
    /// (it went back to where the scroll last settled) or settled; and keeping the text in place
    /// isn't recorded as reading.
    @Test(arguments: [("div", true), ("p", true), ("p", false)])
    func aLatePictureKeepsThePlaceWhileScrolling(tag: String, midScroll: Bool) async throws {
        let controller = try await divSection(tag: tag)
        var ready = false
        var recorded = 0
        controller.onEvent = { event in
            if event == .ready { ready = true }
            if case let .position(_, _, _, _, _, _, _, _, _, relaid) = event, !relaid { recorded += 1 }
        }
        try await openWithAHeldPicture(controller, settings: "{layout: 'scroll', writingMode: 'horizontal', fontSize: 20}")
        #expect(try await waitUntilOpened(controller, { ready }))
        // Settled at 300 (its report recorded), then at 600 mid-scroll or settled too: each waited
        // for by its event and report, not a fixed time a slow runner can overrun.
        var settled = recorded
        try await scroll(controller, to: 300)
        #expect(try await waitUntilReady({ recorded > settled }, seconds: 15), "the scroll to 300 settled")
        settled = recorded
        try await scroll(controller, to: 600)
        if !midScroll { #expect(try await waitUntilReady({ recorded > settled }, seconds: 15), "the scroll to 600 settled") }
        let top = { try await controller.webView.evaluateJavaScript("document.getElementById('m').getBoundingClientRect().top") as? Double ?? -1 }
        let scrollY = { try await controller.webView.evaluateJavaScript("window.scrollY") as? Double ?? -1 }
        let before = try await top()
        let scrolledBefore = try await scrollY()
        let reports = recorded
        // WebKit's own scroll anchoring can keep the text in place by itself (it did on macOS 27,
        // so the test passed with the reader's keepScrollAnchor taken out): off, so it checks the reader's.
        _ = try await controller.webView.evaluateJavaScript(
            "document.documentElement.style.overflowAnchor = 'none'; document.body.style.overflowAnchor = 'none'; true")
        try await arrive(controller)
        // The 300 pt picture pushes the text down and the page scrolls on by as much to keep it in
        // place: waited for by that scroll itself. A report wasn't enough: mid-scroll, the scroll
        // to 600's own settle report could come before the picture had moved anything (and a fixed
        // wait a slow runner overran passed without checking anything). Then a moment for
        // anything after it.
        var scrolled = scrolledBefore
        let end = Date.now.addingTimeInterval(15)
        while scrolled - scrolledBefore < 290, Date.now < end {
            try await Task.sleep(for: .milliseconds(20))
            scrolled = try await scrollY()
        }
        #expect(scrolled - scrolledBefore >= 290, "the page scrolled on past the picture: \(scrolledBefore) → \(scrolled)")
        try await Task.sleep(for: .milliseconds(300))
        let after = try await top()
        #expect(abs(after - before) < 2, "moved from \(before) to \(after)")
        if !midScroll { #expect(recorded == reports, "nothing recorded for it \(recorded) \(reports)") }
    }

    /// The last page while a picture is still to come isn't the section's end yet (the picture
    /// can push text onto another page): a last section isn't read until it's in.
    @Test func notAtTheEndWhileAPictureIsToCome() async throws {
        let controller = try await divSection()
        var ends: [(atEnd: Bool, relaid: Bool)] = []
        var ready = false
        controller.onEvent = { event in
            if event == .ready { ready = true }
            if case let .position(_, _, _, _, _, _, _, atEnd, _, relaid) = event { ends.append((atEnd, relaid)) }
        }
        try await openWithAHeldPicture(controller, settings: "{layout: 'paged', writingMode: 'horizontal', fontSize: 20}")
        #expect(try await waitUntilOpened(controller, { ready }))
        _ = try await controller.webView.evaluateJavaScript("""
            (() => { while (window.bookReader.page() < window.bookReader.pageCount() - 1) window.bookReader.next(); return true; })()
            """)
        #expect(ends.last?.atEnd == false, "a picture is still to come")
        try await arrive(controller)
        #expect(try await waitUntilReady({ ends.last?.relaid == true }, seconds: 15))
        _ = try await controller.webView.evaluateJavaScript("""
            (() => { while (window.bookReader.page() < window.bookReader.pageCount() - 1) window.bookReader.next(); return true; })()
            """)
        if ends.last?.relaid == true {
            // Already on the last page: a turn back and on again reports it as the reader's.
            _ = try await controller.webView.evaluateJavaScript("window.bookReader.previous(); window.bookReader.next(); true")
        }
        #expect(ends.last?.atEnd == true && ends.last?.relaid == false, "once it's in, the last page is the end")
    }

    /// A server that takes connections and never answers: a picture from it never arrives.
    final class SilentServer: @unchecked Sendable {
        let listener: NWListener
        var connections: [NWConnection] = []
        init() throws {
            listener = try NWListener(using: .tcp, on: .any)
            listener.newConnectionHandler = { [weak self] connection in
                self?.connections.append(connection)
                connection.start(queue: .main)
            }
        }
        func start() async throws -> UInt16 {
            listener.start(queue: .main)
            let end = Date.now.addingTimeInterval(5)
            while listener.port == nil || listener.port?.rawValue == 0, Date.now < end { try await Task.sleep(for: .milliseconds(20)) }
            return try #require(listener.port?.rawValue)
        }
        deinit { listener.cancel(); connections.forEach { $0.cancel() } }
    }

    /// An ordinary picture (not lazy) that never arrives holds WebKit's "finished loading", which
    /// the reader waited for before opening: the section stayed blank. It opens anyway (a file
    /// name that needs encoding, too: the page names itself that way when it's parsed).
    @Test func aPictureThatNeverArrivesDoesntKeepTheSectionBlank() async throws {
        let server = try SilentServer()
        let port = try await server.start()
        let folder = FileManager.default.temporaryDirectory.appending(path: "book-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <html xmlns="http://www.w3.org/1999/xhtml"><head><title>t</title></head>
            <body><p>本文です。</p><img src="http://127.0.0.1:\(port)/slow.png" alt=""/><p>続きです。</p></body></html>
            """.utf8).write(to: folder.appending(path: "本 1.xhtml"))
        let controller = BookWebController(folder: folder)
        controller.webView.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        Self.hosting = BookTestWindow.host(controller.webView)
        var ready = false
        controller.onEvent = { if $0 == .ready { ready = true } }
        let url = try #require(BookSchemeHandler.url(chapterId: 1, path: "本 1.xhtml"))
        controller.load(url, settings: ["layout": "paged", "writingMode": "horizontal"], at: "'start'")
        #expect(try await waitUntilOpened(controller, { ready }), "opened without the picture")
        withExtendedLifetime(server) {}
    }
}
