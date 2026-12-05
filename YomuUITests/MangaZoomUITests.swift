import XCTest

/// Double-Tap to Zoom in the manga reader, on a stand-in Kavita (`UITEST_KAVITA_STANDIN`): a
/// chapter of the Pepper&Carrot OCR fixture page with its two speech bubbles already read. A
/// double tap zooms wherever it lands, on a bubble too; a single tap on a bubble still looks the
/// word up; with the setting off, a double tap never zooms.
final class MangaZoomUITests: XCTestCase {
    private var app: XCUIApplication!

    /// The fixture page (the simulator reads the Mac's files).
    private static let page = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Packages/OCR/Tests/OCRTests/Fixtures/pepper-carrot-e01p02.jpg").path(percentEncoded: false)

    /// Plain art in the bottom panel, as a share of the screen (the page element is the whole
    /// screen, the picture fitted inside it).
    private let art = CGVector(dx: 0.5, dy: 0.75)

    private func open(doubleTapZooms: Bool) {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["UITEST_KAVITA_STANDIN"] = Self.page
        app.launchEnvironment["UITEST_READER_TAPS"] = doubleTapZooms ? "doubletap" : "normal"
        if let zips = Self.dictionaries { app.launchEnvironment["UITEST_DICTIONARY_ZIPS"] = zips }
        app.launch()
        XCUIDevice.shared.orientation = .portrait
        let library = app.buttons["UI Test Manga"].firstMatch
        // A dictionary is imported first (Jitendex takes a while).
        XCTAssertTrue(library.waitForExistence(timeout: Self.dictionaries == nil ? 20 : 180), "the stand-in library is listed")
        for _ in 0..<6 where !library.isHittable { app.swipeUp() }
        library.tap()
        let tile = app.buttons["series.UI Test Series"].firstMatch
        XCTAssertTrue(tile.waitForExistence(timeout: 10))
        tile.tap()
        let open = app.buttons["series.continue"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        open.tap()
        XCTAssertTrue(app.descendants(matching: .any)["ocr.block"].firstMatch.waitForExistence(timeout: 20), "the page's text is there")
        sleep(1)
    }

    /// A dictionary for the lookups (`TEST_RUNNER_UITEST_DICTIONARY_ZIPS`); without one a tap finds
    /// nothing to show, so only the zoom is checked.
    private static let dictionaries = ProcessInfo.processInfo.environment["UITEST_DICTIONARY_ZIPS"]

    private var page: XCUIElement { app.descendants(matching: .any)["reader.page"].firstMatch }
    /// The popup's entries are a web view.
    private var popup: XCUIElement { app.webViews.firstMatch }
    private func point(_ at: CGVector) -> XCUICoordinate { app.windows.firstMatch.coordinate(withNormalizedOffset: at) }
    /// The middle speech bubble's text (ダメ！…) on the page showing.
    private var bubble: XCUICoordinate {
        let blocks = app.buttons.matching(NSPredicate(format: "identifier == 'ocr.block' AND label BEGINSWITH 'ダメ'")).allElementsBoundByIndex
        let shown = blocks.first { app.windows.firstMatch.frame.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) } ?? blocks[0]
        return shown.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    }
    /// The middle of the screen (the zoomed page's own middle may be off it).
    private var middle: XCUICoordinate { app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)) }

    /// The reader's controls hidden, so a tap on text looks it up (with them showing it only hides them).
    private func hideControls() {
        let settings = app.buttons["Reader Settings"].firstMatch
        if settings.exists, settings.isHittable { point(art).tap(); _ = settings.waitForNonExistence(timeout: 3) }
    }

    private func closePopup() {
        guard popup.exists else { return }
        app.closeLookup()
        XCTAssertTrue(popup.waitForNonExistence(timeout: 5), "the popup closed")
        hideControls()
    }

    /// Zoomed in: the page is wider than the screen.
    private var isZoomed: Bool { page.frame.width > app.windows.firstMatch.frame.width * 1.5 }

    private func waitForZoom(_ zoomed: Bool, _ message: String) {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, isZoomed != zoomed { usleep(100_000) }
        XCTAssertEqual(isZoomed, zoomed, message)
    }

    /// How long a single tap on the bubble takes to show the popup, as the test sees it.
    private func timedLookup(_ label: String) {
        guard Self.dictionaries != nil else { return }
        hideControls()
        let start = Date()
        bubble.tap()
        XCTAssertTrue(popup.waitForExistence(timeout: 5), "a single tap on the bubble looks the word up")
        let seconds = Date().timeIntervalSince(start)
        attach("lookup-\(label)")
        print(String(format: "single-tap lookup, Double-Tap to Zoom %@: %.2f s", label, seconds))
        add(XCTAttachment(string: String(format: "%@: %.2f s", label, seconds)))
        closePopup()
    }

    func testDoubleTapZoomsOnArtAndOnABubble() throws {
        open(doubleTapZooms: true)
        point(art).doubleTap()
        waitForZoom(true, "a double tap on the art zooms in")
        attach("zoomed-on-art")
        point(art).doubleTap()
        waitForZoom(false, "another zooms back out")

        bubble.doubleTap()
        waitForZoom(true, "a double tap on a speech bubble zooms in too")
        XCTAssertFalse(popup.exists, "and doesn't look anything up")
        attach("zoomed-on-bubble")
        if Self.dictionaries != nil {
            // #343: zoomed in, a single tap on the text still looks it up.
            bubble.tap()
            XCTAssertTrue(popup.waitForExistence(timeout: 5), "zoomed in, a tap on the bubble looks the word up")
            attach("lookup-zoomed")
            closePopup()
            waitForZoom(true, "and the page stays zoomed")
        }
        point(art).doubleTap()
        waitForZoom(false, "zoomed back out")

        timedLookup("on")
    }

    func testWithoutDoubleTapZoomNothingZooms() throws {
        open(doubleTapZooms: false)
        point(art).doubleTap()
        waitForZoom(false, "off: a double tap on the art doesn't zoom")
        bubble.doubleTap()
        waitForZoom(false, "nor on a bubble")
        if popup.waitForExistence(timeout: 3) { closePopup() }
        timedLookup("off")
    }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
