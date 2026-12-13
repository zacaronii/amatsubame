import AppCommon
import AudiobookshelfKit
import Core
import Foundation
import JellyfinKit
import JimakuKit
import Observation

/// The Player's services: the shared ones (`common`: storage, outbox, dictionaries,
/// lookup, mining) plus Jellyfin browsing, playback progress and library visibility.
@Observable
final class PlayerEnvironment {
    let common: CommonEnvironment
    let watchProgress: WatchProgressStore
    let libraryVisibility: JellyfinLibraryVisibilityStore
    /// Whether each series has Japanese audio (Japanese Audio Only libraries).
    let audioChecks: JellyfinAudioCheckStore
    let transcripts: TranscriptStore
    let segments: MediaSegmentStore
    /// Subtitles found on Jimaku, per item (saved to Jellyfin through the outbox when the user asks).
    let localSubtitles: LocalSubtitleStore
    /// Jimaku and the id mapper go through this (a canned transport in UI tests).
    @ObservationIgnored var subtitleSearchHTTP: HTTPClient
    let downloader: EpisodeDownloader
    let identity: JellyfinClientIdentity
    /// Libraries turned off in Settings → Libraries.
    private(set) var hiddenLibraries: Set<String> = []
    /// Libraries showing only movies and shows with a Japanese audio track.
    private(set) var japaneseOnlyLibraries: Set<String> = []
    /// The tab showing (menu shortcuts ⌘1–⌘4 switch it).
    var selectedTab = PlayerTab.watch { didSet { tabRequests &+= 1 } }
    /// Bumped by every switch, to the same tab too: the Mac's sidebar follows it from a library row.
    private(set) var tabRequests = 0
    /// A series (or a library, from the sidebar) to open in the Watch tab.
    var openSeriesRequest: JellyfinItem?
    /// The Jellyfin libraries, as the Watch tab last loaded them (the iPad's and Mac's sidebar).
    var libraries: [JellyfinItem] = []
    /// Mac: the video playing in the main window, covering the tabs (one window for
    /// all videos, not one per video). iPhone and iPad present it full screen instead.
    var playingSession: PlaybackSession?
    /// The watch list (Jellyfin's Likes) of the signed-in account, as this device has it.
    private(set) var watchList: [WatchListItem] = []
    /// Settings ▸ Playback ▸ Watch List (on by default): off, no button, menu item or row, and
    /// no list request.
    private(set) var showsWatchList = true
    @ObservationIgnored let watchListStore: WatchListStore
    /// Remove from Continue Watching, with its Undo window.
    @ObservationIgnored private(set) lazy var continueWatchingRemoval = ContinueWatchingRemoval { [weak self] item in
        self?.clearResumePoint(item)
    }

    func openSeries(_ series: JellyfinItem) {
        selectedTab = .watch
        openSeriesRequest = series
    }
    @ObservationIgnored private var started = false

