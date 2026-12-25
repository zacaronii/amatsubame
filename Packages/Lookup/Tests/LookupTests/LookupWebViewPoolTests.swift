@testable import Lookup
import Foundation
import SwiftUI
import Testing
import WebKit

#if os(macOS)
import AppKit

/// The popup's kept web view, through the real SwiftUI representable in a window: reused, emptied when handed back,
/// never showing another popup's page, and let go when it should be.
@MainActor @Suite(.serialized) struct LookupWebViewPoolTests {
    let pool = LookupWebViewPool.shared

    init() {
        LookupWebViewPool.shared.reset()
        // No display here, so no animation frames: the paint wait answers at once (checked by eye in the apps).
        LookupWebView.Coordinator.afterPaint = "return true"
    }

    func page(_ word: String) -> String {
        LookupPage.document(body: "<div class=\"entry\"><h1>\(word)</h1><p>about \(word)</p></div>", dictionaryStyles: [:])
    }

    /// What the window shows: a popup's page, or none (closed).
    @MainActor final class Popup: ObservableObject {
        @Published var html: String?
        var onStall: (() -> Void)?
    }

    struct Root: View {
        @ObservedObject var popup: Popup
        var body: some View {
            if let html = popup.html {
                LookupWebView(html: html, media: MediaSource { _, _ in nil }, pooled: true, onStall: popup.onStall) { _ in }
            } else {
                Color.clear
            }
        }
    }

    /// A popup in an on-screen window, as LookupPopupView shows it.
    @MainActor final class Host {
        let window: NSWindow
        let popup = Popup()
        init(_ html: String, onStall: (() -> Void)? = nil) {
            window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 420, height: 320), styleMask: [.borderless],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            popup.onStall = onStall
            popup.html = html
            window.contentView = NSHostingView(rootView: Root(popup: popup))
            window.orderFrontRegardless()
            window.contentView?.layoutSubtreeIfNeeded()
        }

        /// Another word in the same popup (a hover, a link): the same view, a new page.
        func show(_ html: String) {
            popup.html = html
            window.contentView?.layoutSubtreeIfNeeded()
        }

        /// The popup closes: its view is dismantled.
        func close() async {
            popup.html = nil
            window.contentView?.layoutSubtreeIfNeeded()
            for _ in 0..<250 where webView != nil { try? await Task.sleep(for: .milliseconds(2)) }
            window.orderOut(nil)
        }

        var webView: WKWebView? { Self.find(in: window.contentView) }

