import Anki
import AppCommon
import AudiobookshelfKit
import Core
import Dictionary
import Foundation
import ImageIO
import KavitaKit
import Names
import Lookup
import OCR
import Observation
import Readers

/// The Reader's services: the shared ones (`common`: storage, outbox, dictionaries,
/// lookup, mining) plus Kavita, the manga and book readers and OCR. Both this and
/// `common` are put in the SwiftUI environment; shared screens read `common`.
@Observable
final class AppEnvironment {
    let common: CommonEnvironment
    let pageCache: PageCacheStore
    /// The reader storage folder, and the active Kavita server's root in it (`ReaderNamespace`):
    /// the first server's is the folder itself, others' `Servers/<key>`.
    let storageBase: URL
    let storageRoot: StorageRoot
    /// Changes when Yomu switches to another Kavita server or account: a reader still open
    /// (another server's book, whose place can't be kept) closes.
    private(set) var serverGeneration = 0
    let pages: MangaPageRepository
    let kavitaLibrary: KavitaLibraryRepository
    /// Bookmarks and highlights (kept on Kavita).
    let readerMarks: ReaderMarkStore
    /// Kavita's Want to Read, per account.
    let wantToRead: WantToReadStore
    /// Kavita's collections, per account.
    let collections: CollectionStore
    /// Kavita's reading lists, per account.
    let readingLists: ReadingListStore
    let readingProgress: ReadingProgressStore
    let readerSettings: MangaReaderSettingsStore
    let ocrModels: OCRModelStore
    let ocr: OCRService
    let books: BookRepository
    /// Fonts the reader added for books (this device only).
    let bookFonts: BookFontLibrary
    let bookSettings: BookReaderSettingsStore
    let libraryVisibility: LibraryVisibilityStore
    let downloader: VolumeDownloader
    let autoDownloads: AutoDownloadManager
    /// Read-along: Audiobookshelf sign-in (refreshed once for every client) and the pairs.
    let audiobookshelfTokens: AudiobookshelfTokens
    let readAlongPairs: ReadAlongStore
    /// Read-along audiobook downloads (one per book), kept by the app across screens.
    @ObservationIgnored private(set) lazy var readAlongDownloads = ReadAlongDownloads(folder: ReadAlongAudio.folder) { [weak self] itemId in
        await self?.readAlongAudioRequest(itemId: itemId)
    }

    /// The request for a paired audiobook's single audio file, and its extension.
    private func readAlongAudioRequest(itemId: String) async -> (request: URLRequest, fileExtension: String)? {
        guard let client = audiobookshelfClient(), let item = try? await client.item(id: itemId),
              let whole = AudiobookshelfEpisode.wholeBook(item), let file = whole.audioFile,
              let request = try? await client.audioRequest(itemId: itemId, ino: file.ino) else { return nil }
        return (request, file.fileExtension)
    }
    /// Each EPUB volume's characters, for the library's progress (`BookLengthCounter`).
    let bookLengths: BookLengths
    @ObservationIgnored private var counter: BookLengthCounter?
    /// Counts Japanese books' characters (Settings ▸ Advanced ▸ Character Counts).
    var bookCounter: BookLengthCounter {
        if let counter { return counter }
        let made = BookLengthCounter(environment: self)
        counter = made
        return made
    }
    /// Where the read-along audio was, for resuming offline.
    let listenProgress: WatchProgressStore
    /// Read-along listening reported to Audiobookshelf as sessions (as "Yomu").
    let sessions: ListeningSessionReporter
    /// Libraries turned off in Settings → Libraries.
    private(set) var hiddenLibraries: Set<Int> = []
    /// The last Kavita refresh couldn't reach the server (the device may still be online).
    var kavitaUnreachable = false

    /// Offline or Kavita out of reach: the Library shows only series with downloads.
    var isLibraryOffline: Bool { !common.reachability.isOnline || kavitaUnreachable }

    /// Series with at least one volume on the device.
    var downloadedSeriesIds: Set<Int> {
        Set(downloader.records.values.filter { $0.state == .done }.compactMap { VolumeDownloader.extra($0)?.seriesId })
    }

    /// Records whether a Kavita refresh reached the server.
    func noteKavitaRefresh(error: (any Error)?) {
        switch error as? ConnectionError {
        case .unreachable?, .timeout?, .tls?: kavitaUnreachable = true
        default: if error == nil { kavitaUnreachable = false }
        }
    }
    /// The tab showing (menu shortcuts ⌘1–⌘4 switch it).
    var selectedTab = AppTab.library { didSet { tabRequests &+= 1 } }
    /// Bumped by every switch, to the same tab too: the Mac's sidebar follows it from a library row.
    private(set) var tabRequests = 0
    /// A library picked in the iPad's sidebar: the Library tab opens it.
    var requestedLibrary: KavitaLibrary?
    /// On the Mac, the volume being read in the main window (replacing the tabs while it's open).
    var readingSession: ReaderSession?
    /// A volume to open from a link (Kiku's Read in Yomu): the reader in front takes it, else
    /// the root view presents it.
    var requestedReader: ReaderSession?
    /// Whether a reader is showing (set by `ReaderContainer`).
    var readerIsOpen = false
    /// Why a link couldn't be opened.
    var linkProblem: String?
    /// Audiobook times from links, by item, for read-along to start at (once).
    @ObservationIgnored var linkedListening: [String: Double] = [:]
    @ObservationIgnored private var started = false

    // The shared services the Reader's own screens use.
    var database: AppDatabase { common.database }
    var secrets: any SecretStore { common.secrets }
    var accounts: AccountStore { common.accounts }
    var outbox: OutboxStore { common.outbox }
    var http: HTTPClient { common.http }
    var lookup: LookupService { common.lookup }
    var serverAccounts: [ServerKind: ServerAccount] { common.serverAccounts }
    var startupError: String? { common.startupError }
    func syncNow(retryWaiting: Bool = false) { common.syncNow(retryWaiting: retryWaiting) }

