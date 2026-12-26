import Core
import Dictionary
import SwiftUI
import WebKit

/// Messages from the page's tap bridge.
public enum LookupWebEvent: Equatable, Sendable {
    /// A character was tapped: the block's text and the character's UTF-16 offset.
    case tap(text: String, offset: Int)
    /// An internal `?query=` link in a glossary.
    case query(String)
    case audio(index: Int)
    /// The Add to Anki button of a result.
    case mine(index: Int)
    /// A result's Known or Ignore button.
    case wordStatus(index: Int, status: WordStatus)
}

/// Where the popup's dictionary images come from: the local engine, and while linked the host.
struct MediaSource: Sendable {
    let load: @Sendable (_ dictionary: String, _ path: String) async -> Data?

    static func engine(_ engine: DictionaryEngine) -> MediaSource {
        MediaSource { await engine.mediaFile(dictionary: $0, path: $1) }
    }

    static func service(_ service: LookupService) -> MediaSource {
        MediaSource { await service.mediaFile(dictionary: $0, path: $1) }
    }
}

/// Serves `dictmedia://media/<path>?dictionary=<title>` from the dictionaries.
final class DictionaryMediaHandler: NSObject, WKURLSchemeHandler {
    /// Set again each time a kept web view is reused (its configuration's handler can't be swapped).
    var media: MediaSource
    /// Tasks WebKit stopped while their file was being read (the popup moved on or closed):
    /// answering one raises an exception that ends the app. Main thread only, as WebKit calls.
    nonisolated(unsafe) private var stopped = Set<ObjectIdentifier>()
    /// Tasks being answered (each held until then, so its identity can't be reused meanwhile).
    nonisolated(unsafe) private var running = Set<ObjectIdentifier>()

