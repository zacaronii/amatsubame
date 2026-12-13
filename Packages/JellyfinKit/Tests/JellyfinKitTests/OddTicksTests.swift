import Foundation
import JellyfinKit
import Testing

/// The player's odd time (NaN, infinite, huge) doesn't stop the app as Jellyfin ticks.
@Suite struct OddTicksTests {
    @Test func ticksOfOddNumbers() {
        #expect(JellyfinTicks.ticks(.nan) == 0)
        #expect(JellyfinTicks.ticks(.infinity) == 0)
        #expect(JellyfinTicks.ticks(-3) == 0)
        #expect(JellyfinTicks.ticks(1e300) > 0)
        #expect(JellyfinTicks.ticks(1.5) == 15_000_000)
    }
}