    /// Marks volumes or chapters read or unread (the series page's menus): this device's place
    /// at once, then Kavita through the outbox, the same way reading reports it (all pages
    /// read, or none).
    /// Mark as Read / Unread: on the device at once, to Kavita through its mark endpoints (not
    /// counted as reading anywhere). `wholeSeries`: every chapter given, sent as one series mark.
    func setRead(_ chapters: [KavitaChapter], series: KavitaSeries, _ read: Bool, wholeSeries: Bool = false) {
        let marking = KavitaReadMarking(database: database, outbox: outbox)
        let marked = chapters.map { KavitaReadMarking.Chapter(chapterId: $0.id, volumeId: $0.volumeId, pages: $0.pages) }
        if wholeSeries {
            try? marking.markSeries(read, marked, seriesId: series.id, libraryId: series.libraryId, account: readerMarkAccount())
        } else {
            try? marking.mark(read, marked, seriesId: series.id, libraryId: series.libraryId, account: readerMarkAccount())
        }
        syncNow()
    }

    init(
        database: AppDatabase, secrets: any SecretStore, mediaDirectory: URL, cacheDirectory: URL,
        dictionaryDirectory: URL, ocrModelDirectory: URL, startupError: String? = nil,
        sendsProgress: Bool = true, sendsMarks: Bool? = nil, sendsCards: Bool = true, sharedSetup: SharedSetup? = nil,
        http: HTTPClient? = nil
    ) {
        let marks = ReaderMarkStore(database: database)
        let wants = WantToReadStore(database: database)
        let collectionStore = CollectionStore(database: database)
        let readingListStore = ReadingListStore(database: database)
        let http = http ?? HTTPClient()
        let tokens = AudiobookshelfTokens(secrets: secrets)
        audiobookshelfTokens = tokens
        let common = CommonEnvironment(
            database: database, secrets: secrets, mediaDirectory: mediaDirectory, dictionaryDirectory: dictionaryDirectory,
            http: http, startupError: startupError, sendsCards: sendsCards, sharedSetup: sharedSetup,
            appHandlers: { context in
                let makeKavita = Self.kavitaClientFactory(accounts: context.accounts, secrets: context.secrets, http: context.http)
                // Bookmarks and highlights live on Kavita; UI tests can send them without progress.
                let signedIn: @Sendable () -> String? = { [accounts = context.accounts] in
                    (try? accounts.account(.kavita)).flatMap { $0 }.map(ReaderMarkStore.accountKey)
                }
                let markHandlers: [any OutboxHandler] = (sendsMarks ?? sendsProgress) ? [
                    KavitaReaderMarkHandler(store: marks, account: signedIn, makeClient: makeKavita),
                    KavitaWantToReadHandler(store: wants, features: marks, account: signedIn, makeClient: makeKavita),
                    KavitaCollectionHandler(store: collectionStore, features: marks, outbox: OutboxStore(database: database), account: signedIn, makeClient: makeKavita),
                    KavitaReadingListHandler(store: readingListStore, features: marks, outbox: OutboxStore(database: database), account: signedIn, makeClient: makeKavita),
                ] + (sendsProgress ? [] : [KavitaProgressHandler(account: signedIn, sendsPageTurns: false, progress: ReadingProgressStore(database: database),
                                        outbox: OutboxStore(database: database), makeClient: makeKavita)]) : []
                guard sendsProgress else { return markHandlers }
                let audiobookshelf = AudioServers.audiobookshelfClientFactory(accounts: context.accounts, tokens: tokens, http: context.http)
                return [
                    KavitaProgressHandler(account: signedIn, progress: ReadingProgressStore(database: database), outbox: OutboxStore(database: database),
                                          makeClient: Self.kavitaClientFactory(accounts: context.accounts, secrets: context.secrets, http: context.http)),
                    // Read-along listening moves the audiobook's place too, and counts as listening.
                    AudiobookshelfProgressHandler(makeClient: audiobookshelf),
                    AudiobookshelfSessionHandler(makeClient: audiobookshelf),
                ] + markHandlers
            }
        )
        self.common = common
        sessions = ListeningSessionReporter(outbox: common.outbox, device: .current(clientName: "Yomu"),
                                            syncNow: { common.syncNow() })
        // Yomu green (its AccentColor), with dark text on filled buttons.
        common.lookup.accent = ("#3FC98F", "#04261A")
        kavitaLibrary = KavitaLibraryRepository(database: database)
        readerMarks = marks
        wantToRead = wants
        collections = collectionStore
        readingLists = readingListStore
        readAlongPairs = ReadAlongStore(database: database)
        bookLengths = BookLengths(database: database)
        listenProgress = WatchProgressStore(database: database)
        readingProgress = ReadingProgressStore(database: database)
        readerSettings = MangaReaderSettingsStore(database: database)
        storageBase = cacheDirectory
        let active = try? database.reader.read { try ReaderNamespace.active($0) }
        let activeFolder = active?.folder ?? ""
        storageRoot = StorageRoot(activeFolder.isEmpty ? cacheDirectory : cacheDirectory.appending(path: activeFolder),
                                  generation: active?.generation ?? 0)
        serverGeneration = active?.generation ?? 0
        pageCache = PageCacheStore(database: database, root: storageRoot)
        ocrModels = OCRModelStore(directory: ocrModelDirectory)
        ocr = OCRService(cache: OCRCache(database: database), storeDirectory: ocrModelDirectory)

        let makeKavita = Self.kavitaClientFactory(accounts: common.accounts, secrets: secrets, http: http,
                                                  server: (database, storageRoot))
        pages = MangaPageRepository(cache: pageCache) { (try? makeKavita()).flatMap { $0 }.map(KavitaPageSource.init) }
        books = BookRepository(root: storageRoot) { chapterId in
            guard let client = try makeKavita() else { throw BookRepository.BookError.unavailable }
            return try await client.downloadChapter(chapterId: chapterId)
        }
        bookSettings = BookReaderSettingsStore(database: database)
        bookFonts = BookFontLibrary(folder: cacheDirectory.appending(path: "Fonts"), store: BookFontStore(database: database))
        libraryVisibility = LibraryVisibilityStore(database: database)
        downloader = VolumeDownloader(store: common.downloads, database: database, pages: pages, pageCache: pageCache,
                                      books: books, ocr: ocr, reachability: common.reachability)
        autoDownloads = AutoDownloadManager(store: AutoDownloadSettingsStore(database: database), library: kavitaLibrary,
                                            progress: readingProgress, downloader: downloader, reachability: common.reachability,
                                            makeClient: { (try? makeKavita()).flatMap { $0 } })
    }

