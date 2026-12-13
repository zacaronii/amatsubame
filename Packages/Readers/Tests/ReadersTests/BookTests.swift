import Core
import Foundation
import KavitaKit
@testable import Readers
import Synchronization
import Testing
import ZIPFoundation

/// Builds small EPUBs for tests.
enum TestEpub {
    static let container = """
        <?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
        <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
        """

    static let opf = """
        <?xml version="1.0" encoding="utf-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" xmlns:dc="http://purl.org/dc/elements/1.1/">
        <metadata><dc:title>そら ソラ 空 ガーデン</dc:title><dc:language>ja</dc:language><meta name="cover" content="cover-img"/></metadata>
        <manifest>
          <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
          <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
          <item id="cover-img" href="images/cover.jpg" media-type="image/jpeg"/>
          <item id="p1" href="text/p%201.xhtml" media-type="application/xhtml+xml"/>
          <item id="p2" href="text/p2.xhtml" media-type="application/xhtml+xml"/>
          <item id="notes" href="text/notes.xhtml" media-type="application/xhtml+xml"/>
        </manifest>
        <spine toc="ncx" page-progression-direction="rtl">
          <itemref idref="p1"/><itemref idref="notes" linear="no"/><itemref idref="p2"/>
        </spine></package>
        """

    static let nav = """
        <?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
        <body><nav epub:type="toc"><ol>
          <li><a href="text/p%201.xhtml">１ 空の庭</a><ol><li><a href="text/p2.xhtml#s2">２ 少女</a></li></ol></li>
        </ol></nav></body></html>
        """

    static let ncx = """
        <?xml version="1.0"?><ncx xmlns="http://www.daisy.org/z3986/2005/ncx/"><navMap>
        <navPoint id="a"><navLabel><text>NCX one</text></navLabel><content src="text/p%201.xhtml"/>
          <navPoint id="b"><navLabel><text>NCX two</text></navLabel><content src="text/p2.xhtml#s2"/></navPoint></navPoint>
        </navMap></ncx>
        """

    static func page(_ text: String) -> String {
        #"<?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml"><body><p>\#(text)</p></body></html>"#
    }

    static func files(nav: Bool = true) -> [String: Data] {
        var files: [String: Data] = [
            "mimetype": Data("application/epub+zip".utf8),
            "META-INF/container.xml": Data(container.utf8),
            "OEBPS/content.opf": Data((nav ? opf : opf.replacingOccurrences(of: #" properties="nav""#, with: "")).utf8),
            "OEBPS/toc.ncx": Data(ncx.utf8),
            "OEBPS/images/cover.jpg": Data([0xFF, 0xD8, 0xFF, 0xD9]),
            "OEBPS/text/p 1.xhtml": Data(page("吾輩は猫である。").utf8),
            "OEBPS/text/p2.xhtml": Data(page("名前はまだ無い。").utf8),
            "OEBPS/text/notes.xhtml": Data(page("注").utf8),
        ]
        if nav { files["OEBPS/nav.xhtml"] = Data(Self.nav.utf8) }
        return files
    }

    static func zip(_ files: [String: Data]) throws -> Data {
        let archive = try Archive(data: Data(), accessMode: .create)
        for (path, data) in files.sorted(by: { $0.key < $1.key }) {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }
        return try #require(archive.data)
    }
}

@Suite struct EpubPackageTests {
    func unpacked(nav: Bool = true) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "epub-\(UUID().uuidString)")
        try BookRepository.unpack(try TestEpub.zip(TestEpub.files(nav: nav)), into: folder)
        return folder
    }

    @Test func readsSpineDirectionCoverAndNavTOC() throws {
        let folder = try unpacked()
        defer { try? FileManager.default.removeItem(at: folder) }
        let book = try EpubPackage.parse(folder: folder)
        #expect(book.title == "そら ソラ 空 ガーデン" && book.language == "ja")
        #expect(book.spine.map(\.path) == ["OEBPS/text/p 1.xhtml", "OEBPS/text/notes.xhtml", "OEBPS/text/p2.xhtml"])
        #expect(book.spine.map(\.linear) == [true, false, true], "Kavita counts every spine item, linear or not")
        #expect(book.pageProgressionRTL)
        #expect(book.coverPath == "OEBPS/images/cover.jpg")
        #expect(book.toc.map(\.title) == ["１ 空の庭", "２ 少女"])
        #expect(book.toc.map(\.spineIndex) == [0, 2])
        #expect(book.toc[1].fragment == "s2" && book.toc[1].depth == 1)
    }

    @Test func fallsBackToNCX() throws {
        let folder = try unpacked(nav: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let book = try EpubPackage.parse(folder: folder)
        #expect(book.toc.map(\.title) == ["NCX one", "NCX two"])
        #expect(book.toc.map(\.depth) == [0, 1])
    }

    @Test func resolvesRelativePaths() {
        #expect(EpubPackage.resolve("../images/a%20b.png", base: "OEBPS/text") == "OEBPS/images/a b.png")
        #expect(EpubPackage.resolve("./p.xhtml", base: "") == "p.xhtml")
    }

    @Test func refusesEntriesOutsideTheBook() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "epub-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let evil = try TestEpub.zip(["../escape.txt": Data("x".utf8)])
        #expect(throws: BookRepository.BookError.self) { try BookRepository.unpack(evil, into: folder) }
        #expect(!FileManager.default.fileExists(atPath: folder.deletingLastPathComponent().appending(path: "escape.txt").path()))
    }
}

@Suite struct BookRepositoryTests {
    @Test func downloadsOnceThenOpensFromDisk() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "books-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let epub = try TestEpub.zip(TestEpub.files())
        let downloads = Mutex(0)
        let repository = BookRepository(directory: directory) { _ in
            downloads.withLock { $0 += 1 }
            return epub
        }
        async let first = repository.book(chapterId: 359)
        async let second = repository.book(chapterId: 359)
        let (a, b) = try await (first, second)
        #expect(a.package == b.package)
        _ = try await repository.book(chapterId: 359)
        #expect(downloads.withLock { $0 } == 1)
        #expect(await repository.isDownloaded(chapterId: 359))
    }

