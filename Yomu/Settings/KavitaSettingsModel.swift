import AppCommon
import Core
import Foundation
import KavitaKit
import Observation

@Observable
final class KavitaSettingsModel: ServerSettingsModel {
    var authKey = ""

    init(environment: CommonEnvironment) {
        super.init(kind: .kavita, environment: environment)
        authKey = secret(.kavitaAuthKey)
    }

    var canTest: Bool { !urlText.isEmpty && !authKey.isEmpty && status != .working }

    /// Tests the form's values and saves them when the server accepts them.
    func testAndSave() async {
        guard let url = parsedURL() else { return }
        let key = authKey.trimmingCharacters(in: .whitespacesAndNewlines)
        await perform {
            let client = KavitaClient(baseURL: url, authKey: key, http: environment.http)
            let check = try await client.testConnection()
            // Admins can read the install's id: it tells a new address of the same Kavita.
            let installId = try? await client.serverInfo().installId
            try await saveAccount(
                ServerAccount(kind: .kavita, baseURL: url, username: check.username,
                              serverName: "Kavita", serverVersion: check.version, lastCheckedAt: .now),
                secrets: [.kavitaAuthKey: key], installId: installId
            )
            return "Kavita \(check.version) · signed in as \(check.username)"
        }
    }

    /// Downloads and places on this device from before Yomu kept them per server (or set aside as
    /// such): asked whether they're this server's. Yes keeps them as its; no sets them aside.
    override func beforeSaving(_ account: ServerAccount) async throws {
        guard !account.isDemo else { return }
        let identity = ReaderMarkStore.accountKey(account), database = environment.database
        guard try await database.reader.read({ try ReaderNamespace.asksAboutUnclaimed(identity, $0) }) else { return }
        switch await ask(.booksFrom, new: account.baseURL) {
        case .same:
            try await database.writer.write { try ReaderNamespace.adoptUnclaimed(identity, label: account.baseURL.host() ?? "", $0) }
        case .other: break
        case .cancel: throw SignInCancelled()
        }
    }

    func remove() {
        remove(secrets: [.kavitaAuthKey])
        authKey = ""
    }
}

