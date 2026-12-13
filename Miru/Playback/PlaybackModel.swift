import AppCommon
import AudiobookshelfKit
import Core
import Foundation
import JellyfinKit
import Lookup
import Observation
import PlayerKit
#if os(iOS)
import AVFoundation
#endif

/// What to play: an item and the episodes after it (for "Next episode").
struct PlaybackSession: Codable, Identifiable, Hashable {
    var itemId: String
    var title: String
    var following: [String] = []
    /// Start here instead of the resume point ("Play from here" in Lines).
    var startAt: Double?
    /// An extra (a series' opening or ending): played from the start, with nothing kept or
    /// sent. No progress to Jellyfin or on the device (so no Continue Watching or watched
    /// mark), no Up Next, no Stats, no Kaku.
    var isExtra = false

    var id: String { itemId }

    init(item: JellyfinItem, following: [String] = []) {
        itemId = item.id
        title = Self.title(item)
        self.following = following
    }

    private enum CodingKeys: String, CodingKey { case itemId, title, following, startAt, isExtra }

    /// Sessions saved before a field was added (window restoration keeps them) lack its key:
    /// it takes its default instead of failing the whole session.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        itemId = try container.decode(String.self, forKey: .itemId)
        title = try container.decode(String.self, forKey: .title)
        following = try container.decodeIfPresent([String].self, forKey: .following) ?? []
        startAt = try container.decodeIfPresent(Double.self, forKey: .startAt)
        isExtra = try container.decodeIfPresent(Bool.self, forKey: .isExtra) ?? false
    }

    static func title(_ item: JellyfinItem) -> String {
        [item.seriesName, item.episodeLabel, item.name].compactMap(\.self).joined(separator: " · ")
    }
}

extension Notification.Name {
    /// Posted when the player closes so lists can refresh progress.
    static let playbackDidClose = Notification.Name("playbackDidClose")
    /// Posted (object: the item id) once Jellyfin has a subtitle file the user saved there.
    static let localSubtitleUploaded = Notification.Name("localSubtitleUploaded")
}

/// Plays one Jellyfin item and reports progress through the outbox. The video engine (mpv) is
/// behind `PlayerEngine`, so nothing here depends on which one plays.
@MainActor @Observable
final class PlaybackModel {
    let engine: any PlayerEngine
    private(set) var session: PlaybackSession
    private(set) var item: JellyfinItem?
    private(set) var error: String?
    private(set) var isOpening = false
    /// The episode to offer when this one ends.
    var nextItemId: String? { session.following.first }

    // Up Next
    struct UpNext: Equatable {
        var itemId: String
        /// "S1 · E7 – Title" (or the name).
        var title: String
        var series: String?
        var imageTag: String?
    }
    /// The next episode, once known (from `session.following`, or the series' episode list).
    private(set) var upNext: UpNext?
    /// Seconds left before the next episode plays; nil while the card isn't showing.
    private(set) var upNextCountdown: Double?
    /// No next episode (last one, or a movie): similar series, offered at the end.
    private(set) var suggestions: [JellyfinItem] = []
    private(set) var showsEndCard = false
    @ObservationIgnored private var upNextCancelled = false
    @ObservationIgnored private var countdownTask: Task<Void, Never>?
    @ObservationIgnored private var hasNoNext = false
    /// The end card follows a show's last episode (not a movie).
    private(set) var endsSeries = true
    @ObservationIgnored private var askedForSuggestions = false
    static let upNextSeconds: Double = 10
    #if DEBUG
    private static var openedDebugVideo = false
    #endif

    // Subtitles
    enum SubtitleState: Equatable {
        case loading, ready, none, failed(String)
    }
    private(set) var subtitles: SubtitleTrack? {
        // Split the lines into words for word marks while the episode plays.
        didSet {
            if let subtitles { environment.common.wordMarks.prepare(subtitles.cues.map(\.sentence)) }
            silentStretches = subtitles?.silentStretches() ?? []
        }
    }
    /// Condensed playback (per show): the stretches without a Japanese line are skipped.
    /// Off without subtitles: there's nothing to tell the stretches by.
    private(set) var condensed = false
    /// What Condensed skips, from the Japanese subtitles as timed now (the slider dims them).
    private(set) var silentStretches: [ClosedRange<Double>] = []
    private(set) var subtitleState = SubtitleState.loading
    /// mpv's English track, drawn by mpv at the top (nil until first shown).
    private(set) var showsEnglish = false
    var hasEnglish: Bool { englishStream != nil || localEnglish != nil }

    // Lookup
    let lines: LineLookup
    var popup: LookupPopupModel? {
        get { lines.popup }
        set { lines.popup = newValue }
    }
    /// The looked-up characters in the overlay: (cue id, character range in its sentence).
    var highlight: (cue: Int, range: Range<Int>)? {
        guard let key = lines.highlight?.key, key.hasPrefix("cue-"), let id = Int(key.dropFirst(4)),
              let range = lines.highlight?.range else { return nil }
        return (id, range)
    }
    /// The magnifier: dictionary search over the paused video (cards get the paused line's media).
    var showsSearch = false
    /// The Find Subtitles sheet (Jimaku).
    var showsSubtitleSearch = false
    /// The Subtitles sheet: track, timing, Jimaku and saving to Jellyfin.
    var showsSubtitlesSheet = false
    /// A menu is open (the options menu, or on the Mac any menu while the player is up): the
    /// controls stay up meanwhile, since hiding them would close it (#354).
    var optionsMenuOpen = false
    #if os(macOS)
    /// The menus being tracked now, from NSMenu's notifications (submenus and the menu bar
    /// included, so begins and ends needn't pair up by count).
    @ObservationIgnored private var trackingMenus: Set<ObjectIdentifier> = []

    /// NSMenu's didBeginTracking / didEndTracking. A SwiftUI menu's items appearing isn't a
    /// reliable sign of it opening or closing on the Mac (#354).
    func menuTracking(_ menu: ObjectIdentifier, began: Bool) {
        if began { trackingMenus.insert(menu) } else { trackingMenus.remove(menu) }
        let open = !trackingMenus.isEmpty
        if optionsMenuOpen != open { optionsMenuOpen = open }
    }
    #endif

    /// Forgets the open menus: the notifications are app-wide, and a menu whose end never came
    /// (its window closed mid-track) would otherwise keep the controls up for good. Called as the
    /// player closes and when the video reaches its end.
    func clearMenuTracking() {
        #if os(macOS)
        trackingMenus.removeAll()
        #endif
        if optionsMenuOpen { optionsMenuOpen = false }
    }
    /// The Japanese lines come from a file found on Jimaku (not Jellyfin); the timing control shows.
    private(set) var usesLocalSubtitle = false
    /// The user's timing fix for that file, in seconds (positive = later).
    private(set) var subtitleOffset: Double = 0
    /// Whether this version of the file is on Jellyfin (it only goes when the user saves it).
    private(set) var subtitleServerState = LocalSubtitle.ServerState.notSaved
    /// The file was retimed by Auto-Sync (Reset goes back to the download).
    private(set) var isSubtitleSynced = false
    /// What Auto-Sync is doing or found.
    private(set) var syncStatus: SyncStatus?
    enum SyncStatus: Equatable {
        case working
        case done(String)
        case failed(String)
    }
    /// While syncing to the audio: how far through it is ("4:30").
    private(set) var syncProgress: String?
    /// The video's own text subtitle tracks, best to sync to first.
    @ObservationIgnored private var syncReferences: [JellyfinMediaStream] = []
    /// The Japanese audio track: Jellyfin's index (for the audio-only stream) and FFmpeg's
    /// (for a downloaded file).
    @ObservationIgnored private var syncAudio: (jellyfin: Int, ffmpeg: Int?)?
    @ObservationIgnored private var unshiftedSubtitles: SubtitleTrack?
    /// Picked or retimed this time: the transcript for Lines is saved when the episode closes.
    @ObservationIgnored private var localSubtitleChanged = false
    /// Subtitles from Kaku (its transcript of the Japanese audio) when Jimaku has none.
    enum KakuSubtitles: Equatable {
        case asking
        case waiting(KakuJellyfinJob)
        case unavailable(String)
        case failed(String)
    }
    private(set) var kakuSubtitles: KakuSubtitles?
    @ObservationIgnored private var kakuTask: Task<Void, Never>?
    /// Intro, credits etc. from Jellyfin (saved for offline).
    private(set) var segments: [JellyfinMediaSegment] = []
    /// The segment playing now (the skip button shows for it).
    private(set) var currentSegment: JellyfinMediaSegment?
    /// A brief note after skipping on its own ("Skipped Intro").
    private(set) var skipNote: String?
    /// A brief message top left after a keyboard shortcut ("Speed 1.10×"), like mpv's.
    private(set) var osd: String?
    @ObservationIgnored private var osdTask: Task<Void, Never>?
    /// The video has stopped to wait for the stream for long enough to say so (#143).
    private(set) var showsBuffering = false
    /// This video's waits for the stream, for the log and the stream info.
    private(set) var stalls = StallLog()
    /// Hangs that aren't waits for the stream (#143), checked once a second (`startStuckWatch`).
    @ObservationIgnored private var stuck = StuckWatch()
    @ObservationIgnored private var stuckWatch: Task<Void, Never>?
    @ObservationIgnored private var bufferingTask: Task<Void, Never>?
    /// The cheat sheet over the video (`?`).
    var showsShortcuts = false
    /// Stream details over the video (`I`), refreshed while they show.
    private(set) var streamInfo: [(label: String, value: String)]?
    @ObservationIgnored private var infoTask: Task<Void, Never>?
    /// The Japanese lines can be hidden (`V`); lookups still work from the Lines tab.
    private(set) var showsJapanese = true
    #if DEBUG
    /// The last key presses the player saw (characters/key/modifiers in hex), for UI tests.
    var debugKeys: [String] = []
    #endif
    /// Closes the player (set by the view: full screen on iPhone/iPad, the main window on Mac).
    @ObservationIgnored var closeAction: (() -> Void)?
    @ObservationIgnored private var autoSkipped: Set<Double> = []
    @ObservationIgnored private var noteTask: Task<Void, Never>?
    /// Pictures for the scrub preview (set once the video is known).
    private(set) var thumbnails: ScrubThumbnails?

    @ObservationIgnored private let environment: PlayerEnvironment
    @ObservationIgnored private var client: JellyfinClient?
    @ObservationIgnored private var mediaSourceId: String?
    /// The file's container ("mkv", "mp4"…), for picture in picture.
    @ObservationIgnored private var mediaContainer: String?
    @ObservationIgnored private var playSessionId: String?
    /// The bits a second Jellyfin is transcoding this video down to; nil when it's the original
    /// file (or a download).
    private(set) var transcodeBitrate: Int?
    /// Jellyfin's index of the audio in the transcode (mpv then sees only that one).
    @ObservationIgnored private var transcodeAudioIndex: Int?
    @ObservationIgnored private var lastSaved = Date.distantPast
    /// The play session as Jellyfin last heard of it: started (not stopped yet), when and where.
    @ObservationIgnored private var sessionStarted = false
    /// Where this video was asked to start (its resume point), until it's playing.
    @ObservationIgnored private var startPosition: Double = 0
    @ObservationIgnored private var lastReported = Date.distantPast
    /// The item's streams, to report which audio and subtitle tracks are playing.
    @ObservationIgnored private var mediaStreams: [JellyfinMediaStream] = []
    /// The Jellyfin subtitle stream shown (nil for a Jimaku file or none).
    @ObservationIgnored private var subtitleStreamIndex: Int?
    /// The app went to the background with the video open (its session was ended then).
    @ObservationIgnored private var wasInBackground = false
    /// A lookup paused playback: closing the popup plays again.
    @ObservationIgnored private var resumesAfterLookup = false
    /// The app is in the background (audio only, video off).
    @ObservationIgnored private var inBackground = false
    /// AirPods, Lock Screen and Control Center controls while open.
    @ObservationIgnored private let nowPlaying = NowPlaying()
    /// mpv's time at the last change, to spot seeks.
    @ObservationIgnored private var lastTime: Double?
    /// Seconds watched and not yet written to the Stats log (written every 10 s and on close).
    @ObservationIgnored private var unloggedSeconds: Double = 0
    @ObservationIgnored private var heartbeat: Task<Void, Never>?
    @ObservationIgnored private var choseAudio = false
    @ObservationIgnored private var englishStream: JellyfinMediaStream?
    @ObservationIgnored private var englishTrackId: Int?
    /// The downloaded file being played, if any (also used for card media).
    @ObservationIgnored private var localFile: URL?
    @ObservationIgnored private var localEnglish: URL?
    /// How often progress is saved and queued for Jellyfin, playing or paused. Jellyfin ends a
    /// session it hasn't heard from in a few minutes, and Playback Reporting only looks at a
    /// report 20 s after the last one it used, so a pause has to be repeated to be counted.
    static let saveInterval: TimeInterval = 10

    init(session: PlaybackSession, environment: PlayerEnvironment, engine: any PlayerEngine = MPVController()) {
        self.engine = engine
        self.session = session
        self.environment = environment
        lines = LineLookup(service: environment.common.lookup)
        let settings = PlayerSettings.load(environment.common.database)
        look = settings
        pausesAfterLines = settings.pausesAfterLines
        // The speed last chosen carries over (mpv keeps it from then on).
        if settings.speed != 1 { engine.setSpeed(settings.speed) }
    }

    // MARK: The player's menu (speed, audio, English, pausing after lines)

    /// The subtitles' look and behaviour from Settings (size, height, blurred until tapped,
    /// pausing under the pointer), kept here so the player follows a change at once.
    private(set) var look = PlayerSettings()

    func setLook(_ change: (inout PlayerSettings) -> Void) {
        var settings = PlayerSettings.load(environment.common.database)
        change(&settings)
        try? settings.save(environment.common.database)
        look = settings
    }

