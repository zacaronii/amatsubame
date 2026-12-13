import Core
import Foundation

/// Word audio for a card: the file and its extension.
public struct AudioClip: Sendable, Equatable {
    public var data: Data
    public var fileExtension: String

    public init(data: Data, fileExtension: String) {
        self.data = data
        self.fileExtension = fileExtension
    }
}

/// What looking up a card's word audio found.
public enum WordAudio: Sendable, Equatable {
    case clip(AudioClip)
    /// No source has audio for the word.
    case none
    /// A source couldn't answer (timed out, unreachable, a server error) and none had it.
    case unavailable(String)
}

/// Delivers mined cards to AnkiConnect.
public struct AnkiNoteHandler: OutboxHandler {
    public let kind = OutboxJobKind.ankiNote
    /// Built per send so changes in Settings take effect; nil when AnkiConnect isn't set up.
    let makeClient: @Sendable () throws -> AnkiConnectClient?
    let settings: @Sendable () throws -> AnkiSettings
    let fetchAudio: @Sendable (_ term: String, _ reading: String) async -> WordAudio
    let minedWords: MinedWordStore
    let syncScheduler: AnkiSyncScheduler?
    /// Field names per note type, read once per launch.
    private let fieldNames = FieldNameCache()
    /// Tries with the audio sources failing before the card goes without word audio.
    static let audioAttempts = 3

    public init(
        makeClient: @escaping @Sendable () throws -> AnkiConnectClient?,
        settings: @escaping @Sendable () throws -> AnkiSettings,
        wordAudio: @escaping @Sendable (_ term: String, _ reading: String) async -> WordAudio,
        minedWords: MinedWordStore,
        syncScheduler: AnkiSyncScheduler? = nil
    ) {
        self.makeClient = makeClient
        self.settings = settings
        self.fetchAudio = wordAudio
        self.minedWords = minedWords
        self.syncScheduler = syncScheduler
    }

    /// With audio that's either found or not (nil): never "couldn't be fetched".
    public init(
        makeClient: @escaping @Sendable () throws -> AnkiConnectClient?,
        settings: @escaping @Sendable () throws -> AnkiSettings,
        fetchAudio: @escaping @Sendable (_ term: String, _ reading: String) async -> AudioClip?,
        minedWords: MinedWordStore,
        syncScheduler: AnkiSyncScheduler? = nil
    ) {
        self.init(makeClient: makeClient, settings: settings,
                  wordAudio: { await fetchAudio($0, $1).map(WordAudio.clip) ?? .none },
                  minedWords: minedWords, syncScheduler: syncScheduler)
    }

    public func send(_ job: OutboxJob, media: [(field: String, url: URL)]) async throws {
        let card: MinedCard
        do {
            card = try job.decodePayload(MinedCard.self)
        } catch {
            throw OutboxPermanentFailure("Unreadable card: \(error.localizedDescription)")
        }
        guard let client = try makeClient() else {
            throw ConnectionError.message("AnkiConnect isn't set up.")
        }
        let fields = try await fieldNames.names(for: card.noteType) {
            do {
                return try await client.modelFieldNames(card.noteType)
            } catch {
                if case .message(let text)? = error as? ConnectionError, text.localizedCaseInsensitiveContains("not found") {
                    throw OutboxPermanentFailure("Anki has no note type named “\(card.noteType)”.")
                }
                throw error
            }
        }
        let mapping = try settings().fields.filter { fields.contains($0.key) }
        // Word audio first: when its sources fail, the card waits for another try before
        // anything is uploaded. After `audioAttempts` it goes without, and the queue says so.
        var clip: AudioClip?
        var notice: String?
        if card.wantsAudio, mapping.values.contains(.slot(.audio)) {
            switch await fetchAudio(card.expression, card.reading) {
            case .clip(let found): clip = found
            case .none: break
            case .unavailable(let reason):
                // Only tries that failed on the audio count (not Anki being away, say).
                let audioTry = Self.audioTry(after: job.lastError) + 1
                guard audioTry >= Self.audioAttempts else {
                    throw ConnectionError.message(Self.audioFailure(try: audioTry, reason: reason))
                }
                notice = "Sent without word audio: \(reason)"
            }
        }
        // Upload media only when a field shows it; the note then references the stored names.
        var pictureFile: String?
        if mapping.values.contains(.slot(.picture)), let item = media.first(where: { $0.field == MinedCard.pictureMedia }) {
            pictureFile = try await client.storeMediaFile(try Data(contentsOf: item.url), filename: Self.mediaFilename(item.url))
        }
        var sentenceAudioFile: String?
        if mapping.values.contains(.slot(.sentenceAudio)),
           let item = media.first(where: { $0.field == MinedCard.sentenceAudioMedia }) {
            sentenceAudioFile = try await client.storeMediaFile(try Data(contentsOf: item.url), filename: Self.mediaFilename(item.url))
        }
        var audioFile: String?
        if let clip {
            audioFile = try await client.storeMediaFile(
                clip.data, filename: Self.audioFilename(expression: card.expression, reading: card.reading, fileExtension: clip.fileExtension)
            )
        }

        let built: AnkiNoteBuilder.Result
        do {
            built = try AnkiNoteBuilder.note(for: card, mapping: mapping, fieldNames: fields, pictureFile: pictureFile, audioFile: audioFile,
                                           sentenceAudioFile: sentenceAudioFile)
        } catch let error as AnkiNoteBuilder.BuildError {
            throw OutboxPermanentFailure(error.localizedDescription)
        }
        do throws(AnkiAddNoteError) {
            do throws(AnkiAddNoteError) {
                _ = try await client.addNote(built.note)
            } catch .duplicate where !built.note.options.allowDuplicate {
                // Anki compares the first field only: the same spelling with another reading
                // (辛い からい / つらい) is a word of its own, added beside the other.
                guard try await !deckHasReading(card, note: built.note, mapping: mapping, fieldNames: fields, client: client) else {
                    throw AnkiAddNoteError.duplicate
                }
                var again = built.note
                again.options.allowDuplicate = true
                _ = try await client.addNote(again)
            }
        } catch .duplicate {
            // Mark it so the popup shows it's already there.
            try? minedWords.markInAnki(expression: card.expression, reading: card.reading)
            throw OutboxPermanentFailure(AnkiAddNoteError.duplicate.localizedDescription)
        } catch .rejected(let detail) {
            if detail.localizedCaseInsensitiveContains("model") || detail.localizedCaseInsensitiveContains("field") {
                await fieldNames.forget(card.noteType)
            }
            throw OutboxPermanentFailure(AnkiAddNoteError.rejected(detail).localizedDescription)
        } catch .connection(let error) {
            throw error
        }
        try? minedWords.markInAnki(expression: card.expression, reading: card.reading)
        await syncScheduler?.cardAdded()
        if let notice { throw OutboxSentWithNotice(notice) }
    }

