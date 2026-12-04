import CoreGraphics
import Foundation

/// A rectangle in page coordinates normalized to 0…1 (origin top-left), so it
/// survives the page being shown at any size.
public struct NormalizedRect: Codable, Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(_ rect: CGRect) {
        self.init(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
    }

    public var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var area: Double { width * height }

    /// The rect in pixels for an image of the given size.
    public func pixels(in size: CGSize) -> CGRect {
        CGRect(x: x * size.width, y: y * size.height, width: width * size.width, height: height * size.height)
    }

    func intersection(_ other: NormalizedRect) -> Double {
        let overlap = cgRect.intersection(other.cgRect)
        return overlap.isNull ? 0 : overlap.width * overlap.height
    }

    func intersectionOverUnion(_ other: NormalizedRect) -> Double {
        let shared = intersection(other)
        let union = area + other.area - shared
        return union > 0 ? shared / union : 0
    }
}

/// One recognized text block. Shaped like a mokuro block so `.mokuro` files can
/// supply the same data later (phase 7).
public struct OCRBlock: Codable, Equatable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// Text inside a speech bubble.
        case bubbleText
        /// Text outside bubbles (narration, signs, sound effects).
        case freeText
        /// A region the reader drew by hand.
        case manual
    }

    public var box: NormalizedRect
    public var text: String
    public var vertical: Bool
    public var kind: Kind
    public var score: Double
    /// The block's lines of lettering in reading order, each a rect in the block's own unit
    /// square (`TextLines`), for matching a tap to a character. Nil on pages read before this
    /// was kept, and for `.mokuro` data without it.
    public var lines: [NormalizedRect]?
    /// Each character's place in the block's unit square, in reading order (`TextLines.cells`):
    /// one per `Character` of `text`. Nil where it wasn't measured.
    public var cells: [NormalizedRect]?
    /// Whether `cells` were all found in the lettering (they can be drawn on the page) or are
    /// a best guess (enough to aim a tap by).
    public var cellsExact: Bool?
    /// Which characters' places were found in the lettering when not all were (a line that fit
    /// glyph for glyph in a block that didn't): one per `Character` of `text`. Nil on pages
    /// measured before this was kept.
    public var exactCells: [Bool]?
    /// The `TextLines.version` that measured `lines` and `cells`.
    public var measured: Int?

    /// Takes the lines and places measured in the block's picture.
    public mutating func place(_ layout: TextLines.Layout) {
        lines = layout.lines.map(NormalizedRect.init)
        cells = layout.cells.map(NormalizedRect.init)
        cellsExact = layout.exact
        exactCells = layout.exactCells.isEmpty ? nil : layout.exactCells
        measured = TextLines.version
    }

    /// Whether the places of characters `range` were all found in the lettering, so they can
    /// be marked on the page.
    public func cellsAreExact(_ range: Range<Int>) -> Bool {
        guard let cells, cells.count == text.count, !range.isEmpty, range.upperBound <= cells.count else { return false }
        if cellsExact == true { return true }
        guard let exactCells, exactCells.count == cells.count else { return false }
        return range.allSatisfy { exactCells[$0] }
    }

    /// Where each character is, measured if it was and estimated otherwise: what taps are
    /// matched against and what the looked-up word's highlight is drawn on.
    public func characterRects(boxSize: CGSize) -> [CGRect] {
        if let cells, cells.count == text.count, !cells.isEmpty { return cells.map(\.cgRect) }
        return TextLayout.characterRects(characterCount: text.count, vertical: vertical, lines: (lines ?? []).map(\.cgRect), boxSize: boxSize)
    }

    public init(box: NormalizedRect, text: String, vertical: Bool, kind: Kind, score: Double = 1, lines: [NormalizedRect]? = nil,
                cells: [NormalizedRect]? = nil) {
        self.cells = cells
        self.box = box
        self.text = text
        self.vertical = vertical
        self.kind = kind
        self.score = score
        self.lines = lines
    }
}

/// A page's text blocks in reading order.
public struct OCRPage: Codable, Equatable, Sendable {
    public var imageWidth: Int
    public var imageHeight: Int
    public var blocks: [OCRBlock]
    /// The `RecognizedText.version` whose fixes the text has had. Nil on pages read before
    /// this was kept.
    public var read: Int?

    /// The reading fixes a page read now has (`RecognizedText.version`).
    public static var currentRead: Int { RecognizedText.version }

    public init(imageWidth: Int, imageHeight: Int, blocks: [OCRBlock], read: Int? = OCRPage.currentRead) {
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.blocks = blocks
        self.read = read
    }

    /// The topmost block containing a normalized point.
    public func block(at point: CGPoint) -> OCRBlock? {
        blocks.last { $0.box.cgRect.contains(point) }
    }
}

/// How long each OCR stage took, for the debug timings overlay.
public struct OCRTimings: Equatable, Sendable {
    public var detection: Duration = .zero
    public var recognition: Duration = .zero
    public var blocks = 0

    public init() {}

    public var total: Duration { detection + recognition }
}
