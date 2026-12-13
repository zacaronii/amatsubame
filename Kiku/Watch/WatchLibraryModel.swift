#if os(iOS)
import AppCommon
import AudiobookshelfKit
import Core
import Foundation
import KikuWatchLink
import Observation

/// What goes on Apple Watch (docs/KIKU_PLAN.md milestone 2). The phone keeps the list (Core's
/// `KikuWatchItemStore`) and `WatchBridge` sends it whole, with a token, in its context; the
/// watch downloads straight from Audiobookshelf and answers with each item's state.
///
/// The token: an admin gets an API key of its own, "Kiku on Apple Watch", that lasts 90 days
/// (watchOS starts downloads when it chooses, often hours later on the charger) and is replaced
/// once under 60 are left (`WatchKeyPolicy`, `WatchKeys`); it's revoked when you sign out or
/// switch accounts. Anyone else can't make keys (Audiobookshelf answers 403): their watch gets
/// the phone's access token (an hour), and asks for a fresh one before downloading
/// (`WatchCommand.freshAccess`). Neither goes in the context, which stays on disk: `WatchBridge`
/// sends it by message, or queued (docs/watch.md).
@MainActor @Observable
final class WatchLibraryModel {
    static let apiKeyName = "Kiku on Apple Watch"
    /// The watch's API key in the Keychain: JSON of `StoredKey`.
    static let apiKeySecret = SecretKey(rawValue: "kiku.watch.apiKey")

    private(set) var items: [WatchItem] = []
    /// What the watch last said: each item's state and its free space.
    private(set) var inventory: WatchInventory?
    /// A watch is paired and has Kiku (set by `WatchBridge`): Send to Watch shows only then.
    var isWatchAppInstalled = false
    /// When listening from the watch last arrived (milestone 3).
    private(set) var lastSynced: Date?
    /// Send Now: how far each file the phone is sending has got, by key (set by `WatchBridge`).
    var sending: [String: Double] = [:]
    /// Send Now that failed, by key, with why.
    var sendErrors: [String: String] = [:]
    /// The automatic rules (milestone 4).
    private(set) var rules: KikuWatchRules
    /// What the rules couldn't add, said under them ("2 episodes didn't fit under 2 GB").
    private(set) var rulesMessage: String?

    @ObservationIgnored private unowned let environment: KikuEnvironment
    @ObservationIgnored private let store: KikuWatchItemStore
    @ObservationIgnored private let listening: KikuWatchListeningStore
    @ObservationIgnored private let declined: KikuWatchDeclinedStore
    /// The last stretch from the watch per item key: when it ended (Continue from… names the watch).
    @ObservationIgnored private(set) var watchPlayedAt: [String: Date] = [:]
    @ObservationIgnored private var access: WatchAccess?
    /// Items the watch got a 404 for and that were looked up again (once each).
    @ObservationIgnored private var lookedUpAgain: Set<String> = []
    /// The list or the token changed: `WatchBridge` sends the context again.
    @ObservationIgnored var onChange: (() -> Void)?
    /// Something was added: `WatchBridge` also wakes the watch for it, when it can.
    @ObservationIgnored var onAdded: (() -> Void)?
    /// Send Now: `WatchBridge` sends the phone's file, or stops sending it.
    @ObservationIgnored var onSendFile: ((WatchItem, URL) -> Void)?
    @ObservationIgnored var onCancelFile: ((String) -> Void)?
    /// Kiku's complication is on the watch's face, so the phone can wake Kiku there
    /// (`transferCurrentComplicationUserInfo`); otherwise the list waits until watchOS wakes it.
    var wakesWatch = false

    /// The keys, as in the Keychain.
    @ObservationIgnored private var keys = WatchKeys()
    @ObservationIgnored private let revocations: KikuWatchKeyRevocations
    /// Servers (by identity) that refused a key with 403: a user that isn't an admin, which the
    /// phone's token serves instead. Until signing out (or the app starts again).
    @ObservationIgnored private var refusesKeys: Set<String> = []
    /// The phone's token (or your own API key) as last handed to `WatchBridge` (a key of the
    /// watch's goes again until confirmed).
    @ObservationIgnored private var deliveredToken: String?
    /// The stored keys couldn't be read (the Keychain before the first unlock, started in the
    /// background): nothing is made or saved over them until they can be.
    @ObservationIgnored private var keysUnreadable = false
    /// A `prepareAccess` under way, and the account it runs for: the next caller waits for it
    /// instead of making a second key.
    @ObservationIgnored private var preparing: (task: Task<WatchAccess?, Never>, identity: String?)?

