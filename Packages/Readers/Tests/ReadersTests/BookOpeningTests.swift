import Foundation
@testable import Readers
import Testing
import WebKit

/// BookReader.js opening a section: it waits for the section's pictures before laying it out,
/// and what happens meanwhile. A picture is held back by a test image that says it isn't
/// loaded yet and loads only when the test says so.
@MainActor @Suite struct BookOpeningTests {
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
        #expect(try await waitUntilReady({ ready }, seconds: 5))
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
        // Generous: a hidden web view's timers can run late while many tests load pages at once.
        #expect(try await waitUntilReady({ ready }, seconds: 10), "opened without the picture")
        let shown = positions
        try await release(controller)
        #expect(try await waitUntilReady({ positions > shown }, seconds: 5), "laid out again once it arrived")
    }
}