    static func live() -> AppEnvironment {
        #if DEBUG
        if let uiTest = uiTest() { return uiTest }
        #endif
        let support = SetupTestData.support()
        let media = support.appending(path: "OutboxMedia")
        // Pages and books live in Application Support: iOS may purge Caches when storage is
        // low, which would take downloaded volumes with it. Not backed up (it's all on Kavita).
        let movedFromCaches = FileManager.default.fileExists(atPath: URL.cachesDirectory.appending(path: "Pages").path(percentEncoded: false))
        let caches = Self.readerStorage(support: support)
        let dictionaries = support.appending(path: "Dictionaries")
        let ocrModels = support.appending(path: "OCRModels")
        let secrets = SetupTestData.secrets(database: support.appending(path: "Database"))
        do {
            let database = try AppDatabase.onDisk(directory: support.appending(path: "Database"))
            #if DEBUG
            let sendsProgress = !DevSetup.holdsProgress()
            #else
            let sendsProgress = true
            #endif
            let environment = AppEnvironment(database: database, secrets: secrets, mediaDirectory: media,
                                             cacheDirectory: caches, dictionaryDirectory: dictionaries, ocrModelDirectory: ocrModels,
                                             sendsProgress: sendsProgress, sharedSetup: SetupTestData.sharedSetup())
            // The old cache folder is gone; drop its index rows so sizes are right.
            if movedFromCaches { try? environment.pageCache.clear() }
            #if DEBUG
            if DevSetup.isRequested {
                environment.common.setup.finish()
                Task { await environment.applyDevSetup() }
            }
            #endif
            return environment
        } catch {
            // Keep the app usable so the error can be seen; nothing written this session persists.
            return AppEnvironment(
                database: try! AppDatabase.inMemory(), secrets: secrets, mediaDirectory: media,
                cacheDirectory: caches, dictionaryDirectory: dictionaries, ocrModelDirectory: ocrModels,
                startupError: "Couldn't open the database: \(error.localizedDescription)"
            )
        }
    }

