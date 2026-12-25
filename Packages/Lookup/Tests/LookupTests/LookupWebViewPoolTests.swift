@testable import Lookup
import Foundation
import Testing
import WebKit

/// The popup's kept web view: reused, emptied when handed back, never showing another popup's page, and let go
/// when it should be.
@MainActor @Suite(.serialized) struct LookupWebViewPoolTests {
    let media = MediaSource { _, _ in nil }

    func page(_ word: String) -> String {
        LookupPage.document(body: "<div class=\"entry\"><h1>\(word)</h1><p>about \(word)</p></div>", dictionaryStyles: [:])
    }

    func text(_ webView: WKWebView) async -> String {
        (try? await webView.evaluateJavaScript("document.body ? document.body.innerText : ''") as? String) ?? ""
    }

    /// Waits (at most 5 s) until `condition` holds.
    func until(_ condition: () async -> Bool) async {
        for _ in 0..<500 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// As LookupWebView does for a popup's page.
    func show(_ html: String, in webView: WKWebView, _ coordinator: LookupWebView.Coordinator) {
        coordinator.html = html
        coordinator.pending = webView.loadHTMLString(html, baseURL: URL(string: "about:blank"))
        coordinator.watchForStall(webView)
    }

    /// As LookupWebView takes it. Each test starts with a used view (prepared), so the take is a reuse.
    func take(_ pool: LookupWebViewPool, _ coordinator: LookupWebView.Coordinator) -> WKWebView? {
        if pool.idle == nil && pool.out == nil { pool.prepare() }
        guard let (webView, reused) = pool.take(media: media, coordinator: coordinator) else { return nil }
        coordinator.pooled = true
        coordinator.hiddenUntilLoaded = reused
        return webView
    }

    @Test func theSameViewServesTheNextPopup() async throws {
        let pool = LookupWebViewPool()
        let first = LookupWebView.Coordinator(onEvent: { _ in })
        let view = try #require(take(pool, first))
        #expect(take(pool, LookupWebView.Coordinator(onEvent: { _ in })) == nil, "a second popup at once gets its own")
        pool.giveBack(view)
        let next = try #require(take(pool, LookupWebView.Coordinator(onEvent: { _ in })))
        #expect(next === view)
        #expect(pool.made == 1)
    }

    @Test func handedBackItIsEmptiedAndLetsThePopupGo() async throws {
        let pool = LookupWebViewPool()
        weak var released: LookupWebView.Coordinator?
        var view: WKWebView?
        do {
            let coordinator = LookupWebView.Coordinator(onEvent: { _ in })
            released = coordinator
            let taken = try #require(take(pool, coordinator))
            show(page("蝸牛"), in: taken, coordinator)
            await until { coordinator.reveals == 1 }
            #expect(await text(taken).contains("蝸牛"))
            _ = try? await taken.evaluateJavaScript("window.leftOver = 1")
            coordinator.stopWatching()
            pool.giveBack(taken)
            view = taken
        }
        let kept = try #require(view)
        #expect(released == nil, "the popup's coordinator went with it")
        #expect(kept.isHidden)
        await until { await text(kept).isEmpty }
        #expect(await text(kept).isEmpty, "nothing of the entry stays")
        let leftOver = try? await kept.evaluateJavaScript("typeof window.leftOver") as? String
        #expect(leftOver == "undefined", "no script globals from the last page")
    }

    @Test func itShowsOnlyOnceItsOwnPageHasLoaded() async throws {
        let pool = LookupWebViewPool()
        let first = LookupWebView.Coordinator(onEvent: { _ in })
        let view = try #require(take(pool, first))
        show(page("ALPHA"), in: view, first)
        await until { first.reveals == 1 }
        first.stopWatching()
        pool.giveBack(view) // starts loading the blank page
        let next = LookupWebView.Coordinator(onEvent: { _ in })
        let again = try #require(take(pool, next))
        #expect(again.isHidden)
        show(page("BRAVO"), in: again, next)
        // Every moment it's hidden it may hold anything; the moment it shows, it's this popup's page.
        while again.isHidden {
            try await Task.sleep(for: .milliseconds(2))
        }
        let shown = await text(again)
        #expect(shown.contains("BRAVO") && !shown.contains("ALPHA"), "shown: \(shown)")
        #expect(next.reveals == 1)
    }

    @Test func anotherPagesFinishNeverShowsIt() async throws {
        // WebKit usually cancels a replaced page without a finish; if one comes anyway (the blank page the last popup
        // left, finishing late), it mustn't show the view.
        let pool = LookupWebViewPool()
        let coordinator = LookupWebView.Coordinator(onEvent: { _ in })
        let view = try #require(take(pool, coordinator))
        let elsewhere = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let other = try #require(elsewhere.loadHTMLString(LookupWebViewPool.blank, baseURL: nil))
        show(page("ECHO"), in: view, coordinator)
        coordinator.webView(view, didFinish: other)
        #expect(view.isHidden && coordinator.reveals == 0)
        while view.isHidden { try await Task.sleep(for: .milliseconds(2)) }
        #expect(coordinator.reveals == 1)
        coordinator.stopWatching()
    }

    @Test func aWordArrivingWhileItLoadsReplacesThePageAndShowsOnce() async throws {
        // A hover (or a quick second tap) while the kept view is still hidden: only the newest page shows, once.
        let pool = LookupWebViewPool()
        let coordinator = LookupWebView.Coordinator(onEvent: { _ in })
        let view = try #require(take(pool, coordinator))
        show(page("CHARLIE"), in: view, coordinator)
        show(page("DELTA"), in: view, coordinator)
        while view.isHidden { try await Task.sleep(for: .milliseconds(2)) }
        let shown = await text(view)
        #expect(shown.contains("DELTA") && !shown.contains("CHARLIE"), "shown: \(shown)")
        try await Task.sleep(for: .milliseconds(300))
        #expect(coordinator.reveals == 1, "no second reveal for the replaced page")
    }

    @Test func aViewThatStaysHiddenIsSwappedForAFreshOne() async throws {
        let before = LookupWebView.Coordinator.stallAfter
        LookupWebView.Coordinator.stallAfter = .milliseconds(100)
        defer { LookupWebView.Coordinator.stallAfter = before }
        var stalled = 0
        let coordinator = LookupWebView.Coordinator(onEvent: { _ in })
        coordinator.hiddenUntilLoaded = true
        coordinator.onStall = { stalled += 1 }
        let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        coordinator.pending = nil // a page that never finishes
        coordinator.watchForStall(view)
        coordinator.watchForStall(view) // watched once per take
        await until { stalled > 0 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(stalled == 1)
    }

    @Test func aNewViewIsntHiddenOnlyAReusedOne() async throws {
        let pool = LookupWebViewPool()
        let first = try #require(pool.take(media: media, coordinator: LookupWebView.Coordinator(onEvent: { _ in })))
        #expect(!first.reused && !first.webView.isHidden, "nothing to hide: shown as any new view")
        pool.giveBack(first.webView)
        let second = try #require(pool.take(media: media, coordinator: LookupWebView.Coordinator(onEvent: { _ in })))
        #expect(second.reused && second.webView.isHidden && second.webView === first.webView)
    }

    @Test func releasedOrEndedItIsntKept() async throws {
        let pool = LookupWebViewPool()
        pool.prepare()
        #expect(pool.idle != nil && pool.made == 1)
        pool.release()
        #expect(pool.idle == nil)

        let coordinator = LookupWebView.Coordinator(onEvent: { _ in })
        let view = try #require(take(pool, coordinator))
        pool.release() // while a popup has it
        pool.giveBack(view)
        #expect(pool.idle == nil, "let go when it came back")

        let other = try #require(take(pool, LookupWebView.Coordinator(onEvent: { _ in })))
        pool.discard(other) // its process ended
        pool.giveBack(other)
        #expect(pool.idle == nil)
        #expect(pool.made == 3)
    }
}