    init(database: AppDatabase, secrets: any SecretStore, mediaDirectory: URL, dictionaryDirectory: URL,
         downloadsDirectory: URL = URL.applicationSupportDirectory.appending(path: "Downloads"), backgroundDownloads: Bool = true,
         startupError: String? = nil, sendsProgress: Bool = true, sendsCards: Bool = true, sharedSetup: SharedSetup? = nil,
         http: HTTPClient = HTTPClient()) {
        // Made here on the main actor (it reads the device name); the outbox handler sends off it.
        let identity = JellyfinIdentity.make(secrets: secrets)
        self.identity = identity
        common = CommonEnvironment(
            database: database, secrets: secrets, mediaDirectory: mediaDirectory, dictionaryDirectory: dictionaryDirectory,
            http: http, startupError: startupError, sendsCards: sendsCards, sharedSetup: sharedSetup,
            appHandlers: { context in
                guard sendsProgress else { return [] }
                let makeClient = Self.jellyfinClientFactory(
                    accounts: context.accounts, secrets: context.secrets, identity: identity, http: context.http)
                let subtitles = LocalSubtitleStore(database: database)
                let accounts = context.accounts
                return [
                    JellyfinWatchListHandler(store: WatchListStore(database: database),
                                             account: { (try? accounts.account(.jellyfin)).flatMap { $0 }.map(ReaderMarkStore.accountKey) },
                                             makeClient: makeClient),
                    JellyfinProgressHandler(makeClient: makeClient),
                    JellyfinPlayedHandler(makeClient: makeClient, didSend: { itemId in
                        Task { @MainActor in NotificationCenter.default.post(name: .playbackDidClose, object: itemId) }
                    }),
                    JellyfinSubtitleHandler(makeClient: makeClient, didUpload: { upload in
                        let itemId = upload.itemId
                        Self.recordSubtitleUpload(upload, in: subtitles)
                        Task { @MainActor in
                            NotificationCenter.default.post(name: .localSubtitleUploaded, object: itemId)
                        }
                    }),
                ]
            }
        )
        // Miru purple (its AccentColor), with dark text on filled buttons.
        common.lookup.accent = ("#B98AF5", "#22103A")
        watchProgress = WatchProgressStore(database: database)
        watchListStore = WatchListStore(database: database)
        libraryVisibility = JellyfinLibraryVisibilityStore(database: database)
        audioChecks = JellyfinAudioCheckStore(database: database)
        transcripts = TranscriptStore(database: database)
        segments = MediaSegmentStore(database: database)
        localSubtitles = LocalSubtitleStore(database: database)
        subtitleSearchHTTP = common.http
        let makeClient = Self.jellyfinClientFactory(accounts: common.accounts, secrets: secrets, identity: identity, http: common.http)
        downloader = EpisodeDownloader(
            directory: downloadsDirectory, store: common.downloads, transcripts: transcripts, database: database,
            http: common.http, background: backgroundDownloads, makeClient: { (try? makeClient()) ?? nil })
    }

    static func live() -> PlayerEnvironment {
        #if DEBUG
        if let uiTest = uiTest() { return uiTest }
        #endif
        let support = SetupTestData.support()
        let media = support.appending(path: "OutboxMedia")
        let dictionaries = support.appending(path: "Dictionaries")
        let secrets = SetupTestData.secrets(database: support.appending(path: "Database"))
        do {
            let database = try AppDatabase.onDisk(directory: support.appending(path: "Database"))
            #if DEBUG
            let sendsProgress = !DevSetup.holdsProgress()
            #else
            let sendsProgress = true
            #endif
            let environment = PlayerEnvironment(database: database, secrets: secrets, mediaDirectory: media,
                                                dictionaryDirectory: dictionaries, sendsProgress: sendsProgress,
                                                sharedSetup: SetupTestData.sharedSetup())
            #if DEBUG
            if DevSetup.isRequested {
                environment.common.setup.finish()
                Task { await environment.applyDevSetup() }
            }
            // Live checks: PLAYER_IMPORT_DICTIONARIES="<zip>|<zip>" (inside the app's container on Mac).
            if let zips = ProcessInfo.processInfo.environment["PLAYER_IMPORT_DICTIONARIES"] {
                environment.common.pendingDictionaryImports = zips.split(separator: "|").map { URL(filePath: String($0)) }
            }
            #endif
            return environment
        } catch {
            // Keep the app usable so the error can be seen; nothing written this session persists.
            return PlayerEnvironment(database: try! AppDatabase.inMemory(), secrets: secrets, mediaDirectory: media,
                                     dictionaryDirectory: dictionaries,
                                     startupError: "Couldn't open the database: \(error.localizedDescription)")
        }
    }

