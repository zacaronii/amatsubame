import Core
import CoreTestSupport
import Foundation
import JellyfinKit
import Synchronization
import Testing

@Suite struct JellyfinBrowsingTests {
    let base = URL(string: "https://jellyfin.example.ts.net")!
    let identity = JellyfinClientIdentity(device: "iPhone", deviceId: "device-1", version: "0.1.0")
    let userId = "00000000000000000000000000000001"

    func fixture(_ name: String) throws -> Data { try Fixture.data(name, in: .module) }

    func client(_ transport: StubTransport, userId: String? = "00000000000000000000000000000001") -> JellyfinClient {
        JellyfinClient(baseURL: base, identity: identity, accessToken: "tok", userId: userId, http: HTTPClient(transport: transport))
    }

    func query(_ request: URLRequest) -> [String: String] {
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    @Test func viewsAreLibraries() async throws {
        let transport = StubTransport(routes: ["/UserViews": (200, try fixture("views.json"))])
        let views = try await client(transport).views()
        #expect(views.map(\.name) == ["Anime", "Movies", "Shows"])
        #expect(views.map(\.collectionType) == ["tvshows", "movies", "tvshows"])
        #expect(query(transport.requests[0])["userId"] == userId)
        #expect(transport.requests[0].value(forHTTPHeaderField: "Authorization")?.hasSuffix(#"Token="tok""#) == true)
    }

    @Test func resumeDecodesPositionAndDates() async throws {
        let transport = StubTransport(routes: ["/UserItems/Resume": (200, try fixture("resume.json"))])
        let item = try #require(try await client(transport).resume().first)
        #expect(item.isEpisode)
        #expect(item.episodeLabel == "S2E5")
        #expect(item.resumePosition == 869.921341)
        #expect(item.userData?.lastPlayedDate == Date(timeIntervalSince1970: 1_896_462_798.455))
        #expect(query(transport.requests[0])["fields"]?.contains("MediaStreams") == true)
    }

    @Test func nextUpBadgesEpisodesWithoutJapanese() async throws {
        let transport = StubTransport(routes: ["/Shows/NextUp": (200, try fixture("next-up.json"))])
        let items = try await client(transport).nextUp()
        // English, Arabic and German only: no badge-worthy Japanese track.
        #expect(items[0].japaneseSubtitle == nil)
        #expect(items[1].japaneseSubtitle?.index == 1)
        // PGS Japanese is skipped in favour of the external SRT.
        #expect(items[2].japaneseSubtitle?.index == 1)
    }

    @Test func seriesSeasonsEpisodesAndItem() async throws {
        let transport = StubTransport(routes: [
            "/Items": (200, try fixture("series.json")),
            "/Shows/S/Seasons": (200, try fixture("seasons.json")),
            "/Shows/S/Episodes": (200, try fixture("episodes.json")),
            "/Items/E": (200, try fixture("item.json")),
        ])
        let jellyfin = client(transport)
        let series = try await jellyfin.libraryItems(libraryId: "L")
        #expect(series.count == 3 && series.allSatisfy { $0.type == "Series" })
        #expect(series[0].userData?.unplayedItemCount == 29)
        #expect(series[0].dateCreated != nil && series[1].dateCreated == nil)
        #expect(query(transport.requests[0])["fields"]?.contains("DateCreated") == true)
        #expect(query(transport.requests[0])["parentId"] == "L")

        let seasons = try await jellyfin.seasons(seriesId: "S")
        #expect(seasons.first?.indexNumber == 1)

        let episodes = try await jellyfin.episodes(seriesId: "S", seasonId: "X")
        #expect(episodes.map(\.indexNumber) == [1, 2, 3])
        #expect(query(transport.requests[2])["seasonId"] == "X")
        #expect(episodes[0].hasJapaneseAudio)
        #expect(!series[0].hasJapaneseAudio)
        #expect(query(transport.requests[0])["fields"]?.contains("MediaStreams") == false)

        let first = try await jellyfin.firstEpisode(seriesId: "S")
        #expect(first?.hasJapaneseAudio == true)
        #expect(query(transport.requests[3])["limit"] == "1" && query(transport.requests[3])["fields"] == "MediaStreams")
        _ = try await jellyfin.libraryItems(libraryId: "L", withStreams: true)
        #expect(query(transport.requests[4])["fields"]?.hasSuffix(",MediaStreams") == true)

        let item = try await jellyfin.item(id: "E")
        let source = try #require(item.mediaSources?.first)
        #expect(source.id == "fa4e000000000000000000000000001b")
        #expect(item.japaneseSubtitle?.index == 1)
        #expect(JellyfinSubtitlePicker.english(in: source.mediaStreams ?? [])?.index == 0)
        #expect(item.duration == 1421.045)
    }

    @Test func homeShelvesSearchAndNextUpForASeries() async throws {
        let transport = StubTransport(routes: [
            "/Items": (200, try fixture("series.json")),
            "/Shows/NextUp": (200, try fixture("next-up.json")),
        ])
        let jellyfin = client(transport)
        let latest = try await jellyfin.recentlyAdded(libraryId: "L", limit: 12)
        #expect(latest.count == 3)
        let shelf = query(transport.requests[0])
        #expect(shelf["parentId"] == "L" && shelf["limit"] == "12" && shelf["sortOrder"] == "Descending")
        #expect(shelf["sortBy"]?.hasPrefix("DateLastContentAdded") == true && shelf["includeItemTypes"] == "Series,Movie")
        _ = try await jellyfin.search("example")
        #expect(query(transport.requests[1])["searchTerm"] == "example" && query(transport.requests[1])["parentId"] == nil)
        _ = try await jellyfin.nextUp(seriesId: "S", limit: 1)
        #expect(query(transport.requests[2])["seriesId"] == "S" && query(transport.requests[2])["limit"] == "1")
        // One library's search (#356).
        _ = try await jellyfin.search("example", libraryId: "L")
        #expect(query(transport.requests[3])["searchTerm"] == "example" && query(transport.requests[3])["parentId"] == "L")
    }

    @Test func asksForATranscodeAndBuildsItsAddress() async throws {
        let transport = StubTransport(routes: ["/Items/E/PlaybackInfo": (200, try fixture("playback-info-transcoding.json"))])
        let jellyfin = client(transport)
        let info = try await jellyfin.transcodingInfo(itemId: "E", mediaSourceId: "M", maxBitrate: 2_000_000, audioStreamIndex: 2)
        let body = try transport.requests[0].jsonBody()
        #expect(body["MaxStreamingBitrate"] as? Int == 2_000_000)
        #expect(body["EnableDirectPlay"] as? Bool == false && body["EnableTranscoding"] as? Bool == true)
        #expect(body["AudioStreamIndex"] as? Int == 2 && body["MediaSourceId"] as? String == "M")
        #expect(body["SubtitleStreamIndex"] as? Int == -1, "nothing burnt into the picture")
        #expect(body["AllowVideoStreamCopy"] as? Bool == false)
        let profile = try #require(body["DeviceProfile"] as? [String: Any])
        #expect((profile["DirectPlayProfiles"] as? [Any])?.isEmpty == true)
        #expect(((profile["TranscodingProfiles"] as? [[String: Any]])?.first?["Protocol"] as? String) == "hls")

        let path = try #require(info.mediaSources.first?.transcodingUrl)
        let url = try #require(jellyfin.transcodeURL(path, maxBitrate: 2_000_000))
        #expect(url.path().hasSuffix("/master.m3u8"))
        let items = query(URLRequest(url: url))
        // The audio is held down and the picture gets the rest.
        #expect(items["AudioBitrate"] == "128000" && items["VideoBitrate"] == "1872000")
        #expect(items["PlaySessionId"] == info.playSessionId)
        #expect(JellyfinClient.audioBitrate(for: 500_000) == 96_000 && JellyfinClient.audioBitrate(for: 8_000_000) == 192_000)
    }

    /// Picture in picture: the Japanese track in the HLS playlist (WebVTT), the audio pinned,
    /// and the transcode stopped afterwards.
    @Test func picturesInPictureTranscodeCarriesTheSubtitleAndStops() async throws {
        let transport = StubTransport(routes: ["/Items/E/PlaybackInfo": (200, try fixture("playback-info-transcoding.json")),
                                               "/Videos/ActiveEncodings": (204, Data())])
        let jellyfin = client(transport)
        _ = try await jellyfin.transcodingInfo(itemId: "E", mediaSourceId: "M", maxBitrate: 8_000_000, audioStreamIndex: 1, subtitleStreamIndex: 3)
        let body = try transport.requests[0].jsonBody()
        #expect(body["AudioStreamIndex"] as? Int == 1 && body["SubtitleStreamIndex"] as? Int == 3)
        let profile = try #require(body["DeviceProfile"] as? [String: Any])
        let subtitles = try #require(profile["SubtitleProfiles"] as? [[String: Any]])
        #expect(subtitles.first?["Format"] as? String == "vtt" && subtitles.first?["Method"] as? String == "Hls")
        try await jellyfin.stopTranscoding(playSessionId: "PS")
        let stop = transport.requests[1]
        #expect(stop.httpMethod == "DELETE" && stop.url?.path().hasSuffix("/Videos/ActiveEncodings") == true)
        #expect(query(stop)["playSessionId"] == "PS" && query(stop)["deviceId"]?.isEmpty == false)
    }

    /// AirPlay to a TV: the video copied when it fits, the Japanese track in the playlist.
    @Test func aTVTranscodeCopiesTheVideo() async throws {
        let transport = StubTransport(routes: ["/Items/E/PlaybackInfo": (200, try fixture("playback-info-transcoding.json"))])
        let jellyfin = client(transport)
        _ = try await jellyfin.transcodingInfo(itemId: "E", mediaSourceId: "M", maxBitrate: 20_000_000, audioStreamIndex: 1,
                                               subtitleStreamIndex: 3, copiesVideo: true)
        let body = try transport.requests[0].jsonBody()
        #expect(body["AllowVideoStreamCopy"] as? Bool == true && body["MaxStreamingBitrate"] as? Int == 20_000_000)
        #expect(body["SubtitleStreamIndex"] as? Int == 3)
    }

    @Test func playbackInfoStreamAndSubtitles() async throws {
        let transport = StubTransport(routes: [
            "/Items/E/PlaybackInfo": (200, try fixture("playback-info.json")),
            "/Videos/E/M/Subtitles/1/0/Stream.srt": (200, try fixture("subtitle.srt")),
        ])
        let jellyfin = client(transport)
        let info = try await jellyfin.playbackInfo(itemId: "E")
        #expect(info.playSessionId == "fa4e0000000000000000000000000040")
        #expect(transport.requests[0].httpMethod == "POST")
        #expect(try transport.requests[0].jsonBody()["UserId"] as? String == userId)

        let stream = jellyfin.streamURL(itemId: "E", mediaSourceId: "M", playSessionId: "P")
        #expect(stream.path() == "/Videos/E/stream")
        #expect(query(URLRequest(url: stream)) == ["static": "true", "mediaSourceId": "M", "playSessionId": "P"])
        #expect(!stream.absoluteString.contains("tok"))
        let audio = jellyfin.audioOnlyStreamURL(itemId: "E", mediaSourceId: "M", audioIndex: 2)
        #expect(audio.path() == "/Audio/E/stream")
        #expect(query(URLRequest(url: audio)) == ["container": "ogg", "audioCodec": "opus", "audioChannels": "1",
                                                  "audioSampleRate": "16000", "audioBitRate": "24000", "mediaSourceId": "M",
                                                  "audioStreamIndex": "2"])
        #expect(jellyfin.playbackHeaders["Authorization"]?.hasSuffix(#"Token="tok""#) == true)

