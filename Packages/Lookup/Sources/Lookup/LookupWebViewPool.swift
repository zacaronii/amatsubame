import SwiftUI
import WebKit

/// The popup's web view, kept between popups. A fresh WKWebView takes seconds to show its first page in an app
/// (about 2.5 s on the iOS simulator over a running game) while a kept one loads the next page in milliseconds.
///
/// At most one is kept idle, and only the popup uses it (`LookupWebView(pooled: true)`); a second popup open at the
/// same time gets another (new) kept view. A reader may `prepare()` it when it opens so even the first popup is quick, and
/// `release()` it when it closes. It goes by itself on a memory warning, when the app goes to the background, and if
/// WebKit's process for it ends. Handed back, it's emptied (a blank page: no script globals, no scroll position,
/// nothing of the last entry) and made see-through; the next popup shows it only once its own page has loaded and
/// been painted.
@MainActor
public final class LookupWebViewPool {
    public static let shared = LookupWebViewPool()

    /// A kept view with the parts of its configuration that change per popup.
    final class Entry {
        let webView: WKWebView
        let media: DictionaryMediaHandler
        let proxy: WeakScriptMessageHandler
        /// Not kept once it comes back (released while out, or its process ended).
        var discard = false

        init(webView: WKWebView, media: DictionaryMediaHandler, proxy: WeakScriptMessageHandler) {
            self.webView = webView
            self.media = media
            self.proxy = proxy
        }
    }

    private(set) var idle: Entry?
    /// Views popups have now. A popup left open off screen (a search tab, Lines, Marks) keeps its own, and the next
    /// popup gets another kept view: only its first page is slow, and the one that comes back first stays kept.
    private(set) var out: [ObjectIdentifier: Entry] = [:]
    /// How many kept views were made (for tests: a reuse makes none).
    private(set) var made = 0
    static let blank = "<!doctype html><html><head><meta charset=\"utf-8\"></head><body></body></html>"
    /// The idle view's delegate: its WebKit process ending while idle means it isn't kept.
    private lazy var idleWatcher = IdleWatcher { [weak self] webView in self?.discard(webView) }

    init() {
        #if os(iOS)
        for name in [UIApplication.didReceiveMemoryWarningNotification, UIApplication.didEnterBackgroundNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.release() }
            }
        }
        #endif
    }

    /// Makes the kept view ahead of the first popup (and starts its WebKit process).
    public func prepare() {
        guard idle == nil else { return }
        let entry = make()
        entry.webView.navigationDelegate = idleWatcher
        entry.webView.loadHTMLString(Self.blank, baseURL: nil)
        idle = entry
    }

    /// Lets the kept views go: now if idle, when they come back if popups have them.
    public func release() {
        idle = nil
        for entry in out.values { entry.discard = true }
    }

    /// A kept view for a popup, pointed at its coordinator and media, and whether it showed another popup's page
    /// before (a new one has nothing to hide).
    func take(media: MediaSource, coordinator: LookupWebView.Coordinator) -> (webView: WKWebView, reused: Bool) {
        // A popup whose dismantle never came (its coordinator gone) doesn't keep its view out for good.
        out = out.filter { $0.value.proxy.target != nil }
        let reused = idle != nil
        let entry = idle ?? make()
        idle = nil
        entry.media.media = media
        entry.proxy.target = coordinator
        entry.webView.configuration.userContentController.add(entry.proxy, name: "lookup")
        entry.webView.navigationDelegate = coordinator
        out[ObjectIdentifier(entry.webView)] = entry
        LookupWebView.setShown(entry.webView, !reused)
        return (entry.webView, reused)
    }

    /// The popup closed: its view is emptied, hidden and kept (unless it was let go meanwhile, or one is kept already).
    func giveBack(_ webView: WKWebView) {
        guard let entry = out.removeValue(forKey: ObjectIdentifier(webView)) else { return LookupWebView.dismantle(webView) }
        LookupWebView.dismantle(webView) // stops loading, drops the delegate and the script handler
        entry.proxy.target = nil
        LookupWebView.setShown(webView, false)
        #if os(iOS)
        webView.scrollView.setContentOffset(.zero, animated: false)
        #endif
        guard !entry.discard, idle == nil else { return }
        webView.navigationDelegate = idleWatcher
        webView.loadHTMLString(Self.blank, baseURL: nil)
        idle = entry
    }

    /// Not to be kept: it stalled or its process ended.
    func discard(_ webView: WKWebView) {
        if idle?.webView === webView { idle = nil }
        out[ObjectIdentifier(webView)]?.discard = true
    }

    /// For tests: nothing kept, nothing out.
    func reset() {
        idle = nil
        out = [:]
        made = 0
    }

    private func make() -> Entry {
        made += 1
        let configuration = WKWebViewConfiguration()
        let media = DictionaryMediaHandler(media: MediaSource { _, _ in nil })
        configuration.setURLSchemeHandler(media, forURLScheme: StructuredContentRenderer.mediaScheme)
        let webView = LookupWebView.styled(WKWebView(frame: .zero, configuration: configuration))
        return Entry(webView: webView, media: media, proxy: WeakScriptMessageHandler())
    }

    /// Watches an idle kept view for its WebKit process ending.
    final class IdleWatcher: NSObject, WKNavigationDelegate {
        let ended: (WKWebView) -> Void
        init(ended: @escaping (WKWebView) -> Void) { self.ended = ended }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { ended(webView) }
    }
}
