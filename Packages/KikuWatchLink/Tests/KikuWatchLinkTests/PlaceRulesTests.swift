import Foundation
@testable import KikuWatchLink
import Testing

@Suite struct PlaceRulesTests {
    let loaded = Date(timeIntervalSince1970: 1_800_000_000)

    /// Paused and closed, nothing moved: the old place isn't saved again (stamped now, it would
    /// win over what the watch or the web player saved meanwhile).
    @Test func closingSavesOnlyAMovedPlace() {
        #expect(!PlaceRules.savesOnClose(position: 600, saved: 600))
        #expect(!PlaceRules.savesOnClose(position: 600.2, saved: 600))
        #expect(PlaceRules.savesOnClose(position: 640, saved: 600), "played on")
        #expect(PlaceRules.savesOnClose(position: 300, saved: 600), "a seek back")
        #expect(!PlaceRules.savesOnClose(position: 0, saved: nil), "never loaded (the audio couldn't be found)")
    }

    @Test func resumingTakesANewerPlaceFromElsewhere() {
        let watch = PlaceRules.Place(position: 900, updatedAt: loaded.addingTimeInterval(600))
        let web = PlaceRules.Place(position: 1200, updatedAt: loaded.addingTimeInterval(1200))
        let older = PlaceRules.Place(position: 100, updatedAt: loaded.addingTimeInterval(-60))
        #expect(PlaceRules.newerPlace(than: 600, savedAt: loaded, in: [watch, older]) == 900)
        #expect(PlaceRules.newerPlace(than: 600, savedAt: loaded, in: [watch, web, older]) == 1200, "the newest")
        #expect(PlaceRules.newerPlace(than: 600, savedAt: loaded, in: [older]) == nil, "nothing newer")
        #expect(PlaceRules.newerPlace(than: 600, savedAt: loaded, in: [PlaceRules.Place(position: 600.5, updatedAt: loaded.addingTimeInterval(60))]) == nil,
                "this player's own place")
        #expect(PlaceRules.newerPlace(than: 600, savedAt: loaded, in: [PlaceRules.Place(position: 900, updatedAt: loaded.addingTimeInterval(0.5))]) == nil,
                "saved with this player's own save")
    }
}