    /// The error a try that failed on the word audio leaves, numbered so the next try knows
    /// how many came before it (the job's own count includes other failures).
    static func audioFailure(try number: Int, reason: String) -> String {
        "Word audio couldn't be fetched (try \(number) of \(audioAttempts)): \(reason)"
    }

    /// How many tries in a row failed on the word audio, from the last one's error (0: it
    /// failed otherwise, or this is the first).
    static func audioTry(after lastError: String?) -> Int {
        guard let lastError, lastError.hasPrefix("Word audio couldn't be fetched (try "),
              let number = Int(lastError.dropFirst("Word audio couldn't be fetched (try ".count).prefix { $0.isNumber }) else { return 0 }
        return number
    }

    /// Whether a note in the card's deck with the same first field has the card's reading too.
    /// True when it can't be told (no reading field mapped, a note without it or with it empty,
    /// a card without a reading, a refused search), so
    /// "already in Anki" stays the answer then.
    private func deckHasReading(_ card: MinedCard, note: AnkiNote, mapping: [String: AnkiFieldSource], fieldNames: [String],
                                client: AnkiConnectClient) async throws(AnkiAddNoteError) -> Bool {
        guard let first = fieldNames.first, let word = note.fields[first], !word.isEmpty,
              let readingField = mapping.first(where: { $0.value == .slot(.reading) })?.key else { return true }
        do {
            let ids = try await client.findNotes(Self.searchTerm("deck:\(note.deckName)") + " " + Self.searchTerm("\(first):\(word)"))
            guard !ids.isEmpty else { return true }
            let reading = Self.plain(card.reading)
            guard !reading.isEmpty else { return true } // a kana word with no reading of its own
            return try await client.notesInfo(ids).contains { info in
                guard let value = info.fields[readingField]?.value else { return true }
                let theirs = Self.plain(value)
                return theirs.isEmpty || theirs == reading
            }
        } catch .message, .unexpectedResponse {
            return true // AnkiConnect (or a proxy) refused the search: it can't be told.
        } catch {
            throw .connection(error)
        }
    }

    /// One term of an Anki search, quoted, with its wildcards taken literally.
    static func searchTerm(_ text: String) -> String {
        var escaped = ""
        for character in text {
            if "\\\"*_".contains(character) { escaped.append("\\") }
            escaped.append(character)
        }
        return "\"\(escaped)\""
    }

    /// A reading as compared: without HTML tags and spaces, katakana as hiragana (ツライ is つらい).
    static func plain(_ value: String) -> String {
        let text = value.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: "")
            .filter { !$0.isWhitespace }
        return text.applyingTransform(.hiraganaToKatakana, reverse: true) ?? text
    }

    /// Stable per word, so mining the same word twice reuses one media file.
    static func audioFilename(expression: String, reading: String, fileExtension: String) -> String {
        var hasher = StableHash()
        hasher.combine(expression + "|" + reading)
        return safeFilename("amatsubame_audio_\(hasher.hex).\(fileExtension)")
    }

    /// `amatsubame_<outbox file name>` with only `[a-z0-9_.]`.
    static func mediaFilename(_ file: URL) -> String {
        safeFilename("amatsubame_\(file.lastPathComponent)")
    }

    /// Media names Anki and AnkiConnect-compatible proxies keep as sent: some proxies store files
    /// under a lowercased name without saying so, so names are lowercase letters, digits, `_` and `.` only.
    static func safeFilename(_ name: String) -> String {
        String(name.lowercased().unicodeScalars.filter { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "." })
    }
}

actor FieldNameCache {
    private var names: [String: [String]] = [:]

    func names(for noteType: String, fetch: @Sendable () async throws -> [String]) async throws -> [String] {
        if let cached = names[noteType] { return cached }
        let fetched = try await fetch()
        names[noteType] = fetched
        return fetched
    }

    func forget(_ noteType: String) {
        names[noteType] = nil
    }
}

/// FNV-1a, for filenames that must not change between launches (unlike `Hasher`).
struct StableHash {
    private var value: UInt64 = 0xcbf29ce484222325

    mutating func combine(_ text: String) {
        for byte in text.utf8 {
            value ^= UInt64(byte)
            value &*= 0x100000001b3
        }
    }

    var hex: String { String(format: "%016llx", value) }
}
