import Core
import Darwin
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

    @Test func anImportNeedsRoomForTheDictionary() async throws {
        let zip = try TestDictionaryBuilder(title: "Small").write()
        let library = DictionaryLibrary(
            database: try AppDatabase.inMemory(),
            directory: FileManager.default.temporaryDirectory.appending(path: "dict-tests-\(UUID().uuidString)"),
            freeSpace: { _ in 10_000_000 }
        )
        do {
            try await library.importDictionary(at: zip)
            Issue.record("imported without room for it")
        } catch DictionaryError.notEnoughSpace(let needed) {
            #expect(needed > 10_000_000)
        }
        #expect(try library.dictionaries().isEmpty)
    }

    @Test func anEntryWithFieldsTooLongForTheFormatIsLeftOut() async throws {
        // Tags have a one-byte length in hoshidicts' records, an expression two bytes.
        var builder = TestDictionaryBuilder(title: "Long")
        builder.terms = [
            .init("長い", "ながい", glossary: ["long tags"], definitionTags: String(repeating: "t", count: 300)),
            .init(String(repeating: "長", count: 22_000), "ながい", glossary: ["long word"]),
            .init("短い", "みじかい", glossary: ["short"], definitionTags: "adj"),
        ]
        let library = try makeLibrary()
        let outcome = try await library.importDictionary(at: try builder.write())
        #expect(outcome.dictionary.termCount == 1)
        #expect(outcome.warning == "Left out 2 entries too long to store.")
        #expect(await library.engine.lookup("長い").isEmpty)
        #expect(await library.engine.lookup("短い").first?.glossaries.first?.definitionTags == ["adj"])
    }

    @Test func aBankThatDoesntParseIsReported() async throws {
        let url = try zip { zip in
            try zip.add("term_bank_1.json", json: [["読む", "よむ", "", "v5", 0, ["to read"], 1, ""]])
            zip.add("term_bank_2.json", Data("[[\"broken".utf8))
        }
        let library = try makeLibrary()
        let outcome = try await library.importDictionary(at: url)
        #expect(outcome.dictionary.termCount == 1)
        #expect(outcome.warning == "Left out 1 file it couldn't read.")
    }

    /// A version of "Words" whose second bank doesn't parse: one entry instead of three.
    func partlyUnreadable(revision: String) throws -> URL {
        var zip = ZipWriter()
        try zip.add("index.json", json: ["title": "Words", "revision": revision, "format": 3])
        try zip.add("term_bank_1.json", json: [["読む", "よむ", "", "v5", 0, ["to read"], 1, ""]])
        zip.add("term_bank_2.json", Data("[[\"broken".utf8))
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).zip")
        try zip.data().write(to: url)
        return url
    }

    func completeWords() throws -> URL {
        var builder = TestDictionaryBuilder(title: "Words", revision: "1")
        builder.terms = [.init("読む", "よむ"), .init("書く", "かく"), .init("見る", "みる")]
        return try builder.write()
    }

    @Test func anUpdateWithUnreadableFilesKeepsTheCompleteVersion() async throws {
        let library = try makeLibrary()
        let old = try await library.importDictionary(at: try completeWords()).dictionary
        await #expect(throws: DictionaryError.unreadableFiles(1)) {
            try await library.importDictionary(at: try partlyUnreadable(revision: "2"), replacing: old.id, keepsCompleteVersion: true)
        }
        #expect(try library.dictionaries().map(\.termCount) == [3])
        #expect(await !library.engine.lookup("書く").isEmpty)
    }

    @Test func anImportTheUserStartsGoesThroughWithItsWarning() async throws {
        let library = try makeLibrary()
        _ = try await library.importDictionary(at: try completeWords())
        let outcome = try await library.importDictionary(at: try partlyUnreadable(revision: "2"))
        #expect(outcome.replacedPrevious && outcome.dictionary.termCount == 1)
        #expect(outcome.warning == "Left out 1 file it couldn't read.")
    }

    @Test func aCleanImportHasNoWarning() async throws {
        var builder = TestDictionaryBuilder(title: "Clean")
        builder.terms = [.init("読む", "よむ")]
        let outcome = try await makeLibrary().importDictionary(at: try builder.write())
        #expect(outcome.warning == nil)
    }

    /// A dictionary whose compiled blobs.bin is a couple of MB: glossaries zstd can't shrink.
    func bulkyDictionary() throws -> URL {
        var builder = TestDictionaryBuilder(title: "Bulky")
        var seed: UInt64 = 42
        func noise() -> String {
            String((0..<1024).map { _ in
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                return Character(UnicodeScalar(UInt8(33 + (seed >> 33) % 90)))
            })
        }
        builder.terms = (0..<2500).map { .init("語\($0)", "ご\($0)", glossary: [noise()]) }
        return try builder.write()
    }

    @Test func aFileThatCantBeFinishedFailsTheImport() async throws {
        // The disk filling up as blobs.bin is closed: its last bytes are written then, so the
        // limit is one byte short of its size. A file-size limit stands in for a full disk.
        let zip = try bulkyDictionary()
        let reference = try makeLibrary()
        let record = try await reference.importDictionary(at: zip).dictionary
        let blobs = reference.folder(for: record).appending(path: "blobs.bin")
        let size = try #require(try blobs.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        #expect(size > 1_000_000)

        let library = try makeLibrary()
        signal(SIGXFSZ, SIG_IGN)
        var old = rlimit()
        getrlimit(RLIMIT_FSIZE, &old)
        var limited = old
        limited.rlim_cur = rlim_t(size - 1)
        setrlimit(RLIMIT_FSIZE, &limited)
        let outcome = await Result { try await library.importDictionary(at: zip) as DictionaryImportOutcome }
        setrlimit(RLIMIT_FSIZE, &old)
        signal(SIGXFSZ, SIG_DFL)

        #expect(throws: DictionaryError.self) { try outcome.get() }
        #expect(try library.dictionaries().isEmpty, "nothing half-written is installed")
    }
}

extension Result where Failure == any Error {
    init(catching body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
