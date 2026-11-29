import Foundation
@testable import Miru
import Testing

/// #354: the controls (and so the options menu) stay up while a menu is open.
@MainActor @Suite struct ControlsHideTimerTests {
    /// What PlaybackView does: hide unless a menu is open by the time the delay is up.
    @MainActor final class Controls {
        var shown = true
        var menuOpen = false
        let timer = ControlsHideTimer(delay: .milliseconds(80))

        func scheduleHide() {
            timer.schedule { [unowned self] in !menuOpen } hide: { [unowned self] in shown = false }
        }

        /// PlaybackView's onChange of `optionsMenuOpen`.
        func menuChanged(_ open: Bool) {
            menuOpen = open
            if open { timer.cancel() } else { scheduleHide() }
        }
    }

    func wait(_ milliseconds: Int) async throws {
        try await Task.sleep(for: .milliseconds(milliseconds))
    }

    @Test func hidesAfterTheDelay() async throws {
        let controls = Controls()
        controls.scheduleHide()
        try await wait(30)
        #expect(controls.shown)
        try await wait(150)
        #expect(!controls.shown)
        #expect(!controls.timer.isPending)
    }

    @Test func staysUpWhileAMenuIsTracking() async throws {
        let controls = Controls()
        controls.scheduleHide()
        try await wait(40)
        controls.menuChanged(true)
        try await wait(250)
        #expect(controls.shown, "never hidden under an open menu")
        #expect(!controls.timer.isPending)
    }

    @Test func aMenuOpenedJustBeforeTheDelayEndsStillCounts() async throws {
        let controls = Controls()
        controls.scheduleHide()
        // The flag alone, as if the timer's cancel had been missed: the check at the end sees it.
        controls.menuOpen = true
        try await wait(200)
        #expect(controls.shown)
    }

    @Test func theTimerStartsAgainWhenTrackingEnds() async throws {
        let controls = Controls()
        controls.menuChanged(true)
        try await wait(150)
        #expect(controls.shown)
        controls.menuChanged(false)
        #expect(controls.timer.isPending)
        try await wait(30)
        #expect(controls.shown, "the full delay again after the menu closes")
        try await wait(200)
        #expect(!controls.shown)
    }

    #if os(macOS)
    @Test func theModelFollowsNSMenuTracking() {
        let model = PlaybackModel(session: PlaybackSession(itemId: "E1", title: "Episode 1"),
                                  environment: PlayerEnvironment.preview(), engine: FakeEngine())
        let menu = NSObject(), submenu = NSObject()
        model.menuTracking(ObjectIdentifier(menu), began: true)
        #expect(model.optionsMenuOpen)
        // A submenu's own begin and end don't close the menu it belongs to.
        model.menuTracking(ObjectIdentifier(submenu), began: true)
        model.menuTracking(ObjectIdentifier(submenu), began: false)
        #expect(model.optionsMenuOpen)
        // An end that comes twice is harmless.
        model.menuTracking(ObjectIdentifier(menu), began: false)
        model.menuTracking(ObjectIdentifier(menu), began: false)
        #expect(!model.optionsMenuOpen)
        _ = (menu, submenu)
    }

    @Test func aMenuWhoseEndNeverComesIsForgottenOnClose() {
        let model = PlaybackModel(session: PlaybackSession(itemId: "E1", title: "Episode 1"),
                                  environment: PlayerEnvironment.preview(), engine: FakeEngine())
        let menu = NSObject()
        model.menuTracking(ObjectIdentifier(menu), began: true)
        #expect(model.optionsMenuOpen)
        model.clearMenuTracking()
        #expect(!model.optionsMenuOpen)
        // A later menu is followed afresh.
        model.menuTracking(ObjectIdentifier(menu), began: true)
        model.menuTracking(ObjectIdentifier(menu), began: false)
        #expect(!model.optionsMenuOpen)
        _ = menu
    }
    #endif
}
