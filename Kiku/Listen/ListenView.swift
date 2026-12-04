import AppCommon
import AudiobookshelfKit
import SwiftUI

enum ListenRoute: Hashable {
    case library
    /// One library, opened from the sidebar.
    case only(AudiobookshelfLibrary)
    case show(String)
    case book(String)
    /// See All under New Episodes.
    case newEpisodes
    /// Up Next, to reorder and clear.
    case upNext
    /// Shows and episodes by title (the search button, as in Yomu's Library and Miru's Watch).
    case search
}

/// What a Listen route opens (also in the Mac's library rows).
struct ListenDestination: View {
    let route: ListenRoute

    var body: some View {
        switch route {
        case .library: LibraryView()
        case .only(let library): LibraryView(only: library)
        case .show(let id): ShowView(itemId: id)
        case .book(let id): BookView(itemId: id)
        case .newEpisodes: AllNewEpisodesView()
        case .upNext: UpNextView()
        case .search: ListenSearchView()
        }
    }
}

/// Every new episode (See All).
private struct AllNewEpisodesView: View {
    @Environment(KikuEnvironment.self) private var environment

    var body: some View {
        ScrollView { EpisodeList(entries: environment.library.newEpisodes).padding() }
            .navigationTitle("New Episodes")
    }
}

/// The Listen tab (K1): today's numbers, Continue Listening, New Episodes, and the Library. On
/// a wide screen the home stays on the left and shows open on the right.
struct ListenView: View {
    /// New Episodes on the home screen; See All has the rest.
    static let newEpisodesShown = 6

    @Environment(KikuEnvironment.self) private var environment
    @Environment(\.scenePhase) private var scenePhase
    @State private var today: TodaySummary?
    @State private var path: [ListenRoute] = []
    /// The account the library on screen was loaded for.
    @State private var shownAccount: String?
    /// Signing in again after Audiobookshelf refused the kept sign-in.
    @State private var signingIn = false

    /// The Audiobookshelf server and user ("" signed out).
    private var account: String {
        environment.common.serverAccounts[.audiobookshelf].map { "\($0.baseURL.absoluteString) \($0.username ?? "")" } ?? ""
    }
    /// Bumped when the Listen tab is tapped again.
    var reset = 0

    private var library: PodcastLibrary { environment.library }

    private var connectAudiobookshelf: some View {
        ContentUnavailableView {
            Label("Connect Audiobookshelf", systemImage: "headphones")
        } description: {
            Text("Sign in to your Audiobookshelf server in Settings to see your podcasts.")
        } actions: {
            Button("Open Settings") { environment.selectedTab = .settings }
                .buttonStyle(.borderedProminent)
                .filledButtonTint()
                .accessibilityIdentifier("listen.openSettings")
        }
    }