    @Test func evictsLeastRecentlyOpenedBooks() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "books-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let epub = try TestEpub.zip(TestEpub.files())
        let probe = FileManager.default.temporaryDirectory.appending(path: "probe-\(UUID().uuidString)")
        try BookRepository.unpack(epub, into: probe)
        let bookSize = BookRepository.size(of: probe)
        try FileManager.default.removeItem(at: probe)
        let repository = BookRepository(directory: directory, limitBytes: bookSize * 2 + 10) { _ in epub }
        _ = try await repository.book(chapterId: 1)
        try await Task.sleep(for: .milliseconds(20))
        _ = try await repository.book(chapterId: 2)
        try await Task.sleep(for: .milliseconds(20))
        _ = try await repository.book(chapterId: 1)
        try await Task.sleep(for: .milliseconds(20))
        _ = try await repository.book(chapterId: 3)
        #expect(await repository.isDownloaded(chapterId: 1))
        #expect(await !repository.isDownloaded(chapterId: 2), "book 2 was opened least recently")
        #expect(await repository.isDownloaded(chapterId: 3))
    }

    @Test func downloadedBooksSurviveEvictionAndClear() async throws {
        // A space in the path, like Application Support.
        let directory = FileManager.default.temporaryDirectory.appending(path: "books dl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let epub = try TestEpub.zip(TestEpub.files())
        let probe = FileManager.default.temporaryDirectory.appending(path: "probe-\(UUID().uuidString)")
        try BookRepository.unpack(epub, into: probe)
        let bookSize = BookRepository.size(of: probe)
        try FileManager.default.removeItem(at: probe)
        let repository = BookRepository(directory: directory, limitBytes: bookSize + 10) { _ in epub }
        _ = try await repository.book(chapterId: 1)
        await repository.pin(chapterId: 1)
        _ = try await repository.book(chapterId: 2)
        _ = try await repository.book(chapterId: 3)
        #expect(await repository.isDownloaded(chapterId: 1), "downloaded books aren't evicted")
        #expect(await !repository.isDownloaded(chapterId: 2))
        #expect(await repository.unpinnedBytes() == bookSize)
        await repository.clear()
        #expect(await repository.isDownloaded(chapterId: 1))
        #expect(await repository.isPinned(chapterId: 1))
        #expect(await !repository.isDownloaded(chapterId: 3))
        #expect(await repository.bytes(chapterId: 1) > 0)
        await repository.remove(chapterId: 1)
        #expect(await !repository.isDownloaded(chapterId: 1))
    }
}

extension BookRepositoryTests {
    /// Clearing the cache while a book is open (the Mac's Settings window beside the reader)
    /// keeps that book: its pictures and next sections still load from its folder.
    @Test func clearingKeepsTheOpenBook() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "books-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let epub = try TestEpub.zip(TestEpub.files())
        let repository = BookRepository(directory: directory) { _ in epub }
        _ = try await repository.book(chapterId: 1)
        _ = try await repository.book(chapterId: 2)
        await repository.clear(keeping: 2)
        #expect(await !repository.isDownloaded(chapterId: 1))
        #expect(await repository.isDownloaded(chapterId: 2), "the open book stays")
        await repository.clear(keeping: nil)
        #expect(await !repository.isDownloaded(chapterId: 2))
    }
}

