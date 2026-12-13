import AudiobookshelfKit
import Core
import Foundation
import Testing
@testable import Kiku

@MainActor @Suite struct EpisodeDownloaderTests {
    struct Parts {
        var downloader: EpisodeDownloader
        var store: DownloadStore
        var database: AppDatabase
        var transcripts: TranscriptCalls
    }

    /// Counts the transcript saves a download makes alongside its audio.
    final class TranscriptCalls {
        var count = 0
    }

    /// Nothing listens on port 9 here: a transfer that starts fails at once.
    let base = URL(string: "http://127.0.0.1:9")!

    func parts(token: String? = "token") throws -> Parts {
        let database = try AppDatabase.inMemory()
        let store = DownloadStore(database: database)
        let secrets = InMemorySecretStore()
        try secrets.setSecret(token, for: .audiobookshelfToken)
        let client = AudiobookshelfClient(baseURL: base, tokens: AudiobookshelfTokens(secrets: secrets))
        let calls = TranscriptCalls()
        let directory = FileManager.default.temporaryDirectory.appending(path: "kiku-downloads-\(UUID().uuidString)")
        let downloader = EpisodeDownloader(directory: directory, store: store, database: database, background: false,
                                           makeClient: { client }, saveTranscript: { _ in calls.count += 1 })
        return Parts(downloader: downloader, store: store, database: database, transcripts: calls)
    }

    func entry() throws -> EpisodeEntry {
        let json = #"{"id":"ep","libraryItemId":"show","title":"Episode","duration":1800,"audioFile":{"ino":"1","duration":1800}}"#
        return EpisodeEntry(episode: try JSONDecoder().decode(AudiobookshelfEpisode.self, from: Data(json.utf8)), showTitle: "Show")
    }

    @discardableResult
    func saved(_ store: DownloadStore, reason: DownloadReason? = nil, state: DownloadState = .done, error: String? = nil) throws -> DownloadRecord {
        let entry = try entry()
        let meta = DownloadedAudio(itemId: entry.itemId, episodeId: entry.episode.id, title: entry.episode.title, showTitle: "Show",
                                   ino: "1", file: "show-ep.mp3", reason: reason)
        let record = try store.enqueue(DownloadRecord(kind: .audiobookshelfEpisode, itemKey: entry.id, seriesKey: entry.itemId,
                                                      seriesTitle: "Show", title: entry.episode.title,
                                                      extra: try JSONEncoder().encode(meta), createdAt: Date()))
        let id = try #require(record.id)
        if state == .done {
            try store.finish(id, file: meta.file, bytes: 5)
        } else {
            try store.setState(id, state, error: error)
        }
        return try #require(try store.download(id: id))
    }

    /// Asked for before the saved downloads have loaded (right after launch, CarPlay, a link):
    /// a finished download isn't fetched again.
    @Test func aFinishedDownloadIsntFetchedAgainBeforeTheRecordsLoad() async throws {
        let parts = try parts()
        try saved(parts.store)
        await parts.downloader.download(try entry())
        #expect(parts.transcripts.count == 0)
        #expect(try parts.store.download(kind: .audiobookshelfEpisode, itemKey: try entry().id)?.state == .done)
    }

    /// Started offline with a sign-in that ran out meanwhile: Audiobookshelf refuses the transfer
    /// once online (401). It starts again with a renewed sign-in rather than failing for good.
    @Test func aTransferRefusedForAnExpiredSignInStartsAgain() async throws {
        let parts = try parts()
        let record = try saved(parts.store, state: .downloading)
        parts.downloader.handle(.failed(try #require(record.id), message: "Audiobookshelf sign-in expired.", resumeData: nil))
        #expect(try parts.store.download(id: try #require(record.id))?.state == .queued)
    }

    /// Failed for want of a sign-in (none then, or refused): tried again at the next launch,
    /// once the sign-in may be back, instead of staying failed.
    @Test func aDownloadThatFailedForWantOfASignInIsTriedAgainAtLaunch() async throws {
        let parts = try parts()
        let refused = try saved(parts.store, state: .failed, error: "Sign in to Audiobookshelf to download.")
        let running = Task { await parts.downloader.start() }
        defer { running.cancel() }
        func error() throws -> String? { try parts.store.download(id: try #require(refused.id))?.error }
        for _ in 0..<500 where try error() == "Sign in to Audiobookshelf to download." { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try error() != "Sign in to Audiobookshelf to download.", "started again (and failed on the unreachable test address)")
    }

    /// An automatic download that failed, downloaded again by hand: it's yours now, so Remove
    /// Played Downloads (keeping downloads made by hand) leaves it.
    @Test func downloadingByHandAfterAnAutomaticFailureMakesItYours() async throws {
        let parts = try parts()
        try saved(parts.store, reason: .ahead, state: .failed, error: "Couldn\u{2019}t save the file")
        await parts.downloader.download(try entry())
        let record = try #require(try parts.store.download(kind: .audiobookshelfEpisode, itemKey: try entry().id))
        #expect(EpisodeDownloader.metadata(record)?.reason == nil)
    }
}
