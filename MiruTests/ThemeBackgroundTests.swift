import Core
import Foundation
@testable import Miru
import Testing

/// The opening behind a show's page: off unless chosen, and never where it would cost data,
/// battery or comfort, or while the page isn't what's on screen.
@MainActor @Suite struct ThemeBackgroundTests {
    func conditions(_ setting: PlayerSettings.ThemeBackground) -> ThemeBackgroundRule.Conditions {
        .init(setting: setting, hasTheme: true, isExpensiveNetwork: false, isLowPower: false, reducesMotion: false, isShowing: true)
    }

    @Test func isOffUntilChosen() throws {
        #expect(PlayerSettings().themeBackground == .off)
        let database = try AppDatabase.inMemory()
        #expect(PlayerSettings.load(database).themeBackground == .off)
        var settings = PlayerSettings.load(database)
        settings.themeBackground = .withSound
        try settings.save(database)
        #expect(PlayerSettings.load(database).themeBackground == .withSound)
        #expect(ThemeBackgroundRule.playsMuted(conditions(.off)) == nil)
    }

    @Test func playsMutedOrWithSoundAsChosen() {
        #expect(ThemeBackgroundRule.playsMuted(conditions(.muted)) == true)
        #expect(ThemeBackgroundRule.playsMuted(conditions(.withSound)) == false)
    }

    @Test func neverWhenItWouldCostOrIsntSeen() {
        for setting in [PlayerSettings.ThemeBackground.muted, .withSound] {
            var c = conditions(setting)
            c.hasTheme = false
            #expect(ThemeBackgroundRule.playsMuted(c) == nil)
            c = conditions(setting); c.isExpensiveNetwork = true
            #expect(ThemeBackgroundRule.playsMuted(c) == nil)
            c = conditions(setting); c.isLowPower = true
            #expect(ThemeBackgroundRule.playsMuted(c) == nil)
            c = conditions(setting); c.reducesMotion = true
            #expect(ThemeBackgroundRule.playsMuted(c) == nil)
            c = conditions(setting); c.isShowing = false
            #expect(ThemeBackgroundRule.playsMuted(c) == nil)
        }
    }
}
