import Foundation
@testable import Readers
import Testing

/// Read-along reads a book's text section by section, and keeps it in the book's folder.
@MainActor @Suite struct BookTextCollectorTests {
    /// A section that doesn't load (here its file is missing; in the app the page process can
    /// end) leaves the text incomplete: it isn't kept, so the next match reads it again.
    @Test func aSectionThatFailsIsntCachedForGood() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "books-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var files = TestEpub.files()
        files["OEBPS/text/p2.xhtml"] = nil
        let epub = try TestEpub.zip(files)
        let repository = BookRepository(directory: directory) { _ in epub }

        let first = try await BookTextCollector.runs(chapterId: 7, repository: repository)
        #expect(first.contains { $0.section == 0 })
        #expect(!first.contains { $0.section == 2 }, "the missing section has no text")

        // The section can be read now (a later try).
        let folder = await repository.folder(chapterId: 7)
        try Data(TestEpub.page("名前はまだ無い。").utf8).write(to: folder.appending(path: "OEBPS/text/p2.xhtml"))
        let second = try await BookTextCollector.runs(chapterId: 7, repository: repository)
        #expect(second.contains { $0.section == 2 && $0.text.contains("名前はまだ無い") })
    }

    /// A complete read is kept, and the next one comes from it.
    @Test func aCompleteReadIsCached() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "books-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let epub = try TestEpub.zip(TestEpub.files())
        let repository = BookRepository(directory: directory) { _ in epub }
        let first = try await BookTextCollector.runs(chapterId: 8, repository: repository)
        #expect(first.contains { $0.section == 2 })
        let folder = await repository.folder(chapterId: 8)
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: BookTextCollector.cacheName).path(percentEncoded: false)))
    }

    /// Read-along is told when the text is incomplete, so it doesn't save a match made from it.
    @Test func anIncompleteReadSaysSo() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "books-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var files = TestEpub.files()
        files["OEBPS/text/p2.xhtml"] = nil
        let epub = try TestEpub.zip(files)
        let repository = BookRepository(directory: directory) { _ in epub }
        let first = try await BookTextCollector.text(chapterId: 9, repository: repository)
        #expect(!first.complete)
        #expect(first.runs.contains { $0.section == 0 }, "what could be read is there")
        let folder = await repository.folder(chapterId: 9)
        try Data(TestEpub.page("名前はまだ無い。").utf8).write(to: folder.appending(path: "OEBPS/text/p2.xhtml"))
        #expect(try await BookTextCollector.text(chapterId: 9, repository: repository).complete)
        #expect(try await BookTextCollector.text(chapterId: 9, repository: repository).complete, "and from the cache")
    }
}
