#if os(iOS)
import AVFoundation
import AppCommon
import Core
import KikuWatchLink
import Lookup
import UIKit
import WatchConnectivity

/// Kiku's side of Apple Watch (docs/watch.md). The iPhone stays the brain: it keeps playing, and
/// the watch is a screen and a button. This sends what's playing whenever it changes (not every
/// second: the watch works the position out), and answers the watch: its buttons, Live Text's
/// transcript, lookups and cards.
final class WatchBridge: NSObject, WCSessionDelegate {
    private unowned let environment: KikuEnvironment
    /// What the watch was last told, so a state it can predict isn't sent again.
    private var sent: WatchState?
    /// Each item's small cover for the watch (nil while loading or when there's none).
    private var artwork: [String: Data?] = [:]
    private var started = false
    /// Kiku ▸ Settings ▸ Playback ▸ Live Text on Apple Watch. Off: no transcripts are sent.
    private(set) var liveText = false
    /// Each episode's transcript fingerprint, by key (so the database isn't read on every tick).
    private var fingerprints: [String: String] = [:]
    /// The transcript the watch is fetching in parts, built once.
    private var shared: WatchTranscript?
    /// The same for a saved transcript (an item on the watch that isn't playing here).
    private var savedShared: WatchTranscript?
    /// The last word looked up from the watch, for its +.
    private var lastLookup: (command: WatchCommand, page: LookupResultPage)?
    /// Replay paused the episode: it plays again when the clip ends.
    private var resumesAfterClip = false
    /// A lookup from the watch paused the episode: it plays again when the watch closes it.
    private var resumesAfterLookup = false
    /// The last key sent while waiting for the watch to confirm it, and when: sent again at most
    /// once a minute (the state goes out far more often), or at once when something changed.
    private var keySent: (version: Int, at: Date)?

    init(environment: KikuEnvironment) {
        self.environment = environment
    }

    func start() {
        guard !started, WCSession.isSupported() else { return }
        started = true
        liveText = ListenSettings.load(environment.common.database).watchLiveText
        WCSession.default.delegate = self
        WCSession.default.activate()
        environment.watchLibrary.onChange = { [weak self] in
            guard let self else { return }
            send(currentState(), force: true)
            deliverAccess(force: true)
        }
        environment.watchLibrary.onAdded = { [weak self] in self?.wakeWatch() }
        environment.watchLibrary.onSendFile = { [weak self] item, file in self?.transferFile(item, file: file) }
        environment.watchLibrary.onCancelFile = { [weak self] key in self?.cancelTransfer(key) }
        follow()
        followAccount()
    }

    /// Sync Now on the phone: the list, the places and the acknowledgements go again.
    func syncNow() {
        send(currentState(), force: true)
        wakeWatch()
    }

    /// The context alone waits until watchOS chooses to wake Kiku on the watch (often not until
    /// it's opened). With Kiku's complication on the face, a complication transfer wakes it now
    /// (50 a day), so a newly sent item starts downloading by itself.
    private func wakeWatch() {
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled,
              session.isComplicationEnabled, session.remainingComplicationUserInfoTransfers > 0 else { return }
        session.transferCurrentComplicationUserInfo(WatchMessages.context(currentState(), library: environment.watchLibrary.library))
    }

    func setLiveText(_ on: Bool) {
        liveText = on
        var settings = ListenSettings.load(environment.common.database)
        settings.watchLiveText = on
        try? settings.save(environment.common.database)
        send(currentState(), force: true)
    }

    // MARK: Send Now

    /// Where files wait while they're sent: links to the downloads, so removing a download
    /// meanwhile doesn't pull the file from under the transfer.
    private let transfers = URL.cachesDirectory.appending(path: "WatchTransfers")
    private var followingTransfers = false

    private func transferFile(_ item: WatchItem, file: URL) {
        let session = WCSession.default
        guard session.activationState == .activated, session.isWatchAppInstalled else {
            environment.watchLibrary.sending[item.key] = nil
            environment.watchLibrary.sendFailed(item.key, "Your watch isn't connected")
            return
        }
        cancelTransfer(item.key)
        try? FileManager.default.createDirectory(at: transfers, withIntermediateDirectories: true)
        let link = transfers.appending(path: item.fileName)
        try? FileManager.default.removeItem(at: link)
        if (try? FileManager.default.linkItem(at: file, to: link)) == nil {
            do { try FileManager.default.copyItem(at: file, to: link) } catch {
                environment.watchLibrary.sending[item.key] = nil
                environment.watchLibrary.sendFailed(item.key, error.localizedDescription)
                return
            }
        }
        session.transferFile(link, metadata: WatchMessages.metadata(fileFor: item.key))
        followTransfers()
    }

