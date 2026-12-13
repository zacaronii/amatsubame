#if os(macOS)
import AppKit
import Foundation
import Testing
import WebKit

/// The extension's scripts (HikuExtension/Resources) run in a web view as Safari runs them: in
/// their own content world, apart from the page's scripts, with a stand-in `browser` API. The
/// page's checks run in the page's world, so they see only what a site could.
@MainActor @Suite struct ExtensionScriptTests {
    static let resources = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../../../../HikuExtension/Resources").standardized
    static func script(_ name: String) throws -> String {
        let folder = name == "TextTapBridge.js"
            ? resources.appending(path: "../../Packages/Lookup/Sources/Lookup/Web").standardized : resources
        return try String(contentsOf: folder.appending(path: name), encoding: .utf8)
    }

    final class Loaded: NSObject, WKNavigationDelegate {
        var done = false
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done = true }
    }

    let world = WKContentWorld.world(name: "hiku-extension")

    /// The stand-in `browser`: messages go to `window.sent`; `answers` (a JS object literal by
    /// action) gives the replies; `storage.session` keeps its values in `window.stored`.
    static func stub(answers: String, stored: String = "{}") -> String {
        """
        window.sent = [];
        window.stored = \(stored);
        const answers = \(answers);
        const area = (values) => ({
          get: async (keys) => { const out = {}; for (const key of [].concat(keys ?? Object.keys(values))) if (key in values) out[key] = values[key]; return out; },
          set: async (items) => { Object.assign(values, JSON.parse(JSON.stringify(items))); },
        });
        window.browser = {
          storage: {local: area({}), session: area(window.stored), onChanged: {addListener() {}}},
          runtime: {
            sendMessage: async (message) => { window.sent.push(message); const answer = answers[message.action]; return typeof answer === 'function' ? answer(message) : answer ?? {}; },
            sendNativeMessage: async (id, message) => { window.sent.push(message); const answer = answers[message.action]; return typeof answer === 'function' ? answer(message) : answer ?? {}; },
            getURL: (path) => 'about:blank',
            onMessage: {addListener(listener) { window.listener = listener; }},
          },
        };
        """
    }

    /// A page with `body`, and the extension's `scripts` in their own world. The view is in a
    /// window, so it lays out and draws as on screen.
    func page(_ body: String, scripts: [String], answers: String, stored: String = "{}") async throws -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let controller = configuration.userContentController
        controller.addUserScript(WKUserScript(source: Self.stub(answers: answers, stored: stored), injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true, in: world))
        for name in scripts {
            controller.addUserScript(WKUserScript(source: try Self.script(name), injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world))
        }
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 600, height: 400), configuration: configuration)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        window.orderBack(nil)
        let loaded = Loaded()
        view.navigationDelegate = loaded
        view.loadHTMLString("""
            <html><head><meta charset="utf-8"><style>body { margin: 0; font: 40px/60px sans-serif; background: #fff; }</style></head>
            <body>\(body)</body></html>
            """, baseURL: URL(string: "https://example.test/"))
        while !loaded.done { try await Task.sleep(for: .milliseconds(20)) }
        return view
    }

    func extensionValue(_ view: WKWebView, _ body: String) async throws -> Any? {
        try await view.callAsyncJavaScript(body, contentWorld: world)
    }

    func pageValue(_ view: WKWebView, _ body: String) async throws -> Any? {
        try await view.callAsyncJavaScript(body, contentWorld: .page)
    }

    // MARK: Word marks

    /// The page can't read the word marks (which words are in the deck, which are known): the
    /// lines are out of its reach and the accent isn't left on its root element. They're still
    /// drawn.
    @Test func wordMarksAreOutOfThePagesReach() async throws {
        let view = try await page("<p id=\"p\" style=\"margin: 20px\">猫が食べる</p>", scripts: ["marks.js"], answers: """
            {marks: (message) => ({marks: message.texts.map(() => [[0, 1, 'km-new']]), accent: '#00ff00'})}
            """)
        var asked = false
        for _ in 0..<100 where !asked {
            asked = try await extensionValue(view, "return window.sent.some((m) => m.action === 'marks')") as? Bool == true
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(asked)
        try await Task.sleep(for: .milliseconds(300))
        let visibleLines = try await pageValue(view, """
            return [...document.querySelectorAll('*')].filter((e) => e.style.borderBottomWidth).length
            """) as? Int
        #expect(visibleLines == 0, "no line the page can find")
        let accent = try await pageValue(view, "return getComputedStyle(document.documentElement).getPropertyValue('--hiku-accent')") as? String
        #expect(accent?.isEmpty == true)
        // Drawn: green under the word.
        let image = try await view.takeSnapshot(configuration: nil)
        #expect(Self.hasGreen(image), "the mark is still drawn")
    }

    /// A site's rules for every div (margins, padding) don't move the lines off their words.
    @Test func sitesStylesDontMoveTheMarks() async throws {
        let view = try await page("""
            <style>div { margin: 100px !important; padding: 100px !important; }</style>
            <p id="p" style="margin: 20px">猫が食べる</p>
            """, scripts: ["marks.js"], answers: """
            {marks: (message) => ({marks: message.texts.map(() => [[0, 1, 'km-new']]), accent: '#00ff00'})}
            """)
        try await Task.sleep(for: .milliseconds(800))
        let word = try #require(try await pageValue(view, """
            const r = document.createRange(); const t = document.getElementById('p').firstChild;
            r.setStart(t, 0); r.setEnd(t, 1); const b = r.getBoundingClientRect(); return [b.left, b.top, b.right, b.bottom]
            """) as? [Double])
        let image = try await view.takeSnapshot(configuration: nil)
        #expect(Self.hasGreen(image, in: CGRect(x: word[0] - 4, y: word[1], width: word[2] - word[0] + 8, height: word[3] - word[1] + 6),
                              viewSize: view.frame.size), "the line is under the word")
    }

    /// Whether there's green within `rect` (page points, top-left origin).
    static func hasGreen(_ image: NSImage, in rect: CGRect, viewSize: CGSize) -> Bool {
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else { return false }
        let scale = Double(bitmap.pixelsWide) / viewSize.width
        for x in Int(rect.minX * scale)..<Int(rect.maxX * scale) {
            for y in Int(rect.minY * scale)..<Int(rect.maxY * scale) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.greenComponent > 0.8 && color.redComponent < 0.3 && color.blueComponent < 0.3 { return true }
            }
        }
        return false
    }

    static func hasGreen(_ image: NSImage) -> Bool {
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else { return false }
        for x in stride(from: 0, to: bitmap.pixelsWide, by: 1) {
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 1) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.greenComponent > 0.8 && color.redComponent < 0.3 && color.blueComponent < 0.3 { return true }
            }
        }
        return false
    }

    // MARK: Taps

    /// A page's made-up taps and pointer movement look nothing up (they'd fill the lookup
    /// history); only the user's own count (HikuUITests taps for real).
    @Test func madeUpTapsLookNothingUp() async throws {
        let view = try await page("<p id=\"p\" style=\"margin: 20px\">猫が食べる</p>", scripts: ["TextTapBridge.js", "content.js"],
                                  answers: "{pointer: {hover: 'shift'}, lookup: {found: false}}")
        try await Task.sleep(for: .milliseconds(200))
        _ = try await pageValue(view, """
            const r = document.createRange(); const t = document.getElementById('p').firstChild;
            r.setStart(t, 0); r.setEnd(t, 1); const b = r.getBoundingClientRect();
            const at = {clientX: b.left + b.width / 2, clientY: b.top + b.height / 2, bubbles: true, isPrimary: true, pointerId: 1};
            t.parentElement.dispatchEvent(new PointerEvent('pointerdown', at));
            t.parentElement.dispatchEvent(new PointerEvent('pointerup', at));
            document.dispatchEvent(new MouseEvent('mousemove', {...at, shiftKey: true}));
            return true
            """)
        try await Task.sleep(for: .milliseconds(400))
        let lookups = try await extensionValue(view, "return window.sent.filter((m) => m.action === 'lookup').length") as? Int
        #expect(lookups == 0)
    }

    /// Clicks the page with the mouse, as the user would (trusted events), at a point in the page.
    func click(_ view: WKWebView, x: Double, y: Double) throws {
        let window = try #require(view.window)
        let point = NSPoint(x: x, y: view.frame.height - y)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
    }

    /// With a popup open, a tap on a link only closes it, even when the site clicks the link
    /// itself as the tap ends (its made-up click comes before the real one).
    @Test func aTapThatClosesThePopupNeverFollowsTheLink() async throws {
        let view = try await page("""
            <p style="margin: 20px">猫が食べる</p><p style="margin: 20px"><a id="l" href="#followed">リンク</a></p>
            <script>document.getElementById('l').addEventListener('pointerup', (e) => e.currentTarget.click());</script>
            """, scripts: ["TextTapBridge.js", "content.js"], answers: "{pointer: {hover: 'off'}, lookup: {id: 'A', found: true, matchLength: 1}}")
        try await Task.sleep(for: .milliseconds(200))
        _ = try await extensionValue(view, """
            window.lookupBridgePost({kind: 'tap', text: '猫', offset: 0, rect: {x: 400, y: 300, width: 20, height: 20}}); return true
            """)
        try await Task.sleep(for: .milliseconds(200))
        let box = try #require(try await pageValue(view, """
            const b = document.getElementById('l').getBoundingClientRect(); return [b.left + b.width / 2, b.top + b.height / 2]
            """) as? [Double])
        try click(view, x: box[0], y: box[1])
        try await Task.sleep(for: .milliseconds(400))
        let closed = try await pageValue(view, """
            return [...document.documentElement.children].some((e) => e.style.position === 'absolute' && e.style.display === 'none')
            """) as? Bool
        #expect(closed == true, "the tap closed the popup")
        #expect(try await pageValue(view, "return location.hash") as? String == "", "and didn't follow the link")
    }

    // MARK: Popup documents

    /// Safari unloads the background page between messages: a popup document it kept is still
    /// there for Back once it's loaded again.
    @Test func popupDocumentsOutliveTheBackgroundPage() async throws {
        let answers = "{lookup: {id: 'A', found: true, html: '<p>first</p>'}}"
        let first = try await page("", scripts: ["background.js"], answers: answers)
        let kept = try await extensionValue(first, """
            await window.listener({action: 'lookup', text: '猫', offset: 0});
            return (await window.listener({action: 'popupDocument', id: 'A'})).html
            """) as? String
        #expect(kept == "<p>first</p>")
        try await Task.sleep(for: .milliseconds(100))
        let stored = try #require(try await extensionValue(first, "return JSON.stringify(window.stored)") as? String)
        // Loaded again: memory is gone, the session storage stays.
        let again = try await page("", scripts: ["background.js"], answers: answers, stored: stored)
        let html = try await extensionValue(again, "return (await window.listener({action: 'popupDocument', id: 'A'})).html") as? String
        #expect(html == "<p>first</p>")
    }
}
#endif
