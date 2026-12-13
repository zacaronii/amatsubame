import Core
import CoreGraphics
import CoreTestSupport
import Foundation
import ImageIO
import KavitaKit
@testable import Readers
import Synchronization
import Testing
import UniformTypeIdentifiers

@Suite struct SpreadLayoutTests {
    @Test func singlePagesWithoutSpreads() {
        #expect(SpreadLayout.slots(pageCount: 3, widePages: [], spreads: false, coverAlone: true) == [[0], [1], [2]])
    }

    @Test func coverAloneThenPairs() {
        #expect(SpreadLayout.slots(pageCount: 6, widePages: [], spreads: true, coverAlone: true) == [[0], [1, 2], [3, 4], [5]])
    }

    @Test func pairsFromFirstPageWhenCoverNotAlone() {
        #expect(SpreadLayout.slots(pageCount: 5, widePages: [], spreads: true, coverAlone: false) == [[0, 1], [2, 3], [4]])
    }

    @Test func widePagesStandAloneAndBreakPairs() {
        // Page 4 is a scanned two-page spread: 3 can't pair across it.
        #expect(SpreadLayout.slots(pageCount: 8, widePages: [4], spreads: true, coverAlone: true)
            == [[0], [1, 2], [3], [4], [5, 6], [7]])
    }

    @Test func emptyChapter() {
        #expect(SpreadLayout.slots(pageCount: 0, widePages: [], spreads: true, coverAlone: true).isEmpty)
    }

    @Test func slotLookup() {
        let slots = SpreadLayout.slots(pageCount: 6, widePages: [], spreads: true, coverAlone: true)
        #expect(SpreadLayout.slotIndex(containing: 0, in: slots) == 0)
        #expect(SpreadLayout.slotIndex(containing: 2, in: slots) == 1)
        #expect(SpreadLayout.slotIndex(containing: 5, in: slots) == 3)
        #expect(SpreadLayout.slotIndex(containing: 99, in: slots) == 3)
    }
}

@Suite struct ProgressSyncPolicyTests {
    let t = Date(timeIntervalSince1970: 1_800_000_000)

    func local(_ page: Int, at date: Date) -> LocalReadingProgress {
        LocalReadingProgress(chapterId: 1, seriesId: 1, volumeId: 1, libraryId: 1, page: page, pages: 20, updatedAt: date)
    }

    func server(_ pageNum: Int, at date: Date?) -> KavitaServerProgress {
        KavitaServerProgress(chapterId: 1, pageNum: pageNum, lastModifiedUtc: date)
    }

    @Test func pageNumMatchesKavitaSemantics() {
        #expect(ProgressSyncPolicy.pageNum(forPage: 0, pages: 20) == 0)
        #expect(ProgressSyncPolicy.pageNum(forPage: 5, pages: 20) == 5)
        #expect(ProgressSyncPolicy.pageNum(forPage: 18, pages: 20) == 18)
        #expect(ProgressSyncPolicy.pageNum(forPage: 19, pages: 20) == 20, "last page marks the chapter read")
    }

    @Test func newerProgressWins() {
        #expect(ProgressSyncPolicy.startPage(local: local(3, at: t), server: server(9, at: t + 60), pages: 20) == 9)
        #expect(ProgressSyncPolicy.startPage(local: local(12, at: t + 60), server: server(9, at: t), pages: 20) == 12)
    }

    @Test func eitherSideAlone() {
        #expect(ProgressSyncPolicy.startPage(local: local(4, at: t), server: nil, pages: 20) == 4)
        #expect(ProgressSyncPolicy.startPage(local: nil, server: server(7, at: t), pages: 20) == 7)
        #expect(ProgressSyncPolicy.startPage(local: nil, server: server(0, at: nil), pages: 20) == 0)
        #expect(ProgressSyncPolicy.startPage(local: local(4, at: t), server: server(0, at: nil), pages: 20) == 4)
    }

