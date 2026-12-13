import AppCommon
import Core
import KavitaKit
import SwiftUI

/// Settings ▸ Storage ▸ Downloaded: volumes downloading and on the device, by series, so
/// everything downloaded is visible and removable.
struct DownloadedVolumesView: View {
    @Environment(AppEnvironment.self) private var environment
    @State private var confirmsDelete: DownloadGroup?
    @State private var otherServers: [ReaderNamespace.Archived] = []
    @State private var otherSizes: [String: Int64] = [:]
    @State private var confirmsRemoveServer: ReaderNamespace.Archived?

    private var downloader: VolumeDownloader { environment.downloader }
    private var all: [DownloadRecord] { downloader.records.values.sorted { $0.createdAt < $1.createdAt } }
    private var active: [DownloadRecord] { all.filter { $0.state != .done } }
    private var groups: [DownloadGroup] { DownloadStore.grouped(all.filter { $0.state == .done }) }
    private var usedBytes: Int64 { all.reduce(0) { $0 + ($1.state == .done ? ($1.bytesTotal ?? 0) : $1.bytesDone) } }

    var body: some View {
        List {
            Section {
                DownloadStorageHeader(used: usedBytes)
            }
            if let error = downloader.lastError {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if all.isEmpty {
                DownloadsEmptySection("Download volumes from a series to read them offline. Nothing downloads unless you ask.")
            }
            if !active.isEmpty {
                Section("Downloading") {
                    ForEach(active) { record in
                        let activity = record.id.flatMap { downloader.activity[$0] }
                        DownloadRow(record: record.withSeriesInDetail.markingAutomatic, waitingReason: downloader.waitingReason,
                                    activity: activity?.text, activityFraction: activity?.fraction,
                                    onPause: { downloader.pause(record) },
                                    onResume: { downloader.resume(record) },
                                    onDelete: { Task { await downloader.delete(record) } })
                    }
                }
            }
            if !otherServers.isEmpty {
                // Other Kavita servers this device has used: what's kept for them, until removed.
                Section {
                    ForEach(otherServers) { server in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(server.label.isEmpty ? "From Before" : server.label)
                                Text(otherServerDetail(server)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Remove", role: .destructive) { confirmsRemoveServer = server }
                                .buttonStyle(.borderless)
                        }
                    }
                } header: {
                    Text("Other Kavita Servers")
                } footer: {
                    Text("Downloads, reading places and settings kept from servers you've signed out of or switched away from. They come back when you sign in there again.")
                }
            }
            ForEach(groups) { group in
                Section {
                    ForEach(group.downloads) { record in
                        let activity = record.id.flatMap { downloader.activity[$0] }
                        DownloadRow(record: record.markingAutomatic,
                                    activity: activity?.text ?? (VolumeDownloader.extra(record)?.textPending == true ? "Waiting to read text" : nil),
                                    activityFraction: activity?.fraction,
                                    onPause: {}, onResume: {},
                                    onDelete: { Task { await downloader.delete(record) } })
                    }
                } header: {
                    header(group)
                }
            }
        }
        .navigationTitle("Downloaded")
        .task { await loadOtherServers() }
        .confirmationDialog("Remove what's kept for \(confirmsRemoveServer.map { $0.label.isEmpty ? "the earlier books" : $0.label } ?? "")?",
                            isPresented: Binding(get: { confirmsRemoveServer != nil }, set: { if !$0 { confirmsRemoveServer = nil } }),
                            titleVisibility: .visible) {
            Button("Remove Downloads and Places", role: .destructive) {
                if let server = confirmsRemoveServer { Task { await removeOtherServer(server) } }
            }
        }
        .confirmationDialog("Remove every downloaded volume of \(confirmsDelete?.seriesTitle ?? "")?",
                            isPresented: Binding(get: { confirmsDelete != nil }, set: { if !$0 { confirmsDelete = nil } }),
                            titleVisibility: .visible) {
            Button("Remove \(confirmsDelete?.downloads.count ?? 0) Downloads", role: .destructive) {
                let records = confirmsDelete?.downloads ?? []
                Task { for record in records { await downloader.delete(record) } }
            }
        }
    }

    private func otherServerDetail(_ server: ReaderNamespace.Archived) -> String {
        let size = otherSizes[server.serverKey].map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "…"
        return server.downloads == 1 ? "1 downloaded volume · \(size)" : "\(server.downloads) downloaded volumes · \(size)"
    }

    private func loadOtherServers() async {
        otherServers = (try? await environment.database.reader.read { try ReaderNamespace.archived($0) }) ?? []
        let base = environment.storageBase
        for server in otherServers {
            otherSizes[server.serverKey] = await Task.detached { ReaderStorageFolders.size(base: base, folder: server.folder) }.value
        }
    }

    private func removeOtherServer(_ server: ReaderNamespace.Archived) async {
        guard let folder = try? await environment.database.writer.write({ try ReaderNamespace.remove(server.serverKey, $0) }) else { return }
        let base = environment.storageBase
        await Task.detached { ReaderStorageFolders.remove(base: base, folder: folder) }.value
        await loadOtherServers()
    }

    private func header(_ group: DownloadGroup) -> some View {
        HStack {
            #if os(macOS)
            // In the Settings window a series page would open its reader in the main window behind.
            Text(group.seriesTitle)
            #else
            if let id = group.seriesKey.flatMap(Int.init), let series = try? environment.kavitaLibrary.cachedSeries(id: id) {
                // By destination, like the screens that lead here (a value pushed from them joined
                // the Library's path and could rebuild them in front, as in #145).
                NavigationLink {
                    SeriesDetailView(series: series)
                } label: {
                    Text(group.seriesTitle)
                }
            } else {
                Text(group.seriesTitle)
            }
            #endif
            Spacer()
            Text(group.bytes.storageText)
            Menu {
                Button("Remove All", systemImage: "trash", role: .destructive) { confirmsDelete = group }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuIndicator(.hidden)
            .buttonStyle(.borderless)
        }
    }
}

extension DownloadRecord {
    /// Automatic downloads say so in their detail line.
    fileprivate var markingAutomatic: DownloadRecord {
        guard VolumeDownloader.extra(self)?.isAutomatic == true else { return self }
        var record = self
        record.detail = [detail, "Automatic"].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " · ")
        return record
    }
}

/// A Kavita server's files in the reader storage: its `Pages` and `Books` (the first server's
/// root is the storage folder itself, which also holds other servers' roots and the fonts).
nonisolated enum ReaderStorageFolders {
    static func folders(base: URL, folder: String) -> [URL] {
        let root = folder.isEmpty ? base : base.appending(path: folder)
        return [root.appending(path: "Pages"), root.appending(path: "Books")]
    }

    static func size(base: URL, folder: String) -> Int64 {
        folders(base: base, folder: folder).reduce(0) { total, url in
            let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])
            var bytes: Int64 = 0
            while let file = files?.nextObject() as? URL {
                bytes += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
            return total + bytes
        }
    }

    static func remove(base: URL, folder: String) {
        for url in folders(base: base, folder: folder) { try? FileManager.default.removeItem(at: url) }
        // A server's own root (not the storage folder) goes with them.
        if !folder.isEmpty { try? FileManager.default.removeItem(at: base.appending(path: folder)) }
    }
}
