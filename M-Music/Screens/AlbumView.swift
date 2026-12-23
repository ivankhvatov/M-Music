import SwiftUI
import UIKit

/// A screen opened from an album's: its artist's, or one of the related albums.
private enum AlbumViewRoute: Hashable {
    case artist
    case album(AlbumID3)
}

struct AlbumView: View {
    let album: AlbumID3
    var zoomNamespace: Namespace.ID? = nil
    /// The artist whose screen this album was opened from, when it was — so tapping the artist's
    /// name can simply close this screen instead of stacking a second copy of that artist's.
    var openedFromArtistID: String? = nil

    private let client = SubsonicClient.shared
    /// Not `@ObservedObject`: this view only ever calls a method on it (`playTrack(at:)` below),
    /// never reads a `@Published` property in `body` — observing it would re-run this entire
    /// view's body (recomputing the whole tracklist) on every playback tick. The list watches for
    /// the playing track itself (`NativeList`).
    private let player = PlayerManager.shared
    @ObservedObject private var downloads = DownloadStore.shared
    @ObservedObject private var networkMonitor = NetworkMonitor.shared
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dismiss) private var dismiss
    @Environment(\.screenToken) private var screenToken

    /// Zoom transition for the "Other versions" / "More by artist" cards below — separate from
    /// the incoming `zoomNamespace` param, which only matches this view's own entry transition.
    @Namespace private var relatedAlbumZoomNamespace

    @State private var songs: [Child] = []
    @State private var albumCodec: String?
    @State private var isLoadingSongs = true
    @State private var loadError: String?
    /// The full fetched/cached album detail `songs`/`albumCodec` were last derived from — kept
    /// only so `loadSongs()` can diff a fresh fetch against it (fields beyond `.song`, e.g. play
    /// count/rating, are captured too), not surfaced anywhere else.
    @State private var currentAlbumDetail: AlbumWithSongsID3?

    @State private var otherVersions: [AlbumID3] = []
    @State private var moreByArtist: [AlbumID3] = []

    @AppStorage("library.groupReleaseVersions") private var groupReleaseVersionsEnabled = false
    @AppStorage(OfflineModeSettings.Keys.showUnavailableInAlbums) private var showUnavailableInAlbums = true

    @State private var isStarred: Bool
    @AppStorage(ArtworkBackgroundStyle.storageKey) private var backgroundStyle = ArtworkBackgroundStyle.average.stored
    /// The screen's background, taken from the artwork the way "Background color" is set to (see
    /// `ArtworkBackgroundStyle`), for both appearances. A warmed colour is read synchronously in
    /// `init`, so the zoom transition starts with its final background; a cold cover fills it later.
    @State private var background: ArtworkBackground?
    /// The artwork the colours come from, kept to recolour the screen when the setting changes.
    @State private var artworkImage: UIImage?

    /// Computed once, in `init` (not inline in `albumArtwork()`, and not deferred to a `.task`)
    /// and cached — `coverArtURL` signs every call with a fresh random token, and this view
    /// re-renders on every `PlayerManager` tick (it's `@ObservedObject`), so recomputing inline
    /// would hand `CachedAsyncImage` a "new" URL on every body evaluation and re-run its load
    /// task needlessly. Computing it synchronously in `init` rather than in a `.task` matters
    /// too: `CachedAsyncImage` does a synchronous in-memory cache check at `init`, so having a
    /// real URL ready for its very first render is what lets an already-cached cover (e.g. from
    /// `AlbumCardView`, which requests this same URL) appear immediately instead of flashing the
    /// placeholder for a frame while an async task first goes and computes the URL.
    @State private var artworkURL: URL?
    /// The cover `artworkURL` asks for.
    @State private var artworkId: String
    /// Width over height of the artwork that's showing, to size the frame the rounded corners and
    /// outline are drawn on — see `artworkFrameSize`. Square until an image has loaded.
    @State private var artworkAspect: CGFloat = 1

    @State private var showingRemoveDownloadConfirmation = false
    @State private var showingRefreshDownloadedConfirmation = false
    @State private var isRefreshing = false
    @State private var showingAddToPlaylist = false
    /// What went wrong adding the album to a playlist.
    @State private var addToPlaylistError: String?
    /// The song a row's menu opened the "Add to playlist" sheet for.
    @State private var songToAdd: Child?
    /// The screen opened from this one's header or related albums.
    @State private var route: AlbumViewRoute?
    /// The last tapped related-album card, drawn above its neighbors during the zoom transition.
    @State private var raisedCarouselAlbum: FlexibleID?
    /// Where the user last was in each related-albums carousel, to warm around on resume.
    @State private var lastSeen = LastSeenIndex()

    init(album: AlbumID3, zoomNamespace: Namespace.ID? = nil, openedFromArtistID: String? = nil) {
        self.album = album
        self.zoomNamespace = zoomNamespace
        self.openedFromArtistID = openedFromArtistID
        if let detail = LibraryCacheDatabase.shared.decodedAlbumSongs(albumId: album.id.raw) {
            _currentAlbumDetail = State(initialValue: detail)
            _songs = State(initialValue: detail.song ?? [])
            _albumCodec = State(initialValue: detail.codec)
            _isLoadingSongs = State(initialValue: false)
        }
        _isStarred = State(initialValue: album.isStarred)
        let artworkId = album.coverArt ?? album.id.raw
        let style = ArtworkBackgroundStyle(stored: UserDefaults.standard.string(forKey: ArtworkBackgroundStyle.storageKey) ?? "")
        _background = State(initialValue: ArtworkBackgroundMemoryCache.shared.background(
            of: .album(album.id.raw), style: style, artworkId: artworkId
        ))
        _artworkId = State(initialValue: artworkId)
        _artworkURL = State(initialValue: ArtworkRequest.albumHeader(artworkId).url)
    }

    var body: some View {
        Group {
            if let zoomNamespace {
                albumList
                    .navigationTransition(.zoom(sourceID: album.id, in: zoomNamespace))
            } else {
                albumList
            }
        }
        .tint(.primary)
        .onAppResume { rewarmAfterResume() }
        .onChange(of: backgroundStyle) {
            if let artworkImage { updateBackground(from: artworkImage) }
        }
        // So the player's "Go to album" can tell this is the screen it would open.
        .onAppear {
            ScrollActivity.shared.pause(for: 0.6)
            screenToken?.key = .album(album.id.raw)
        }
        .task {
            await loadSongs()
        }
        .task {
            await loadRelatedAlbums()
        }
        .navigationDestination(item: $route) { route in
            switch route {
            case .artist:
                LazyDestination { RoutedArtistView(albumID: album.id.raw) }
            case .album(let related):
                LazyDestination { AlbumView(album: related, zoomNamespace: relatedAlbumZoomNamespace) }
            }
        }
        .addToPlaylistSheet(for: $songToAdd)
        .sheet(isPresented: $showingAddToPlaylist) {
            AddAlbumToPlaylistSheet(songs: songs) { songsToAdd, playlist in
                addToPlaylist(songsToAdd, playlist)
            }
        }
        .alert("Couldn't add the songs to the playlist", isPresented: Binding(
            get: { addToPlaylistError != nil },
            set: { if !$0 { addToPlaylistError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(addToPlaylistError ?? "")
        }
    }

    /// Adds to the end of the playlist, after the sheet has closed — so a failure (offline, say) is
    /// reported here.
    private func addToPlaylist(_ songsToAdd: [Child], _ playlist: PlaylistSummary) {
        Task {
            do {
                try await PlaylistEditor.add(songsToAdd, to: playlist)
            } catch {
                addToPlaylistError = error.localizedDescription
            }
        }
    }

    private var backgroundColor: UIColor {
        guard let background else { return .systemBackground }
        return ArtworkBackgroundStyle(stored: backgroundStyle) == .plain
            ? background.color : ArtworkBackgroundEffect.darkened(background.color)
    }
    private var relatedSectionColor: UIColor {
        let style = ArtworkBackgroundStyle(stored: backgroundStyle)
        let color = style.relatedSectionColor(for: background)
        return style == .plain || background == nil ? color : ArtworkBackgroundEffect.darkened(color)
    }
    private var artworkHalo: NativeListArtworkHalo? {
        guard let background, ArtworkBackgroundStyle(stored: backgroundStyle) != .plain else { return nil }
        return NativeListArtworkHalo(
            color: background.color,
            centerY: 16 + artworkFrameSize.height / 2,
            radius: ArtworkBackgroundEffect.lighterAreaRadius
        )
    }

    /// UIKit's list rather than SwiftUI's views in a scroll view — see `NativeList`.
    var albumList: some View {
        // Once for the whole update: offline, it filters every song.
        let songs = visibleSongs
        let hasRelated = !otherVersions.isEmpty || !moreByArtist.isEmpty
        return NativeList(
            items: isLoadingSongs || loadError != nil ? [] : songs,
            id: { $0.id.raw },
            row: { row(for: $0, in: songs) },
            style: NativeListStyle(
                background: backgroundColor,
                backgroundBelow: hasRelated ? relatedSectionColor : nil,
                artworkHalo: artworkHalo
            ),
            above: [hosted(
                "header", albumHeader(), insets: EdgeInsets(top: 16, leading: 16, bottom: 20, trailing: 16)
            )] + loadingState(),
            below: [hosted(
                "footer", albumFooter(), insets: EdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16)
            )] + (hasRelated ? [hosted(
                "related", relatedAlbumsSection().background(Color(uiColor: relatedSectionColor)), insets: EdgeInsets()
            )] : []),
            onSelect: { track in
                guard let index = songs.firstIndex(where: { $0.id == track.id }) else { return }
                playTrack(at: index)
            },
            menu: { track in
                SongRows.menu(for: track, addToPlaylist: { songToAdd = track }, showsGoToActions: false)
            }
        )
        .ignoresSafeArea()
        .toolbar {
            downloadButton
            moreButton
        }
        .tint(.primary)
    }

    private func row(for track: Child, in songs: [Child]) -> NativeRow {
        .track(TrackRowContent(
            track: track,
            artist: track.artist == album.artist ? nil : track.artist,
            isAvailable: SongRows.isAvailable(track),
            download: downloads.state(for: track.id.raw),
            // Only while the queue was started from this album (or from somewhere that doesn't say),
            // not from the songs list or a playlist.
            isPlaying: player.currentTrack?.id == track.id && player.queueOrigin.includesAlbum(album.id.raw),
            isFirst: track.id == songs.first?.id,
            isLast: track.id == songs.last?.id
        ))
    }

    private func hosted(_ id: String, _ view: some View, insets: EdgeInsets) -> NativeListView {
        NativeListView(id: id, insets: insets, view: AnyView(view.tint(.primary)))
    }

    /// What stands where the tracks go while there are none to show.
    private func loadingState() -> [NativeListView] {
        let insets = EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
        if isLoadingSongs {
            return [hosted(
                "loading",
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24),
                insets: insets
            )]
        }
        guard let loadError else { return [] }
        return [hosted(
            "error",
            Text(loadError)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .multilineTextAlignment(.center)
                .padding(.vertical, 24),
            insets: insets
        )]
    }

    /// Stale-while-revalidate: shows this album's cached songs immediately (no spinner) if
    /// cached, then revalidates against the server and only touches the displayed songs/codec if
    /// the fresh result actually differs from what's shown — compared via the full
    /// `AlbumWithSongsID3`, not just its `.song` array, so a change to any cached field (not only
    /// the track list) still counts. Fetching, comparing and caching happen in `LibraryLoader`,
    /// off the main actor.
    private func loadSongs() async {
        for await event in LibraryLoader.load(.albumDetail(albumId: album.id.raw), shown: currentAlbumDetail) {
            switch event {
            case .cached(let detail), .fresh(let detail):
                currentAlbumDetail = detail
                songs = detail.song ?? []
                albumCodec = detail.codec
                isLoadingSongs = false
                loadError = nil
            case .upToDate:
                isLoadingSongs = false
                loadError = nil
            case .failed(let error):
                // Offline, or the request otherwise failed — keep showing whatever's already on
                // screen (cache, or an earlier successful fetch); only surface an error if there's
                // truly nothing to show.
                isLoadingSongs = false
                if songs.isEmpty {
                    loadError = error.localizedDescription
                }
            }
        }
    }

    /// Replaces everything this view and the caches hold for this album with a fresh copy from the
    /// server. Fetches *first* and only touches anything on success: the request is the only step
    /// that can fail for reasons outside the app (offline, server down), and doing it after the
    /// deletions would leave the album with no cache — and, if `deletingDownloads`, no downloads
    /// — and nothing to show in their place. The network request and JSON decoding run off the
    /// main actor inside `SubsonicClient`; the cache/file work below is `nonisolated` or detached.
    private func refreshAlbum(deletingDownloads: Bool) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        guard let fresh = try? await client.getAlbum(id: album.id.raw) else { return }

        // Ids from both the old and new copy, in case a song's artwork changed server-side.
        var artworkIds: Set<String> = [album.coverArt ?? album.id.raw]
        for detail in [currentAlbumDetail, fresh].compactMap({ $0 }) {
            artworkIds.insert(detail.coverArt ?? detail.id.raw)
            for song in detail.song ?? [] {
                artworkIds.insert(song.coverArt ?? song.id.raw)
            }
        }
        // The original, the cards' and header's size, and the row-thumbnail sizes song rows and
        // album rows request.
        let pixelSizes: [Int?] = [
            nil,
            ArtworkRequest.coverSize,
            ImageCache.RowArtwork.pixels(ImageCache.RowArtwork.song, scale: displayScale),
            ImageCache.RowArtwork.pixels(ImageCache.RowArtwork.album, scale: displayScale),
        ]
        let artworkURLs = artworkIds.flatMap { id in
            pixelSizes.compactMap { try? client.coverArtURL(forId: id, size: $0) }
        }

        if deletingDownloads {
            await DownloadService.shared.deleteAlbum(albumId: album.id.raw)
            await downloads.reload()
        }
        await LibraryCacheDatabase.shared.removeCachedAlbumSongs(albumId: album.id.raw)
        // So the artwork fetched below gives the background anew, changed or not.
        await LibraryCacheDatabase.shared.removeCachedBackgroundColors(of: .album(album.id.raw))
        await Task.detached(priority: .userInitiated) {
            for url in artworkURLs { ImageCache.shared.remove(url) }
        }.value
        await LibraryCacheDatabase.shared.cacheAlbumSongs(fresh, albumId: album.id.raw)

        currentAlbumDetail = fresh
        songs = fresh.song ?? []
        albumCodec = fresh.codec
        isLoadingSongs = false
        loadError = nil
        // A newly signed URL is what makes `CachedAsyncImage` reload; its stable cache key was
        // just purged, so this refetches the header artwork from the server.
        artworkId = fresh.coverArt ?? album.coverArt ?? album.id.raw
        artworkURL = try? client.coverArtURL(forId: artworkId, size: ArtworkRequest.coverSize)
        // The purge above also dropped the permanent copies; if the album still has downloaded
        // songs, save the refreshed artwork there again.
        await DownloadedArtwork.shared.requestSync()
    }

    /// Fetches the rest of this album's artist catalog and splits it into "other versions" of
    /// this same album (same title, different `version` tag) and everything else by that artist.
    /// While online, a cached copy of the catalog shows at once and the server's replaces it.
    /// Offline, or if the server can't be reached, only the artist's fully downloaded albums are
    /// shown instead, from the library cache. Supplementary content — fails silently rather than
    /// surfacing an error for it.
    private func loadRelatedAlbums() async {
        guard let artistId = album.artistId?.raw else { return }
        let isOnline = networkMonitor.isOnline
        if isOnline, let cached = await LibraryCacheDatabase.shared.cachedArtistAlbums(artistId: artistId) {
            show(await Self.relatedAlbums(of: album, among: cached, groupVersions: groupReleaseVersionsEnabled))
        }
        guard let artistAlbums = await Self.artistAlbums(artistId: artistId, isOnline: isOnline, client: client)
        else { return }
        show(await Self.relatedAlbums(of: album, among: artistAlbums, groupVersions: groupReleaseVersionsEnabled))
    }

    private func show(_ related: (otherVersions: [AlbumID3], moreByArtist: [AlbumID3])) {
        if related.otherVersions != otherVersions { otherVersions = related.otherVersions }
        if related.moreByArtist != moreByArtist { moreByArtist = related.moreByArtist }
    }

    private nonisolated static func artistAlbums(
        artistId: String, isOnline: Bool, client: SubsonicClient
    ) async -> [AlbumID3]? {
        if isOnline, let fetched = try? await client.getArtist(id: artistId).album { return fetched }
        // A cancelled request (the view went away) isn't "server unavailable".
        guard !Task.isCancelled else { return nil }
        return await LibraryCacheDatabase.shared.fullyDownloadedAlbums(byArtist: artistId)
    }

    /// Filtered and grouped off the main actor (`nonisolated async`); only the two finished arrays
    /// come back to the view.
    private nonisolated static func relatedAlbums(
        of album: AlbumID3, among artistAlbums: [AlbumID3], groupVersions: Bool
    ) async -> (otherVersions: [AlbumID3], moreByArtist: [AlbumID3]) {
        let albumName = album.name.lowercased()
        // A Single and an Album/EP sharing this album's title are separate releases, not versions
        // of it — whatever "Group release versions" is set to. They aren't dropped, though: they
        // go in "More by" instead.
        let others = artistAlbums.filter {
            $0.id != album.id && $0.name.lowercased() == albumName && !album.isDistinctRelease(from: $0)
        }
        var more = artistAlbums.filter {
            $0.id != album.id && ($0.name.lowercased() != albumName || album.isDistinctRelease(from: $0))
        }
        if groupVersions {
            more = more.groupedByPreferredVersion()
        }
        return (others, more.reversed())
    }

    @ViewBuilder
    private func relatedAlbumsSection() -> some View {
        if !otherVersions.isEmpty || !moreByArtist.isEmpty {
            VStack(alignment: .leading, spacing: 24) {
                if !otherVersions.isEmpty {
                    albumCarousel(title: String(localized: "Other versions"), albums: otherVersions)
                }
                if !moreByArtist.isEmpty {
                    albumCarousel(title: String(localized: "More by \(album.artist ?? "")"), albums: moreByArtist)
                }
            }
            .padding(.vertical, 16)
        }
    }

    private func albumCarousel(title: String, albums: [AlbumID3]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.system(size: 20, weight: .semibold))
                .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                // Lazy so only the cards actually scrolled into view build (and start loading
                // their artwork) — an eager `HStack` started every card's image load at once.
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(albums) { relatedAlbum in
                        Button {
                            raisedCarouselAlbum = relatedAlbum.id
                            route = .album(relatedAlbum)
                        } label: {
                            AlbumCardView(album: relatedAlbum, zoomNamespace: relatedAlbumZoomNamespace, subtitle: .year)
                                .frame(width: 160)
                        }
                        .buttonStyle(.plain)
                        .zIndex(raisedCarouselAlbum == relatedAlbum.id ? 1 : 0)
                        .onAppear { warmAhead(after: relatedAlbum, in: albums) }
                    }
                }
                .padding(.horizontal, 16)
            }
                // The zoom transition's source is a card inside this scroll view; with clipping on,
                // the artwork is cut off at the scroll view's bounds while it flies in and out.
                .scrollClipDisabled()
        }
    }

    /// A related-albums card scrolled into view: warm the cards around it, so a fast swipe finds
    /// them ready.
    private func warmAhead(after album: AlbumID3, in albums: [AlbumID3]) {
        guard let index = albums.firstIndex(where: { $0.id == album.id }) else { return }
        lastSeen.byKey[Self.carouselSource(for: albums)] = index
        warmAround(index, in: albums)
    }

    private static func carouselSource(for albums: [AlbumID3]) -> String {
        "albumRelated.\(albums.first?.id.raw ?? "")"
    }

    private func warmAround(_ index: Int, in albums: [AlbumID3]) {
        let requests = ImageWarmer.neighbors(of: index, in: albums, count: ImageWarmer.carouselAheadCount)
            .map { ArtworkRequest.albumCard($0.coverArt ?? $0.id.raw) }
        guard !requests.isEmpty else { return }
        Task { await ImageWarmer.shared.warmAhead(requests, source: Self.carouselSource(for: albums)) }
    }

    /// The app resumed: warm both carousels again around where they were left.
    private func rewarmAfterResume() {
        for albums in [otherVersions, moreByArtist] where !albums.isEmpty {
            warmAround(lastSeen.byKey[Self.carouselSource(for: albums)] ?? 0, in: albums)
        }
    }

    /// `songs`, minus any "Show unavailable in albums" would hide (offline + not downloaded) —
    /// what the list shows. `playableSongs` (the actual playback queue) is unaffected by this
    /// setting — it only ever changes what's rendered, never what's playable.
    private var visibleSongs: [Child] {
        guard !networkMonitor.isOnline, !showUnavailableInAlbums else { return songs }
        return songs.filter { downloads.isDownloaded($0.id.raw) }
    }

    /// `songs` itself while online; offline, only the ones actually downloaded — so playing
    /// forward from a tapped (necessarily downloaded, since its row is disabled otherwise) track
    /// never queues up something that's about to fail to stream with no network.
    private var playableSongs: [Child] {
        networkMonitor.isOnline ? songs : songs.filter { downloads.isDownloaded($0.id.raw) }
    }

    private func playTrack(at index: Int) {
        let queue = playableSongs
        guard let startAt = queue.firstIndex(where: { $0.id == visibleSongs[index].id }) else { return }
        player.play(queue: queue, startAt: startAt, sourceName: album.name, origin: .album(album.id.raw))
    }

    private func shuffle() {
        let queue = playableSongs
        guard !queue.isEmpty else { return }
        player.playShuffled(queue: queue, sourceName: album.name, origin: .album(album.id.raw))
    }

    private var trackCountAndDuration: String {
        let totalMinutes = album.duration / 60
        let songsText = String(localized: "\(album.songCount) songs")
        let durationText: String
        if totalMinutes >= 60 {
            let hours = totalMinutes / 60
            let remainingMinutes = totalMinutes % 60
            let hoursText = String(localized: "\(hours) hours")
            durationText = remainingMinutes == 0
                ? hoursText
                : "\(hoursText) \(String(localized: "\(remainingMinutes) minutes"))"
        } else {
            durationText = String(localized: "\(totalMinutes) minutes")
        }
        return "\(songsText), \(durationText)"
    }

    private var recordLabelText: String? {
        guard let recordLabels = album.recordLabels, !recordLabels.isEmpty else { return nil }
        return recordLabels.map(\.name).joined(separator: ", ")
    }

    /// Localized full release date (e.g. "April 10, 2026") — only when the DATE tag has
    /// day-level precision. A year-only or year+month tag can't be rendered as a real calendar
    /// date without inventing a day, so this stays `nil` for those rather than showing something
    /// misleading.
    private var releaseDateText: String? {
        guard let releaseDate = album.releaseDate,
              let year = releaseDate.year, let month = releaseDate.month, let day = releaseDate.day
        else { return nil }
        guard let date = Self.releaseDateCalendar.date(from: DateComponents(year: year, month: month, day: day)) else { return nil }
        return Self.releaseDateFormatter.string(from: date)
    }

    /// Static so the footer doesn't build a `Calendar` and a `DateFormatter` (both costly to
    /// create) on every body evaluation.
    private static let releaseDateCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private static let releaseDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = releaseDateCalendar
        formatter.timeZone = releaseDateCalendar.timeZone
        formatter.locale = .autoupdatingCurrent
        formatter.dateStyle = .long
        return formatter
    }()

    func albumFooter() -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let releaseDateText {
                Text(releaseDateText)
            }

            Text(trackCountAndDuration)

            if let recordLabelText {
                if let yearText = album.year.map(String.init) {
                    Text("Ⓟ " + yearText + " " + recordLabelText)
                } else {
                    Text("Ⓟ " + recordLabelText)
                }
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The artwork's own bounds, fitted into a 260pt square: the shorter side shrinks to match its
    /// aspect ratio, whichever side that is, so the rounded corners and outline hug the image. A
    /// flexible `.frame(maxWidth:maxHeight:)` only did that for a wide image — handed no height to
    /// fit in, a tall one just overflowed it.
    private var artworkFrameSize: CGSize {
        let side: CGFloat = 260
        return artworkAspect >= 1
            ? CGSize(width: side, height: side / artworkAspect)
            : CGSize(width: side * artworkAspect, height: side)
    }

    func albumArtwork() -> some View {
        // Same URL AlbumCardView requests (`ArtworkRequest.coverSize`), so this reuses the
        // image straight from ImageCache instead of re-fetching — the whole point being no lag
        // when this view opens.
        CachedAsyncImage(url: artworkURL, fallbackMaxPixelSize: ImageCache.cardMaxPixelSize, onLoad: { uiImage in
            if uiImage.size.width > 0, uiImage.size.height > 0 { artworkAspect = uiImage.size.width / uiImage.size.height }
            artworkImage = uiImage
            updateBackground(from: uiImage)
        }) { image in
            image
                .resizable()
                .scaledToFit()
                .largeCoverOutline(artworkFrameSize)
                .background(CoverShadow())
        } placeholder: {
            Rectangle()
                .fill(Color.secondary.opacity(0.2))
                .largeCoverOutline(artworkFrameSize)
                .shadow(color: .black.opacity(0.5), radius: 20)
        }
        .frame(width: artworkFrameSize.width, height: artworkFrameSize.height)
    }

    private func updateBackground(from image: UIImage) {
        let style = backgroundStyle
        let artworkId = artworkId
        Task {
            let result = await ArtworkBackgroundStyle(stored: style)
                .backgroundColor(for: image, of: .album(album.id.raw), artworkId: artworkId)
            // A newer artwork or setting has an update of its own on the way.
            guard let result, image === artworkImage, style == backgroundStyle, artworkId == self.artworkId else { return }
            background = result
        }
    }

    func albumDetails() -> Text {
        let parts = [album.genre.map(GenreLocalizer.shared.localized), album.year.map(String.init), albumCodec].compactMap { $0 }
        return Text(parts.joined(separator: " • "))
            .font(.caption)
            .fontWeight(.medium)
            .foregroundColor(.secondary)
    }

    /// Opens the album artist's screen on top of this one, looked up from this album's id the same
    /// way the expanded player's "go to artist" does (`RoutedArtistView`). When this album was
    /// opened from that same artist's screen, it goes back to it instead of stacking a second
    /// copy. Plain text when the album carries no artist id.
    @ViewBuilder
    private func artistName() -> some View {
        let label = Text(album.artist ?? "Unknown Artist")
            .font(.title3)
            .multilineTextAlignment(.center)
        if let artistId = album.artistId?.raw {
            if openedFromArtistID == artistId {
                Button {
                    dismiss()
                } label: {
                    label
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    route = .artist
                } label: {
                    label
                }
                .buttonStyle(.plain)
            }
        } else {
            label
        }
    }

    func albumHeader() -> some View {
        HStack(alignment: .center) {
            Spacer()
            VStack(alignment: .center, spacing: 6) {
                albumArtwork()
                Text(
                    album.name + (album.version != nil ? ("\n(" + album.version! + ")") : "")
                )
                .font(.system(size: 22, weight: .bold))
                    .multilineTextAlignment(.center)
                    .padding(.top, 15)
                artistName()
                albumDetails()
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .foregroundColor(.secondary)
                    .padding(.top, 2)

                actionButtons()
                    .padding(.top, 11)
            }
            Spacer()
        }
    }

    func actionButtons() -> some View {
        HStack(spacing: 12) {
            Button {
                shuffle()
            } label: {
                Image(systemName: "shuffle")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 48, height: 48)
                    .background(Color.gray.opacity(0.3))
                    .clipShape(Circle())
            }
            .disabled(songs.isEmpty)

            Button {
                playTrack(at: 0)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 20))
                    Text("Play")
                        .font(.system(size: 16))
                        .fontWeight(.semibold)
                }
                .foregroundStyle(Color(uiColor: backgroundColor))
                .padding(.horizontal, 20)
                .frame(height: 48)
                // White in dark mode, black in light mode.
                .background(Color.primary)
                .clipShape(Capsule())
            }
            .disabled(songs.isEmpty)

            Button {
                toggleStarred()
            } label: {
                Image(systemName: isStarred ? "star.fill" : "star")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 48, height: 48)
                    .background(Color.gray.opacity(0.3))
                    .clipShape(Circle())
            }
        }
        .buttonStyle(.plain)
    }

    private func toggleStarred() {
        let newValue = !isStarred
        isStarred = newValue
        Task {
            do {
                if newValue {
                    try await client.star(albumIds: [album.id.raw])
                } else {
                    try await client.unstar(albumIds: [album.id.raw])
                }
            } catch {
                await MainActor.run { isStarred = !newValue }
            }
        }
    }

    /// Whether every track in this album has been downloaded — the toolbar button downloads the
    /// whole album if not, or offers to remove it if so.
    private var isAlbumDownloaded: Bool {
        !songs.isEmpty && songs.allSatisfy { downloads.isDownloaded($0.id.raw) }
    }

    @ToolbarContentBuilder
        private var downloadButton: some ToolbarContent {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    // A downloaded album's checkmark is a status indicator only — removing the
                    // download lives in `moreButton`'s menu.
                    if !isAlbumDownloaded {
                        downloads.downloadAlbum(songs)
                    }
                } label: {
                    Image(systemName: isAlbumDownloaded ? "checkmark" : "arrow.down")
                        .foregroundStyle(.primary)
                }
                .disabled(songs.isEmpty)
            }
        }

    @ToolbarContentBuilder
        private var moreButton: some ToolbarContent {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        showingAddToPlaylist = true
                    } label: {
                        Label("Add to playlist", systemImage: "text.badge.plus")
                    }
                    .disabled(songs.isEmpty)

                    Button {
                        if downloads.hasDownloadedSong(inAlbum: album.id.raw) {
                            showingRefreshDownloadedConfirmation = true
                        } else {
                            Task { await refreshAlbum(deletingDownloads: false) }
                        }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(isRefreshing || !networkMonitor.isOnline)

                    if isAlbumDownloaded {
                        Button(role: .destructive) {
                            showingRemoveDownloadConfirmation = true
                        } label: {
                            Label { Text("Remove Download") } icon: { redMenuSymbol("checkmark.circle.fill") }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(.primary)
                }
                .confirmationDialog(
                    "Delete the album from this device?",
                    isPresented: $showingRemoveDownloadConfirmation,
                    titleVisibility: .visible
                ) {
                    Button("Delete", role: .destructive) {
                        downloads.removeAlbum(albumId: album.id.raw)
                    }
                }
                .confirmationDialog(
                    "Refreshing will delete the album from your device.",
                    isPresented: $showingRefreshDownloadedConfirmation,
                    titleVisibility: .visible
                ) {
                    Button("Delete", role: .destructive) {
                        Task { await refreshAlbum(deletingDownloads: true) }
                    }
                }
            }
        }
}

#Preview {
    NavigationStack {
        AlbumView(
            album: AlbumID3(
                id: "1", name: "Diluvium", artist: "Obscura", artistId: nil,
                coverArt: nil, songCount: 11, duration: 3243, playCount: nil, created: nil,
                starred: nil, year: 2018, genre: "Death Metal", userRating: nil
            )
        )
    }
}
