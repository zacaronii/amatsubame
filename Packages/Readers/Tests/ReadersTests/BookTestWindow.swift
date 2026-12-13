import Foundation
import WebKit
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Puts a test's book web view in a window, as the reader's is in the app. Outside any window
/// WebKit treats the page as hidden and throttles, even suspends, its timers: on CI's slow
/// runners the reader's 1.5 s picture wait once didn't fire for 45 s.
@MainActor enum BookTestWindow {
    /// Kept for the run: a window let go of takes its web view out of view again.
    private static var windows: [AnyObject] = []

    /// How the web view was hosted ("window" or why not), for the log.
    @discardableResult
    static func host(_ webView: WKWebView) -> String {
        if ProcessInfo.processInfo.environment["BOOK_TESTS_NO_WINDOW"] == "1" { return "no window (asked)" }
        let frame = webView.frame
        #if canImport(UIKit)
        // A package's tests may run without an app: `UIApplication.shared` would trap there.
        guard let app = UIApplication.value(forKey: "sharedApplication") as? UIApplication,
              let scene = app.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return "no window scene" }
        let window = UIWindow(windowScene: scene)
        window.frame = frame
        let host = UIViewController()
        host.view.frame = frame
        host.view.addSubview(webView)
        window.rootViewController = host
        window.isHidden = false
        #else
        // Off screen: the page counts as shown without a window appearing during the run.
        let window = NSWindow(contentRect: frame.offsetBy(dx: -20_000, dy: -20_000), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: CGRect(origin: .zero, size: frame.size))
        window.contentView?.addSubview(webView)
        window.orderFrontRegardless()
        #endif
        windows.append(window)
        return "window"
    }
}
