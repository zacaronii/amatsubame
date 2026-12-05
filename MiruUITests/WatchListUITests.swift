import XCTest

/// The watch list (Jellyfin's Likes), in memory against a stand-in Jellyfin (`UITEST_WATCH_LIST`):
/// "Other Show" is already on it as if another app added it, and "Hidden Show" is on it but in a
/// library hidden in Miru. Adds from a show's page and from a poster's menu, and a removal made
/// offline that waits in the outbox until the connection is back.
final class WatchListUITests: XCTestCase {
    private var app: XCUIApplication!
    private let offlineFlag = FileManager.default.temporaryDirectory.appending(path: "miru-watchlist-offline-\(UUID().uuidString)").path

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: offlineFlag)
        super.tearDown()
    }

    private var row: XCUIElement { app.descendants(matching: .any)["watchList.row"].firstMatch }
    private func entry(_ name: String) -> XCUIElement { app.buttons["watchList.\(name)"].firstMatch }

    /// Back on Watch, scrolled to the row (a pull to refresh asks Jellyfin again).
    private func showRow(refresh: Bool = false) {
        app.tabBars.buttons["Watch"].tap()
        let back = app.navigationBars.buttons.firstMatch
        for _ in 0..<3 where !app.navigationBars["Watch"].exists && back.exists { back.tap() }
        if refresh {
            app.scrollViews.firstMatch.swipeDown(velocity: .fast)
            sleep(2)
        }
    }

    func testAddFromThePageAndAMenuAndRemoveOffline() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["UITEST_MUTE"] = "1"
        app.launchEnvironment["UITEST_PLAYER"] = "1"
        app.launchEnvironment["UITEST_WATCH_LIST"] = "1"
        app.launchEnvironment["UITEST_OFFLINE_FLAG"] = offlineFlag
        app.launch()
        XCUIDevice.shared.orientation = .portrait

        // What another app added is listed; what's in a hidden library isn't.
        XCTAssertTrue(row.waitForExistence(timeout: 15), "the Watch List row")
        XCTAssertTrue(entry("Other Show").exists, "added by another app")
        XCTAssertFalse(entry("Hidden Show").exists, "its library is hidden in Miru")
        attach("row-first")

        // From the show's page.
        let show = app.buttons["home.series.Watch Show"].firstMatch
        for _ in 0..<4 where !show.isHittable { app.swipeUp() }
        show.tap()
        let button = app.buttons["series.watchList"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10), "the page's Watch List button")
        XCTAssertEqual(button.value as? String, "off")
        button.tap()
        XCTAssertEqual(button.value as? String, "on", "on at once")
        attach("page-on")
        showRow()
        XCTAssertTrue(entry("Watch Show").waitForExistence(timeout: 5), "in the row")
        XCTAssertLessThan(entry("Watch Show").frame.minX, entry("Other Show").frame.minX, "added here: first")

        // From a poster's menu.
        let film = app.buttons["home.series.Watch Film"].firstMatch
        for _ in 0..<4 where !film.isHittable { app.swipeUp() }
        film.press(forDuration: 1.2)
        let add = app.buttons["Add to Watch List"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 5), "the poster's menu")
        attach("menu-add")
        add.tap()
        for _ in 0..<4 where !row.isHittable { app.swipeDown() }
        XCTAssertTrue(entry("Watch Film").waitForExistence(timeout: 5))

        // Jellyfin has both: a refresh a moment later keeps them.
        sleep(2)
        showRow(refresh: true)
        XCTAssertTrue(entry("Watch Show").waitForExistence(timeout: 5) && entry("Watch Film").exists, "Jellyfin took both")
        attach("row-added")

        // Offline: removed at once, and waiting to sync.
        FileManager.default.createFile(atPath: offlineFlag, contents: Data())
        entry("Watch Film").press(forDuration: 1.2)
        let remove = app.buttons["Remove from Watch List"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.tap()
        XCTAssertTrue(entry("Watch Film").waitForNonExistence(timeout: 5), "gone at once, offline")
        showRow(refresh: true)
        XCTAssertFalse(entry("Watch Film").exists, "a refresh (that fails offline) doesn't bring it back")

        app.tabBars.buttons["Settings"].tap()
        let advanced = app.buttons["settings.advanced"].firstMatch
        for _ in 0..<8 where !advanced.waitForExistence(timeout: 2) || !advanced.isHittable { app.swipeUp() }
        advanced.tap()
        let waiting = app.buttons["advanced.waiting.jellyfinWatchList"].firstMatch
        XCTAssertTrue(waiting.waitForExistence(timeout: 5))
        XCTAssertTrue(waiting.label.hasSuffix("1 waiting"), "the removal waits: \(waiting.label)")
        attach("waiting")

        // Back online: Sync Now sends it, and Jellyfin's list no longer has it.
        try FileManager.default.removeItem(atPath: offlineFlag)
        waiting.tap()
        let syncNow = app.buttons["Sync Now"].firstMatch
        XCTAssertTrue(syncNow.waitForExistence(timeout: 5))
        syncNow.tap()
        sleep(3)
        showRow(refresh: true)
        XCTAssertTrue(entry("Watch Show").waitForExistence(timeout: 5))
        XCTAssertFalse(entry("Watch Film").exists, "removed on Jellyfin too")
        attach("row-after-sync")
    }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
