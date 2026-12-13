import Foundation
@testable import Lookup
import Testing
import WebKit

/// A dictionary image the popup no longer wants (it moved on or closed while the file was
/// read): WebKit stops its task, and answering a stopped task raises an exception that ends
/// the app. The handler leaves it unanswered.
@MainActor @Suite struct DictionaryMediaHandlerTests {
    final class FakeTask: NSObject, WKURLSchemeTask {
        let request = URLRequest(url: URL(string: "dictmedia://media/img/a.png?dictionary=Jitendex")!)
        var calls: [String] = []
        func didReceive(_ response: URLResponse) { calls.append("response") }
        func didReceive(_ data: Data) { calls.append("data") }
        func didFinish() { calls.append("finish") }
        func didFailWithError(_ error: any Error) { calls.append("fail") }
    }

    func handler(delay: Duration) -> DictionaryMediaHandler {
        DictionaryMediaHandler(media: MediaSource { _, _ in
            try? await Task.sleep(for: delay)
            return Data([1, 2, 3])
        })
    }

    /// Waits until the task is answered (at most 5 s).
    func answered(_ task: FakeTask) async throws {
        for _ in 0..<500 where task.calls.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func aStoppedTaskIsntAnswered() async throws {
        let handler = handler(delay: .milliseconds(100))
        let web = WKWebView()
        let task = FakeTask()
        handler.webView(web, start: task)
        handler.webView(web, stop: task)
        // A task started after it is answered: by then the stopped one would have been too.
        let after = FakeTask()
        handler.webView(web, start: after)
        try await answered(after)
        #expect(task.calls.isEmpty)
    }

    @Test func aRunningTaskIsAnswered() async throws {
        let handler = handler(delay: .milliseconds(10))
        let web = WKWebView()
        let task = FakeTask()
        handler.webView(web, start: task)
        try await answered(task)
        #expect(task.calls == ["response", "data", "finish"])
        // A stop after it's done changes nothing for the next one.
        handler.webView(web, stop: task)
        let next = FakeTask()
        handler.webView(web, start: next)
        try await answered(next)
        #expect(next.calls == ["response", "data", "finish"])
    }
}