    #if DEBUG
    /// UI tests run in memory (`UITEST_PLAYER=1`), optionally with dictionary zips, and never send cards.
    private static func uiTest() -> PlayerEnvironment? {
        let env = ProcessInfo.processInfo.environment
        guard env["UITEST_PLAYER"] != nil else { return nil }
        let temp = URL.temporaryDirectory.appending(path: "UITest-\(UUID().uuidString)")
        // UITEST_THEMES: signed in to a stand-in Jellyfin with one show that has openings and
        // endings (its page opens at launch).
        let themes = env["UITEST_THEMES"] != nil
        // UITEST_CONTINUE_WATCHING: signed in to a stand-in Jellyfin whose Continue Watching
        // holds two started videos, and which takes playback reports (so they're sent).
        let home = env["UITEST_CONTINUE_WATCHING"] != nil
        // UITEST_WATCH_LIST: a stand-in Jellyfin with three libraries (the third hidden in Miru),
        // one show already on the watch list (as if another app added it) and one in the hidden
        // library. UITEST_OFFLINE_FLAG=<path>: no connection while that file exists.
        let watchList = env["UITEST_WATCH_LIST"] != nil
        let transport: (any HTTPTransport)? = themes ? UITestJellyfinThemesTransport() : home ? UITestJellyfinHomeTransport()
            : watchList ? UITestJellyfinWatchListTransport(offlineFlag: env["UITEST_OFFLINE_FLAG"]) : nil
        let environment = PlayerEnvironment(
            database: try! AppDatabase.inMemory(), secrets: InMemorySecretStore(),
            mediaDirectory: temp.appending(path: "Media"), dictionaryDirectory: temp.appending(path: "Dictionaries"),
            downloadsDirectory: temp.appending(path: "Downloads"), backgroundDownloads: false,
            sendsProgress: home || watchList, sendsCards: false,
            http: transport.map { HTTPClient(transport: $0) } ?? HTTPClient()
        )
        if transport != nil {
            try? environment.common.secrets.setSecret("uitest", for: .jellyfinAccessToken)
            try? environment.common.accounts.save(ServerAccount(kind: .jellyfin, baseURL: URL(string: "https://jellyfin.uitest.invalid")!,
                                                                username: "uitest", userId: "uitest-user", serverName: "UI Test"))
        }
        if watchList { try? environment.libraryVisibility.setHidden("uitest-lib-hidden", hidden: true) }
        if themes, let series = try? JellyfinClient.decoder.decode(JellyfinItem.self, from: Data(UITestJellyfinThemesTransport.series.utf8)) {
            environment.openSeries(series)
        }
        if env["UITEST_TRANSCRIPT"] != nil {
            // A saved transcript, so Lines can be tested without Jellyfin.
            try? environment.transcripts.save(
                TranscriptInfo(itemId: "uitest-1", seriesId: nil, seriesName: "UI Test Show", title: "Pilot", season: 1, episode: 1,
                               mediaSourceId: "m", streamIndex: 1, runtime: 1400, lastPlayedAt: Date(), savedAt: Date()),
                lines: [(1, 3, "吾輩は猫である。"), (4, 6, "名前はまだ無い。"), (7, 9, "どこで生れたか\nとんと見当がつかぬ。")])
            // UITEST_TRANSCRIPT=2: a second episode, watched before it, to pick between.
            if env["UITEST_TRANSCRIPT"] == "2" {
                try? environment.transcripts.save(
                    TranscriptInfo(itemId: "uitest-2", seriesId: nil, seriesName: "Another Show", title: "Second", season: 1, episode: 2,
                                   mediaSourceId: "m", streamIndex: 1, runtime: 1400, lastPlayedAt: Date().addingTimeInterval(-3600),
                                   savedAt: Date()),
                    lines: [(1, 3, "親譲りの無鉄砲で"), (4, 6, "小供の時から損ばかりしている。")])
            }
        }
        if env["UITEST_STATS"] != nil { seedStats(environment.common.activity, kind: .watching) }
        #if os(iOS)
        // As if a TV were connected (the simulator can't attach one): the player shows the note.
        if env["UITEST_EXTERNAL_DISPLAY"] != nil { ExternalDisplay.shared.simulateConnected() }
        #endif
        // UITEST_PLAYER_LOOK="conceal,large,higher": the subtitles' look, set before the player opens.
        if let look = env["UITEST_PLAYER_LOOK"] {
            var settings = PlayerSettings.load(environment.common.database)
            settings.concealsSubtitles = look.contains("conceal")
            if look.contains("large") { settings.subtitleScale = 1.5 }
            if look.contains("higher") { settings.subtitleLift = 0.25 }
            try? settings.save(environment.common.database)
        }
        if env["UITEST_JIMAKU"] != nil {
            // Subtitle search against canned Jimaku answers, with a key already set.
            try? environment.common.secrets.setSecret("uitest", for: .jimakuAPIKey)
            environment.subtitleSearchHTTP = HTTPClient(transport: UITestJimakuTransport())
        }
        environment.common.pendingDictionaryImports = (env["UITEST_DICTIONARY_ZIPS"] ?? "")
            .split(separator: "|").map { URL(filePath: String($0)) }
        // In-memory UI tests start set up.
        environment.common.setup.finish()
        return environment
    }
    #endif