    // MARK: Sleep

    enum SleepTimer: Equatable {
        case minutes(Int, ends: Date)
        /// Stop when this episode ends: no Up Next.
        case endOfEpisode
    }

    private(set) var sleepTimer: SleepTimer?
    @ObservationIgnored private var sleepTask: Task<Void, Never>?

    func setSleepTimer(_ timer: SleepTimer?) {
        sleepTask?.cancel()
        sleepTimer = timer
        guard case .minutes(let minutes, _) = timer else { return }
        sleepTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Double(minutes) * 60))
            guard !Task.isCancelled, let self else { return }
            engine.setPaused(true)
            sleepTimer = nil
        }
    }

    func setSleepTimer(minutes: Int) {
        setSleepTimer(.minutes(minutes, ends: Date().addingTimeInterval(Double(minutes) * 60)))
    }

    /// The speeds the menu offers; the keys still step freely.
    static let speeds: [Double] = [0.5, 0.75, 0.9, 1, 1.1, 1.25, 1.5, 2]

    func setCondensed(_ on: Bool) {
        condensed = on
        if let item { try? SeriesPlayerSetting(seriesKey: item.seriesId ?? item.id, condensed: on).save(environment.common.database) }
        showOSD(on ? "Condensed: skipping stretches with no lines" : "Condensed off")
        if on { skipSilence(at: engine.timePosition) }
    }

    /// Condensed: inside a stretch with no line, on to just before the next one (playing
    /// forward, nothing open over the video).
    private func skipSilence(at time: Double) {
        guard condensed, subtitles != nil, engine.hasStarted, !engine.isPaused, popup == nil,
              let stretch = silentStretches.first(where: { $0.contains(time) }), stretch.upperBound - time > 0.25 else { return }
        engine.seek(to: stretch.upperBound)
    }

    // MARK: Picture in picture (iOS)

    /// Picture in picture is starting or playing.
    var inPictureInPicture: Bool {
        #if os(iOS)
        pipState != .off
        #else
        false
        #endif
    }

    #if os(iOS)
    enum PiPState { case off, starting, on }
    /// Picture in picture: AVPlayer plays the episode in the small window while mpv waits
    /// (`PictureInPictureHandoff`); off, mpv picks up where it got to.
    private(set) var pipState = PiPState.off
    @ObservationIgnored private(set) lazy var pip = PictureInPicture()
    @ObservationIgnored private var pipHandoff: PictureInPictureHandoff?
    /// A transcode started for picture in picture, kept until it's stopped: the app killed
    /// meanwhile stops it at the next launch (`stopLeftoverPiPTranscode`).
    static let pendingPiPTranscodeKey = "pip.pendingTranscode"
    /// The most a picture-in-picture transcode streams at.
    static let pipBitrate = 4_000_000

    /// The audio and video codecs of the streams playing (Jellyfin's names).
    private var playingCodecs: (video: String?, audio: String?) {
        let video = mediaStreams.first { $0.type == "Video" }?.codec
        let audio = mediaStreams.first { $0.index == audioStreamIndex }?.codec ?? mediaStreams.first(where: \.isAudio)?.codec
        return (video, audio)
    }

    /// Offered when the device has picture in picture and the video can reach AVPlayer: a
    /// stream from Jellyfin (directly or transcoded), or a download AVPlayer opens (not MKV).
    var canPictureInPicture: Bool {
        guard PictureInPicture.isSupported, item != nil, engine.hasStarted, airPlayState == .off else { return false }
        if mediaSourceId == "local" { return true } // UI tests: a local test video
        if let localFile {
            let codecs = playingCodecs
            return PictureInPictureHandoff.playsDirectly(container: localFile.pathExtension, videoCodec: codecs.video, audioCodec: codecs.audio)
        }
        return client != nil
    }

    func startPictureInPicture() {
        guard pipState == .off, canPictureInPicture, let item else { return }
        let time = engine.timePosition, rate = Float(engine.speed)
        let wasPlaying = !engine.isPaused
        engine.setPaused(true)
        // mpv's picture is hidden meanwhile: its video stops, leaving the decoder to AVPlayer.
        engine.setVideoEnabled(false)
        pipState = .starting
        // A transcode needs its first segment and then the one at the seek (Jellyfin restarts
        // there): a few seconds each on a slow line.
        let handoff = PictureInPictureHandoff(player: pip.avPlayer, timeout: .seconds(30)) { [weak self] id in self?.stopPiPTranscode(id) }
        pipHandoff = handoff
        let sources = pipSources(item: item)
        Task { [weak self] in
            let source = await handoff.start(at: time, sources: sources)
            guard let self else { return }
            guard source != nil else {
                self.pipState = .off
                self.pipHandoff = nil
                self.engine.setVideoEnabled(!self.inBackground)
                if wasPlaying { self.engine.setPaused(false) }
                self.showOSD("Picture in Picture isn't available for this video")
                return
            }
            self.pip.onStart = { [weak self] in
                guard let self else { return }
                self.pipState = .on
                self.notePiPSubtitles()
            }
            self.pip.onFailure = { [weak self] in self?.endPictureInPicture(restored: true, failed: true) }
            self.pip.onStop = { [weak self] restored in self?.endPictureInPicture(restored: restored, failed: false) }
            self.pip.avPlayer.onEnd = { [weak self] in
                // The episode ended in the small window: close it, mpv at the end (Up Next shows).
                guard let self else { return }
                self.pip.stop()
            }
            // Playing already as it opens (iOS won't open the small window on a paused player).
            if wasPlaying { handoff.player.play(rate: rate) }
            self.pip.start()
        }
    }

    /// Back to the app (or the small window closed): mpv takes over where picture in picture
    /// got to, playing if it was and the window wasn't closed with its ×.
    func endPictureInPicture(restored: Bool, failed: Bool) {
        guard pipState != .off, let pipHandoff else { return }
        let (time, wasPlaying) = pipHandoff.finish()
        self.pipHandoff = nil
        pipState = .off
        engine.setVideoEnabled(!inBackground)
        engine.seek(to: time)
        if restored && wasPlaying { engine.setPaused(false) }
        if failed { showOSD("Picture in Picture couldn't start") }
        // mpv's seek lands later: until then its time is where picture in picture began.
        saveProgress(.progress, at: time)
        // Closed while away, paused: the session ends as it would have.
        if inBackground, engine.isPaused { endSessionInBackground(at: time) }
    }

    func stopPictureInPicture() { pip.stop() }

    #if DEBUG
    /// Unit tests: picture in picture playing on `player`, as once its small window opened.
    func pictureInPictureForTests(_ player: PiPPlayer) {
        engine.setPaused(true)
        pipHandoff = PictureInPictureHandoff(player: player) { _ in }
        pipState = .on
    }
    #endif

    /// UITEST_PLAYER_PIP=<seconds>: picture in picture that many seconds after `start` (the
    /// menu's items can't be reached by a UI test); says why when it isn't offered.
    private func startPictureInPictureForTests(at start: Double) {
        #if DEBUG
        guard let after = ProcessInfo.processInfo.environment["UITEST_PLAYER_PIP"].flatMap(Double.init) else { return }
        Task {
            for _ in 0..<300 where engine.timePosition < start + after { try? await Task.sleep(for: .milliseconds(100)) }
            if canPictureInPicture { startPictureInPicture() } else {
                showOSD(PictureInPicture.isSupported ? "PiP not offered" : "PiP not supported here")
            }
        }
        #endif
    }

    /// Picture in picture's sources. Small window, small stream: a 1080p remux's own bitrate
    /// made 20 MB segments that took longer than the hand-off allows; 4 Mbps is a fraction of
    /// that and plenty for the window.
    private func pipSources(item: JellyfinItem) -> [PictureInPictureHandoff.SourceMaker] {
        avPlayerSources(item: item, bitrate: min(transcodeBitrate ?? Self.pipBitrate, Self.pipBitrate), forTV: false)
    }

    /// What AVPlayer plays this video from, best first: the direct stream (when the file suits
    /// AVPlayer and plays at its own quality), then Jellyfin's transcode at up to `bitrate`, with
    /// the audio mpv plays and the Japanese track (a Jellyfin text track) in the playlist.
    /// `forTV`: the direct stream only when there's no Japanese track it would leave out, and
    /// the transcode copies an H.264 video that fits instead of encoding it again.
    private func avPlayerSources(item: JellyfinItem, bitrate: Int, forTV: Bool) -> [PictureInPictureHandoff.SourceMaker] {
        if mediaSourceId == "local" {
            return [{ PiPSource(kind: .direct, url: URL(filePath: self.session.itemId)) }]
        }
        if let localFile { return [{ PiPSource(kind: .direct, url: localFile) }] }
        guard let client, let sourceId = mediaSourceId else { return [] }
        let codecs = playingCodecs
        let audio = audioStreamIndex
        let subtitle = subtitleStreamIndex.flatMap { index in mediaStreams.first { $0.index == index && $0.isTextSubtitleStream == true } }?.index
        let direct = PictureInPictureHandoff.playsDirectly(container: mediaContainer, videoCodec: codecs.video, audioCodec: codecs.audio)
            && transcodeBitrate == nil && !(forTV && subtitle != nil)
        return [
            { direct ? PiPSource(kind: .direct, url: client.streamURL(itemId: item.id, mediaSourceId: sourceId), headers: client.playbackHeaders) : nil },
            {
                guard let info = try? await client.transcodingInfo(itemId: item.id, mediaSourceId: sourceId, maxBitrate: bitrate,
                                                                   audioStreamIndex: audio, subtitleStreamIndex: subtitle, copiesVideo: forTV),
                      let path = info.mediaSources.first?.transcodingUrl, let url = client.transcodeURL(path, maxBitrate: bitrate) else { return nil }
                // Kept until stopped, so a kill doesn't leave it running (stopped at the next launch).
                if let id = info.playSessionId { UserDefaults.standard.set(id, forKey: Self.pendingPiPTranscodeKey) }
                return PiPSource(kind: .transcode, url: url, headers: client.playbackHeaders, playSessionId: info.playSessionId)
            },
        ]
    }

    private func stopPiPTranscode(_ id: String) {
        if UserDefaults.standard.string(forKey: Self.pendingPiPTranscodeKey) == id {
            UserDefaults.standard.removeObject(forKey: Self.pendingPiPTranscodeKey)
        }
        guard let client else { return }
        Task { try? await client.stopTranscoding(playSessionId: id) }
    }

    /// What picture in picture can't show, said once a video.
    @ObservationIgnored private var notedPiPSubtitles = false
    private func notePiPSubtitles() {
        guard !notedPiPSubtitles else { return }
        notedPiPSubtitles = noteAVPlayerSubtitles(on: "Picture in Picture")
    }

    /// Says what AVPlayer (picture in picture, the TV) can't show of the subtitles; true if
    /// there was something to say.
    private func noteAVPlayerSubtitles(on place: String) -> Bool {
        if usesLocalSubtitle {
            showOSD("\(place) plays without your Jimaku subtitles")
            return true
        }
        if subtitleOffset != 0, subtitleStreamIndex != nil {
            showOSD("\(place) shows the subtitles with Jellyfin's timing")
            return true
        }
        return false
    }

    // MARK: AirPlay video (iOS)

    enum AirPlayState { case off, starting, on }
    /// AirPlay video: AVPlayer plays the episode on the TV, standing in for mpv (its time
    /// drives the lines here; the transport goes to it). Off, mpv plays (the sound alone, on
    /// an AirPlay speaker).
    private(set) var airPlayState = AirPlayState.off
    /// The TV's name while it plays.
    private(set) var airPlayName = "the TV"
    @ObservationIgnored private lazy var airPlayPlayer = AVAirPlayPlayer()
    @ObservationIgnored private var airPlay: AirPlayVideoHandoff?
    @ObservationIgnored private var airPlayWatch: Task<Void, Never>?
    /// The AirPlay route tried for this video (once a route: picked again after leaving it, it's tried again).
    @ObservationIgnored private var airPlayTriedRoute: String?
    /// Routes that couldn't play the video this run (the TV couldn't reach the server).
    @ObservationIgnored private var airPlayFailedRoutes: Set<String> = []
    @ObservationIgnored private var notedAirPlay = false
    /// AirPlay receivers that play only sound (speakers), kept: they're not tried again.
    static let soundOnlyRoutesKey = "airplay.soundOnlyRoutes"
    /// The most a TV's transcode streams at (less when Settings' streaming quality is lower).
    static let tvBitrate = 20_000_000

    /// The current AirPlay output, if the sound goes to one.
    private var airPlayRoute: (uid: String, portName: String)? {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        guard let uid = Self.airPlayOutput(outputs.map { ($0.portType, $0.uid) }) else { return nil }
        return (uid, outputs.first { $0.uid == uid }?.portName ?? "")
    }

    /// The AirPlay output among a route's outputs (its uid): only AirPlay. AirPods and other
    /// Bluetooth, CarPlay, wired headphones, HDMI and the device's own speaker never start
    /// a hand-off.
    nonisolated static func airPlayOutput(_ outputs: [(type: AVAudioSession.Port, uid: String)]) -> String? {
        outputs.first { $0.type == .airPlay }?.uid
    }

    /// The output changed (an AirPlay receiver picked, or this device again), or the video
    /// started: a TV gets the picture.
    func airPlayRouteChanged() {
        guard let route = airPlayRoute else {
            airPlayTriedRoute = nil
            return
        }
        guard airPlayState == .off, item != nil, engine.hasStarted, !inBackground, pipState == .off,
              // Mirroring: mpv's picture is on that screen already (ExternalDisplay).
              !ExternalDisplay.shared.isConnected,
              airPlayTriedRoute != route.uid, !airPlayFailedRoutes.contains(route.uid),
              !(UserDefaults.standard.stringArray(forKey: Self.soundOnlyRoutesKey) ?? []).contains(route.uid) else { return }
        airPlayTriedRoute = route.uid
        if let localFile {
            let codecs = playingCodecs
            guard PictureInPictureHandoff.playsDirectly(container: localFile.pathExtension, videoCodec: codecs.video, audioCodec: codecs.audio) else {
                noteAirPlay("AirPlay plays the sound only for downloaded MKV files")
                return
            }
        }
        guard let item, mediaSourceId == "local" || localFile != nil || client != nil else { return }
        startAirPlayVideo(item: item, route: route)
    }

    private func startAirPlayVideo(item: JellyfinItem, route: (uid: String, portName: String)) {
        airPlayState = .starting
        let handoff = AirPlayVideoHandoff(player: airPlayPlayer) { [weak self] id in self?.stopPiPTranscode(id) }
        airPlay = handoff
        // The TV's quality: the original where it plays as it is, else up to 20 Mbps, or the
        // streaming quality Settings asks for when that's lower.
        let limit = look.maxStreamBitrate
        let bitrate = min(transcodeBitrate ?? (limit > 0 ? limit : Self.tvBitrate), Self.tvBitrate)
        let sources = avPlayerSources(item: item, bitrate: bitrate, forTV: true)
        Task { [weak self] in
            // mpv plays on (the sound on the receiver) while the TV's stream gets ready.
            let outcome = await handoff.start(at: self?.engine.timePosition ?? 0, sources: sources)
            // Closed or moved on meanwhile: the TV's source (a transcode) is let go.
            guard let self, self.airPlayState == .starting, self.airPlay === handoff else {
                if case .playing = outcome { _ = handoff.finish() }
                return
            }
            switch outcome {
            case .playing:
                self.takeOverAirPlay(handoff, name: route.portName)
            case .soundOnly:
                // A speaker: mpv keeps the sound, and this receiver isn't tried again.
                self.airPlayState = .off
                self.airPlay = nil
                var routes = UserDefaults.standard.stringArray(forKey: Self.soundOnlyRoutesKey) ?? []
                routes.append(route.uid)
                UserDefaults.standard.set(Array(routes.suffix(20)), forKey: Self.soundOnlyRoutesKey)
            case .failed:
                self.airPlayState = .off
                self.airPlay = nil
                self.airPlayFailedRoutes.insert(route.uid)
                self.showOSD(Self.airPlaySoundOnlyNote)
            }
        }
    }

    static let airPlaySoundOnlyNote = "The TV couldn't play the video from Jellyfin, so AirPlay plays the sound only"

    /// The TV is ready: it plays from where mpv is, and stands in for mpv until it's done.
    private func takeOverAirPlay(_ handoff: AirPlayVideoHandoff, name: String) {
        let time = engine.timePosition, wasPlaying = !engine.isPaused, rate = Float(engine.speed)
        engine.attach(airPlayPlayer)
        engine.setVideoEnabled(false)
        airPlayPlayer.startReporting(to: engine)
        airPlayPlayer.seek(to: time)
        if wasPlaying { airPlayPlayer.play(rate: rate) } else { airPlayPlayer.setSpeed(Double(rate)) }
        airPlayName = name.isEmpty ? "the TV" : name
        airPlayState = .on
        airPlayPlayer.onEnd = { [weak self] in self?.endAirPlayVideo(.ended) }
        if !notedAirPlay { notedAirPlay = noteAVPlayerSubtitles(on: "The TV") }
        airPlayWatch = Task { [weak self] in
            guard let end = await handoff.watch() else { return }
            self?.endAirPlayVideo(end == .back ? .back : .unreachable)
        }
    }

    enum AirPlayEnd { case back, unreachable, ended, closing }

    /// mpv takes over from the TV where it got to: playing on if the TV was (the sound on
    /// the receiver if it's still picked), at the end if the episode ended there.
    private func endAirPlayVideo(_ reason: AirPlayEnd) {
        guard airPlayState != .off, let airPlay else { return }
        airPlayWatch?.cancel()
        airPlayWatch = nil
        airPlayPlayer.onEnd = nil
        let started = airPlayState == .on
        let (time, wasPlaying) = airPlay.finish()
        self.airPlay = nil
        airPlayState = .off
        guard started else { return }
        engine.detach()
        guard reason != .closing else { return }
        engine.setVideoEnabled(!inBackground)
        engine.seek(to: time)
        // At the end: mpv plays the last moment, reaches the end itself, and Up Next shows.
        if wasPlaying || reason == .ended || reason == .unreachable { engine.setPaused(false) }
        if reason == .unreachable, let route = airPlayRoute {
            airPlayFailedRoutes.insert(route.uid)
            showOSD(Self.airPlaySoundOnlyNote)
        }
        saveProgress(.progress)
        // Another TV picked meanwhile: that one gets the picture.
        if reason == .back { airPlayRouteChanged() }
    }

    private func noteAirPlay(_ text: String) {
        guard !notedAirPlay else { return }
        notedAirPlay = true
        showOSD(text)
    }
    #endif

    /// Pause at the end of every Japanese line, until play is pressed (Settings keeps it).
    private(set) var pausesAfterLines = false
    /// The line last paused for, so pressing play doesn't pause on it again.
    @ObservationIgnored private var pausedAfterCue: Int?

    /// How long before a line's end Pause After Each Line stops, so the line stays on screen to
    /// read: within one of mpv's time steps, which come about once a frame.
    private var linePauseWindow: Double { 0.12 * max(engine.speed, 1) }

    /// Pause After Each Line, on every time step: pauses now if the line showing is about to end
    /// (also right after landing there with a seek), else asks the engine to call back as it nears
    /// that line's end (`PlayerEngine.setTimeBoundary`), so an engine with a precise clock pauses
    /// on time rather than at its next tick.
    private func armLinePause(at time: Double, jumped: Bool) {
        guard pausesAfterLines, let subtitles else {
            engine.setTimeBoundary(nil) {}
            return
        }
        if !engine.isPaused, !jumped, popup == nil,
           let cue = subtitles.lineEnding(at: time, within: linePauseWindow, lastPaused: pausedAfterCue) {
            pauseAfterLine(cue.id)
            return
        }
        guard let line = subtitles.cues(at: time).max(by: { $0.end < $1.end }), line.id != pausedAfterCue else {
            engine.setTimeBoundary(nil) {}
            return
        }
        engine.setTimeBoundary(line.end - linePauseWindow) { [weak self] in
            guard let self, self.pausesAfterLines, !self.engine.isPaused, self.popup == nil,
                  // Still the line about to end (another may carry on past it by now). The
                  // boundary sits exactly `linePauseWindow` before the end: allow for rounding.
                  self.subtitles?.lineEnding(at: self.engine.timePosition, within: self.linePauseWindow + 0.001,
                                             lastPaused: self.pausedAfterCue)?.id == line.id else { return }
            self.pauseAfterLine(line.id)
        }
    }

    private func pauseAfterLine(_ cue: Int) {
        pausedAfterCue = cue
        engine.setPaused(true)
    }

    func setPausesAfterLines(_ on: Bool) {
        pausesAfterLines = on
        pausedAfterCue = nil
        if !on { engine.setTimeBoundary(nil) {} }
        var settings = PlayerSettings.load(environment.common.database)
        settings.pausesAfterLines = on
        try? settings.save(environment.common.database)
        showOSD(on ? "Pausing after each line" : "Not pausing after lines")
    }

    /// The picture is being held: 2× until it's let go, then the speed it had. Not kept as the
    /// chosen speed.
    private(set) var holdsFast = false
    @ObservationIgnored private var speedBeforeHold: Double?

    func setHoldsFast(_ held: Bool) {
        if held {
            guard !holdsFast, !engine.isPaused, engine.hasStarted, popup == nil else { return }
            speedBeforeHold = engine.speed
            holdsFast = true
            engine.setSpeed(max(2, engine.speed))
        } else if holdsFast {
            holdsFast = false
            if let speedBeforeHold { engine.setSpeed(speedBeforeHold) }
            speedBeforeHold = nil
        }
    }

    func chooseSpeed(_ value: Double) {
        setSpeed(value)
    }

    var audioTracks: [PlayerTrack] { engine.tracks.filter { $0.type == "audio" } }

    func chooseAudio(_ track: PlayerTrack) {
        engine.selectAudio(track.id)
        showOSD("Audio: " + Self.describe(language: track.language, title: track.title))
    }

    var title: String { session.title }

    /// The title as two lines, Infuse style: "S1 · E6 – The Long Night" over the show's name.
    /// Movies (and unknown items) have only the main line.
    var titleLines: (detail: String?, main: String) {
        guard let item, item.isEpisode, let show = item.seriesName else { return (nil, item?.name ?? title) }
        let number = [item.parentIndexNumber.map { "S\($0)" }, item.indexNumber.map { "E\($0)" }].compactMap(\.self)
            .joined(separator: " · ")
        return (number.isEmpty ? item.name : "\(number) – \(item.name)", show)
    }

    func open() async {
        #if os(iOS)
        endAirPlayVideo(.closing)
        airPlayTriedRoute = nil
        #endif
        resetUpNext()
        stalls = StallLog()
        stuck = StuckWatch()
        startStuckWatch()
        showsBuffering = false
        #if DEBUG
        // UI tests: a local video file instead of a Jellyfin item (gesture tests without a server),
        // or one served from this Mac (the buffering test's slow server).
        if session.itemId.hasPrefix("/") || session.itemId.hasPrefix("http://127.0.0.1") {
            // UITEST_PLAYER_FOLLOWING=<path>: a "next episode" for the Up Next card. It and
            // UITEST_PLAYER_START apply to the first video only (the next one starts afresh).
            let firstOpen = !Self.openedDebugVideo
            Self.openedDebugVideo = true
            if firstOpen, let next = ProcessInfo.processInfo.environment["UITEST_PLAYER_FOLLOWING"], session.following.isEmpty {
                session.following = [next]
            }
            if let next = session.following.first { upNext = UpNext(itemId: next, title: "Next Test Video") }
            hasNoNext = session.following.isEmpty
            item = JellyfinItem(id: session.itemId, name: session.title, type: "Movie")
            mediaSourceId = "local"
            subtitleState = .none
            thumbnails = ScrubThumbnails(source: .video(location: session.itemId, headers: [:]))
            segments = Self.testSegments()
            // UITEST_PLAYER_START=<seconds>: open part-way in, like a resume point.
            NowPlaying.prepareAudioSession()
            let video = session.itemId.hasPrefix("/") ? URL(filePath: session.itemId) : URL(string: session.itemId)
            engine.load(video ?? URL(filePath: session.itemId), headers: [:], start: firstOpen ? ProcessInfo.processInfo.environment["UITEST_PLAYER_START"].flatMap(Double.init) ?? 0 : 0)
            engine.setPaused(false)
            #if os(iOS)
            startPictureInPictureForTests(at: 0)
            #endif
            // UITEST_PLAYER_ENGLISH_OFFERED=<path>: an English file offered, off (as a download's).
            localEnglish = ProcessInfo.processInfo.environment["UITEST_PLAYER_ENGLISH_OFFERED"].map { $0.hasPrefix("http") ? URL(string: $0)! : URL(filePath: $0) }
            // UITEST_PLAYER_ENGLISH=<path>: an English subtitle file mpv draws (once the video is loaded).
            if let english = ProcessInfo.processInfo.environment["UITEST_PLAYER_ENGLISH"] {
                Task {
                    for _ in 0..<50 where engine.duration <= 0 { try? await Task.sleep(for: .milliseconds(100)) }
                    engine.showSubtitles(from: URL(filePath: english))
                }
            }
            startNowPlaying()
            return
        }
        #endif
        let client = environment.jellyfinClient()
        self.client = client
        let downloaded = environment.downloader.localFile(itemId: session.itemId)
        let saved = environment.downloader.metadata(itemId: session.itemId)
        guard client != nil || downloaded != nil else {
            error = "Sign in to Jellyfin in Settings."
            return
        }
        // Another episode may be asked for while this one is still being fetched (Next pressed
        // twice): what comes back late belongs to nothing on screen.
        let opening = session.itemId
        isOpening = true
        defer { if session.itemId == opening { isOpening = false } }
        var item: JellyfinItem
        var source: JellyfinMediaSource?
        do {
            guard let client else { throw ConnectionError.message("Not signed in.") }
            let itemId = session.itemId
            let fetch: @Sendable () async throws -> (JellyfinItem, JellyfinPlaybackInfo) = {
                (try await client.item(id: itemId), try await client.playbackInfo(itemId: itemId))
            }
            // A download doesn't wait a minute for a server that isn't answering: a few seconds
            // for its fresh details, then it plays from the saved ones.
            let info: JellyfinPlaybackInfo
            (item, info) = downloaded != nil && saved != nil ? try await Self.within(seconds: 4, fetch) : try await fetch()
            source = info.mediaSources.first ?? item.mediaSources?.first
            playSessionId = info.playSessionId
        } catch {
            // Offline: a downloaded episode plays from its saved details.
            guard downloaded != nil, let saved else {
                self.error = error.localizedDescription
                return
            }
            item = saved.item
            playSessionId = nil
        }
        // Closed meanwhile: nothing starts (no stream, no Jellyfin session left behind).
        guard session.itemId == opening, !isClosed else { return }
        guard let sourceId = source?.id ?? saved?.mediaSourceId else {
            error = "Jellyfin has no playable file for this item."
            return
        }
        mediaContainer = source?.container
        // A lower streaming quality (Settings, or the player's menu): the server transcodes when
        // the file is over the limit. If it can't, the original plays.
        var transcode: URL?
        transcodeBitrate = nil
        transcodeAudioIndex = nil
        // Read now: Settings may have changed it since the player's own copy was made.
        look.maxStreamBitrate = PlayerSettings.load(environment.common.database).maxStreamBitrate
        #if DEBUG
        // UI tests: UITEST_STREAM_QUALITY=<bits a second> for this run only (nothing is saved).
        if let quality = ProcessInfo.processInfo.environment["UITEST_STREAM_QUALITY"].flatMap(Int.init) { look.maxStreamBitrate = quality }
        #endif
        let limit = look.maxStreamBitrate
        if downloaded == nil, let client, limit > 0, (source?.bitrate ?? Int.max) > limit {
            let streams = source?.mediaStreams ?? item.mediaStreams ?? []
            let audio = (streams.first { $0.isAudio && $0.isJapanese })?.index ?? source?.defaultAudioStreamIndex
            if let info = try? await client.transcodingInfo(itemId: item.id, mediaSourceId: sourceId, maxBitrate: limit, audioStreamIndex: audio),
               let path = info.mediaSources.first?.transcodingUrl, let url = client.transcodeURL(path, maxBitrate: limit) {
                transcode = url
                transcodeBitrate = limit
                transcodeAudioIndex = audio
                playSessionId = info.playSessionId ?? playSessionId
            } else {
                showOSD("Couldn't get a lower quality: playing the original")
            }
            guard session.itemId == opening, !isClosed else { return }
        }
        self.item = item
        condensed = SeriesPlayerSetting.load(environment.common.database, seriesKey: item.seriesId ?? item.id).condensed
        mediaSourceId = sourceId
        localFile = downloaded
        thumbnails?.close()
        if let client, let info = item.trickplay(mediaSourceId: sourceId) {
            thumbnails = ScrubThumbnails(source: .trickplay(client, itemId: item.id, mediaSourceId: sourceId, info: info))
        } else if let downloaded {
            thumbnails = ScrubThumbnails(source: .video(location: downloaded.path(percentEncoded: false), headers: [:]))
        } else if let client {
            thumbnails = ScrubThumbnails(source: .video(location: client.streamURL(itemId: item.id, mediaSourceId: sourceId).absoluteString,
                                                        headers: client.playbackHeaders))
        }
        choseAudio = false
        let local = try? environment.watchProgress.progress(itemId: item.id)
        // "Play from here" (Lines) wins over the resume point; the start report says where it is.
        var start = session.isExtra ? 0 : session.startAt ?? LocalWatchProgress.resumePosition(
            local: local, server: item.resumePosition, serverDate: item.userData?.lastPlayedDate)
        #if DEBUG
        // UITEST_PLAYER_START=<seconds> on a server's video too (the README's capture).
        if let testStart = ProcessInfo.processInfo.environment["UITEST_PLAYER_START"].flatMap(Double.init) { start = testStart }
        #endif
        NowPlaying.prepareAudioSession()
        if let downloaded {
            engine.load(downloaded, headers: [:], start: start)
        } else if let client {
            engine.load(transcode ?? client.streamURL(itemId: item.id, mediaSourceId: sourceId, playSessionId: playSessionId),
                     headers: client.playbackHeaders, start: start)
        }
        session.startAt = nil
        startPosition = start
        engine.setPaused(false)
        lastSaved = Date()
        lastTime = nil
        report(.started, position: start)
        startHeartbeat()
        startNowPlaying()
        #if os(iOS)
        startPictureInPictureForTests(at: start)
        #endif
        if let client {
            let http = environment.common.http
            nowPlaying.loadArtwork(client.imageRequest(itemId: item.id, maxWidth: 600)) { try await http.send($0).data }
        }
        if session.title.isEmpty { session.title = PlaybackSession(item: item).title }
        let streams = source?.mediaStreams ?? item.mediaStreams ?? []
        mediaStreams = streams
        subtitleStreamIndex = nil
        englishStream = JellyfinSubtitlePicker.english(in: streams)
        syncReferences = JellyfinSubtitlePicker.syncReferences(in: streams)
        syncAudio = (streams.first { $0.isAudio && $0.isJapanese } ?? streams.first(where: \.isAudio)).map { audio in
            (audio.index, audio.ffmpegIndex(in: streams))
        }
        syncStatus = nil
        localEnglish = environment.downloader.englishSubtitles(itemId: item.id)
        englishTrackId = nil
        addingEnglish = false
        showsEnglish = false
        // The saved intro and credits at once (a download has them); Jellyfin's replace them below.
        segments = environment.segments.saved(itemId: item.id)
        currentSegment = nil
        autoSkipped = []
        let segmentsTask = Task { [environment, itemId = item.id] in await environment.segments.refresh(itemId: itemId, client: client) }
        stopKaku()
        if loadLocalSubtitle(itemId: item.id) {
            // A file the user picked on Jimaku (or Kaku's) wins over Jellyfin's.
        } else if let client, source != nil {
            let japanese = JellyfinSubtitlePicker.japanese(in: streams)
            await loadSubtitles(japanese, client: client, item: item, sourceId: sourceId,
                                audioIndex: streams.first { $0.isAudio && $0.isJapanese }?.ffmpegIndex(in: streams))
            guard !isClosed else { return }
            // None on Jellyfin: Kaku may have transcribed it (asked for with the rest of a season).
            if japanese == nil, !session.isExtra { followKaku(itemId: item.id, applies: false) }
        } else {
            loadSavedSubtitles(itemId: item.id)
        }
        let loaded = await segmentsTask.value
        guard self.item?.id == item.id, !isClosed else { return }
        segments = loaded
        updateSegment()
        await resolveUpNext(client: client, item: item)
    }

    /// `operation`'s result, or a timeout error after `seconds`.
    static func within<T: Sendable>(seconds: Double, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw ConnectionError.message("The server took too long to answer.")
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    // MARK: Up Next

    private func resetUpNext() {
        stopCountdown()
        upNext = nil
        suggestions = []
        showsEndCard = false
        upNextCancelled = false
        hasNoNext = false
        askedForSuggestions = false
    }

    /// Finds the next episode: the list the player was opened with, else the series' episodes
    /// (opened from Continue Watching, Lines or Downloads).
    private func resolveUpNext(client: JellyfinClient?, item: JellyfinItem) async {
        if session.isExtra {
            // Nothing follows, and no end card: it just ends.
            session.following = []
            return
        }
        if session.following.isEmpty, item.isEpisode, let seriesId = item.seriesId, let client,
           let episodes = try? await client.episodes(seriesId: seriesId, seasonId: nil) {
            let after = JellyfinUpNext.episodes(after: item.id, in: episodes)
            session.following = after.map(\.id)
            upNext = after.first.map(UpNext.init)
        } else if let nextId = session.following.first {
            let next = try? await client?.item(id: nextId)
            upNext = next.map(UpNext.init) ?? UpNext(itemId: nextId, title: "Next episode")
        }
        // Jellyfin couldn't say what's next (offline): the next downloaded episode of the show.
        if session.following.isEmpty, let current = environment.downloader.metadata(itemId: item.id) {
            let next = environment.downloader.downloadedEpisodes(after: current)
            session.following = next.map(\.itemId)
            upNext = next.first.map { UpNext(itemId: $0.itemId, title: [$0.season.map { "S\($0)" }, $0.episode.map { "E\($0)" }].compactMap(\.self).joined(separator: " · ") + " – " + $0.name) }
        }
        hasNoNext = session.following.isEmpty
        endsSeries = item.isEpisode
        updateUpNext()
    }

    /// Shows or hides the card as playback nears the end (call on time, pause and end changes).
    func updateUpNext() {
        guard item != nil, engine.hasStarted else { return }
        let credits = segments.first { $0.kind == .outro }?.start
        let offer = JellyfinUpNext.offerTime(duration: engine.duration, creditsStart: credits)
        let inWindow = engine.reachedEnd || (offer.map { engine.timePosition >= $0 } ?? false)
        if upNext != nil, !upNextCancelled, sleepTimer != .endOfEpisode, inWindow {
            if upNextCountdown == nil { startCountdown() }
        } else if upNextCountdown != nil {
            // Seeked back before the end, or cancelled.
            stopCountdown()
        }
        if hasNoNext, inWindow, !askedForSuggestions {
            askedForSuggestions = true
            Task { await loadSuggestions() }
        }
        let endCard = hasNoNext && engine.reachedEnd
        if endCard != showsEndCard { showsEndCard = endCard }
    }

    private func startCountdown() {
        upNextCountdown = Self.upNextSeconds
        countdownTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled, let left = self.upNextCountdown else { return }
                // Paused holds the countdown (at the very end mpv stays paused on the last frame).
                if self.engine.isPaused && !self.engine.reachedEnd { continue }
                if left <= 0.25 {
                    // Not from this task: stopping the countdown cancels it, and the next
                    // episode's requests would be cancelled with it.
                    self.countdownTask = nil
                    self.upNextCountdown = nil
                    Task { await self.playNext() }
                    return
                }
                self.upNextCountdown = left - 0.25
            }
        }
    }

    private func stopCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
        upNextCountdown = nil
    }

    /// The card's Cancel: no next episode for this one.
    func cancelUpNext() {
        upNextCancelled = true
        stopCountdown()
    }

    func playUpNext() async {
        stopCountdown()
        await playNext()
    }

    /// Similar series from Jellyfin, the same library first, never a hidden one.
    private func loadSuggestions() async {
        guard let item, let client else { return }
        let target = item.seriesId ?? item.id
        guard let similar = try? await client.similar(itemId: target, limit: 12) else { return }
        var libraries: [String: String] = [:]
        await withTaskGroup(of: (String, String?).self) { group in
            for candidate in similar {
                group.addTask { (candidate.id, try? await client.libraryId(of: candidate.id)) }
            }
            for await (id, library) in group { libraries[id] = library }
        }
        let current = try? await client.libraryId(of: target)
        suggestions = JellyfinUpNext.suggestions(similar, libraries: libraries, currentLibrary: current ?? nil,
                                                 hidden: environment.hiddenLibraries)
    }

    /// Call when the engine's time moves: saves and reports every `saveInterval` seconds, and
    /// right away after a seek.
    func timeChanged() {
        updateSegment()
        guard engine.hasStarted else { return }
        updateUpNext()
        let time = engine.timePosition
        let jumped = lastTime.map { abs(time - $0) > 2 } ?? false
        if let lastTime, time < lastTime { pausedAfterCue = nil }
        armLinePause(at: time, jumped: jumped)
        skipSilence(at: time)
        // Stats: time that played forward, not seeks or pauses.
        if let lastTime, !jumped, !engine.isPaused, time > lastTime {
            unloggedSeconds += time - lastTime
            if unloggedSeconds >= 10 { logWatching() }
        }
        // The system moves the Now Playing position along itself; it needs telling after jumps.
        if jumped || lastTime == nil { updateNowPlaying() }
        lastTime = time
        guard item != nil, jumped || Date().timeIntervalSince(lastSaved) >= Self.saveInterval else { return }
        saveProgress(.progress)
    }

    /// Writes the seconds watched so far to the Stats log, under the show (or the movie).
    private func logWatching() {
        defer { unloggedSeconds = 0 }
        guard let item, unloggedSeconds > 0, !session.isExtra else { return }
        let subject = ActivitySubject(kind: .watching, seriesKey: item.seriesId ?? item.id, seriesTitle: item.seriesName ?? item.name,
                                      itemKey: item.id)
        try? environment.common.activity.record(subject, seconds: unloggedSeconds)
    }

    /// Call when playback pauses or resumes: saved and reported right away.
    func pauseChanged(_ paused: Bool) {
        // Played again by hand while a lookup is open: closing it shouldn't do anything then.
        if !paused { resumesAfterLookup = false }
        if paused, lookupTiming?.paused == nil { lookupTiming?.paused = Date() }
        ScreenAwake.set(!paused)
        updateNowPlaying()
        guard item != nil, sessionStarted else { return }
        // Paused from AirPods or the Lock Screen while away: iOS will suspend the app soon, so
        // the session ends (after the pause report).
        saveProgress(paused ? .paused : .unpaused)
        if paused, inBackground, !inPictureInPicture { endSessionInBackground() }
    }

    /// Keeps reporting while paused (time doesn't move then, so `timeChanged` doesn't).
    private func startHeartbeat() {
        heartbeat?.cancel()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.saveInterval))
                guard let self, !Task.isCancelled else { return }
                if self.item != nil, Date().timeIntervalSince(self.lastSaved) >= Self.saveInterval {
                    self.saveProgress(.progress)
                }
                #if os(iOS)
                // Stats while picture in picture plays (mpv's clock is stopped then).
                if self.pipState == .on, self.pipHandoff?.player.isPlaying == true {
                    self.unloggedSeconds += Self.saveInterval
                    self.logWatching()
                }
                #endif
            }
        }
    }

    /// mpv defaults to the file's default audio, often English: switch to Japanese once.
    func tracksChanged() {
        noteEnglishTrack()
        guard !choseAudio else { return }
        let audio = engine.tracks.filter { $0.type == "audio" }
        guard !audio.isEmpty else { return }
        choseAudio = true
        let isJapanese = { (track: PlayerTrack) in ["jpn", "ja", "jp"].contains(track.language?.lowercased() ?? "") }
        if let selected = audio.first(where: \.isSelected), isJapanese(selected) { return }
        if let japanese = audio.first(where: isJapanese) { engine.selectAudio(japanese.id) }
    }

    func playNext() async {
        guard let next = session.following.first else { return }
        logWatching()
        saveProgress(.stopped)
        finishLocalSubtitle()
        subtitleServerState = .notSaved
        syncStatus = nil
        session = PlaybackSession(itemId: next, title: "", following: Array(session.following.dropFirst()))
        item = nil
        error = nil
        subtitles = nil
        // …and the timing keys' copy of them, or they'd bring the last episode's lines back.
        unshiftedSubtitles = nil
        subtitleOffset = 0
        subtitleState = .loading
        lines.close()
        await open()
    }

    // MARK: Subtitles

    private func loadSubtitles(_ stream: JellyfinMediaStream?, client: JellyfinClient, item: JellyfinItem, sourceId: String,
                               audioIndex: Int?) async {
        guard let stream else {
            subtitleState = .none
            return
        }
        subtitleState = .loading
        do {
            let text = try await client.subtitleText(itemId: item.id, mediaSourceId: sourceId, index: stream.index)
            // The next episode was started meanwhile, or a file was picked on Jimaku (or come
            // from Kaku): these lines aren't wanted any more.
            guard self.item?.id == item.id, !usesLocalSubtitle else { return }
            let track = SubtitleTrack(srt: text)
            subtitles = track
            unshiftedSubtitles = track
            subtitleOffset = 0
            subtitleState = track.cues.isEmpty ? .none : .ready
            subtitleStreamIndex = track.cues.isEmpty ? nil : stream.index
            // Kept for the Lines tab (searchable, readable offline).
            if !track.cues.isEmpty {
                try? environment.transcripts.save(
                    TranscriptInfo.make(item: item, mediaSourceId: sourceId, streamIndex: stream.index, audioIndex: audioIndex),
                    lines: TranscriptLines.mergingBuildUps(track.cues.map { ($0.start, $0.end, $0.text) }))
            }
        } catch {
            guard self.item?.id == item.id, !usesLocalSubtitle else { return }
            // Offline: fall back to a saved copy.
            loadSavedSubtitles(itemId: item.id, failure: error.localizedDescription)
        }
    }

    /// The transcript saved when this was played, opened in Lines or downloaded.
    private func loadSavedSubtitles(itemId: String, failure: String? = nil) {
        if let lines = try? environment.transcripts.lines(itemId: itemId), !lines.isEmpty {
            subtitles = SubtitleTrack(cues: lines.map { SubtitleCue(id: $0.cue, start: $0.start, end: $0.end, text: $0.text) })
            unshiftedSubtitles = subtitles
            subtitleOffset = 0
            subtitleState = .ready
        } else {
            subtitleState = failure.map(SubtitleState.failed) ?? .none
        }
    }

    // MARK: Subtitles from Jimaku

    /// Uses a file picked on Jimaku now, in place of any picked before. It's kept for this
    /// item; it only goes to Jellyfin if the user saves it there.
    func useSubtitle(_ picked: PickedSubtitle, source: String = "jimaku") {
        guard let item else { return }
        if source != "kaku" { stopKaku() }
        try? environment.localSubtitles.save(LocalSubtitle(
            itemId: item.id, source: source, fileName: picked.fileName, format: picked.format.rawValue, data: picked.data,
            savedAt: Date()))
        unshiftedSubtitles = picked.track
        subtitleOffset = 0
        usesLocalSubtitle = true
        isSubtitleSynced = false
        syncStatus = nil
        localSubtitleChanged = true
        subtitles = picked.track
        subtitleState = .ready
        lines.close()
        saveTranscript(picked.track)
        refreshSubtitleServerState()
    }

    // MARK: Subtitles from Kaku

    /// Whether Kaku is set up (Settings ▸ Servers), for the sheet's Transcribe buttons.
    var canUseKaku: Bool { environment.kakuClient() != nil }

    /// Asks Kaku to transcribe this episode (and the rest of its season), then uses its
    /// subtitles once they're ready, like a file picked on Jimaku.
    func transcribeWithKaku(restOfSeason: Bool) async {
        guard let item, let kaku = environment.kakuClient() else { return }
        var ids = [item.id]
        if restOfSeason, let client, let seriesId = item.seriesId,
           let episodes = try? await client.episodes(seriesId: seriesId, seasonId: item.seasonId) {
            ids += JellyfinUpNext.episodes(after: item.id, in: episodes)
                .filter { $0.parentIndexNumber == item.parentIndexNumber }.map(\.id).prefix(99)
        }
        kakuSubtitles = .asking
        do {
            let jobs = try await kaku.requestJellyfin(ids)
            guard self.item?.id == item.id, let job = jobs.first else { return }
            if job.state == .unavailable {
                kakuSubtitles = .unavailable(job.error ?? "Kaku can't transcribe this episode.")
                return
            }
            followKaku(itemId: item.id, applies: true)
        } catch {
            kakuSubtitles = .failed(error.localizedDescription)
        }
    }

    /// Checks Kaku for this episode's subtitles: uses them when ready, follows the queue while
    /// waiting. `applies` false (opening an episode) only uses them when nothing else is.
    private func followKaku(itemId: String, applies: Bool) {
        kakuTask?.cancel()
        guard let kaku = environment.kakuClient() else { return }
        kakuTask = Task { [weak self] in
            while !Task.isCancelled {
                let answer: KakuSubtitlesAnswer
                do {
                    answer = try await kaku.jellyfinSubtitles(itemId: itemId)
                } catch {
                    if applies { self?.kakuSubtitles = .failed(error.localizedDescription) }
                    return
                }
                guard let self, self.item?.id == itemId else { return }
                switch answer {
                case .ready(let text):
                    self.kakuSubtitles = nil
                    let current = self.localSubtitle
                    // A file picked meanwhile (or a Jellyfin track on screen) wins.
                    guard current == nil || current?.source == "kaku",
                          applies || (current == nil && self.subtitles == nil),
                          let picked = try? SubtitleSearchModel.read(name: "Kaku.srt", data: Data(text.utf8)) else { return }
                    self.useSubtitle(picked, source: "kaku")
                    return
                case .pending(let job):
                    if job.state == .failed {
                        self.kakuSubtitles = .failed(job.error ?? "Kaku couldn't transcribe this episode.")
                        return
                    }
                    self.kakuSubtitles = .waiting(job)
                case .missing:
                    if applies { self.kakuSubtitles = .failed("Kaku lost this episode's job. Try again.") }
                    return
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func stopKaku() {
        kakuTask?.cancel()
        kakuTask = nil
        kakuSubtitles = nil
    }

    /// Moves the lines `delta` seconds later (earlier when negative); nil resets. The device's
    /// file keeps its timing; a Jellyfin track is copied to the device first.
    func shiftSubtitles(by delta: Double?) {
        guard let base = unshiftedSubtitles, let item else { return }
        subtitleOffset = delta.map { ((subtitleOffset + $0) * 10).rounded() / 10 } ?? 0
        subtitles = base.offset(by: subtitleOffset)
        guard usesLocalSubtitle else {
            if delta != nil, subtitleStreamIndex != nil {
                Task {
                    guard await copyServerSubtitle() else { return }
                    try? environment.localSubtitles.setOffset(subtitleOffset, itemId: item.id)
                    refreshSubtitleServerState()
                }
            }
            return
        }
        try? environment.localSubtitles.setOffset(subtitleOffset, itemId: item.id)
        localSubtitleChanged = true
        refreshSubtitleServerState()
    }

    /// Makes the Jellyfin track on screen a copy on the device (as ASS when it is one, so its
    /// styling goes back up with it), with the current timing; from then on it's retimed and
    /// saved like a Jimaku file, and saving replaces the server's file when it's a separate one.
    func copyServerSubtitle() async -> Bool {
        if usesLocalSubtitle { return true }
        guard let item, let client, let mediaSourceId, let index = subtitleStreamIndex,
              let stream = mediaStreams.first(where: { $0.index == index }) else { return false }
        var format = ["ass", "ssa"].contains(stream.codec?.lowercased() ?? "") ? SubtitleFile.Format.ass : .srt
        var text = try? await client.subtitleText(itemId: item.id, mediaSourceId: mediaSourceId, index: index, format: format.rawValue)
        if text == nil, format != .srt {
            format = .srt
            text = try? await client.subtitleText(itemId: item.id, mediaSourceId: mediaSourceId, index: index)
        }
        // The next episode was started meanwhile: this copy is the last one's.
        guard self.item?.id == item.id else { return false }
        guard let text, !usesLocalSubtitle else { return usesLocalSubtitle }
        let offset = subtitleOffset
        try? environment.localSubtitles.save(LocalSubtitle(
            itemId: item.id, source: "jellyfin", fileName: stream.displayTitle ?? stream.title ?? "Japanese", format: format.rawValue,
            data: Data(text.utf8), offset: offset, savedAt: Date(), serverIndex: index,
            serverPath: stream.isExternal == true ? stream.path : nil))
        _ = loadLocalSubtitle(itemId: item.id)
        localSubtitleChanged = true
        return true
    }

    /// The device's copy of this episode's Japanese subtitles (a retimed Jellyfin track or a Jimaku file).
    var localSubtitle: LocalSubtitle? {
        _ = subtitleServerState
        return item.flatMap { try? environment.localSubtitles.subtitle(itemId: $0.id) }
    }

    /// The server's Japanese text tracks, for the Subtitles sheet.
    var japaneseServerTracks: [JellyfinMediaStream] { JellyfinSubtitlePicker.japaneseTracks(in: mediaStreams) }

    /// The Jellyfin track on screen (nil while the device's copy is used).
    var serverTrackIndex: Int? { usesLocalSubtitle ? nil : subtitleStreamIndex }

    /// Switches to the device's copy, or to one of the server's tracks.
    func chooseSubtitles(serverIndex: Int?) async {
        guard let item else { return }
        if serverIndex == nil {
            _ = loadLocalSubtitle(itemId: item.id)
            return
        }
        guard let stream = mediaStreams.first(where: { $0.index == serverIndex }), let client, let mediaSourceId else { return }
        finishLocalSubtitle()
        usesLocalSubtitle = false
        lines.close()
        await loadSubtitles(stream, client: client, item: item, sourceId: mediaSourceId,
                            audioIndex: mediaStreams.first { $0.isAudio && $0.isJapanese }?.ffmpegIndex(in: mediaStreams))
    }

    /// Why the last save to Jellyfin failed (e.g. no subtitle permission), shown in the sheet.
    private(set) var subtitleSaveError: String?

    /// Back to the file as downloaded, with no timing fix (undoes Auto-Sync too).
    func resetSubtitleTiming() {
        guard usesLocalSubtitle else { return shiftSubtitles(by: nil) }
        guard let item else { return }
        if isSubtitleSynced {
            try? environment.localSubtitles.restoreOriginal(itemId: item.id)
            _ = loadLocalSubtitle(itemId: item.id)
        } else {
            subtitleOffset = 0
            subtitles = unshiftedSubtitles
            try? environment.localSubtitles.setOffset(0, itemId: item.id)
        }
        localSubtitleChanged = true
        syncStatus = nil
        refreshSubtitleServerState()
    }

    /// Lines the file up with the video automatically (alass's method, on the device): to
    /// one of the video's own subtitle tracks, else to the speech in its audio. The file is
    /// rewritten with the new timing; Reset goes back to the download.
    func autoSyncSubtitles() async {
        if !usesLocalSubtitle, syncStatus != .working { guard await copyServerSubtitle() else { return } }
        guard usesLocalSubtitle, syncStatus != .working, let item,
              let saved = try? environment.localSubtitles.subtitle(itemId: item.id),
              let format = SubtitleFile.Format(rawValue: saved.format),
              let original = SubtitleFile.decode(saved.originalData ?? saved.data) else { return }
        syncStatus = .working
        defer { syncProgress = nil }
        let spans = SubtitleSync.spans(SubtitleFile.track(original, format: format))
        var lastError: String?
        for reference in syncReferenceSources() {
            let referenceSpans: [SubtitleSync.Span]
            do {
                referenceSpans = try await reference.load()
            } catch {
                lastError = error.localizedDescription
                continue
            }
            let result = await Task.detached(priority: .userInitiated) { SubtitleSync.align(spans, to: referenceSpans) }.value
            guard self.item?.id == item.id else { return }
            guard let result, result.match >= Self.syncMinimumMatch else { continue }
            let text = SubtitleFile.retimed(original, format: format) { result.shift(at: $0) }
            do {
                try environment.localSubtitles.saveSynced(Data(text.utf8), itemId: item.id)
            } catch {
                syncStatus = .failed("Couldn't save the synced subtitles: \(error.localizedDescription)")
                return
            }
            let track = SubtitleFile.track(text, format: format)
            unshiftedSubtitles = track
            subtitleOffset = 0
            subtitles = track
            isSubtitleSynced = true
            localSubtitleChanged = true
            refreshSubtitleServerState()
            syncStatus = .done("Synced to \(reference.name): \(Self.describe(result))")
            return
        }
        syncStatus = .failed(lastError.map { "Couldn't sync: \($0)" } ?? "Couldn't find a good match to sync to. The timing is unchanged.")
    }

    /// Below this share of matched speech a sync is more likely wrong than right.
    static let syncMinimumMatch = 0.4

    /// "moved 1.1 s earlier", or "2 parts (−2.7 s, +51.9 s)".
    static func describe(_ result: SubtitleSync.Result) -> String {
        let shifts = result.parts.map(\.shift)
        if shifts.count == 1 {
            let shift = shifts[0]
            if abs(shift) < 0.05 { return "the timing was already right" }
            return String(format: "moved %.1f s %@", abs(shift), shift > 0 ? "later" : "earlier")
        }
        let list = shifts.map { ($0 >= 0 ? "+" : "−") + String(format: "%.1f s", abs($0)) }.joined(separator: ", ")
        return "\(shifts.count) parts (\(list))"
    }

    struct SyncReference {
        var name: String
        var load: () async throws -> [SubtitleSync.Span]
    }

    /// What Auto-Sync can line up with, best first.
    private func syncReferenceSources() -> [SyncReference] {
        var sources: [SyncReference] = []
        #if DEBUG
        // UI tests: the picked lines themselves, 2 s later.
        if ProcessInfo.processInfo.environment["UITEST_SYNC_REFERENCE"] != nil, let track = unshiftedSubtitles {
            sources.append(SyncReference(name: "the test reference") {
                SubtitleSync.spans(track).map { SubtitleSync.Span(start: $0.start + 2, end: $0.end + 2) }
            })
        }
        #endif
        if let localEnglish {
            sources.append(SyncReference(name: "the English subtitles") {
                let data = try Data(contentsOf: localEnglish)
                return Self.spans(data: data, fileName: localEnglish.lastPathComponent)
            })
        }
        if let client, let item, let mediaSourceId {
            for stream in syncReferences.prefix(3) {
                let language = stream.language.flatMap { Locale.current.localizedString(forLanguageCode: $0) }
                sources.append(SyncReference(name: language.map { "the \($0) subtitles" } ?? "the video's subtitles") {
                    let text = try await client.subtitleText(itemId: item.id, mediaSourceId: mediaSourceId, index: stream.index)
                    return SubtitleSync.spans(SubtitleTrack(srt: text))
                })
            }
        }
        // The speech in the audio: from the download, else a small audio-only stream.
        let progress = reportSyncProgress
        if let localFile {
            let path = localFile.path(percentEncoded: false), track = syncAudio?.ffmpeg
            sources.append(SyncReference(name: "the audio") {
                try await MediaClipper.speech(from: path, audioTrack: track, progress: progress)
            })
        } else if let client, let item, let mediaSourceId {
            let url = client.audioOnlyStreamURL(itemId: item.id, mediaSourceId: mediaSourceId, audioIndex: syncAudio?.jellyfin)
            let headers = client.playbackHeaders
            sources.append(SyncReference(name: "the audio") {
                try await MediaClipper.speech(from: url.absoluteString, headers: headers, progress: progress)
            })
        }
        return sources
    }

    private nonisolated var reportSyncProgress: @Sendable (Double) -> Void {
        { [weak self] seconds in
            Task { @MainActor in
                guard let self, self.syncStatus == .working else { return }
                self.syncProgress = PlaybackView.format(seconds)
            }
        }
    }

    private static func spans(data: Data, fileName: String) -> [SubtitleSync.Span] {
        guard let text = SubtitleFile.decode(data), let format = SubtitleFile.format(fileName: fileName, text: text) else { return [] }
        return SubtitleSync.spans(SubtitleFile.track(text, format: format))
    }

    /// Queues the file, with the current timing, for Jellyfin (next to the episode). Asked for
    /// by the user only, after confirming.
    func saveSubtitleToJellyfin() {
        guard let item, let saved = try? environment.localSubtitles.subtitle(itemId: item.id),
              let format = SubtitleFile.Format(rawValue: saved.format) else { return }
        // Untouched files go up as they came (styling and all); retimed ones shifted in place.
        var data = saved.data
        if saved.offset != 0, let text = SubtitleFile.decode(saved.data) {
            data = Data(SubtitleFile.shifted(text, format: format, by: saved.offset).utf8)
        }
        do {
            let file = try environment.common.outboxMedia.store(data, fileExtension: format.rawValue)
            try environment.common.outbox.enqueue(
                JellyfinSubtitlePayload(itemId: item.id, format: format.rawValue, replacesPath: saved.isServerCopy ? saved.serverPath : nil),
                kind: .jellyfinSubtitle,
                media: [OutboxMediaInput(field: JellyfinSubtitleHandler.mediaField, filename: file)])
            try environment.localSubtitles.markQueued(itemId: item.id, at: Date())
            environment.common.syncNow()
        } catch {
            self.error = "Couldn't queue the subtitles for Jellyfin: \(error.localizedDescription)"
        }
        refreshSubtitleServerState()
    }

    func refreshSubtitleServerState() {
        guard let item, let saved = try? environment.localSubtitles.subtitle(itemId: item.id) else {
            subtitleServerState = .notSaved
            subtitleSaveError = nil
            return
        }
        subtitleServerState = saved.serverState
        let failed = ((try? environment.common.outbox.jobs(states: [.failed])) ?? []).first {
            $0.kind == .jellyfinSubtitle && (try? $0.decodePayload(JellyfinSubtitlePayload.self))?.itemId == item.id
        }
        subtitleSaveError = saved.serverState == .saved ? nil : failed?.lastError
    }

    /// The saved Jimaku file for the item, if there is one.
    private func loadLocalSubtitle(itemId: String) -> Bool {
        guard let saved = try? environment.localSubtitles.subtitle(itemId: itemId),
              let text = SubtitleFile.decode(saved.data), let format = SubtitleFile.Format(rawValue: saved.format) else {
            usesLocalSubtitle = false
            return false
        }
        let track = SubtitleFile.track(text, format: format)
        unshiftedSubtitles = track
        subtitleOffset = saved.offset
        subtitleServerState = saved.serverState
        isSubtitleSynced = saved.originalData != nil
        usesLocalSubtitle = true
        localSubtitleChanged = false
        subtitles = track.offset(by: saved.offset)
        subtitleState = track.cues.isEmpty ? .none : .ready
        return true
    }

    /// Saves the retimed lines for Lines, once per change.
    private func finishLocalSubtitle() {
        guard localSubtitleChanged, let subtitles else { return }
        localSubtitleChanged = false
        saveTranscript(subtitles)
    }

    private func saveTranscript(_ track: SubtitleTrack) {
        guard let item, let mediaSourceId else { return }
        try? environment.transcripts.save(
            TranscriptInfo.make(item: item, mediaSourceId: mediaSourceId, streamIndex: -1,
                                audioIndex: engine.tracks.first { $0.type == "audio" && $0.isSelected }?.ffIndex),
            lines: TranscriptLines.mergingBuildUps(track.cues.map { ($0.start, $0.end, $0.text) }))
    }

    /// The Japanese lines on screen now.
    var currentCues: [SubtitleCue] {
        subtitles?.cues(at: engine.timePosition) ?? []
    }

    func previousLine() {
        guard let cue = subtitles?.previous(before: engine.timePosition) else { return }
        engine.seek(to: cue.start)
    }

    func nextLine() {
        guard let cue = subtitles?.next(after: engine.timePosition) else { return }
        engine.seek(to: cue.start)
    }

    /// Goes back to the line before the one on screen and plays (AirPods triple press).
    func playLineBefore() {
        guard let cue = subtitles?.lineBefore(engine.timePosition) else { return }
        engine.seek(to: cue.start)
        engine.setPaused(false)
    }

    /// Plays the current (or last) line again from its start.
    func replayLine() {
        guard let cue = subtitles?.currentOrPrevious(at: engine.timePosition) else { return }
        engine.seek(to: cue.start)
        engine.setPaused(false)
    }

    /// English on or off. The file is added once, in the background (Jellyfin can take a while
    /// to pull it out of a big video file); turned off before it's in, it stays off when it comes.
    func toggleEnglish() {
        if showsEnglish {
            engine.selectSubtitle(nil)
            showsEnglish = false
            return
        }
        showsEnglish = true
        if let englishTrackId {
            engine.selectSubtitle(englishTrackId)
        } else if addingEnglish {
            // Selected as it comes in.
        } else if let localEnglish {
            addingEnglish = true
            engine.showSubtitles(from: localEnglish)
        } else if let englishStream, let client, let item, let mediaSourceId {
            addingEnglish = true
            engine.showSubtitles(from: client.subtitleURL(itemId: item.id, mediaSourceId: mediaSourceId, index: englishStream.index))
        }
    }

    /// The English file is being added (mpv selects it when it's in).
    @ObservationIgnored private var addingEnglish = false

    /// Remembers mpv's id for the English file once it's in, and keeps mpv's subtitle to the
    /// switch: the file selects itself as it comes, even if English was turned off meanwhile.
    private func noteEnglishTrack() {
        if englishTrackId == nil, let added = engine.tracks.first(where: { $0.type == "sub" && $0.isExternal })?.id {
            englishTrackId = added
            addingEnglish = false
        }
        let selected = engine.tracks.first { $0.type == "sub" && $0.isSelected }?.id
        if !showsEnglish, selected != nil {
            engine.selectSubtitle(nil)
        } else if showsEnglish, let englishTrackId, selected != englishTrackId {
            engine.selectSubtitle(englishTrackId)
        }
    }

    // MARK: Lookup and mining

    /// Pauses and looks up the word at `characterIndex` of `cue`'s sentence. If it was
    /// playing, closing the popup plays again.
    func lookUp(_ cue: SubtitleCue, characterIndex: Int) {
        // A finger of a two-finger tap on the line: that tap pauses, nothing is looked up.
        guard !isPartOfTwoFingerTap else { return }
        lookUpTapped = (Date(), !engine.isPaused)
        lookupTiming = (Date(), nil, lookupState())
        if !engine.isPaused { resumesAfterLookup = true }
        engine.setPaused(true)
        lines.lookUp(cue.text, characterIndex: characterIndex, key: "cue-\(cue.id)", context: miningContext(for: cue)) { [weak self] seconds in
            self?.lookupShown(lookupSeconds: seconds)
        }
    }

    /// When the last two-finger tap was (a one-finger tap that comes with it is ignored).
    @ObservationIgnored private(set) var twoFingerTappedAt = Date.distantPast
    /// The last lookup from a line: when, and whether it was playing then.
    @ObservationIgnored private var lookUpTapped: (date: Date, wasPlaying: Bool)?

    /// A one-finger tap now would be part of the two-finger tap just made.
    var isPartOfTwoFingerTap: Bool { Date().timeIntervalSince(twoFingerTappedAt) < TwoFingerTapLimits.suppression }

    /// Two fingers tapped anywhere on the player: pause or play. A line's lookup that one of its
    /// fingers set off a moment before is undone first (the two fingers meant pause, not a word),
    /// and the toggle goes from how it was before that lookup.
    func twoFingerTapped() {
        let now = Date()
        twoFingerTappedAt = now
        if let lookUp = lookUpTapped, now.timeIntervalSince(lookUp.date) < TwoFingerTapLimits.suppression, popup != nil {
            lookUpTapped = nil
            resumesAfterLookup = false
            lookupTiming = nil
            popup = nil
            lines.close()
            engine.setPaused(lookUp.wasPlaying)
            return
        }
        // With a lookup open (from before), only the popup's own taps count, as before.
        guard popup == nil else { return }
        engine.togglePause()
    }

    /// A lookup on its way to the popup: when it was tapped, when the engine reported it paused,
    /// and how the player was then. A slow one goes in the log (`slowLookup`).
    @ObservationIgnored private var lookupTiming: (tapped: Date, paused: Date?, state: String)?
    static let slowLookup: Double = 0.3

    private func lookupState() -> String {
        [String(format: "%.1f s", engine.timePosition), engine.isPaused ? "paused" : "playing",
         engine.isBuffering ? "buffering" : nil, pausesAfterLines ? "pausing after lines" : nil,
         environment.common.lookup.looksUpOnHost ? "looked up on the Hachidori host" : nil]
            .compactMap { $0 }.joined(separator: ", ")
    }

    private func lookupShown(lookupSeconds: Double) {
        guard let timing = lookupTiming else { return }
        lookupTiming = nil
        let total = Date().timeIntervalSince(timing.tapped)
        guard total >= Self.slowLookup else { return }
        let ms = { (seconds: Double) in "\(Int((seconds * 1000).rounded())) ms" }
        let paused = timing.paused.map { ms($0.timeIntervalSince(timing.tapped)) } ?? "no change reported"
        AppLog.info(.playback, "Slow lookup: the popup came \(ms(total)) after the tap (paused after \(paused), dictionary \(ms(lookupSeconds))); \(timing.state)")
    }

    // MARK: Keyboard shortcuts

    /// Runs a keyboard shortcut; the keys and menu come from `PlayerShortcut`.
    func perform(_ shortcut: PlayerShortcut) {
        switch shortcut {
        case .playPause: engine.togglePause()
        case .back5: engine.seek(by: -5)
        case .forward5: engine.seek(by: 5)
        case .back1: engine.seek(by: -1)
        case .forward1: engine.seek(by: 1)
        case .previousLine: previousLine()
        case .nextLine: nextLine()
        case .replayLine: replayLine()
        case .lineBefore: playLineBefore()
        case .pauseAfterLines: setPausesAfterLines(!pausesAfterLines)
        case .condensed: if subtitles != nil { setCondensed(!condensed) }
        case .lookUpLine:
            if let cue = subtitles?.currentOrPrevious(at: engine.timePosition) { lookUp(cue, characterIndex: 0) }
        case .search:
            engine.setPaused(true)
            showsSearch = true
        case .slower: setSpeed(engine.speed / 1.1)
        case .faster: setSpeed(engine.speed * 1.1)
        case .halfSpeed: setSpeed(engine.speed / 2)
        case .doubleSpeed: setSpeed(engine.speed * 2)
        case .normalSpeed: setSpeed(1)
        case .frameBack: engine.frameStep(forward: false)
        case .frameForward: engine.frameStep(forward: true)
        case .loop: cycleLoop()
        case .volumeDown, .volumeUp:
            engine.setVolume(engine.volume + (shortcut == .volumeUp ? 2 : -2))
            showOSD("Volume \(Int(engine.volume.rounded()))%" + (engine.isMuted ? " (muted)" : ""))
        case .mute:
            engine.setMuted(!engine.isMuted)
            showOSD(engine.isMuted ? "Muted" : "Sound on")
        case .nextAudio: nextAudioTrack()
        case .toggleJapanese:
            showsJapanese.toggle()
            showOSD(showsJapanese ? "Japanese subtitles shown" : "Japanese subtitles hidden")
        case .nextSubtitles: Task { await nextJapaneseSubtitles() }
        case .subtitlesEarlier, .subtitlesLater:
            guard unshiftedSubtitles != nil else { return showOSD("No Japanese subtitles") }
            shiftSubtitles(by: shortcut == .subtitlesLater ? 0.1 : -0.1)
            showOSD(String(format: "Subtitle timing %+.1f s", subtitleOffset))
        case .english:
            guard hasEnglish || showsEnglish else { return showOSD("No English subtitles") }
            toggleEnglish()
            showOSD(showsEnglish ? "English subtitles on" : "English subtitles off")
        case .skip: skipSegment()
        case .previousChapter, .nextChapter: moveChapter(forward: shortcut == .nextChapter)
        case .previousEpisode: Task { await playPreviousEpisode() }
        case .nextEpisode:
            guard nextItemId != nil else { return showOSD("No next episode") }
            Task { await playNext() }
        case .info: toggleStreamInfo()
        case .fullScreen: PlayerWindow.toggleFullScreen()
        case .shortcuts: showsShortcuts.toggle()
        case .close: closeAction?()
        }
    }

    private func setSpeed(_ value: Double) {
        engine.setSpeed(value)
        showOSD(String(format: "Speed %.2f×", engine.speed))
        // Kept for the next video (and the next launch).
        var settings = PlayerSettings.load(environment.common.database)
        if settings.speed != engine.speed {
            settings.speed = engine.speed
            try? settings.save(environment.common.database)
        }
    }

    /// mpv's A–B loop: the first press marks the start, the second the end, the third clears it.
    private func cycleLoop() {
        let now = engine.timePosition
        switch engine.loop {
        case (nil, _):
            engine.setLoop(start: now, end: nil)
            showOSD("Loop start \(PlaybackView.format(now))")
        case (let start?, nil) where now > start:
            engine.setLoop(start: start, end: now)
            showOSD("Looping \(PlaybackView.format(start))–\(PlaybackView.format(now))")
        default:
            engine.setLoop(start: nil, end: nil)
            showOSD("Loop off")
        }
    }

    private func nextAudioTrack() {
        let audio = engine.tracks.filter { $0.type == "audio" }
        guard audio.count > 1 else { return showOSD(audio.isEmpty ? "No audio" : "Only one audio track") }
        let current = audio.firstIndex(where: \.isSelected) ?? -1
        let next = audio[(current + 1) % audio.count]
        engine.selectAudio(next.id)
        showOSD("Audio \((current + 1) % audio.count + 1)/\(audio.count): " + Self.describe(language: next.language, title: next.title))
    }

    /// Cycles through Jellyfin's Japanese text tracks, with the Jimaku file first if there is one.
    private func nextJapaneseSubtitles() async {
        guard let item else { return }
        let streams = JellyfinSubtitlePicker.japaneseTracks(in: mediaStreams)
        let hasLocal = (try? environment.localSubtitles.subtitle(itemId: item.id)) != nil
        let count = streams.count + (hasLocal ? 1 : 0)
        guard count > 1 else { return showOSD(count == 0 ? "No Japanese subtitles" : "Only one Japanese subtitle track") }
        // Where we are in the list: the Jimaku file is position 0 when there is one.
        let current = usesLocalSubtitle ? 0 : (streams.firstIndex { $0.index == subtitleStreamIndex } ?? -1) + (hasLocal ? 1 : 0)
        let next = (current + 1) % count
        if hasLocal && next == 0 {
            _ = loadLocalSubtitle(itemId: item.id)
            let retimed = (try? environment.localSubtitles.subtitle(itemId: item.id))?.isServerCopy == true
            showOSD("Japanese subtitles 1/\(count): " + (retimed ? "your retimed copy" : "the file from Jimaku"))
            return
        }
        let stream = streams[next - (hasLocal ? 1 : 0)]
        guard let client, let mediaSourceId else { return showOSD("Can\u{2019}t switch subtitles offline") }
        finishLocalSubtitle()
        usesLocalSubtitle = false
        lines.close()
        await loadSubtitles(stream, client: client, item: item, sourceId: mediaSourceId,
                            audioIndex: mediaStreams.first { $0.isAudio && $0.isJapanese }?.ffmpegIndex(in: mediaStreams))
        showOSD("Japanese subtitles \(next + 1)/\(count): " + Self.describe(language: nil, title: stream.title ?? stream.codec?.uppercased()))
    }

    /// The previous episode in the series' order (`<`).
    private func playPreviousEpisode() async {
        guard let item, item.isEpisode, let seriesId = item.seriesId, let client,
              let episodes = try? await client.episodes(seriesId: seriesId, seasonId: nil),
              let previous = JellyfinUpNext.episode(before: item.id, in: episodes) else {
            return showOSD("No previous episode")
        }
        session.following = JellyfinUpNext.episodes(after: previous.id, in: episodes).map(\.id)
        session.following.insert(previous.id, at: 0)
        await playNext()
    }

    private func toggleStreamInfo() {
        infoTask?.cancel()
        if streamInfo != nil {
            streamInfo = nil
            return
        }
        infoTask = Task { [weak self] in
            // Refreshed each second for a few seconds, like mpv's stats.
            for _ in 0..<8 {
                guard let self, !Task.isCancelled else { return }
                self.streamInfo = self.readStreamInfo()
                try? await Task.sleep(for: .seconds(1))
            }
            if !Task.isCancelled { self?.streamInfo = nil }
        }
    }

    /// While buffering on a connection slower than the video: both speeds, so it's clear the
    /// waits aren't a fault. Nil when the stream is keeping up or nothing's been measured yet.
    var slowStreamNote: String? {
        guard let speed = engine.streamSpeed, let needed = engine.averageBitRate ?? transcodeBitrate.map(Double.init),
              speed < needed * 0.95 else { return nil }
        func megabits(_ bits: Double) -> String { (bits / 1_000_000).formatted(.number.precision(.fractionLength(1))) }
        return "Arriving at \(megabits(speed)) Mbps\nThis video needs \(megabits(needed))"
    }

    // MARK: Streaming quality

    /// True when the quality can be chosen: a stream, not a download or a test file.
    var canChooseQuality: Bool { item != nil && localFile == nil && client != nil }

    /// The quality to offer while buffering on a connection slower than the video: the best one
    /// the connection keeps up with, when that's lower than what's playing.
    var lowerQualityOffer: (name: String, bitrate: Int)? {
        var offered = canChooseQuality
        #if DEBUG
        // UI tests: the offer on a test video too (which has no qualities), to see where it sits.
        if ProcessInfo.processInfo.environment["UITEST_QUALITY_OFFER"] != nil { offered = true }
        #endif
        guard offered, slowStreamNote != nil, let speed = engine.streamSpeed else { return nil }
        let fitting = PlayerSettings.streamQuality(fitting: speed)
        let playing = transcodeBitrate ?? Int.max
        guard fitting < playing, let quality = PlayerSettings.streamQualities.first(where: { $0.bitrate == fitting }) else { return nil }
        return quality
    }

    /// Changes the streaming quality (kept for the next videos too) and carries on from the
    /// same place at the new one.
    func chooseQuality(_ bitrate: Int) {
        guard bitrate != look.maxStreamBitrate else { return }
        setLook { $0.maxStreamBitrate = bitrate }
        let name = PlayerSettings.streamQualities.first { $0.bitrate == bitrate }?.name ?? ""
        showOSD("Quality: \(name)")
        guard canChooseQuality, engine.hasStarted else { return }
        // The session at the old quality ends (the server stops its transcode); a new one starts.
        let position = engine.timePosition
        saveProgress(.stopped)
        session.startAt = position
        Task { await open() }
    }

    /// mpv started or stopped waiting for the stream. The spinner comes after a moment (a seek
    /// refills in less); each wait goes in the log, to tell a slow network from anything else.
    func bufferingChanged() {
        let waiting = engine.isBuffering && engine.hasStarted
        bufferingTask?.cancel()
        if waiting {
            bufferingTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                if !Task.isCancelled { self?.showsBuffering = true }
            }
        } else {
            showsBuffering = false
        }
        guard engine.hasStarted || !engine.isBuffering else { return }
        if let line = stalls.note(buffering: engine.isBuffering, position: engine.timePosition) {
            let speeds = engine.averageBitRate.map { " (video \(Int($0 / 1000)) kbps, next wait gathers \(engine.bufferWait.seconds) s)" } ?? ""
            AppLog.info(.playback, "\(line)\(speeds): \(item?.name ?? session.title)")
        }
    }

    /// Once a second while the player is open: playback that should be moving and isn't goes in
    /// the log (#143), with how the video is playing. It only reads the engine's state.
    private func startStuckWatch() {
        stuckWatch?.cancel()
        stuckWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                self.checkStuck()
            }
        }
    }

    private func checkStuck() {
        // Picture in picture stops the engine's clock on purpose (AVPlayer plays then).
        let playing = engine.hasStarted && !engine.isPaused && !engine.isBuffering && !engine.reachedEnd && !inPictureInPicture
        guard let line = stuck.check(position: engine.timePosition, playing: playing) else { return }
        let how = transcodeBitrate.map { "transcoded to \($0 / 1000) kbps" } ?? (localFile == nil ? "streamed as is" : "downloaded")
        AppLog.info(.playback, "\(line) [\(how)\(inBackground ? ", in the background" : "")]: \(item?.name ?? session.title)")
    }

    private func readStreamInfo() -> [(label: String, value: String)] {
        // What the engine decodes, then what only the player knows.
        var rows: [(String, String)] = engine.streamInfo.map { ($0.label, $0.value) }
        if let waits = stalls.summary { rows.append(("Waited for stream", waits)) }
        if let hangs = stuck.summary { rows.append(("Stuck while playing", hangs)) }
        if let transcodeBitrate {
            rows.append(("Quality", "transcoded to \(PlayerSettings.streamQualities.first { $0.bitrate == transcodeBitrate }?.name ?? "\(transcodeBitrate / 1000) kbps")"))
        } else if localFile == nil {
            rows.append(("Quality", "original"))
        }
        rows.append(("Speed", String(format: "%.2f×", engine.speed)))
        return rows
    }

    /// "Japanese · Commentary" from a track's language code and title.
    static func describe(language: String?, title: String?) -> String {
        let name = language.flatMap { Locale.current.localizedString(forLanguageCode: $0) }
        let text = [name, title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return text.isEmpty ? "Untitled" : text
    }

    /// Pinched out to fill the screen (cropped); only where the layout allows it. It lasts while
    /// the player stays open, so the next episodes (Up Next) play filled too.
    private(set) var fillsScreen = false

    func setFillsScreen(_ fills: Bool) {
        guard fills != fillsScreen else { return }
        fillsScreen = fills
        showOSD(fills ? "Zoomed to Fill" : "Fit to Screen")
    }

    // MARK: Chapters

    /// The video's chapters: Jellyfin's, or the file's own (a download, a local file).
    var chapters: PlayerChapters {
        let server = (item?.chapters ?? []).map { (start: $0.start, name: $0.name) }
        let list = server.count >= 2 ? server : engine.fileChapters.map { (start: $0.start, name: $0.title) }
        return PlayerChapters(list, duration: engine.duration)
    }

    /// Previous or next chapter (Page Up and Page Down, and the options menu).
    func moveChapter(forward: Bool) {
        let chapters = chapters
        guard !chapters.isEmpty else { return showOSD("No chapters") }
        let time = engine.timePosition
        guard let target = forward ? chapters.nextStart(from: time) : chapters.previousStart(from: time) else {
            return showOSD("Last chapter")
        }
        engine.seek(to: target)
        showOSD(chapters.name(at: target) ?? "Chapter")
    }

    func showOSD(_ text: String) {
        osd = text
        osdTask?.cancel()
        osdTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { self?.osd = nil }
        }
    }

    // MARK: Segments

    private func updateSegment() {
        // While loading, the time reads 0 before jumping to the resume point: not in the intro.
        guard engine.hasStarted else { return }
        let segment = JellyfinMediaSegment.at(engine.timePosition, in: segments)
        if segment != currentSegment { currentSegment = segment }
        guard let segment, segment.skipsAutomatically, !autoSkipped.contains(segment.start),
              PlayerSettings.load(environment.common.database).autoSkipsIntros else { return }
        autoSkipped.insert(segment.start)
        skipSegment()
        showNote("Skipped \(segment.kind == .recap ? "Recap" : "Intro")")
    }

    /// The skip button: past the segment, or on to the next episode during the credits.
    func skipSegment() {
        guard let segment = currentSegment ?? JellyfinMediaSegment.at(engine.timePosition, in: segments) else { return }
        if segment.kind == .outro, nextItemId != nil {
            Task { await playNext() }
            return
        }
        // Never seek past the end (that would stop instead of showing the last moment).
        let end = engine.duration > 0 ? min(segment.end, engine.duration - 0.5) : segment.end
        engine.seek(to: end)
        currentSegment = nil
    }

    var skipTitle: String? {
        guard let segment = currentSegment else { return nil }
        return segment.kind == .outro && nextItemId != nil ? "Next Episode" : segment.skipTitle
    }

    private func showNote(_ text: String, seconds: Double = 2) {
        skipNote = text
        noteTask?.cancel()
        noteTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { skipNote = nil }
        }
    }

    #if DEBUG
    /// Unit tests: Japanese lines without opening a video.
    func useSubtitlesForTests(_ track: SubtitleTrack) { subtitles = track }

    /// Unit tests: what `open` keeps and sends once an item is loaded, without a server.
    func openedForTests(_ item: JellyfinItem) async {
        self.item = item
        mediaSourceId = item.id
        lastSaved = Date()
        report(.started, position: 0)
        await resolveUpNext(client: nil, item: item)
    }

    /// Unit tests: a server to fetch subtitles from, with the item's streams and the Japanese
    /// track on screen.
    func useServerForTests(_ client: JellyfinClient, streams: [JellyfinMediaStream], subtitleIndex: Int?) {
        self.client = client
        mediaStreams = streams
        subtitleStreamIndex = subtitleIndex
    }

    /// UI tests: `UITEST_PLAYER_SEGMENTS="Intro:0:20,Outro:50:60"` for the local test video.
    private static func testSegments() -> [JellyfinMediaSegment] {
        (ProcessInfo.processInfo.environment["UITEST_PLAYER_SEGMENTS"] ?? "").split(separator: ",").compactMap { part in
            let fields = part.split(separator: ":")
            guard fields.count == 3, let kind = JellyfinMediaSegment.Kind(rawValue: String(fields[0])),
                  let start = Double(fields[1]), let end = Double(fields[2]) else { return nil }
            return JellyfinMediaSegment(kind: kind, start: start, end: end)
        }
    }
    #endif

    func popupClosed() {
        lines.close()
        if resumesAfterLookup {
            resumesAfterLookup = false
            engine.setPaused(false)
        }
    }

    /// Card media for `cue` (or, from the magnifier, the line at the paused moment).
    func miningContext(for cue: SubtitleCue? = nil) -> VideoMiningContext? {
        guard let item, let mediaSourceId else { return nil }
        let time = engine.timePosition
        let cue = cue ?? subtitles?.currentOrPrevious(at: time)
        // Without a line, a few seconds around the paused moment.
        let start = cue?.start ?? max(time - 3, 0)
        let end = cue?.end ?? time + 1
        return VideoMiningContext(
            client: client, localFile: localFile, item: item, mediaSourceId: mediaSourceId, start: start, end: end, at: time,
            audioTrack: engine.tracks.first { $0.type == "audio" && $0.isSelected }?.ffIndex,
            animated: environment.animatedCardPictures)
    }

    /// The player has closed: what's left of it (a menu still open, #354) does nothing more.
    private(set) var isClosed = false

    func close() {
        isClosed = true
        clearMenuTracking()
        stuckWatch?.cancel()
        #if os(iOS)
        endAirPlayVideo(.closing)
        #endif
        logWatching()
        stopKaku()
        stopCountdown()
        nowPlaying.stop()
        ScreenAwake.set(false)
        heartbeat?.cancel()
        if item != nil { saveProgress(.stopped) }
        finishLocalSubtitle()
        thumbnails?.close()
        engine.shutdown()
        NotificationCenter.default.post(name: .playbackDidClose, object: nil)
    }

    /// `position`: where playback is when mpv's time doesn't say yet (a seek still landing).
    private func saveProgress(_ event: JellyfinProgressPayload.Event, at position: Double? = nil) {
        guard let item, !session.isExtra else { return }
        lastSaved = Date()
        // Nothing has played yet (still loading, or the stream failed): mpv's time reads 0, or the
        // last episode's. Saving it would wipe the resume point, or put the next episode near
        // its end. Only close the session, where it started.
        guard engine.hasStarted else {
            if event == .stopped, sessionStarted { report(.stopped, position: startPosition) }
            return
        }
        let duration = engine.duration > 0 ? engine.duration : item.duration ?? 0
        var position = position ?? (engine.reachedEnd ? duration : engine.timePosition)
        #if os(iOS)
        // In picture in picture, AVPlayer is the one playing.
        if pipState == .on, let pipHandoff { position = pipHandoff.player.currentTime }
        #endif
        try? environment.watchProgress.save(LocalWatchProgress(
            itemId: item.id, seriesId: item.seriesId, position: position, duration: duration, updatedAt: Date()))
        report(event, position: position)
    }

    /// Jellyfin's index of the audio stream mpv is playing.
    private var audioStreamIndex: Int? {
        if transcodeBitrate != nil { return transcodeAudioIndex }
        guard let ffIndex = engine.tracks.first(where: { $0.type == "audio" && $0.isSelected })?.ffIndex else { return nil }
        return mediaStreams.first { $0.isAudio && $0.ffmpegIndex(in: mediaStreams) == ffIndex }?.index
    }

    // MARK: Audio session (iOS)

    #if os(iOS)
    /// Playing when a call (or another app's audio) took the sound: plays on after it, if the
    /// system says so.
    @ObservationIgnored private var resumesAfterInterruption = false

    /// From `AVAudioSession.interruptionNotification`.
    func audioInterrupted(_ notification: Notification) {
        let info = notification.userInfo
        guard let raw = info?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            // The app being suspended isn't someone else taking the sound.
            if let reason = (info?[AVAudioSessionInterruptionReasonKey] as? UInt).flatMap(AVAudioSession.InterruptionReason.init),
               reason == .appWasSuspended { return }
            audioInterruptionBegan()
        case .ended:
            let options = AVAudioSession.InterruptionOptions(rawValue: info?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            Task { await audioInterruptionEnded(shouldResume: options.contains(.shouldResume)) }
        @unknown default:
            break
        }
    }

    /// A call began: pause. (Picture in picture's AVPlayer pauses by itself.)
    func audioInterruptionBegan() {
        guard item != nil, !inPictureInPicture else { return }
        resumesAfterInterruption = !engine.isPaused
        if resumesAfterInterruption { engine.setPaused(true) }
    }

    /// The call ended: play on only if it was playing and the system says to.
    func audioInterruptionEnded(shouldResume: Bool) async {
        let resumes = resumesAfterInterruption
        resumesAfterInterruption = false
        guard resumes, shouldResume, item != nil, !isClosed, !inPictureInPicture else { return }
        // The session may have been let go of during the call.
        NowPlaying.prepareAudioSession()
        // Ended while away: the paused session had ended, and starts again.
        await remotePlay()
    }

    /// From `AVAudioSession.routeChangeNotification`.
    func audioRouteChanged(_ notification: Notification) {
        let info = notification.userInfo
        guard let raw = info?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        let previous = info?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
        audioRouteChanged(reason: reason, previousOutputs: previous?.outputs.map(\.portType) ?? [])
    }

    /// Headphones unplugged (or AirPods gone): pause, as other apps do, rather than carry on
    /// out loud. (Picture in picture's AVPlayer pauses by itself.)
    func audioRouteChanged(reason: AVAudioSession.RouteChangeReason, previousOutputs: [AVAudioSession.Port]) {
        guard Self.pausesForRouteChange(reason: reason, previousOutputs: previousOutputs) else { return }
        // Nor does a call ending start it again out loud.
        resumesAfterInterruption = false
        guard item != nil, !inPictureInPicture, !engine.isPaused else { return }
        engine.setPaused(true)
    }

    /// Whether a route change pauses: the headphones (wired or Bluetooth) it played on went away.
    nonisolated static func pausesForRouteChange(reason: AVAudioSession.RouteChangeReason, previousOutputs: [AVAudioSession.Port]) -> Bool {
        let headphones: Set<AVAudioSession.Port> = [.headphones, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP]
        return reason == .oldDeviceUnavailable && previousOutputs.contains(where: headphones.contains)
    }
    #endif

    // MARK: Background

    /// The app left the screen (playback stops; there's no background audio): end the
    /// session now rather than leave Jellyfin a silent one, and send nothing while asleep.
    /// The app left the screen. Playing: the audio goes on (video off), as does the Jellyfin
    /// session, controlled from AirPods and the Lock Screen. Paused: the session ends (iOS
    /// suspends a silent app, which would leave Jellyfin a silent session); the controls stay,
    /// and play from them starts a new one.
    func movedToBackground() {
        guard item != nil else { return }
        inBackground = true
        engine.setVideoEnabled(false)
        NowPlayingLog.write("background, \(engine.isPaused ? "paused" : "playing")\(NowPlaying.sessionNote)")
        // Picture in picture plays on (mpv waits, paused): the session goes on with it, or
        // Jellyfin would stop the stream it's playing.
        if engine.isPaused, !inPictureInPicture { endSessionInBackground() }
    }

    /// Quitting (Mac): end the session; the stop is queued if it can't be sent first.
    func willTerminate() {
        guard item != nil, sessionStarted else { return }
        nowPlaying.stop()
        heartbeat?.cancel()
        saveProgress(.stopped)
    }

    private func endSessionInBackground(at position: Double? = nil) {
        guard sessionStarted else { return }
        heartbeat?.cancel()
        saveProgress(.stopped, at: position)
        wasInBackground = true
    }

    /// Play from AirPods or the Lock Screen: after a pause in the background the session had
    /// ended, so it starts again (with the "watched further elsewhere" check).
    /// In picture in picture the presses go to its player: mpv waits, paused, and playing it
    /// too would play the sound twice. (While it starts, the hand-off decides.)
    func remotePlay() async {
        #if os(iOS)
        if pipState != .off {
            if pipState == .on, let pipHandoff {
                pipHandoff.player.play(rate: Float(engine.speed))
                updateNowPlaying()
            }
            return
        }
        #endif
        if wasInBackground { await returnedFromBackground(staysInBackground: true) }
        engine.setPaused(false)
    }

    /// Pause from AirPods or the Lock Screen.
    func remotePause() {
        #if os(iOS)
        if pipState != .off {
            pipHandoff?.player.pause()
            updateNowPlaying()
            return
        }
        #endif
        engine.setPaused(true)
    }

    /// Play/pause from AirPods or the Lock Screen.
    func remoteToggle() async {
        #if os(iOS)
        if pipState != .off {
            if pipHandoff?.player.isPlaying == true { remotePause() } else { await remotePlay() }
            return
        }
        #endif
        if engine.isPaused { await remotePlay() } else { remotePause() }
    }

    /// Next line (AirPods double press). Not in picture in picture: mpv isn't showing.
    func remoteNextLine() {
        guard !inPictureInPicture else { return }
        nextLine()
    }

    /// The line before, playing (AirPods triple press). Not in picture in picture, where it
    /// would play mpv alongside the small window.
    func remoteLineBefore() {
        guard !inPictureInPicture else { return }
        playLineBefore()
    }

    /// Back on screen: if this episode was watched further elsewhere meanwhile, move there
    /// (still paused) instead of reporting the old spot; then start a new session.
    func returnedFromBackground(staysInBackground: Bool = false) async {
        if !staysInBackground {
            inBackground = false
            #if os(iOS)
            // The TV keeps the picture; a TV picked while away gets it now.
            engine.setVideoEnabled(airPlayState != .on)
            airPlayRouteChanged()
            #else
            engine.setVideoEnabled(true)
            #endif
        }
        guard wasInBackground, let item else { return }
        wasInBackground = false
        if let client, let fresh = try? await client.item(id: item.id), let played = fresh.userData?.lastPlayedDate,
           played > lastReported, let position = fresh.resumePosition, abs(position - engine.timePosition) > 2 {
            engine.setPaused(true)
            engine.seek(to: position)
            lastTime = position
            showNote("Moved to \(Self.clock(position)), where you left off on another device", seconds: 5)
        }
        lastSaved = Date()
        report(.started, position: engine.timePosition)
        startHeartbeat()
        updateNowPlaying()
    }

    // MARK: Now Playing

    private func startNowPlaying() {
        nowPlaying.start(.init(
            play: { [weak self] in Task { await self?.remotePlay() } },
            pause: { [weak self] in self?.remotePause() },
            toggle: { [weak self] in Task { await self?.remoteToggle() } },
            nextLine: { [weak self] in self?.remoteNextLine() },
            lineBefore: { [weak self] in self?.remoteLineBefore() },
            seek: { [weak self] position in self?.engine.seek(to: position) }))
        updateNowPlaying()
    }

    private func updateNowPlaying() {
        guard item != nil else { return }
        let lines = titleLines
        var position = engine.timePosition
        #if os(iOS)
        // In picture in picture, AVPlayer is the one playing.
        if pipState == .on, let pipHandoff { position = pipHandoff.player.currentTime }
        #endif
        nowPlaying.update(title: lines.detail ?? lines.main, series: lines.detail == nil ? nil : lines.main,
                          duration: engine.duration > 0 ? engine.duration : item?.duration ?? 0,
                          position: position, isPaused: reportsPaused)
    }

    static func clock(_ seconds: Double) -> String {
        let total = Int(seconds.rounded(.down))
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }

    private var reportsPaused: Bool {
        #if os(iOS)
        if pipState == .on { return !(pipHandoff?.player.isPlaying ?? false) }
        #endif
        return engine.isPaused
    }

    private func report(_ event: JellyfinProgressPayload.Event, position: Double) {
        guard let item, let mediaSourceId, !session.isExtra else { return }
        // The session was stopped (a quality change, or the app went away paused) and no new one
        // has started: progress would open the ended one again on Jellyfin, at the old stream's time.
        if event == .progress, !sessionStarted { return }
        let now = Date()
        let report = JellyfinProgressPayload(
            itemId: item.id, mediaSourceId: mediaSourceId, playSessionId: playSessionId,
            positionTicks: JellyfinTicks.ticks(position), isPaused: reportsPaused, event: event,
            audioStreamIndex: audioStreamIndex, subtitleStreamIndex: subtitleStreamIndex, reportedAt: now,
            isTranscoding: transcodeBitrate != nil ? true : nil)
        sessionStarted = event != .stopped
        lastReported = now
        do {
            try environment.common.outbox.enqueue(report, kind: .jellyfinProgress, coalesceKey: report.coalesceKey)
            environment.common.syncNow()
        } catch {
            self.error = "Couldn't save progress: \(error.localizedDescription)"
        }
    }
}

extension PlaybackSession {
    /// A series' (or movie's) opening or ending, as an extra.
    init(extra: JellyfinItem, of owner: JellyfinItem) {
        itemId = extra.id
        title = "\(owner.name) · \(extra.name)"
        isExtra = true
    }

    init(itemId: String, title: String, following: [String] = [], startAt: Double? = nil) {
        self.itemId = itemId
        self.title = title
        self.following = following
        self.startAt = startAt
    }
}

extension PlaybackModel.UpNext {
    init(_ item: JellyfinItem) {
        let number = [item.parentIndexNumber.map { "S\($0)" }, item.indexNumber.map { "E\($0)" }].compactMap(\.self)
            .joined(separator: " · ")
        self.init(itemId: item.id, title: number.isEmpty ? item.name : "\(number) – \(item.name)",
                  series: item.seriesName, imageTag: item.imageTags?["Primary"])
    }
}