    @Test func finishedChapterStartsOver() {
        #expect(ProgressSyncPolicy.startPage(local: nil, server: server(20, at: t), pages: 20) == 0)
        #expect(ProgressSyncPolicy.startPage(local: local(19, at: t), server: nil, pages: 20) == 0)
    }
}

@Suite @MainActor struct ReadingProgressRecorderTests {
    let database: AppDatabase
    let outbox: OutboxStore
    let progress: ReadingProgressStore
    let chapter = ReaderChapter(chapterId: 206, volumeId: 206, seriesId: 4, libraryId: 1, pages: 10, title: "Volume 1", seriesTitle: "The Lantern Keeper")

    init() throws {
        database = try AppDatabase.inMemory()
        outbox = OutboxStore(database: database)
        progress = ReadingProgressStore(database: database)
    }

    func recorder(debounce: Duration = .seconds(60), syncs: @escaping @MainActor () -> Void = {}) -> ReadingProgressRecorder {
        ReadingProgressRecorder(chapter: chapter, progressStore: progress, outbox: outbox, syncNow: syncs, debounce: debounce)
    }

    func queuedPayloads() throws -> [KavitaProgressPayload] {
        try outbox.jobs(states: [.pending]).map { try $0.decodePayload(KavitaProgressPayload.self) }
    }

    @Test func savesLocallyAtOnceAndQueuesOnFlush() throws {
        var syncs = 0
        let recorder = recorder { syncs += 1 }
        recorder.start(at: 0)
        recorder.record(page: 3)
        recorder.record(page: 4)
        #expect(try progress.progress(chapterId: 206)?.page == 4)
        #expect(try queuedPayloads().isEmpty)

        recorder.flush()
        // Stamped with when the page was turned (the device's row), not when it was queued.
        let turned = try #require(try progress.progress(chapterId: 206)?.updatedAt)
        let queued = try queuedPayloads()
        #expect(queued.count == 1)
        #expect(queued.first.map { $0.madeAt.map { abs($0.timeIntervalSince(turned)) < 0.01 } } == true)
        var plain = try #require(queued.first)
        plain.madeAt = nil
        #expect(plain == KavitaProgressPayload(volumeId: 206, chapterId: 206, pageNum: 4, seriesId: 4, libraryId: 1))
        #expect(syncs == 1)

        recorder.flush()
        #expect(syncs == 1, "nothing new to send")
    }

    /// Auto-scroll reports a book's place every few seconds: each report is recorded and
    /// flushed, and the chapter still has one progress job waiting, the newest.
    @Test func reportsWhileAutoScrollingKeepOneJobPerChapter() throws {
        let recorder = recorder()
        recorder.start(at: 0)
        for step in 1...12 {
            recorder.record(page: 2, scrollId: "/html/body/p[\(step)]", characters: step * 100)
            recorder.flush()
        }
        let queued = try queuedPayloads()
        #expect(queued.count == 1)
        #expect(queued.first?.bookScrollId == "/html/body/p[12]")
    }

    /// Where the reader opens follows the sender: a queued turn it will drop (Kavita newer, not
    /// this device's) doesn't hold this device's place; one it will send does.
    @Test func theStartFollowsWhatTheSenderWillDo() throws {
        let recorder = recorder()
        recorder.start(at: 0)
        recorder.record(page: 19)
        recorder.flush()
        let local = try #require(try progress.progress(chapterId: 206))
        let elsewhere = KavitaServerProgress(chapterId: 206, pageNum: 60, lastModifiedUtc: local.updatedAt.addingTimeInterval(3600))
        let unsent = recorder.queuedChangeStillGoes(server: elsewhere)
        #expect(!unsent)
        #expect(ProgressSyncPolicy.startPage(local: local, server: elsewhere, pages: 100, unsent: unsent) == 60)
        let older = KavitaServerProgress(chapterId: 206, pageNum: 3, lastModifiedUtc: local.updatedAt.addingTimeInterval(-3600))
        #expect(recorder.queuedChangeStillGoes(server: older))
        #expect(ProgressSyncPolicy.startPage(local: local, server: older, pages: 100, unsent: true) == 19)
    }

