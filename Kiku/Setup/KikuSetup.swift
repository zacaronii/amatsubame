import AppCommon
import Core
import SwiftUI

/// Kiku's parts of first-launch setup.
enum KikuSetup {
    static let info = SetupAppInfo(
        name: "Kiku", tagline: "Listen to Japanese podcasts and audiobooks from Audiobookshelf, with transcripts from Kaku that you can tap to look up.",
        serverName: "Audiobookshelf", serverDetail: "Your podcasts and audiobooks", startTitle: "Start Listening")

    @MainActor static func checklist(_ environment: KikuEnvironment) -> [SetupChecklistItem] {
        let common = environment.common
        let shelf = common.serverAccounts[.audiobookshelf]
        let kechimochi = ((try? common.activity.kechimochiURL()) ?? nil) != nil
        return [
            SetupChecklistItem.server("Audiobookshelf", account: shelf, settings: "Settings → Connections"),
            SetupChecklistItem("Kaku transcripts", detail: common.serverAccounts[.kaku] != nil ? "Connected" : "In Settings → Connections → Kaku",
                               isDone: common.serverAccounts[.kaku] != nil),
            SetupChecklistItem("kechimochi", detail: kechimochi ? "Linked from Stats" : "Optional · In Settings → Connections", isDone: kechimochi),
        ]
    }
}

/// Step 2: Audiobookshelf's address, with a password or an API key, signed in inline.
struct KikuServerStep: View {
    @Environment(KikuEnvironment.self) private var environment
    @Environment(SetupFlow.self) private var flow
    @State private var model: AudiobookshelfSettingsModel?
    @State private var found: String?

