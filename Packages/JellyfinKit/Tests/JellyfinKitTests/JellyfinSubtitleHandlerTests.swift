import Core
import CoreTestSupport
import Foundation
import JellyfinKit
import Synchronization
import Testing

final class Uploads: Sendable {
    let all = Mutex<[JellyfinSubtitleUpload]>([])
    var ids: [String] { all.withLock { $0.map(\.itemId) } }
    var last: JellyfinSubtitleUpload? { all.withLock { $0.last } }
}

/// One Jellyfin item's separate subtitle files, as Jellyfin 12.4 handles them: an upload is
/// named `<video>.<language>[.<n>].<format>` (never overwriting), and the item lists it only
/// once the library refresh it starts lands, which renumbers the streams (external files come
/// first). A delete goes by number, in the list as it is then.
final class FakeJellyfin: @unchecked Sendable {
    private let lock = NSLock()
    /// The files next to the video.
    private(set) var disk: [String]
    /// What the item lists: the files as of the last refresh.
    private var listed: [String]
    /// Requests until the refresh queued by an upload lands (nil: none queued).
    private var refreshIn: Int?
    /// How many requests a refresh takes to land after an upload.
    var refreshDelay = 0
    var refusesUpload = false
    /// The next upload fails on the way (503), storing nothing.
    var refusesUploadOnce = false
    /// The next upload is stored, but its answer is lost on the way back.
    var losesUploadAnswer = false
    private(set) var uploads = 0

    init(_ files: [String]) {
        disk = files.sorted()
        listed = disk
    }

    var files: [String] { lock.withLock { disk.sorted() } }