    #if DEBUG
    /// A simulator for hands-on testing (`DevSetup`): the shared pieces, Kaku, Jellyfin
    /// (`DEV_JELLYFIN_URL/USER/PASSWORD`) and the hidden libraries (`DEV_HIDDEN_LIBRARIES`).
    private func applyDevSetup() async {
        await DevSetup.applyCommon(common)
        await DevSetup.applyAudioServers(common, tokens: nil)
        if let url = DevSetup.value("DEV_JELLYFIN_URL"), let user = DevSetup.value("DEV_JELLYFIN_USER") {
            let model = JellyfinSettingsModel(environment: common)
            model.urlText = url
            model.username = user
            model.password = DevSetup.value("DEV_JELLYFIN_PASSWORD") ?? ""
            await model.signIn()
            DevSetup.log("Jellyfin", model.status)
        }
        for id in DevSetup.list("DEV_HIDDEN_LIBRARIES") {
            try? libraryVisibility.setHidden(id, hidden: true)
        }
        DevSetup.log("Done")
    }
    #endif

    static func preview() -> PlayerEnvironment {
        PlayerEnvironment(database: try! AppDatabase.inMemory(), secrets: InMemorySecretStore(),
                          mediaDirectory: URL.temporaryDirectory.appending(path: "PreviewMedia"),
                          dictionaryDirectory: URL.temporaryDirectory.appending(path: "PreviewDictionaries"),
                          downloadsDirectory: URL.temporaryDirectory.appending(path: "PreviewDownloads"), backgroundDownloads: false)
    }

    func start() async {
        guard !started else { return }
        started = true
        #if os(iOS)
        stopLeftoverPiPTranscode()
        #endif
        async let common: Void = common.start()
        async let hidden: Void = observeHiddenLibraries()
        async let japaneseOnly: Void = observeJapaneseOnlyLibraries()
        async let downloads: Void = downloader.start()
        async let settings: Void = observeWatchListSwitch()
        _ = await (common, hidden, japaneseOnly, downloads, settings)
    }

    private func observeHiddenLibraries() async {
        do {
            for try await value in libraryVisibility.observeHidden() {
                hiddenLibraries = value
            }
        } catch {}
    }

    private func observeWatchListSwitch() async {
        do {
            for try await settings in PlayerSettings.observe(common.database) where settings.showsWatchList != showsWatchList {
                showsWatchList = settings.showsWatchList
            }
        } catch {}
    }

    private func observeJapaneseOnlyLibraries() async {
        do {
            for try await value in libraryVisibility.observeJapaneseOnly() {
                japaneseOnlyLibraries = value
            }
        } catch {}
    }

    // MARK: Jellyfin

    /// Reads the saved account and token each time, so Settings changes apply immediately.
    /// Nil until signed in.
    private static func jellyfinClientFactory(
        accounts: AccountStore, secrets: any SecretStore, identity: JellyfinClientIdentity, http: HTTPClient
    ) -> @Sendable () throws -> JellyfinClient? {
        {
            guard let account = try accounts.account(.jellyfin), let userId = account.userId,
                  let token = try secrets.secret(for: .jellyfinAccessToken) else { return nil }
            return JellyfinClient(baseURL: account.baseURL, identity: identity,
                                  accessToken: token, userId: userId, http: http)
        }
    }

    /// Mined cards get the line as an animated GIF (Settings ▸ Watching ▸ Card Picture).
    var animatedCardPictures: Bool { PlayerSettings.load(common.database).cardPicture == .animated }

