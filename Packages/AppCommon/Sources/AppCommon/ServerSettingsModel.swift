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
        for (key, value) in secrets {
            try environment.secrets.setSecret(value, for: key)
        }
        // The same server at a new address (a LAN name and a public one): what's waiting and
        // stored for the old address moves along. Asked when only the username says so.
        var movingFrom: String?
        if kind != .anki, !account.isDemo {
            switch try environment.accounts.change(to: account, installId: installId) {
            case .newAddress(let old): movingFrom = old.accountKey
            case .maybeNewAddress(let old):
                if await environment.askSameServer(old: old.baseURL, new: account.baseURL) { movingFrom = old.accountKey }
            case .first, .same, .other: break
            }
        }
        try environment.accounts.save(account, installId: installId, movingFrom: movingFrom)
        // Signed in (again): what waited for this server goes now, not after its backoff.
        environment.syncNow(retryWaiting: true)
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