    func handle(_ request: URLRequest) -> (Int, Data) {
        lock.withLock {
            if let left = refreshIn {
                if left == 0 { listed = disk.sorted(); refreshIn = nil } else { refreshIn = left - 1 }
            }
            let path = request.url!.path()
            switch request.httpMethod {
            case "GET":
                let streams = listed.enumerated().map { index, file in
                    #"{"Index":\#(index),"Type":"Subtitle","Language":"jpn","Codec":"subrip","IsExternal":true,"Path":"\#(file)"}"#
                } + [#"{"Index":\#(listed.count),"Type":"Subtitle","Language":"jpn","Codec":"ass","IsExternal":false}"#]
                return (200, Data(#"{"Id":"E","Name":"Ep","Type":"Episode","MediaSources":[{"Id":"M","MediaStreams":[\#(streams.joined(separator: ","))]}]}"#.utf8))
            case "POST":
                if refusesUpload { return (400, Data()) }
                if refusesUploadOnce { refusesUploadOnce = false; return (503, Data()) }
                uploads += 1
                let name = (["/m/ep.ja.srt"] + (0..<20).map { "/m/ep.ja.\($0).srt" }).first { !disk.contains($0) }!
                disk.append(name)
                refreshIn = refreshDelay
                if losesUploadAnswer { losesUploadAnswer = false; return (504, Data()) }
                return (204, Data())
            case "DELETE":
                guard let index = Int(path.split(separator: "/").last ?? ""), listed.indices.contains(index) else { return (404, Data()) }
                disk.removeAll { $0 == listed[index] }
                listed.remove(at: index)
                return (204, Data())
            default:
                return (405, Data())
            }
        }
    }
}

@Suite struct JellyfinSubtitleHandlerTests {
    let base = URL(string: "https://jellyfin.example.ts.net")!
    let date = Date(timeIntervalSince1970: 1_793_400_000)
    let srt = Data("1\n00:00:01,000 --> 00:00:02,000\n日本語\n".utf8)

    func job(_ payload: Data? = nil, attempts: Int = 0) throws -> OutboxJob {
        OutboxJob(id: 1, kind: .jellyfinSubtitle, coalesceKey: nil,
                  payload: try payload ?? JSONEncoder().encode(JellyfinSubtitlePayload(itemId: "E", format: "srt")),
                  state: .inFlight, attempts: attempts, lastError: nil, nextAttemptAt: date, createdAt: date, updatedAt: date)
    }

    func media() throws -> [(field: String, url: URL)] { [(JellyfinSubtitleHandler.mediaField, try file())] }

    func file() throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "sub-\(UUID().uuidString).srt")
        try srt.write(to: url)
        return url
    }

    func handler(_ transport: StubTransport, uploaded: Uploads? = nil, memory: SubtitleUploadMemory = .inMemory()) -> JellyfinSubtitleHandler {
        let client = JellyfinClient(baseURL: base, identity: JellyfinClientIdentity(device: "d", deviceId: "i", version: "1"),
                                    accessToken: "tok", userId: "U", http: HTTPClient(transport: transport))
        return JellyfinSubtitleHandler(makeClient: { client }, didUpload: { upload in uploaded?.all.withLock { $0.append(upload) } },
                                       pause: { _ in }, memory: memory)
    }

    func handler(_ server: FakeJellyfin, uploaded: Uploads? = nil, memory: SubtitleUploadMemory = .inMemory()) -> JellyfinSubtitleHandler {
        handler(StubTransport { server.handle($0) }, uploaded: uploaded, memory: memory)
    }

    func replacing(_ path: String) throws -> Data {
        try JSONEncoder().encode(JellyfinSubtitlePayload(itemId: "E", format: "srt", replacesPath: path))
    }

    @Test func uploadsTheFileAsBase64() async throws {
        let transport = StubTransport { _ in (204, Data()) }
        let uploaded = Uploads()
        try await handler(transport, uploaded: uploaded).send(try job(), media: [(JellyfinSubtitleHandler.mediaField, try file())])
        let request = try #require(transport.requests.first { $0.httpMethod == "POST" })
        #expect(request.httpMethod == "POST")
        #expect(request.url!.path() == "/Videos/E/Subtitles")
        let body = try request.jsonBody()
        #expect(body["Language"] as? String == "ja")
        #expect(body["Format"] as? String == "srt")
        #expect(body["IsForced"] as? Bool == false && body["IsHearingImpaired"] as? Bool == false)
        #expect((body["Data"] as? String).flatMap { Data(base64Encoded: $0) } == srt)
        #expect(Set(body.keys) == ["Language", "Format", "IsForced", "IsHearingImpaired", "Data"])
        #expect(uploaded.ids == ["E"])
    }

    /// Replacing a separate server file: the new one goes up, and once the item lists it (under
    /// its own name, Jellyfin never overwrites) the old one is removed. The device is told the
    /// new file's path, for the next replacement.
    @Test func replacingRemovesTheOldFileOnceTheNewOneIsListed() async throws {
        let server = FakeJellyfin(["/m/ep.ja.srt", "/m/ep.ja.hi.srt"])
        let uploaded = Uploads()
        try await handler(server, uploaded: uploaded).send(try job(replacing("/m/ep.ja.srt")), media: media())
        #expect(server.files == ["/m/ep.ja.0.srt", "/m/ep.ja.hi.srt"])
        #expect(uploaded.last == JellyfinSubtitleUpload(itemId: "E", replacedPath: "/m/ep.ja.srt", newPath: "/m/ep.ja.0.srt"))
    }

    /// The device's path is stale (the file it names was replaced already): the new upload takes
    /// that free name, and must not be deleted as if it were the old file.
    @Test func aPathThatWasntThereBeforeTheUploadIsNeverDeleted() async throws {
        let server = FakeJellyfin(["/m/ep.ja.0.srt", "/m/ep.ja.hi.srt"])
        try await handler(server).send(try job(replacing("/m/ep.ja.srt")), media: media())
        #expect(server.files == ["/m/ep.ja.0.srt", "/m/ep.ja.hi.srt", "/m/ep.ja.srt"])
    }

    /// The upload's library refresh lands between reading the streams and deleting by number:
    /// the old file's number then belongs to another file. Nothing is deleted until the list
    /// read just before has the new file (the refresh is in).
    @Test func theOldFileIsDeletedByItsNumberOnlyOnceTheRefreshIsIn() async throws {
        let server = FakeJellyfin(["/m/ep.ja.srt", "/m/ep.ja.hi.srt"])
        server.refreshDelay = 1
        let uploaded = Uploads()
        try await handler(server, uploaded: uploaded).send(try job(replacing("/m/ep.ja.srt")), media: media())
        #expect(server.files == ["/m/ep.ja.0.srt", "/m/ep.ja.hi.srt"])
        #expect(uploaded.last?.newPath == "/m/ep.ja.0.srt")
    }

    /// The refresh doesn't land while the handler waits: both files stay, and the device keeps
    /// the old path (that file is still there, for the next replacement).
    @Test func aSlowRefreshLeavesBothFiles() async throws {
        let server = FakeJellyfin(["/m/ep.ja.srt"])
        server.refreshDelay = 100
        let uploaded = Uploads()
        try await handler(server, uploaded: uploaded).send(try job(replacing("/m/ep.ja.srt")), media: media())
        #expect(server.files == ["/m/ep.ja.0.srt", "/m/ep.ja.srt"])
        #expect(uploaded.last == JellyfinSubtitleUpload(itemId: "E", replacedPath: "/m/ep.ja.srt", newPath: nil))
    }

    /// The upload went through but its answer was lost, so the outbox sends it again: the file
    /// that appeared since the first send read the item is taken as this one, not sent twice,
    /// and the replacement finishes.
    @Test func aResendAfterALostAnswerLeavesOneCopy() async throws {
        let server = FakeJellyfin(["/m/ep.ja.srt", "/m/ep.ja.hi.srt"])
        server.losesUploadAnswer = true
        let memory = SubtitleUploadMemory.inMemory()
        await #expect(throws: (any Error).self) {
            try await handler(server, memory: memory).send(try job(replacing("/m/ep.ja.srt")), media: media())
        }
        let uploaded = Uploads()
        try await handler(server, uploaded: uploaded, memory: memory).send(try job(replacing("/m/ep.ja.srt"), attempts: 1), media: media())
        #expect(server.uploads == 1)
        #expect(server.files == ["/m/ep.ja.0.srt", "/m/ep.ja.hi.srt"])
        #expect(uploaded.last?.newPath == "/m/ep.ja.0.srt")
    }