        let srt = try await jellyfin.subtitleText(itemId: "E", mediaSourceId: "M", index: 1)
        #expect(srt.contains("-->"))
    }

    @Test func reportsGoToTheRightEndpoint() async throws {
        let transport = StubTransport { _ in (204, Data()) }
        let jellyfin = client(transport)
        for event in [JellyfinProgressPayload.Event.started, .progress, .paused, .unpaused, .stopped] {
            try await jellyfin.report(JellyfinProgressPayload(itemId: "E", mediaSourceId: "M", playSessionId: "P",
                                                              positionTicks: 1_250_000_000, isPaused: event == .paused, event: event))
        }
        #expect(transport.requests.map { $0.url!.path() } == ["/Sessions/Playing", "/Sessions/Playing/Progress", "/Sessions/Playing/Progress",
                                                               "/Sessions/Playing/Progress", "/Sessions/Playing/Stopped"])
        // Pause and resume say so (Playback Reporting and Jellyfin's session state follow them).
        let names = try transport.requests.map { try $0.jsonBody()["EventName"] as? String }
        #expect(names == [nil, "TimeUpdate", "Pause", "Unpause", nil])
        #expect(try transport.requests[2].jsonBody()["IsPaused"] as? Bool == true)
        let body = try transport.requests[4].jsonBody()
        #expect(body["PositionTicks"] as? Int == 1_250_000_000)
        #expect(body["ItemId"] as? String == "E")
        #expect(body["PlaySessionId"] as? String == "P")
    }

    @Test func similarItems() async throws {
        // Shape as Jellyfin 12.3 answers (names and ids replaced).
        let json = #"{"Items":[{"Id":"s1","Name":"Show One","Type":"Series","ImageTags":{"Primary":"t1"}},{"Id":"s2","Name":"Show Two","Type":"Series"}],"TotalRecordCount":2,"StartIndex":0}"#
        let transport = StubTransport(routes: ["/Items/S/Similar": (200, Data(json.utf8))])
        let items = try await client(transport).similar(itemId: "S", limit: 3)
        #expect(items.map(\.name) == ["Show One", "Show Two"])
        #expect(items.first?.imageTags?["Primary"] == "t1")
        let query = URLComponents(url: try #require(transport.requests.first?.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(query.contains(URLQueryItem(name: "limit", value: "3")))
    }

    @Test func onlyTimeUpdatesCoalesce() {
        func payload(_ event: JellyfinProgressPayload.Event) -> JellyfinProgressPayload {
            JellyfinProgressPayload(itemId: "E", mediaSourceId: "M", playSessionId: "P", positionTicks: 0, event: event)
        }
        #expect(payload(.progress).coalesceKey == "jellyfin.item.E.progress")
        #expect([.started, .paused, .unpaused, .stopped].allSatisfy { payload($0).coalesceKey == nil })
    }

    @Test func browsingNeedsSignIn() async {
        let transport = StubTransport { _ in (200, Data()) }
        await #expect(throws: ConnectionError.self) { try await client(transport, userId: nil).views() }
        #expect(transport.requests.isEmpty)
    }

    @Test func subtitlePickerPrefersFullExternalSRT() {
        let streams = [
            JellyfinMediaStream(index: 3, type: "Subtitle", language: "jpn", codec: "PGSSUB", isTextSubtitleStream: false),
            JellyfinMediaStream(index: 4, type: "Subtitle", language: "jpn", codec: "ass", isTextSubtitleStream: true),
            JellyfinMediaStream(index: 5, type: "Subtitle", language: "jpn", codec: "subrip", title: "Signs", isExternal: true, isTextSubtitleStream: true),
            JellyfinMediaStream(index: 6, type: "Subtitle", language: "jpn", codec: "subrip", isTextSubtitleStream: true),
            JellyfinMediaStream(index: 7, type: "Subtitle", language: "jpn", codec: "subrip", isExternal: true, isTextSubtitleStream: true),
        ]
        #expect(JellyfinSubtitlePicker.japanese(in: streams)?.index == 7)
        #expect(JellyfinSubtitlePicker.japanese(in: Array(streams.prefix(4)))?.index == 6)
        #expect(JellyfinSubtitlePicker.japanese(in: Array(streams.prefix(3)))?.index == 4)
        #expect(JellyfinSubtitlePicker.japanese(in: Array(streams.prefix(1))) == nil)
        // The J key's list: every Japanese text track, best first; image tracks left out.
        #expect(JellyfinSubtitlePicker.japaneseTracks(in: streams).map(\.index) == [7, 6, 4, 5])
    }

    @Test func syncReferencesPreferEmbeddedFullTracks() {
        // A typical episode: an external English file, embedded signs, full English, others.
        let streams = [
            JellyfinMediaStream(index: 0, type: "Subtitle", language: "eng", codec: "subrip", isExternal: true, isTextSubtitleStream: true),
            JellyfinMediaStream(index: 2, type: "Audio", language: "jpn", codec: "aac"),
            JellyfinMediaStream(index: 4, type: "Subtitle", language: "eng", codec: "ass", title: "Forced", isTextSubtitleStream: true, isForced: true),
            JellyfinMediaStream(index: 5, type: "Subtitle", language: "deu", codec: "ass", isTextSubtitleStream: true),
            JellyfinMediaStream(index: 6, type: "Subtitle", language: "eng", codec: "ass", isTextSubtitleStream: true),
            JellyfinMediaStream(index: 7, type: "Subtitle", language: "eng", codec: "PGSSUB", isTextSubtitleStream: false),
        ]
        #expect(JellyfinSubtitlePicker.syncReferences(in: streams).map(\.index) == [6, 5, 0])
    }
}