        static func find(in view: NSView?) -> WKWebView? {
            guard let view else { return nil }
            if let web = view as? WKWebView { return web }
            for sub in view.subviews { if let web = find(in: sub) { return web } }
            return nil
        }
    }

    func text(_ webView: WKWebView) async -> String {
        (try? await webView.evaluateJavaScript("document.body ? document.body.innerText : ''") as? String) ?? ""
    }

    /// Waits until `condition` holds; false if it didn't within `seconds`.
    @discardableResult
    func until(_ seconds: Double = 5, _ condition: () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return await condition()
    }

    /// Opens a popup on `word` and waits for it to show its page.
    func open(_ word: String) async throws -> (Host, WKWebView) {
        let host = Host(page(word))
        let webView = try #require(host.webView)
        let shows = await until {
            guard LookupWebView.isShown(webView) else { return false }
            return await text(webView).contains(word)
        }
        #expect(shows, "\(word) shows")
        return (host, webView)
    }

    @Test func theNextPopupReusesTheViewAndShowsOnlyItsOwnPage() async throws {
        let (first, view) = try await open("ALPHA")
        #expect(pool.made == 1)
        await first.close()
        #expect(pool.idle?.webView === view, "kept")
        #expect(!LookupWebView.isShown(view))

        let second = Host(page("BRAVO"))
        let again = try #require(second.webView)
        #expect(again === view, "the same view")
        #expect(pool.made == 1)
        // Until it shows, it's see-through; the moment it shows, it's this popup's page.
        #expect(!LookupWebView.isShown(again), "reused: waits for its own page")
        #expect(await until { LookupWebView.isShown(again) }, "shown")
        let shown = await text(again)
        #expect(shown.contains("BRAVO") && !shown.contains("ALPHA"), "shown: \(shown)")
        await second.close()
    }

    @Test func handedBackItIsEmptiedAndKeepsNothingOfThePopup() async throws {
        let (host, view) = try await open("CHARLIE")
        _ = try? await view.evaluateJavaScript("window.leftOver = 1")
        let delegate = view.navigationDelegate
        await host.close()
        #expect(view.navigationDelegate !== delegate, "not the popup's coordinator")
        #expect(pool.idle?.proxy.target == nil, "the script handler points at no popup")
        let emptied = await until { await text(view).isEmpty }
        #expect(emptied, "nothing of the entry stays")
        let leftOver = try? await view.evaluateJavaScript("typeof window.leftOver") as? String
        #expect(leftOver == "undefined", "no script globals from the last page")
    }

    @Test func aPopupLeftOpenDoesntHoldTheOnlyView() async throws {
        // A search tab's popup stays open off screen: the next popup gets another kept view, which is then kept.
        let (left, leftView) = try await open("DELTA")
        let (next, nextView) = try await open("ECHO")
        #expect(nextView !== leftView && pool.made == 2)
        await next.close()
        #expect(pool.idle?.webView === nextView)
        let (third, thirdView) = try await open("FOXTROT")
        #expect(thirdView === nextView, "reused while the other is still open")
        await third.close()
        await left.close()
        #expect(pool.idle?.webView === nextView, "one kept; the other let go")
    }

    @Test func aWordArrivingWhileItWaitsReplacesThePageAndShowsOnce() async throws {
        // A hover (or a quick second tap) while the reused view still waits: only the newest page shows, once.
        let (first, _) = try await open("GOLF")
        await first.close()
        let host = Host(page("HOTEL"))
        let view = try #require(host.webView)
        host.show(page("INDIA")) // the same view, a newer page while the first still loads
        let latest = try #require(host.webView)
        #expect(latest === view)
        #expect(await until { LookupWebView.isShown(latest) })
        let shown = await text(latest)
        #expect(shown.contains("INDIA") && !shown.contains("HOTEL") && !shown.contains("GOLF"), "shown: \(shown)")
        await host.close()
    }

    @Test func anotherPagesFinishNeverShowsIt() async throws {
        // WebKit usually cancels a replaced page without a finish; if one comes anyway (the blank page the last popup
        // left, finishing late), it mustn't show the view.
        let (first, _) = try await open("JULIETT")
        await first.close()
        let host = Host(page("KILO"))
        let view = try #require(host.webView)
        let coordinator = try #require(view.navigationDelegate as? LookupWebView.Coordinator)
        let elsewhere = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let other = try #require(elsewhere.loadHTMLString(LookupWebViewPool.blank, baseURL: nil))
        coordinator.webView(view, didFinish: other)
        #expect(coordinator.paintWaits == 0 && !LookupWebView.isShown(view), "another page's finish starts nothing")
        #expect(await until { LookupWebView.isShown(view) })
        #expect(coordinator.reveals == 1)
        await host.close()
    }

    @Test func aViewThatStaysUnshownIsSwappedAndNothingLateShowsIt() async throws {
        let before = LookupWebView.Coordinator.stallAfter
        LookupWebView.Coordinator.stallAfter = .milliseconds(1)
        defer { LookupWebView.Coordinator.stallAfter = before }
        let (first, _) = try await open("LIMA")
        await first.close()
        var stalls = 0
        let host = Host(page("MIKE"), onStall: { stalls += 1 })
        let view = try #require(host.webView)
        let coordinator = try #require(view.navigationDelegate as? LookupWebView.Coordinator)
        #expect(await until { stalls > 0 })
        #expect(coordinator.stalled && !coordinator.hiddenUntilLoaded && coordinator.pending == nil, "nothing left to reveal it")
        try await Task.sleep(for: .milliseconds(300))
        #expect(stalls == 1 && coordinator.reveals == 0, "a late finish didn't show it")
        await host.close()
        #expect(pool.idle == nil, "a stalled view isn't kept")
    }

    @Test func releasedEndedOrAbandonedItIsntKeptOrHeld() async throws {
        pool.prepare()
        #expect(pool.idle != nil && pool.made == 1)
        pool.release()
        #expect(pool.idle == nil)

        let (host, _) = try await open("NOVEMBER")
        pool.release() // while a popup has it
        await host.close()
        #expect(pool.idle == nil, "let go when it came back")

        // Its process ends while idle: not taken as a reused view.
        pool.prepare()
        let idle = try #require(pool.idle?.webView)
        idle.navigationDelegate?.webViewWebContentProcessDidTerminate?(idle)
        #expect(pool.idle == nil)

        // A popup whose dismantle never came doesn't hold a view out.
        let coordinator = LookupWebView.Coordinator(onEvent: { _ in })
        _ = pool.take(media: MediaSource { _, _ in nil }, coordinator: coordinator)
        #expect(pool.out.count == 1)
        _ = consume coordinator
        _ = pool.take(media: MediaSource { _, _ in nil }, coordinator: LookupWebView.Coordinator(onEvent: { _ in }))
        #expect(pool.out.count == 1, "the abandoned one was dropped")
    }

    @Test func aProcessEndReloadsThePageWithItsMarks() async throws {
        let (host, view) = try await open("OSCAR")
        let coordinator = try #require(view.navigationDelegate as? LookupWebView.Coordinator)
        coordinator.markedMined = [0]
        coordinator.webViewWebContentProcessDidTerminate(view)
        #expect(coordinator.markedMined.isEmpty || coordinator.latest != nil, "shown again from the latest state")
        let again = await until { await text(view).contains("OSCAR") }
        #expect(again)
        await host.close()
        #expect(pool.idle == nil, "its view isn't kept")
    }
}
#endif