    /// A first send that failed before anything reached Jellyfin: the resend uploads (a file
    /// another save added earlier was in the first send's list, so it isn't taken for this one).
    @Test func aResendAfterAFailedSendUploads() async throws {
        let server = FakeJellyfin(["/m/ep.ja.srt", "/m/ep.ja.0.srt"])
        server.refusesUploadOnce = true
        let memory = SubtitleUploadMemory.inMemory()
        await #expect(throws: (any Error).self) {
            try await handler(server, memory: memory).send(try job(replacing("/m/ep.ja.srt")), media: media())
        }
        try await handler(server, memory: memory).send(try job(replacing("/m/ep.ja.srt"), attempts: 1), media: media())
        #expect(server.uploads == 1)
        #expect(server.files == ["/m/ep.ja.0.srt", "/m/ep.ja.1.srt"])
    }

    /// Replacing, and Jellyfin refuses the new file for good: the old one is still there.
    @Test func aRefusedReplacementKeepsTheOldFile() async throws {
        let server = FakeJellyfin(["/m/ep.ja.srt"])
        server.refusesUpload = true
        await #expect(throws: OutboxPermanentFailure.self) {
            try await handler(server).send(try job(replacing("/m/ep.ja.srt")), media: media())
        }
        #expect(server.files == ["/m/ep.ja.srt"])
    }

    @Test func olderJobsWithoutReplacingDecode() throws {
        let decoded = try JSONDecoder().decode(JellyfinSubtitlePayload.self, from: Data(#"{"itemId":"E","format":"ass","language":"ja"}"#.utf8))
        #expect(decoded.replacesPath == nil && decoded.format == "ass")
    }

    @Test func failuresClassify() async throws {
        let media = [(field: JellyfinSubtitleHandler.mediaField, url: try file())]
        await #expect(throws: OutboxPermanentFailure.self, "no permission") {
            try await handler(StubTransport { _ in (403, Data()) }).send(try job(), media: media)
        }
        await #expect(throws: OutboxPermanentFailure.self, "bad request") {
            try await handler(StubTransport { _ in (400, Data()) }).send(try job(), media: media)
        }
        await #expect(throws: ConnectionError.server(status: 503), "server down: retry") {
            try await handler(StubTransport { _ in (503, Data()) }).send(try job(), media: media)
        }
        await #expect(throws: OutboxPermanentFailure.self, "file missing") {
            try await handler(StubTransport { _ in (204, Data()) }).send(try job(), media: [])
        }
    }
}