    var body: some View {
        WideSplitStack(path: $path) {
            Group {
                if !environment.common.accountsLoaded {
                    ProgressView()
                } else if environment.common.serverAccounts[.audiobookshelf] == nil {
                    // Scrolls when it doesn't fit (the largest text sizes), so Open Settings can
                    // always be reached above the mini player.
                    ViewThatFits(in: .vertical) {
                        connectAudiobookshelf
                        ScrollView { connectAudiobookshelf }
                    }
                } else {
                    home
                }
            }
            .navigationTitle("Listen")
            .toolbar {
                if environment.common.serverAccounts[.audiobookshelf] != nil {
                    ToolbarItem(placement: .primaryAction) {
                        SplitLink(value: ListenRoute.search) {
                            Label("Search", systemImage: "magnifyingglass")
                        }
                        .accessibilityIdentifier("listen.search")
                    }
                }
            }
        } destination: { route in
            ListenDestination(route: route)
        } empty: {
            // Wide, nothing picked yet: the library beside the home screen.
            LibraryView()
        }
        .onChange(of: reset) {
            path = []
        }
        .onChange(of: environment.requestedLibrary, initial: true) { _, library in
            guard let library else { return }
            environment.requestedLibrary = nil
            path = [.only(library)]
        }
        .task(id: account) {
            // Another server or user than the library on screen came from: start clean.
            if let shown = shownAccount, shown != account {
                environment.stopPlayback()
                library.clear()
            }
            shownAccount = account
            if library.shows.isEmpty { await library.refresh() }
        }
        .onAppear { loadToday() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { loadToday() }
        }
        .sheet(isPresented: $signingIn, onDismiss: { Task { await library.refresh() } }) {
            NavigationStack {
                AudiobookshelfSettingsView(environment: environment.common, tokens: environment.tokens, appName: "Kiku")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { signingIn = false }
                                .accessibilityIdentifier("signIn.done")
                        }
                    }
            }
            .frame(minWidth: 420, minHeight: 480)
        }
        .onChange(of: environment.playback?.audio.isPlaying) {
            today = TodaySummary.load(kind: .listening, environment: environment.common)
        }
    }

    /// At once from the device, then with the mining deck asked for again.
    private func loadToday() {
        today = TodaySummary.load(kind: .listening, environment: environment.common)
        Task { today = await TodaySummary.refreshed(kind: .listening, environment: environment.common) }
    }

    private var home: some View {
        let kinds = library.shownKinds()
        return ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if library.sessionExpired {
                    SessionExpiredBanner { signingIn = true }
                }
                if library.isOffline {
                    Label("Can't reach Audiobookshelf. Your library is from the last time it loaded, and downloaded episodes play.",
                          systemImage: "wifi.slash")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("listen.offline")
                }
                if let today {
                    TodayRow(kind: .listening, today: today) { environment.selectedTab = .stats }
                }
                if !library.continueListening.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Continue Listening").font(.title2.bold())
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(alignment: .top, spacing: 14) {
                                ForEach(library.continueListening) { entry in
                                    ContinueCard(entry: entry)
                                }
                            }
                        }
                        .shelfScrollClip()
                    }
                }
                if !environment.upNext.isEmpty {
                    UpNextShelf()
                }
                if library.isOffline, !environment.downloadedEntries.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Downloaded").font(.title2.bold())
                        EpisodeList(entries: environment.downloadedEntries)
                    }
                }
                if kinds.books, !library.recentlyAddedBooks.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        header("Recently Added", library: true)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(alignment: .top, spacing: 14) {
                                ForEach(library.recentlyAddedBooks) { BookCard(book: $0) }
                            }
                        }
                        .shelfScrollClip()
                    }
                } else if kinds.books, !kinds.podcasts {
                    // Audiobooks only, nothing to show yet: the Library link, and why.
                    VStack(alignment: .leading, spacing: 8) {
                        header("Recently Added", library: true)
                        if library.isLoading {
                            ProgressView().frame(maxWidth: .infinity).padding(.vertical)
                        } else if let error = library.error, !library.isOffline, !library.sessionExpired {
                            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary).padding(.vertical)
                        }
                    }
                }
                if kinds.podcasts {
                    VStack(alignment: .leading, spacing: 8) {
                        header("New Episodes", library: !kinds.books || library.recentlyAddedBooks.isEmpty)
                        if library.newEpisodes.isEmpty {
                            Group {
                                if library.isLoading {
                                    ProgressView().frame(maxWidth: .infinity)
                                } else if let error = library.error, !library.isOffline, !library.sessionExpired {
                                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                                } else if !library.isOffline, !library.sessionExpired {
                                    Text("You're up to date.").foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical)
                        } else {
                            EpisodeList(entries: Array(library.newEpisodes.prefix(Self.newEpisodesShown)))
                            if library.newEpisodes.count > Self.newEpisodesShown {
                                // A route like the rest, so the Listen tab tapped again leaves it.
                                SplitLink(value: ListenRoute.newEpisodes) {
                                    Text("See All \(library.newEpisodes.count)").frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .buttonBorderShape(.capsule)
                                .accessibilityIdentifier("newEpisodes.seeAll")
                            }
                        }
                    }
                }
            }
            .padding()
        }
        .refreshableByCommand {
            CoverLoader.recheck()
            await library.refresh()
        }
    }
}

extension ListenView {
    /// A section's title, with the Library link on the first section.
    fileprivate func header(_ title: String, library: Bool) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.title2.bold())
            Spacer()
            if library {
                SplitLink("Library", value: ListenRoute.library)
                    .accessibilityIdentifier("listen.library")
            }
        }
    }
}

/// A Recently Added card: the book's cover, title and author; opens the book.
private struct BookCard: View {
    let book: AudiobookshelfItem

