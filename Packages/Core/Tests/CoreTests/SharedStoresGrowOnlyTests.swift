import Foundation
import GRDB
import Testing
@testable import Core

/// Shared stores only grow (docs/shared.md): the apps are released one at a time, so an older
/// version of one app reads what a newer version of another wrote. These tests hold what's shared
/// to the shape it has had: the shared setup's tables (`SharedSetup.tables` and the AnkiConnect
/// row's `serverAccount`) and the files written to iCloud (Stats, synced records) and the App Group
/// (the setup's origin).
///
/// When one fails:
/// - "removed or renamed" / "changed": an older app would read a column or key that isn't there
///   any more, or isn't what it was. Put it back, and add a new one instead.
/// - "new": add the line it prints to `SharedSchema.lines`, never removing or editing one. A new
///   column in a shared table needs a default (or must allow NULL), or an older app's inserts fail.
@Suite struct SharedStoresGrowOnlyTests {
    /// Every column of the shared tables, as `PRAGMA table_info` gives it.
    static func currentSchema() throws -> [String: String] {
        let database = try AppDatabase.inMemory()
        return try database.reader.read { db in
            var lines: [String: String] = [:]
            for table in SharedSchema.tables {
                for row in try Row.fetchAll(db, sql: "PRAGMA table_info(\(table.quotedDatabaseIdentifier))") {
                    let name: String = row["name"]
                    let type: String = row["type"]
                    let notNull: Bool = row["notnull"]
                    let defaultValue: String? = row["dflt_value"]
                    let primaryKey: Int = row["pk"]
                    let key = "\(table).\(name)"
                    lines[key] = "\(key) \(type.isEmpty ? "-" : type)\(notNull ? " notnull" : "")"
                        + "\(defaultValue.map { " default=\($0)" } ?? "")\(primaryKey > 0 ? " pk" : "")"
                }
            }
            return lines
        }
    }

    static func key(_ line: String) -> String { String(line.split(separator: " ")[0]) }

    @Test func everySharedTableIsListed() {
        #expect(Set(SharedSetup.tables + ["serverAccount"]) == Set(SharedSchema.tables),
                "SharedSchema.tables must be SharedSetup.tables plus serverAccount")
    }

    @Test func noSharedColumnIsRemovedRenamedOrChanged() throws {
        let current = try Self.currentSchema()
        for line in SharedSchema.lines {
            let key = Self.key(line)
            guard let now = current[key] else {
                Issue.record("\(key) was removed or renamed: older apps still read it (shared stores only grow).")
                continue
            }
            #expect(now == line, "\(key) changed from \"\(line)\" to \"\(now)\": older apps still read it as it was.")
        }
    }

    @Test func aNewSharedColumnIsListedAndOlderAppsCanStillInsert() throws {
        let current = try Self.currentSchema()
        let known = Set(SharedSchema.lines.map(Self.key))
        let new = current.filter { !known.contains($0.key) }.values.sorted()
        for line in new {
            let required = line.contains(" notnull") && !line.contains(" default=") && !line.hasSuffix(" pk")
            #expect(!required, "\(line): a new column in a shared table needs a default or must allow NULL, or older apps' inserts fail.")
        }
        #expect(new.isEmpty, "New shared columns: add these lines to SharedSchema.lines (never remove or edit one):\n\(new.joined(separator: "\n"))")
    }

    // MARK: Files

    /// The keys of a JSON value, nested ones as "a.b" (array elements as "a[]").
    static func keys(_ value: Any, _ prefix: String = "") -> Set<String> {
        if let object = value as? [String: Any] {
            return object.reduce(into: Set<String>()) { result, entry in
                let path = prefix.isEmpty ? entry.key : "\(prefix).\(entry.key)"
                result.insert(path)
                result.formUnion(keys(entry.value, path))
            }
        }
        if let array = value as? [Any] {
            return array.reduce(into: Set<String>()) { $0.formUnion(keys($1, "\(prefix)[]")) }
        }
        return []
    }

    /// A file as the first version wrote it still reads, and what's written now still has every
    /// key it had: an older app reads the new file.
    func checkFile<File: Codable>(_ type: File.Type, _ json: String) throws {
        let file = try JSONDecoder().decode(type, from: Data(json.utf8))
        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(file))
        let original = try JSONSerialization.jsonObject(with: Data(json.utf8))
        let missing = Self.keys(original).subtracting(Self.keys(written))
        #expect(missing.isEmpty, "\(type) no longer writes \(missing.sorted()): older apps still read them (shared stores only grow).")
    }

    @Test func statsFilesKeepTheirShape() throws {
        try checkFile(StatsSyncFile.self, """
        {"version": 1, "device": "d1", "month": "2026-11",
         "sessions": [{"kind": "reading", "seriesKey": "s", "seriesTitle": "S", "itemKey": "i",
                       "start": 1793520000, "end": 1793520600, "characters": 1200, "pages": 0, "seconds": 600}],
         "lookups": [1793520100]}
        """)
    }

    @Test func syncedRecordFilesKeepTheirShape() throws {
        try checkFile(RecordSyncFile.self, """
        {"version": 1, "app": "kiku", "device": "d1",
         "records": [{"id": "a", "value": "{\\"x\\":1}", "editedAt": 1793520000000, "deleted": false},
                     {"id": "b", "editedAt": 1793520000001, "deleted": true}]}
        """)
    }

    @Test func theSetupsOriginKeepsItsShape() throws {
        try checkFile(SharedSetup.Origin.self, #"{"app": "yomu", "date": 788000000}"#)
    }
}

