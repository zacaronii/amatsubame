import XCTest

/// mpv's keyboard shortcuts in the player (an iPad keyboard here; the Mac shares the
/// same list). Needs a local test video (UITEST_PLAYER_VIDEO).
final class PlayerShortcutsUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        guard let video = ProcessInfo.processInfo.environment["UITEST_PLAYER_VIDEO"] else {
            throw XCTSkip("Set TEST_RUNNER_UITEST_PLAYER_VIDEO to the 60 s test video (scripts/make-test-media.sh) to test the shortcuts.")
        }
        continueAfterFailure = false
        // Sideways: the overlay layout, where hiding the Japanese line leaves none on screen
        // (upright, the Lines strip under the picture shows them too).
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        app = XCUIApplication()
        app.launchEnvironment["UITEST_MUTE"] = "1"
        app.launchEnvironment["UITEST_PLAYER"] = "1"
        app.launchEnvironment["UITEST_PLAYER_VIDEO"] = video
        app.launchEnvironment["UITEST_JIMAKU"] = "1"
    }

    /// Keys keep reaching the player while it plays on: right away, after the controls hide on
    /// their own, after choosing subtitles, and after the Lines list has moved on (upright, the
    /// layout the options tests use; an iPad's keyboard lost them there).
    func testKeysStillReachThePlayerLaterOn() throws {
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        XCTAssertTrue(player.waitForExistence(timeout: 10))
        let playing = NSPredicate { _, _ in (self.player.value as? String ?? "").contains(" s, playing") }
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: playing, evaluatedWith: nil)], timeout: 15), .completed)
        press("]")
        expectOSD("Speed 1.10")
        // The controls hide on their own while playing.
        sleep(6)
        press("[")
        expectOSD("Speed 1.00")
        // Choosing subtitles (a sheet), then a key right away and again later.
        let find = app.buttons["player.noSubtitles"]
        for _ in 0..<3 where !(find.waitForExistence(timeout: 3) && find.isHittable) { player.tap() }
        find.tap()
        let file = app.buttons.matching(identifier: "subtitles.file").firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 10))
        file.tap()
        XCTAssertTrue(file.waitForNonExistence(timeout: 10), "the sheet closed")
        press("]")
        expectOSD("Speed 1.10")
        sleep(6)
        press("[")
        expectOSD("Speed 1.00")
    }

    /// Typing in a search over the player goes into its field, never to the player's keys; once
    /// it's closed the keys reach the player again.
    func testTypingInASearchIsntTakenAsShortcuts() throws {
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        XCTAssertTrue(player.waitForExistence(timeout: 10))
        let playing = NSPredicate { _, _ in (self.player.value as? String ?? "").contains(" s, playing") }
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: playing, evaluatedWith: nil)], timeout: 15), .completed)
        // The player has the keys (a plain one answers) before ⌘F, a key command.
        press("]")
        expectOSD("Speed 1.10")
        press("f", .command)
        let field = app.searchFields.firstMatch
        if !field.waitForExistence(timeout: 3) { press("f", .command) }
        XCTAssertTrue(field.waitForExistence(timeout: 5), "⌘F opens the search")
        field.tap()
        // ] [ m l are all player keys (speed, mute, loop).
        field.typeText("]m[l")
        XCTAssertEqual(field.value as? String, "]m[l", "the letters went into the field")
        XCTAssertFalse(osd.exists && osd.label.hasPrefix("Speed"), "and none of them changed the speed")
        // Closed with Done (iPad). An iPhone shows the field at the bottom with ✕ beside it and no
        // Done: ✕ ends the search, then the sheet is pulled down.
        let done = app.buttons["Done"].firstMatch
        if !done.waitForExistence(timeout: 2) {
            let frame = field.frame
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.maxX + 30, dy: frame.midY)).tap()
            sleep(1)
        }
        if done.waitForExistence(timeout: 2) {
            done.tap()
        } else {
            for _ in 0..<2 where field.exists {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1))
                    .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)))
            }
        }
        XCTAssertTrue(field.waitForNonExistence(timeout: 5), "the search closed")
        sleep(1)
        press("[")
        expectOSD("Speed 1.00")
    }

    private var player: XCUIElement { app.descendants(matching: .any)["player.video"].firstMatch }
    private var osd: XCUIElement { app.staticTexts["player.osd"] }

    private func press(_ key: String, _ modifiers: XCUIElement.KeyModifierFlags = []) {
        player.typeKey(key, modifierFlags: modifiers)
    }

    private func expectOSD(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        var seen: [String] = []
        nonisolated(unsafe) let message = osd
        let shown = NSPredicate { _, _ in
            // One snapshot: the message can go between checking it's there and reading it.
            let label = MainActor.assumeIsolated { (try? message.snapshot())?.label ?? "" }
            if !label.isEmpty, seen.last != label { seen.append(label) }
            return label.hasPrefix(text)
        }
        let result = XCTWaiter().wait(for: [expectation(for: shown, evaluatedWith: nil)], timeout: 3)
        XCTAssertEqual(result, .completed, "expected \"\(text)\", saw \(seen), keys \(app.staticTexts["player.debugKeys"].label)", file: file, line: line)
    }

    func testMpvShortcuts() {
        app.launch()
        XCTAssertTrue(player.waitForExistence(timeout: 10))
        // Japanese lines from the canned Jimaku answer, for the subtitle keys.
        let find = app.buttons["player.noSubtitles"]
        // It's in the controls, which hide a few seconds after the video starts.
        for _ in 0..<3 where !(find.waitForExistence(timeout: 3) && find.isHittable) { player.tap() }
        find.tap()
        let file = app.buttons.matching(identifier: "subtitles.file").firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 10))
        file.tap()
        let line = app.descendants(matching: .any).matching(identifier: "subtitle.line").firstMatch
        XCTAssertTrue(line.waitForExistence(timeout: 10))
        sleep(1)

        press("]")
        expectOSD("Speed 1.10×")
        // (Shifted keys like { are left to the unit tests: the simulator's typeKey drops Shift
        // now and then.)
        press("[")
        expectOSD("Speed 1.00×")
        press("]")
        expectOSD("Speed 1.10×")
        // (Backspace for normal speed: the simulator never sends it to the app; checked on the Mac.)
        press("[")
        expectOSD("Speed 1.00×")

        press("l")
        expectOSD("Loop start")
        sleep(1)
        press("l")
        expectOSD("Looping")
        press("l")
        expectOSD("Loop off")

        press("m")
        expectOSD("Muted")
        press("m")
        expectOSD("Sound on")
        press("0")
        expectOSD("Volume")

        press("x")
        expectOSD("Subtitle timing +0.1 s")
        press("z")
        expectOSD("Subtitle timing +0.0 s")
        press("v")
        expectOSD("Japanese subtitles hidden")
        XCTAssertTrue(line.waitForNonExistence(timeout: 3), "the lines hide")
        press("v")
        expectOSD("Japanese subtitles shown")
        XCTAssertTrue(line.waitForExistence(timeout: 3))
        press("j")
        expectOSD("Only one Japanese subtitle track")
        press("#")
        expectOSD("Only one audio track")

        press("i")
        XCTAssertTrue(app.descendants(matching: .any)["player.streamInfo"].waitForExistence(timeout: 3), "stream info shows")
        press("i")

        // ? is Shift-/; a dropped Shift types /, which does nothing, so try again.
        let sheet = app.buttons["shortcuts.done"]
        for _ in 0..<3 where !sheet.exists {
            press("/", .shift)
            _ = sheet.waitForExistence(timeout: 2)
        }
        XCTAssertTrue(sheet.exists, "the cheat sheet opens; keys \(app.staticTexts["player.debugKeys"].label)")
        XCTAssertTrue(app.descendants(matching: .any)["shortcut.playPause"].exists, "it lists the shortcuts")
        // (Esc and Backspace never reach the app from the simulator's typeKey; they're checked
        // on the Mac with real key presses.)
        sheet.tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 3))

        press("a")
        let popup = app.descendants(matching: .any)["player.lookup"]
        XCTAssertTrue(popup.waitForExistence(timeout: 5), "A looks up the line")
        player.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.2)).tap()
        XCTAssertTrue(popup.waitForNonExistence(timeout: 3))

        press("q")
        XCTAssertTrue(player.waitForNonExistence(timeout: 5), "Q closes the video")
    }

    func testCheatSheetInSettings() {
        app.launchEnvironment["UITEST_PLAYER_VIDEO"] = nil
        // Settings, not the player: upright (sideways the row sat below the fold, and a swipe
        // from the middle landed on the status chips instead of scrolling the list).
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        app.tabBars.buttons["Settings"].firstMatch.tap()
        // A list builds rows as they scroll into view.
        let row = app.descendants(matching: .any)["settings.shortcuts"].firstMatch
        XCTAssertTrue(app.staticTexts["Watching"].firstMatch.waitForExistence(timeout: 10))
        for _ in 0..<6 where !(row.exists && row.isHittable) { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(row.exists && row.isHittable, "Keyboard Shortcuts in Settings")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["shortcut.fullScreen"].exists == false, "no full screen on iPhone and iPad")
        XCTAssertTrue(app.descendants(matching: .any)["shortcut.playPause"].waitForExistence(timeout: 5))
    }
}
