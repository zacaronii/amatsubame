import Core
import Lookup
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// Serves `kavitabook://<chapterId>/<path>` from the unpacked book, so the book's
/// relative links, pictures and stylesheets load as they would from a file; and
/// `kavitabook://fonts/<id>` from the reader's added fonts (an id the library knows, nothing else).
final class BookSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "kavitabook"
    static let fontsHost = "fonts"
    let folder: URL
    let fonts: BookFontLibrary?

    init(folder: URL, fonts: BookFontLibrary? = nil) {
        self.folder = folder.standardizedFileURL
        self.fonts = fonts
    }

    static func fontURL(id: String) -> URL? {
        guard BookFont.isValidID(id) else { return nil }
        return URL(string: "\(scheme)://\(fontsHost)/\(id)")
    }

    static func url(chapterId: Int, path: String) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = String(chapterId)
        components.path = "/" + path
        return components.url
    }

    /// The book path a request or link names (no leading slash). `URLComponents.path` is
    /// already decoded: decoding it again broke names with a literal % ("a%20b.png").
    static func path(of url: URL) -> String {
        String((URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? "").drop(while: { $0 == "/" }))
    }

    /// The file for a request, refusing anything outside the book's folder (and, for a font,
    /// anything but an id the library knows).
    func file(for url: URL) -> URL? {
        if url.host() == Self.fontsHost {
            let components = (URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? "").split(separator: "/", omittingEmptySubsequences: false)
            // Exactly "/<id>": no other parts, nothing percent-encoded into a path.
            guard components.count == 2, components[0].isEmpty, let fonts else { return nil }
            return fonts.file(id: String(components[1]))
        }
        let file = folder.appending(path: Self.path(of: url)).standardizedFileURL
        guard file.path(percentEncoded: false).hasPrefix(folder.path(percentEncoded: false)) else { return nil }
        return file
    }

    static func mimeType(_ file: URL) -> String {
        switch file.pathExtension.lowercased() {
        case "xhtml", "xht": "application/xhtml+xml"
        case "html", "htm": "text/html"
        case "css": "text/css"
        case "svg": "image/svg+xml"
        case "ttf": "font/ttf"
        case "otf": "font/otf"
        case "woff": "font/woff"
        case "woff2": "font/woff2"
        default: UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        }
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let file = file(for: url), let data = try? Data(contentsOf: file) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let mime = Self.mimeType(file)
        let text = mime.hasPrefix("text/") || mime.contains("xml")
        task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: text ? "utf-8" : nil))
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

/// Messages from the book page's scripts.
enum BookWebEvent: Equatable {
    /// The page shown changed: index and count within this section, and the position as Kavita's XPath.
    /// `atEnd`: the section's end is on screen (its last page or spread, or scrolled to its end).
    /// `section`: the spine index the page was loaded as (nil from a page loaded without one).
    /// `relaid`: reported because the page laid itself out again (a late picture), not because
    /// the reader moved: shown, never recorded.
    case position(page: Int, pages: Int, xpath: String, vertical: Bool, characters: Int, sectionCharacters: Int, moved: Bool,
                  atEnd: Bool = false, section: Int? = nil, relaid: Bool = false)
    /// Paging went past the start or end of the section. `section`: the spine index the page was
    /// loaded as (nil from a page loaded without one).
    case edge(forward: Bool, section: Int? = nil)
    /// A turn the page didn't take (its section isn't laid out yet, or it's being replaced): a
    /// section that never gets ready can still be left (`BookReaderModel.leaveStuckSection`).
    case heldTurn(forward: Bool)
    /// A character was tapped: its block's text, the character's offset, and where it is.
    case tap(text: String, offset: Int, rect: CGRect)
    /// A tap that hit no text, in page coordinates.
    case miss(CGPoint)
    /// A horizontal swipe; `right` is the direction the fingers moved.
    case swipe(right: Bool)
    /// The scrolling layout was scrolled by hand (a finger, wheel or key), not by the reader.
    case userScrolled
    /// A touch, key or pointer move on the page (at most every few seconds): someone is reading.
    case input
    /// A link to another part of the book (table of contents pages, notes).
    case link(path: String, fragment: String?)
    case ready
    case failed(String)
    /// WebKit's page process ended (memory pressure, a crash): the page is blank until loaded
    /// again. `opening`: the place a section still loading was to open at (a JS value).
    case processEnded(opening: String?)
}