@Suite struct JellyfinProgressHandlerTests {
    let base = URL(string: "https://jellyfin.example.ts.net")!
    let queuedAt = Date(timeIntervalSince1970: 1_793_400_000)
    let payload = JellyfinProgressPayload(itemId: "E", mediaSourceId: "M", playSessionId: "P", positionTicks: 600_000_000, event: .progress)

    func job(_ payload: Data? = nil) throws -> OutboxJob {
        OutboxJob(id: 1, kind: .jellyfinProgress, coalesceKey: self.payload.coalesceKey,
                  payload: try payload ?? JSONEncoder().encode(self.payload), state: .inFlight, attempts: 0, lastError: nil,
                  nextAttemptAt: queuedAt, createdAt: queuedAt, updatedAt: queuedAt)
    }

    func handler(_ transport: StubTransport, now: Date) -> JellyfinProgressHandler {
        let client = JellyfinClient(baseURL: base, identity: JellyfinClientIdentity(device: "d", deviceId: "i", version: "1"),
                                    accessToken: "tok", userId: "U", http: HTTPClient(transport: transport))
        return JellyfinProgressHandler(makeClient: { client }, now: { now })
    }

    func itemJSON(lastPlayed: String?) -> Data {
        let date = lastPlayed.map { #""\#($0)""# } ?? "null"
        return Data(#"{"Id":"E","Name":"Ep","Type":"Episode","UserData":{"PlaybackPositionTicks":0,"LastPlayedDate":\#(date)}}"#.utf8)
    }

    @Test func freshReportIsSentAsIs() async throws {
        let transport = StubTransport { _ in (204, Data()) }
        try await handler(transport, now: queuedAt.addingTimeInterval(5)).send(try job(), media: [])
        #expect(transport.requests.map { $0.url!.path() } == ["/Sessions/Playing/Progress"])
    }

    func payload(_ event: JellyfinProgressPayload.Event, reportedAt: Date? = nil) -> Data {
        try! JSONEncoder().encode(JellyfinProgressPayload(itemId: "E", mediaSourceId: "M", playSessionId: "P",
                                                          positionTicks: 600_000_000, event: event, reportedAt: reportedAt))
    }

    @Test func staleStopIsSentWhenTheServerHasNothingNewer() async throws {
        let transport = StubTransport(routes: [
            "/Items/E": (200, itemJSON(lastPlayed: "2026-10-29T10:00:00.1234567Z")),
            "/Sessions/Playing/Stopped": (204, Data()),
        ])
        try await handler(transport, now: queuedAt.addingTimeInterval(3600)).send(try job(payload(.stopped)), media: [])
        // Checked first; afterwards the time it left is remembered (an own later report isn't "elsewhere").
        #expect(transport.requests.map { $0.url!.path() } == ["/Items/E", "/Sessions/Playing/Stopped", "/Items/E"])
        #expect(try transport.requests[1].jsonBody()["PositionTicks"] as? Int == 600_000_000)
    }

    @Test func staleStopIsDroppedWhenWatchedElsewhereSince() async throws {
        // The iPad, asleep with an old position, mustn't roll back what the iPhone saved since.
        let transport = StubTransport(routes: ["/Items/E": (200, itemJSON(lastPlayed: "2026-11-30T10:00:00Z"))])
        try await handler(transport, now: queuedAt.addingTimeInterval(3600)).send(try job(payload(.stopped)), media: [])
        #expect(transport.requests.map { $0.url!.path() } == ["/Items/E"])
    }

    @Test func staleStartsAndPausesAreDropped() async throws {
        // Sent late, they'd revive a session Jellyfin has closed.
        let transport = StubTransport { _ in (204, Data()) }
        for event in [JellyfinProgressPayload.Event.started, .paused, .unpaused] {
            try await handler(transport, now: queuedAt.addingTimeInterval(3600)).send(try job(payload(event)), media: [])
        }
        #expect(transport.requests.isEmpty)
    }

    /// A Jellyfin that sets an item's last-played time when a stop or a mark reaches it, as the
    /// real one does (at its own clock: after every report made offline).
    final class Server: Sendable {
        let lastPlayed = Mutex<String?>("2026-10-29T10:00:00Z")
        let serverTimes = Mutex((0..<9).map { "2026-12-01T10:00:0\($0).\($0)110000Z" })

        func transport(_ itemJSON: @escaping @Sendable (String?) -> Data) -> StubTransport {
            StubTransport { [self] request in
                let path = request.url?.path() ?? ""
                if path.hasSuffix("/Items/E") { return (200, itemJSON(lastPlayed.withLock { $0 })) }
                if path.hasSuffix("/Sessions/Playing/Stopped") || path.contains("/PlayedItems/") {
                    let time = serverTimes.withLock { $0.removeFirst() }
                    lastPlayed.withLock { $0 = time }
                }
                return (204, Data())
            }
        }

        /// Another device watches the item now.
        func watchedElsewhere() { lastPlayed.withLock { $0 = "2026-12-01T10:00:07Z" } }
    }

    func stop(at seconds: TimeInterval, ticks: Int64 = 600_000_000, _ event: JellyfinProgressPayload.Event = .stopped) throws -> OutboxJob {
        try job(try JSONEncoder().encode(JellyfinProgressPayload(itemId: "E", mediaSourceId: "M", playSessionId: "P", positionTicks: ticks,
                                                                 event: event, reportedAt: queuedAt.addingTimeInterval(seconds))))
    }

    func stoppedTicks(_ transport: StubTransport) throws -> [Int?] {
        try transport.requests.filter { $0.url!.path().hasSuffix("/Stopped") }.map { try $0.jsonBody()["PositionTicks"] as? Int }
    }

    /// Two sessions watched offline: the first one's stop, sent late, leaves Jellyfin's
    /// last-played time after the second one was made, but the second still counts.
    @Test func twoOfflineSessionsBothReachJellyfin() async throws {
        let server = Server(), transport = server.transport { self.itemJSON(lastPlayed: $0) }
        let handler = JellyfinProgressHandler(makeClient: { self.client(transport) }, now: { self.queuedAt.addingTimeInterval(7200) },
                                              own: JellyfinOwnReports())
        try await handler.send(try stop(at: 0, ticks: 600_000_000), media: [])
        try await handler.send(try stop(at: 1800, ticks: 900_000_000), media: [])
        #expect(try stoppedTicks(transport) == [600_000_000, 900_000_000])
    }

    /// Watched on another device between the two: the second late stop doesn't roll that back.
    @Test func anotherDeviceBetweenTwoOfflineSessionsWins() async throws {
        let server = Server(), transport = server.transport { self.itemJSON(lastPlayed: $0) }
        let handler = JellyfinProgressHandler(makeClient: { self.client(transport) }, now: { self.queuedAt.addingTimeInterval(7200) },
                                              own: JellyfinOwnReports())
        try await handler.send(try stop(at: 0), media: [])
        server.watchedElsewhere()
        try await handler.send(try stop(at: 1800, ticks: 900_000_000), media: [])
        #expect(try stoppedTicks(transport) == [600_000_000])
    }

    /// The app was stopped before its stop report: the last time update, sent late, goes as a
    /// stop (with the same check); one at the start doesn't (it would clear the resume point).
    @Test func aStaleTimeUpdateGoesAsAStop() async throws {
        let server = Server(), transport = server.transport { self.itemJSON(lastPlayed: $0) }
        let handler = JellyfinProgressHandler(makeClient: { self.client(transport) }, now: { self.queuedAt.addingTimeInterval(7200) },
                                              own: JellyfinOwnReports())
        try await handler.send(try stop(at: 0, ticks: 0, .progress), media: [])
        try await handler.send(try stop(at: 60, ticks: 700_000_000, .progress), media: [])
        #expect(try stoppedTicks(transport) == [700_000_000])
        server.watchedElsewhere()
        try await handler.send(try stop(at: 120, ticks: 800_000_000, .progress), media: [])
        #expect(try stoppedTicks(transport) == [700_000_000], "watched elsewhere since: dropped")
    }

    func client(_ transport: StubTransport) -> JellyfinClient {
        JellyfinClient(baseURL: base, identity: JellyfinClientIdentity(device: "d", deviceId: "i", version: "1"),
                       accessToken: "tok", userId: "U", http: HTTPClient(transport: transport))
    }

    func mark(_ played: Bool, at seconds: TimeInterval?) throws -> OutboxJob {
        let payload = JellyfinPlayedPayload(itemId: "E", played: played, markedAt: seconds.map { queuedAt.addingTimeInterval($0) })
        return OutboxJob(id: 2, kind: .jellyfinPlayed, coalesceKey: payload.coalesceKey, payload: try JSONEncoder().encode(payload),
                         state: .inFlight, attempts: 0, lastError: nil, nextAttemptAt: queuedAt, createdAt: queuedAt, updatedAt: queuedAt)
    }

    /// A watched mark made offline doesn't undo what another device did since; after this
    /// device's own late stop of the same item, it still goes.
    @Test func lateWatchedMarksYieldToAnotherDevice() async throws {
        let server = Server(), transport = server.transport { self.itemJSON(lastPlayed: $0) }
        let own = JellyfinOwnReports(), now = queuedAt.addingTimeInterval(7200)
        let progress = JellyfinProgressHandler(makeClient: { self.client(transport) }, now: { now }, own: own)
        let marks = JellyfinPlayedHandler(makeClient: { self.client(transport) }, now: { now }, own: own)
        try await progress.send(try stop(at: 0), media: [])
        try await marks.send(try mark(true, at: 60), media: [])
        #expect(transport.requests.filter { $0.url!.path().contains("/PlayedItems/") }.count == 1, "after its own stop: sent")
        server.watchedElsewhere()
        try await marks.send(try mark(false, at: 120), media: [])
        #expect(transport.requests.filter { $0.url!.path().contains("/PlayedItems/") }.count == 1, "watched elsewhere since: dropped")
        // A mark from an older version (no time) and a fresh one are sent as they are.
        try await marks.send(try mark(false, at: nil), media: [])
        try await JellyfinPlayedHandler(makeClient: { self.client(transport) }, now: { self.queuedAt.addingTimeInterval(130) }, own: own)
            .send(try mark(true, at: 120), media: [])
        #expect(transport.requests.filter { $0.url!.path().contains("/PlayedItems/") }.count == 3)
    }

    @Test func ageComesFromWhenThePositionWasTaken() async throws {
        // A retried job looks recently updated; the report's own time says it's old.
        let transport = StubTransport { _ in (204, Data()) }
        let late = queuedAt.addingTimeInterval(3600)
        let job = OutboxJob(id: 1, kind: .jellyfinProgress, coalesceKey: nil, payload: payload(.paused, reportedAt: queuedAt),
                            state: .inFlight, attempts: 3, lastError: nil, nextAttemptAt: late, createdAt: queuedAt, updatedAt: late)
        try await handler(transport, now: late.addingTimeInterval(1)).send(job, media: [])
        #expect(transport.requests.isEmpty)
    }

    @Test func tracksAreReported() async throws {
        let transport = StubTransport { _ in (204, Data()) }
        let report = JellyfinProgressPayload(itemId: "E", mediaSourceId: "M", playSessionId: "P", positionTicks: 0,
                                             event: .progress, audioStreamIndex: 2, subtitleStreamIndex: 4)
        try await handler(transport, now: queuedAt).send(try job(try JSONEncoder().encode(report)), media: [])
        let body = try transport.requests[0].jsonBody()
        #expect(body["AudioStreamIndex"] as? Int == 2 && body["SubtitleStreamIndex"] as? Int == 4)
    }

    @Test func failuresClassify() async throws {
        let now = queuedAt.addingTimeInterval(5)
        await #expect(throws: OutboxPermanentFailure.self) {
            try await handler(StubTransport { _ in (400, Data()) }, now: now).send(try job(), media: [])
        }
        await #expect(throws: ConnectionError.unauthorized) {
            try await handler(StubTransport { _ in (401, Data()) }, now: now).send(try job(), media: [])
        }
        await #expect(throws: ConnectionError.server(status: 503)) {
            try await handler(StubTransport { _ in (503, Data()) }, now: now).send(try job(), media: [])
        }
        await #expect(throws: OutboxPermanentFailure.self) {
            try await handler(StubTransport { _ in (204, Data()) }, now: now).send(try job(Data("{}".utf8)), media: [])
        }
        await #expect(throws: ConnectionError.self) {
            try await JellyfinProgressHandler(makeClient: { nil }).send(try job(), media: [])
        }
    }
}

