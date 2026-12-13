import Core
import Foundation
import Testing

@Suite struct AudioMarkStoreTests {
    final class Clock: @unchecked Sendable {
        var date = Date(timeIntervalSince1970: 1_793_400_000)
    }

    func mark(_ time: Double, at date: Date) -> AudioMark {
        AudioMark(itemId: "show", episodeId: "ep", showTitle: "まいにち雑談ラジオ", episodeTitle: "#312", time: time,
                  createdAt: date, source: .shortcut)
    }

    @Test func newestFirstAndClear() throws {
        let clock = Clock()
        let store = AudioMarkStore(database: try AppDatabase.inMemory(), now: { clock.date })
        let first = try store.add(mark(801, at: clock.date))
        try store.add(mark(807, at: clock.date.addingTimeInterval(5)))
        #expect(try store.marks().map(\.time) == [807, 801])
        #expect(try store.marks().first?.key == "show/ep")
        let book = AudioMark(itemId: "book", episodeId: "", showTitle: "著者", episodeTitle: "本", time: 3, createdAt: clock.date, source: .player)
        #expect(book.key == "book", "a book has no episode")
        try store.remove(first.id!)
        #expect(try store.marks().map(\.time) == [807])
    }

    /// A mark from a newer version (through Sync with iCloud) with a source this one doesn't
    /// know still loads, with the rest of the list, and keeps its source in the database.
    @Test func aSourceFromANewerVersionDoesntHideTheList() throws {
        let clock = Clock()
        let database = try AppDatabase.inMemory()
        let store = AudioMarkStore(database: database, now: { clock.date })
        let saved = try store.add(mark(801, at: clock.date))
        try store.add(mark(807, at: clock.date.addingTimeInterval(5)))
        try database.writer.write { try $0.execute(sql: "UPDATE audioMark SET source = 'somethingNew' WHERE id = ?", arguments: [saved.id!]) }
        #expect(try store.marks().map(\.time) == [807, 801])
        try store.setNote(saved.id!, "メモ")
        let source = try database.reader.read { try String.fetchOne($0, sql: "SELECT source FROM audioMark WHERE id = ?", arguments: [saved.id!]) }
        #expect(source == "somethingNew")
    }

    /// A note is kept trimmed and capped; an empty one clears it; a new mark has none.
    @Test func notesAreSavedTrimmedAndCapped() throws {
        let clock = Clock()
        let store = AudioMarkStore(database: try AppDatabase.inMemory(), now: { clock.date })
        let saved = try store.add(mark(801, at: clock.date))
        #expect(try store.marks().first?.note == nil)
        try store.setNote(saved.id!, "  いい表現。後で調べる\n")
        #expect(try store.marks().first?.note == "いい表現。後で調べる")
        try store.setNote(saved.id!, String(repeating: "あ", count: AudioMark.noteLimit + 50))
        #expect(try store.marks().first?.note?.count == AudioMark.noteLimit)
        try store.setNote(saved.id!, "   ")
        #expect(try store.marks().first?.note == nil, "blank clears it")
    }

    @Test func minedMarksStayADayAndUndoBringsThemBack() throws {
        let clock = Clock()
        let store = AudioMarkStore(database: try AppDatabase.inMemory(), now: { clock.date })
        let mined = try store.add(mark(801, at: clock.date))
        let undone = try store.add(mark(900, at: clock.date))
        try store.setMined(mined.id!, word: "合議", jobId: 7)
        try store.setMined(undone.id!, word: "仕組み", jobId: 8)
        try store.setUnmined(jobId: 8)
        let marks = try store.marks()
        #expect(marks.first { $0.id == mined.id }?.minedWord == "合議")
        #expect(marks.first { $0.id == undone.id }?.isMined == false)

        clock.date = clock.date.addingTimeInterval(AudioMarkStore.minedKeptFor + 60)
        #expect(try store.marks().map(\.id) == [undone.id])
        try store.pruneMined()
        #expect(try store.marks().count == 1)
    }

    @Test func readAlongPairsAndTheirAlignment() throws {
        let store = ReadAlongStore(database: try AppDatabase.inMemory())
        #expect(try store.pair(chapterId: 7) == nil)
        try store.pair(ReadAlongPair(chapterId: 7, itemId: "book", bookTitle: "森の灯り", createdAt: Date(timeIntervalSince1970: 0)))
        try store.saveAlignment(chapterId: 7, cues: Data("[]".utf8), version: 1, fingerprint: "f", matched: 9, total: 10, at: Date(timeIntervalSince1970: 5),
                                model: "anime-whisper", kaku: "1.7.0", transcribedAt: Date(timeIntervalSince1970: 3))
        let pair = try #require(try store.pair(chapterId: 7))
        #expect(pair.itemId == "book" && pair.cues == Data("[]".utf8) && pair.matchedSentences == 9 && pair.alignmentVersion == 1)
        #expect(pair.transcriptModel == "anime-whisper" && pair.transcriptKaku == "1.7.0" && pair.transcribedAt == Date(timeIntervalSince1970: 3))
        // Pairing again (another book) starts without an alignment.
        try store.pair(ReadAlongPair(chapterId: 7, itemId: "other", bookTitle: "別", createdAt: .now))
        #expect(try store.pair(chapterId: 7)?.cues == nil)
        #expect(try store.pair(chapterId: 7)?.transcriptModel == nil, "nor the old transcript's source")
        try store.unpair(chapterId: 7)
        #expect(try store.pair(chapterId: 7) == nil)
    }
}
