import XCTest

/// Audiobookshelf refused the sign-in Kiku kept (`UITEST_KIKU_SESSION_EXPIRED`: the account is
/// saved, its tokens are gone): Listen says so and signs in again in place, with the server and
/// user already filled in.
final class SessionExpiredUITests: XCTestCase {
    func testListenOffersSigningInAgain() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["UITEST_KIKU"] = "1"
        app.launchEnvironment["UITEST_KIKU_SESSION_EXPIRED"] = "1"
        app.launch()
        XCUIDevice.shared.orientation = .portrait

        let banner = app.descendants(matching: .any)["listen.sessionExpired"]
        XCTAssertTrue(banner.waitForExistence(timeout: 15), "Listen says the sign-in expired")
        XCTAssertFalse(app.buttons["listen.openSettings"].exists, "the account is still there, not a newcomer's empty tab")
        attach(app, "listen")

        app.buttons["listen.signInAgain"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["audiobookshelf.sessionExpired"].waitForExistence(timeout: 5),
                      "the sign-in says why")
        let url = app.textFields.matching(NSPredicate(format: "placeholderValue CONTAINS %@", "example.ts.net")).firstMatch
        XCTAssertEqual(url.value as? String, "https://audiobookshelf.uitest.invalid", "the server is filled in")
        XCTAssertEqual(app.textFields["Username"].value as? String, "uitest", "and the user")
        XCTAssertEqual(app.buttons["audiobookshelf.signIn"].label, "Sign In Again")
        attach(app, "sign-in")

        app.buttons["signIn.done"].tap()
        XCTAssertTrue(banner.waitForExistence(timeout: 10), "still expired after closing without signing in")
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
