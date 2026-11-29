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

    @Test func mergeKeepsLibraryOrderOnceEachUpToTheLimit() {
        let item = { (id: String) in JellyfinItem(id: id, name: id, type: "Series") }
        let merged = LibrarySearch.merge([[item("1"), item("2")], [item("2"), item("3"), item("4")]], limit: 3)
        #expect(merged.map(\.id) == ["1", "2", "3"])
    }
}
