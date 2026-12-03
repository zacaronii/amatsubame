#if os(macOS)
import AppKit
import Foundation
import Testing
import WebKit

/// Hiku's content script (HikuExtension/Resources/content.js) run in a web view with a stand-in
/// for Safari's `browser` API: Close When the Pointer Leaves closes the page's popup once the
/// pointer has been in it and left, after a moment's grace, and only when the setting is on.
@MainActor @Suite struct PointerExitTests {
    final class Loaded: NSObject, WKNavigationDelegate {
        var done = false
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done = true }
    }

    static let contentScript: String = {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let url = repository.appending(path: "HikuExtension/Resources/content.js")
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }()

    /// A page with the content script, the setting as given, and one word's popup open.
    func page(closeOnPointerExit: Bool) async throws -> WKWebView {
        #expect(!Self.contentScript.isEmpty, "content.js found")
        let html = """
            <html><head><meta charset="utf-8"></head><body style="margin: 0; height: 2000px"><p>猫</p>
            <script>
            window.lookupBridge = { setHover() {}, highlight() {}, clearHighlight() {} };
            window.browser = {
              storage: { local: { get: async () => ({}) }, onChanged: { addListener() {} } },
              runtime: {
                getURL: (path) => 'about:blank#' + path,
                sendMessage: async (message) => message.action === 'pointer'
                  ? { hover: 'off', closeOnPointerExit: \(closeOnPointerExit) }
                  : { found: true, id: 'result', matchLength: 1 },
              },
            };
            </script>
            <script>\(Self.contentScript)</script></body></html>
            """
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let loaded = Loaded()
        view.navigationDelegate = loaded
        view.loadHTMLString(html, baseURL: nil)
        while !loaded.done { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(100))
        _ = try await view.evaluateJavaScript("""
            window.lookupBridgePost({kind: 'tap', text: '猫', offset: 0, rect: {x: 20, y: 20, width: 20, height: 20}}); true
            """)
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await isOpen(view), "the popup opened")
        return view
    }

    /// The popup's host: the content script's last element with the popup's position.
    static let host = "[...document.documentElement.children].find((e) => e.style.position === 'absolute')"

    func isOpen(_ view: WKWebView) async throws -> Bool {
        try await view.evaluateJavaScript("(() => { const h = \(Self.host); return !!h && h.style.display !== 'none'; })()") as? Bool ?? false
    }

    func send(_ view: WKWebView, _ event: String) async throws {
        _ = try await view.evaluateJavaScript("\(Self.host).dispatchEvent(new MouseEvent('\(event)')); true")
    }

    /// Waits (up to 5 s) for the popup to close: on a busy machine the grace timer can fire late.
    func closes(_ view: WKWebView) async throws -> Bool {
        for _ in 0..<100 {
            if try await !isOpen(view) { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    /// Runs `then` in the page `delay` ms after the pointer leaves the popup. The page's own timer
    /// keeps the order against the grace timer however slowly this test's round trips go.
    func leave(_ view: WKWebView, thenAfter delay: Int, _ then: String) async throws {
        _ = try await view.evaluateJavaScript("""
            (() => { const h = \(Self.host); h.dispatchEvent(new MouseEvent('mouseleave'));
              setTimeout(() => { \(then) }, \(delay)); return true; })()
            """)
    }

    /// Moves the pointer on the page itself, well away from the popup.
    func moveOnPage(_ view: WKWebView) async throws {
        _ = try await view.evaluateJavaScript("""
            document.dispatchEvent(new MouseEvent('mousemove', {clientX: 790, clientY: 590, bubbles: true})); true
            """)
    }

    @Test func leavingAfterBeingInsideCloses() async throws {
        let view = try await page(closeOnPointerExit: true)
        try await send(view, "mouseenter")
        try await leave(view, thenAfter: 100, "window.openDuringGrace = \(Self.host).style.display !== 'none';")
        #expect(try await closes(view))
        #expect(try await view.evaluateJavaScript("window.openDuringGrace === true") as? Bool == true, "a moment's grace first")
    }

    @Test func comingBackInTimeKeepsItOpen() async throws {
        let view = try await page(closeOnPointerExit: true)
        try await send(view, "mouseenter")
        try await leave(view, thenAfter: 100, "\(Self.host).dispatchEvent(new MouseEvent('mouseenter'));")
        try await Task.sleep(for: .milliseconds(400))
        #expect(try await isOpen(view))
    }

    /// Moving from the word towards the popup (or anywhere) before entering it doesn't close it.
    @Test func neverInsideStaysOpen() async throws {
        let view = try await page(closeOnPointerExit: true)
        try await moveOnPage(view)
        try await send(view, "mouseleave")
        try await Task.sleep(for: .milliseconds(400))
        #expect(try await isOpen(view))
    }

    /// The page seeing the pointer again while it was in the popup's frame means it left.
    @Test func pageMovementAfterBeingInsideCloses() async throws {
        let view = try await page(closeOnPointerExit: true)
        try await send(view, "mouseenter")
        try await moveOnPage(view)
        #expect(try await closes(view))
    }

    @Test func offByTheSettingStaysOpen() async throws {
        let view = try await page(closeOnPointerExit: false)
        try await send(view, "mouseenter")
        try await send(view, "mouseleave")
        try await moveOnPage(view)
        try await Task.sleep(for: .milliseconds(400))
        #expect(try await isOpen(view))
    }

    /// Another word's popup starts outside again: leaving it before entering doesn't close it.
    @Test func aNewWordStartsOutside() async throws {
        let view = try await page(closeOnPointerExit: true)
        try await send(view, "mouseenter")
        _ = try await view.evaluateJavaScript("""
            window.lookupBridgePost({kind: 'tap', text: '猫', offset: 0, rect: {x: 200, y: 200, width: 20, height: 20}}); true
            """)
        try await Task.sleep(for: .milliseconds(100))
        try await moveOnPage(view)
        try await Task.sleep(for: .milliseconds(400))
        #expect(try await isOpen(view))
    }
}
#endif
