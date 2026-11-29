#if os(macOS)
import AppKit
import Foundation
@testable import Miru
import PlayerKit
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

    @Test func audioWithSeveralTracksAndChapters() throws {
        let engine = FakeEngine()
        engine.tracks = [PlayerTrack(id: 1, type: "audio", language: "jpn", isSelected: true),
                         PlayerTrack(id: 2, type: "audio", language: "eng")]
        engine.fileChapters = [(start: 0, title: "Opening"), (start: 90, title: "Part A")]
        let model = PlaybackModel(session: PlaybackSession(itemId: "E1", title: "Episode 1"),
                                  environment: PlayerEnvironment.preview(), engine: engine)
        let menu = NativeOptionsMenu.make(model)
        #expect(menu.items.map(\.title).prefix(2) == ["Speed", "Audio"])
        #expect(menu.item(withTitle: "Previous Chapter") != nil && menu.item(withTitle: "Next Chapter") != nil)
        let audio = try #require(menu.item(withTitle: "Audio")?.submenu)
        #expect(audio.items.count == 2)
        #expect(audio.items.filter { $0.state == .on }.count == 1)
        audio.performActionForItem(at: 1)
        #expect(model.osd?.hasPrefix("Audio") == true)
    }

    /// Playback ended or the window closed while the menu was still open: a choice does nothing.
    @Test func aChoiceAfterThePlayerClosedDoesNothing() throws {
        let model = model()
        let menu = NativeOptionsMenu.make(model)
        model.close()
        let speeds = try #require(menu.items.first?.submenu)
        speeds.performActionForItem(at: try #require(speeds.items.firstIndex { $0.title == "1.5×" }))
        #expect(model.engine.speed == 1)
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
