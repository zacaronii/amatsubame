import Core
import Dictionary
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// The pieces every app's Settings is built from, in one order:
// the status card, the app's own section, Lookup, Anki, Connections, then Storage, Advanced
// and About.

/// A row's icon: a symbol on a rounded colour square, like the system Settings.
public struct SettingsIcon: View {
    let systemName: String
    let color: Color

    public init(_ systemName: String, color: Color) {
        self.systemName = systemName
        self.color = color
    }

    public var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: 29, height: 29)
            .background(color.gradient, in: .rect(cornerRadius: 7))
            .accessibilityHidden(true)
    }
}

/// A Settings row: icon, title (with a status dot), and a line under it or a value beside it.
public struct SettingsRowLabel: View {
    let title: String
    let subtitle: String?
    let value: String?
    let systemImage: String
    let color: Color
    let dot: Color?

    public init(_ title: String, subtitle: String? = nil, value: String? = nil, systemImage: String, color: Color, dot: Color? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.value = value
        self.systemImage = systemImage
        self.color = color
        self.dot = dot
    }

    public var body: some View {
        HStack(spacing: 12) {
            SettingsIcon(systemImage, color: color)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if let dot { Circle().fill(dot).frame(width: 8, height: 8).accessibilityHidden(true) }
                    Text(title)
                }
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            if let value {
                Spacer(minLength: 8)
                Text(value).foregroundStyle(.secondary)
            }
        }
    }
}

public extension View {
    /// A Settings page that's a list (to reorder its rows) rather than a form: as wide as the
    /// forms' groups in the Mac's Settings window. Nothing changes on iPhone and iPad.
    @ViewBuilder func settingsListWidth() -> some View {
        #if os(macOS)
        GeometryReader { geometry in
            contentMargins(.horizontal, max(0, (geometry.size.width - MacSettingsWindow.pageWidth) / 2 + 20))
        }
        #else
        self
        #endif
    }
}

public extension ServerAccount {
    /// "kavita.example.ts.net · reader": where it is and who's signed in.
    var hostAndAccount: String {
        if isDemo { return "Demo server · nothing is saved to it" }
        return [baseURL.host(percentEncoded: false) ?? baseURL.absoluteString, username].compactMap { $0 }.joined(separator: " · ")
    }

    /// Green once tested, orange if never tested.
    var dotColor: Color { serverVersion == nil ? .orange : .green }
}

// MARK: Status card

/// Settings ▸ kechimochi (from Connections or its status chip).
public struct KechimochiPage: View {
    public init() {}

    public var body: some View {
        Form { StatsSettingsSection() }
            .formStyle(.grouped)
            .navigationTitle("kechimochi")
    }
}

/// One chip in the status card: a server (or feature), how to check it, and the page a tap
/// opens (its connection in Settings).
public struct StatusItem: Identifiable {
    public let name: String
    public let isSetUp: Bool
    let opens: (() -> AnyView)?
    let check: () async throws -> Void
    public var id: String { name }

    public init(_ name: String, isSetUp: Bool, opens: (() -> AnyView)? = nil, check: @escaping () async throws -> Void) {
        self.name = name
        self.isSetUp = isSetUp
        self.opens = opens
        self.check = check
    }
}

/// The result of each chip's check. A server that answered isn't asked again for a minute; one
/// that couldn't be reached is asked again on the next refresh (the card refreshes when the
/// network comes back, the app returns and something waiting gets through).
@Observable
final class ServerStatusModel {
    enum State: Equatable { case checking, ok, failed(String) }
    private(set) var states: [String: State] = [:]
    @ObservationIgnored private var checkedAt: [String: Date] = [:]

    var hasFailures: Bool { states.values.contains { if case .failed = $0 { true } else { false } } }

    func refresh(_ items: [StatusItem], force: Bool = false) async {
        await check(items.filter { item in
            guard item.isSetUp else { return false }
            if !force, states[item.name] == .ok, let date = checkedAt[item.name], Date().timeIntervalSince(date) < 60 { return false }
            return true
        })
    }

    /// Only the chips showing a failure.
    func recheckFailed(_ items: [StatusItem]) async {
        await check(items.filter { item in
            if item.isSetUp, case .failed = states[item.name] { true } else { false }
        })
    }

    private func check(_ due: [StatusItem]) async {
        // All at once; each chip updates when its own check ends.
        let checks = due.map { item in
            if states[item.name] == nil { states[item.name] = .checking }
            return Task {
                do {
                    try await item.check()
                    states[item.name] = .ok
                } catch {
                    guard !error.isCancellation else { return }
                    states[item.name] = .failed(error.localizedDescription)
                    AppLog.error(.servers, "\(item.name): \(error.localizedDescription)")
                }
                checkedAt[item.name] = Date()
            }
        }
        for check in checks { await check.value }
    }
}

