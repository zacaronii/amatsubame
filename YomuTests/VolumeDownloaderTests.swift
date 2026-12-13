import Core
import CoreGraphics
import Foundation
import ImageIO
import KavitaKit
import OCR
import Readers
import Testing
import UniformTypeIdentifiers
@testable import Yomu

@Suite struct VolumeDownloaderTests {
    /// connection problems wait and retry; only real errors fail a download.
    @Test func connectionProblemsAreRetriedNotFailed() {
        #expect(VolumeDownloader.isConnectionProblem(ConnectionError.timeout))
        #expect(VolumeDownloader.isConnectionProblem(ConnectionError.unreachable("offline")))
        #expect(VolumeDownloader.isConnectionProblem(ConnectionError.tls("handshake")))
        #expect(VolumeDownloader.isConnectionProblem(ConnectionError.server(status: 502)))
        #expect(VolumeDownloader.isConnectionProblem(URLError(.notConnectedToInternet)))
        #expect(!VolumeDownloader.isConnectionProblem(ConnectionError.server(status: 404)))
        #expect(!VolumeDownloader.isConnectionProblem(ConnectionError.unauthorized))
        #expect(!VolumeDownloader.isConnectionProblem(CocoaError(.fileWriteOutOfSpace)))
    }
}

/// A 1×1 PNG: what a page fetch returns here.
func tinyPNG() -> Data {
    let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
}

/// Pages from memory; a page in `held` waits until the test lets it go.
actor HeldPageSource: MangaPageSource {
    var held: Set<Int>
    private(set) var asked: [Int] = []
    private var waiting: [Int: CheckedContinuation<Void, Never>] = [:]

    init(held: Set<Int> = []) {
        self.held = held
    }

    func dimensions(chapterId: Int) async throws -> [KavitaPageDimension] { [] }

    func pageData(chapterId: Int, page: Int) async throws -> Data {
        asked.append(page)
        if held.contains(page) {
            await withCheckedContinuation { waiting[page] = $0 }
        }
        return tinyPNG()
    }

    func release(_ page: Int) {
        held.remove(page)
        waiting.removeValue(forKey: page)?.resume()
    }

    func serverProgress(chapterId: Int) async throws -> KavitaServerProgress { throw MangaPageError.notConfigured }
}

@MainActor @Suite struct VolumeDownloaderWorkTests {
    struct Parts {
        var downloader: VolumeDownloader
        var store: DownloadStore
        var pageCache: PageCacheStore
    }

    func parts(source: HeldPageSource) throws -> Parts {
        let temp = FileManager.default.temporaryDirectory.appending(path: "yomu-downloads-\(UUID().uuidString)")
        let database = try AppDatabase.inMemory()
        let store = DownloadStore(database: database)
        let pageCache = PageCacheStore(database: database, directory: temp.appending(path: "Pages"))
        let pages = MangaPageRepository(cache: pageCache) { source }
        let books = BookRepository(directory: temp.appending(path: "Books")) { _ in throw BookRepository.BookError.unavailable }
        let ocr = OCRService(cache: OCRCache(database: database), storeDirectory: temp.appending(path: "OCR"))
        let downloader = VolumeDownloader(store: store, database: database, pages: pages, pageCache: pageCache,
                                          books: books, ocr: ocr, reachability: Reachability())
        return Parts(downloader: downloader, store: store, pageCache: pageCache)
    }

    @discardableResult
    func enqueue(_ store: DownloadStore, chapterId: Int, pages: Int, extra: Data?? = nil) throws -> DownloadRecord {
        let extra = try extra ?? JSONEncoder().encode(VolumeDownloader.Extra(isEpub: false, pages: pages, seriesId: 1))
        return try store.enqueue(DownloadRecord(kind: .kavitaChapter, itemKey: String(chapterId), seriesKey: "1", seriesTitle: "Series",
                                                title: "Volume \(chapterId)", extra: extra, createdAt: Date()))
    }

    func waitUntil(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<500 where try await !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// Deleted while a page was on its way: that page isn't pinned once it comes (it would stay
    /// on the device for good, in no list).
    @Test func aVolumeDeletedDuringAPageFetchIsntPinnedAgain() async throws {
        let source = HeldPageSource(held: [1])
        let parts = try parts(source: source)
        try enqueue(parts.store, chapterId: 7, pages: 3)
        let running = Task { await parts.downloader.start() }
        defer { running.cancel() }
        try await waitUntil { await source.asked.contains(1) }
        let record = try #require(try parts.store.download(kind: .kavitaChapter, itemKey: "7"))
        await parts.downloader.delete(record)
        await source.release(1)
        try await waitUntil { parts.pageCache.contains(PageCacheKey(chapterId: 7, page: 1)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(try parts.pageCache.unpinnedBytes() == parts.pageCache.totalBytes(), "nothing of the deleted volume is pinned")
        #expect(try parts.store.download(kind: .kavitaChapter, itemKey: "7") == nil)
        #expect(await source.asked == [0, 1], "no page fetched after the delete")
    }

    /// A download that can't be worked on (its details unreadable) mustn't be taken again and
    /// again, holding up the queue behind it.
    @Test func aDownloadThatCantBeWorkedOnDoesntHoldUpTheQueue() async throws {
        let source = HeldPageSource()
        let parts = try parts(source: source)
        try enqueue(parts.store, chapterId: 5, pages: 1, extra: .some(nil))
        try enqueue(parts.store, chapterId: 6, pages: 1)
        let running = Task { await parts.downloader.start() }
        defer { running.cancel() }
        try await waitUntil { try parts.store.download(kind: .kavitaChapter, itemKey: "6")?.state == .done }
        #expect(try parts.store.download(kind: .kavitaChapter, itemKey: "6")?.state == .done)
        #expect(try parts.store.download(kind: .kavitaChapter, itemKey: "5")?.state == .failed)
    }

    /// A download whose details are missing says to delete it: it can be, and as it can't say
    /// whether it was a book or a manga, its pages go too.
    @Test func aDownloadWithoutItsDetailsCanBeDeleted() async throws {
        let parts = try parts(source: HeldPageSource())
        let noDetails = try enqueue(parts.store, chapterId: 5, pages: 1, extra: .some(nil))
        let key = PageCacheKey(chapterId: 5, page: 0)
        try parts.pageCache.store(Data([1, 2, 3]), for: key, started: parts.pageCache.generation())
        let noNumber = try parts.store.enqueue(DownloadRecord(kind: .kavitaChapter, itemKey: "not-a-number", seriesKey: "1",
                                                              seriesTitle: "Series", title: "Volume ?", extra: nil, createdAt: Date()))
        await parts.downloader.delete(noDetails)
        await parts.downloader.delete(noNumber)
        #expect(try parts.store.all(kind: .kavitaChapter).isEmpty, "both rows gone")
        #expect(!parts.pageCache.contains(key), "its pages cleared")
    }
}
