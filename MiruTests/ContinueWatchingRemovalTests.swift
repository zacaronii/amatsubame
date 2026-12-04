import Foundation
import JellyfinKit
@testable import Miru
import Testing

/// Remove from Continue Watching: who gets it (a stop at 0 marks short or runtime-less videos
/// played on Jellyfin), the report it sends, and the Undo window before anything is sent.
@MainActor @Suite struct ContinueWatchingRemovalTests {
    /// An item as Jellyfin sends it: `runtime` and `resume` in seconds (nil leaves them out).
    func item(_ id: String = "e1", type: String = "Episode", runtime: Int?, resume: Int?, played: Bool = false,
              mediaSource: String? = nil) throws -> JellyfinItem {
        var fields = [#""Id":"\#(id)""#, #""Name":"Episode \#(id)""#, #""Type":"\#(type)""#]
        if let runtime { fields.append(#""RunTimeTicks":\#(Int64(runtime) * 10_000_000)"#) }
        var userData = [#""Played":\#(played)"#]
        if let resume { userData.append(#""PlaybackPositionTicks":\#(Int64(resume) * 10_000_000)"#) }
        fields.append(#""UserData":{\#(userData.joined(separator: ","))}"#)
        if let mediaSource { fields.append(#""MediaSources":[{"Id":"\#(mediaSource)"}]"#) }
        return try JellyfinClient.decoder.decode(JellyfinItem.self, from: Data("{\(fields.joined(separator: ","))}".utf8))
    }

    @Test func offeredOnlyWithAResumePointAndFiveMinutesOrMore() throws {
        #expect(ContinueWatchingRemoval.canRemove(try item(runtime: 24 * 60, resume: 600)))
        #expect(ContinueWatchingRemoval.canRemove(try item(type: "Movie", runtime: 5 * 60, resume: 30)))
        // Jellyfin would mark these played on a stop: under five minutes, or no runtime at all.
        #expect(!ContinueWatchingRemoval.canRemove(try item(runtime: 5 * 60 - 1, resume: 30)))
        #expect(!ContinueWatchingRemoval.canRemove(try item(runtime: 0, resume: 30)))
        #expect(!ContinueWatchingRemoval.canRemove(try item(runtime: nil, resume: 30)))
        // Nothing to clear: not started, at 0, or finished.
        #expect(!ContinueWatchingRemoval.canRemove(try item(runtime: 24 * 60, resume: nil)))
        #expect(!ContinueWatchingRemoval.canRemove(try item(runtime: 24 * 60, resume: 0)))
        #expect(!ContinueWatchingRemoval.canRemove(try item(runtime: 24 * 60, resume: 600, played: true)))
        // Only videos one plays.
        #expect(!ContinueWatchingRemoval.canRemove(try item(type: "Series", runtime: 24 * 60, resume: 600)))
    }

    @Test func theReportIsAStopAtZeroForTheItemsMediaSource() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let report = ContinueWatchingRemoval.report(for: try item(runtime: 1440, resume: 600, mediaSource: "source"), at: date)
        #expect(report.itemId == "e1")
        #expect(report.mediaSourceId == "source")
        #expect(report.event == .stopped)
        #expect(report.positionTicks == 0)
        #expect(report.playSessionId == nil)
        #expect(report.reportedAt == date)
        #expect(report.coalesceKey == nil, "a stop isn't merged into progress reports")
        // Without media sources listed, the item's own id (its only source).
        #expect(ContinueWatchingRemoval.report(for: try item(runtime: 1440, resume: 600), at: date).mediaSourceId == "e1")
    }

    @Test func undoInTimeSendsNothing() async throws {
        var sent: [String] = []
        let removal = ContinueWatchingRemoval(undoWindow: .milliseconds(200)) { sent.append($0.id) }
        removal.remove(try item(runtime: 1440, resume: 600))
        #expect(removal.pending?.id == "e1")
        #expect(removal.removedIds == ["e1"])
        removal.undo()
        try await Task.sleep(for: .milliseconds(400))
        #expect(sent.isEmpty)
        #expect(removal.pending == nil)
        #expect(removal.removedIds.isEmpty)
    }

    @Test func sentOnceTheWindowCloses() async throws {
        var sent: [String] = []
        let removal = ContinueWatchingRemoval(undoWindow: .milliseconds(100)) { sent.append($0.id) }
        removal.remove(try item(runtime: 1440, resume: 600))
        #expect(sent.isEmpty, "held for Undo")
        for _ in 0..<100 where sent.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(sent == ["e1"])
        #expect(removal.pending == nil)
        // Still hidden until Jellyfin's list no longer has it.
        #expect(removal.removedIds == ["e1"])
        removal.forget(["e1"])
        #expect(removal.removedIds.isEmpty)
        // Undo after the window does nothing.
        removal.undo()
        #expect(sent == ["e1"])
    }

    @Test func aSecondRemovalOrTheBackgroundSendsTheWaitingOne() throws {
        var sent: [String] = []
        let removal = ContinueWatchingRemoval(undoWindow: .seconds(60)) { sent.append($0.id) }
        removal.remove(try item("a", runtime: 1440, resume: 600))
        removal.remove(try item("b", runtime: 1440, resume: 600))
        #expect(sent == ["a"])
        #expect(removal.pending?.id == "b")
        removal.commit()
        #expect(sent == ["a", "b"])
        #expect(removal.removedIds == ["a", "b"])
        removal.commit()
        #expect(sent == ["a", "b"], "nothing waiting: nothing more sent")
    }

    @Test func notOfferedNotRemoved() throws {
        var sent: [String] = []
        let removal = ContinueWatchingRemoval { sent.append($0.id) }
        removal.remove(try item(runtime: 120, resume: 60))
        removal.commit()
        #expect(sent.isEmpty)
        #expect(removal.removedIds.isEmpty)
    }
}