    init(environment: KikuEnvironment) {
        self.environment = environment
        store = KikuWatchItemStore(database: environment.common.database)
        listening = KikuWatchListeningStore(database: environment.common.database)
        declined = KikuWatchDeclinedStore(database: environment.common.database)
        revocations = KikuWatchKeyRevocations(database: environment.common.database)
        rules = KikuWatchRules.load(environment.common.database)
        items = ((try? store.all()) ?? []).compactMap { try? JSONDecoder().decode(WatchItem.self, from: $0.item) }
        lastSynced = try? listening.lastAppliedAt()
        loadKeys()
    }

    /// What the watch should have, with the token while there's anything to download.
    var library: WatchLibrary {
        let liveText = environment.watch.liveText
        let items = items.map { item in
            var item = item
            item.transcript = liveText ? Self.transcriptId(item.key, in: environment.transcripts) : nil
            return item
        }
        return WatchLibrary(items: items, accessVersion: accessVersion,
                     places: Dictionary(uniqueKeysWithValues: items.compactMap { item in place(item.key).map { (item.key, $0) } }),
                     acknowledged: (try? listening.recent()) ?? [:])
    }

    /// The saved transcript's id, as `WatchBridge` names the playing one (its fingerprint, or its
    /// line count when Kaku gave none).
    static func transcriptId(_ key: String, in store: AudioTranscriptStore) -> String? {
        guard let info = try? store.transcript(key: key) else { return nil }
        let fingerprint = info.fingerprint ?? ((try? store.sentences(key: key).count).map { "\($0)" } ?? "")
        return WatchTranscript.id(key: key, fingerprint: fingerprint)
    }

    /// The newer of this phone's place and Audiobookshelf's, as the player resumes.
    private func place(_ key: String) -> WatchPlace? {
        let local = (try? environment.listenProgress.progress(itemId: key)) ?? nil
        let server = environment.library.progress[key]
        let serverPlace = server.map { WatchPlace(position: $0.isFinished ? 0 : $0.currentTime, updatedAt: $0.updatedAt) }
        guard let local else { return serverPlace }
        if let serverPlace, serverPlace.updatedAt >= local.updatedAt { return serverPlace }
        return WatchPlace(position: local.position, updatedAt: local.updatedAt)
    }

    func contains(_ key: String) -> Bool { items.contains { $0.key == key } }

    /// The item's state on the watch, until it says: it hasn't picked the list up yet (it does
    /// when watchOS wakes Kiku there, or when you open it).
    func status(_ key: String) -> WatchItemStatus {
        inventory?.items[key] ?? WatchItemStatus(state: .waiting, message: wakesWatch
            ? "On its way to the watch"
            : "Not on the watch's list yet: opening Kiku on the watch picks it up, or add Kiku's complication to your watch face so it starts by itself")
    }

    /// A download's figure is from the watch's last report: a while ago, it may have moved on.
    func staleness(_ key: String, now: Date = .now) -> String? {
        guard let inventory, let status = inventory.items[key], status.state == .downloading || status.state == .waiting,
              now.timeIntervalSince(inventory.updatedAt) > 120 else { return nil }
        return "As of \(inventory.updatedAt.formatted(.relative(presentation: .named))): the watch reports progress while Kiku is open on it"
    }

    // MARK: Sending and removing

    /// Sends an episode or a single-file book (Kiku plays no others) by hand.
    func send(_ entry: EpisodeEntry) async {
        try? declined.undecline(entry.id)
        await add([entry], reason: nil)
    }

    /// Adds them all, then tells the watch once (a wake-up is one of 50 a day).
    private func add(_ entries: [EpisodeEntry], reason: WatchItem.Reason?) async {
        var added = false
        for entry in entries {
            guard let item = Self.item(entry, reason: reason), !contains(item.key),
                  let data = try? JSONEncoder().encode(item) else { continue }
            try? store.save(key: item.key, item: data, addedAt: item.addedAt)
            items.append(item)
            added = true
        }
        guard added else { return }
        await prepareAccess()
        onChange?()
        onAdded?()
        // Live Text on the watch needs the transcript: fetched from Kaku if this phone hasn't
        // one yet, then the list goes again with its id.
        Task {
            var fetched = false
            for entry in entries where await environment.fetchTranscriptForDownload(entry) { fetched = true }
            if fetched { onChange?() }
        }
    }

