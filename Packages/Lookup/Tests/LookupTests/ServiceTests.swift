import Anki
import Core
import CoreTestSupport
import CryptoKit
import Dictionary
import DictionaryTestSupport
import Foundation
@testable import Lookup
import Synchronization
import Testing

@Suite struct AudioSourceTests {
    @Test func templateExpansionEncodesTermAndReading() {
        let url = AudioService.expand("http://audio.local:5050/?term={term}&reading={reading}", term: "食べる", reading: "たべる")
        #expect(url?.absoluteString == "http://audio.local:5050/?term=%E9%A3%9F%E3%81%B9%E3%82%8B&reading=%E3%81%9F%E3%81%B9%E3%82%8B")
        #expect(AudioService.expand("http://a/{term}/{reading}", term: "a&b", reading: "")?.absoluteString == "http://a/a%26b/a%26b")
    }

    @Test func jpod101MatchesYomitansParameters() {
        #expect(AudioService.jpod101URL(term: "食べる", reading: "たべる").query == "kanji=%E9%A3%9F%E3%81%B9%E3%82%8B&kana=%E3%81%9F%E3%81%B9%E3%82%8B")
        #expect(AudioService.jpod101URL(term: "たべる", reading: "たべる").query == "kana=%E3%81%9F%E3%81%B9%E3%82%8B")
    }

