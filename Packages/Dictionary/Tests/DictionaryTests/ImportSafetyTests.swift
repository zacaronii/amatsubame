import Core
import Dictionary
import DictionaryTestSupport
import Foundation
import Testing

/// Imports of damaged or hostile zips: refused or reported, never trusted.
@Suite struct ImportSafetyTests {
    func zip(_ build: (inout ZipWriter) throws -> Void) throws -> URL {
        var zip = ZipWriter()
        try zip.add("index.json", json: ["title": "Hostile", "revision": "1", "format": 3])
        try build(&zip)
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).zip")
        try zip.data().write(to: url)
        return url
    }

    func importError(_ url: URL) async throws -> String {
        do {
            try await makeLibrary().importDictionary(at: url)
        } catch DictionaryError.importFailed(let reason) {
            return reason
        }
        Issue.record("the import succeeded")
        return ""
    }

    @Test func anEntryClaimingFarMoreThanDeflateCanHoldIsRefused() async throws {
        // 100 bytes can't inflate to 200 MB (deflate's best is about 1032 to 1), so nothing
        // is allocated for it.
        let url = try zip { $0.addDeflated("term_bank_1.json", Data(count: 100), uncompressedSize: 200_000_000) }
        #expect(try await importError(url).contains("larger than"))
    }

    @Test func anEntryOverTheSizeCapIsRefused() async throws {
        // 4.5 MB could hold 4 GB by the ratio, but no dictionary file is that large.
        let url = try zip { $0.addDeflated("term_bank_1.json", Data(count: 4_500_000), uncompressedSize: 0xFFFF_FFF0) }
        #expect(try await importError(url).contains("larger than"))
    }
}
