import XCTest

extension XCUIApplication {
    /// The screen's search field. From iOS 27 a large-title list keeps it tucked under the title
    /// until the list is pulled down, so pull once if it isn't there.
    func revealedSearchField(timeout: TimeInterval = 10) -> XCUIElement {
        let field = searchFields.firstMatch
        if field.waitForExistence(timeout: 3) { return field }
        // A drag down the list, as a person would pull it (a swipe on the bar doesn't reveal it).
        let top = coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        top.press(forDuration: 0.05, thenDragTo: coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)))
        _ = field.waitForExistence(timeout: timeout)
        return field
    }
}