/// The shared tables' columns as released: add lines, never remove or edit one.
enum SharedSchema {
    static let tables = ["dictionary", "dictionarySource", "dictionarySettings", "audioSource", "ankiSettings", "minedWord",
                         "lookupCount", "popupSettings", "hachidoriSettings", "wordStatus",
                         "characterCast", "characterNameMatch", "characterNameOpenSeries", "characterNameSettings",
                         "serverAccount"]

    static let lines: [String] = [
        "ankiSettings.id INTEGER pk",
        "ankiSettings.settings BLOB notnull",
        "audioSource.enabled BOOLEAN notnull default=1",
        "audioSource.id INTEGER pk",
        "audioSource.kind TEXT notnull",
        "audioSource.name TEXT notnull",
        "audioSource.sortOrder INTEGER notnull",
        "audioSource.template TEXT notnull",
        "characterCast.characters BLOB notnull",
        "characterCast.fetchedAt DATETIME notnull",
        "characterCast.mediaKey TEXT notnull pk",
        "characterCast.title TEXT notnull",
        "characterNameMatch.matchedAt DATETIME notnull",
        "characterNameMatch.mediaKey TEXT",
        "characterNameMatch.seriesKey TEXT notnull pk",
        "characterNameMatch.source TEXT notnull",
        "characterNameMatch.title TEXT notnull",
        "characterNameOpenSeries.app TEXT notnull pk",
        "characterNameOpenSeries.openedAt DATETIME notnull",
        "characterNameOpenSeries.seriesKey TEXT notnull",
        "characterNameSettings.enabled BOOLEAN notnull default=1",
        "characterNameSettings.id INTEGER pk",
        "dictionary.attribution TEXT",
        "dictionary.bytes INTEGER notnull",
        "dictionary.enabled BOOLEAN notnull default=1",
        "dictionary.folder TEXT",
        "dictionary.hasFrequencies BOOLEAN notnull",
        "dictionary.hasKanji BOOLEAN notnull",
        "dictionary.hasPitches BOOLEAN notnull",
        "dictionary.hasTerms BOOLEAN notnull",
        "dictionary.id TEXT notnull pk",
        "dictionary.importedAt DATETIME notnull",
        "dictionary.kanjiCount INTEGER notnull",
        "dictionary.mediaCount INTEGER notnull",
        "dictionary.metaCount INTEGER notnull",
        "dictionary.revision TEXT",
        "dictionary.sortOrder INTEGER notnull",
        "dictionary.termCount INTEGER notnull",
        "dictionary.title TEXT notnull",
        "dictionarySettings.autoUpdate BOOLEAN notnull default=1",
        "dictionarySettings.frequencySortOrder TEXT",
        "dictionarySettings.frequencySortTitle TEXT",
        "dictionarySettings.id INTEGER pk",
        "dictionarySettings.lastUpdateCheck DATETIME",
        "dictionarySettings.removedRecommended TEXT notnull default='[]'",
        "dictionarySource.catalogId TEXT",
        "dictionarySource.checkedAt DATETIME",
        "dictionarySource.dictionaryId TEXT notnull pk",
        "dictionarySource.downloadUrl TEXT",
        "dictionarySource.indexUrl TEXT",
        "dictionarySource.isUpdatable BOOLEAN notnull default=0",
        "dictionarySource.undeliveredRevision TEXT",
        "hachidoriSettings.address TEXT notnull default=''",
        "hachidoriSettings.enabled BOOLEAN notnull default=0",
        "hachidoriSettings.id INTEGER pk",
        "lookupCount.firstLookedUpAt DATETIME notnull",
        "lookupCount.lastLookedUpAt DATETIME notnull",
        "lookupCount.lookupCount INTEGER notnull",
        "lookupCount.reading TEXT notnull pk",
        "lookupCount.term TEXT notnull pk",
        "minedWord.expression TEXT notnull pk",
        "minedWord.jobId INTEGER",
        "minedWord.known BOOLEAN notnull default=0",
        "minedWord.reading TEXT notnull pk",
        "minedWord.source TEXT notnull",
        "minedWord.updatedAt DATETIME notnull",
        "popupSettings.backgroundOpacityPercent INTEGER notnull default=85",
        "popupSettings.closeOnPointerExit BOOLEAN notnull default=0",
        "popupSettings.compactDefinitionSummaryCount INTEGER notnull default=3",
        "popupSettings.compactDefinitionSummaryDictionary TEXT",
        "popupSettings.hoverLookup TEXT notnull default='shift'",
        "popupSettings.id INTEGER pk",
        "popupSettings.showCompactDefinitionSummary BOOLEAN notnull default=0",
        "popupSettings.showLookupCounts BOOLEAN notnull default=1",
        "serverAccount.baseURL TEXT notnull",
        "serverAccount.identityKey TEXT",
        "serverAccount.isDemo BOOLEAN notnull default=0",
        "serverAccount.kind TEXT notnull pk",
        "serverAccount.lastCheckedAt DATETIME",
        "serverAccount.serverName TEXT",
        "serverAccount.serverVersion TEXT",
        "serverAccount.userId TEXT",
        "serverAccount.username TEXT",
        "wordStatus.headword TEXT notnull pk",
        "wordStatus.pendingHost BOOLEAN notnull default=0",
        "wordStatus.status TEXT",
        "wordStatus.updatedAt DATETIME notnull",
    ]
}