@Suite struct JellyfinUpNextTests {
    func episode(_ id: String, _ season: Int, _ number: Int) -> JellyfinItem {
        var item = JellyfinItem(id: id, name: "Ep \(id)", type: "Episode")
        item.parentIndexNumber = season
        item.indexNumber = number
        return item
    }

    @Test func nextEpisodesCrossSeasonsAndEndAtTheLast() {
        let list = [episode("a", 1, 1), episode("b", 1, 2), episode("c", 2, 1)]
        #expect(JellyfinUpNext.episodes(after: "b", in: list).map(\.id) == ["c"])
        #expect(JellyfinUpNext.episodes(after: "a", in: list).map(\.id) == ["b", "c"])
        #expect(JellyfinUpNext.episodes(after: "c", in: list).isEmpty)
        #expect(JellyfinUpNext.episodes(after: "zz", in: list).isEmpty)
        #expect(JellyfinUpNext.episode(before: "c", in: list)?.id == "b")
        #expect(JellyfinUpNext.episode(before: "a", in: list) == nil)
        #expect(JellyfinUpNext.episode(before: "zz", in: list) == nil)
    }

    @Test func offeredAtTheCreditsElseNearTheEnd() {
        #expect(JellyfinUpNext.offerTime(duration: 1420, creditsStart: 1330) == 1330)
        #expect(JellyfinUpNext.offerTime(duration: 1420, creditsStart: nil) == 1400)
        #expect(JellyfinUpNext.offerTime(duration: 0, creditsStart: nil) == nil)
        #expect(JellyfinUpNext.offerTime(duration: 40, creditsStart: nil) == nil)
    }

    @Test func suggestionsPreferTheSameLibraryAndSkipHiddenOnes() {
        let similar = ["dub", "anime1", "hidden", "anime2", "anime3"].map { JellyfinItem(id: $0, name: $0, type: "Series") }
        let libraries = ["dub": "shows", "anime1": "anime", "hidden": "secret", "anime2": "anime", "anime3": "anime"]
        let picked = JellyfinUpNext.suggestions(similar, libraries: libraries, currentLibrary: "anime", hidden: ["secret"])
        #expect(picked.map(\.id) == ["anime1", "anime2", "anime3"])
        let fewer = JellyfinUpNext.suggestions(Array(similar.prefix(3)), libraries: libraries, currentLibrary: "anime", hidden: ["secret"])
        #expect(fewer.map(\.id) == ["anime1", "dub"])
    }

}
