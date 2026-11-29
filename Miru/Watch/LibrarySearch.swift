import JellyfinKit

/// Which libraries Watch ▸ Search asks, so the ones hidden in Miru stay out of it (#356).
enum LibrarySearch {
    /// nil: nothing that's hidden is on the server, so one search of everything. Otherwise the
    /// visible libraries to search one by one, in Home's order (empty when all are hidden).
    static func scope(libraries: [JellyfinItem], hidden: Set<String>) -> [String]? {
        guard libraries.contains(where: { hidden.contains($0.id) }) else { return nil }
        return libraries.map(\.id).filter { !hidden.contains($0) }
    }

    /// Each library's results in library order, each show or movie once, at most `limit`.
    static func merge(_ pages: [[JellyfinItem]], limit: Int) -> [JellyfinItem] {
        var seen = Set<String>()
        return Array(pages.joined().filter { seen.insert($0.id).inserted }.prefix(limit))
    }

    /// The search, scoped as above.
    static func run(_ query: String, client: JellyfinClient, libraries: [JellyfinItem], hidden: Set<String>,
                    limit: Int = 30) async throws -> [JellyfinItem] {
        guard let ids = scope(libraries: libraries, hidden: hidden) else {
            return try await client.search(query, limit: limit)
        }
        let pages = try await withThrowingTaskGroup(of: (Int, [JellyfinItem]).self) { group in
            for (index, id) in ids.enumerated() {
                group.addTask { (index, try await client.search(query, libraryId: id, limit: limit)) }
            }
            var pages = [[JellyfinItem]](repeating: [], count: ids.count)
            for try await (index, page) in group { pages[index] = page }
            return pages
        }
        return merge(pages, limit: limit)
    }
}
