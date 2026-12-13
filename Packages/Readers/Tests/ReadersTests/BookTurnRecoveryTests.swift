import Core
import Foundation
import KavitaKit
import Network
@testable import Readers
import Testing

/// Turning can always go on: after a section that fails to load, and (as a last resort) out of
/// a section that never gets ready. Through the real page: the model, its web view and
/// BookReader.js.
@MainActor @Suite struct BookTurnRecoveryTests {
    /// A reader on the made-up book (sections: 0 text, 1 notes, 2 text), with `change` applied
    /// to its files, opened at its first section.
    func reader(_ change: (inout [String: Data]) -> Void = { _ in }) async throws -> (BookReaderModel, OutboxStore) {
        var files = TestEpub.files()
        change(&files)
        let epub = try TestEpub.zip(files)
        let database = try AppDatabase.inMemory()
        let outbox = OutboxStore(database: database)
        let chapter = ReaderChapter(chapterId: 359, volumeId: 359, seriesId: 34, libraryId: 4, pages: 3, title: "1", seriesTitle: "そら")
        let model = BookReaderModel(
            chapter: chapter, nextChapter: nil,
            repository: BookRepository(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)) { _ in epub },
            settingsStore: BookReaderSettingsStore(database: database), progressStore: ReadingProgressStore(database: database),
            outbox: outbox, lookup: nil, serverProgress: { _ in throw URLError(.notConnectedToInternet) }, syncNow: {}
        )
        await model.load()
        model.web?.webView.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        #expect(try await waitUntil({ !model.isLoadingSection && model.spineIndex == 0 }, seconds: 10), "the first section opened")
        return (model, outbox)
    }

    func waitUntil(_ condition: () -> Bool, seconds: Double) async throws -> Bool {
        let end = Date.now.addingTimeInterval(seconds)
        while !condition(), Date.now < end { try await Task.sleep(for: .milliseconds(20)) }
        return condition()
    }

    /// A section that fails to load (its file is missing) leaves the reader on the page still
    /// showing, able to turn: on from it tries the next section again.
    @Test func afterAFailedLoadTurningGoesOn() async throws {
        let (model, _) = try await reader { $0["OEBPS/text/notes.xhtml"] = nil }
        var failed = false, readies = 0
        let handle = model.web?.onEvent
        model.web?.onEvent = { event in
            if case .failed = event { failed = true }
            if event == .ready { readies += 1 }
            handle?(event)
        }
        model.nextPage()   // a one-page section: on to the notes, which fail
        #expect(try await waitUntil({ failed }, seconds: 5))
        #expect(model.spineIndex == 0 && !model.isLoadingSection, "back on the section showing (\(model.spineIndex))")
        // The notes can be read now; turning on (through the page) opens them.
        let folder = await model.repository.folder(chapterId: 359)
        try Data(TestEpub.page("注").utf8).write(to: folder.appending(path: "OEBPS/text/notes.xhtml"))
        model.nextPage()
        #expect(try await waitUntil({ readies == 1 }, seconds: 5), "turning on tries again, and the notes open")
        #expect(model.spineIndex == 1)
    }

    /// A server that takes connections and never answers: a picture from it never arrives, and
    /// WebKit never finishes loading the section.
    final class SilentServer: @unchecked Sendable {
        let listener: NWListener
        var connections: [NWConnection] = []
        init() throws {
            listener = try NWListener(using: .tcp, on: .any)
            listener.newConnectionHandler = { [weak self] connection in
                self?.connections.append(connection)
                connection.start(queue: .main)
            }
        }
        func start() async throws -> UInt16 {
            listener.start(queue: .main)
            let end = Date.now.addingTimeInterval(5)
            while listener.port == nil || listener.port?.rawValue == 0, Date.now < end { try await Task.sleep(for: .milliseconds(20)) }
            return try #require(listener.port?.rawValue)
        }
        deinit { listener.cancel(); connections.forEach { $0.cancel() } }
    }

    func stuckPage(port: UInt16) -> Data {
        Data(#"<?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml"><body><p>注</p><img src="http://127.0.0.1:\#(port)/slow.png" alt=""/></body></html>"#.utf8)
    }

    /// A section that never gets ready (a picture that never arrives) holds turns, but not for
    /// good: after a while, a turn either way leaves it (a tap or swipe, or a key on the page).
    @Test func aSectionThatNeverGetsReadyCanBeLeft() async throws {
        let server = try SilentServer()
        let port = try await server.start()
        let (model, _) = try await reader { $0["OEBPS/text/notes.xhtml"] = stuckPage(port: port) }
        model.nextPage()
        #expect(try await waitUntil({ model.spineIndex == 1 && model.isLoadingSection }, seconds: 5))
        try await Task.sleep(for: .milliseconds(300))
        model.nextPage()
        #expect(model.spineIndex == 1, "held at first")
        model.loadingSince = .now.addingTimeInterval(-(BookReaderModel.stuckLimit + 1))
        model.nextPage()
        #expect(try await waitUntil({ model.spineIndex == 2 && !model.isLoadingSection }, seconds: 5), "on, past it")

        // Back into it, and out of it again with a key on its page (back, to the first section).
        model.previousPage()
        #expect(try await waitUntil({ model.spineIndex == 1 && model.isLoadingSection }, seconds: 5))
        try await Task.sleep(for: .milliseconds(300))
        model.loadingSince = .now.addingTimeInterval(-(BookReaderModel.stuckLimit + 1))
        model.web?.run("window.bookReader?.previous()")
        #expect(try await waitUntil({ model.spineIndex == 0 && !model.isLoadingSection }, seconds: 5), "back, past it")
        withExtendedLifetime(server) {}
    }

    /// Leaving a last section that never got ready doesn't mark the book read, or record it.
    @Test func leavingAStuckLastSectionMarksNothing() async throws {
        let server = try SilentServer()
        let port = try await server.start()
        let (model, outbox) = try await reader { $0["OEBPS/text/p2.xhtml"] = stuckPage(port: port) }
        model.open(section: 2, at: .start)
        #expect(try await waitUntil({ model.spineIndex == 2 && model.isLoadingSection }, seconds: 5))
        model.loadingSince = .now.addingTimeInterval(-(BookReaderModel.stuckLimit + 1))
        model.nextPage()
        #expect(model.spineIndex == 2 && !model.reachedEnd)
        model.flushProgress()
        #expect(try outbox.jobs(states: [.pending]).compactMap { try $0.decodePayload(KavitaProgressPayload.self).pageNum }.allSatisfy { $0 < 2 })
        withExtendedLifetime(server) {}
    }
}
