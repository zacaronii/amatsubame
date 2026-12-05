import XCTest

/// A show's openings and endings (`UITEST_THEMES`: a stand-in Jellyfin whose show has OP1,
/// OP2 and ED1, and whose first season adds an ED2 of its own).
final class ThemeVideosUITests: XCTestCase {
    func testTheSeriesPageListsTheSeasonsThemesFirst() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["UITEST_MUTE"] = "1"
        app.launchEnvironment["UITEST_PLAYER"] = "1"
        app.launchEnvironment["UITEST_THEMES"] = "1"
        app.launch()
        XCUIDevice.shared.orientation = .portrait

        let row = app.descendants(matching: .any)["series.themes"]
        XCTAssertTrue(row.waitForExistence(timeout: 15), "the show's page has Openings & Endings")
        row.swipeUp()
        XCTAssertTrue(app.staticTexts["Openings & Endings"].exists)
        let labels = ["uitest-s1-ed", "uitest-op1", "uitest-op2", "uitest-ed1"].map { app.buttons["theme.\($0)"] }
        for button in labels { XCTAssertTrue(button.waitForExistence(timeout: 5)) }
        // The season's own first, then the show's: openings, then endings.
        let xs = labels.map { $0.frame.minX }
        XCTAssertEqual(xs, xs.sorted(), "season ED2, then OP1, OP2, ED1")
        XCTAssertEqual(labels[0].label, "Ending 2", "read out by its full name")
        attach(app, "season-1")

        // Another season: only the show's own.
        app.buttons["Season 2"].firstMatch.tap()
        XCTAssertTrue(labels[0].waitForNonExistence(timeout: 5), "season 1's ending goes")
        XCTAssertTrue(labels[1].exists && labels[3].exists)
        attach(app, "season-2")
    }

    /// Off until chosen; once Muted is picked in Settings ▸ Playback, the opening plays behind
    /// the top of the show's page, and stops when it's Off again. Whether it plays is checked
    /// with the local test video (`TEST_RUNNER_UITEST_PLAYER_VIDEO`, scripts/make-test-media.sh).
    func testTheOpeningPlaysBehindThePageOnceChosen() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let video = ProcessInfo.processInfo.environment["UITEST_PLAYER_VIDEO"]  // the same test video, under its own name
        if let video { app.launchEnvironment["UITEST_THEME_VIDEO"] = video }
        app.launchEnvironment["UITEST_MUTE"] = "1"
        app.launchEnvironment["UITEST_PLAYER"] = "1"
        app.launchEnvironment["UITEST_THEMES"] = "1"
        app.launch()
        XCUIDevice.shared.orientation = .portrait

        let background = app.descendants(matching: .any)["series.themeBackground"]
        XCTAssertTrue(app.descendants(matching: .any)["series.themes"].waitForExistence(timeout: 15))
        XCTAssertFalse(background.exists, "off by default")

        choose("Muted", in: app)
        XCTAssertTrue(background.waitForExistence(timeout: 10), "the opening is behind the page")
        if video != nil {
            let playing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'playing'"), object: background)
            XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 20), .completed, "and plays")
        }
        attach(app, "background-muted")

        choose("Off", in: app)
        XCTAssertTrue(background.waitForNonExistence(timeout: 5), "gone once Off")
    }

    /// Settings ▸ Playback ▸ Theme Video Background, then back to the show's page.
    private func choose(_ option: String, in app: XCUIApplication) {
        app.tabBars.buttons["Settings"].firstMatch.tap()
        let playback = app.descendants(matching: .any)["settings.playback"]
        XCTAssertTrue(playback.waitForExistence(timeout: 5))
        playback.tap()
        let picker = app.descendants(matching: .any)["settings.themeBackground"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        picker.tap()
        let item = app.buttons[option].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.tap()
        app.navigationBars.buttons.firstMatch.tap()
        app.tabBars.buttons.element(boundBy: 0).tap()
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