@Suite struct BookProgressTests {
    @Test func newerPositionWinsAndFinishedBooksStartOver() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let local = LocalReadingProgress(chapterId: 1, seriesId: 1, volumeId: 1, libraryId: 4, page: 5, pages: 46,
                                         updatedAt: date, scrollId: "//body/div[1]/p[9]")
        let server = KavitaServerProgress(chapterId: 1, pageNum: 7, bookScrollId: "id(\"a\")", lastModifiedUtc: date.addingTimeInterval(60))
        #expect(ProgressSyncPolicy.startPosition(local: local, server: server, pages: 46) == (7, "id(\"a\")"))
        #expect(ProgressSyncPolicy.startPosition(local: local, server: nil, pages: 46) == (5, "//body/div[1]/p[9]"))
        let finished = KavitaServerProgress(chapterId: 1, pageNum: 46, bookScrollId: "//body/div[1]/p[1]", lastModifiedUtc: date.addingTimeInterval(60))
        #expect(ProgressSyncPolicy.startPosition(local: local, server: finished, pages: 46) == (0, nil))
        // Marked unread here: Kavita sets page 0 but keeps the book's old place, with a newer
        // date; once the mark went, the device's row is moved just past it (KavitaReadMarkSettling),
        // so this device starts the book at the top.
        let kavitaDate = Date(timeIntervalSince1970: 1_800_000_060)
        let settled = LocalReadingProgress(chapterId: 1, seriesId: 1, volumeId: 1, libraryId: 1, page: 0, pages: 46,
                                           updatedAt: kavitaDate.addingTimeInterval(1))
        let keptPlace = KavitaServerProgress(chapterId: 1, pageNum: 0, bookScrollId: "//body/div[1]/p[9]", lastModifiedUtc: kavitaDate)
        #expect(ProgressSyncPolicy.startPosition(local: settled, server: keptPlace, pages: 46) == (0, nil))
        // The one rule at the reader's start: a queued change keeps this device's place even when
        // Kavita's is newer (a clock behind); nothing queued, the newer place.
        let offline = LocalReadingProgress(chapterId: 1, seriesId: 1, volumeId: 1, libraryId: 1, page: 9, pages: 46,
                                           updatedAt: kavitaDate.addingTimeInterval(-600), scrollId: "//p[2]")
        #expect(ProgressSyncPolicy.startPosition(local: offline, server: keptPlace, pages: 46, unsent: true) == (9, "//p[2]"))
        #expect(ProgressSyncPolicy.startPosition(local: offline, server: keptPlace, pages: 46) == (0, "//body/div[1]/p[9]"))
    }

    @MainActor @Test func recorderSendsBookScrollId() throws {
        let database = try AppDatabase.inMemory()
        let outbox = OutboxStore(database: database)
        let chapter = ReaderChapter(chapterId: 359, volumeId: 359, seriesId: 34, libraryId: 4, pages: 46, title: "1", seriesTitle: "そら")
        let recorder = ReadingProgressRecorder(chapter: chapter, progressStore: ReadingProgressStore(database: database),
                                               outbox: outbox, syncNow: {})
        recorder.start(at: 3, scrollId: "//body/div[1]/p[1]")
        recorder.record(page: 3, scrollId: "//body/div[1]/p[1]")
        recorder.flush()
        #expect(try outbox.summary().pending == 0, "unchanged position isn't recorded")
        recorder.record(page: 3, scrollId: "//body/div[1]/p[8]")
        recorder.flush()
        let job = try #require(try outbox.claimDueJobs(kinds: [.kavitaProgress]).first)
        let payload = try job.job.decodePayload(KavitaProgressPayload.self)
        #expect(payload.pageNum == 3 && payload.bookScrollId == "//body/div[1]/p[8]")
        #expect(try ReadingProgressStore(database: database).progress(chapterId: 359)?.scrollId == "//body/div[1]/p[8]")
    }
}

