@testable import AppCommon
import Core
import Foundation
import Readers
import Testing
@testable import Yomu

/// Yomu follows the Kavita account: another server's sign-in switches the active data and the
/// files' root; the same server at another address (its identity kept) changes nothing.
@MainActor @Suite struct ServerSwitchTests {
    func environment() throws -> (AppEnvironment, URL) {
        let temp = FileManager.default.temporaryDirectory.appending(path: "yomu-switch-\(UUID().uuidString)")
        let environment = AppEnvironment(
            database: try AppDatabase.inMemory(), secrets: InMemorySecretStore(),
            mediaDirectory: temp.appending(path: "Media"), cacheDirectory: temp.appending(path: "ReaderStorage"),
            dictionaryDirectory: temp.appending(path: "Dictionaries"), ocrModelDirectory: temp.appending(path: "OCR"))
        return (environment, temp.appending(path: "ReaderStorage"))
    }

    func account(_ url: String, _ user: String, identity: String? = nil, demo: Bool = false) -> ServerAccount {
        ServerAccount(kind: .kavita, baseURL: URL(string: url)!, username: user, isDemo: demo, identityKey: identity)
    }

    func place(_ environment: AppEnvironment) throws -> Int? {
        try environment.readingProgress.progress(chapterId: 7)?.page
    }

    @Test func anotherServerAndBack() async throws {
        let (environment, base) = try environment()
        try await environment.follow(account("https://home.example", "ann"))
        #expect(environment.pageCache.directory == base.appending(path: "Pages"), "the first server's root is the storage folder")
        try environment.pageCache.store(Data("page".utf8), for: PageCacheKey(chapterId: 7, page: 0), pinned: true)
        try environment.readingProgress.save(LocalReadingProgress(chapterId: 7, seriesId: 1, volumeId: 1, libraryId: 1, page: 4, pages: 20, updatedAt: Date()))

        try await environment.follow(account("https://friend.example", "carl"))
        #expect(environment.pageCache.directory.path().contains("/Servers/"), "its own root")
        #expect(try place(environment) == nil && environment.pageCache.data(for: PageCacheKey(chapterId: 7, page: 0)) == nil)

        try await environment.follow(account("https://home.example", "ann"))
        #expect(environment.pageCache.directory == base.appending(path: "Pages"))
        #expect(try place(environment) == 4)
        #expect(environment.pageCache.data(for: PageCacheKey(chapterId: 7, page: 0)) == Data("page".utf8))
    }

    /// The outside address of the home server (Same Server: the home identity): books and places
    /// are there at both.
    @Test func anotherAddressOfTheSameServer() async throws {
        let (environment, base) = try environment()
        try await environment.follow(account("https://home.example", "ann"))
        try environment.readingProgress.save(LocalReadingProgress(chapterId: 7, seriesId: 1, volumeId: 1, libraryId: 1, page: 4, pages: 20, updatedAt: Date()))
        try await environment.follow(account("https://outside.example", "ann", identity: "https://home.example#ann"))
        #expect(environment.pageCache.directory == base.appending(path: "Pages"))
        #expect(try place(environment) == 4)
    }

    /// Trying the demo and coming back.
    @Test func theDemoAndBack() async throws {
        let (environment, _) = try environment()
        try await environment.follow(account("https://home.example", "ann"))
        try environment.readingProgress.save(LocalReadingProgress(chapterId: 7, seriesId: 1, volumeId: 1, libraryId: 1, page: 4, pages: 20, updatedAt: Date()))
        try await environment.follow(account("https://kavita-demo.example", "demo", demo: true))
        #expect(try place(environment) == nil)
        try await environment.follow(account("https://home.example", "ann"))
        #expect(try place(environment) == 4)
    }

    /// Books on the device from before, and the first sign-in: Cancel on "Are these books from
    /// this server?" leaves everything as it was (not signed in, nothing set aside); No sets
    /// them aside; Yes keeps them as the server's.
    @Test func theBooksFromBeforeAreAskedAbout() async throws {
        for answer in [ServerSettingsModel.SameServerAnswer.cancel, .other, .same] {
            let (environment, _) = try environment()
            try environment.readingProgress.save(LocalReadingProgress(chapterId: 7, seriesId: 1, volumeId: 1, libraryId: 1, page: 4, pages: 20, updatedAt: Date()))
            let model = KavitaSettingsModel(environment: environment.common)
            model.questionPresenters = 1
            let saving = Task { try await model.saveAccount(account("https://home.example", "ann")) }
            for _ in 0..<200 where model.sameServerQuestion == nil { try await Task.sleep(for: .milliseconds(10)) }
            #expect(model.sameServerQuestion?.kind == .booksFrom)
            model.answerSameServer(answer)
            let saved = await saving.result
            if answer == .cancel {
                #expect((try? saved.get()) == nil, "cancelled")
                #expect(try environment.common.accounts.account(.kavita) == nil, "not signed in")
                #expect(try await environment.database.reader.read { try ReaderNamespace.active($0).serverKey } == nil, "still unclaimed")
                #expect(try place(environment) == 4, "nothing set aside")
                continue
            }
            let account = try #require(try environment.common.accounts.account(.kavita))
            try await environment.follow(account)
            #expect(try place(environment) == (answer == .same ? 4 : nil))
        }
    }

    /// Saving another server's account switches the data at once (one transaction); until the
    /// app has caught up (its files' root), nothing gets a Kavita client to fill the old root
    /// with the new server's pages. Asking for one catches up first.
    @Test func noClientUntilTheAppHasCaughtUp() async throws {
        let (environment, base) = try environment()
        try environment.common.secrets.setSecret("key", for: .kavitaAuthKey)
        try environment.common.accounts.save(account("https://home.example", "ann"))
        #expect(environment.kavitaClient() != nil)
        try environment.common.accounts.save(account("https://friend.example", "carl"))
        // The pages' own client (no catching up there): none yet.
        await #expect(throws: MangaPageError.notConfigured) { try await environment.pages.dimensions(chapterId: 7) }
        #expect(environment.pageCache.directory == base.appending(path: "Pages"), "still the old root")
        let client = environment.kavitaClient()
        #expect(client?.baseURL.host() == "friend.example")
        #expect(environment.pageCache.directory != base.appending(path: "Pages"), "the new server's root")
    }
}

