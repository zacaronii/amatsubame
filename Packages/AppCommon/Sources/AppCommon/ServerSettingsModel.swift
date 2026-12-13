import Anki
import Core
import Foundation
import Observation

public enum ConnectionStatus: Equatable {
    case idle
    case working
    case ok(String)
    case failed(String)
}

/// Shared persistence for the server forms: account row in SQLite, secret in Keychain.
@Observable
open class ServerSettingsModel {
    public let kind: ServerKind
    public let environment: CommonEnvironment
    public var urlText = ""
    public var status = ConnectionStatus.idle
    /// Signing in to a public demo server: the account is saved as one (`ServerAccount.isDemo`).
    public var isDemo = false

    public init(kind: ServerKind, environment: CommonEnvironment) {
        self.kind = kind
        self.environment = environment
        if let account = try? environment.accounts.account(kind) {
            urlText = account.baseURL.absoluteString
            isDemo = account.isDemo
            if let version = account.serverVersion {
                status = .ok("Last seen v\(version)")
            }
        }
    }

    public var isConfigured: Bool { environment.serverAccounts[kind] != nil }

    public func parsedURL() -> URL? {
        do {
            return try ServerURL.parse(urlText)
        } catch {
            status = .failed(error.localizedDescription)
            return nil
        }
    }

    public func secret(_ key: SecretKey) -> String {
        (try? environment.secrets.secret(for: key)) ?? ""
    }

    /// Runs `operation`, showing progress and turning thrown errors into a status message.
    public func perform(_ operation: () async throws -> String) async {
        status = .working
        do {
            status = .ok(try await operation())
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    public func saveAccount(_ account: ServerAccount, secrets: [SecretKey: String?] = [:], installId: String? = nil) async throws {
        var account = account
        account.isDemo = isDemo
        // The same server at a new address (a LAN name and a public one) keeps the account key
        // it had, so what's stored and waiting under it stays its own. Asked first, when only
        // the username says so: nothing is written until it's answered.
        var answeredOther: Bool?
        if kind != .anki, !account.isDemo {
            switch try environment.accounts.change(to: account, installId: installId) {
            case .known(let known), .newAddress(let known):
                account.identityKey = AccountIdentity.identity(of: account, as: known)
            case .maybeNewAddress(let known):
                switch await askSameServer(old: known.baseURL, new: account.baseURL) {
                case .same:
                    account.identityKey = AccountIdentity.identity(of: account, as: known)
                    answeredOther = false
                case .other: answeredOther = true
                case .cancel: throw SignInCancelled()
                }
            case .first, .other: answeredOther = false
            }
        }
        try await beforeSaving(account)
        for (key, value) in secrets {
            try environment.secrets.setSecret(value, for: key)
        }
        try environment.accounts.save(account, installId: installId, answeredOther: answeredOther)
        // Signed in (again): what waited for this server goes now, not after its backoff.
        environment.syncNow(retryWaiting: true)
    }

    /// Runs with the account as it will be saved (its identity settled), before anything is
    /// written: an app's last question (Yomu: whose are the books on this device?). Throw to
    /// cancel the sign-in.
    open func beforeSaving(_ account: ServerAccount) async throws {}

    // MARK: Is this the same server?

    public enum SameServerAnswer: Sendable { case same, other, cancel }

    public struct SameServerQuestion: Identifiable, Equatable {
        public enum Kind: Equatable, Sendable {
            /// Is `new` the same server as `old`?
            case sameServer(old: URL)
            /// Are the books on this device from `new`? (Yomu, data from before it was kept per server.)
            case booksFrom
        }
        public let id = UUID()
        public let kind: Kind
        public let new: URL
    }

    public struct SignInCancelled: LocalizedError {
        public init() {}
        public var errorDescription: String? { "Sign-in cancelled. Nothing was changed." }
    }

    /// The question waiting for an answer, shown by `SameServerQuestionAlert` on the form.
    public private(set) var sameServerQuestion: SameServerQuestion?
    @ObservationIgnored private var sameServerAnswer: CheckedContinuation<SameServerAnswer, Never>?
    /// Forms showing this model's question: none (a sign-in made in code), and it's cancelled.
    @ObservationIgnored var questionPresenters = 0

    func askSameServer(old: URL, new: URL) async -> SameServerAnswer {
        await ask(.sameServer(old: old), new: new)
    }

    /// Asks on the form that signs in (`SameServerQuestionAlert`). A question nobody can see is a
    /// cancelled sign-in, never a guess.
    public func ask(_ kind: SameServerQuestion.Kind, new: URL) async -> SameServerAnswer {
        guard questionPresenters > 0 else { return .cancel }
        answerSameServer(.cancel)
        return await withCheckedContinuation { continuation in
            sameServerAnswer = continuation
            sameServerQuestion = SameServerQuestion(kind: kind, new: new)
        }
    }

    public func answerSameServer(_ answer: SameServerAnswer) {
        sameServerQuestion = nil
        sameServerAnswer?.resume(returning: answer)
        sameServerAnswer = nil
    }

    public func remove(secrets keys: [SecretKey]) {
        for key in keys { try? environment.secrets.setSecret(nil, for: key) }
        try? environment.accounts.delete(kind)
        urlText = ""
        status = .idle
    }
}

@Observable
public final class AnkiSettingsModel: ServerSettingsModel {
    var apiKey = ""

    /// The saved key couldn't be read (a Keychain error), rather than there being none.
    private(set) var keyProblem: String?
    /// Nothing is saved: the store has no key (not just a field cleared while editing).
    private(set) var noSavedKey = false

    init(environment: CommonEnvironment) {
        super.init(kind: .anki, environment: environment)
        do {
            let saved = try environment.secrets.secret(for: .ankiAPIKey)
            apiKey = saved ?? ""
            noSavedKey = saved == nil
        } catch {
            keyProblem = "Couldn't read the saved API key: \(error.localizedDescription)"
        }
    }

    var canTest: Bool { !urlText.isEmpty && status != .working }

    func testAndSave() async {
        guard let url = parsedURL() else { return }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        await perform {
            let check = try await AnkiConnectClient(baseURL: url, apiKey: key, http: environment.http).testConnection()
            try await saveAccount(
                ServerAccount(kind: .anki, baseURL: url, serverName: "AnkiConnect",
                              serverVersion: String(check.version), lastCheckedAt: .now),
                secrets: [.ankiAPIKey: key.isEmpty ? nil : key]
            )
            noSavedKey = key.isEmpty
            Task { await environment.refreshMinedWords() }
            return "AnkiConnect v\(check.version) · \(check.deckCount) decks"
        }
    }

    func remove() {
        remove(secrets: [.ankiAPIKey])
        apiKey = ""
        noSavedKey = true
    }
}
