import XCTest

/// Remove from Continue Watching, in memory against a stand-in Jellyfin
/// (`UITEST_CONTINUE_WATCHING`): a long episode with a resume point and a two-minute clip.
final class ContinueWatchingUITests: XCTestCase {
    func testRemoveWithUndoThenForGood() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["UITEST_MUTE"] = "1"
        app.launchEnvironment["UITEST_PLAYER"] = "1"
        app.launchEnvironment["UITEST_CONTINUE_WATCHING"] = "1"
        app.launch()
        XCUIDevice.shared.orientation = .portrait
        let long = app.buttons["continue.uitest-long"]
        let short = app.buttons["continue.uitest-short"]
        XCTAssertTrue(long.waitForExistence(timeout: 15), "the long episode is in Continue Watching")
        XCTAssertTrue(short.exists, "and the short clip")
        let remove = app.buttons["Remove from Continue Watching"]

        // Too short to remove safely (Jellyfin would mark it played): not offered.
        short.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Mark as Watched"].waitForExistence(timeout: 5), "the clip's menu")
        XCTAssertFalse(remove.exists, "no Remove for a video under five minutes")
        attach(app, "menu-short")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
        XCTAssertTrue(app.buttons["Mark as Watched"].waitForNonExistence(timeout: 5))

        // Removed, then Undo brings it back.
        long.press(forDuration: 1.2)
        XCTAssertTrue(remove.waitForExistence(timeout: 5), "offered for the long episode")
        attach(app, "menu-long")
        remove.tap()
        let bar = app.descendants(matching: .any)["continue.removed"]
        XCTAssertTrue(bar.waitForExistence(timeout: 5), "the Undo bar")
        XCTAssertTrue(long.waitForNonExistence(timeout: 5), "the tile goes at once")
        XCTAssertTrue(short.exists, "the other stays")
        attach(app, "undo-bar")
        app.buttons["continue.undo"].tap()
        XCTAssertTrue(long.waitForExistence(timeout: 5), "Undo brings it back")
        XCTAssertTrue(bar.waitForNonExistence(timeout: 5))

        // Removed for good: the bar goes once its window closes, the stop is sent (the stand-in
        // drops the episode from its list), and the reload that follows doesn't bring it back.
        long.press(forDuration: 1.2)
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.tap()
        XCTAssertTrue(bar.waitForExistence(timeout: 5))
        XCTAssertTrue(bar.waitForNonExistence(timeout: 15), "the Undo window closes")
        sleep(2)
        XCTAssertFalse(long.exists, "still gone after the reload")
        XCTAssertTrue(short.exists)
        attach(app, "removed")
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
