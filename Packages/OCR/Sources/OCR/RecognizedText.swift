import Foundation

/// Fixes to what the recognizer reads, before the text is matched to the lettering.
enum RecognizedText {
    /// Raised when what's read changes in a way that can be applied to text already cached
    /// (`updating`), so pages read before get it when they're next opened, without the models.
    /// 1: decoder loops cut back (`DecodingLoop`).
    static let version = 1

    /// A cached page with this version's fixes: a block whose text ends in a loop has it cut
    /// back as the decoder now does, and is measured again (`measured` cleared).
    static func updating(_ page: OCRPage) -> OCRPage {
        var page = page
        page.blocks = page.blocks.map { block in
            let trimmed = String(DecodingLoop.trimmed(Array(block.text)))
            guard trimmed != block.text else { return block }
            var block = block
            block.text = trimmed
            block.measured = nil
            return block
        }
        page.read = version
        return page
    }

    /// manga-ocr (trained mostly on vertical text) fills the blank before a short centred first
    /// line of a horizontal bubble with something: often a 「 or 『 that isn't in the bubble
    /// (#13). Dropped only in a horizontal block and only when nothing after it closes it, so a
    /// real quote that closes in the same block is never touched; vertical text keeps an
    /// unpaired opener (speech quoted across two boxes). A block that is only the bracket stays.
    static func droppingStrayOpener(_ text: String, vertical: Bool) -> String {
        guard !vertical, let first = text.first, let closer = ["「": "」", "『": "』"][first], text.count > 1 else { return text }
        let rest = text.dropFirst()
        return rest.contains(Character(closer)) ? text : String(rest)
    }
}