    private static func item(_ entry: EpisodeEntry, reason: WatchItem.Reason?) -> WatchItem? {
        guard let audio = entry.episode.audioFile, entry.fileCount == 1 else { return nil }
        return WatchItem(
            itemId: entry.itemId, episodeId: entry.episode.id, ino: audio.ino, fileExtension: audio.fileExtension,
            title: entry.episode.title, subtitle: entry.showTitle, duration: entry.duration,
            size: (entry.episode.size ?? entry.book?.media.size).map(Int64.init),
            chapters: entry.chapters.map { WatchItem.Chapter(title: $0.title, start: $0.start) }, addedAt: .now, reason: reason)
    }

    // MARK: Automatic rules (milestone 4)

    func save(_ rules: KikuWatchRules) {
        self.rules = rules
        try? rules.save(environment.common.database)
        environment.autoDownloads.schedule(after: 1)
    }

    /// Sync to Watch Once Started: the first real listening of an episode or book on the phone.
    func startedPlaying(_ entry: EpisodeEntry) {
        guard rules.onceStarted, isWatchAppInstalled, !contains(entry.id), (try? declined.all().contains(entry.id)) != true,
              let item = Self.item(entry, reason: .started) else { return }
        guard WatchRulesPlanner.fits(item.size, items: items, limit: rules.storageLimit) else {
            rulesMessage = "\(entry.episode.title) didn't fit under the watch's \(WatchItemStatus.size(rules.storageLimit)) limit."
            return
        }
        Task { await add([entry], reason: .started) }
    }

