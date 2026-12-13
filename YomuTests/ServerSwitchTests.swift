import Core
import Foundation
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
}
