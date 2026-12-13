#if os(macOS)
import AppKit
import Foundation
import Testing
import WebKit
@testable import Lookup

/// Which text TextTapBridge.js sends with a tap. On a web page (the Safari extension sets
/// `lookupBridgePost`) a tap's block is the nearest box that isn't inline, without script,
/// style, noscript or template text; the apps' own pages (the popup, Yomu's books) keep their
/// list of blocks.
@MainActor @Suite struct TapBridgeBlockTests {
    final class Loaded: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var done = false
        var posted: [[String: Any]] = []
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done = true }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let body = message.body as? [String: Any] { posted.append(body) }
        }
    }

    static let body = """
        <div>前の箱</div>
        <div id="t">猫が<script>var hidden = "スクリプト";</script><style>.x{}</style><noscript>ノー</noscript><template>テン</template>食べる<span>魚</span></div>
        <div>後の箱</div>
        """

    /// `webPage`: the bridge as Hiku runs it (messages through `lookupBridgePost`); otherwise
    /// as the apps do (the "lookup" message handler).
    func page(webPage: Bool) async throws -> (WKWebView, Loaded) {
        let loaded = Loaded()
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(loaded, name: "lookup")
        let post = webPage ? "<script>window.posted = []; window.lookupBridgePost = (message) => window.posted.push(message);</script>" : ""
        let html = """
            <html><head><meta charset="utf-8"><style>body { margin: 0; font: 40px/60px sans-serif; }</style></head>
            <body>\(Self.body)\(post)<script>\(LookupPage.tapBridgeScript)</script></body></html>
            """
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 600, height: 400), configuration: configuration)
        view.navigationDelegate = loaded
        view.loadHTMLString(html, baseURL: nil)
        while !loaded.done { try await Task.sleep(for: .milliseconds(20)) }
        return (view, loaded)
    }

    /// Taps the first character of `#t`.
    func tap(_ view: WKWebView) async throws {
        _ = try await view.evaluateJavaScript("""
            (() => { const r = document.createRange(); const t = document.getElementById('t').firstChild;
              r.setStart(t, 0); r.setEnd(t, 1); const b = r.getBoundingClientRect();
              window.lookupBridge.tapAt(b.left + b.width / 2, b.top + b.height / 2); return true; })()
            """)
    }

    @Test func onAWebPageTheTapsOwnBoxIsTheSentence() async throws {
        let (view, _) = try await page(webPage: true)
        try await tap(view)
        let posted = try #require(try await view.evaluateJavaScript("window.posted") as? [[String: Any]])
        #expect(posted.first?["text"] as? String == "猫が食べる魚", "no neighbouring boxes, no script or style text")
        #expect(posted.first?["offset"] as? Int == 0)
        // The highlight counts the same text.
        _ = try await view.evaluateJavaScript("window.lookupBridge.highlight(2, 3); true")
        let marked = try await view.evaluateJavaScript("[...document.querySelectorAll('span.lookup-highlight')].map((s) => s.textContent).join('')") as? String
        #expect(marked == "食べる")
    }

    /// The apps' pages (Yomu's books among them) keep their blocks: a div isn't one.
    @Test func theAppsKeepTheirBlocks() async throws {
        let (view, loaded) = try await page(webPage: false)
        try await tap(view)
        for _ in 0..<50 where loaded.posted.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let text = try #require(loaded.posted.first?["text"] as? String)
        #expect(text.contains("前の箱") && text.contains("後の箱"))
    }

    /// Hiku only takes the user's own pointer: a page's made-up pointer movement looks nothing up.
    @Test func madeUpHoverIsIgnoredWhenTheHostAsks() async throws {
        let (view, _) = try await page(webPage: true)
        let hover = """
            (() => { window.posted = []; const r = document.createRange(); const t = document.getElementById('t').firstChild;
              r.setStart(t, 0); r.setEnd(t, 1); const b = r.getBoundingClientRect();
              document.dispatchEvent(new MouseEvent('mousemove', {clientX: b.left + b.width / 2, clientY: b.top + b.height / 2, bubbles: true}));
              return true; })()
            """
        _ = try await view.evaluateJavaScript("window.lookupBridge.setHover('always'); true")
        _ = try await view.evaluateJavaScript(hover)
        try await Task.sleep(for: .milliseconds(350))
        #expect((try await view.evaluateJavaScript("window.posted") as? [Any])?.count == 1, "without the flag, as the apps' tests drive it")
        _ = try await view.evaluateJavaScript("window.lookupBridgeTrustedEventsOnly = true; true")
        _ = try await view.evaluateJavaScript(hover)
        try await Task.sleep(for: .milliseconds(350))
        #expect((try await view.evaluateJavaScript("window.posted") as? [Any])?.isEmpty == true)
    }

    /// What a tap on the character `index` of `#t`'s first text sends, on a web page with `body`.
    func sentence(_ body: String, character index: Int = 0) async throws -> String? {
        let loaded = Loaded()
        let html = """
            <html><head><meta charset="utf-8"><style>body { margin: 0; font: 40px/60px sans-serif; }</style></head>
            <body>\(body)<script>window.posted = []; window.lookupBridgePost = (message) => window.posted.push(message);</script>
            <script>\(LookupPage.tapBridgeScript)</script></body></html>
            """
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        view.navigationDelegate = loaded
        view.loadHTMLString(html, baseURL: nil)
        while !loaded.done { try await Task.sleep(for: .milliseconds(20)) }
        _ = try await view.evaluateJavaScript("""
            (() => { const r = document.createRange(); const t = document.getElementById('t').firstChild;
              r.setStart(t, \(index)); r.setEnd(t, \(index) + 1); const b = r.getBoundingClientRect();
              window.lookupBridge.tapAt(b.left + b.width / 2, b.top + b.height / 2); return true; })()
            """)
        return (try await view.evaluateJavaScript("window.posted") as? [[String: Any]])?.first?["text"] as? String
    }

    /// Styling makes a floated word, or a word in a flex or grid row, a box of its own; the
    /// sentence still runs on past it.
    @Test func floatedAndFlexWordsStayInTheirSentence() async throws {
        #expect(try await sentence(#"<p><span id="t" style="float:left">食</span>べるのが好き。</p>"#) == "食べるのが好き。")
        #expect(try await sentence(#"<div style="display:flex">私は<b id="t">食</b>べる。</div>"#) == "私は食べる。")
        #expect(try await sentence(#"<p style="display:flex"><span id="t">私は食</span><span>べる。</span></p>"#, character: 2) == "私は食べる。")
        // A real box in a flex row is still its own.
        #expect(try await sentence(#"<div style="display:flex"><div id="t">左の箱</div><div>右の箱</div></div>"#) == "左の箱")
    }
}
#endif
