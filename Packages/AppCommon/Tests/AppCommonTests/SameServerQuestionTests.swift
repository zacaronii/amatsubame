@testable import AppCommon
import Core
import Foundation
import Testing

/// Signing in with the same username at a new address asks "Is this the same server?" before
/// saving: yes moves the waiting changes along, no keeps them for the old address.
@MainActor @Suite struct SameServerQuestionTests {
    func environment() throws -> CommonEnvironment {
        let temp = FileManager.default.temporaryDirectory.appending(path: "same-server-\(UUID().uuidString)")
        let common = CommonEnvironment(database: try AppDatabase.inMemory(), secrets: InMemorySecretStore(),
                                       mediaDirectory: temp.appending(path: "Media"), dictionaryDirectory: temp.appending(path: "Dictionaries"))
        common.dictionaryUpdater.isEnabled = false
        return common
    }

    func account(_ url: String) -> ServerAccount {
        ServerAccount(kind: .kavita, baseURL: URL(string: url)!, username: "ann")
    }

    func signIn(_ model: ServerSettingsModel, _ url: String, answer: Bool) async throws {
        let saving = Task { try await model.saveAccount(account(url)) }
        for _ in 0..<200 where model.environment.sameServerQuestion == nil { try await Task.sleep(for: .milliseconds(10)) }
        let question = try #require(model.environment.sameServerQuestion)
        #expect(question.new.absoluteString == url)
        model.environment.answerSameServer(answer)
        try await saving.value
    }

    @Test func yesMovesTheWaitingChangesAlong() async throws {
        let common = try environment()
        let model = ServerSettingsModel(kind: .kavita, environment: common)
        try await model.saveAccount(account("https://lan.example"))
        #expect(common.sameServerQuestion == nil, "a first sign-in asks nothing")
        _ = try common.outbox.enqueue(["page": 4], kind: .kavitaProgress, coalesceKey: "kavita.chapter.7")
        try await signIn(model, "https://public.example", answer: true)
        #expect(try common.outbox.claimDueJobs(kinds: [.kavitaProgress]).count == 1)
    }

    @Test func noKeepsThemForTheOldAddress() async throws {
        let common = try environment()
        let model = ServerSettingsModel(kind: .kavita, environment: common)
        try await model.saveAccount(account("https://lan.example"))
        _ = try common.outbox.enqueue(["page": 4], kind: .kavitaProgress, coalesceKey: "kavita.chapter.7")
        try await signIn(model, "https://other.example", answer: false)
        #expect(try common.outbox.claimDueJobs(kinds: [.kavitaProgress]).isEmpty)
        // Signing in at the old address again: the question again (same username), and no
        // finds them there.
        try await signIn(model, "https://lan.example", answer: false)
        #expect(try common.outbox.claimDueJobs(kinds: [.kavitaProgress]).count == 1)
    }
}