    private func cancelTransfer(_ key: String) {
        for transfer in WCSession.default.outstandingFileTransfers where WatchMessages.fileKey(from: transfer.file.metadata) == key {
            transfer.cancel()
            try? FileManager.default.removeItem(at: transfer.file.fileURL)
        }
    }

    /// Each outstanding file's progress, every second while any is left (its completion isn't
    /// always reported, so this follows the transfers themselves).
    private func followTransfers() {
        guard !followingTransfers else { return }
        followingTransfers = true
        Task {
            while true {
                var sending: [String: Double] = [:]
                for transfer in WCSession.default.outstandingFileTransfers {
                    if let key = WatchMessages.fileKey(from: transfer.file.metadata) { sending[key] = transfer.progress.fractionCompleted }
                }
                environment.watchLibrary.sending = sending
                if sending.isEmpty { break }
                try? await Task.sleep(for: .seconds(1))
            }
            followingTransfers = false
            removeStaleTransferFiles()
        }
    }

    /// Links left from transfers that are over.
    private func removeStaleTransferFiles() {
        let live = Set(WCSession.default.outstandingFileTransfers.map { $0.file.fileURL.lastPathComponent })
        for file in (try? FileManager.default.contentsOfDirectory(at: transfers, includingPropertiesForKeys: nil)) ?? []
        where !live.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: State

    /// Sends the state now, and again whenever what it's made from changes.
    private func follow() {
        let state = withObservationTracking { currentState() } onChange: { [weak self] in
            Task { @MainActor in self?.follow() }
        }
        send(state)
    }

    /// Signing out of Audiobookshelf takes the watch's token away (and revokes its key); signing
    /// in again gives it one, if anything is on the list.
    private func followAccount() {
        let (loaded, account) = withObservationTracking {
            (environment.common.accountsLoaded, environment.common.serverAccounts[.audiobookshelf])
        } onChange: { [weak self] in
            Task { @MainActor in self?.followAccount() }
        }
        guard loaded else { return }
        let library = environment.watchLibrary
        Task {
            if account == nil {
                await library.signedOut()
            } else {
                // Keys this server's revocation failed for before: tried again now.
                await library.revokePending()
                guard !library.items.isEmpty else { return }
                await library.prepareAccess()
                library.onChange?()
            }
        }
    }

    private func currentState() -> WatchState {
        guard let playback = environment.playback else { return WatchState(nowPlaying: nil, liveText: liveText) }
        let entry = playback.entry
        let audio = playback.audio
        return WatchState(nowPlaying: WatchNowPlaying(
            itemId: entry.itemId, episodeId: entry.episode.id, title: entry.episode.title, subtitle: entry.showTitle,
            chapter: playback.currentChapter?.title, position: audio.currentTime,
            duration: audio.duration > 0 ? audio.duration : entry.duration, rate: Double(audio.rate),
            isPlaying: audio.isPlaying, sampledAt: .now, skipBackward: audio.skipIntervals.backward,
            skipForward: audio.skipIntervals.forward, artwork: cover(entry.itemId), transcript: transcriptId(playback),
            chapters: entry.chapters.isEmpty ? nil : entry.chapters.map { WatchItem.Chapter(title: $0.title, start: $0.start) }),
            liveText: liveText)
    }

    private func send(_ state: WatchState, force: Bool = false) {
        let session = WCSession.default
        environment.watchLibrary.isWatchAppInstalled = session.activationState == .activated && session.isPaired && session.isWatchAppInstalled
        environment.watchLibrary.wakesWatch = environment.watchLibrary.isWatchAppInstalled && session.isComplicationEnabled
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        if !force, let sent, isPredicted(state, by: sent) { return }
        do {
            try session.updateApplicationContext(WatchMessages.context(state, library: environment.watchLibrary.library))
            sent = state
        } catch {}
    }

    /// The watch's key (or the phone's token) by message when the watch is near, else queued
    /// (`transferUserInfo`, gone once delivered, unlike the context): only the newest queued,
    /// sent again until the watch confirms it saved it (`WatchCommand.accessSaved`).
    private func deliverAccess(force: Bool = false) {
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        let library = environment.watchLibrary
        guard let access = library.accessToDeliver(watchHas: library.inventory?.accessVersion) else { return }
        if access.isAPIKey {
            let version = access.reportedVersion
            if !force, let keySent, keySent.version == version, Date.now.timeIntervalSince(keySent.at) < 60 { return }
            keySent = (version, .now)
        }
        let message = WatchMessages.userInfo(access: access)
        for transfer in session.outstandingUserInfoTransfers where WatchMessages.carriesAccess(transfer.userInfo) { transfer.cancel() }
        if session.isReachable {
            // Not delivered after all: queued instead (WCSession takes calls from any thread).
            nonisolated(unsafe) let queued = message
            session.sendMessage(message, replyHandler: nil) { @Sendable _ in
                WCSession.default.transferUserInfo(queued)
            }
        } else {
            session.transferUserInfo(message)
        }
        library.delivered(access)
    }

    private func isPredicted(_ state: WatchState, by sent: WatchState) -> Bool {
        guard state.liveText == sent.liveText else { return false }
        switch (sent.nowPlaying, state.nowPlaying) {
        case (nil, nil): return true
        case let (old?, new?): return old.predicts(new) && old.artwork == new.artwork
        default: return false
        }
    }

    /// The item's cover, 100 px at most; loaded once, then the state goes out again with it.
    private func cover(_ itemId: String) -> Data? {
        if let known = artwork[itemId] { return known }
        artwork[itemId] = .some(nil)
        Task {
            guard let client = environment.audiobookshelfClient(),
                  let request = try? await client.coverRequest(itemId: itemId, width: 200),
                  let image = try? await CoverLoader.image(for: request, maxPixelSize: 100),
                  let data = UIImage(cgImage: image).jpegData(compressionQuality: 0.7) else { return }
            artwork[itemId] = data
            send(currentState())
        }
        return nil
    }

    // MARK: Live Text

    /// The playing episode's transcript id, with Live Text on and the transcript shown.
    private func transcriptId(_ playback: PlaybackModel) -> String? {
        guard liveText, !playback.sentences.isEmpty else { return nil }
        let key = playback.key
        // A transcript replaced by Kaku's newer one has new lines: read its fingerprint again.
        let cacheKey = "\(key)|\(playback.sentences.count)|\(playback.sentences.last?.text ?? "")"
        if fingerprints[cacheKey] == nil {
            fingerprints[cacheKey] = (try? environment.transcripts.transcript(key: key))?.fingerprint ?? "\(playback.sentences.count)"
        }
        return WatchTranscript.id(key: key, fingerprint: fingerprints[cacheKey]!)
    }

    private func watchTranscript(_ playback: PlaybackModel) -> WatchTranscript? {
        guard let id = transcriptId(playback), let fingerprint = id.split(separator: "#", maxSplits: 1).last else { return nil }
        return WatchTranscript(key: playback.key, fingerprint: String(fingerprint), lines: playback.sentences.map {
            WatchTranscript.Line(position: $0.position, start: $0.start, end: $0.end, text: TappableLine.sentence($0.text))
        })
    }

    /// Part of the playing episode's transcript, if it's still the one the watch asked for.
    private func transcriptPart(_ id: String, from: Int, of playback: PlaybackModel) -> WatchTranscriptPart? {
        if shared?.id != id { shared = watchTranscript(playback) }
        guard let shared, shared.id == id else { return nil }
        return shared.part(from: from)
    }

    // MARK: Commands

    private func perform(_ command: WatchCommand) async -> WatchReply {
        if command == .freshAccess {
            return WatchReply(access: await environment.watchLibrary.freshAccess(), state: currentState())
        }
        if case let .accessSaved(version) = command {
            await environment.watchLibrary.accessSaved(version)
            return WatchReply(state: currentState())
        }
        // Live Text following the watch's own player (milestone 5): a line of an episode this
        // phone isn't playing, from its saved transcript.
        if let key = command.lineKey, environment.playback?.key != key {
            return await performSaved(command, key: key)
        }
        guard let playback = environment.playback else { return reply("Nothing is playing") }
        let audio = playback.audio
        switch command {
        case .togglePlay:
            // Played or paused by hand: closing the lookup leaves it be.
            resumesAfterLookup = false
            audio.toggle()
        case .skipBackward:
            audio.skip(by: -audio.skipIntervals.backward)
        case .skipForward:
            audio.skip(by: audio.skipIntervals.forward)
        case .mark:
            guard let mark = environment.mark(.watch) else { return reply("Nothing is playing") }
            chime()
            return WatchReply(message: "Marked \(mark.time.clockText)", markedAt: mark.time, state: currentState())
        case let .markLine(key, position):
            guard let line = line(key, position, in: playback) else { return reply("That episode isn't playing any more") }
            let entry = playback.entry
            // At the line's start, marked as chosen: Marks shows that line, not the one before.
            guard let mark = environment.mark(.watchLine, itemId: entry.itemId, episodeId: entry.episode.id, showTitle: entry.showTitle,
                                              episodeTitle: entry.episode.title, time: line.start) else { return reply("Couldn't mark it") }
            chime()
            return WatchReply(message: "Marked \(mark.time.clockText)", markedAt: mark.time, state: currentState())
        case let .replayLine(key, position):
            guard let line = line(key, position, in: playback) else { return reply("That episode isn't playing any more") }
            replay(line, in: playback)
        case let .lookUp(key, position, character):
            guard let line = line(key, position, in: playback) else { return reply("That episode isn't playing any more") }
            // As a tap in the transcript does: pause while you read it.
            if audio.isPlaying {
                resumesAfterLookup = true
                audio.pause()
            }
            let page = await lookUp(line, character: character)
            guard let first = page.results.first, let source = page.source else {
                resumeAfterLookup(playback)
                return reply("No dictionary entry")
            }
            lastLookup = (command, page)
            let start = LineLookup.characterIndex(utf16: source.utf16Offset, in: source.text)
            let end = LineLookup.characterIndex(utf16: source.utf16Offset + source.utf16Length, in: source.text)
            let lookup = WatchLookup(
                start: start, length: end - start, expression: first.expression, reading: first.reading,
                meaning: CompactDefinitionSummary.extract(first.glossaries, maximumItems: 1)?.items.first,
                frequency: first.frequencies.first?.values.first?.display, lookupCount: page.lookupCount,
                isMined: environment.common.lookup.mining?.isMined(first) ?? false)
            return WatchReply(lookup: lookup, state: currentState())
        case let .addCard(key, position, character):
            guard let line = line(key, position, in: playback) else { return reply("That episode isn't playing any more") }
            let page = lastLookup.flatMap { $0.command == .lookUp(key: key, line: position, character: character) ? $0.page : nil }
            let found = if let page { page } else { await lookUp(line, character: character) }
            guard let first = found.results.first else { return reply("No dictionary entry") }
            let mining = environment.common.mining
            do {
                _ = try await mining.mine(first, sentence: found.sentence ?? line.text, context: playback.miningContext(for: line))
                let deck = (try? mining.settingsStore.settings())?.deck
                return WatchReply(message: deck.map { "\(first.expression) · \($0)" } ?? first.expression, cardAdded: true, state: currentState())
            } catch {
                return reply("Set up Anki in Kiku's settings to add cards")
            }
        case .endLookup:
            resumeAfterLookup(playback)
        case let .transcriptPart(id, from):
            guard let part = transcriptPart(id, from: from, of: playback) else { return reply("That transcript isn't playing any more") }
            return WatchReply(transcriptPart: part, state: currentState())
        case .freshAccess, .accessSaved:
            break
        case let .seek(key, time):
            guard key == playback.key else { return reply("That episode isn't playing any more") }
            audio.seek(to: time)
        case let .setRate(rate):
            playback.setSpeed(rate)
        }
        return WatchReply(state: currentState())
    }

    /// Live Text's commands for an episode that isn't playing here: its saved transcript, and for
    /// a card the episode's own audio (as Marks finds it). Nothing here pauses or plays.
    private func performSaved(_ command: WatchCommand, key: String) async -> WatchReply {
        if case let .transcriptPart(id, from) = command {
            if savedShared?.id != id { savedShared = savedTranscript(key) }
            guard let part = savedShared.flatMap({ $0.id == id ? $0.part(from: from) : nil }) else {
                return reply("That transcript isn't on this iPhone any more")
            }
            return WatchReply(transcriptPart: part, state: currentState())
        }
        guard let info = try? environment.transcripts.transcript(key: key) else { return reply("That transcript isn't on this iPhone any more") }
        let sentences = (try? environment.transcripts.sentences(key: key)) ?? []
        switch command {
        case let .markLine(_, position):
            guard let line = sentences.first(where: { $0.position == position }),
                  let mark = environment.mark(.watchLine, itemId: info.itemId, episodeId: info.episodeId, showTitle: info.showTitle,
                                              episodeTitle: info.episodeTitle, time: line.start) else { return reply("Couldn't mark it") }
            return WatchReply(message: "Marked \(mark.time.clockText)", markedAt: mark.time, state: currentState())
        case let .lookUp(_, position, character):
            guard let line = sentences.first(where: { $0.position == position }) else { return reply("Couldn't find that line") }
            let page = await lookUp(line, character: character)
            guard let first = page.results.first, let source = page.source else { return reply("No dictionary entry") }
            lastLookup = (command, page)
            let start = LineLookup.characterIndex(utf16: source.utf16Offset, in: source.text)
            let end = LineLookup.characterIndex(utf16: source.utf16Offset + source.utf16Length, in: source.text)
            return WatchReply(lookup: WatchLookup(
                start: start, length: end - start, expression: first.expression, reading: first.reading,
                meaning: CompactDefinitionSummary.extract(first.glossaries, maximumItems: 1)?.items.first,
                frequency: first.frequencies.first?.values.first?.display, lookupCount: page.lookupCount,
                isMined: environment.common.lookup.mining?.isMined(first) ?? false), state: currentState())
        case let .addCard(_, position, character):
            guard let line = sentences.first(where: { $0.position == position }) else { return reply("Couldn't find that line") }
            let page = lastLookup.flatMap { $0.command == .lookUp(key: key, line: position, character: character) ? $0.page : nil }
            let found = if let page { page } else { await lookUp(line, character: character) }
            guard let first = found.results.first else { return reply("No dictionary entry") }
            let miscInfo = CardSource.miscInfo(show: info.showTitle, episode: info.episodeTitle, time: line.start)
            var context: any MiningContext = TextMiningContext(miscInfo: miscInfo)
            if let entry = await environment.entry(itemId: info.itemId, episodeId: info.episodeId, showTitle: info.showTitle) {
                let audio = EpisodeAudio(entry: entry)
                if await audio.resolve(environment: environment) == nil { context = audio.miningContext(for: line) }
            }
            let mining = environment.common.mining
            do {
                _ = try await mining.mine(first, sentence: found.sentence ?? TappableLine.sentence(line.text), context: context)
                let deck = (try? mining.settingsStore.settings())?.deck
                return WatchReply(message: deck.map { "\(first.expression) · \($0)" } ?? first.expression, cardAdded: true, state: currentState())
            } catch {
                return reply("Set up Anki in Kiku's settings to add cards")
            }
        default:
            return WatchReply(state: currentState())
        }
    }

    /// An episode's saved transcript, for the watch (its lines as the player shows them).
    private func savedTranscript(_ key: String) -> WatchTranscript? {
        guard let id = WatchLibraryModel.transcriptId(key, in: environment.transcripts),
              let fingerprint = id.split(separator: "#", maxSplits: 1).last,
              let sentences = try? environment.transcripts.sentences(key: key), !sentences.isEmpty else { return nil }
        return WatchTranscript(key: key, fingerprint: String(fingerprint), lines: sentences.map {
            WatchTranscript.Line(position: $0.position, start: $0.start, end: $0.end, text: TappableLine.sentence($0.text))
        })
    }

    private func resumeAfterLookup(_ playback: PlaybackModel) {
        guard resumesAfterLookup else { return }
        resumesAfterLookup = false
        if !playback.audio.isPlaying { playback.audio.play() }
    }

    private func reply(_ message: String) -> WatchReply {
        WatchReply(message: message, state: currentState())
    }

    private func line(_ key: String, _ position: Int, in playback: PlaybackModel) -> AudioSentence? {
        guard playback.key == key else { return nil }
        return playback.sentences.first { $0.position == position }
    }

    /// The same lookup a tap in the transcript makes (it's counted, and kept in history).
    private func lookUp(_ line: AudioSentence, character: Int) async -> LookupResultPage {
        let text = TappableLine.sentence(line.text)
        let offset = String(text.prefix(character)).utf16.count
        return await environment.common.lookup.lookup(text: text, utf16Offset: offset, keepsSource: true)
    }

    /// The line's clip on the phone (the transcript's clip path). The episode pauses for it and
    /// plays again after.
    private func replay(_ line: AudioSentence, in playback: PlaybackModel) {
        if playback.audio.isPlaying {
            resumesAfterClip = true
            playback.audio.pause()
        }
        playback.clip.stop()
        playback.playClip(line)
        resumeAfterClip(playback)
    }

    private func resumeAfterClip(_ playback: PlaybackModel) {
        let playing = withObservationTracking { playback.clip.isPlaying } onChange: { [weak self, weak playback] in
            Task { @MainActor in
                guard let self, let playback else { return }
                self.resumeAfterClip(playback)
            }
        }
        guard !playing, resumesAfterClip else { return }
        resumesAfterClip = false
        // Not if the episode was played or changed meanwhile.
        if environment.playback === playback, !playback.audio.isPlaying { playback.audio.play() }
    }

    /// A mark the watch made while the phone was out of reach: at the place the watch worked out.
    private func markQueued(_ queued: WatchQueuedMark) {
        environment.mark(queued.wholeLine == true ? .watchLine : .watch, itemId: queued.itemId, episodeId: queued.episodeId,
                         showTitle: queued.subtitle, episodeTitle: queued.title, time: queued.position)
    }

    /// As with AirPods: a chime you hear, but never out loud through the speaker.
    private func chime() {
        if Self.playsToHeadphones { MarkChime.play() }
    }

    private static var playsToHeadphones: Bool {
        let personal: Set<AVAudioSession.Port> = [.headphones, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP]
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains { personal.contains($0.portType) }
    }

    // MARK: WCSessionDelegate

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: (any Error)?) {
        let inventory = WatchMessages.inventory(from: session.receivedApplicationContext)
        Task { @MainActor in
            if let inventory { self.environment.watchLibrary.received(inventory) }
            self.send(self.currentState(), force: true)
            self.deliverAccess(force: true)
            // Transfers carry on across launches.
            self.followTransfers()
        }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: (any Error)?) {
        let key = WatchMessages.fileKey(from: fileTransfer.file.metadata)
        let url = fileTransfer.file.fileURL
        let message = error?.localizedDescription
        Task { @MainActor in
            try? FileManager.default.removeItem(at: url)
            guard let key else { return }
            let library = self.environment.watchLibrary
            library.sending[key] = nil
            // Not for one cancelled because it was removed or the watch has it.
            if let message, library.contains(key), library.status(key).state != .ready { library.sendFailed(key, message) }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        guard session.isReachable else { return }
        Task { @MainActor in self.deliverAccess(force: true) }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.send(self.currentState(), force: true) }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    /// Another watch was paired: start again with it.
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                             replyHandler: @escaping ([String: Any]) -> Void) {
        let command = WatchMessages.command(from: message)
        nonisolated(unsafe) let reply = replyHandler
        if let listening = WatchMessages.listening(from: message) {
            // Sync Now from the watch, or listening sent while the phone is near.
            Task { @MainActor in
                let applied = self.environment.watchLibrary.apply(listening)
                reply(WatchMessages.message(acknowledged: applied))
                self.send(self.currentState(), force: true)
            }
            return
        }
        Task { @MainActor in
            guard let command else { return reply([:]) }
            reply(WatchMessages.message(await self.perform(command)))
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if let removed = WatchMessages.removedKey(from: userInfo) {
            Task { @MainActor in self.environment.watchLibrary.remove(removed) }
            return
        }
        if let listening = WatchMessages.listening(from: userInfo) {
            // The acknowledgement goes back in the context.
            Task { @MainActor in
                self.environment.watchLibrary.apply(listening)
                self.send(self.currentState(), force: true)
            }
            return
        }
        // The watch confirmed a key while the phone was out of reach.
        if let command = WatchMessages.command(from: userInfo), case .accessSaved = command {
            Task { @MainActor in _ = await self.perform(command) }
            return
        }
        guard let queued = WatchMessages.queuedMark(from: userInfo) else { return }
        Task { @MainActor in self.markQueued(queued) }
    }

    /// The watch's context: where each item on it is.
    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let inventory = WatchMessages.inventory(from: applicationContext) else { return }
        Task { @MainActor in
            self.environment.watchLibrary.received(inventory)
            // The watch is in use: a key that's due is replaced, and one it lacks is sent.
            await self.environment.watchLibrary.renewIfDue()
            self.deliverAccess()
        }
    }

}
#endif
