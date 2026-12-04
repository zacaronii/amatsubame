import Foundation

/// manga-ocr's decoder sometimes falls into a loop on lettering it can't read (a wavy にゃ〜〜,
/// a scream drawn as one long stroke, small print): the same few tokens over and over until
/// the 300-token limit, which is slow and fills the block with hundreds of 〜 or あ.
enum DecodingLoop {
    /// A run this long (in tokens) of one unit repeating is a loop: real lettering repeats far
    /// less (a scream of ten あ, はははは).
    static let runLength = 20
    /// The longest unit that counts (にゃ〜, ドキッ).
    static let longestUnit = 4
    /// How many times a looping unit is kept: the true number can't be read, so a few.
    static let kept = 3

    /// When the tokens (or a cached text's characters) end in a loop: where its run starts, and
    /// how long its unit is.
    static func loop<Item: Equatable>(in tokens: [Item]) -> (start: Int, unit: Int)? {
        for unit in 1...longestUnit where tokens.count >= runLength {
            // How far back the last `unit` tokens keep repeating.
            var start = tokens.count - unit
            while start - unit >= 0, tokens[(start - unit)..<start].elementsEqual(tokens[start..<(start + unit)]) { start -= unit }
            if tokens.count - start >= runLength { return (start, unit) }
        }
        return nil
    }

    /// The tokens with a loop at their end cut back to `kept` repeats of its unit.
    static func trimmed<Item: Equatable>(_ tokens: [Item]) -> [Item] {
        guard let loop = loop(in: tokens) else { return tokens }
        return Array(tokens.prefix(loop.start + loop.unit * kept))
    }
}
