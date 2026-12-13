import Foundation
import WebKit

/// Reads a book's text the way the reader shows it: each section is loaded once in a hidden
/// web view with the reader's own scripts, and its runs (`BookReader.js` `wordRuns()`) are
/// kept. Read-along positions then mean the same thing in the reader. Saved in the book's folder.
@MainActor
public enum BookTextCollector {
    static let cacheName = ".read-along-runs-v1.json"

    /// The book's text, and whether every section could be read (`complete`). An incomplete
    /// read isn't kept: a match made from it would miss those sections for good.
    public struct Text: Sendable {
        public var runs: [BookTextRun]
        public var complete: Bool
    }

    public static func runs(chapterId: Int, repository: BookRepository, progress: @escaping @MainActor (Double) -> Void = { _ in }) async throws -> [BookTextRun] {
        try await text(chapterId: chapterId, repository: repository, progress: progress).runs
    }

    public static func text(chapterId: Int, repository: BookRepository, progress: @escaping @MainActor (Double) -> Void = { _ in }) async throws -> Text {
        let book = try await repository.book(chapterId: chapterId)
        let cache = book.folder.appending(path: cacheName)
        if let data = try? Data(contentsOf: cache), let runs = try? JSONDecoder().decode([BookTextRun].self, from: data) {
            return Text(runs: runs, complete: true)
        }
        let controller = BookWebController(folder: book.folder)
        controller.webView.frame = CGRect(x: 0, y: 0, width: 800, height: 1200)
        var runs: [BookTextRun] = []
        var complete = true
        for (section, item) in book.package.spine.enumerated() {
            progress(Double(section) / Double(max(book.package.spine.count, 1)))
            guard let url = BookSchemeHandler.url(chapterId: chapterId, path: item.path) else {
                complete = false
                continue
            }
            // Tried twice: the page process can end under memory pressure.
            var texts = await read(url, with: controller)
            if texts == nil { texts = await read(url, with: controller) }
            guard let texts else {
                complete = false
                continue
            }
            for (run, text) in texts.enumerated() where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                runs.append(BookTextRun(section: section, run: run, text: text))
            }
        }
        progress(1)
        // A section that didn't load leaves the text incomplete: used for this match, but not
        // kept, so the next one reads the book again.
        if complete, let data = try? JSONEncoder().encode(runs) { try? data.write(to: cache, options: .atomic) }
        return Text(runs: runs, complete: complete)
    }

    /// One section's runs, or nil when it didn't load or its scripts didn't answer.
    private static func read(_ url: URL, with controller: BookWebController) async -> [String]? {
        guard await controller.loadAndWait(url) else { return nil }
        return await controller.evaluate("window.bookReader ? window.bookReader.wordRuns() : []") as? [String]
    }
}