    @Test func openingAChapterRecordsNothing() throws {
        let recorder = recorder()
        recorder.start(at: 7)
        recorder.record(page: 7)
        recorder.flush()
        #expect(try progress.progress(chapterId: 206) == nil)
        #expect(try queuedPayloads().isEmpty)
    }

    @Test func lastPageQueuesChapterAsRead() throws {
        let recorder = recorder()
        recorder.start(at: 0)
        recorder.record(page: 9)
        recorder.flush()
        #expect(try queuedPayloads().first?.pageNum == 10)
    }

    @Test func repeatedFlushesCollapseToOneJob() throws {
        let recorder = recorder()
        recorder.start(at: 0)
        for page in 1...5 {
            recorder.record(page: page)
            recorder.flush()
        }
        #expect(try queuedPayloads().map(\.pageNum) == [5])
    }

    @Test func debounceQueuesAfterPause() async throws {
        let recorder = recorder(debounce: .milliseconds(50))
        recorder.start(at: 0)
        recorder.record(page: 2)
        // Waits for it rather than a fixed time: with web views in the same test run, the main
        // actor can be busy past a short sleep.
        for _ in 0..<40 where try queuedPayloads().isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        #expect(try queuedPayloads().map(\.pageNum) == [2])
    }
}

/// A small PNG whose width tells pages apart (`n + 1` pixels).
func testPage(_ n: Int) -> Data {
    let context = CGContext(data: nil, width: n + 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
}

/// Answers each page with what's set for it.
final class ScriptedPageSource: MangaPageSource {
    let answers: Mutex<[Int: Data]>
    let requests = Mutex<[Int]>([])
    init(_ answers: [Int: Data]) { self.answers = Mutex(answers) }
    func dimensions(chapterId: Int) async throws -> [KavitaPageDimension] { [] }
    func pageData(chapterId: Int, page: Int) async throws -> Data {
        requests.withLock { $0.append(page) }
        return answers.withLock { $0[page] } ?? Data()
    }
    func serverProgress(chapterId: Int) async throws -> KavitaServerProgress {
        KavitaServerProgress(chapterId: chapterId, pageNum: 0, lastModifiedUtc: nil)
    }
}

/// A page source that counts requests and can be switched offline.
final class FakePageSource: MangaPageSource {
    let requests = Mutex<[Int]>([])
    let offline = Mutex(false)

    func dimensions(chapterId: Int) async throws -> [KavitaPageDimension] {
        if offline.withLock({ $0 }) { throw ConnectionError.unreachable("offline") }
        return [KavitaPageDimension(pageNumber: 0, width: 10, height: 20, isWide: false)]
    }

    func pageData(chapterId: Int, page: Int) async throws -> Data {
        if offline.withLock({ $0 }) { throw ConnectionError.unreachable("offline") }
        requests.withLock { $0.append(page) }
        try await Task.sleep(for: .milliseconds(20))
        return testPage(page)
    }

    func serverProgress(chapterId: Int) async throws -> KavitaServerProgress {
        KavitaServerProgress(chapterId: chapterId, pageNum: 0, lastModifiedUtc: nil)
    }
}

@Suite struct MangaPageRepositoryTests {
    let source = FakePageSource()
    let repository: MangaPageRepository

    init() throws {
        let cache = PageCacheStore(database: try AppDatabase.inMemory(),
                                   directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        let source = source
        repository = MangaPageRepository(cache: cache) { source }
    }

    @Test func concurrentRequestsShareOneDownloadAndCacheServesOffline() async throws {
        async let a = repository.pageData(chapterId: 1, page: 3)
        async let b = repository.pageData(chapterId: 1, page: 3)
        #expect(try await [a, b] == [testPage(3), testPage(3)])
        #expect(source.requests.withLock { $0 } == [3])

        source.offline.withLock { $0 = true }
        #expect(try await repository.pageData(chapterId: 1, page: 3) == testPage(3))
        await #expect(throws: ConnectionError.self) { try await repository.pageData(chapterId: 1, page: 4) }
    }

    @Test func dimensionsAreCachedForOfflineLayout() async throws {
        #expect(try await repository.dimensions(chapterId: 1).count == 1)
        source.offline.withLock { $0 = true }
        #expect(try await repository.dimensions(chapterId: 1).count == 1)
    }

    /// What came back isn't a page (an empty answer, a proxy's HTML page): the page fails and
    /// nothing is kept, so a download doesn't count it as on the device and a retry fetches it.
    @Test func anAnswerThatIsntAnImageIsntKept() async throws {
        let cache = PageCacheStore(database: try AppDatabase.inMemory(),
                                   directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        let source = ScriptedPageSource([0: Data("<html><body>Sign in</body></html>".utf8), 1: Data()])
        let repository = MangaPageRepository(cache: cache) { source }
        for page in [0, 1] {
            await #expect(throws: MangaPageError.undecodable) { try await repository.pageData(chapterId: 1, page: page) }
            #expect(!cache.contains(PageCacheKey(chapterId: 1, page: page)))
        }
        // A broken page kept before this: fetched again rather than served.
        try cache.store(Data("not an image".utf8), for: PageCacheKey(chapterId: 1, page: 2), pinned: true)
        source.answers.withLock { $0[2] = testPage(2) }
        #expect(try await repository.pageData(chapterId: 1, page: 2) == testPage(2))
        #expect(cache.data(for: PageCacheKey(chapterId: 1, page: 2)) == testPage(2))
        #expect(try cache.unpinnedBytes() == 0, "still downloaded")
    }

    @Test func unconfiguredSourceFails() async throws {
        let cache = PageCacheStore(database: try AppDatabase.inMemory(), directory: FileManager.default.temporaryDirectory)
        let repository = MangaPageRepository(cache: cache) { nil }
        await #expect(throws: MangaPageError.notConfigured) { try await repository.pageData(chapterId: 1, page: 0) }
    }

    @Test func decodesAndDownsamples() async throws {
        let context = CGContext(data: nil, width: 400, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)

        let image = try await MangaPageRepository.decodeImage(data as Data, maxPixelSize: 300)
        #expect(image.height == 300)
        #expect(image.width == 200)
        await #expect(throws: MangaPageError.undecodable) { try await MangaPageRepository.decodeImage(Data("x".utf8), maxPixelSize: 10) }
    }
}

@Suite struct MangaMiningContextTests {
    @Test func miscInfoNamesSeriesChapterAndPage() {
        let chapter = ReaderChapter(chapterId: 1, volumeId: 2, seriesId: 3, libraryId: 4, pages: 20, title: "Chapter 5", seriesTitle: "雨の日の図書室")
        #expect(MangaMiningContext.miscInfo(chapter: chapter, page: 11) == "雨の日の図書室 — Chapter 5, p. 12")
        var untitled = chapter
        untitled.title = ""
        #expect(MangaMiningContext.miscInfo(chapter: untitled, page: 0) == "雨の日の図書室, p. 1")
    }
}


/// A reader still open when Yomu switches to another Kavita server (or account) writes neither
/// its place nor its progress job: they'd land in the other one's.
@MainActor @Suite struct ReaderAfterASwitchTests {
    @Test func aReaderOpenAcrossASwitchRecordsNothing() async throws {
        let database = try AppDatabase.inMemory()
        try await database.writer.write { db in try ReaderNamespace.claim("https://home.example#ann", label: "home.example", db) }
        let outbox = OutboxStore(database: database)
        let recorder = ReadingProgressRecorder(
            chapter: ReaderChapter(chapterId: 7, volumeId: 7, seriesId: 3, libraryId: 1, pages: 20, title: "1", seriesTitle: "S"),
            progressStore: ReadingProgressStore(database: database), outbox: outbox, syncNow: {})
        recorder.record(page: 3)
        try await database.writer.write { db in try ReaderNamespace.switchTo("https://friend.example#carl", label: "friend.example", db) }
        recorder.flush()
        recorder.record(page: 4)
        recorder.flush()
        #expect(try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM kavitaReadingProgress") } == 0)
        #expect(try outbox.jobs(states: [.pending]).isEmpty)
    }
}

/// Opening a volume isn't reading it: in a long strip the place and the page below it show at
/// once, and recording the lower one moved the place on a page at every opening.
@MainActor @Suite struct MangaOpeningTests {
    struct TenPages: MangaPageSource {
        func dimensions(chapterId: Int) async throws -> [KavitaPageDimension] {
            (0..<10).map { KavitaPageDimension(pageNumber: $0, width: 10, height: 20, isWide: false) }
        }
        func pageData(chapterId: Int, page: Int) async throws -> Data { testPage(page) }
        func serverProgress(chapterId: Int) async throws -> KavitaServerProgress {
            KavitaServerProgress(chapterId: chapterId, pageNum: 4, lastModifiedUtc: nil)
        }
    }

    func open(_ database: AppDatabase, clock: Clock? = nil) async throws -> MangaReaderModel {
        let cache = PageCacheStore(database: database, directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        let model = MangaReaderModel(
            chapter: ReaderChapter(chapterId: 7, volumeId: 7, seriesId: 3, libraryId: 1, pages: 10, title: "1", seriesTitle: "Strip"),
            nextChapter: nil, pages: MangaPageRepository(cache: cache) { TenPages() },
            settingsStore: MangaReaderSettingsStore(database: database), progressStore: ReadingProgressStore(database: database),
            outbox: OutboxStore(database: database), syncNow: {})
        if let clock { model.clock = { clock.now } }
        await model.load()
        return model
    }

    @Test func openingAStripDoesntMoveThePlace() async throws {
        let database = try AppDatabase.inMemory()
        let start = try await open(database).currentPage
        for _ in 0..<3 {
            let model = try await open(database)
            #expect(model.currentPage == start, "opens where it was each time")
            model.pagesShown(first: model.currentPage, lastVisible: model.currentPage + 1)
            model.flushProgress()
        }
        // Scrolling on is reading.
        let model = try await open(database)
        model.pagesShown(first: start, lastVisible: start + 1)
        model.pagesShown(first: start + 1, lastVisible: start + 2)
        model.flushProgress()
        #expect(try ReadingProgressStore(database: database).progress(chapterId: 7)?.page == start + 2)
    }

    final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_800_000_000) }

    /// The strip settles by itself on opening (laid out at the top, then scrolled to the place,
    /// pages filling in): those reports don't count.
    @Test func aStripSettlingByItselfIsntReading() async throws {
        let database = try AppDatabase.inMemory()
        let start = try await open(database).currentPage
        let clock = Clock()
        let model = try await open(database, clock: clock)
        model.pagesShown(first: 0, lastVisible: 1, settles: true)
        clock.now += 0.1
        model.pagesShown(first: start, lastVisible: start, settles: true)
        clock.now += 0.2
        model.pagesShown(first: start, lastVisible: start + 1, settles: true)
        model.flushProgress()
        let saved = try ReadingProgressStore(database: database).progress(chapterId: 7)
        #expect(saved == nil || saved?.page == start, "\(String(describing: saved?.page)) vs \(start)")
    }

    /// Settled, any change counts, whatever moved it (a mouse wheel or Page Down may never say).
    @Test func onceSettledAnyMoveIsReading() async throws {
        let database = try AppDatabase.inMemory()
        let clock = Clock()
        let model = try await open(database, clock: clock)
        let start = model.currentPage
        model.pagesShown(first: start, lastVisible: start + 1, settles: true)
        clock.now += 0.6
        model.pagesShown(first: start + 1, lastVisible: start + 2, settles: true)
        model.flushProgress()
        #expect(try ReadingProgressStore(database: database).progress(chapterId: 7)?.page == start + 2)
    }

    /// The place never showed at the top (a short last page): settled 2 s after opening anyway.
    @Test func settlingEndsAfterTwoSecondsAtMost() async throws {
        let database = try AppDatabase.inMemory()
        let clock = Clock()
        let model = try await open(database, clock: clock)
        let start = model.currentPage
        model.pagesShown(first: start + 1, lastVisible: start + 2, settles: true)
        clock.now += 2.1
        model.pagesShown(first: start + 2, lastVisible: start + 3, settles: true)
        model.flushProgress()
        #expect(try ReadingProgressStore(database: database).progress(chapterId: 7)?.page == start + 3)
    }

    /// Moving it by hand ends the settling at once.
    @Test func movingByHandEndsTheSettling() async throws {
        let database = try AppDatabase.inMemory()
        let model = try await open(database, clock: Clock())
        let start = model.currentPage
        model.pagesShown(first: start, lastVisible: start + 1, settles: true)
        model.readerMoved()
        model.pagesShown(first: start + 1, lastVisible: start + 2, settles: true)
        model.flushProgress()
        #expect(try ReadingProgressStore(database: database).progress(chapterId: 7)?.page == start + 2)
    }

    @Test func theEndIsRecordedEvenStraightAway() async throws {
        let database = try AppDatabase.inMemory()
        let model = try await open(database)
        model.reachedEnd()
        model.flushProgress()
        #expect(try ReadingProgressStore(database: database).progress(chapterId: 7)?.page == 9)
    }
}

/// The reader's own fetches (pages, sizes, prefetches) that answer after a switch to another
/// Kavita server: not stored under that server's chapter of the same number, and the new
/// server's page doesn't join the old one's request.
@Suite struct PagesAfterASwitchTests {
    /// Answers each request only when let go; each page answer is its request's number.
    final class HeldSource: MangaPageSource, Sendable {
        private let state = Mutex((requests: 0, waiting: [CheckedContinuation<Void, Never>]()))
        var requests: Int { state.withLock { $0.requests } }
        var pending: Int { state.withLock { $0.waiting.count } }
        func hold() async -> Int {
            let number = state.withLock { $0.requests += 1; return $0.requests }
            await withCheckedContinuation { continuation in state.withLock { $0.waiting.append(continuation) } }
            return number
        }
        func release() {
            state.withLock { $0.waiting }.forEach { $0.resume() }
            state.withLock { $0.waiting = [] }
        }
        func dimensions(chapterId: Int) async throws -> [KavitaPageDimension] {
            _ = await hold()
            return [KavitaPageDimension(pageNumber: 0, width: 10, height: 20, isWide: false)]
        }
        func pageData(chapterId: Int, page: Int) async throws -> Data { testPage(await hold()) }
        func serverProgress(chapterId: Int) async throws -> KavitaServerProgress {
            KavitaServerProgress(chapterId: chapterId, pageNum: 0, lastModifiedUtc: nil)
        }
    }

    func waitFor(_ count: Int, _ source: HeldSource) async {
        for _ in 0..<400 where source.pending < count { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func aPageThatAnswersAfterASwitchIsntStored() async throws {
        let database = try AppDatabase.inMemory()
        try await database.writer.write { try ReaderNamespace.claim("https://home.example#ann", label: "home", $0) }
        let cache = PageCacheStore(database: database, directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        let source = HeldSource()
        let pages = MangaPageRepository(cache: cache) { source }
        let page = Task { try await pages.pageData(chapterId: 7, page: 0) }
        await waitFor(1, source)
        let sizes = Task { try await pages.dimensions(chapterId: 7) }
        await waitFor(2, source)
        try await database.writer.write { _ = try ReaderNamespace.switchTo("https://friend.example#carl", label: "friend", $0) }
        // The new server's page 0 of its chapter 7: its own request, not the old one's answer.
        let theirs = Task { try await pages.pageData(chapterId: 7, page: 0) }
        await waitFor(3, source)
        #expect(source.requests == 3)
        source.release()
        #expect(try await page.value == testPage(1), "the reader that asked still gets its page")
        _ = try await sizes.value
        #expect(try await theirs.value == testPage(3))
        #expect(cache.data(for: PageCacheKey(chapterId: 7, page: 0)) == testPage(3), "only the new server's own page is kept")
        #expect(!cache.contains(PageCacheKey.dimensions(chapterId: 7)), "the old server's page sizes aren't kept")
    }
}
