import Core
import Foundation

/// A subtitle file to add to a Jellyfin item; the file itself is the job's `subtitle` media.
public struct JellyfinSubtitlePayload: Codable, Equatable, Sendable {
    public var itemId: String
    /// "srt", "ass" or "ssa".
    public var format: String
    /// Becomes part of the file name (`<episode>.<language>.<format>`): "ja", the usual
    /// language suffix, so tools like Shoko recognise it and move it next to the video.
    public var language: String
    /// A separate subtitle file on the server this one replaces (retimed server subtitles). It's
    /// removed only once the new file is seen on the item under another path (see the handler).
    public var replacesPath: String?

    public init(itemId: String, format: String, language: String = "ja", replacesPath: String? = nil) {
        self.itemId = itemId
        self.format = format
        self.language = language
        self.replacesPath = replacesPath
    }
}

/// What a finished subtitle upload left on the server, for the device's copy.
public struct JellyfinSubtitleUpload: Equatable, Sendable {
    public var itemId: String
    /// The file this one was to replace (the job's `replacesPath`).
    public var replacedPath: String?
    /// The new file's path, when it was seen on the item (only looked for when replacing). The
    /// next replacement should target this one.
    public var newPath: String?

    public init(itemId: String, replacedPath: String? = nil, newPath: String? = nil) {
        self.itemId = itemId
        self.replacedPath = replacedPath
        self.newPath = newPath
    }
}

/// Uploads queued subtitle files to Jellyfin.
///
/// Replacing a file is careful, since Jellyfin can only delete by stream number and renumbers
/// the streams when the library refresh started by an upload lands: the old file is deleted only
/// when a list of the item's streams read just now has it, under its path, *and* has the new file
/// under another path (so that refresh is in). In any doubt both files stay.
public struct JellyfinSubtitleHandler: OutboxHandler {
    public static let mediaField = "subtitle"
    public let kind = OutboxJobKind.jellyfinSubtitle
    /// Reads of the item while waiting for the new file to show up, and the pause between them.
    static let reads = 5
    static let readPause = Duration.seconds(2)
    let makeClient: @Sendable () throws -> JellyfinClient?
    /// Called once Jellyfin has the file.
    let didUpload: @Sendable (JellyfinSubtitleUpload) -> Void
    let pause: @Sendable (Duration) async -> Void

    public init(makeClient: @escaping @Sendable () throws -> JellyfinClient?,
                didUpload: @escaping @Sendable (JellyfinSubtitleUpload) -> Void = { _ in },
                pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.makeClient = makeClient
        self.didUpload = didUpload
        self.pause = pause
    }

    public func send(_ job: OutboxJob, media: [(field: String, url: URL)]) async throws {
        let payload: JellyfinSubtitlePayload
        let data: Data
        do {
            payload = try job.decodePayload(JellyfinSubtitlePayload.self)
            guard let file = media.first(where: { $0.field == Self.mediaField }) else { throw CocoaError(.fileNoSuchFile) }
            data = try Data(contentsOf: file.url)
        } catch {
            throw OutboxPermanentFailure("Unreadable subtitle upload: \(error.localizedDescription)")
        }
        guard let client = try makeClient() else {
            throw ConnectionError.message("Jellyfin isn't set up.")
        }
        // The separate files before this upload: what the new one must differ from, and where the
        // old one must already be (else its path may be the name the new file gets).
        let before = payload.replacesPath != nil ? await externalFiles(payload.itemId, client: client) : nil
        do {
            try await client.uploadSubtitle(itemId: payload.itemId, data: data, format: payload.format, language: payload.language)
        } catch let error {
            if case .unauthorized = error {
                throw OutboxPermanentFailure("Jellyfin didn't allow adding subtitles (it needs an admin, or \"Allow subtitle management\" for this user).")
            }
            if case .server(let status) = error, (400..<500).contains(status), status != 408, status != 429 {
                throw OutboxPermanentFailure("Jellyfin rejected the subtitles (HTTP \(status)).")
            }
            throw error
        }
        var upload = JellyfinSubtitleUpload(itemId: payload.itemId, replacedPath: payload.replacesPath)
        if let old = payload.replacesPath, let before {
            upload.newPath = await replace(old, before: before, payload: payload, client: client)
        }
        didUpload(upload)
    }

    /// Deletes `old` if it's safe (see the type's note) and returns the new file's path when it
    /// was seen. Best effort: the new file is up, and a retry would upload it again.
    private func replace(_ old: String, before: [JellyfinMediaStream], payload: JellyfinSubtitlePayload,
                         client: JellyfinClient) async -> String? {
        let beforePaths = Set(before.compactMap(\.path))
        // Not there before the upload: the path may now be the new file's own name. Leave it.
        let oldWasThere = beforePaths.contains(old)
        for read in 0..<Self.reads {
            if read > 0 { await pause(Self.readPause) }
            guard let now = await externalFiles(payload.itemId, client: client) else { continue }
            let added = now.compactMap(\.path).filter { path in
                path != old && Self.fits(path, payload) && !beforePaths.contains(path)
            }
            // Not in yet (the refresh hasn't landed): ask again. Two new ones: can't tell which is ours.
            guard added.count == 1, let newPath = added.first else {
                if added.count > 1 { return nil }
                continue
            }
            if oldWasThere, let stream = now.first(where: { $0.path == old }) {
                try? await client.deleteSubtitle(itemId: payload.itemId, index: stream.index)
            }
            return newPath
        }
        return nil
    }

    /// The item's separate subtitle files now (nil when it can't be read).
    private func externalFiles(_ itemId: String, client: JellyfinClient) async -> [JellyfinMediaStream]? {
        guard let item = try? await client.item(id: itemId) else { return nil }
        return (item.mediaSources?.first?.mediaStreams ?? []).filter { $0.isSubtitle && $0.isExternal == true && $0.path != nil }
    }

    /// A name Jellyfin gives this upload: `<video>.<language>[.<n>].<format>`.
    static func fits(_ path: String, _ payload: JellyfinSubtitlePayload) -> Bool {
        let parts = (path.split(separator: "/").last ?? "").lowercased().split(separator: ".").map(String.init)
        guard parts.count >= 3, parts.last == payload.format.lowercased() else { return false }
        let middle = parts.dropLast()
        let language = payload.language.lowercased()
        return middle.last == language || (middle.count >= 2 && Int(middle.last ?? "") != nil && middle.dropLast().last == language)
    }
}
