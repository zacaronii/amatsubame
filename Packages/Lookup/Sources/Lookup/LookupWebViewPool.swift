import SwiftUI
import WebKit

/// The popup's web view, kept between popups. A fresh WKWebView takes seconds to show its first page in an app
/// (about 2.5 s on the iOS simulator over a running game) while a kept one loads the next page in milliseconds.
///
/// At most one is kept, and only the popup uses it (`LookupWebView(pooled: true)`); a second popup open at the same
/// time gets a fresh view as before. A reader may `prepare()` it when it opens so even the first popup is quick, and
/// `release()` it when it closes. It goes by itself on a memory warning, when the app goes to the background, and if
/// WebKit's process for it ends. Handed back, it's emptied (a blank page: no script globals, no scroll position,
/// nothing of the last entry) and hidden; the next popup shows it only once its own page has loaded.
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
    private(set) var out: Entry?
    /// How many kept views were made (for tests: a reuse makes none).
    private(set) var made = 0
    static let blank = "<!doctype html><html><head><meta charset=\"utf-8\"></head><body></body></html>"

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
        guard idle == nil, out == nil else { return }
        let entry = make()
        entry.webView.loadHTMLString(Self.blank, baseURL: nil)
        idle = entry
    }

    /// Lets the kept view go: now if it's idle, when it comes back if a popup has it.
    public func release() {
        idle = nil
        out?.discard = true
    }

    /// The kept view for a popup, pointed at its coordinator and media, and whether it showed another popup's page
    /// before (a new one has nothing to hide); nil when another popup has it.
    func take(media: MediaSource, coordinator: LookupWebView.Coordinator) -> (webView: WKWebView, reused: Bool)? {
        guard out == nil else { return nil }
        let reused = idle != nil
        let entry = idle ?? make()
        idle = nil
        entry.media.media = media
        entry.proxy.target = coordinator
        entry.webView.configuration.userContentController.add(entry.proxy, name: "lookup")
        entry.webView.navigationDelegate = coordinator
        out = entry
        entry.webView.isHidden = reused
        return (entry.webView, reused)
    }

    /// The popup closed: its view is emptied, hidden and kept (unless it was let go meanwhile).
    func giveBack(_ webView: WKWebView) {
        guard let entry = out, entry.webView === webView else { return LookupWebView.dismantle(webView) }
        out = nil
        LookupWebView.dismantle(webView) // stops loading, drops the delegate and the script handler
        entry.proxy.target = nil
        webView.isHidden = true
        #if os(iOS)
        webView.scrollView.setContentOffset(.zero, animated: false)
        #endif
        guard !entry.discard else { return }
        webView.loadHTMLString(Self.blank, baseURL: nil)
        idle = entry
    }

    /// Not to be kept: it stalled or its process ended.
    func discard(_ webView: WKWebView) {
        if idle?.webView === webView { idle = nil }
        if out?.webView === webView { out?.discard = true }
    }

    private func make() -> Entry {
        made += 1
        let configuration = WKWebViewConfiguration()
        let media = DictionaryMediaHandler(media: MediaSource { _, _ in nil })
        configuration.setURLSchemeHandler(media, forURLScheme: StructuredContentRenderer.mediaScheme)
        let webView = LookupWebView.styled(WKWebView(frame: .zero, configuration: configuration))
        return Entry(webView: webView, media: media, proxy: WeakScriptMessageHandler())
    }
}