/// The top of Settings (the Mac's Overview): one chip per server with a dot (a tap opens its connection), what's
/// waiting to sync with Sync Now (the only general one), and any startup error. Servers that
/// aren't set up are greyed, never red.
public struct SettingsStatusCard: View {
    @Environment(CommonEnvironment.self) private var environment
    @State private var model = ServerStatusModel()
    @State private var waiting: [OutboxJobKind: Int] = [:]
    /// The chip tapped: its page is shown.
    @State private var opened: String?
    @Environment(\.scenePhase) private var scenePhase
    let items: [StatusItem]

    public init(items: [StatusItem]) {
        self.items = items
    }

    public var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                if let error = environment.startupError {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
                if let problem = environment.sharedSetupProblem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                Label(headline, systemImage: headlineSymbol)
                    .font(.headline)
                    .foregroundStyle(failing.isEmpty ? .primary : Color.orange)
                    .accessibilityIdentifier("status.headline")
                ChipFlow(spacing: 6) {
                    ForEach(items) { item in chip(item) }
                }
            }
            .padding(.vertical, 4)
            if !waitingText.isEmpty {
                HStack {
                    Text("Waiting to sync: \(waitingText)").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Sync Now") { environment.syncEverything() }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("status.syncNow")
                }
            }
        }
        .navigationDestination(isPresented: Binding(get: { opened != nil }, set: { if !$0 { opened = nil } })) {
            if let item = items.first(where: { $0.name == opened }), let opens = item.opens { opens() }
        }
        // On appear, and whenever a server is set up or removed (the accounts can load after the
        // card first shows: Settings opened at launch on the Mac).
        .task(id: items.filter(\.isSetUp).map(\.name)) { await model.refresh(items) }
        // Back on a network (or a VPN like Tailscale connecting): every chip again.
        .onChange(of: environment.reachability.reconnections) { Task { await model.refresh(items, force: true) } }
        // Back in the app: the ones that failed (and any older than a minute).
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.refresh(items) } }
        }
        // While something shows as unreachable, ask it again every 20 seconds.
        .task(id: model.hasFailures) {
            while model.hasFailures, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled else { return }
                await model.recheckFailed(items)
            }
        }
        .task {
            do {
                // A demo server's writes stay on the device: not waiting for anything.
                for try await counts in environment.outbox.observeWaitingCounts() {
                    let held = counts.filter { !environment.heldKinds.contains($0.key) }
                    // Something waiting got through: its server answers again.
                    let total = { (counts: [OutboxJobKind: Int]) in counts.values.reduce(0, +) }
                    if total(held) < total(waiting) { Task { await model.recheckFailed(items) } }
                    waiting = held
                }
            } catch {}
        }
    }

    private var failing: [String] {
        items.filter { if case .failed = model.states[$0.name] { true } else { false } }.map(\.name)
    }

    private var headline: String {
        if !failing.isEmpty { return "Can't reach \(failing.formatted(.list(type: .and)))" }
        let setUp = items.filter(\.isSetUp)
        if setUp.isEmpty { return "Nothing connected yet" }
        if setUp.contains(where: { model.states[$0.name] == nil || model.states[$0.name] == .checking }) { return "Checking…" }
        return setUp.count == items.count ? "Everything is connected" : "Connected"
    }

    private var headlineSymbol: String {
        failing.isEmpty ? "checkmark" : "exclamationmark.triangle.fill"
    }

    private var waitingText: String {
        OutboxJobKind.allCases.compactMap { kind in waiting[kind].map { kind.waitingCount($0) } }.formatted(.list(type: .and))
    }

    @ViewBuilder private func chip(_ item: StatusItem) -> some View {
        if item.opens != nil {
            // Buttons, not links: links in one row all open the row's last one.
            Button { opened = item.name } label: { chipLabel(item) }
                .buttonStyle(.borderless)
                .tint(.primary)
        } else {
            chipLabel(item)
        }
    }

    private func chipLabel(_ item: StatusItem) -> some View {
        let state = model.states[item.name]
        let color: Color = switch state {
        case _ where !item.isSetUp: .secondary.opacity(0.4)
        case .ok: .green
        case .failed: .orange
        case .checking, nil: .secondary
        }
        return HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(item.name).font(.subheadline)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.fill.tertiary, in: .capsule)
        .opacity(item.isSetUp ? 1 : 0.55)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("status.\(item.name)")
        .accessibilityValue(chipValue(item, state: state))
    }

    private func chipValue(_ item: StatusItem, state: ServerStatusModel.State?) -> String {
        guard item.isSetUp else { return "not set up" }
        return switch state {
        case .ok: "connected"
        case .failed(let message): "can't reach: \(message)"
        case .checking, nil: "checking"
        }
    }
}

