import JellyfinKit
@testable import Miru
import Testing

/// #356: search leaves out the libraries hidden in Miru.
@MainActor @Suite struct LibrarySearchTests {
    let libraries = ["A", "B", "C"].map { JellyfinItem(id: $0, name: $0, type: "CollectionFolder") }

    @Test func nothingHiddenSearchesEverythingAtOnce() {
        #expect(LibrarySearch.scope(libraries: libraries, hidden: []) == nil)
        // A hidden library that's no longer on the server changes nothing.
        #expect(LibrarySearch.scope(libraries: libraries, hidden: ["gone"]) == nil)
    }

    @Test func hiddenLibrariesAreLeftOut() {
        #expect(LibrarySearch.scope(libraries: libraries, hidden: ["B"]) == ["A", "C"])
        #expect(LibrarySearch.scope(libraries: libraries, hidden: ["A", "B", "C"]) == [])
    }

    @Test func mergeTakesTheLibrariesInTurnOnceEachUpToTheLimit() {
        let item = { (id: String) in JellyfinItem(id: id, name: id, type: "Series") }
        // A library full of matches doesn't crowd out a later one's.
        let big = (1...5).map { item("a\($0)") }
        #expect(LibrarySearch.merge([big, [item("m1"), item("m2")]], limit: 4).map(\.id) == ["a1", "m1", "a2", "m2"])
        // Each once (the second library's "2" is already in), and the rest in turn.
        let merged = LibrarySearch.merge([[item("1"), item("2")], [item("2"), item("3"), item("4")]], limit: 10)
        #expect(merged.map(\.id) == ["1", "2", "3", "4"])
        #expect(LibrarySearch.merge([[], []], limit: 3).isEmpty)
    }
}