    /// Nil until a Jimaku API key is saved in Settings.
    func jimakuClient() -> JimakuClient? {
        guard let key = try? common.secrets.secret(for: .jimakuAPIKey), !key.isEmpty else { return nil }
        return JimakuClient(apiKey: key, http: subtitleSearchHTTP)
    }

    var animeIdMapper: AnimeIdMapper { AnimeIdMapper(http: subtitleSearchHTTP) }

    /// Kaku, for subtitles Jimaku lacks (its own sign-in until the apps can share one).
    func kakuClient() -> KakuClient? { AudioServers.kakuClient(common) }

    /// Clears an item's resume point (Remove from Continue Watching, once its Undo window
    /// closes): from this device's own place at once, then a stop at 0 to Jellyfin.
    func clearResumePoint(_ item: JellyfinItem) {
        let now = Date()
        try? watchProgress.save(LocalWatchProgress(itemId: item.id, seriesId: item.seriesId, position: 0,
                                                   duration: item.duration ?? 0, updatedAt: now))
        let report = ContinueWatchingRemoval.report(for: item, at: now)
        try? common.outbox.enqueue(report, kind: .jellyfinProgress, coalesceKey: report.coalesceKey)
        common.syncNow()
        NotificationCenter.default.post(name: .playbackDidClose, object: item.id)
    }

    // MARK: Watch list

    /// The signed-in Jellyfin account's key for the watch list (nil until signed in).
    var watchListAccount: String? {
        (try? common.accounts.account(.jellyfin)).flatMap { $0 }.map(ReaderMarkStore.accountKey)
    }

    /// Whether a show or film (or an episode's show) is on the watch list.
    func isWatchListed(_ item: JellyfinItem) -> Bool {
        guard showsWatchList, let target = item.watchListTarget else { return false }
        return watchList.contains { $0.id == target.id }
    }

    /// Adds a show or film to the watch list or removes it (an episode's menu acts on its show):
    /// at once here, then Jellyfin through the outbox.
    func setWatchListed(_ item: JellyfinItem, _ listed: Bool) {
        guard let target = item.watchListTarget, let account = watchListAccount else { return }
        try? watchListStore.set(listed, item: target, account: account, outbox: common.outbox)
        common.syncNow()
    }

    /// Takes an entry off the watch list as it is (a season or episode another app added, too).
    func removeFromWatchList(_ item: WatchListItem) {
        guard let account = watchListAccount else { return }
        try? watchListStore.set(false, item: item, account: account, outbox: common.outbox)
        common.syncNow()
    }

    /// Follows the account's list while Watch shows (the row, menus and pages read `watchList`).
    func observeWatchList(account: String?) async {
        guard let account else {
            watchList = []
            return
        }
        do {
            for try await items in watchListStore.observe(account: account) { watchList = items }
        } catch {}
    }

    /// Jellyfin's list, from the libraries not hidden in Miru (as search does).
    func refreshWatchList(libraries: [JellyfinItem]) async {
        guard showsWatchList, let client = jellyfinClient(), let account = watchListAccount else { return }
        let scope = LibrarySearch.scope(libraries: libraries, hidden: hiddenLibraries)
        try? await JellyfinWatchListSync(client: client, store: watchListStore, account: account).refresh(libraryIds: scope)
    }

    /// What Jellyfin said of a show or film when its page loaded.
    func noteWatchList(_ item: JellyfinItem, askedAt: Date) {
        guard showsWatchList, let client = jellyfinClient(), let account = watchListAccount else { return }
        try? JellyfinWatchListSync(client: client, store: watchListStore, account: account).note(item, askedAt: askedAt)
    }

