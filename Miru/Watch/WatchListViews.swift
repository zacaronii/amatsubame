import AppCommon
import Core
import JellyfinKit
import SwiftUI

/// Add to / Remove from Watch List in a tile's menu (an episode's acts on its show).
struct WatchListMenuItem: View {
    @Environment(PlayerEnvironment.self) private var environment
    let item: JellyfinItem

    var body: some View {
        if environment.showsWatchList, item.watchListTarget != nil {
            if environment.isWatchListed(item) {
                Button("Remove from Watch List", systemImage: "bookmark.slash") { environment.setWatchListed(item, false) }
            } else {
                Button("Add to Watch List", systemImage: "bookmark") { environment.setWatchListed(item, true) }
            }
        }
    }
}

/// The watch list button on a show's or film's page, next to Play.
struct WatchListButton: View {
    @Environment(PlayerEnvironment.self) private var environment
    let item: JellyfinItem

    var body: some View {
        let listed = environment.isWatchListed(item)
        Button {
            environment.setWatchListed(item, !listed)
        } label: {
            Label(listed ? "Remove from Watch List" : "Add to Watch List", systemImage: listed ? "bookmark.fill" : "bookmark")
                .labelStyle(.iconOnly)
                .font(.headline)
                .padding(.vertical, 6)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .accessibilityIdentifier("series.watchList")
        .accessibilityValue(listed ? "on" : "off")
    }
}

/// The Watch tab's Watch List row: its first shows and films, and See All for the rest.
struct WatchListShelf: View {
    let items: [WatchListItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                NavigationLink(value: WatchListRoute()) {
                    Text("Watch List").font(.title2.bold()).foregroundStyle(.primary).lineLimit(1)
                }
                .buttonStyle(.plain)
                Spacer()
                NavigationLink("See All", value: WatchListRoute())
                    .textButtonTint()
                    .accessibilityIdentifier("watchList.seeAll")
            }
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(items.prefix(20), id: \.id) { item in
                        WatchListPoster(item: item).frame(width: 110)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .shelfScrollClip()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("watchList.row")
    }
}

/// The whole watch list.
struct WatchListView: View {
    @Environment(PlayerEnvironment.self) private var environment

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110, maximum: 180), spacing: 16, alignment: .top)], spacing: 20) {
                ForEach(environment.watchList, id: \.id) { WatchListPoster(item: $0) }
            }
            .padding()
        }
        .overlay {
            if environment.watchList.isEmpty {
                ContentUnavailableView("Nothing on Your Watch List", systemImage: "bookmark",
                                       description: Text("Add shows and films from their page, or by touching and holding a poster."))
            }
        }
        .navigationTitle("Watch List")
        .refreshableByCommand {
            CoverLoader.recheck()
            await environment.refreshWatchList(libraries: environment.libraries)
        }
    }
}

/// A poster on the watch list. A season or episode another app added opens its show.
private struct WatchListPoster: View {
    @Environment(PlayerEnvironment.self) private var environment
    let item: WatchListItem

    private var opens: JellyfinItem {
        if item.type == "Series" || item.type == "Movie" { return item.jellyfinItem }
        guard let seriesId = item.seriesId else { return item.jellyfinItem }
        return JellyfinItem(id: seriesId, name: item.seriesName ?? item.name, type: "Series")
    }

    private var title: String {
        guard item.type == "Season" || item.type == "Episode", let show = item.seriesName else { return item.name }
        return "\(show) · \(item.name)"
    }

    var body: some View {
        NavigationLink(value: opens) {
            VStack(alignment: .leading, spacing: 6) {
                JellyfinImage(itemId: item.id, tag: item.imageTag, aspectRatio: 2 / 3, placeholder: item.type == "Movie" ? "film" : "tv")
                    .overlay(alignment: .topTrailing) { UnwatchedBadge(userData: item.jellyfinItem.userData) }
                Text(title)
                    .font(.caption)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            // This entry itself (a season or episode another app added, too).
            Button("Remove from Watch List", systemImage: "bookmark.slash") { environment.removeFromWatchList(item) }
        }
        .accessibilityLabel(title)
        .accessibilityIdentifier("watchList.\(item.name)")
    }
}

/// The whole watch list's place on the Watch tab's path.
struct WatchListRoute: Hashable {}