    init(media: MediaSource) {
        self.media = media
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let url = task.request.url
        let components = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        let dictionary = components?.queryItems?.first { $0.name == "dictionary" }?.value ?? ""
        let path = String((components?.path ?? "").dropFirst())
        let media = media
        let taskBox = UncheckedTask(task)
        let id = ObjectIdentifier(task)
        running.insert(id)
        Task { @MainActor in
            let data = await media.load(dictionary, path)
            self.running.remove(id)
            guard self.stopped.remove(id) == nil else { return }
            guard let url, let data else {
                taskBox.task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            let mime = Self.mimeType(path)
            taskBox.task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
            taskBox.task.didReceive(data)
            taskBox.task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        if running.contains(id) { stopped.insert(id) }
    }

    static func mimeType(_ path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "svg": "image/svg+xml"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "avif": "image/avif"
        default: "application/octet-stream"
        }
    }

    /// WKURLSchemeTask isn't Sendable but must be completed on the main thread, which we do.
    struct UncheckedTask: @unchecked Sendable {
        let task: any WKURLSchemeTask
        init(_ task: any WKURLSchemeTask) { self.task = task }
    }
}

/// A WKWebView showing lookup HTML and reporting taps, links and audio buttons.
@MainActor
struct LookupWebView {
    let html: String
    let media: MediaSource
    /// Results mined since the page loaded; their buttons turn into checks without a reload.
    var minedIndices: Set<Int> = []
    /// A lookup count recorded after the page was built (a search left on screen): written into
    /// the first result's chip without a reload.
    var lookupCount: Int?
    /// The popup's page: take the kept web view (LookupWebViewPool) instead of making one, which costs seconds in an
    /// app. Reused, it's hidden until its own first page has loaded, so the last popup's page never shows.
    var pooled = false
    /// The reused web view hasn't shown its page in 2 s: the caller makes a fresh one instead.
    var onStall: (() -> Void)?
    let onEvent: (LookupWebEvent) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onEvent: onEvent) }

    func makeWebView(context: Context) -> WKWebView {
        if pooled {
            let (webView, reused) = LookupWebViewPool.shared.take(media: media, coordinator: context.coordinator)
            context.coordinator.pooled = true
            // Only a view that showed another popup's page waits hidden (a new one has nothing to hide, and its first
            // page takes as long as any new view's).
            context.coordinator.hiddenUntilLoaded = reused
            context.coordinator.onStall = onStall
            return webView
        }
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(DictionaryMediaHandler(media: media), forURLScheme: StructuredContentRenderer.mediaScheme)
        // Through a weak proxy: the content controller keeps its handlers, and a coordinator kept
        // there kept every popup's results and page alive after the popup closed.
        configuration.userContentController.add(WeakScriptMessageHandler(context.coordinator), name: "lookup")
        let webView = Self.styled(WKWebView(frame: .zero, configuration: configuration))
        webView.navigationDelegate = context.coordinator
        return webView
    }

    /// A kept view waiting for its page is see-through (and takes no touches) rather than hidden, so WebKit still
    /// paints it.
    static func setShown(_ webView: WKWebView, _ shown: Bool) {
        #if os(iOS)
        webView.alpha = shown ? 1 : 0
        #else
        webView.alphaValue = shown ? 1 : 0
        #endif
    }

    static func isShown(_ webView: WKWebView) -> Bool {
        #if os(iOS)
        webView.alpha > 0
        #else
        webView.alphaValue > 0
        #endif
    }

    /// The look every lookup web view has: see-through, inspectable.
    static func styled(_ webView: WKWebView) -> WKWebView {
        #if os(iOS)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        // Past the page's ends too: what's behind the popup shows through (Background opacity).
        webView.underPageBackgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .automatic
        #else
        webView.setValue(false, forKey: "drawsBackground")
        #endif
        webView.isInspectable = true
        return webView
    }

    func update(_ webView: WKWebView, context: Context) {
        apply(to: webView, coordinator: context.coordinator)
    }

    /// Shows this page and its marks: on each update, and again from the latest state if WebKit's process ends.
    func apply(to webView: WKWebView, coordinator: Coordinator) {
        coordinator.onEvent = onEvent
        coordinator.latest = self
        if coordinator.loadedHTML != html {
            coordinator.loadedHTML = html
            coordinator.markedMined = []
            coordinator.lookupCount = nil
            coordinator.pending = webView.loadHTMLString(html, baseURL: URL(string: "about:blank"))
            coordinator.watchForStall(webView)
        }
        if let lookupCount, lookupCount != coordinator.lookupCount {
            coordinator.lookupCount = lookupCount
            coordinator.showLookupCount(in: webView)
        }
        let newlyMined = minedIndices.subtracting(coordinator.markedMined)
        guard !newlyMined.isEmpty else { return }
        coordinator.markedMined.formUnion(newlyMined)
        // Before the page finishes loading this is a no-op, but the HTML already has the marks then.
        let selectors = newlyMined.map { ".mine-button[data-index=\"\($0)\"]" }.joined(separator: ",")
        webView.evaluateJavaScript("document.querySelectorAll('\(selectors)').forEach(b => b.classList.add('mined'))")
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var onEvent: (LookupWebEvent) -> Void
        var loadedHTML: String?
        var markedMined: Set<Int> = []
        var lookupCount: Int?
        /// The popup's latest page and marks, shown again if WebKit's process ends.
        var latest: LookupWebView?
        /// From the kept web view (handed back on dismantle, not torn down).
        var pooled = false
        /// Hidden until `pending` (this popup's own first page) has loaded.
        var hiddenUntilLoaded = false
        var pending: WKNavigation?
        var onStall: (() -> Void)?
        private var stallWatch: Task<Void, Never>?
        /// How long the kept view may stay hidden before a fresh one takes its place.
        static var stallAfter: Duration = .seconds(2)
        /// Times this popup's page was shown (once per take; for tests).
        private(set) var reveals = 0
        /// Paint waits started, one per own page finished while waiting (for tests).
        private(set) var paintWaits = 0
        /// The stall fallback ran (for tests).
        private(set) var stalled = false

        init(onEvent: @escaping (LookupWebEvent) -> Void) {
            self.onEvent = onEvent
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let kind = body["kind"] as? String else { return }
            switch kind {
            case "tap":
                if let text = body["text"] as? String, let offset = body["offset"] as? Int {
                    onEvent(.tap(text: text, offset: offset))
                }
            case "query":
                if let query = body["query"] as? String { onEvent(.query(query)) }
            case "audio":
                if let index = body["index"] as? Int { onEvent(.audio(index: index)) }
            case "mine":
                if let index = body["index"] as? Int { onEvent(.mine(index: index)) }
            case "known", "ignored":
                if let index = body["index"] as? Int, let status = WordStatus(rawValue: kind) { onEvent(.wordStatus(index: index, status: status)) }
            default:
                break
            }
        }

        /// Fills in the chip; also run when a load finishes, in case the count came first.
        func showLookupCount(in webView: WKWebView) {
            guard let lookupCount else { return }
            let text = EntryRenderer.lookupCountText(lookupCount)
            webView.evaluateJavaScript("document.querySelectorAll('.lookup-count').forEach(c => c.textContent = '\(text)')")
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // A page this popup didn't load (the blank one the last popup left, or a page replaced by a newer
            // one) never shows it.
            if hiddenUntilLoaded, let pending, navigation === pending {
                paintWaits += 1
                // Loaded isn't painted: shown after the page's second animation frame, if it's still this page. (The
                // view waits see-through, not hidden: WebKit paints and runs animation frames only for a view it
                // counts as visible, and a hidden one could keep the last popup's tiles until it shows.)
                webView.callAsyncJavaScript(Self.afterPaint, arguments: [:], in: nil, in: .page) { [weak self, weak webView] _ in
                    guard let self, let webView, self.hiddenUntilLoaded, self.pending === pending else { return }
                    self.reveal(webView)
                }
            }
            showLookupCount(in: webView)
        }

        /// Answers once the page has been painted (two animation frames). Tests without a display (no animation
        /// frames run) answer at once.
        static var afterPaint = "await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done))); return true"

        private func reveal(_ webView: WKWebView) {
            hiddenUntilLoaded = false
            pending = nil
            stallWatch?.cancel()
            LookupWebView.setShown(webView, true)
            reveals += 1
        }

        /// Once per take: if the kept view is still hidden after 2 s, the caller swaps in a fresh one.
        func watchForStall(_ webView: WKWebView) {
            guard hiddenUntilLoaded, stallWatch == nil else { return }
            stallWatch = Task { [weak self, weak webView] in
                try? await Task.sleep(for: Self.stallAfter)
                guard !Task.isCancelled, let self, self.hiddenUntilLoaded, let webView else { return }
                // Nothing late shows this view any more: a fresh one takes its place.
                self.hiddenUntilLoaded = false
                self.pending = nil
                self.stalled = true
                LookupWebViewPool.shared.discard(webView)
                self.onStall?()
            }
        }

        func stopWatching() {
            stallWatch?.cancel()
            stallWatch = nil
        }

        /// WebKit's process for this view ended: the view isn't kept, and its page loads again from the popup's
        /// latest state (its marks included).
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            if pooled { LookupWebViewPool.shared.discard(webView) }
            loadedHTML = nil
            latest?.apply(to: webView, coordinator: self)
        }

        /// External glossary links open in the system browser, never inside the popup.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.navigationType == .linkActivated, let url = action.request.url else { return .allow }
            #if os(iOS)
            await UIApplication.shared.open(url)
            #else
            NSWorkspace.shared.open(url)
            #endif
            return .cancel
        }
    }
}

extension LookupWebView {
    /// The popup closed: the kept web view goes back, emptied; any other is torn down.
    static func dismantle(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.stopWatching()
        if coordinator.pooled { LookupWebViewPool.shared.giveBack(webView) } else { dismantle(webView) }
    }

    /// Nothing of the popup stays reachable from WebKit.
    static func dismantle(_ webView: WKWebView) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
    }
}

/// Forwards script messages to a handler it doesn't keep alive (WKUserContentController holds its
/// handlers strongly).
final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    /// For the kept web view: pointed at each popup's coordinator in turn.
    override init() {
        super.init()
    }

    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

#if os(iOS)
extension LookupWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateUIView(_ webView: WKWebView, context: Context) { update(webView, context: context) }
    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) { dismantle(webView, coordinator: coordinator) }
}
#else
extension LookupWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateNSView(_ webView: WKWebView, context: Context) { update(webView, context: context) }
    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) { dismantle(webView, coordinator: coordinator) }
}
#endif
