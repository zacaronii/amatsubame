#if os(macOS)
import AppKit
import Foundation
@testable import Miru
import Testing

/// #354: the Mac's options menu is a native menu built as it opens.
@MainActor @Suite struct NativeOptionsMenuTests {
    func model() -> PlaybackModel {
        PlaybackModel(session: PlaybackSession(itemId: "E1", title: "Episode 1"),
                      environment: PlayerEnvironment.preview(), engine: FakeEngine())
    }

    @Test func showsTheOptionsWithTheCurrentChoicesTicked() throws {
        let menu = NativeOptionsMenu.make(model())
        let titles = menu.items.map(\.title)
        #expect(titles.first == "Speed")
        #expect(titles.contains("Subtitles") && titles.contains("Sleep Timer"))
        #expect(titles.suffix(2) == ["Condensed", "Pause After Each Line"])
        // Nothing to choose a track or quality from without a stream.
        #expect(!titles.contains("Audio") && !titles.contains("Quality"))

        let speeds = try #require(menu.items.first?.submenu)
        #expect(speeds.items.count == PlaybackModel.speeds.count)
        #expect(speeds.items.filter { $0.state == .on }.map(\.title) == ["Normal"])

        let look = try #require(menu.item(withTitle: "Subtitles")?.submenu)
        #expect(look.items.map(\.title) == ["Size", "Position", "Hide Until Tapped", "Pause Under the Pointer"])
        #expect(look.items[0].submenu?.items.filter { $0.state == .on }.map(\.title) == ["Medium"])
    }

    @Test func condensedNeedsSubtitles() throws {
        let menu = NativeOptionsMenu.make(model())
        #expect(try #require(menu.item(withTitle: "Condensed")).isEnabled == false)
        #expect(try #require(menu.item(withTitle: "Pause After Each Line")).isEnabled)
    }

    @Test func choosingASpeedCallsTheModel() throws {
        let model = model()
        let menu = NativeOptionsMenu.make(model)
        let item = try #require(menu.items.first?.submenu?.item(withTitle: "1.5×"))
        menu.items.first?.submenu?.performActionForItem(at: menu.items.first!.submenu!.index(of: item))
        #expect(model.engine.speed == 1.5)
    }
}
#endif
