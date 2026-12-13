import Darwin
import Dictionary
import DictionaryTestSupport
import Foundation
import Testing

// Serialized: the leak test counts the whole process's allocations.
@Suite(.serialized) struct WordScannerTests {
    static func scanner() async throws -> WordScanner {
        var builder = TestDictionaryBuilder(title: "Words")
        builder.terms = [
            .init("悪い", "わるい", rules: "adj-i"), .init("思う", "おもう", rules: "v5"), .init("思ったより", "おもったより"),
            .init("ゲーム", "げーむ"), .init("お茶", "おちゃ"), .init("茶", "ちゃ"), .init("飲む", "のむ", rules: "v5"),
            .init("は", "は"), .init("より", "より"), .init("時間", "じかん"), .init("時", "とき"),
        ]
        let library = try makeLibrary()
        try await library.importDictionary(at: try builder.write())
        return library.scanner
    }

    @Test func findsWordsByTheirDictionaryForm() async throws {
        let text = "思ったより悪くなかった。ゲーム時間はお茶を飲んだ"
        let words = try await Self.scanner().words(in: text)
        let utf16 = Array(text.utf16)
        let found = words.map { (String(utf16Units: utf16[$0.offset..<$0.offset + $0.length]), $0.expression) }
        #expect(found.map(\.0) == ["思ったより", "悪くなかった", "ゲーム", "時間", "お茶", "飲んだ"])
        #expect(found.map(\.1) == ["思ったより", "悪い", "ゲーム", "時間", "お茶", "飲む"])
    }

    @Test func textWithNoMatchesLeavesNothingAllocated() async throws {
        // Each kanji here starts a lookup that finds nothing; its result handle must still be freed.
        let scanner = try await Self.scanner()
        let text = String(repeating: "鬱", count: 200)
        for _ in 0..<20 { _ = await scanner.words(in: text) }
        func blocksInUse() -> Int {
            var stats = malloc_statistics_t()
            malloc_zone_statistics(nil, &stats)
            return Int(stats.blocks_in_use)
        }
        // The least of three runs, as tests running alongside allocate too.
        var grown = Int.max
        for _ in 0..<3 {
            let before = blocksInUse()
            for _ in 0..<100 { _ = await scanner.words(in: text) }
            grown = min(grown, blocksInUse() - before)
        }
        // Unfreed, each lookup leaves at least one block: 20,000 a run. Freed, the growth is the
        // allocator's and other tests' noise, a few thousand at most.
        #expect(grown < 12_000, "20,000 lookups that found nothing left \(grown) blocks")
    }

    @Test func kanaOnlyWordsAndOtherTextAreSkipped() async throws {
        let words = try await Self.scanner().words(in: "より、はは。Hello 😀 ゲ")
        #expect(words.isEmpty)
    }
}

extension String {
    init(utf16Units: ArraySlice<UInt16>) {
        self = String(decoding: utf16Units, as: UTF16.self)
    }
}
