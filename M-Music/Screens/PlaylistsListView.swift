//
//  PlaylistsListView.swift
//  M-Music
//
//  Created by Ivan on 02.09.2026.
//

import SwiftUI

private enum PlaylistSortField: LocalizedStringKey, CaseIterable {
    case name = "Name"
    case creationDate = "Creation date"
    case updateDate = "Update date"

    var storageKey: String {
        switch self {
        case .name: return "name"
        case .creationDate: return "creationDate"
        case .updateDate: return "updateDate"
        }
    }

    init(storageKey: String) {
        self = Self.allCases.first { $0.storageKey == storageKey } ?? .name
    }
}

private enum PlaylistSortOrder: LocalizedStringKey, CaseIterable {
    case ascending = "Ascending"
    case descending = "Descending"

    var storageKey: String {
        switch self {
        case .ascending: return "ascending"
        case .descending: return "descending"
        }
    }

    init(storageKey: String) {
        self = Self.allCases.first { $0.storageKey == storageKey } ?? .ascending
    }
}

struct PlaylistsListView: View {
    @Namespace private var playlistZoomNamespace
    @Environment(\.displayScale) private var displayScale

    private let client = SubsonicClient.shared

    @State private var searchText = ""

    @State private var playlists: [PlaylistSummary] = []
    /// Cached result of filtering `playlists`, recomputed only by `updateDisplayedPlaylists()`
    /// rather than on every `body` evaluation — see `AlbumsListView.displayedAlbums`.
    @State private var displayedPlaylists: [PlaylistSummary] = []
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var hasLoadedOnce = false

    @State private var isCreatingPlaylist = false
    /// The playlist whose screen is open from the list.
    @State private var route: PlaylistSummary?

    @AppStorage("library.playlistsDisplayStyle") private var displayStyleStorage = LibraryDisplayStyle.grid.storageKey
    @AppStorage("playlistsList.sortField") private var sortFieldStorage = PlaylistSortField.name.storageKey
    @AppStorage("playlistsList.sortOrder") private var sortOrderStorage = PlaylistSortOrder.ascending.storageKey
    @AppStorage(OfflineModeSettings.Keys.showUnavailableInLists) private var showUnavailableInLists = true

    /// Keeps the content hidden on first open until the first screenful's images are in memory.
    @State private var imageReadiness = ImageReadiness()
    /// Where each displayed row is, for warming the ones below a row that scrolls into view.
    @State private var rowPositions = RowPositions()
    /// Where the user last was, to warm around on resume — see `onAppResume`.
    @State private var lastSeen = LastSeenIndex()
    /// Which playlists to warm as the screen scrolls.
    @State private var prefetcher = ListPrefetcher()
    @ObservedObject private var downloads = DownloadStore.shared
    @ObservedObject private var libraryCacheStatus = LibraryCacheStatus.shared
    @ObservedObject private var networkMonitor = NetworkMonitor.shared

    private var displayStyle: LibraryDisplayStyle {
        LibraryDisplayStyle(storageKey: displayStyleStorage)
    }

    private var sortField: Binding<PlaylistSortField> {
        Binding(
            get: { PlaylistSortField(storageKey: sortFieldStorage) },
            set: { sortFieldStorage = $0.storageKey }
        )
    }

    private var sortOrder: Binding<PlaylistSortOrder> {
        Binding(
            get: { PlaylistSortOrder(storageKey: sortOrderStorage) },
            set: { sortOrderStorage = $0.storageKey }
        )
    }

    private let gridColumns = [
        GridItem(.flexible(), spacing: 16),
        GridItem(.flexible(), spacing: 16),
    ]