    /// Marks an episode or movie watched or unwatched (its row's menu): this device's own place
    /// at once, then Jellyfin through the outbox. Unwatched also clears the resume point.
    func setWatched(_ item: JellyfinItem, _ watched: Bool) {
        let duration = item.duration ?? 0
        try? watchProgress.save(LocalWatchProgress(itemId: item.id, seriesId: item.seriesId, position: watched ? duration : 0,
                                                   duration: duration, updatedAt: Date()))
        let payload = JellyfinPlayedPayload(itemId: item.id, played: watched, markedAt: Date())
        try? common.outbox.enqueue(payload, kind: .jellyfinPlayed, coalesceKey: payload.coalesceKey)
        common.syncNow()
        // The lists read this device's progress again now, and Jellyfin's once it has the mark.
        NotificationCenter.default.post(name: .playbackDidClose, object: item.id)
    }

    #if os(iOS)
    /// The app was killed while picture in picture played a transcode: stop it now (best
    /// effort; Jellyfin also ends a transcode nobody fetches from, after a while).
    private func stopLeftoverPiPTranscode() {
        guard let id = UserDefaults.standard.string(forKey: PlaybackModel.pendingPiPTranscodeKey) else { return }
        UserDefaults.standard.removeObject(forKey: PlaybackModel.pendingPiPTranscodeKey)
        guard let client = jellyfinClient() else { return }
        Task { try? await client.stopTranscoding(playSessionId: id) }
    }
    #endif

    /// Jellyfin has the device's subtitle file: saved now. When it replaced a server file and the
    /// new one was seen, the device's copy names the new file from now on, so the next save
    /// replaces that one (the old path is gone, and may be the name the next upload gets).
    nonisolated static func recordSubtitleUpload(_ upload: JellyfinSubtitleUpload, in subtitles: LocalSubtitleStore, at date: Date = Date()) {
        if let old = upload.replacedPath, let new = upload.newPath {
            try? subtitles.moveServerPath(itemId: upload.itemId, from: old, to: new)
        }
        try? subtitles.markUploaded(itemId: upload.itemId, at: date)
    }

    func jellyfinClient() -> JellyfinClient? {
        try? Self.jellyfinClientFactory(accounts: common.accounts, secrets: common.secrets, identity: identity, http: common.http)()
    }
}