/// Chips that wrap onto more lines.
struct ChipFlow: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let height = rows.last.map { $0.y + $0.height } ?? 0
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrange(width: bounds.width, subviews: subviews)
        for row in rows {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: bounds.minY + row.y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
        }
    }

    private struct Row { var indices: [Int] = []; var y: CGFloat = 0; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = [Row()]
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            if !rows[rows.count - 1].indices.isEmpty, rows[rows.count - 1].width + spacing + size.width > width {
                let last = rows[rows.count - 1]
                rows.append(Row(y: last.y + last.height + spacing))
            }
            var row = rows[rows.count - 1]
            row.width += (row.indices.isEmpty ? 0 : spacing) + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
            rows[rows.count - 1] = row
        }
        return rows
    }
}

// MARK: Lookup

/// Dictionaries, Audio Sources, Popup, Hachidori and Anki: the same in every app, and shared
/// between them when sharing is on. `ankiPage`: the app's Anki page (Miru adds Card Picture).
public struct LookupSection: View {
    @Environment(CommonEnvironment.self) private var environment
    @State private var dictionaries: [DictionaryRecord] = []
    @State private var sourceCount = 0
    let wordMarksNote: String?
    let popupExtras: AnyView?

    /// `wordMarksNote`: what the marks cover in this app; `popupExtras`: the app's own rows at the
    /// end of the Popup page.
    public init(wordMarksNote: String? = nil, popupExtras: AnyView? = nil) {
        self.wordMarksNote = wordMarksNote
        self.popupExtras = popupExtras
    }

    public var body: some View {
        Section {
            NavigationLink {
                DictionariesView()
            } label: {
                SettingsRowLabel("Dictionaries", subtitle: dictionarySummary, systemImage: "character.book.closed.ja", color: .purple)
            }
            .accessibilityIdentifier("settings.dictionaries")
            NavigationLink {
                PopupSettingsPage(extras: popupExtras)
            } label: {
                SettingsRowLabel("Popup", subtitle: popupSummary,
                                 systemImage: "text.bubble.fill", color: .indigo)
            }
            .accessibilityIdentifier("settings.popup")
            NavigationLink {
                AudioSourcesView()
            } label: {
                SettingsRowLabel("Audio Sources", subtitle: sourceCount == 1 ? "1 source" : "\(sourceCount) sources",
                                 systemImage: "speaker.wave.2.fill", color: .pink)
            }
            .accessibilityIdentifier("settings.audioSources")
            NavigationLink {
                WordMarksPage(note: wordMarksNote)
            } label: {
                SettingsRowLabel("Word Marks", subtitle: wordMarksSummary, systemImage: "underline", color: .green)
            }
            .accessibilityIdentifier("settings.wordMarks")
        } header: {
            Text("Lookup")
        } footer: {
            if let footer { Text(footer) }
        }
        .task {
            do {
                for try await records in environment.dictionaries.observeDictionaries() { dictionaries = records }
            } catch {}
        }
        .onAppear {
            sourceCount = ((try? environment.lookup.audio.sources()) ?? []).filter(\.enabled).count
        }
    }

    private var wordMarksSummary: String {
        let mining = environment.mining
        _ = mining.revision
        guard mining.ankiConnected else { return "Needs Anki" }
        return mining.marksWords ? "On" : "Off"
    }

    private var dictionarySummary: String {
        let enabled = dictionaries.filter(\.enabled)
        if enabled.isEmpty { return dictionaries.isEmpty ? "None yet" : "All turned off" }
        return enabled.map { record in RecommendedDictionaries.all.first { $0.matches(record) }?.name ?? record.title }
            .joined(separator: ", ")
    }

    private var popupSummary: String? {
        let settings = environment.lookup.popupSettings
        let parts = [settings.showCompactDefinitionSummary ? "First meaning" : nil, settings.showLookupCounts ? "Lookup counts" : nil]
            .compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }


    private var footer: String? {
        let others = environment.appsSharingSetup
        guard !others.isEmpty else { return nil }
        return "Shared with \(others.formatted(.list(type: .and))). \(others.count == 1 ? "A change here shows there too." : "A change here shows in all of them.")"
    }
}