    var body: some View {
        Group {
            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let loadError {
                Text(loadError)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
            } else if displayedPlaylists.isEmpty {
                Text("No playlists found.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !imageReadiness.isReady {
                // Opened before the first screenful's images were ready: hold the content back
                // until they are (see `ImageReadiness`) rather than showing placeholders.
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                switch displayStyle {
                case .grid:
                    ScrollView {
                        playlistsGrid
                    }
                    .reportsScrollActivity()
                case .list:
                    playlistsList
                }
            }
        }
        .refreshable { await performRefresh() }
        .navigationDestination(item: $route) { playlist in
            LazyDestination { PlaylistView(playlist: playlist, zoomNamespace: playlistZoomNamespace) }
        }
        .onAppResume {
            warm(ListPrefetcher.plan(from: lastSeen.index, count: displayedPlaylists.count, window: prefetchWindow))
        }
        .navigationTitle("Playlists")
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search")
        .toolbar {
            createButton
            sortButton
        }
        .createPlaylistAlerts(
            isPresented: $isCreatingPlaylist,
            existingNames: { playlists.map(\.name) },
            onCreated: { await performRefresh(force: true) }
        )
        .task { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .playlistDidChange)) { notification in
            guard let changed = notification.changedPlaylist,
                  let index = playlists.firstIndex(where: { $0.id == changed.id }),
                  playlists[index] != changed else { return }
            playlists[index] = changed
            updateDisplayedPlaylists()
        }
        .onChange(of: sortFieldStorage) { updateDisplayedPlaylists() }
        .onChange(of: sortOrderStorage) { updateDisplayedPlaylists() }
        .onChange(of: searchText) { updateDisplayedPlaylists() }
        .onChange(of: showUnavailableInLists) { updateDisplayedPlaylists() }
        .onChange(of: networkMonitor.isOnline) { updateDisplayedPlaylists() }
        .onChange(of: downloads.revision) { updateDisplayedPlaylists() }
        .onChange(of: libraryCacheStatus.revision) { updateDisplayedPlaylists() }
    }