    @Test func audioListParsesYomitanJSONWithRelativeURLs() {
        let json = Data(#"{"type":"audioSourceList","audioSources":[{"name":"NHK","url":"/media/a.mp3"},{"url":"https://x.example/b.mp3"}]}"#.utf8)
        let urls = AudioService.parseAudioList(json, base: URL(string: "http://audio.local:5050/?term=x")!)
        #expect(urls.map(\.absoluteString) == ["http://audio.local:5050/media/a.mp3", "https://x.example/b.mp3"])
        #expect(AudioService.parseAudioList(Data("{}".utf8), base: URL(string: "http://a")!).isEmpty)
    }

    @Test func jpod101NotAvailableClipIsRejected() {
        let clip = Data("not really mp3".utf8)
        #expect(AudioService.isValidAudio(clip, contentType: "audio/mpeg", kind: .jpod101))
        #expect(!AudioService.isValidAudio(Data(), contentType: "audio/mpeg", kind: .url))
        #expect(!AudioService.isValidAudio(clip, contentType: "text/html; charset=UTF-8", kind: .url))
        #expect(!AudioService.isValidAudio(clip, contentType: "application/json", kind: .json))
        #expect(AudioService.jpod101Missing.count == 64)
    }

    @Test @MainActor func defaultSourcesInstallOnce() throws {
        let audio = AudioService(database: try AppDatabase.inMemory())
        try audio.installDefaultSourcesIfNeeded()
        try audio.installDefaultSourcesIfNeeded()
        #expect(try audio.sources().map(\.kind) == [.jpod101])
    }

    /// Edits go to the service's own database (the shared setup's when an app shares it).
    @Test @MainActor func sourcesAreSavedReorderedAndDeleted() throws {
        let audio = AudioService(database: try AppDatabase.inMemory())
        try audio.installDefaultSourcesIfNeeded()
        try audio.save(AudioSourceRecord(kind: .url, name: "Local", template: "http://audio.local/{term}", sortOrder: 1))
        try audio.reorder(try audio.sources().reversed())
        #expect(try audio.sources().map(\.name) == ["Local", "JapanesePod101"])
        try audio.delete(ids: [try #require(try audio.sources().first?.id)])
        #expect(try audio.sources().map(\.name) == ["JapanesePod101"])
    }

    @Test @MainActor func jsonSourceListsCandidates() async throws {
        let transport = StubTransport(routes: ["/list": (200, Data(#"{"type":"audioSourceList","audioSources":[{"url":"/a.mp3"}]}"#.utf8))])
        let audio = AudioService(database: try AppDatabase.inMemory(), http: HTTPClient(transport: transport))
        let source = AudioSourceRecord(kind: .json, name: "Local", template: "http://audio.local/list?term={term}")
        let urls = await audio.candidates(source, term: "食べる", reading: "たべる")
        #expect(urls.map(\.absoluteString) == ["http://audio.local/a.mp3"])
    }

    /// A card's word audio tells a source without the word (404) from one that couldn't
    /// answer (timeout, unreachable, 5xx), so the card can wait rather than go without.
    @Test @MainActor func wordAudioTellsNotFoundFromFailed() async throws {
        /// Answers as an audio server would (StubTransport always says JSON).
        struct AudioTransport: HTTPTransport {
            let handler: StubTransport.Handler
            func data(for request: URLRequest) async throws -> (Data, URLResponse) {
                let (status, data) = try handler(request)
                return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                              headerFields: ["Content-Type": "audio/mpeg"])!)
            }
        }
        func service(_ handler: @escaping StubTransport.Handler) throws -> AudioService {
            let audio = AudioService(database: try AppDatabase.inMemory(), http: HTTPClient(transport: AudioTransport(handler: handler)))
            try audio.save(AudioSourceRecord(kind: .url, name: "First", template: "http://first.local/{term}.mp3", sortOrder: 0))
            try audio.save(AudioSourceRecord(kind: .url, name: "Second", template: "http://second.local/{term}.mp3", sortOrder: 1))
            return audio
        }
        let missing = try service { _ in (404, Data()) }
        #expect(await missing.wordAudio(term: "猫", reading: "ねこ") == .none)
        let down = try service { request in
            if request.url?.host() == "first.local" { throw URLError(.timedOut) }
            return (503, Data())
        }
        guard case .unavailable(let reason) = await down.wordAudio(term: "猫", reading: "ねこ") else {
            Issue.record("a source that timed out isn't \"no audio\""); return
        }
        #expect(reason.hasPrefix("First"))
        let second = try service { request in
            if request.url?.host() == "first.local" { throw URLError(.timedOut) }
            return (200, Data("mp3".utf8))
        }
        #expect(await second.wordAudio(term: "猫", reading: "ねこ") == .clip(AudioClip(data: Data("mp3".utf8), fileExtension: "mp3")))
    }

    /// A word away from home, where the first source can't be reached: the second is asked
    /// after a short wait (not URLRequest's 60 s), and the next words don't wait for the first.
    @MainActor final class Sources: Sendable {
        let audio: AudioService
        let clock = Clock()
        let asked = Locked<[String]>([])
        /// The list request's time limit, as sent.
        let listTimeout = Locked<TimeInterval?>(nil)

        /// A value shared with the stub transport.
        final class Locked<Value>: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Value
            init(_ value: Value) { self.value = value }
            func withLock<R>(_ body: (inout Value) -> R) -> R { lock.withLock { body(&value) } }
        }

        final class Clock: Sendable {
            let current = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
            var now: Date { current.withLock { $0 } }
            func advance(_ seconds: TimeInterval) { current.withLock { $0 += seconds } }
        }

        /// A Yomitan-style list on first.local, then clips on second.local (other hosts have
        /// none); `first` answers for first.local.
        init(
            second: Bool = true, secondAnswer: @escaping @Sendable () throws -> (Int, Data) = { (200, Data("mp3".utf8)) },
            first: @escaping @Sendable () throws -> (Int, Data)
        ) throws {
            let asked = asked, listTimeout = listTimeout, clock = clock
            struct AudioTransport: HTTPTransport {
                let handler: @Sendable (URLRequest) throws -> (Int, Data)
                func data(for request: URLRequest) async throws -> (Data, URLResponse) {
                    let (status, data) = try handler(request)
                    return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                                  headerFields: ["Content-Type": "audio/mpeg"])!)
                }
            }
            let transport = AudioTransport { request in
                let host = request.url?.host() ?? ""
                asked.withLock { $0.append(host) }
                if host == "second.local" { return try secondAnswer() }
                guard host == "first.local" else { return (404, Data()) }
                listTimeout.withLock { $0 = request.timeoutInterval }
                return try first()
            }
            audio = AudioService(database: try AppDatabase.inMemory(), http: HTTPClient(transport: transport), now: { clock.now })
            try audio.save(AudioSourceRecord(kind: .json, name: "First", template: "http://first.local/list?term={term}", sortOrder: 0))
            if second {
                try audio.save(AudioSourceRecord(kind: .url, name: "Second", template: "http://second.local/{term}.mp3", sortOrder: 1))
            }
        }

        /// How often first.local was asked; resets the count.
        func takeFirstAsks() -> Int {
            asked.withLock { hosts in
                defer { hosts.removeAll() }
                return hosts.filter { $0 == "first.local" }.count
            }
        }

        /// Waits for `play` to finish trying the sources.
        func waitForPlay() async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while audio.status == .loading, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            audio.stop()
        }
    }

    static let clip = WordAudio.clip(AudioClip(data: Data("mp3".utf8), fileExtension: "mp3"))

    @Test @MainActor func aSourceThatDoesntAnswerIsGivenUpOnSoon() async throws {
        let sources = try Sources { throw URLError(.timedOut) }
        #expect(await sources.audio.wordAudio(term: "猫", reading: "ねこ") == Self.clip)
        #expect(sources.listTimeout.withLock { $0 } == AudioService.requestTimeout)
        #expect(AudioService.requestTimeout <= 5)
        #expect(await sources.audio.firstClip(term: "犬", reading: "いぬ")?.data == Data("mp3".utf8))
    }

    /// Only the first rests (the second answers), so it's left out.
    @Test(arguments: [URLError.Code.timedOut, .cannotConnectToHost])
    @MainActor func aSourceThatDidntAnswerRestsForAMinute(code: URLError.Code) async throws {
        let sources = try Sources { throw URLError(code) }
        #expect(await sources.audio.wordAudio(term: "猫", reading: "ねこ") == Self.clip)
        #expect(sources.takeFirstAsks() == 1)
        // The next words go straight to the second source.
        #expect(await sources.audio.wordAudio(term: "犬", reading: "いぬ") == Self.clip)
        #expect(await sources.audio.firstClip(term: "鳥", reading: "とり") != nil)
        #expect(sources.takeFirstAsks() == 0)
        sources.clock.advance(AudioService.restingTime - 1)
        #expect(await sources.audio.wordAudio(term: "魚", reading: "さかな") == Self.clip)
        #expect(sources.takeFirstAsks() == 0)
        // A minute on, it's asked again.
        sources.clock.advance(1)
        #expect(await sources.audio.wordAudio(term: "馬", reading: "うま") == Self.clip)
        #expect(sources.takeFirstAsks() == 1)
    }

    /// Skipped, the first source still counts as one that couldn't answer: a card whose
    /// word no source has waits for it rather than going without.
    @Test @MainActor func aRestingSourceStillCountsAsUnanswered() async throws {
        let sources = try Sources { throw URLError(.timedOut) }
        _ = await sources.audio.wordAudio(term: "猫", reading: "ねこ")
        try sources.audio.delete(ids: [try #require(try sources.audio.sources().last?.id)])
        try sources.audio.save(AudioSourceRecord(kind: .url, name: "Empty", template: "http://empty.local/{term}", sortOrder: 1))
        guard case .unavailable(let reason) = await sources.audio.wordAudio(term: "犬", reading: "いぬ") else {
            Issue.record("a resting source isn't \"no audio\""); return
        }
        #expect(reason.hasPrefix("First"))
    }

    @Test @MainActor func aLoneSourceIsAlwaysAsked() async throws {
        let sources = try Sources(second: false) { throw URLError(.timedOut) }
        for word in ["猫", "犬", "鳥"] {
            guard case .unavailable = await sources.audio.wordAudio(term: word, reading: "") else {
                Issue.record("expected unavailable"); return
            }
        }
        #expect(sources.takeFirstAsks() == 3)
    }

    @Test @MainActor func aSourceWithoutTheWordIsNotSkipped() async throws {
        let sources = try Sources { (404, Data()) }
        #expect(await sources.audio.wordAudio(term: "猫", reading: "ねこ") == Self.clip)
        #expect(await sources.audio.wordAudio(term: "犬", reading: "いぬ") == Self.clip)
        #expect(sources.takeFirstAsks() == 2)
    }

    /// The Audio Sources page's test asks every source, resting or not.
    @Test @MainActor func theSourcesPagesTestAsksEverySource() async throws {
        let sources = try Sources { throw URLError(.timedOut) }
        _ = await sources.audio.wordAudio(term: "猫", reading: "ねこ")
        _ = sources.takeFirstAsks()
        sources.audio.play(term: "食べる", reading: "たべる", askingEverySource: true)
        try await sources.waitForPlay()
        #expect(sources.takeFirstAsks() == 1)
    }

    /// The device was offline for a moment: every source failed and rests. With all of them
    /// resting, each is asked again in order, so the next word plays once the network is back.
    @Test @MainActor func whenEverySourceRestsTheyAreAllAsked() async throws {
        let offline = Sources.Locked(true)
        let fail: @Sendable () throws -> (Int, Data) = {
            if offline.withLock({ $0 }) { throw URLError(.notConnectedToInternet) }
            return (404, Data())
        }
        let sources = try Sources(secondAnswer: {
            if offline.withLock({ $0 }) { throw URLError(.notConnectedToInternet) }
            return (200, Data("mp3".utf8))
        }, first: fail)
        guard case .unavailable = await sources.audio.wordAudio(term: "猫", reading: "ねこ") else {
            Issue.record("expected unavailable while offline"); return
        }
        _ = sources.takeFirstAsks()
        offline.withLock { $0 = false }
        sources.clock.advance(5)
        #expect(await sources.audio.wordAudio(term: "犬", reading: "いぬ") == Self.clip)
        #expect(sources.takeFirstAsks() == 1)
        // Both answered, so neither rests: the same holds for the popup and a page's clip.
        offline.withLock { $0 = true }
        _ = await sources.audio.firstClip(term: "鳥", reading: "とり")
        offline.withLock { $0 = false }
        _ = sources.takeFirstAsks()
        #expect(await sources.audio.firstClip(term: "魚", reading: "さかな")?.data == Data("mp3".utf8))
        #expect(sources.takeFirstAsks() == 1)
        offline.withLock { $0 = true }
        _ = await sources.audio.firstClip(term: "馬", reading: "うま")
        offline.withLock { $0 = false }
        _ = sources.takeFirstAsks()
        sources.audio.play(term: "牛", reading: "うし")
        try await sources.waitForPlay()
        #expect(sources.takeFirstAsks() == 1)
    }

    /// Which sources to leave out is settled before asking any: the first failing during a
    /// word doesn't leave out the second, which rests, so both are asked again next time.
    @Test @MainActor func whoIsLeftOutIsSettledBeforeAsking() async throws {
        let calls = Sources.Locked(0)
        // The second rests first (it timed out alone), then the first fails during the next word.
        let sources = try Sources(secondAnswer: {
            if calls.withLock({ $0 }) < 2 { throw URLError(.timedOut) }
            return (200, Data("mp3".utf8))
        }, first: {
            calls.withLock { $0 += 1 }
            if calls.withLock({ $0 }) == 1 { return (404, Data()) }
            throw URLError(.timedOut)
        })
        guard case .unavailable = await sources.audio.wordAudio(term: "猫", reading: "ねこ") else {
            Issue.record("the second timed out"); return
        }
        sources.asked.withLock { $0.removeAll() }
        // The first is asked (the second rests and is left out); it fails too, which
        // doesn't bring the second back into this word.
        guard case .unavailable = await sources.audio.wordAudio(term: "犬", reading: "いぬ") else {
            Issue.record("the second is left out, the first failed"); return
        }
        #expect(sources.asked.withLock { $0 } == ["first.local"])
        // Now both rest, so both are asked: the second answers.
        _ = sources.takeFirstAsks()
        #expect(await sources.audio.wordAudio(term: "鳥", reading: "とり") == Self.clip)
        #expect(sources.takeFirstAsks() == 1)
    }

    /// A cancelled request (another word tapped) says nothing about the source.
    @Test @MainActor func aCancelledRequestKeepsTheRest() async throws {
        let calls = Sources.Locked(0)
        let sources = try Sources {
            calls.withLock { $0 += 1 }
            throw URLError(calls.withLock { $0 } == 1 ? .timedOut : .cancelled)
        }
        _ = await sources.audio.wordAudio(term: "猫", reading: "ねこ")
        sources.audio.play(term: "食べる", reading: "たべる", askingEverySource: true)
        try await sources.waitForPlay()
        _ = sources.takeFirstAsks()
        #expect(await sources.audio.wordAudio(term: "犬", reading: "いぬ") == Self.clip)
        #expect(sources.takeFirstAsks() == 0)
    }

    /// Edited or turned on, a source is asked again at once.
    @Test @MainActor func savingASourceEndsItsRest() async throws {
        let sources = try Sources { throw URLError(.timedOut) }
        _ = await sources.audio.wordAudio(term: "猫", reading: "ねこ")
        _ = sources.takeFirstAsks()
        try sources.audio.save(try #require(try sources.audio.sources().first))
        _ = await sources.audio.wordAudio(term: "犬", reading: "いぬ")
        #expect(sources.takeFirstAsks() == 1)
    }

    @Test func keysAreMaskedAndSplitOut() {
        let template = "https://audio.example.com/?term={term}&reading={reading}&apiKey=abc123"
        #expect(AudioSourceKeys.masked(template) == "https://audio.example.com/?term={term}&reading={reading}&apiKey=••••")
        #expect(AudioSourceKeys.hasSecret(template))
        #expect(!AudioSourceKeys.hasSecret("http://host:5050/?term={term}&reading={reading}"))
        #expect(AudioSourceKeys.masked("https://x.test/a?api_key=1&token=2") == "https://x.test/a?api_key=••••&token=••••")
        let split = AudioSourceKeys.split(template) { "k1" }
        #expect(split.template == "https://audio.example.com/?term={term}&reading={reading}&apiKey={key:k1}")
        #expect(split.keys == ["k1": "abc123"])
        #expect(AudioSourceKeys.masked(split.template) == AudioSourceKeys.masked(template))
        #expect(AudioSourceKeys.split(split.template).keys.isEmpty)
        #expect(AudioSourceKeys.filled(split.template, keys: split.keys) == template)
    }

    /// Keys go to the secret store; the database only has placeholders, and lookups still use the key.
    @Test @MainActor func keysAreKeptInTheSecretStore() async throws {
        let database = try AppDatabase.inMemory()
        let secrets = InMemorySecretStore()
        let audio = AudioService(database: database, secrets: secrets)
        // Saved before keys went to the Keychain: moved at the next launch.
        let old = AudioSourceRecord(kind: .url, name: "Ultimate", template: "https://audio.test/{term}.mp3?apiKey=abc123")
        try await database.writer.write { db in
            var saved = old
            try saved.save(db)
        }
        try audio.moveKeysToKeychain()
        let source = try #require(try audio.sources().first)
        #expect(!source.template.contains("abc123"))
        #expect(try #require(try secrets.secret(for: .audioSourceKeys)).contains("abc123"))
        #expect(audio.editableTemplate(source) == old.template)
        let urls = await audio.candidates(source, term: "猫", reading: "ねこ")
        #expect(urls.first?.absoluteString.hasSuffix("apiKey=abc123") == true)
        // Deleting the source forgets its key.
        try audio.delete(ids: [try #require(source.id)])
        #expect(try secrets.secret(for: .audioSourceKeys) == nil)
    }
}

@Suite @MainActor struct LookupServiceTests {
    func makeService() async throws -> LookupService {
        let database = try AppDatabase.inMemory()
        let library = DictionaryLibrary(database: database, directory: FileManager.default.temporaryDirectory.appending(path: "lookup-\(UUID().uuidString)"))
        var builder = TestDictionaryBuilder(title: "Terms")
        builder.terms = [
            .init("食べる", "たべる", rules: "v1", glossary: ["to eat"]),
            .init("映画", "えいが", glossary: ["movie"]),
            .init("コーヒー", "コーヒー", glossary: ["coffee"]),
        ]
        builder.styles = "span { color: red; }"
        try await library.importDictionary(at: try builder.write())
        let service = LookupService(library: library, audio: AudioService(database: database))
        try await service.reload()
        return service
    }

    /// A tap shows as many results as Hachidori (32), not the engine's default 16.
    @Test func aTapShowsHachidorisThirtyTwoResults() async throws {
        let database = try AppDatabase.inMemory()
        let library = DictionaryLibrary(database: database, directory: FileManager.default.temporaryDirectory.appending(path: "results-\(UUID().uuidString)"))
        var builder = TestDictionaryBuilder(title: "Terms")
        builder.terms = (0..<40).map { .init(String(UnicodeScalar(0x4E00 + $0)!), "か", glossary: ["entry \($0)"]) }
        try await library.importDictionary(at: try builder.write())
        let service = LookupService(library: library, audio: AudioService(database: database))
        try await service.reload()
        #expect(await service.lookup(text: "か", utf16Offset: 0).results.count == 32)
    }

    /// A card's extra senses come only from the same word: another dictionary's entry under a
    /// different reading of the same spelling is its own result and never joins the card.
    @Test func cardSensesComeOnlyFromTheSameWordAndReading() async throws {
        let database = try AppDatabase.inMemory()
        let library = DictionaryLibrary(database: database, directory: FileManager.default.temporaryDirectory.appending(path: "senses-\(UUID().uuidString)"))
        var first = TestDictionaryBuilder(title: "First")
        first.terms = [.init("風呂", "ふろ", glossary: ["a bath"])]
        var second = TestDictionaryBuilder(title: "Second")
        second.terms = [
            .init("風呂", "ぶろ", glossary: ["wrong reading"], score: 10),
            .init("風呂", "ふろ", glossary: ["bathing", "bathtub"]),
            .init("風呂場", "ふろば", glossary: ["bathroom (compound)"]),
        ]
        try await library.importDictionary(at: try first.write())
        try await library.importDictionary(at: try second.write())
        let service = LookupService(library: library, audio: AudioService(database: database))
        try await service.reload()
        let page = await service.lookup(text: "風呂に入る", utf16Offset: 0)
        let furo = try #require(page.results.first { $0.expression == "風呂" && $0.reading == "ふろ" })
        let card = MiningService.card(for: furo, sentence: nil, miscInfo: nil, settings: .default, allowDuplicate: false)
        #expect(card.content[.shortDefinition] == "1. a bath<br>2. bathing; bathtub")
    }

    @Test func tapLooksUpFromTheTappedCharacterAndKeepsTheSentence() async throws {
        let service = try await makeService()
        let text = "昨日、映画を見た。そして寿司を食べさせられなかった。"
        let page = await service.lookup(text: text, utf16Offset: 15)
        #expect(page.results.first?.expression == "食べる")
        #expect(page.query == "食べさせられなかった")
        #expect(page.sentence == "そして寿司を食べさせられなかった。")
        #expect(service.styles["Terms"] == "span { color: red; }")
    }

    /// Manga OCR gives a vertical ー as 一: the word is still found, and the sentence and the
    /// highlight keep the text as written.
    @Test func aLongVowelLookalikeAfterKatakanaFindsTheWord() async throws {
        let service = try await makeService()
        let text = "熱いコ一ヒ一を。"
        let page = await service.lookup(text: text, utf16Offset: 2, keepsSource: true)
        #expect(page.results.first?.expression == "コーヒー")
        #expect(page.source?.utf16Length == 4)
        #expect(page.sentence == text)
    }

    /// The popup shows the results only: the tapped sentence stays with the page (for the line's
    /// or manga page's mark, and for mining) but isn't drawn above them.
    @Test func thePopupDoesntShowTheSentence() async throws {
        let service = try await makeService()
        let page = await service.lookup(text: "昨日映画を見た", utf16Offset: 2, keepsSource: true)
        #expect(page.source?.text == "昨日映画を見た" && page.sentence == "昨日映画を見た")
        let html = service.document(for: page)
        #expect(!html.contains(#"class="source""#) && !html.contains("<mark>"))
        #expect(!html.contains("昨日映画を見た"), "the sentence isn't drawn anywhere in the popup")
        #expect(html.contains("movie"), "the results are")
    }

    /// With no dictionary at all, a tap says so instead of "No results"; with dictionaries, a word
    /// they don't have still gets "No results".
    @Test func aLookupWithNoDictionariesSaysHowToGetOne() async throws {
        let database = try AppDatabase.inMemory()
        let library = DictionaryLibrary(database: database, directory: FileManager.default.temporaryDirectory.appending(path: "none-\(UUID().uuidString)"))
        let empty = LookupService(library: library, audio: AudioService(database: database))
        try await empty.reload()
        let none = empty.document(for: await empty.lookup(text: "映画を見た", utf16Offset: 0))
        #expect(none.contains("No dictionaries yet") && !none.contains("No results"))

        let service = try await makeService()
        let missing = service.document(for: await service.lookup(text: "犬が", utf16Offset: 0))
        #expect(missing.contains("No results") && !missing.contains("No dictionaries yet"))
    }

    @Test func lookupsWithResultsAreCountedForStats() async throws {
        let service = try await makeService()
        let log = ActivityLog(database: try AppDatabase.inMemory())
        service.activity = log
        _ = await service.lookup(text: "映画", utf16Offset: 0)
        _ = await service.lookup(text: "xyz", utf16Offset: 0)
        _ = await service.search("映画")
        #expect(try log.lookupDates().count == 1, "taps that found something; not searches")
    }

    @Test func historyRecordsMostRecentFirstWithoutDuplicates() async throws {
        let service = try await makeService()
        _ = await service.lookup(text: "映画", utf16Offset: 0)
        _ = await service.lookup(text: "食べた", utf16Offset: 0)
        _ = await service.lookup(text: "映画", utf16Offset: 0)
        var iterator = service.observeHistory().makeAsyncIterator()
        let history = try #require(try await iterator.next())
        #expect(history.map(\.expression) == ["映画", "食べる"])
        service.clearHistory()
        #expect(try await iterator.next()?.isEmpty == true)
    }

    /// Hachidori's lookup counts: +1 for the first result's headword per visit (a tap, a link,
    /// a submitted search); searching as you type doesn't count.
    @Test func lookupsAreCountedByHeadwordOncePerVisit() async throws {
        let service = try await makeService()
        let tap = await service.lookup(text: "食べた", utf16Offset: 0)
        #expect(tap.lookupCount == 1)
        #expect(await service.lookup(text: "食べさせる", utf16Offset: 0).lookupCount == 2, "counted by headword, not the tapped text")
        let typed = await service.search("食べる")
        #expect(typed.lookupCount == nil)
        #expect(await service.recordSearch(typed) == 3)
        #expect(await service.lookup(text: "xyz", utf16Offset: 0).lookupCount == nil, "misses don't count")
        #expect(try service.counts.count(term: "食べる", reading: "たべる") == 3)
    }

    @Test func turningCountsOffStopsCountingAndHidesTheChip() async throws {
        let service = try await makeService()
        let counted = await service.lookup(text: "映画", utf16Offset: 0)
        #expect(service.document(for: counted).contains("Looked up 1 time<"))
        service.setShowsLookupCounts(false)
        let page = await service.lookup(text: "映画", utf16Offset: 0)
        #expect(page.lookupCount == nil)
        #expect(!service.document(for: page).contains(#"class="lookup-count""#))
        #expect(try service.counts.count(term: "映画", reading: "えいが") == 1, "past counts are kept")
        #expect(try !service.counts.settings().showLookupCounts)
    }

    /// Hachidori's Background opacity: 85 % by default, from the shared settings.
    @Test func theBackgroundOpacityReachesThePage() async throws {
        let service = try await makeService()
        let page = await service.search("映画")
        #expect(service.document(for: page).contains("--popup-opacity: 85%;"))
        service.updatePopupSettings { $0.backgroundOpacityPercent = 40 }
        #expect(service.document(for: page).contains("--popup-opacity: 40%;"))
        #expect(try service.counts.settings().backgroundOpacityPercent == 40)
    }

    /// The text halo: full at 0 % opacity, gone by 70 %; the page gets it even when the app
    /// draws the background natively.
    @Test func theTextHaloFadesWithOpacity() async throws {
        #expect(LookupService.haloStrength(opacityPercent: 0) == 1)
        #expect(LookupService.haloStrength(opacityPercent: 35) == 0.5)
        #expect(LookupService.haloStrength(opacityPercent: 70) == 0)
        #expect(LookupService.haloStrength(opacityPercent: 85) == 0)
        let service = try await makeService()
        let page = await service.search("映画")
        #expect(service.document(for: page).contains("--popup-halo: 0.000;"), "85 % by default: no halo")
        service.updatePopupSettings { $0.backgroundOpacityPercent = 0 }
        #expect(service.document(for: page, nativeBackground: true).contains("--popup-opacity: 0%; --popup-halo: 1.000;"))
    }

    @Test func searchFindsTypedText() async throws {
        let service = try await makeService()
        #expect(await service.search(" 食べた ").results.first?.expression == "食べる")
        #expect(await service.search("").results.isEmpty)
    }

    @Test func popupStackPushesAndGoesBack() {
        let model = LookupPopupModel()
        model.show(LookupResultPage(query: "a", results: []))
        model.push(LookupResultPage(query: "b", results: []))
        #expect(model.canGoBack)
        #expect(model.current?.query == "b")
        model.back()
        #expect(model.current?.query == "a")
        #expect(!model.canGoBack)
    }
}
