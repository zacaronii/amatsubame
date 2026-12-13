import Foundation
@testable import Lookup
import Testing

/// A dictionary's image with an odd size (zero, huge) mustn't stop the app.
@Suite struct OddNumbersTests {
    @Test func cssNumbersStayNumbers() {
        #expect(StructuredContentRenderer.number(.infinity) == "0")
        #expect(StructuredContentRenderer.number(.nan) == "0")
        #expect(StructuredContentRenderer.number(1e20) == "1e+20")
        #expect(StructuredContentRenderer.number(12) == "12")
    }

    @Test func anImageWithNoWidthIsShownSquare() throws {
        let json = String(data: try JSONSerialization.data(withJSONObject: [["type": "structured-content", "content": ["tag": "img", "path": "a.png", "width": 0, "height": 10]]]), encoding: .utf8)!
        let html = StructuredContentRenderer(dictionary: "Test").render(glossaryJSON: json)
        #expect(html.contains("aspect-ratio: 1"))
    }
}