    private var playlistsGrid: some View {
        LazyVGrid(columns: gridColumns, spacing: 16) {
            ForEach(displayedPlaylists) { playlist in
                NavigationLink(destination: LazyDestination { PlaylistView(playlist: playlist, zoomNamespace: playlistZoomNamespace) }) {
                    PlaylistCardView(playlist: playlist, zoomNamespace: playlistZoomNamespace)
                }
                .buttonStyle(.plain)
                .disabled(!isAvailable(playlist))
                .onAppear { warmAhead(after: playlist) }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
    }

    /// UIKit's list rather than SwiftUI's — see `NativeList`.
    private var playlistsList: some View {
        NativeList(
            items: displayedPlaylists,
            id: { $0.id.raw },
            row: { playlist in
                var row = MediaRows.playlist(playlist, displayScale: displayScale)
                row.zoom = ZoomSource(id: playlist.id, namespace: playlistZoomNamespace)
                return .media(row)
            },
            onRowAppear: { warmAhead(row: $0) },
            onSelect: { route = $0 },
            onRefresh: { await performRefresh() }
        )
        .ignoresSafeArea()
    }

    /// Same expression `PlaylistCardView` computes internally for its own dimming — this is the
    /// only way to also `.disabled(...)` the `NavigationLink` it's the label of.
    private func isAvailable(_ playlist: PlaylistSummary) -> Bool {
        guard !networkMonitor.isOnline else { return true }
        let songIds = libraryCacheStatus.songIds(forPlaylist: playlist.id.raw) ?? []
        return songIds.contains { downloads.isDownloaded($0) }
    }

    /// Stricter than `isAvailable(_:)` (which only needs one downloaded song) — used to decide
    /// whether to hide a playlist entirely when "Show unavailable in lists" is off, as opposed to
    /// just dimming it.
    private func isFullyDownloaded(_ playlist: PlaylistSummary) -> Bool {
        let songIds = libraryCacheStatus.songIds(forPlaylist: playlist.id.raw) ?? []
        return !songIds.isEmpty && songIds.allSatisfy { downloads.isDownloaded($0) }
    }

    private func updateDisplayedPlaylists() {
        var result = playlists
        if !searchText.isEmpty {
            result = result.filter {
                $0.name.localizedCaseInsensitiveContains(searchText)
                    || ($0.owner?.localizedCaseInsensitiveContains(searchText) ?? false)
            }
        }
        if !networkMonitor.isOnline, !showUnavailableInLists {
            result = result.filter { isFullyDownloaded($0) }
        }
        displayedPlaylists = sorted(result)
        rememberFirstScreenful()
    }

    private func sorted(_ list: [PlaylistSummary]) -> [PlaylistSummary] {
        PlaylistOrdering.sorted(list, field: sortField.wrappedValue.storageKey, ascending: sortOrder.wrappedValue == .ascending)
    }

    @ToolbarContentBuilder
    private var createButton: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                isCreatingPlaylist = true
            } label: {
                Image(systemName: "plus")
                    .foregroundStyle(Color.accentColor)
            }
            .accessibilityLabel("Create")
        }
    }

    @ToolbarContentBuilder
    private var sortButton: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Picker("Sort by", selection: sortField) {
                    ForEach(PlaylistSortField.allCases, id: \.self) { field in
                        Text(field.rawValue).tag(field)
                    }
                }
                .pickerStyle(.inline)

                Picker("Order", selection: sortOrder) {
                    ForEach(PlaylistSortOrder.allCases, id: \.self) { order in
                        Text(order.rawValue).tag(order)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .foregroundStyle(Color.accentColor)
            }
        }
    }

    /// The requests the screen's cards or rows make for `playlists`, in the current display style.
    private func artworkRequests(for playlists: some Sequence<PlaylistSummary>) -> [ArtworkRequest] {
        let isGrid = displayStyle == .grid
        let scale = displayScale
        return playlists.map { playlist in
            let artworkId = playlist.coverArt ?? playlist.id.raw
            return isGrid ? .playlistCard(artworkId) : .playlistRow(artworkId, scale: scale)
        }
    }

    /// A card scrolled into view: warm the ones ahead of it, so a fast scroll finds them ready.
    private func warmAhead(after playlist: PlaylistSummary) {
        guard let index = rowPositions.position(of: playlist.id.raw),
              displayedPlaylists.indices.contains(index), displayedPlaylists[index].id == playlist.id else { return }
        warmAhead(row: index)
    }

    /// The same for the item at `index`, which is all the list's rows have to say.
    private func warmAhead(row index: Int) {
        guard displayedPlaylists.indices.contains(index) else { return }
        lastSeen.index = index
        if let items = prefetcher.rows(appearing: index, of: displayedPlaylists.count, window: prefetchWindow) {
            warm(items)
        }
    }

    private var prefetchWindow: ListPrefetcher.Window { displayStyle == .grid ? .cards : .rows }

    private func warm(_ indices: [Int]) {
        let requests = artworkRequests(for: indices.map { displayedPlaylists[$0] })
        guard !requests.isEmpty else { return }
        Task { await ImageWarmer.shared.warmAhead(requests, source: "playlists") }
    }

    /// Tells `ImageWarmer` what this screen shows first, so its artwork is decoded ahead of the
    /// next visit (a search's results aren't what the screen normally opens with).
    private func rememberFirstScreenful() {
        prefetcher.reset()
        rowPositions.update(ids: displayedPlaylists.map { $0.id.raw })
        let requests = artworkRequests(for: displayedPlaylists.prefix(ImageWarmer.manifestLimit))
        imageReadiness.require(requests)
        guard searchText.isEmpty else { return }
        Task { await ImageWarmer.shared.remember(.playlists, requests) }
    }

    /// Stale-while-revalidate: shows cached playlists immediately (no spinner) if any are cached,
    /// then revalidates against the server and only touches the displayed list if the fresh
    /// result actually differs from what's already shown. Loading, the "did anything change?"
    /// check and the cache write all happen in `LibraryLoader`, off the main actor; this only
    /// applies what it reports. Runs from `.task`, so leaving the screen cancels it.
    private func refresh() async {
        guard client.isConfigured else {
            playlists = []
            displayedPlaylists = []
            hasLoadedOnce = false
            return
        }
        // Only the very first load shows the spinner (and thus swaps out the list) — a quiet
        // reappearance (e.g. popping back from a pushed `PlaylistView`) must never briefly tear
        // down the list's identity, or it resets scroll position and breaks an in-flight
        // zoom-dismiss transition.
        if !hasLoadedOnce {
            isLoading = true
        }
        await performRefresh()
    }

    /// `force` skips the "has the server library changed?" check, for pull-to-refresh.
    private func performRefresh(force: Bool = false) async {
        guard client.isConfigured else { return }
        defer { isLoading = false }
        for await event in LibraryLoader.load(.allPlaylists(), shown: playlists, force: force) {
            switch event {
            case .cached(let cached):
                playlists = cached
                updateDisplayedPlaylists()
                hasLoadedOnce = true
                isLoading = false
            case .fresh(let fetched):
                loadError = nil
                isLoading = false
                hasLoadedOnce = true
                playlists = fetched
                updateDisplayedPlaylists()
            case .upToDate:
                loadError = nil
                isLoading = false
                hasLoadedOnce = true
            case .failed(let error):
                // Offline, or the request otherwise failed — keep showing whatever's already on
                // screen (cache, or an earlier successful fetch); only surface an error if
                // there's truly nothing to show.
                isLoading = false
                if playlists.isEmpty {
                    loadError = error.localizedDescription
                }
            }
        }
    }
}