    var body: some View {
        if let model {
            @Bindable var model = model
            let connected = model.isSignedIn && model.status != .working && !isFailed(model.status)
            SetupPage(step: .server, systemImage: "server.rack", title: "Connect Audiobookshelf",
                      subtitle: "Kiku plays your podcasts and audiobooks from your Audiobookshelf server.",
                      buttonTitle: connected ? "Continue" : "Sign In", canContinue: connected || model.canSignIn,
                      action: {
                          if connected { flow.advance(from: .server) } else { Task { await connect(model) } }
                      }) {
                if model.isDemo {
                    SetupDemoServerCard(serverName: "Audiobookshelf") { useOwnServer(model) }
                } else {
                    Picker("Sign in with", selection: $model.method) {
                        Text("Password").tag(AudiobookshelfSettingsModel.Method.password)
                        Text("API Key").tag(AudiobookshelfSettingsModel.Method.apiKey)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("setup.server.method")
                    SetupCard {
                        TextField("Server URL", text: $model.urlText, prompt: Text(verbatim: "https://audiobookshelf.example.ts.net"))
                            .urlEntry()
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .accessibilityIdentifier("setup.server.url")
                        Divider().padding(.leading, 16)
                        if model.method == .password {
                            TextField("Username", text: $model.username)
                                .credentialEntry()
                                .padding(.horizontal, 16).padding(.vertical, 10)
                                .accessibilityIdentifier("setup.server.username")
                            Divider().padding(.leading, 16)
                            SecureField("Password", text: $model.password)
                                .padding(.horizontal, 16).padding(.vertical, 10)
                                .accessibilityIdentifier("setup.server.password")
                        } else {
                            SecureField("API Key", text: $model.apiKey)
                                .credentialEntry()
                                .padding(.horizontal, 16).padding(.vertical, 10)
                                .accessibilityIdentifier("setup.server.key")
                        }
                    }
                }
                Group {
                    if let found, case .ok = model.status {
                        Label(found, systemImage: "checkmark").foregroundStyle(.green)
                    } else if model.isSignedIn, model.status == .idle {
                        Label("Connected · \(environment.common.serverAccounts[.audiobookshelf]?.hostAndAccount ?? "Audiobookshelf")", systemImage: "checkmark")
                            .foregroundStyle(.green)
                    } else {
                        ConnectionStatusView(status: model.status)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("setup.server.status")
            }
            .task { await signInToDemo(model) }
            .modifier(SameServerQuestionAlert(model: model))
        } else {
            Color.clear.onAppear {
                model = AudiobookshelfSettingsModel(environment: environment.common, tokens: environment.tokens)
            }
        }
    }

    private func isFailed(_ status: ConnectionStatus) -> Bool {
        if case .failed = status { true } else { false }
    }

    /// Try It with the Demo Servers: signs in to the demo Audiobookshelf once, as a demo account.
    private func signInToDemo(_ model: AudiobookshelfSettingsModel) async {
        guard let demo = flow.demo?.audiobookshelf, !model.isSignedIn, !model.isDemo else { return }
        model.isDemo = true
        model.method = .password
        model.urlText = demo.url.absoluteString
        model.username = demo.user
        model.password = demo.password
        await connect(model)
    }

    private func useOwnServer(_ model: AudiobookshelfSettingsModel) {
        if model.isSignedIn { model.signOut() }
        model.isDemo = false
        model.urlText = ""
        model.username = ""
        model.password = ""
        flow.demo = nil
        found = nil
    }

    private func connect(_ model: AudiobookshelfSettingsModel) async {
        await model.signIn()
        guard case .ok = model.status else { return }
        await environment.library.refreshLibraries()
        let count = environment.library.libraries.count
        found = "Connected · Audiobookshelf · \(count == 1 ? "1 library" : "\(count) libraries") found"
    }
}

/// Step 3: which Audiobookshelf libraries show.
struct KikuLibrariesStep: View {
    @Environment(KikuEnvironment.self) private var environment
    @Environment(SetupFlow.self) private var flow
    @State private var loaded = false
    @State private var unreachable = false

    var body: some View {
        let library = environment.library
        SetupLibrariesStep(
            libraries: loaded ? library.libraries.map {
                SetupLibrary(id: $0.id, name: $0.name, detail: $0.mediaType == .book ? "Audiobooks" : "Podcasts")
            } : nil,
            problem: unreachable ? "Couldn\u{2019}t reach Audiobookshelf. You can choose libraries later in Settings."
                : loaded || environment.audiobookshelfClient() != nil ? nil : "Audiobookshelf isn't connected.",
            isShown: { !library.hiddenLibraries.contains($0) },
            setShown: { id, shown in Task { await library.setHidden(id, !shown) } })
            .task {
                unreachable = await !library.refreshLibraries() && library.libraries.isEmpty
                let all = library.libraries
                var guess: [String: Bool] = [:]
                flow.guessLibrariesOnce {
                    for item in all { guess[item.id] = LibraryGuess.isJapanese(item.name) }
                }
                // A guess, not a choice: written only over an empty list no sync pass has filled,
                // and another device's list (Sync with iCloud) wins over it.
                let hidden = all.map(\.id).filter { guess[$0] == false }
                if (try? ListenSettings.saveLibraryGuess(hidden: hidden, environment.common.database)) == true { await library.refresh() }
                loaded = true
            }
    }
}

/// Step 8: Kiku's extras.
struct KikuSetupExtras: View {
    @Environment(KikuEnvironment.self) private var environment

    var body: some View {
        let common = environment.common
        SetupExtraRow("Kaku", detail: "Needed for transcripts: without it episodes play without their text", recommended: true,
                      isDone: common.serverAccounts[.kaku] != nil) {
            KakuConnectionView(environment: common)
        }
        Divider().padding(.leading, 16)
        SetupExtraRow("kechimochi", detail: "Your immersion log, linked from Stats",
                      isDone: ((try? common.activity.kechimochiURL()) ?? nil) != nil) {
            Form { StatsSettingsSection() }.formStyle(.grouped).navigationTitle("kechimochi")
        }
    }
}
