import Core
import JellyfinKit
import PlayerKit
import SwiftUI

/// When a show's opening plays behind the top of its page (Settings ▸ Playback ▸ Theme Video
/// Background). Never on a costly or limited connection, in Low Power Mode or with Reduce
/// Motion, and only while the page is what's on screen.
enum ThemeBackgroundRule {
    struct Conditions: Equatable {
        var setting: PlayerSettings.ThemeBackground
        var hasTheme: Bool
        /// Cellular, a personal hotspot, or Low Data Mode (`Reachability.isExpensive`).
        var isExpensiveNetwork: Bool
        var isLowPower: Bool
        var reducesMotion: Bool
        /// The app is in front and the page isn't covered (by the player, for one).
        var isShowing: Bool
    }

    /// Nil: nothing plays. Otherwise whether it plays muted.
    static func playsMuted(_ c: Conditions) -> Bool? {
        guard c.setting != .off, c.hasTheme, !c.isExpensiveNetwork, !c.isLowPower, !c.reducesMotion, c.isShowing else { return nil }
        return c.setting == .muted
    }
}

/// The opening, looping and cropped to fill, fading into the page below it. It shows only
/// once mpv has a picture, so a slow or failed load just leaves the page as it was.
struct ThemeBackgroundView: View {
    @Environment(PlayerEnvironment.self) private var environment
    let theme: JellyfinItem
    let muted: Bool
    @State private var controller: MPVController?

    var body: some View {
        ZStack {
            if let controller {
                MPVVideoView(controller: controller, fills: true)
                    .opacity(controller.hasStarted && controller.lastError == nil ? 1 : 0)
                    .animation(.easeIn(duration: 0.6), value: controller.hasStarted)
                // Veiled in the page's own colour, so the title and buttons stay easy to read.
                Rectangle().fill(.background.opacity(0.5))
            }
        }
        .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.4),
                                     .init(color: .clear, location: 0.85)], startPoint: .top, endPoint: .bottom))
        .allowsHitTesting(false)
        // Decoration, so not read out; UI tests find it by its id and see whether it plays.
        .accessibilityElement()
        .accessibilityIdentifier("series.themeBackground")
        .accessibilityValue(controller?.hasStarted == true ? "playing" : "loading")
        .accessibilityHidden(!Self.isUITest)
        .onAppear(perform: start)
        .onDisappear(perform: stop)
        .onChange(of: theme.id) { stop(); start() }
        .onChange(of: muted) { _, muted in controller?.setAudioEnabled(!muted) }
    }

    private func start() {
        guard controller == nil, let client = environment.jellyfinClient() else { return }
        let player = MPVController()
        player.setAudioEnabled(!muted)
        player.setLoopsFile(true)
        if let standIn = Self.standInVideo {
            player.load(standIn)
        } else {
            // A theme video is its own media source.
            player.load(client.streamURL(itemId: theme.id, mediaSourceId: theme.mediaSources?.first?.id ?? theme.id),
                        headers: client.playbackHeaders)
        }
        player.setPaused(false)
        controller = player
    }

    /// UI tests (`UITEST_THEMES`): the stand-in server has no files, so the local test video
    /// plays instead (`UITEST_THEME_VIDEO`, from scripts/make-test-media.sh), or nothing.
    private static var standInVideo: String? {
        #if DEBUG
        isUITest ? ProcessInfo.processInfo.environment["UITEST_THEME_VIDEO"] ?? "/missing-test-video.mp4" : nil
        #else
        nil
        #endif
    }

    private static var isUITest: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["UITEST_THEMES"] != nil
        #else
        false
        #endif
    }

    private func stop() {
        controller?.shutdown()
        controller = nil
    }
}

/// Whether the system is in Low Power Mode, kept up to date.
@MainActor @Observable
final class LowPowerMode {
    static let shared = LowPowerMode()
    private(set) var isOn = ProcessInfo.processInfo.isLowPowerModeEnabled
    @ObservationIgnored private var observer: (any NSObjectProtocol)?

    private init() {
        observer = NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { LowPowerMode.shared.isOn = ProcessInfo.processInfo.isLowPowerModeEnabled }
        }
    }
}