/// How the playlists are ordered, from the stored sort field (`PlaylistSortField.storageKey`) and
/// direction — shared by the playlists screen and the sheet that adds a song to one.
enum PlaylistOrdering {
    /// Sorts by the field and direction. The server's dates are ISO 8601 strings in one format, so
    /// comparing them as strings orders them chronologically; playlists without a date sort as the
    /// oldest, and ties keep their name order.
    static func sorted(_ list: [PlaylistSummary], field: String, ascending: Bool) -> [PlaylistSummary] {
        let byName = list.sortedByLocalizedKey(ascending: true) { $0.name.sortKey }
        switch field {
        case "creationDate": return sortedByDate(byName, ascending: ascending) { $0.created }
        case "updateDate": return sortedByDate(byName, ascending: ascending) { $0.changed }
        default: return ascending ? byName : byName.reversed()
        }
    }

    /// `byName` is already name-ordered; the index tie-breaker keeps that order among equal dates
    /// (`sorted` itself makes no stability promise).
    private static func sortedByDate(_ byName: [PlaylistSummary], ascending: Bool, date: (PlaylistSummary) -> String?) -> [PlaylistSummary] {
        byName.enumerated().sorted { lhs, rhs in
            let l = date(lhs.element) ?? ""
            let r = date(rhs.element) ?? ""
            if l == r { return lhs.offset < rhs.offset }
            return ascending ? l < r : l > r
        }.map(\.element)
    }
}

/// A playlist's row in the sheets that add to one: rounded-corner artwork on the leading edge
/// (mirrors `PlaylistCardView.artwork`, but fit rather than cropped to a square — see `artwork`
/// below), name and creator stacked next to it, as the playlists list shows them (`MediaRowCell`).
struct PlaylistRow: View {
    let playlist: PlaylistSummary

    /// Computed once, in `init` — not via `.task` — so an already-cached cover (e.g. already
    /// fetched by this same row earlier) renders on the very first frame instead of flashing the
    /// placeholder. Mirrors `SongRow.artworkURL`'s doc comment.
    ///
    /// Requested downscaled to this row's own size (like `SongRow`), not the full original the
    /// grid card and `PlaylistView` both request — a screen full of list rows fetching and
    /// decoding full-size covers just to show them at `rowArtworkSize` is wasted bandwidth and
    /// memory.
    @State private var artworkURL: URL?

    private let rowArtworkSize = ImageCache.RowArtwork.playlist
    private let artworkCornerRadius: CGFloat = 4
    @Environment(\.displayScale) private var environmentDisplayScale

    @ObservedObject private var downloads = DownloadStore.shared
    @ObservedObject private var libraryCacheStatus = LibraryCacheStatus.shared
    @ObservedObject private var networkMonitor = NetworkMonitor.shared

    init(playlist: PlaylistSummary, displayScale: CGFloat) {
        self.playlist = playlist
        _artworkURL = State(initialValue: ArtworkRequest.playlistRow(playlist.coverArt ?? playlist.id.raw, scale: displayScale).url)
    }

    var body: some View {
        HStack(spacing: 16) {
            artwork

            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.name)
                    .font(.system(size: 18))
                    .lineLimit(1)
                Text(playlist.owner ?? "Unknown Creator")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .dimmedIfUnavailable(isAvailable)
        // See `PlaylistCardView`: `artworkURL` was resolved once, for the artwork it had then.
        .onChange(of: playlist.coverArt) {
            artworkURL = ArtworkRequest.playlistRow(playlist.coverArt ?? playlist.id.raw, scale: environmentDisplayScale).url
        }
    }

    /// See `PlaylistCardView.isAvailable`'s doc comment — same check, same reasoning.
    private var isAvailable: Bool {
        guard !networkMonitor.isOnline else { return true }
        let songIds = libraryCacheStatus.songIds(forPlaylist: playlist.id.raw) ?? []
        return songIds.contains { downloads.isDownloaded($0) }
    }

    private var artwork: some View {
        // `.fit`, not `.fill` — a non-square cover keeps its own aspect ratio (its longer side
        // matching `rowArtworkSize`) instead of being cropped to fill a square, and the rounded
        // corners/outline below clip and trace its own resulting bounds rather than a fixed
        // square container.
        CachedAsyncImage(url: artworkURL) { image in
            image
                .resizable()
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: artworkCornerRadius))
                .overlay(
                    RoundedRectangle(cornerRadius: artworkCornerRadius)
                        .stroke(Color.secondary, lineWidth: 0.15)
                )
        } placeholder: {
            RoundedRectangle(cornerRadius: artworkCornerRadius)
                .fill(Color.secondary.opacity(0.1))
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    Image(systemName: "music.note.list")
                        .foregroundStyle(.secondary)
                }
        }
        .frame(width: rowArtworkSize, height: rowArtworkSize)
    }
}

#Preview {
    NavigationStack {
        PlaylistsListView()
    }
}