#if DEBUG
/// UI tests (`UITEST_THEMES`): a Jellyfin with one show of two seasons. The show has two
/// openings and an ending; its first season has an ending of its own.
private struct UITestJellyfinThemesTransport: HTTPTransport {
    static let series = #"{"Id":"uitest-series","Name":"UI Test Show","Type":"Series","ChildCount":2}"#

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: "https://jellyfin.uitest.invalid")!
        let path = url.path()
        let theme = { (id: String, name: String) in #"{"Id":"\#(id)","Name":"\#(name)","Type":"Video","MediaType":"Video","ExtraType":"ThemeVideo","RunTimeTicks":900000000}"# }
        let page = { (items: [String]) in #"{"Items":[\#(items.joined(separator: ","))],"TotalRecordCount":\#(items.count)}"# }
        let themeMedia = { (items: [String]) in #"{"ThemeVideosResult":\#(page(items)),"ThemeSongsResult":{"Items":[]}}"# }
        var status = 200
        var body = page([])
        if path.hasSuffix("/Items/uitest-series/ThemeMedia") {
            body = themeMedia([theme("uitest-ed1", "Ending"), theme("uitest-op2", "Opening 2"), theme("uitest-op1", "Opening")])
        } else if path.hasSuffix("/Items/uitest-s1/ThemeMedia") {
            body = themeMedia([theme("uitest-s1-ed", "Ending 2")])
        } else if path.hasSuffix("/ThemeMedia") {
            body = themeMedia([])
        } else if path.hasSuffix("/Items/uitest-series") {
            body = Self.series
        } else if path.hasSuffix("/Shows/uitest-series/Seasons") {
            body = page([#"{"Id":"uitest-s1","Name":"Season 1","Type":"Season","IndexNumber":1}"#,
                         #"{"Id":"uitest-s2","Name":"Season 2","Type":"Season","IndexNumber":2}"#])
        } else if path.hasSuffix("/Shows/uitest-series/Episodes") {
            let season = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "seasonId" }?.value ?? "uitest-s1"
            body = page([#"{"Id":"\#(season)-e1","Name":"First Episode","Type":"Episode","SeriesId":"uitest-series","SeriesName":"UI Test Show","IndexNumber":1,"ParentIndexNumber":\#(season == "uitest-s2" ? 2 : 1),"RunTimeTicks":14400000000}"#])
        } else if path.contains("/Images/") {
            status = 404
            body = ""
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        return (Data(body.utf8), response)
    }
}

/// UI tests (`UITEST_CONTINUE_WATCHING`): a Jellyfin with two started videos in Continue
/// Watching, one long enough to remove and a short one, and no libraries. A stop at 0 clears
/// that video's resume point, as Jellyfin does.
private final class UITestJellyfinHomeTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    /// Resume points, in ticks, by item id.
    private var resume = ["uitest-long": Int64(10 * 60) * 10_000_000, "uitest-short": Int64(60) * 10_000_000]

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: "https://jellyfin.uitest.invalid")!
        let path = url.path()
        var status = 200
        var body = #"{"Items":[],"TotalRecordCount":0}"#
        if path.hasSuffix("/Sessions/Playing/Stopped"),
           let data = request.httpBody,
           let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let id = report["ItemId"] as? String {
            lock.withLock { resume[id] = (report["PositionTicks"] as? NSNumber)?.int64Value ?? 0 }
            status = 204
            body = ""
        } else if path.hasSuffix("/UserItems/Resume") {
            let points = lock.withLock { resume }
            let items = [("uitest-long", "Long Episode", 24 * 60), ("uitest-short", "Short Clip", 2 * 60)]
                .compactMap { id, name, seconds -> String? in
                    guard let ticks = points[id], ticks > 0 else { return nil }
                    return #"{"Id":"\#(id)","Name":"\#(name)","Type":"Episode","SeriesName":"UI Test Show","IndexNumber":1,"ParentIndexNumber":1,"RunTimeTicks":\#(Int64(seconds) * 10_000_000),"UserData":{"PlaybackPositionTicks":\#(ticks),"Played":false}}"#
                }
            body = #"{"Items":[\#(items.joined(separator: ","))],"TotalRecordCount":\#(items.count)}"#
        } else if path.contains("/Items/") && path.contains("/Images/") {
            status = 404
            body = ""
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        return (Data(body.utf8), response)
    }
}

/// UI tests (`UITEST_WATCH_LIST`): Jellyfin's Likes as the watch list, kept in memory: set with
/// `POST`/`DELETE UserItems/{id}/Rating`, listed with `Filters=Likes` per library.
private final class UITestJellyfinWatchListTransport: HTTPTransport, @unchecked Sendable {
    private struct Entry { let id, name, type, library: String }
    private static let entries = [
        Entry(id: "uitest-show", name: "Watch Show", type: "Series", library: "uitest-lib-anime"),
        Entry(id: "uitest-other", name: "Other Show", type: "Series", library: "uitest-lib-anime"),
        Entry(id: "uitest-film", name: "Watch Film", type: "Movie", library: "uitest-lib-films"),
        Entry(id: "uitest-hidden", name: "Hidden Show", type: "Series", library: "uitest-lib-hidden"),
    ]
    private let lock = NSLock()
    private var liked: Set<String> = ["uitest-other", "uitest-hidden"]
    private let offlineFlag: String?

    init(offlineFlag: String?) { self.offlineFlag = offlineFlag }

    private func json(_ entry: Entry, liked: Set<String>) -> String {
        let likes = liked.contains(entry.id) ? #","Likes":true,"Rating":10"# : ""
        return #"{"Id":"\#(entry.id)","Name":"\#(entry.name)","Type":"\#(entry.type)","ProductionYear":2024,"UserData":{"Played":false\#(likes)}}"#
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        if let offlineFlag, FileManager.default.fileExists(atPath: offlineFlag) { throw URLError(.notConnectedToInternet) }
        let url = request.url ?? URL(string: "https://jellyfin.uitest.invalid")!
        let path = url.path()
        let query = Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                               uniquingKeysWith: { first, _ in first })
        var status = 200
        var body = #"{"Items":[],"TotalRecordCount":0}"#
        func page(_ entries: [Entry]) -> String {
            let liked = lock.withLock { liked }
            return #"{"Items":[\#(entries.map { json($0, liked: liked) }.joined(separator: ","))],"TotalRecordCount":\#(entries.count)}"#
        }
        if path.hasSuffix("/Rating"), let id = path.split(separator: "/").dropLast().last.map(String.init) {
            lock.withLock {
                if request.httpMethod == "DELETE" { liked.remove(id) } else { liked.insert(id) }
            }
            body = "{}"
        } else if path.hasSuffix("/UserViews") {
            body = #"{"Items":[{"Id":"uitest-lib-anime","Name":"Anime","Type":"CollectionFolder","CollectionType":"tvshows"},{"Id":"uitest-lib-films","Name":"Films","Type":"CollectionFolder","CollectionType":"movies"},{"Id":"uitest-lib-hidden","Name":"Hidden","Type":"CollectionFolder","CollectionType":"tvshows"}],"TotalRecordCount":3}"#
        } else if path.contains("/Images/") {
            status = 404
            body = ""
        } else if path.hasSuffix("/Items") {
            var entries = Self.entries
            if let parent = query["parentId"] { entries = entries.filter { $0.library == parent } }
            if query["filters"] == "Likes" {
                let liked = lock.withLock { liked }
                entries = entries.filter { liked.contains($0.id) }
            }
            body = page(entries)
        } else if let entry = Self.entries.first(where: { path.hasSuffix("/Items/\($0.id)") }) {
            body = json(entry, liked: lock.withLock { liked })
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        return (Data(body.utf8), response)
    }
}

/// UI tests: Jimaku as if it had one show with two files for any episode (one SRT, one RAR).
private struct UITestJimakuTransport: HTTPTransport {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let path = request.url?.path() ?? ""
        let body: String
        if path.hasSuffix("/api/v2/ids") {
            body = #"{"anidb":1,"anilist":100}"#
        } else if path.hasSuffix("/api/entries/search") {
            body = #"[{"id":7,"name":"UI Test Show","japanese_name":"テスト","anilist_id":100,"flags":{"anime":true}}]"#
        } else if path.hasSuffix("/files") {
            body = #"[{"name":"UI Test Show 01.srt","url":"https://jimaku.cc/entry/7/download/a.srt","size":120},{"name":"UI Test Show 01-12.rar","url":"https://jimaku.cc/entry/7/download/b.rar","size":9000}]"#
        } else if ProcessInfo.processInfo.environment["UITEST_JIMAKU"] == "gaps" {
            // Lines with long gaps between them (Condensed).
            body = "1\n00:00:01,000 --> 00:00:03,000\n吾輩は猫である。\n\n2\n00:00:15,000 --> 00:00:17,000\n名前はまだ無い。\n\n3\n00:00:30,000 --> 00:00:32,000\nどこで生れたかとんと見当がつかぬ。\n"
        } else {
            body = "1\n00:00:00,500 --> 00:00:20,000\n吾輩は猫である。\n\n2\n00:00:20,500 --> 00:00:40,000\n名前はまだ無い。\n\n3\n00:00:41,000 --> 00:00:59,000\nどこで生れたかとんと見当がつかぬ。\n"
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (Data(body.utf8), response)
    }
}
#endif

extension PlayerEnvironment {
    /// The demo Jellyfin's sign-in, after its nightly reset (`DemoRenewal`).
    func renewDemo() async {
        await DemoRenewal.renew(common, kind: .jellyfin) {
            guard let client = jellyfinClient() else { return .unknown }
            var signedIn = true
            let check = await DemoRenewal.check { signedIn = try await client.testConnection().user != nil }
            return check == .fine && !signedIn ? .refused : check
        } signIn: { config in
            guard let demo = config.jellyfin else { return false }
            let model = JellyfinSettingsModel(environment: common)
            model.isDemo = true
            model.urlText = demo.url.absoluteString
            model.username = demo.user
            model.password = demo.password
            await model.signIn()
            if case .ok = model.status { return true } else { return false }
        }
    }
}