/// Owns the web view so the model can load sections and call the page's scripts.
@MainActor
final class BookWebController: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    let webView: WKWebView
    var onEvent: (BookWebEvent) -> Void = { _ in }
    /// Settings ▸ Popup ▸ Look Up on Hover as the page's tap bridge names it ("shift", "always",
    /// "off"…), asked as each section loads. The Mac only: there's no pointer to rest elsewhere.
    var hoverLookup: () -> String = { "off" }
    /// The section loading: its settings and place, given to the reader once it has loaded.
    private var pendingOpen: (settings: [String: Any], position: String, url: URL)?
    /// The section the last `load` asked for: a ready from another one (the page it replaces) is dropped.
    var expectedSection: Int?
    /// A load awaited without the reader's layout (read-along reads the text this way).
    private var loading: CheckedContinuation<Bool, Never>?

    init(folder: URL, fonts: BookFontLibrary? = nil) {
        let configuration = WKWebViewConfiguration()
        // A book's own scripts don't run: they could post the reader's messages (turns, links,
        // taps) or reach the internet. The reader's scripts (user scripts, evaluateJavaScript and
        // the listeners they add) still do.
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.setURLSchemeHandler(BookSchemeHandler(folder: folder, fonts: fonts), forURLScheme: BookSchemeHandler.scheme)
        let content = configuration.userContentController
        let style = Self.resource("book", "css")
        // Books rarely set a viewport, and WebKit would then lay them out 980 px wide.
        let injectStyle = "(() => { const head = document.head || document.documentElement; "
            + "document.querySelectorAll('meta[name=viewport]').forEach((m) => m.remove()); "
            + "const v = document.createElement('meta'); v.name = 'viewport'; "
            + "v.content = 'width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no'; head.appendChild(v); "
            + "const s = document.createElement('style'); s.id = 'kb-style'; s.textContent = \(Self.jsString(style)); "
            + "head.appendChild(s); })();"
        // Hidden until BookReader.js has laid out and positioned the section.
        content.addUserScript(WKUserScript(source: "document.documentElement.style.opacity = '0';", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        content.addUserScript(WKUserScript(source: injectStyle, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        content.addUserScript(WKUserScript(source: LookupPage.tapBridgeScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        content.addUserScript(WKUserScript(source: Self.resource("BookReader", "js"), injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        content.add(WeakHandler(self), name: "book")
        content.add(WeakHandler(self), name: "lookup")
        webView.navigationDelegate = self
        webView.isInspectable = true
        #if os(iOS)
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bounces = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            swipe.direction = direction
            swipe.delegate = self
            webView.addGestureRecognizer(swipe)
        }
        #else
        webView.setValue(false, forKey: "drawsBackground")
        #endif
    }

    /// Paged books turn with swipes, so the page itself mustn't scroll under the finger.
    func setScrollEnabled(_ enabled: Bool) {
        #if os(iOS)
        webView.scrollView.isScrollEnabled = enabled
        #endif
    }

    #if os(iOS)
    @objc private func swiped(_ recognizer: UISwipeGestureRecognizer) {
        onEvent(.swipe(right: recognizer.direction == .right))
    }
    #endif

    /// Loads a section and positions it once laid out. `at` is a JS value: 'start', 'end', {xpath}, {fragment}.
    func load(_ url: URL, settings: [String: Any], at position: String) {
        pendingOpen = (settings, position, url)
        expectedSection = settings["section"] as? Int
        // The page being left doesn't turn (or report an edge) while the new one loads.
        run("window.bookReader?.hold()")
        webView.load(URLRequest(url: url))
    }

    /// Loads a section without opening it in the reader; true once it has finished loading.
    func loadAndWait(_ url: URL) async -> Bool {
        loading?.resume(returning: false)
        return await withCheckedContinuation { continuation in
            loading = continuation
            webView.load(URLRequest(url: url))
        }
    }

    private func finishWaiting(_ loaded: Bool) -> Bool {
        guard let loading else { return false }
        self.loading = nil
        loading.resume(returning: loaded)
        return true
    }

    func run(_ script: String) {
        // `void`: some calls return promises, which evaluateJavaScript can't hand back.
        webView.evaluateJavaScript("void (\(script))", completionHandler: nil)
    }

    func evaluate(_ script: String) async -> Any? {
        try? await webView.evaluateJavaScript(script)
    }

    func update(settings: [String: Any]) {
        // Mid-load the page has no reader yet: it opens with these instead.
        if pendingOpen != nil {
            pendingOpen?.settings = settings
            return
        }
        run("window.bookReader?.update(\(Self.json(settings)))")
    }

    func highlight(offset: Int, length: Int) {
        run("window.bookReader?.highlight(\(offset), \(length))")
    }

    func clearHighlight() {
        run("window.bookReader?.clearHighlight()")
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if finishWaiting(true) { return }
        startOpening()
    }

    /// Hands the section loading its settings and place. On the page's 'loaded' (its document is
    /// parsed), so a picture that never arrives (WebKit's didFinish waits for every one) doesn't
    /// keep it blank; didFinish too, in case that message never came.
    private func startOpening() {
        #if os(macOS)
        run("window.lookupBridge?.setHover(\(Self.jsString(hoverLookup())))")
        #endif
        if let open = pendingOpen {
            pendingOpen = nil
            run("window.bookReader?.open(\(Self.json(open.settings)), \(open.position))")
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        if finishWaiting(false) { return }
        if Self.wasReplaced(error) { return }
        failedOpening()
        onEvent(.failed(error.localizedDescription))
    }

    /// A load stopped by the next one (another section asked for meanwhile): not a failure.
    nonisolated static func wasReplaced(_ error: any Error) -> Bool {
        let error = error as NSError
        return error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled
            || error.domain == "WebKitErrorDomain" && error.code == 102   // frame load interrupted
    }

    /// A section that didn't load: the page still showing (held while it loaded) turns again.
    private func failedOpening() {
        pendingOpen = nil
        run("window.bookReader?.hold(false)")
    }

    /// The page's process ended: a load being waited for has failed; a page shown is loaded again
    /// by the reader (it would stay blank, and nothing would answer).
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if finishWaiting(false) { return }
        let opening = pendingOpen?.position
        pendingOpen = nil
        onEvent(.processEnded(opening: opening))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        if finishWaiting(false) { return }
        if Self.wasReplaced(error) { return }
        failedOpening()
        onEvent(.failed(error.localizedDescription))
    }

    /// Links inside the book stay in the reader; web links open in the browser.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if url.scheme == BookSchemeHandler.scheme {
            guard action.navigationType == .linkActivated else { return .allow }
            onEvent(.link(path: BookSchemeHandler.path(of: url), fragment: url.fragment))
            return .cancel
        }
        if action.navigationType == .linkActivated {
            #if os(iOS)
            await UIApplication.shared.open(url)
            #else
            NSWorkspace.shared.open(url)
            #endif
        }
        return .cancel
    }

    // MARK: WKScriptMessageHandler

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let kind = body["kind"] as? String else { return }
        func number(_ key: String) -> Double { (body[key] as? NSNumber)?.doubleValue ?? 0 }
        switch kind {
        case "position":
            onEvent(.position(page: Int(number("page")), pages: Int(number("pages")), xpath: body["xpath"] as? String ?? "",
                              vertical: body["vertical"] as? Bool ?? true, characters: Int(number("characters")),
                              sectionCharacters: Int(number("total")), moved: body["moved"] as? Bool ?? false,
                              atEnd: body["atEnd"] as? Bool ?? false, section: (body["section"] as? NSNumber)?.intValue,
                              relaid: body["relaid"] as? Bool ?? false))
        case "heldTurn":
            onEvent(.heldTurn(forward: body["direction"] as? String == "next"))
        case "edge":
            onEvent(.edge(forward: body["direction"] as? String == "next", section: (body["section"] as? NSNumber)?.intValue))
        case "tap":
            guard let text = body["text"] as? String, let offset = body["offset"] as? Int else { return }
            let rect = body["rect"] as? [String: Any]
            func value(_ key: String) -> Double { (rect?[key] as? NSNumber)?.doubleValue ?? 0 }
            onEvent(.tap(text: text, offset: offset, rect: CGRect(x: value("x"), y: value("y"), width: value("width"), height: value("height"))))
        case "miss":
            onEvent(.miss(CGPoint(x: number("x"), y: number("y"))))
        case "userScroll":
            onEvent(.userScrolled)
        case "input":
            onEvent(.input)
        case "loaded":
            // A load awaited for read-along waits for didFinish (all of the text and pictures).
            // Only the section asked for: a page still loading when another was asked for says
            // 'loaded' too, and isn't the one to open.
            guard loading == nil, let pending = pendingOpen?.url, let page = (body["url"] as? String).flatMap(URL.init(string:)),
                  page.host() == pending.host(), BookSchemeHandler.path(of: page) == BookSchemeHandler.path(of: pending) else { return }
            startOpening()
        case "ready":
            // The page being left can still finish opening before the new one replaces it: its
            // ready is for its own section, not the one now loading.
            if let section = (body["section"] as? NSNumber)?.intValue, let expectedSection, section != expectedSection { return }
            onEvent(.ready)
        default:
            break
        }
    }

    // MARK: Helpers

    nonisolated static func resource(_ name: String, _ ext: String) -> String {
        guard let url = Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Web") else { return "" }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    nonisolated static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }

    nonisolated static func jsString(_ text: String) -> String { json(text) }

    /// WKUserContentController retains its handlers; this breaks the cycle.
    private final class WeakHandler: NSObject, WKScriptMessageHandler {
        weak var target: BookWebController?
        init(_ target: BookWebController) { self.target = target }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            MainActor.assumeIsolated { target?.userContentController(controller, didReceive: message) }
        }
    }
}

/// Hosts the controller's web view in SwiftUI.
struct BookWebView {
    let controller: BookWebController
}

#if os(iOS)
extension BookWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { controller.webView }
    func updateUIView(_ webView: WKWebView, context: Context) {}
}
#else
extension BookWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { controller.webView }
    func updateNSView(_ webView: WKWebView, context: Context) {}
}
#endif

#if os(iOS)
extension BookWebController: UIGestureRecognizerDelegate {
    nonisolated func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                                       shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
#endif
