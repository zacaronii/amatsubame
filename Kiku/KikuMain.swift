import AppCommon
import AppIntents
import KikuIntents
import SwiftUI
#if os(iOS)
import BackgroundTasks
#endif

@main
struct KikuApp: App {
    static let outboxRefreshTask = "com.amatsubame.kiku.outbox"

    @State private var environment: KikuEnvironment
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let environment = KikuEnvironment.live()
        _environment = State(initialValue: environment)
        // For "Mark in Kiku" and "Resume in Kiku" (the Action Button, Siri, the widgets and
        // Control Center), which run here.
        KikuControls.shared.resume = { [weak environment] in await environment?.resumeListening() }
        KikuControls.shared.mark = { [weak environment] in environment?.mark(.shortcut)?.time }
        // For CarPlay, which can launch the app without a phone window.
        KikuEnvironment.current = environment
        #if os(iOS)
        // Here rather than in start(): the watch can wake Kiku with no window either.
        environment.watch.start()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            root
                // Kiku orange; the Info.plist accent alone isn't applied.
                .tint(Color("AccentColor"))
                .environment(environment)
                .environment(environment.common)
                .task { await environment.start() }
                .task { await environment.renewDemo() }
                .onChange(of: environment.common.reachability.reconnections) { environment.retryConnections() }
        }
        .commands { KikuMenus(environment: environment) }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                environment.common.syncNow(retryWaiting: true)
                environment.retryConnections()
                Task { await environment.renewDemo() }
                Task { await environment.renewAudiobookshelfSignIn() }
            case .background:
                scheduleOutboxRefresh()
                environment.common.statsSync.send()
            default: break
            }
        }
        #if os(iOS)
        .backgroundTask(.appRefresh(Self.outboxRefreshTask)) {
            await environment.common.worker.drain()
            await scheduleOutboxRefresh()
        }
        // iOS relaunches the app when background episode downloads finish.
        .backgroundTask(.urlSession(EpisodeDownloader.sessionIdentifier)) {
            await environment.downloader.handleBackgroundEvents()
        }
        #endif
        #if os(macOS)
        // ⌘, : Settings in its own window, its pages in a sidebar. A window rather than a
        // Settings scene, whose toolbar puts a page's back button under its title.
        Window("Settings", id: MacSettingsWindow.sceneID) {
            MacSettingsView()
                .tint(Color("AccentColor"))
                .environment(environment)
                .environment(environment.common)
        }
        .defaultSize(width: 860, height: 640)
        .windowResizability(.contentMinSize)
        .commands {
            MacSettingsCommands()
            AboutCommands()
        }
        #endif
    }

    @ViewBuilder private var root: some View {
        #if DEBUG
        // UI tests' screenshots of the lookup popup's glass (PopupGlassGallery).
        if let gallery = PopupGlassGallery.fromEnvironment() {
            gallery
        } else {
            KikuRootView()
        }
        #else
        KikuRootView()
        #endif
    }

    /// Asks iOS to wake the app later to send anything still queued.
    private func scheduleOutboxRefresh() {
        #if os(iOS)
        let request = BGAppRefreshTaskRequest(identifier: Self.outboxRefreshTask)
        request.earliestBeginDate = .now.addingTimeInterval(15 * 60)
        try? BGTaskScheduler.shared.submit(request)
        #endif
    }
}

/// Menu bar: tab shortcuts.
struct KikuMenus: Commands {
    let environment: KikuEnvironment

    /// ⌘1… for each tab; on the Mac, Settings is ⌘, instead.
    static var shortcutTabs: [KikuTab] {
        #if os(macOS)
        KikuTab.allCases.filter { $0 != .settings }
        #else
        KikuTab.allCases
        #endif
    }

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            RefreshCommand()
            Divider()
            ForEach(Array(Self.shortcutTabs.enumerated()), id: \.offset) { index, tab in
                Button(tab.title) { environment.selectedTab = tab }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
            }
        }
    }
}