@Suite struct BookWebTests {
    @MainActor @Test func schemeHandlerServesBookFilesOnly() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "book-\(UUID().uuidString)")
        let handler = BookSchemeHandler(folder: folder)
        let url = try #require(BookSchemeHandler.url(chapterId: 359, path: "OEBPS/text/p 1.xhtml"))
        #expect(url.absoluteString == "kavitabook://359/OEBPS/text/p%201.xhtml")
        #expect(handler.file(for: url)?.path(percentEncoded: false) == folder.appending(path: "OEBPS/text/p 1.xhtml").standardizedFileURL.path(percentEncoded: false))
        #expect(handler.file(for: URL(string: "kavitabook://359/OEBPS/../../escape.txt")!) == nil)
        #expect(BookSchemeHandler.mimeType(URL(filePath: "a.xhtml")) == "application/xhtml+xml")
        #expect(BookSchemeHandler.mimeType(URL(filePath: "a.html")) == "text/html")
        #expect(BookSchemeHandler.mimeType(URL(filePath: "a.jpeg")) == "image/jpeg")
    }

    /// A file with a literal % in its name ("50%.png", "a%20b.png") is served as itself: the
    /// request's path is decoded once, not twice.
    @MainActor @Test func filesWithAPercentSignInTheirNameAreServed() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "book-\(UUID().uuidString)")
        let handler = BookSchemeHandler(folder: folder)
        for name in ["OEBPS/50%.png", "OEBPS/a%20b.png", "OEBPS/p 1.xhtml"] {
            let url = try #require(BookSchemeHandler.url(chapterId: 359, path: name))
            #expect(handler.file(for: url)?.path(percentEncoded: false) == folder.appending(path: name).standardizedFileURL.path(percentEncoded: false), "\(name)")
            #expect(BookSchemeHandler.path(of: url) == name, "a link to \(name)")
        }
        // As a book's own markup writes it: % encoded as %25.
        let linked = try #require(URL(string: "kavitabook://359/OEBPS/a%2520b.png"))
        #expect(handler.file(for: linked)?.lastPathComponent == "a%20b.png")
        #expect(handler.file(for: URL(string: "kavitabook://359/OEBPS/%2E%2E/%2E%2E/escape.txt")!) == nil)
    }

    @Test func miningSourceNamesSeriesVolumeAndChapter() async throws {
        let chapter = ReaderChapter(chapterId: 359, volumeId: 359, seriesId: 34, libraryId: 4, pages: 46, title: "Volume 1", seriesTitle: "そら ソラ 空 ガーデン")
        #expect(BookMiningContext.miscInfo(chapter: chapter, section: "１ 空の庭へようこそ！")
            == "そら ソラ 空 ガーデン — Volume 1 · １ 空の庭へようこそ！")
        #expect(BookMiningContext.miscInfo(chapter: chapter, section: nil) == "そら ソラ 空 ガーデン — Volume 1")

        let cover = FileManager.default.temporaryDirectory.appending(path: "cover-\(UUID().uuidString).jpg")
        try Data([1, 2, 3]).write(to: cover)
        defer { try? FileManager.default.removeItem(at: cover) }
        let fromBook = BookMiningContext(cover: cover, fallbackCover: { Data([9]) }, miscInfo: "")
        #expect(await fromBook.pictureData() == Data([1, 2, 3]))
        let fromKavita = BookMiningContext(cover: nil, fallbackCover: { Data([9]) }, miscInfo: "")
        #expect(await fromKavita.pictureData() == Data([9]))
    }
}

@Suite struct BookTextIndexTests {
    @Test func countsLettersLikeHoshi() {
        let html = """
            <html><head><title>無視</title><style>p { color: red }</style></head>
            <body><p>　<ruby>吾輩<rp>(</rp><rt>わがはい</rt><rp>)</rp></ruby>は猫である。</p>
            <p>「……ＯＫ、々ー」A &amp; B 12</p><img src="a.png"/></body></html>
            """
        // 吾輩は猫である (7) + ＯＫ々ー (4) + AB12 (4): no punctuation, spaces, furigana or markup.
        #expect(BookTextIndex.count(html: html) == 15)
    }

    @Test func contentsPagesCountLikeAnyText() {
        // As in Hoshi: a contents page's titles are text too.
        let toc = #"<body><p><a href="a.xhtml">第一章　夢</a></p></body>"#
        #expect(BookTextIndex.count(html: toc) == 4)
    }

    @Test func sectionStartsAndCache() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "epub-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try BookRepository.unpack(try TestEpub.zip(TestEpub.files()), into: folder)
        let package = try EpubPackage.parse(folder: folder)
        let index = BookTextIndex.load(folder: folder, package: package)
        #expect(index.sections == [7, 1, 7])
        #expect(index.total == 15 && index.start(of: 2) == 8)
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: BookTextIndex.filename).path()))
    }
}

