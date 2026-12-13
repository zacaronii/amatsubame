@testable import AppCommon
import Core
import Foundation
import Testing

/// Signing in with the same username at a new address asks "Is this the same server?" before
/// anything is written: Same Server keeps the account's key (its waiting changes go from the new
/// address), Another Server starts afresh, Cancel changes nothing.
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

    func model(_ common: CommonEnvironment) -> ServerSettingsModel {
        let model = ServerSettingsModel(kind: .kavita, environment: common)
        model.questionPresenters = 1
        return model
    }

    func signIn(_ model: ServerSettingsModel, _ url: String, answer: ServerSettingsModel.SameServerAnswer,
                secrets: [SecretKey: String?] = [:]) async throws {
        let saving = Task { try await model.saveAccount(account(url), secrets: secrets) }
        for _ in 0..<200 where model.sameServerQuestion == nil { try await Task.sleep(for: .milliseconds(10)) }
        let question = try #require(model.sameServerQuestion)
        #expect(question.new.absoluteString == url)
        // Nothing written while it's asked.
        #expect(try model.environment.accounts.account(.kavita)?.baseURL.absoluteString != url)
        model.answerSameServer(answer)
        try await saving.value
    }

    @Test func yesMovesTheWaitingChangesAlong() async throws {
        let common = try environment()
        let model = model(common)
        try await model.saveAccount(account("https://lan.example"))
        #expect(model.sameServerQuestion == nil, "a first sign-in asks nothing")
        _ = try common.outbox.enqueue(["page": 4], kind: .kavitaProgress, coalesceKey: "kavita.chapter.7")
        try await signIn(model, "https://public.example", answer: .same)
        #expect(try common.outbox.claimDueJobs(kinds: [.kavitaProgress]).count == 1)
    }

    @Test func noKeepsThemForTheOldAddress() async throws {
        let common = try environment()
        let model = model(common)
        try await model.saveAccount(account("https://lan.example"))
        _ = try common.outbox.enqueue(["page": 4], kind: .kavitaProgress, coalesceKey: "kavita.chapter.7")
        try await signIn(model, "https://other.example", answer: .other)
        #expect(try common.outbox.claimDueJobs(kinds: [.kavitaProgress]).isEmpty)
        // Signing in at the old address again: known, no question, and its changes go.
        try await model.saveAccount(account("https://lan.example"))
        #expect(model.sameServerQuestion == nil)
        #expect(try common.outbox.claimDueJobs(kinds: [.kavitaProgress]).count == 1)
    }

    /// Cancel (or a question nobody can see): the sign-in ends with nothing changed, the new
    /// key not even saved.
    @Test func cancelChangesNothing() async throws {
        let common = try environment()
        let model = model(common)
        try await model.saveAccount(account("https://lan.example"), secrets: [.kavitaAuthKey: "old-key"])
        await #expect(throws: ServerSettingsModel.SignInCancelled.self) {
            try await signIn(model, "https://public.example", answer: .cancel, secrets: [.kavitaAuthKey: "new-key"])
        }
        #expect(try common.accounts.account(.kavita)?.baseURL.absoluteString == "https://lan.example")
        #expect(try common.secrets.secret(for: .kavitaAuthKey) == "old-key")
        model.questionPresenters = 0
        await #expect(throws: ServerSettingsModel.SignInCancelled.self) {
            try await model.saveAccount(account("https://public.example"))
        }
    }
}
