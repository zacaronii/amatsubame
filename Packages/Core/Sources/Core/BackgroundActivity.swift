import Foundation

/// Work that must finish even if the app goes to the background meanwhile (a token refresh
/// whose answer has to be saved). On iOS and watchOS it runs as an expiring activity, so the
/// system gives it time before suspending the app; Mac apps aren't suspended, so it just runs.
public enum BackgroundActivity {
    public static func run<T>(_ reason: String, _ work: () async throws -> T) async throws -> T {
        #if os(macOS)
        return try await work()
        #else
        let finished = DispatchSemaphore(value: 0)
        // Called on a background queue with `false`, kept open until the work is done; called
        // again with `true` if the system won't wait any longer (the work then simply goes on
        // for as long as the app runs).
        ProcessInfo.processInfo.performExpiringActivity(withReason: reason) { expired in
            if !expired { finished.wait() }
        }
        defer { finished.signal() }
        return try await work()
        #endif
    }
}