    var body: some View {
        SplitLink(value: ListenRoute.book(book.id)) {
            VStack(alignment: .leading, spacing: 6) {
                ShowCover(itemId: book.id, cornerRadius: 16)
                Text(book.title).font(.subheadline).lineLimit(2).multilineTextAlignment(.leading)
                if let author = book.media.metadata.authorName ?? book.media.metadata.author {
                    Text(author).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(width: 160)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("listen.recentBook")
    }
}

/// Episode rows on a rounded background (New Episodes, and Downloaded when offline).
private struct EpisodeList: View {
    let entries: [EpisodeEntry]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                if index > 0 { Divider().padding(.leading, 68) }
                NewEpisodeRow(entry: entry)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
        .background(.background.secondary, in: .rect(cornerRadius: 20))
    }
}

/// A Continue Listening card: square artwork with progress, the title and the time left.
private struct ContinueCard: View {
    @Environment(KikuEnvironment.self) private var environment
    let entry: EpisodeEntry

    var body: some View {
        Button { environment.play(entry) } label: {
            VStack(alignment: .leading, spacing: 6) {
                ShowCover(itemId: entry.itemId, cornerRadius: 16)
                    .overlay(alignment: .bottom) {
                        GeometryReader { proxy in
                            Capsule().fill(.white.opacity(0.35)).frame(height: 4)
                                .overlay(alignment: .leading) {
                                    Capsule().fill(.tint).frame(width: proxy.size.width * entry.fraction, height: 4)
                                }
                        }
                        .frame(height: 4)
                        .padding(10)
                    }
                Text(entry.episode.title).font(.subheadline).lineLimit(2).multilineTextAlignment(.leading)
                Text("\(entry.timeLeft.lengthText) left").font(.footnote).foregroundStyle(.secondary)
            }
            .frame(width: 160)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("listen.continue")
    }
}

/// Search from Listen's search button: its field is active on opening.
private struct ListenSearchView: View {
    @State private var query = ""
    @State private var searching = false
    @State private var opened = false

    var body: some View {
        Group {
            if query.isEmpty {
                ContentUnavailableView("Search", systemImage: "magnifyingglass",
                                       description: Text("Shows, books and episodes by title."))
            } else {
                SearchResults(query: query)
            }
        }
        .searchable(text: $query, isPresented: $searching, prompt: "Shows and episodes")
        .onAppear {
            if !opened { searching = true }
            opened = true
        }
        .navigationTitle("Search")
    }
}

/// Shows and episodes whose titles match (K1's search; transcript search lives in Marks).
private struct SearchResults: View {
    @Environment(KikuEnvironment.self) private var environment
    let query: String

    var body: some View {
        let library = environment.library
        let shows = (library.shows + library.books).filter { $0.title.localizedCaseInsensitiveContains(query) }
        let episodes = (library.newEpisodes + library.showEpisodes.values.flatMap { $0 }.map { library.entry($0) })
            .filter { $0.episode.title.localizedCaseInsensitiveContains(query) }
        let unique = Dictionary(episodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }).values
            .sorted { ($0.episode.publishedAt ?? 0) > ($1.episode.publishedAt ?? 0) }
        List {
            if !shows.isEmpty {
                Section("Shows and Books") {
                    ForEach(shows) { show in
                        SplitLink(value: show.isBook ? ListenRoute.book(show.id) : ListenRoute.show(show.id), rowStyle: true) {
                            HStack(spacing: 12) {
                                ShowCover(itemId: show.id).frame(width: 44, height: 44)
                                Text(show.title)
                            }
                        }
                    }
                }
            }
            if !unique.isEmpty {
                Section("Episodes") {
                    ForEach(unique) { NewEpisodeRow(entry: $0) }
                }
            }
            if shows.isEmpty && unique.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
    }
}

/// Audiobookshelf refused the sign-in Kiku kept: what still works, and the way back.
private struct SessionExpiredBanner: View {
    let signIn: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Your Audiobookshelf sign-in expired", systemImage: "person.crop.circle.badge.exclamationmark")
                .font(.headline)
            Text("Downloaded episodes still play, and your progress is kept to send once you're signed in again.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button("Sign In Again", action: signIn)
                .buttonStyle(.borderedProminent)
                .filledButtonTint()
                .accessibilityIdentifier("listen.signInAgain")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.orange.opacity(0.12), in: .rect(cornerRadius: 16))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("listen.sessionExpired")
    }
}