    /// The folder for pages and books, created and excluded from backup. Removes the
    /// cache folders used before downloads existed (only re-downloadable cache).
    private static func readerStorage(support: URL) -> URL {
        var folder = support.appending(path: "ReaderStorage", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        for old in ["Pages", "Books"] {
            try? FileManager.default.removeItem(at: URL.cachesDirectory.appending(path: old))
        }
        return folder
    }

    #if DEBUG
    /// UI tests pass a Kavita server and/or dictionary zips through the environment.
    /// Everything lives in memory or a temporary folder and progress is never sent,
    /// so test runs can't change real data.
    private static func uiTest() -> AppEnvironment? {
        let env = ProcessInfo.processInfo.environment
        // UITEST_KAVITA_STANDIN=<page image path>: a stand-in Kavita with one manga chapter of
        // that page twice, its text already read (UITestKavitaTransport); no server or models.
        let standInPage = env["UITEST_KAVITA_STANDIN"]
        let kavitaURL = standInPage != nil ? (try? ServerURL.parse(UITestKavitaTransport.baseURL))
            : env["UITEST_KAVITA_URL"].flatMap { try? ServerURL.parse($0) }
        let kavitaKey = standInPage != nil ? "uitest-key" : env["UITEST_KAVITA_KEY"]
        // Dictionaries and OCR models can be handed in without Kavita.
        // Paths separated by "|" (the simulator can read files the test runner wrote).
        let dictionaryZips = (env["UITEST_DICTIONARY_ZIPS"] ?? "").split(separator: "|").map { URL(filePath: String($0)) }
        guard (kavitaURL != nil && kavitaKey != nil) || !dictionaryZips.isEmpty || env["UITEST_STATS"] != nil else { return nil }
        let temp = URL.temporaryDirectory.appending(path: "UITest-\(UUID().uuidString)")
        // Cards are only sent when a test names a scratch deck; otherwise they stay queued.
        let ankiURL = env["UITEST_ANKI_URL"].flatMap { try? ServerURL.parse($0) }
        let ankiDeck = env["UITEST_ANKI_DECK"].flatMap { $0.isEmpty ? nil : $0 }
        let sendsCards = ankiURL != nil && ankiDeck != nil
        let ocrModels = env["UITEST_OCR_MODELS"].map { URL(filePath: $0) } ?? temp.appending(path: "OCRModels")
        let environment = AppEnvironment(
            database: try! AppDatabase.inMemory(), secrets: InMemorySecretStore(kavitaKey.map { [.kavitaAuthKey: $0] } ?? [:]),
            mediaDirectory: temp.appending(path: "Media"), cacheDirectory: temp,
            dictionaryDirectory: temp.appending(path: "Dictionaries"),
            // OCR models are large: tests point at an installed copy rather than downloading.
            ocrModelDirectory: ocrModels,
            // Bookmark tests send to the test account (and remove what they made).
            sendsProgress: false, sendsMarks: env["UITEST_SENDS_MARKS"] != nil, sendsCards: sendsCards,
            http: standInPage.map { HTTPClient(transport: UITestKavitaTransport(page: URL(filePath: $0))) }
        )
        if let kavitaURL {
            try? environment.accounts.save(ServerAccount(kind: .kavita, baseURL: kavitaURL, serverName: "Kavita"))
        }
        // After the account: saving it moves the reader to its server's rows (ReaderNamespace).
        if let standInPage { UITestKavitaTransport.prepare(environment.database, models: ocrModels, page: URL(filePath: standInPage)) }
        // UITEST_READER_TAPS="inverted", "off" or "doubletap": the manga reader's tap settings.
        // UITEST_READER_DIRECTION="leftToRight": the manga reader pages left to right.
        if env["UITEST_READER_TAPS"] != nil || env["UITEST_READER_DIRECTION"] != nil {
            var settings = MangaReaderSettings.default
            if let taps = env["UITEST_READER_TAPS"] {
                if let zones = ReaderTapZones(rawValue: taps) { settings.tapZones = zones }
                settings.doubleTapZooms = taps == "doubletap"
            }
            if let direction = env["UITEST_READER_DIRECTION"].flatMap(MangaReaderSettings.Direction.init(rawValue:)) {
                settings.direction = direction
            }
            try? environment.readerSettings.saveAsDefault(settings)
        }
        // UITEST_IMPORT_FONT=<path>: a font added as if from Files (the file importer can't be
        // driven in UI tests).
        if let font = env["UITEST_IMPORT_FONT"] { _ = try? environment.bookFonts.add(URL(filePath: font)) }
        // Read-along tests: Audiobookshelf (an API key) and Kaku. Only read from: progress isn't sent.
        if let url = env["UITEST_ABS_URL"].flatMap({ try? ServerURL.parse($0) }), let key = env["UITEST_ABS_KEY"] {
            try? environment.secrets.setSecret(key, for: .audiobookshelfToken)
            try? environment.accounts.save(ServerAccount(kind: .audiobookshelf, baseURL: url, serverName: "Audiobookshelf"))
        }
        if let url = env["UITEST_KAKU_URL"].flatMap({ try? ServerURL.parse($0) }), let token = env["UITEST_KAKU_TOKEN"] {
            try? environment.secrets.setSecret(token, for: .kakuAPIToken)
            try? environment.accounts.save(ServerAccount(kind: .kaku, baseURL: url, serverName: "Kaku"))
        }
        if sendsCards, let ankiURL, let ankiDeck {
            try? environment.accounts.save(ServerAccount(kind: .anki, baseURL: ankiURL, serverName: "AnkiConnect"))
            var settings = AnkiSettings.default
            settings.deck = ankiDeck
            settings.tags = ["amatsubame", "amatsubame-test"]
            try? environment.common.ankiSettings.save(settings)
        } else if let ankiURL {
            // Settings ▸ Anki's form only: a server saved, nothing sent (no scratch deck).
            try? environment.accounts.save(ServerAccount(kind: .anki, baseURL: ankiURL, serverName: "AnkiConnect"))
        }
        if let key = env["UITEST_ANKI_KEY"] { try? environment.secrets.setSecret(key, for: .ankiAPIKey) }
        environment.common.pendingDictionaryImports = dictionaryZips
        if env["UITEST_STATS"] != nil { seedStats(environment.common.activity, kind: .reading) }
        // In-memory UI tests start set up.
        environment.common.setup.finish()
        return environment
    }
    #endif

    #if DEBUG
    /// A simulator for hands-on testing (`DevSetup`): the shared pieces, Audiobookshelf and Kaku
    /// for read-along, Kavita (`DEV_KAVITA_URL/KEY`) and the hidden libraries (`DEV_HIDDEN_LIBRARIES`).
    private func applyDevSetup() async {
        await DevSetup.applyCommon(common)
        await DevSetup.applyAudioServers(common, tokens: audiobookshelfTokens)
        if let url = DevSetup.value("DEV_KAVITA_URL"), let key = DevSetup.value("DEV_KAVITA_KEY") {
            let model = KavitaSettingsModel(environment: common)
            model.urlText = url
            model.authKey = key
            await model.testAndSave()
            DevSetup.log("Kavita", model.status)
        }
        for id in DevSetup.list("DEV_HIDDEN_LIBRARIES").compactMap(Int.init) {
            try? libraryVisibility.setHidden(id, hidden: true)
        }
        DevSetup.log("Done")
    }
    #endif

    static func preview() -> AppEnvironment {
        AppEnvironment(
            database: try! AppDatabase.inMemory(), secrets: InMemorySecretStore(),
            mediaDirectory: URL.temporaryDirectory.appending(path: "OutboxMedia"),
            cacheDirectory: URL.temporaryDirectory.appending(path: "Caches"),
            dictionaryDirectory: URL.temporaryDirectory.appending(path: "PreviewDictionaries"),
            ocrModelDirectory: URL.temporaryDirectory.appending(path: "PreviewOCRModels")
        )
    }

    func start() async {
        guard !started else { return }
        started = true
        // A book left open when Yomu last stopped takes its characters out of the names.
        await self.common.characterNames.launched(app: "yomu")
        async let common: Void = common.start()
        async let hidden: Void = observeHiddenLibraries()
        async let downloads: Void = downloader.start()
        async let downloadSettings: Void = observeDownloadSettings()
        async let server: Void = followKavitaAccount()
        #if DEBUG
        queueDebugDownloads()
        // READER_TAB=stats (or library, dictionary, settings; "search" still works) opens on that tab (live checks).
        let tabName = ProcessInfo.processInfo.environment["READER_TAB"].map { $0 == "search" ? "dictionary" : $0 }
        if let tab = tabName.flatMap(AppTab.init(rawValue:)) { selectedTab = tab }
        #endif
        autoDownloads.schedule(after: 5)
        _ = await (common, hidden, downloads, downloadSettings, server)
    }

    /// Another Kavita server (or account) signed in to: its local data becomes the active one
    /// (`ReaderNamespace.switchTo`), the last one's set aside, and the files' root follows.
    /// Signing out changes nothing; signing in again finds everything as it was.
    /// The switch itself happens as the account is saved (`AccountStore.save` →
    /// `ReaderNamespace.follow`, one transaction); this catches the app up. An account from
    /// before that (signed in when Yomu updated) is followed here. An error with one account
    /// doesn't end the loop: the client stays off (`kavitaClientFactory`) until it's caught up.
    private func followKavitaAccount() async {
        while !Task.isCancelled {
            do {
                for try await accounts in common.accounts.observeAll() {
                    guard let account = accounts[.kavita] else { continue }
                    do {
                        try await follow(account)
                    } catch {
                        AppLog.error(.servers, "Kavita: couldn't switch to that server's data: \(error.localizedDescription)")
                    }
                }
                return
            } catch {
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    func follow(_ account: ServerAccount) async throws {
        try await database.writer.write { db in _ = try ReaderNamespace.follow(account, db) }
        catchUpWithServer()
    }

    /// The app's side of a switch, once the database has made it: the files' root, the reader
    /// (another server's book, whose place can't be kept, closes) and the downloader.
    func catchUpWithServer() {
        guard let active = try? database.reader.read({ try ReaderNamespace.active($0) }),
              active.generation != storageRoot.generation else { return }
        storageRoot.set(active.folder.isEmpty ? storageBase : storageBase.appending(path: active.folder), generation: active.generation)
        serverGeneration = active.generation
        readingSession = nil
        downloader.serverSwitched()
    }

    /// Turning "Read Text on Downloaded Pages" back on picks up volumes still waiting for it.
    private func observeDownloadSettings() async {
        do {
            for try await _ in DownloadSettings.observe(database) {
                downloader.resumeTextReading()
            }
        } catch {}
    }

    private func observeHiddenLibraries() async {
        do {
            for try await value in libraryVisibility.observeHidden() {
                hiddenLibraries = value
            }
        } catch {}
    }

    #if DEBUG
    /// Live checks: READER_DOWNLOAD_CHAPTERS=<chapterId>:<seriesId>,… queues those downloads
    /// (series and volumes must be in the library cache).
    private func queueDebugDownloads() {
        let spec = ProcessInfo.processInfo.environment["READER_DOWNLOAD_CHAPTERS"] ?? ""
        for pair in spec.split(separator: ",") {
            let parts = pair.split(separator: ":").compactMap { Int($0) }
            guard parts.count == 2, let series = try? kavitaLibrary.cachedSeries(id: parts[1]),
                  let volumes = try? kavitaLibrary.cachedVolumes(seriesId: parts[1]) else { continue }
            for volume in volumes {
                for chapter in volume.chapters where chapter.id == parts[0] {
                    downloader.download(chapter, series: series, title: chapter.displayTitle(in: volume))
                }
            }
        }
        // READER_REMOVE_DOWNLOADS=<chapterId>,… (or "automatic") removes those downloads once loaded.
        let remove = ProcessInfo.processInfo.environment["READER_REMOVE_DOWNLOADS"] ?? ""
        guard !remove.isEmpty else { return }
        let ids = Set(remove.split(separator: ",").compactMap { Int($0) })
        Task {
            try? await Task.sleep(for: .seconds(2))
            for record in downloader.records.values {
                let automatic = VolumeDownloader.extra(record)?.isAutomatic == true
                if (remove == "automatic" && automatic) || ids.contains(Int(record.itemKey) ?? -1) {
                    await downloader.delete(record)
                }
            }
        }
    }
    #endif

    // MARK: Kavita and the readers

    /// Reads the saved account and key each time, so Settings changes apply immediately.
    /// With `server` (everything that writes the reader's local data: pages, books, downloads,
    /// the library), none until the active local data is this account's and the app has caught
    /// up with it (`catchUpWithServer`): a client of the new server never fills the old one's
    /// folder or rows. The outbox's jobs carry their own account and go without.
    private static func kavitaClientFactory(
        accounts: AccountStore, secrets: any SecretStore, http: HTTPClient,
        server: (database: AppDatabase, root: StorageRoot)? = nil
    ) -> @Sendable () throws -> KavitaClient? {
        {
            guard let account = try accounts.account(.kavita),
                  let key = try secrets.secret(for: .kavitaAuthKey) else { return nil }
            if let server {
                let active = try server.database.reader.read { try ReaderNamespace.active($0) }
                guard active.progressKey == ReaderMarkStore.accountKey(account), active.generation == server.root.generation else { return nil }
            }
            return KavitaClient(baseURL: account.baseURL, authKey: key, http: http)
        }
    }

    func kavitaClient() -> KavitaClient? {
        catchUpWithServer()
        return try? Self.kavitaClientFactory(accounts: accounts, secrets: secrets, http: http, server: (database, storageRoot))()
    }

    // MARK: Read-along servers

    func audiobookshelfClient() -> AudiobookshelfClient? {
        try? AudioServers.audiobookshelfClientFactory(accounts: accounts, tokens: audiobookshelfTokens, http: http)()
    }

    func kakuClient() -> KakuClient? { AudioServers.kakuClient(common) }

    func makeReader(_ chapter: ReaderChapter, next: ReaderChapter?, startPage: Int? = nil) -> MangaReaderModel {
        let model = MangaReaderModel(
            chapter: chapter, nextChapter: next, pages: pages, settingsStore: readerSettings,
            progressStore: readingProgress, outbox: outbox, ocr: ocr, lookup: lookup,
            syncNow: { [weak self] in self?.syncNow() }
        )
        model.activity = common.activity
        model.goals = common.goals
        model.opensAt = startPage
        #if DEBUG
        // UI tests: the manga reader opens on its last page (to reach the end of a volume).
        if startPage == nil, ProcessInfo.processInfo.environment["UITEST_READER_OPENS_AT_END"] != nil { model.opensAt = max(chapter.pages - 1, 0) }
        #endif
        if let account = readerMarkAccount() {
            model.bookmarks = PageBookmarks(chapter: chapter, account: account, store: readerMarks, outbox: outbox,
                                            syncNow: { [weak self] in self?.syncNow() },
                                            refresh: { [weak self] in
                                                try? await self?.refreshMarks(seriesId: chapter.seriesId, libraryId: chapter.libraryId, isBook: false)
                                            })
        }
        return model
    }

    // MARK: Bookmarks and highlights

    /// Whose marks are shown: the Kavita account signed in.
    /// A Kavita series for the character names dictionary: its AniList or MAL id when Kavita
    /// has one, its titles, and whether it's a light novel or a manga.
    func namedSeries(_ series: KavitaSeries) -> NamedSeries {
        let server = (try? common.accounts.account(.kavita))??.baseURL
        return NamedSeries(key: NamedSeries.key(service: "kavita", server: server, id: String(series.id)), title: series.name,
                           otherTitles: [series.localizedName].compactMap(\.self).filter { !$0.isEmpty }, type: .manga,
                           kind: series.isEpub ? .novel : .manga, aniListId: series.aniListId, malId: series.malId)
    }

    func readerMarkAccount() -> String? {
        (try? accounts.account(.kavita)).flatMap { $0 }.map(ReaderMarkStore.accountKey)
    }

    /// Brings a series' bookmarks and highlights up to date with Kavita. `chapters`: the book's
    /// volumes whose bookmarks to list.
    /// Brings Want to Read up to date with Kavita, and keeps its series for the shelf offline.
    func refreshWantToRead() async throws {
        guard let account = readerMarkAccount(), let client = kavitaClient() else { return }
        let listed = try await KavitaWantToReadSync(client: client, store: wantToRead, features: readerMarks, account: account).refresh()
        if let listed { try? kavitaLibrary.remember(listed) }
    }

    /// Whether Kavita has the series in Want to Read (the series page asks when it opens).
    func checkWantToRead(seriesId: Int) async throws {
        guard let account = readerMarkAccount(), let client = kavitaClient(),
              (try? readerMarks.isAvailable(.wantToRead, account: account)) ?? true else { return }
        try await KavitaWantToReadSync(client: client, store: wantToRead, features: readerMarks, account: account).check(seriesId: seriesId)
    }

    // MARK: Collections

    private func collectionSync() -> KavitaCollectionSync? {
        guard let account = readerMarkAccount(), let client = kavitaClient() else { return nil }
        let username = (try? accounts.account(.kavita)).flatMap { $0 }?.username
        return KavitaCollectionSync(client: client, store: collections, features: readerMarks, account: account, username: username)
    }

    /// The collection list (one request).
    func refreshCollections() async throws {
        try await collectionSync()?.refresh()
    }

    /// A collection's series, cached for its grid.
    func refreshSeries(of collection: CollectionRow) async throws {
        guard let sync = collectionSync() else { return }
        // Cached before the ids are merged: the grid follows the ids and reads the cache.
        let library = kavitaLibrary
        try await sync.series(of: collection) { try? library.remember($0) }
    }

    /// The own collections a series is in (the Collections sheet asks when it opens).
    func refreshMembership(of seriesId: Int) async throws {
        try await collectionSync()?.membership(of: seriesId)
    }

    // MARK: Reading lists

    private func readingListSync() -> KavitaReadingListSync? {
        guard let account = readerMarkAccount(), let client = kavitaClient() else { return nil }
        let username = (try? accounts.account(.kavita)).flatMap { $0 }?.username
        return KavitaReadingListSync(client: client, store: readingLists, features: readerMarks, account: account, username: username)
    }

    func refreshReadingLists() async throws {
        try await readingListSync()?.refresh()
    }

    /// A list's items (when it's opened). False when Kavita no longer has it.
    @discardableResult
    func refreshItems(of list: ReadingListRow) async throws -> Bool {
        try await readingListSync()?.items(of: list) ?? true
    }

    /// Why Yomu can never open a reading list's item here (nil: it can), as a `ReadingListSkip`;
    /// the libraries are read once per offer.
    func readingListSkipper() -> (ReadingListItemRow) -> String? {
        let hidden = hiddenLibraries
        let known = Set(((try? kavitaLibrary.cachedLibraries()) ?? []).map(\.id))
        return { item in
            if item.format == 4 { return ReadingListSkip.pdf }
            if item.format == 0 { return ReadingListSkip.images }
            if hidden.contains(item.libraryId) { return ReadingListSkip.hiddenLibrary }
            if !known.isEmpty, !known.contains(item.libraryId) { return ReadingListSkip.unknownLibrary }
            return nil
        }
    }

    /// A reader session for a chapter of any series (a reading list's item): from the cache, or
    /// fetched first. Throws why it can't open.
    func session(chapterId: Int, seriesId: Int) async throws -> ReaderSession {
        if let cached = session(chapterId: chapterId) { return cached }
        guard let client = kavitaClient() else { throw ReaderOpenError.message("Kavita isn't set up.") }
        do {
            if try kavitaLibrary.cachedSeries(id: seriesId) == nil, try await !kavitaLibrary.rememberSeries(id: seriesId, using: client) {
                throw ReaderOpenError.message("Its library isn't on this device yet: pull to refresh the Library, then try again.")
            }
            try await kavitaLibrary.refreshVolumes(seriesId: seriesId, using: client)
        } catch let error as ReaderOpenError {
            throw error
        } catch {
            throw ReaderOpenError.message("Couldn't reach Kavita, and it isn't on this device: \(error.localizedDescription)")
        }
        guard let session = session(chapterId: chapterId) else {
            throw ReaderOpenError.message("Kavita no longer has it.")
        }
        return session
    }

    /// Adds the series to Want to Read or removes it (sent to Kavita by the outbox).
    func setWantToRead(_ wanted: Bool, seriesId: Int) {
        guard let account = readerMarkAccount() else { return }
        try? wantToRead.set(wanted, seriesId: seriesId, account: account, outbox: outbox)
        syncNow()
    }

    func refreshMarks(seriesId: Int, libraryId: Int, isBook: Bool, chapters: [(chapterId: Int, volumeId: Int)] = []) async throws {
        guard let account = readerMarkAccount(), let client = kavitaClient() else { return }
        try await KavitaReaderMarkSync(client: client, store: readerMarks, outbox: outbox, account: account)
            .refresh(seriesId: seriesId, libraryId: libraryId, isBook: isBook, chapters: chapters)
        syncNow()
    }

    func makeBookReader(_ chapter: ReaderChapter, next: ReaderChapter?, start: (page: Int, xpath: String?)? = nil) -> BookReaderModel {
        let makeKavita = Self.kavitaClientFactory(accounts: accounts, secrets: secrets, http: http, server: (database, storageRoot))
        let http = http
        let model = BookReaderModel(
            chapter: chapter, nextChapter: next, repository: books, settingsStore: bookSettings,
            progressStore: readingProgress, outbox: outbox, lookup: lookup,
            serverProgress: { chapterId in
                guard let client = try makeKavita() else { throw BookRepository.BookError.unavailable }
                return try await client.progress(chapterId: chapterId)
            },
            chapterCover: { chapterId in
                guard let client = try? makeKavita() else { return nil }
                return try? await http.send(client.chapterCoverRequest(chapterId: chapterId)).data
            },
            syncNow: { [weak self] in self?.syncNow() }
        )
        model.activity = common.activity
        model.goals = common.goals
        model.lengths = bookLengths
        model.opensAt = start
        model.fonts = bookFonts
        if let account = readerMarkAccount() {
            model.marks = BookMarks(chapter: chapter, account: account, store: readerMarks, outbox: outbox,
                                    syncNow: { [weak self] in self?.syncNow() },
                                    refresh: { [weak self] in
                                        try? await self?.refreshMarks(seriesId: chapter.seriesId, libraryId: chapter.libraryId, isBook: true,
                                                                      chapters: [(chapterId: chapter.chapterId, volumeId: chapter.volumeId)])
                                    })
        }
        #if DEBUG
        model.auditsPages = ProcessInfo.processInfo.environment["UITEST_BOOK_AUDIT"] != nil
        // UI tests: the book opens in its last section (to reach the end of a volume).
        if start == nil, ProcessInfo.processInfo.environment["UITEST_READER_OPENS_AT_END"] != nil { model.opensAt = (max(chapter.pages - 1, 0), nil) }
        #endif
        // A paired, prepared book reads along with its audiobook.
        if let pair = try? readAlongPairs.pair(chapterId: chapter.chapterId), pair.alignmentVersion == ReadAlongCues.version,
           let data = pair.cues, let cues = ReadAlongCues(data: data), !cues.cues.isEmpty {
            // Off for this volume unless Kiku's Read in Yomu opened it, which turns it back on.
            let linked = linkedListening[pair.itemId] != nil
            if linked, !pair.readsAlong { try? readAlongPairs.setReadsAlong(chapterId: pair.chapterId, true) }
            model.readAlong = ReadAlongModel(pair: pair, cues: cues, reader: model, environment: self, isOn: pair.readsAlong || linked)
        }
        return model
    }
}

// MARK: Links

extension AppEnvironment {
    /// The scheme Kiku opens: `amatsubame-yomu://read-along?item=<Audiobookshelf item>&t=<seconds>`.
    static let linkSchemes: Set<String> = ["amatsubame-yomu"]

    /// Opens the volume paired with an audiobook at the time Kiku was playing: read-along takes
    /// the time when it starts (`linkedListening`) and opens at that sentence. No network is
    /// needed.
    func open(_ url: URL) {
        guard let scheme = url.scheme, Self.linkSchemes.contains(scheme), url.host() == "read-along",
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let itemId = query.first(where: { $0.name == "item" })?.value, !itemId.isEmpty else { return }
        let time = query.first { $0.name == "t" }?.value.flatMap(Double.init)
        let pairs = (try? readAlongPairs.pairs(itemId: itemId)) ?? []
        guard let session = pairs.lazy.compactMap({ self.session(chapterId: $0.chapterId) }).first else {
            linkProblem = pairs.isEmpty
                ? "This audiobook isn't paired with a book in Yomu yet. Open its EPUB volume and choose Read-Along ⋯ ▸ Pair with an Audiobook."
                : "The paired volume isn't in Yomu's library yet. Open the Library once while connected to Kavita."
            return
        }
        if let time { linkedListening[itemId] = time }
        selectedTab = .library
        requestedReader = session
    }

    /// A reader session for a volume, from the library cache.
    func session(chapterId: Int) -> ReaderSession? {
        guard let seriesId = try? kavitaLibrary.cachedSeriesId(chapterId: chapterId),
              let series = try? kavitaLibrary.cachedSeries(id: seriesId),
              let volumes = try? kavitaLibrary.cachedVolumes(seriesId: seriesId),
              let chapter = volumes.lazy.flatMap(\.chapters).first(where: { $0.id == chapterId }) else { return nil }
        let contents = KavitaSeriesContents(volumes: volumes)
        return ReaderSession(chapter: contents.readerChapter(chapter, series: series), series: series, contents: contents)
    }
}

/// Why a reading list's item can't be opened.
enum ReaderOpenError: LocalizedError {
    case message(String)
    var errorDescription: String? { switch self { case .message(let text): text } }
}

/// Why a reading list's item is passed over at the end of a volume, and how the passed-over
/// ones are summed up on the offer ("skipped 1 PDF · 2 in hidden libraries").
enum ReadingListSkip {
    static let pdf = "pdf", images = "images", hiddenLibrary = "hidden", unknownLibrary = "unknown"

    static func summary(_ reasons: [String]) -> String? {
        guard !reasons.isEmpty else { return nil }
        let order = [pdf, images, hiddenLibrary, unknownLibrary]
        let counts = Dictionary(reasons.map { ($0, 1) }, uniquingKeysWith: +)
        let parts = order.compactMap { reason -> String? in
            guard let n = counts[reason] else { return nil }
            switch reason {
            case pdf: return n == 1 ? "1 PDF" : "\(n) PDFs"
            case images: return n == 1 ? "1 image folder" : "\(n) image folders"
            case hiddenLibrary: return n == 1 ? "1 in a hidden library" : "\(n) in hidden libraries"
            default: return n == 1 ? "1 in a library you can't read here" : "\(n) in libraries you can't read here"
            }
        }
        return "skipped " + parts.joined(separator: " · ")
    }
}

extension AppEnvironment {
    /// The demo Kavita's sign-in, if its key changed with a reset (`DemoRenewal`).
    func renewDemo() async {
        await DemoRenewal.renew(common, kind: .kavita) {
            guard let client = kavitaClient() else { return .unknown }
            return await DemoRenewal.check { _ = try await client.testConnection() }
        } signIn: { config in
            guard let demo = config.kavita else { return false }
            let model = KavitaSettingsModel(environment: common)
            model.isDemo = true
            model.urlText = demo.url.absoluteString
            model.authKey = demo.apiKey
            await model.testAndSave()
            if case .ok = model.status { return true } else { return false }
        }
    }
}

#if DEBUG
/// UI tests (`UITEST_KAVITA_STANDIN`): a Kavita with one manga library, one series and one
/// chapter of two pages, both the given picture (the OCR fixture page), so reader tests run
/// without a server. A picture wider than tall is a wide page: two copies of the fixture side
/// by side, with the bubbles in each half. Anything else answers empty; progress is never sent (`sendsProgress: false`).
struct UITestKavitaTransport: HTTPTransport {
    static let baseURL = "https://kavita.uitest.invalid"
    static let library = "UI Test Manga", series = "UI Test Series"
    let page: URL

    /// The two pages' text, as if read already (the fixture's two speech bubbles, boxes measured
    /// on the picture), and stand-in model files so the reader asks the cache.
    static func prepare(_ database: AppDatabase, models: URL, page: URL) {
        let compiled = models.appending(path: "compiled")
        try? FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: compiled.appending(path: "vocab.txt").path(percentEncoded: false), contents: Data())
        for package in OCRModelStore.packages {
            try? FileManager.default.createDirectory(at: compiled.appending(path: "\(package).mlmodelc"), withIntermediateDirectories: true)
        }
        var blocks = [
            OCRBlock(box: NormalizedRect(x: 0.705, y: 0.082, width: 0.075, height: 0.035), text: "うん…カンペキ", vertical: false, kind: .bubbleText,
                     lines: [NormalizedRect(x: 0.715, y: 0.082, width: 0.04, height: 0.016), NormalizedRect(x: 0.705, y: 0.1, width: 0.075, height: 0.016)]),
            OCRBlock(box: NormalizedRect(x: 0.495, y: 0.37, width: 0.135, height: 0.045), text: "ダメ！そんなことしちゃだめなんだから", vertical: false, kind: .bubbleText,
                     lines: [NormalizedRect(x: 0.535, y: 0.37, width: 0.05, height: 0.014), NormalizedRect(x: 0.495, y: 0.385, width: 0.135, height: 0.014),
                             NormalizedRect(x: 0.505, y: 0.4, width: 0.115, height: 0.014)]),
        ]
        for index in blocks.indices { blocks[index].measured = TextLines.version }
        let size = Self.size(of: page)
        if size.width > size.height {
            // Each half is the fixture page: its boxes squeezed into the left half, and again in the right.
            func half(_ rect: NormalizedRect, _ start: Double) -> NormalizedRect {
                NormalizedRect(x: start + rect.x / 2, y: rect.y, width: rect.width / 2, height: rect.height)
            }
            blocks = [0.0, 0.5].flatMap { start in
                blocks.map { block in
                    var copy = block
                    copy.box = half(block.box, start)
                    copy.lines = block.lines?.map { half($0, start) }
                    return copy
                }
            }
        }
        let cache = OCRCache(database: database)
        for number in 0..<2 {
            try? cache.store(OCRPage(imageWidth: size.width, imageHeight: size.height, blocks: blocks), chapterId: 1, page: number)
        }
    }

    /// The picture's size in pixels (the fixture's when it can't be read).
    static func size(of page: URL) -> (width: Int, height: Int) {
        guard let source = CGImageSourceCreateWithURL(page as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return (991, 1400) }
        return (width, height)
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: Self.baseURL)!
        let path = url.path()
        let series = #"{"id":1,"name":"\#(Self.series)","libraryId":1,"format":1,"pages":2,"pagesRead":0}"#
        var body = Data("[]".utf8)
        var type = "application/json"
        switch path {
        case _ where path.hasSuffix("/api/Library/libraries"):
            body = Data(#"[{"id":1,"name":"\#(Self.library)","type":0}]"#.utf8)
        case _ where path.hasSuffix("/api/Series/v2"):
            body = Data("[\(series)]".utf8)
        case _ where path.hasSuffix("/api/Series/1"):
            body = Data(series.utf8)
        case _ where path.hasSuffix("/api/Series/volumes"):
            body = Data(#"[{"id":1,"seriesId":1,"name":"1","number":1,"pages":2,"pagesRead":0,"chapters":[{"id":1,"volumeId":1,"number":"1","sortOrder":1,"pages":2,"pagesRead":0,"isSpecial":false}]}]"#.utf8)
        case _ where path.hasSuffix("/api/Reader/chapter-info"):
            body = Data(#"{"seriesId":1,"volumeId":1,"libraryId":1,"seriesName":"\#(Self.series)","pages":2,"isSpecial":false,"libraryType":0,"seriesFormat":1}"#.utf8)
        case _ where path.hasSuffix("/api/Reader/file-dimensions"):
            let size = Self.size(of: page), wide = size.width > size.height
            let pages = (0..<2).map { #"{"pageNumber":\#($0),"width":\#(size.width),"height":\#(size.height),"isWide":\#(wide)}"# }
            body = Data("[\(pages.joined(separator: ","))]".utf8)
        case _ where path.hasSuffix("/api/Reader/get-progress"):
            body = Data(#"{"chapterId":1,"pageNum":0,"volumeId":1,"seriesId":1,"libraryId":1}"#.utf8)
        case _ where path.hasSuffix("/api/Reader/image"):
            body = (try? Data(contentsOf: page)) ?? Data()
            type = "image/jpeg"
        case _ where path.hasSuffix("/api/Server/server-info-slim"):
            body = Data(#"{"kavitaVersion":"0.8.6.0","isDocker":true}"#.utf8)
        case _ where path.contains("/api/Image/"):
            let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (Data(), response)
        default:
            break
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": type])!
        return (body, response)
    }
}
#endif
