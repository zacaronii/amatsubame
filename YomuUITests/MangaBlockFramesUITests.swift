import UIKit
import XCTest

/// VoiceOver finds the manga page's text blocks where they are drawn (#440): each `ocr.block`
/// on the page showing has its own frame inside the page, in both paging directions. They came
/// out as the whole page in right-to-left paging, so VoiceOver's cursor covered the screen.
/// Runs on the stand-in Kavita (`UITEST_KAVITA_STANDIN`), the Pepper&Carrot fixture page.
final class MangaBlockFramesUITests: XCTestCase {
    private var app: XCUIApplication!

    private static let page = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Packages/OCR/Tests/OCRTests/Fixtures/pepper-carrot-e01p02.jpg").path(percentEncoded: false)

    /// The fixture twice side by side: a wide page, which the reader splits into halves.
    private static func widePage() throws -> String {
        let image = try XCTUnwrap(UIImage(contentsOfFile: page))
        let size = CGSize(width: image.size.width * 2, height: image.size.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        let wide = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(at: .zero)
            image.draw(at: CGPoint(x: image.size.width, y: 0))
        }
        let url = URL.temporaryDirectory.appending(path: "wide-page.jpg")
        try XCTUnwrap(wide.jpegData(compressionQuality: 0.9)).write(to: url)
        return url.path(percentEncoded: false)
    }

    private func open(direction: String, page: String = MangaBlockFramesUITests.page) {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["UITEST_KAVITA_STANDIN"] = page
        app.launchEnvironment["UITEST_READER_DIRECTION"] = direction
        app.launch()
        XCUIDevice.shared.orientation = .portrait
        let library = app.buttons["UI Test Manga"].firstMatch
        XCTAssertTrue(library.waitForExistence(timeout: 20), "the stand-in library is listed")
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

    /// The blocks whose frames VoiceOver would use, on the page showing: each well inside the
    /// page and much smaller than it (the fixture's bubbles are a fraction of the page).
    private func checkBlocks(_ direction: String) {
        let screen = app.windows.firstMatch.frame
        let page = app.descendants(matching: .any).matching(identifier: "reader.page")
            .allElementsBoundByIndex.first { screen.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
        let pageFrame = try? XCTUnwrap(page?.frame, "a page is showing")
        let blocks = app.buttons.matching(identifier: "ocr.block").allElementsBoundByIndex
        let frames = blocks.map { $0.frame }
        let shown = frames.filter { screen.intersects($0) }
        print("\(direction): page \(String(describing: pageFrame)), blocks \(frames)")
        XCTAssertFalse(shown.isEmpty, "\(direction): blocks on the screen")
        for frame in shown {
            XCTAssertLessThan(frame.width * frame.height, screen.width * screen.height / 4,
                              "\(direction): a block is a bubble, not the page: \(frame)")
            if let pageFrame {
                XCTAssertTrue(pageFrame.insetBy(dx: -1, dy: -1).contains(frame), "\(direction): \(frame) is inside the page \(pageFrame)")
            }
        }
    }

    func testBlocksAreWhereTheyAreDrawnRightToLeft() {
        open(direction: "rightToLeft")
        checkBlocks("rightToLeft")
    }

    func testBlocksInASplitHalfRightToLeft() throws {
        open(direction: "rightToLeft", page: try Self.widePage())
        let pager = app.descendants(matching: .any)["reader.paged"].firstMatch
        XCTAssertTrue((pager.value as? String)?.contains("half") == true, "the wide page is split: \(String(describing: pager.value))")
        checkBlocks("split rightToLeft")
    }

    func testBlocksInASplitHalfLeftToRight() throws {
        open(direction: "leftToRight", page: try Self.widePage())
        let pager = app.descendants(matching: .any)["reader.paged"].firstMatch
        XCTAssertTrue((pager.value as? String)?.contains("half") == true, "the wide page is split: \(String(describing: pager.value))")
        checkBlocks("split leftToRight")
    }

    func testBlocksAreWhereTheyAreDrawnLeftToRight() {
        open(direction: "leftToRight")
        checkBlocks("leftToRight")
    }
}