/// A book's last section can be long: in it the book is in progress with its place kept, and
/// it's read once its last page is reached by reading (or paged past).
@MainActor @Suite struct BookEndTests {
    func model() throws -> (BookReaderModel, OutboxStore, AppDatabase) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "epub-\(UUID().uuidString)")
        try BookRepository.unpack(try TestEpub.zip(TestEpub.files()), into: folder)
        let database = try AppDatabase.inMemory()
        let outbox = OutboxStore(database: database)
        let chapter = ReaderChapter(chapterId: 359, volumeId: 359, seriesId: 34, libraryId: 4, pages: 3, title: "1", seriesTitle: "そら")
        let model = BookReaderModel(
            chapter: chapter, nextChapter: nil,
            repository: BookRepository(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)) { _ in Data() },
            settingsStore: BookReaderSettingsStore(database: database), progressStore: ReadingProgressStore(database: database),
            outbox: outbox, lookup: nil, serverProgress: { _ in throw URLError(.notConnectedToInternet) }, syncNow: {}
        )
        model.package = try EpubPackage.parse(folder: folder)
        return (model, outbox, database)
    }

    func lastQueued(_ outbox: OutboxStore) throws -> KavitaProgressPayload? {
        try outbox.jobs(states: [.pending]).compactMap { try $0.decodePayload(KavitaProgressPayload.self) }.last
    }

    func position(page: Int, pages: Int, xpath: String = "/html/body/p[3]", atEnd: Bool? = nil) -> BookWebEvent {
        .position(page: page, pages: pages, xpath: xpath, vertical: true, characters: 0, sectionCharacters: 10, moved: true,
                  atEnd: atEnd ?? (page == pages - 1))
    }

    @Test func inTheLastSectionTheBookIsInProgress() throws {
        let (model, outbox, database) = try model()
        model.goToSection(2)
        model.handle(.ready)
        model.handle(position(page: 0, pages: 4))
        model.flushProgress()
        #expect(try lastQueued(outbox)?.pageNum == 2, "in progress, not read")
        #expect(try lastQueued(outbox)?.bookScrollId == "/html/body/p[3]")
        let saved = try #require(try ReadingProgressStore(database: database).progress(chapterId: 359))
        #expect(ProgressSyncPolicy.startPosition(local: saved, server: nil, pages: 3) == (2, "/html/body/p[3]"), "reopens at its place")
    }

    @Test func itsLastPageReachedByReadingIsRead() throws {
        let (model, outbox, database) = try model()
        model.goToSection(2)
        model.handle(.ready)
        model.handle(position(page: 2, pages: 4))
        model.handle(position(page: 3, pages: 4))
        model.flushProgress()
        #expect(try lastQueued(outbox)?.pageNum == 3, "read")
        let saved = try #require(try ReadingProgressStore(database: database).progress(chapterId: 359))
        #expect(saved.pagesRead == 3)
        #expect(ProgressSyncPolicy.startPosition(local: saved, server: nil, pages: 3).page == 0, "read: from the start next time")
    }

    /// The scroll layout is one long page: only scrolling to its end is the end.
    @Test func scrollingIsReadAtTheEndOfTheScroll() throws {
        let (model, outbox, _) = try model()
        model.goToSection(2)
        model.handle(.ready)
        model.handle(position(page: 0, pages: 1, atEnd: false))
        model.flushProgress()
        #expect(try lastQueued(outbox)?.pageNum == 2, "opened and scrolled a little: in progress")
        model.handle(position(page: 0, pages: 1, xpath: "/html/body/p[40]", atEnd: true))
        model.flushProgress()
        #expect(try lastQueued(outbox)?.pageNum == 3, "scrolled to the end: read")
    }

    /// The last section's page is loading while the one before still reports (its scroll timer):
    /// a late report of it, at its end, isn't the last section's.
    @Test func aLateReportFromTheSectionBeforeIsntTheEnd() throws {
        let (model, outbox, _) = try model()
        model.goToSection(1)
        model.handle(.ready)
        model.handle(.edge(forward: true))
        #expect(model.spineIndex == 2)
        model.handle(.position(page: 0, pages: 1, xpath: "/html/body/p[9]", vertical: true, characters: 0, sectionCharacters: 10,
                               moved: true, atEnd: true, section: 1))
        model.handle(.ready)
        model.handle(.position(page: 0, pages: 1, xpath: "/html/body/p[1]", vertical: true, characters: 0, sectionCharacters: 10,
                               moved: true, atEnd: false, section: 2))
        model.flushProgress()
        #expect(try lastQueued(outbox)?.pageNum == 2, "in the last section, not read")
    }

    /// Facing pages with an even count: the last page is on the right, so the left one shown is
    /// pages − 2; the page says it's the end.
    @Test func aSpreadEndingOnTheRightIsRead() throws {
        let (model, outbox, _) = try model()
        model.goToSection(2)
        model.handle(.ready)
        model.handle(position(page: 0, pages: 4, atEnd: false))
        model.handle(position(page: 2, pages: 4, atEnd: true))
        model.flushProgress()
        #expect(try lastQueued(outbox)?.pageNum == 3)
    }

    /// Read to the end, then a page back in the last section: still read (and a new layout's
    /// report after paging past the end too).
    @Test func aPageBackAfterTheEndStaysRead() throws {
        let (model, outbox, _) = try model()
        model.goToSection(2)
        model.handle(.ready)
        model.handle(position(page: 3, pages: 4))
        model.handle(position(page: 2, pages: 4, xpath: "/html/body/p[30]", atEnd: false))
        model.flushProgress()
        #expect(try lastQueued(outbox)?.pageNum == 3)
        // Leaving the last section ends that.
        model.goToSection(1)
        model.handle(.ready)
        model.handle(position(page: 0, pages: 4, atEnd: false))
        model.flushProgress()
        #expect(try lastQueued(outbox)?.pageNum == 1)
    }

    @Test func pagingPastTheEndIsRead() throws {
        let (model, outbox, _) = try model()
        model.goToSection(2)
        model.handle(.ready)
        model.handle(.edge(forward: true))
        model.flushProgress()
        #expect(try lastQueued(outbox)?.pageNum == 3)
    }

    @Test func mangaKeepsItsRule() {
        #expect(LocalReadingProgress.pagesRead(forPage: 19, pages: 20) == 20, "a manga's last page is read")
        #expect(LocalReadingProgress.pagesRead(forPage: 19, pages: 20, isBook: true) == 19, "a book's last section is in progress")
        #expect(LocalReadingProgress.pagesRead(forPage: 20, pages: 20, isBook: true) == 20)
        #expect(LocalReadingProgress.pagesRead(forPage: 0, pages: 1, isBook: true) == 0, "a one-section book isn't read on opening")
    }
}

