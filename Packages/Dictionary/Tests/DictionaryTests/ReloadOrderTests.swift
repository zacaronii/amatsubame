@testable import Dictionary
import DictionaryTestSupport
import Foundation
import Testing

/// Two reloads can reach the engine out of order (an actor runs a higher-priority job first):
/// the older one mustn't undo the newer.
@Suite struct ReloadOrderTests {
    @Test func anOlderReloadArrivingLateChangesNothing() async throws {
        let library = try makeLibrary()
        for title in ["A", "B"] {
            var builder = TestDictionaryBuilder(title: title)
            builder.terms = [.init("食べる", "たべる", glossary: [title])]
            try await library.importDictionary(at: try builder.write())
        }
        let all = await library.engine.dictionaries, onlyA = all.filter { $0.title == "A" }
        #expect(all.count == 2)

        #expect(await library.engine.configure(all, frequencySortTitle: nil, frequencyOrder: .ascending, generation: 100) == [])
        #expect(await library.engine.configure(onlyA, frequencySortTitle: nil, frequencyOrder: .ascending, generation: 99) == nil)
        #expect(await library.engine.dictionaries.map(\.title) == ["A", "B"])

        await library.scanner.configure(all, frequencySortTitle: nil, generation: 100)
        await library.scanner.configure([], frequencySortTitle: nil, generation: 99)
        #expect(await !library.scanner.words(in: "食べる").isEmpty, "the scanner keeps the newer reload too")
    }
}