// MARK: Anki

/// Settings ▸ Anki: the AnkiConnect connection and how cards are made (`ankiPage`, the app's).
public struct AnkiSection<AnkiPage: View>: View {
    @Environment(CommonEnvironment.self) private var environment
    /// Read again each time the row shows: the deck or note type may have changed on its page.
    @State private var settings: AnkiSettings?
    let ankiPage: () -> AnkiPage

    public init(@ViewBuilder ankiPage: @escaping () -> AnkiPage) {
        self.ankiPage = ankiPage
    }

    public var body: some View {
        Section("Anki") {
            NavigationLink {
                ankiPage()
            } label: {
                SettingsRowLabel("Anki", subtitle: ankiSummary, systemImage: "rectangle.stack.fill", color: .green,
                                 dot: environment.serverAccounts[.anki]?.dotColor)
            }
            .accessibilityIdentifier("settings.anki")
            .onAppear { settings = try? environment.ankiSettings.settings() }
        }
    }

    private var ankiSummary: String {
        guard environment.serverAccounts[.anki] != nil else { return "Not set up" }
        return ["Connected", settings.map { "Deck: \($0.deck)" }, settings?.noteType].compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: Connections

/// Settings ▸ Connections: every server and account in one place. The app's own come first
/// (`servers`), then the ones every app shares: Hachidori, and (with Stats) kechimochi and iCloud.
public struct ConnectionsSection<Servers: View>: View {
    @Environment(CommonEnvironment.self) private var environment
    @State private var address: String?
    let includesStats: Bool
    let servers: () -> Servers

    /// `includesStats`: kechimochi and Sync with iCloud (not in Hiku, which has no Stats).
    public init(includesStats: Bool = true, @ViewBuilder servers: @escaping () -> Servers) {
        self.includesStats = includesStats
        self.servers = servers
    }

    public var body: some View {
        Section("Connections") {
            servers()
            NavigationLink {
                HachidoriSettingsPage()
            } label: {
                SettingsRowLabel("Hachidori", subtitle: HachidoriSettingsPage.summary(environment),
                                 systemImage: "bird.fill", color: .teal)
            }
            .accessibilityIdentifier("settings.hachidori")
            if includesStats {
                NavigationLink {
                    KechimochiPage()
                } label: {
                    SettingsRowLabel("kechimochi", subtitle: address == nil ? "Not set up" : "Connected",
                                     systemImage: "chart.bar.fill", color: .orange)
                }
                .accessibilityIdentifier("settings.kechimochi")
                StatsCloudRow()
            }
        }
        .onAppear { address = (try? environment.activity.kechimochiURL()) ?? nil }
    }
}

// MARK: Storage, Advanced, About

/// The last group: Storage (with its total), Advanced and About.
public struct SettingsFooterSection<Storage: View, Advanced: View, About: View>: View {
    let storageTotal: String?
    let storage: () -> Storage
    let advanced: () -> Advanced
    let about: () -> About

    public init(storageTotal: String?, @ViewBuilder storage: @escaping () -> Storage,
                @ViewBuilder advanced: @escaping () -> Advanced, @ViewBuilder about: @escaping () -> About) {
        self.storageTotal = storageTotal
        self.storage = storage
        self.advanced = advanced
        self.about = about
    }

    public var body: some View {
        Section {
            NavigationLink(destination: storage) {
                SettingsRowLabel("Storage", value: storageTotal, systemImage: "internaldrive.fill", color: .gray)
            }
            .accessibilityIdentifier("settings.storage")
            NavigationLink(destination: advanced) {
                SettingsRowLabel("Advanced", systemImage: "wrench.and.screwdriver.fill", color: .gray)
            }
            .accessibilityIdentifier("settings.advanced")
            NavigationLink(destination: about) {
                SettingsRowLabel("About", value: "\(CommonEnvironment.appVersion) (\(CommonEnvironment.buildNumber))",
                                 systemImage: "info", color: .blue)
            }
            .accessibilityIdentifier("settings.about")
        }
    }
}

/// Settings ▸ Advanced: the shared setup, what's waiting to sync, the app's own data,
/// Run Setup Again, and troubleshooting. `kinds`: what this app sends. `appData`: the app's own
/// sections (Yomu's Character Counts). `troubleshooting`: the app's own rows. Sync Now is on the
/// status card. `offersSetupAgain`: false in Hiku, which has no first-launch setup.
public struct AdvancedSettingsView<AppData: View, Troubleshooting: View>: View {
    @Environment(CommonEnvironment.self) private var environment
    @State private var waiting: [OutboxJobKind: Int] = [:]
    @State private var logFile: URL?
    let kinds: [OutboxJobKind]
    let extraLogs: [URL]
    let offersSetupAgain: Bool
    let appData: AppData
    let troubleshooting: Troubleshooting

    public init(kinds: [OutboxJobKind], extraLogs: [URL] = [], offersSetupAgain: Bool = true,
                @ViewBuilder appData: () -> AppData = { EmptyView() },
                @ViewBuilder troubleshooting: () -> Troubleshooting = { EmptyView() }) {
        self.kinds = kinds
        self.extraLogs = extraLogs
        self.offersSetupAgain = offersSetupAgain
        self.appData = appData()
        self.troubleshooting = troubleshooting()
    }

    public var body: some View {
        Form {
            SetupSharingSection()
            Section {
                ForEach(kinds + (environment.hachidoriSettings.enabled ? [.hachidoriLookupCount, .hachidoriWordStatus] : []), id: \.self) { kind in
                    NavigationLink {
                        OutboxView(kind: kind)
                    } label: {
                        // A demo server's: kept here, never sent (signing out discards them).
                        LabeledContent(kind.waitingTitle, value: waiting[kind].map {
                            environment.heldKinds.contains(kind) ? "\($0) kept on this device" : "\($0) waiting"
                        } ?? "None")
                    }
                    .accessibilityIdentifier("advanced.waiting.\(kind.rawValue)")
                }
            } header: {
                Text("Waiting to Sync")
            } footer: {
                Text("Saved while a server was out of reach; they send when it's back. Tap one to see or clear it.")
            }
            appData
            if offersSetupAgain {
                Section {
                    Button("Run Setup Again") { environment.setup.runAgain() }
                        .textButtonTint()
                        .accessibilityIdentifier("advanced.runSetup")
                } footer: {
                    Text("Walks through the first-launch setup. Nothing is deleted.")
                }
            }
            Section {
                troubleshooting
                if let logFile {
                    ShareLink(item: logFile) {
                        Label("Export Logs", systemImage: "square.and.arrow.up")
                    }
                    .textButtonTint()
                    .accessibilityIdentifier("advanced.exportLogs")
                }
            } header: {
                Text("Troubleshooting")
            } footer: {
                if logFile != nil {
                    // Testers attach logs to public issues: keys are blanked, titles aren't.
                    Text("Logs leave out keys and passwords, but they list the titles you've read, watched or listened to. Look through one before posting it anywhere public.")
                        .accessibilityIdentifier("advanced.exportLogs.note")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Advanced")
        .task {
            do {
                for try await counts in environment.outbox.observeWaitingCounts() { waiting = counts }
            } catch {}
        }
        .onAppear { logFile = AppLog.export(appName: CommonEnvironment.appName, extra: extraLogs) }
    }
}

/// Settings ▸ Storage's top: the app's total, a bar by kind, and a legend.
public struct StorageSummary: View {
    public struct Part: Identifiable {
        public let name: String
        public let bytes: Int64
        public let color: Color
        public var id: String { name }

        public init(_ name: String, bytes: Int64, color: Color) {
            self.name = name
            self.bytes = bytes
            self.color = color
        }
    }

    let parts: [Part]

    public init(parts: [Part]) {
        self.parts = parts
    }

    public var body: some View {
        let total = parts.reduce(0) { $0 + $1.bytes }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(CommonEnvironment.appName) on this \(Self.deviceName)").font(.headline)
                Spacer()
                Text(total.storageText).foregroundStyle(.secondary)
            }
            GeometryReader { geometry in
                HStack(spacing: 2) {
                    ForEach(parts.filter { $0.bytes > 0 }) { part in
                        part.color.frame(width: max(3, geometry.size.width * CGFloat(part.bytes) / CGFloat(max(total, 1)) - 2))
                    }
                }
                .clipShape(.capsule)
            }
            .frame(height: 8)
            HStack(spacing: 12) {
                ForEach(parts) { Text($0.name).font(.caption).foregroundStyle(.secondary) }
            }
            if let free = DownloadStorageHeader.freeSpace() {
                Text("\(free.formatted(.byteCount(style: .file))) free on this \(Self.deviceName)").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("storage.summary")
    }

    /// "iPhone", "iPad" or "Mac".
    public static var deviceName: String {
        #if os(macOS)
        "Mac"
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #endif
    }
}

public extension DictionaryLibrary {
    /// What the installed dictionaries take up.
    func totalBytes() -> Int64 {
        Int64(((try? dictionaries()) ?? []).reduce(0) { $0 + $1.bytes })
    }
}