@Suite struct BookProgressRecordingTests {
    @Test func charactersReadFollowKavitaPages() {
        let index = BookTextIndex(sections: [0, 100, 50, 200])
        #expect(index.charactersRead(pagesRead: 0, pages: 4) == 0)
        #expect(index.charactersRead(pagesRead: 2, pages: 4) == 100)
        #expect(index.charactersRead(pagesRead: 4, pages: 4) == 350)
    }

    /// This device's own place reopens at its characters (a page can start inside a paragraph);
    /// Kavita's, or an older local place without characters, at the xpath.
    @MainActor @Test func startPlaceUsesTheDevicesCharacters() {
        let index = BookTextIndex(sections: [0, 100, 50, 200])
        let local = LocalReadingProgress(chapterId: 1, seriesId: 1, volumeId: 1, libraryId: 1, page: 3, pages: 4, updatedAt: .now,
                                         scrollId: "//p[2]", characters: 200)
        guard case let .place(xpath, fraction) = BookReaderModel.startPlace((3, "//p[2]"), local: local, index: index) else {
            Issue.record("expected a place"); return
        }
        #expect(xpath == "//p[2]" && fraction == 0.25)
        guard case .xpath("//p[9]") = BookReaderModel.startPlace((3, "//p[9]"), local: local, index: index) else {
            Issue.record("Kavita's newer place opens at its xpath"); return
        }
    }