    /// After automatic downloads run: Remove Played, and download ahead from the phone's lists
    /// (nil when they couldn't be read: offline or signed out).
    func applyRules(ahead: [(show: String, entries: [EpisodeEntry])]?, judged: Set<String>) async {
        guard isWatchAppInstalled else { return }
        let entries = Dictionary((ahead ?? []).flatMap(\.entries).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let plan = WatchRulesPlanner.plan(
            items: items,
            ahead: ahead.map { shows in
                WatchRulesPlanner.Ahead(shows: shows.map { show in
                    (show.show, show.entries.map { WatchRulesPlanner.Candidate(key: $0.id, size: Self.item($0, reason: .ahead)?.size) })
                }, judged: judged)
            },
            rules: rules, declined: (try? declined.all()) ?? [], progress: environment.library.progress,
            playing: environment.playback?.key, now: .now)
        if ahead != nil || !plan.remove.isEmpty {
            rulesMessage = plan.overLimit.isEmpty ? nil
                : "\(plan.overLimit.count == 1 ? "1 episode" : "\(plan.overLimit.count) episodes") didn't fit under the watch's \(WatchItemStatus.size(rules.storageLimit)) limit."
        }
        if !plan.remove.isEmpty {
            for key in plan.remove {
                try? store.remove(key)
                onCancelFile?(key)
                sending[key] = nil
            }
            items.removeAll { plan.remove.contains($0.key) }
            onChange?()
        }
        await add(plan.add.compactMap { entries[$0] }, reason: .ahead)
    }

    /// This phone has it downloaded and the watch doesn't have it yet: Send Now can send it.
    func canSendFromPhone(_ key: String) -> Bool {
        contains(key) && sending[key] == nil && status(key).state != .ready && environment.downloader.localFile(key: key) != nil
    }

    /// Send Now: the phone's own download goes over WatchConnectivity (for a server the watch
    /// can't reach), and the watch stops downloading it itself.
    func sendFromPhone(_ key: String) {
        guard let index = items.firstIndex(where: { $0.key == key }), let file = environment.downloader.localFile(key: key) else { return }
        items[index].fromPhone = true
        if let data = try? JSONEncoder().encode(items[index]) { try? store.save(key: key, item: data, addedAt: items[index].addedAt) }
        sendErrors[key] = nil
        sending[key] = 0
        onChange?()
        onSendFile?(items[index], file)
    }

    /// Send Now didn't get there: the watch goes back to downloading it itself (Send from iPhone
    /// can be tried again).
    func sendFailed(_ key: String, _ message: String) {
        sendErrors[key] = message
        guard let index = items.firstIndex(where: { $0.key == key }), items[index].fromPhone else { return }
        items[index].fromPhone = false
        if let data = try? JSONEncoder().encode(items[index]) { try? store.save(key: key, item: data, addedAt: items[index].addedAt) }
        onChange?()
    }

    /// "Sending from iPhone: 40%", or why it couldn't.
    func sendingText(_ key: String) -> String? {
        if let fraction = sending[key] { return "Sending from iPhone: \(Int((fraction * 100).rounded(.down)))%" }
        return sendErrors[key].map { "Couldn't send from iPhone: \($0)" }
    }

    /// Takes it off the list (by hand, here or on the watch); the watch deletes its file when the
    /// list arrives. One a rule added stays off.
    func remove(_ key: String) {
        guard let item = items.first(where: { $0.key == key }) else { return }
        if item.reason != nil { try? declined.decline(key) }
        onCancelFile?(key)
        sending[key] = nil
        sendErrors[key] = nil
        try? store.remove(key)
        items.removeAll { $0.key == key }
        inventory?.items[key] = nil
        onChange?()
    }

    func received(_ inventory: WatchInventory) {
        self.inventory = inventory
        // Downloaded by the watch after all, or the file's there: nothing left to send.
        for key in sending.keys where inventory.items[key]?.state == .ready {
            onCancelFile?(key)
            sending[key] = nil
        }
        // Audiobookshelf had no such file: the item may have been rescanned or downloaded again
        // since it was sent. Looked up once, and the watch tries the new file.
        for (key, status) in inventory.items where status.state == .failed && status.httpStatus == 404 && !lookedUpAgain.contains(key) {
            lookedUpAgain.insert(key)
            Task { await lookUpAgain(key) }
        }
    }

    private func lookUpAgain(_ key: String) async {
        guard let item = items.first(where: { $0.key == key }) else { return }
        let library = environment.library
        let entry: EpisodeEntry?
        if item.episodeId.isEmpty {
            entry = await library.loadBook(item.itemId).flatMap { library.entry(book: $0) }
        } else {
            await library.loadShow(item.itemId)
            entry = library.showEpisodes[item.itemId]?.first { $0.id == item.episodeId }.map { library.entry($0, showTitle: item.subtitle) }
        }
        guard let entry, var fresh = Self.item(entry, reason: item.reason), fresh.ino != item.ino,
              let index = items.firstIndex(where: { $0.key == key }) else { return }
        fresh.addedAt = item.addedAt
        fresh.fromPhone = item.fromPhone
        items[index] = fresh
        if let data = try? JSONEncoder().encode(fresh) { try? store.save(key: key, item: data, addedAt: fresh.addedAt) }
        onChange?()
    }

    // MARK: Listening from the watch (milestone 3)

    /// Applies the watch's listening as if it had happened here: Stats, an Audiobookshelf session
    /// (the watch's id, so sending it again only updates it), and the place when it's newer than
    /// what the phone and Audiobookshelf have. Each stretch adds only what's new since the version
    /// applied before. Returns what's applied now, for the watch to drop.
    @discardableResult
    func apply(_ stretches: [WatchListening], now: Date = .now) -> [String: Date] {
        var applied: [String: Date] = [:]
        for stretch in stretches.sorted(by: { $0.endedAt < $1.endedAt }) {
            let before = (try? listening.applied(stretch.id)) ?? nil
            if let before, stretch.isAcknowledged(by: before.endedAt) {
                applied[stretch.id] = before.endedAt
                continue
            }
            let added = stretch.seconds - (before?.seconds ?? 0)
            let item = items.first { $0.key == stretch.key }
            if added > 0 {
                let series = stretch.episodeId.isEmpty ? stretch.title : (item?.subtitle ?? stretch.title)
                let subject = ActivitySubject(kind: .listening, seriesKey: stretch.itemId, seriesTitle: series, itemKey: stretch.key)
                try? environment.common.activity.record(subject, at: stretch.endedAt, seconds: added)
            }
            let session = AudiobookshelfSessionPayload(
                id: stretch.id, libraryItemId: stretch.itemId, episodeId: stretch.episodeId,
                mediaType: stretch.episodeId.isEmpty ? "book" : "podcast", displayTitle: stretch.title, duration: stretch.duration,
                deviceInfo: Self.watchDevice, startTime: stretch.startPosition, currentTime: stretch.endPosition,
                timeListening: stretch.seconds, startedAt: stretch.startedAt, updatedAt: stretch.endedAt)
            try? environment.common.outbox.enqueue(session, kind: .audiobookshelfSession, coalesceKey: session.coalesceKey)
            moveProgress(for: stretch)
            try? listening.markApplied(stretch.id, seconds: stretch.seconds, endedAt: stretch.endedAt, at: now)
            watchPlayedAt[stretch.key] = max(watchPlayedAt[stretch.key] ?? .distantPast, stretch.endedAt)
            applied[stretch.id] = stretch.endedAt
        }
        if !stretches.isEmpty {
            lastSynced = now
            environment.common.syncNow(retryWaiting: false)
        }
        return applied
    }

    /// The watch's place, unless the phone or Audiobookshelf has a newer one (the latest wins;
    /// the player asks before going back a long way, `PlaybackModel.resumeChoice`).
    private func moveProgress(for stretch: WatchListening) {
        let key = stretch.key
        let local = (try? environment.listenProgress.progress(itemId: key)) ?? nil
        let server = environment.library.progress[key]
        if let local, local.updatedAt >= stretch.endedAt { return }
        if let server, server.updatedAt >= stretch.endedAt { return }
        // What's playing on the phone right now is newer still.
        if let playback = environment.playback, playback.key == key, playback.audio.isPlaying { return }
        let duration = stretch.duration > 0 ? stretch.duration : (server?.duration ?? 0)
        guard duration > 0 else { return }
        let finished = stretch.finished || (server?.isFinished == true && stretch.endPosition >= duration - 5)
        let time = finished ? duration : stretch.endPosition
        let payload = AudiobookshelfProgressPayload(itemId: stretch.itemId, episodeId: stretch.episodeId, currentTime: time,
                                                    duration: duration, isFinished: finished, reportedAt: stretch.endedAt)
        try? environment.common.outbox.enqueue(payload, kind: .audiobookshelfProgress, coalesceKey: payload.coalesceKey)
        environment.library.update(progress: AudiobookshelfProgress(
            libraryItemId: stretch.itemId, episodeId: stretch.episodeId, duration: duration, progress: time / duration,
            currentTime: time, isFinished: finished, lastUpdate: stretch.endedAt.timeIntervalSince1970 * 1000))
    }

    /// Audiobookshelf's device for the watch: its own id, made from this phone's.
    static var watchDevice: AudiobookshelfDeviceInfo {
        let phone = AudiobookshelfDeviceInfo.current(clientName: "Kiku")
        return AudiobookshelfDeviceInfo(deviceId: "\(phone.deviceId)-watch", clientName: "Kiku on Apple Watch",
                                        clientVersion: phone.clientVersion, model: "Apple Watch")
    }

    // MARK: Access

    /// What the watch should have (`WatchLibrary.accessVersion`): nil when signed out (the watch
    /// forgets its token), else the key's number, or 0 for the phone's token. From the account and
    /// the stored keys, not this launch's token, so a list sent before that's ready doesn't take
    /// the watch's key away.
    var accessVersion: Int? {
        guard (try? environment.common.accounts.account(.audiobookshelf)) != nil else { return nil }
        if let access { return access.reportedVersion }
        return keys.toSend?.version ?? 0
    }

    /// What `WatchBridge` should send the watch now: a new key until the watch confirms it, also
    /// when the watch reports an older one (`behind`); the phone's token once each time it changes.
    func accessToDeliver(watchHas: Int?) -> WatchAccess? {
        guard let access else { return nil }
        if access.isAPIKey, access.version != nil {
            return keys.next != nil || watchHas != access.reportedVersion ? access : nil
        }
        // The phone's token, or your own API key (no number: a changed one is only told by its token).
        return access.token != deliveredToken || watchHas != 0 ? access : nil
    }

    func delivered(_ access: WatchAccess) {
        if access.version == nil { deliveredToken = access.token }
    }

    /// The stored keys, telling a Keychain that can't be read (yet) from one with none.
    @discardableResult
    private func loadKeys() -> Bool {
        do {
            keys = try environment.common.secrets.secret(for: Self.apiKeySecret).map(WatchKeys.decoded) ?? WatchKeys()
            keysUnreadable = false
        } catch {
            keysUnreadable = true
        }
        return !keysUnreadable
    }

    /// A token for the watch: its API key when there is (or can be) one, else the phone's own,
    /// renewed if it's running out.
    /// One at a time: a call while another runs waits for it (each inventory, the watch's
    /// request and the account change can ask at once).
    @discardableResult
    func prepareAccess(now: Date = .now) async -> WatchAccess? {
        if let preparing {
            let result = await preparing.task.value
            // Run for another account than the one signed in now: its answer isn't this one's.
            if currentIdentity() == preparing.identity { return result }
            // That run is over (its starter may not have woken yet to say so): not joined again.
            if self.preparing?.task == preparing.task { self.preparing = nil }
            return await prepareAccess(now: now)
        }
        let task = Task { await self.prepareAccessNow(now: now) }
        preparing = (task, currentIdentity())
        let access = await task.value
        if preparing?.task == task { preparing = nil }
        return access
    }

    private func currentIdentity() -> String? {
        (try? environment.common.accounts.account(.audiobookshelf)).flatMap { $0 }.map(ReaderMarkStore.accountKey)
    }

    private func prepareAccessNow(now: Date) async -> WatchAccess? {
        guard let account = try? environment.common.accounts.account(.audiobookshelf),
              let client = environment.audiobookshelfClient() else {
            await signedOut()
            return nil
        }
        // Keys there but unreadable for now: none made over them, the token serves meanwhile.
        guard keysUnreadable ? loadKeys() : true else {
            guard let token = try? await client.bearerToken() else { return access }
            guard currentIdentity() == ReaderMarkStore.accountKey(account) else { return nil }
            access = WatchAccess(server: account.baseURL, token: token, isAPIKey: false)
            return access
        }
        let identity = ReaderMarkStore.accountKey(account)
        // Another account's or server's keys: revoked (or kept to revoke there).
        let others = keys.removeKeys(notFor: identity, userId: account.userId, baseURL: account.baseURL)
        saveKeys()
        for key in others { await revoke(key) }
        await revokePending(identity: identity, baseURL: account.baseURL)
        if let userId = account.userId, !refusesKeys.contains(identity) {
            if keys.needsNew(at: now) { await makeKey(client: client, userId: userId, identity: identity, baseURL: account.baseURL, now: now) }
            if let key = keys.toSend {
                access = key.access
                return access
            }
        }
        guard let token = try? await client.bearerToken() else { return access }
        // Signed out or into another account meanwhile: this token isn't the watch's any more.
        guard currentIdentity() == identity else { return nil }
        // Signed in with an API key of your own: that one doesn't run out either.
        let phone = WatchAccess(server: account.baseURL, token: token, isAPIKey: false)
        access = WatchAccess(server: account.baseURL, token: token, isAPIKey: phone.expiry == nil)
        return access
    }

    /// One new key, saved before it's sent anywhere; a user that isn't an admin is remembered.
    private func makeKey(client: AudiobookshelfClient, userId: String, identity: String, baseURL: URL, now: Date) async {
        guard let me = try? await client.me() else { return }
        guard me.type == "admin" || me.type == "root" else {
            refusesKeys.insert(identity)
            return
        }
        do {
            let created = try await client.createAPIKey(name: Self.apiKeyName, userId: userId, expiresIn: Int(WatchKeyPolicy.lifetime))
            guard let token = created.apiKey else { return }
            let madeAt = created.createdAt ?? now
            // Numbered by when the server made it, so a newer key always has a higher number,
            // even when this phone's store was emptied (another user, signed out and in, a new
            // phone): the watch would refuse a lower one.
            let key = WatchKeys.Key(id: created.id, token: token, server: baseURL, userId: userId, serverIdentity: identity,
                                    version: max(Int(madeAt.timeIntervalSince1970), keys.nextVersion), createdAt: madeAt,
                                    expiresAt: created.expiresAt)
            // Signed out or into another account while it was made: it's no one's, so it goes.
            guard let still = try? environment.common.accounts.account(.audiobookshelf),
                  ReaderMarkStore.accountKey(still) == identity, still.userId == userId else {
                await revoke(key)
                return
            }
            keys.next = key
            // Not kept, it'd be made again: revoked straight away instead.
            guard saveKeys() else {
                keys.next = nil
                await revoke(key)
                return
            }
        } catch ConnectionError.server(status: 403) {
            refusesKeys.insert(identity)
        } catch {}
    }

    /// What the watch asks for before it downloads: a token good for a while.
    func freshAccess() async -> WatchAccess? {
        if let access, access.lasts(), !(access.isAPIKey && keys.needsNew(at: .now)) { return access }
        let fresh = await prepareAccess()
        onChange?()
        return fresh
    }

    /// While the watch is in use: a key that's due is replaced.
    func renewIfDue(now: Date = .now) async {
        guard !items.isEmpty, (try? environment.common.accounts.account(.audiobookshelf)) != nil,
              access == nil || access?.isAPIKey == true, keys.needsNew(at: now) else { return }
        await prepareAccess(now: now)
        onChange?()
    }

    /// The watch saved key `version` in its Keychain: it's the key now, and the one before is revoked.
    func accessSaved(_ version: Int) async {
        guard keysUnreadable ? loadKeys() : true else { return }
        let (confirmed, replaced) = keys.confirmed(version)
        guard confirmed else { return }
        saveKeys()
        access = keys.current?.access
        if let replaced { await revoke(replaced) }
        onChange?()
    }

    /// Signed out of Audiobookshelf: the keys are revoked first (with themselves, so it works
    /// without the sign-in), then the watch forgets its token.
    func signedOut() async {
        // Unreadable now: left as they are (and revoked once they can be read at the next sign-in
        // to that server, as another account's keys) rather than written over.
        if !keysUnreadable || loadKeys() {
            let gone = [keys.current, keys.next].compactMap { $0 }
            keys = WatchKeys()
            saveKeys()
            for key in gone { await revoke(key) }
        }
        refusesKeys.removeAll()
        deliveredToken = nil
        guard access != nil else { return }
        access = nil
        onChange?()
    }

    /// Revocations that failed before, tried again at a sign-in to the server they belong to
    /// (never another one).
    func revokePending() async {
        guard let account = try? environment.common.accounts.account(.audiobookshelf) else { return }
        await revokePending(identity: ReaderMarkStore.accountKey(account), baseURL: account.baseURL)
    }

    private func revokePending(identity: String, baseURL: URL) async {
        for id in (try? revocations.keyIds(serverIdentity: identity)) ?? [] {
            guard let token = try? environment.common.secrets.secret(for: Self.revokeSecret(id)) else {
                try? revocations.remove(keyId: id)
                continue
            }
            if await AudiobookshelfClient.revokeAPIKey(id: id, key: token, baseURL: baseURL, http: environment.common.http) {
                forgetRevocation(id)
            }
        }
    }

    /// Revokes a key, authorized by the key itself, at the address it was made at. Kept until the
    /// server says it's gone: the key in the Keychain, its id and server in the database.
    private func revoke(_ key: WatchKeys.Key) async {
        let identity = key.serverIdentity ?? "\(key.server.absoluteString)#\(key.userId)"
        try? environment.common.secrets.setSecret(key.token, for: Self.revokeSecret(key.id))
        try? revocations.add(keyId: key.id, serverIdentity: identity)
        if await AudiobookshelfClient.revokeAPIKey(id: key.id, key: key.token, baseURL: key.server, http: environment.common.http) {
            forgetRevocation(key.id)
        }
        if access?.token == key.token { access = nil }
    }

    private func forgetRevocation(_ id: String) {
        try? environment.common.secrets.setSecret(nil, for: Self.revokeSecret(id))
        try? revocations.remove(keyId: id)
    }

    static func revokeSecret(_ keyId: String) -> SecretKey { SecretKey(rawValue: "kiku.watch.revoke.\(keyId)") }

    @discardableResult
    private func saveKeys() -> Bool {
        guard !keysUnreadable else { return false }
        return (try? environment.common.secrets.setSecret(keys.json, for: Self.apiKeySecret)) != nil
    }
}
#endif
