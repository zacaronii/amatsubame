import Core
import CoreTestSupport
import Foundation
import JellyfinKit
import Testing

/// A series' or season's openings and endings (Shokofin's theme videos).
@Suite struct JellyfinThemeVideosTests {
    let base = URL(string: "https://jellyfin.example.ts.net")!

    func client(_ transport: StubTransport) -> JellyfinClient {
        JellyfinClient(baseURL: base, identity: JellyfinClientIdentity(device: "iPhone", deviceId: "device-1", version: "0.1.0"),
                       accessToken: "tok", userId: "user-1", http: HTTPClient(transport: transport))
    }

    func item(_ id: String, _ name: String) throws -> JellyfinItem {
        try JellyfinClient.decoder.decode(JellyfinItem.self, from: Data(#"{"Id":"\#(id)","Name":"\#(name)","Type":"Video"}"#.utf8))
    }

    @Test func readsTheVideosOfThemeMedia() async throws {
        let transport = StubTransport(routes: ["/Items/series1/ThemeMedia": (200, try Fixture.data("theme-media.json", in: .module))])
        let videos = try await client(transport).themeVideos(itemId: "series1")
        #expect(videos.map(\.id) == ["theme-ed", "theme-op2", "theme-op1"])
        let query = URLComponents(url: transport.requests[0].url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(query.contains(URLQueryItem(name: "inheritFromParent", value: "false")), "a season's own, not the series' again")
        #expect(query.contains(URLQueryItem(name: "userId", value: "user-1")))
    }

    @Test func noThemesIsAnEmptyList() async throws {
        let transport = StubTransport(routes: ["/ThemeMedia": (200, Data(#"{"ThemeSongsResult":{"Items":[]}}"#.utf8))])
        #expect(try await client(transport).themeVideos(itemId: "series1").isEmpty)
    }

    @Test func shortLabelsFromShokofinsNames() {
        let label = { JellyfinThemeVideos.theme($0).label }
        #expect(label("Opening") == "OP1")
        #expect(label("Opening 2") == "OP2")
        #expect(label("Ending 3") == "ED3")
        #expect(label("Opening 2a") == "OP2a")
        #expect(label("Ending") == "ED1")
        // Anything else keeps its name.
        #expect(label("Opening Credits Remix") == "Opening Credits Remix")
        #expect(label("Trailer") == "Trailer")
        #expect(JellyfinThemeVideos.theme("Trailer").kind == .other)
    }

    @Test func theSeasonsOwnFirstThenTheSeriesWithoutRepeats() throws {
        let season = [try item("s-ed", "Ending 2"), try item("s-op", "Opening 2")]
        let series = [try item("ed1", "Ending"), try item("s-op", "Opening 2"), try item("op1b", "Opening 1b"),
                      try item("op1", "Opening"), try item("other", "Something Else")]
        let merged = JellyfinThemeVideos.merged(season: season, series: series)
        #expect(merged.map(\.id) == ["s-op", "s-ed", "op1", "op1b", "ed1", "other"])
    }
}