    /// Opening a book and re-laying it out (settings, safe area) isn't reading: only positions
    /// after the reader moves reach Kavita, so reopening a finished volume can't mark it unread.
    @MainActor @Test func onlyPositionsAfterMovingAreRecorded() throws {
        let database = try AppDatabase.inMemory()
        let outbox = OutboxStore(database: database)
        let chapter = ReaderChapter(chapterId: 359, volumeId: 359, seriesId: 34, libraryId: 4, pages: 46, title: "1", seriesTitle: "そら")
        let model = BookReaderModel(
            chapter: chapter, nextChapter: nil,
            repository: BookRepository(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)) { _ in Data() },
            settingsStore: BookReaderSettingsStore(database: database), progressStore: ReadingProgressStore(database: database),
            outbox: outbox, lookup: nil, serverProgress: { _ in throw URLError(.notConnectedToInternet) }, syncNow: {}
        )
        func position(_ xpath: String, moved: Bool) -> BookWebEvent {
            .position(page: 0, pages: 3, xpath: xpath, vertical: true, characters: 0, sectionCharacters: 10, moved: moved)
        }
        model.handle(position("//body/div[1]/svg[1]", moved: false))
        model.handle(position("//body/div[1]", moved: false))
        model.flushProgress()
        #expect(try outbox.summary().pending == 0)
        model.handle(position("//body/div[1]/p[3]", moved: true))
        model.flushProgress()
        #expect(try outbox.summary().pending == 1)
    }

    /// The page laying itself out again (a late picture) reports where it is: shown, but not
    /// recorded as the reader's place, even after the reader has moved.
    @MainActor @Test func aRelaidPageIsntRecorded() throws {
        let database = try AppDatabase.inMemory()
        let outbox = OutboxStore(database: database)
        let chapter = ReaderChapter(chapterId: 359, volumeId: 359, seriesId: 34, libraryId: 4, pages: 46, title: "1", seriesTitle: "そら")
        let model = BookReaderModel(
            chapter: chapter, nextChapter: nil,
            repository: BookRepository(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)) { _ in Data() },
            settingsStore: BookReaderSettingsStore(database: database), progressStore: ReadingProgressStore(database: database),
            outbox: outbox, lookup: nil, serverProgress: { _ in throw URLError(.notConnectedToInternet) }, syncNow: {}
        )
        model.handle(.position(page: 2, pages: 3, xpath: "//body/div[1]/p[3]", vertical: true, characters: 5, sectionCharacters: 10, moved: true))
        model.flushProgress()
        model.handle(.position(page: 0, pages: 4, xpath: "", vertical: true, characters: 0, sectionCharacters: 10, moved: true, relaid: true))
        #expect(model.sectionPages == 4, "shown")
        model.flushProgress()
        let sent = try outbox.jobs(states: [.pending]).compactMap { try $0.decodePayload(KavitaProgressPayload.self).bookScrollId }
        #expect(sent == ["//body/div[1]/p[3]"], "the reader's place stays the one recorded")
    }

    /// A search jump is a look: the jump and Back record nothing; the place moves on only when
    /// reading continues from the jumped-to page (a page turn).
    @MainActor @Test func searchJumpsAndBackRecordNothingUntilReadingOn() throws {
        let database = try AppDatabase.inMemory()
        let outbox = OutboxStore(database: database)
        let chapter = ReaderChapter(chapterId: 359, volumeId: 359, seriesId: 34, libraryId: 4, pages: 46, title: "1", seriesTitle: "そら")
        let model = BookReaderModel(
            chapter: chapter, nextChapter: nil,
            repository: BookRepository(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)) { _ in Data() },
            settingsStore: BookReaderSettingsStore(database: database), progressStore: ReadingProgressStore(database: database),
            outbox: outbox, lookup: nil, serverProgress: { _ in throw URLError(.notConnectedToInternet) }, syncNow: {}
        )
        func position(_ xpath: String, moved: Bool) -> BookWebEvent {
            .position(page: 0, pages: 3, xpath: xpath, vertical: true, characters: 0, sectionCharacters: 10, moved: moved)
        }
        func queuedPlace() throws -> String? {
            try outbox.jobs(states: [.pending]).compactMap { try $0.decodePayload(KavitaProgressPayload.self).bookScrollId }.last
        }
        model.handle(position("//body/p[3]", moved: true))
        model.flushProgress()
        #expect(try queuedPlace() == "//body/p[3]")

        let hit = BookSearch.Hit(section: 0, run: 9, offset: 4, length: 2, before: "", match: "猫", after: "")
        model.jump(to: hit)
        model.handle(position("//body/p[40]", moved: false))
        model.flushProgress()
        #expect(try queuedPlace() == "//body/p[3]", "the jump recorded nothing")
        #expect(model.searchBack != nil)

        model.goBackFromSearch()
        model.handle(position("//body/p[3]", moved: false))
        model.flushProgress()
        #expect(try queuedPlace() == "//body/p[3]", "Back recorded nothing")

        model.jump(to: hit)
        model.handle(position("//body/p[40]", moved: false))
        model.nextPage()
        #expect(model.searchBack == nil, "reading on: Back goes")
        model.handle(position("//body/p[41]", moved: false))
        model.flushProgress()
        #expect(try queuedPlace() == "//body/p[41]", "reading on from there moves the place")
    }

    /// Time left in the chapter counts to where the next contents entry starts.
    @Test func charactersLeftInTheChapter() {
        // Sections of 100 characters; chapters start at sections 0, 2 and 5.
        let index = BookTextIndex(sections: Array(repeating: 100, count: 6))
        #expect(index.charactersLeftInChapter(read: 130, section: 1, chapterStarts: [0, 2, 5]) == 70)
        #expect(index.charactersLeftInChapter(read: 250, section: 2, chapterStarts: [0, 2, 2, 5]) == 250, "to section 5")
        #expect(index.charactersLeftInChapter(read: 560, section: 5, chapterStarts: [0, 2, 5]) == 40, "the last chapter ends with the book")
        #expect(index.charactersLeftInChapter(read: 130, section: 1, chapterStarts: [0]) == nil, "one chapter: nothing to tell apart")
        #expect(index.charactersLeftInChapter(read: 130, section: 1, chapterStarts: []) == nil)
    }
}

