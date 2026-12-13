import Foundation
@testable import KikuWatchLink
import Testing

/// The watch's Audiobookshelf key: which one it keeps, when it's spent, when it's replaced.
@Suite struct WatchKeyTests {
    let server = URL(string: "https://abs.example")!
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let day: TimeInterval = 86_400

    func key(_ version: Int?, expires: Date? = nil, server: URL? = nil) -> WatchAccess {
        WatchAccess(server: server ?? self.server, token: "key-\(version ?? 0)", isAPIKey: true, version: version, keyExpiresAt: expires)
    }

    /// A late copy of an older key never replaces a newer one; the same one again is taken (and
    /// acknowledged again, in case the first acknowledgement was lost).
    @Test func anOlderKeyIsIgnored() {
        #expect(WatchAccess.takes(key(3), over: key(2)))
        #expect(WatchAccess.takes(key(3), over: key(3)))
        #expect(!WatchAccess.takes(key(2), over: key(3)))
        #expect(WatchAccess.takes(key(1), over: nil))
        // Another server, the phone's own token, or a key from before versions: no order to keep.
        #expect(WatchAccess.takes(key(1, server: URL(string: "https://other.example")!), over: key(5)))
        let token = WatchAccess(server: server, token: "a.b.c", isAPIKey: false)
        #expect(WatchAccess.takes(token, over: key(5)) && WatchAccess.takes(key(1), over: token))
        #expect(WatchAccess.takes(key(1), over: key(nil)))
    }

    @Test func aKeyIsSpentAtItsEnd() {
        let spent = key(1, expires: now.addingTimeInterval(-1))
        #expect(spent.keyExpired(at: now) && !spent.lasts(at: now))
        let fresh = key(1, expires: now.addingTimeInterval(30 * day))
        #expect(!fresh.keyExpired(at: now) && fresh.lasts(at: now))
        // Without an end (an older server): it lasts until it's replaced.
        #expect(!key(1).keyExpired(at: now) && key(1).lasts(at: now))
    }

    @Test func theWatchSaysWhatItWaitsFor() {
        #expect(WatchAccess.waitingMessage(nil, at: now) == "Sign in to Audiobookshelf in Kiku on your iPhone")
        #expect(WatchAccess.waitingMessage(key(1, expires: now.addingTimeInterval(-1)), at: now) == "Open Kiku on your iPhone to renew")
        #expect(WatchAccess.waitingMessage(key(1, expires: now.addingTimeInterval(day)), at: now) == "Waiting for your iPhone")
    }

    /// 90 days, replaced once under 60 are left; a key without an end on the same schedule from
    /// when it was made; one from before (nothing known), at once.
    @Test func keysAreReplacedWithSixtyDaysLeft() {
        let made = now.addingTimeInterval(-29 * day)
        #expect(!WatchKeyPolicy.needsRenewal(createdAt: made, expiresAt: made.addingTimeInterval(90 * day), at: now))
        let older = now.addingTimeInterval(-31 * day)
        #expect(WatchKeyPolicy.needsRenewal(createdAt: older, expiresAt: older.addingTimeInterval(90 * day), at: now))
        #expect(!WatchKeyPolicy.needsRenewal(createdAt: made, expiresAt: nil, at: now))
        #expect(WatchKeyPolicy.needsRenewal(createdAt: older, expiresAt: nil, at: now))
        #expect(WatchKeyPolicy.needsRenewal(createdAt: nil, expiresAt: nil, at: now))
    }

    /// The key travels by message or queued transfer, never in the context (which stays on disk).
    @Test func theKeyStaysOutOfTheContext() {
        let library = WatchLibrary(items: [], accessVersion: 2)
        let context = WatchMessages.context(WatchState(nowPlaying: nil), library: library)
        let text = context.values.map { ($0 as? Data).map { String(decoding: $0, as: UTF8.self) } ?? "\($0)" }.joined()
        #expect(!text.isEmpty && !text.contains("key-") && !text.contains("token"))
        #expect(WatchMessages.library(from: context)?.accessVersion == 2)
        let transfer = WatchMessages.userInfo(access: key(2, expires: now))
        #expect(WatchMessages.carriesAccess(transfer) && !WatchMessages.carriesAccess(context))
        #expect(WatchMessages.access(from: transfer) == key(2, expires: now))
        // The watch's acknowledgement goes as a command.
        let ack = WatchMessages.message(WatchCommand.accessSaved(version: 2))
        #expect(WatchMessages.command(from: ack) == .accessSaved(version: 2))
    }
}