/// Turning on while the next section loads: the page still showing is the last section's,
/// and its edge again mustn't skip a section or mark the book read.
@MainActor @Suite struct BookSectionTurnTests {
    func model() throws -> (BookReaderModel, OutboxStore) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "epub-\(UUID().uuidString)")
        try BookRepository.unpack(try TestEpub.zip(TestEpub.files()), into: folder)
        let database = try AppDatabase.inMemory()
        let outbox = OutboxStore(database: database)
        let chapter = ReaderChapter(chapterId: 359, volumeId: 359, seriesId: 34, libraryId: 4, pages: 3, title: "1", seriesTitle: "そら")
        let model = BookReaderModel(
            chapter: chapter, nextChapter: nil,
            repository: BookRepository(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)) { _ in Data() },
            settingsStore: BookReaderSettingsStore(database: database), progressStore: ReadingProgressStore(database: database),
            outbox: outbox, lookup: nil, serverProgress: { _ in throw URLError(.notConnectedToInternet) }, syncNow: {}
        )
        model.package = try EpubPackage.parse(folder: folder)
        return (model, outbox)
    }

    @Test func aSecondTurnWhileTheNextSectionLoadsIsIgnored() throws {
        let (model, _) = try model()
        model.handle(.edge(forward: true))
        #expect(model.spineIndex == 1)
        model.handle(.edge(forward: true))
        #expect(model.spineIndex == 1, "the old page's edge again: not one more section")
        model.handle(.ready)
        model.handle(.edge(forward: true))
        #expect(model.spineIndex == 2, "once it's shown, turning on works")
    }

    @Test func aSecondTurnIntoTheLastSectionDoesntMarkTheBookRead() throws {
        let (model, outbox) = try model()
        model.handle(.edge(forward: true))
        model.handle(.ready)
        model.handle(.edge(forward: true))
        model.handle(.edge(forward: true))
        #expect(!model.reachedEnd)
        model.flushProgress()
        #expect(try outbox.jobs(states: [.pending]).compactMap { try $0.decodePayload(KavitaProgressPayload.self).pageNum }.allSatisfy { $0 < 2 },
                "not read to the end")
    }

    /// However long the next section takes to open (its pictures), a late edge from the section
    /// before isn't this one's: no time limit lets it through.
    @Test func anEdgeFromTheSectionBeforeIsNeverTakenForThisOnes() throws {
        let (model, _) = try model()
        model.handle(.edge(forward: true, section: 0))
        #expect(model.spineIndex == 1)
        model.handle(.edge(forward: true, section: 0))
        #expect(model.spineIndex == 1, "while it loads")
        model.handle(.ready)
        model.handle(.edge(forward: true, section: 0))
        #expect(model.spineIndex == 1, "after it's shown too")
        model.handle(.edge(forward: true, section: 1))
        #expect(model.spineIndex == 2, "its own edge turns on")
    }

    /// A load that fails leaves the reader on the section still showing (the page turns again:
    /// `BookTurnRecoveryTests`), and turning on from it tries again.
    @Test func aFailedLoadLeavesTheSectionShowing() throws {
        let (model, _) = try model()
        model.handle(.edge(forward: true, section: 0))
        model.handle(.failed("gone"))
        #expect(model.spineIndex == 0 && !model.isLoadingSection)
        model.handle(.edge(forward: true, section: 0))
        #expect(model.spineIndex == 1)
    }

    /// A load stopped by the next one asked for isn't a failure (it would go back a section).
    @Test func aLoadReplacedByTheNextIsntAFailure() {
        #expect(BookWebController.wasReplaced(URLError(.cancelled)))
        #expect(BookWebController.wasReplaced(NSError(domain: "WebKitErrorDomain", code: 102)))
        #expect(!BookWebController.wasReplaced(URLError(.fileDoesNotExist)))
    }
}

/// The page's process ending while a section opens: it opens again at the place asked for, until
/// that section has reported where it is. Twice in a row too (the second load's end), and not at
/// the section's start, which would then be saved as the place.
@MainActor @Suite struct BookAskedPlaceTests {
    @Test func aPageThatEndsWhileOpeningKeepsThePlaceAskedFor() throws {
        let (model, _, _) = try BookEndTests().model()
        model.open(section: 1, at: .xpath("/html/body/p[7]"))
        // The section loaded (the web view has handed its place to the page), then the process ended.
        model.processEnds = [:]
        model.handle(.processEnded(opening: nil))
        let asked = BookReaderModel.Position.xpath("/html/body/p[7]").script
        #expect(model.openedAt == asked && model.spineIndex == 1)
        // And again: the second load ended too, before any position.
        model.processEnds = [:]
        model.handle(.processEnded(opening: nil))
        #expect(model.openedAt == asked)
        // A late report of the section before isn't this one's first position.
        model.handle(.position(page: 0, pages: 4, xpath: "/html/body/p[1]", vertical: true, characters: 0, sectionCharacters: 10,
                               moved: false, atEnd: false, section: 0))
        model.processEnds = [:]
        model.handle(.processEnded(opening: nil))
        #expect(model.openedAt == asked, "still the place asked for")
        // This section says where it is: from then on its own place is what counts.
        model.handle(.position(page: 2, pages: 4, xpath: "/html/body/p[7]", vertical: true, characters: 0, sectionCharacters: 10,
                               moved: false, atEnd: false, section: 1))
        model.processEnds = [:]
        model.handle(.processEnded(opening: nil))
        #expect(model.openedAt == asked, "its own place now (the same one here)")
        model.handle(.position(page: 3, pages: 4, xpath: "/html/body/p[9]", vertical: true, characters: 0, sectionCharacters: 10,
                               moved: true, atEnd: true, section: 1))
        model.processEnds = [:]
        model.handle(.processEnded(opening: nil))
        #expect(model.openedAt == BookReaderModel.Position.xpath("/html/body/p[9]").script, "where it got to, not the place first asked for")
    }
}

