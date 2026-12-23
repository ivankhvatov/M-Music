import SwiftUI
import UIKit

struct PlaylistView: View {
    let playlist: PlaylistSummary
    var zoomNamespace: Namespace.ID? = nil

    private let client = SubsonicClient.shared
    /// Not `@ObservedObject`: see the identical comment on `AlbumView.player` — this view only
    /// ever calls `player.play(queue:startAt:)`, never reads a `@Published` property in `body`.
    private let player = PlayerManager.shared
    @ObservedObject private var downloads = DownloadStore.shared
    @ObservedObject private var networkMonitor = NetworkMonitor.shared
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dismiss) private var dismiss
    @AppStorage(OfflineModeSettings.Keys.showUnavailableInPlaylists) private var showUnavailableInPlaylists = true

    @State private var songs: [Child] = []
    @State private var isLoadingSongs = true
    @State private var loadError: String?

    @AppStorage(ArtworkBackgroundStyle.storageKey) private var backgroundStyle = ArtworkBackgroundStyle.average.stored
    /// See `AlbumView.background`.
    @State private var background: ArtworkBackground?
    /// The artwork the colour comes from, kept to recolour the screen when the setting changes.
    @State private var artworkImage: UIImage?

    /// See `AlbumView.artworkURL`'s doc comment — computed synchronously in `init` for the same
    /// reason: a real URL ready at first render lets an already-cached cover (e.g. from
    /// `PlaylistCardView`, which requests this same URL) appear immediately with no placeholder
    /// flash.
    @State private var artworkURL: URL?
    /// The cover `artworkURL` asks for.
    @State private var artworkId: String
    /// Width over height of the artwork that's showing, to size the frame the rounded corners and
    /// outline are drawn on — see `artworkFrameSize`. Square until an image has loaded.
    @State private var artworkAspect: CGFloat = 1

    @State private var showingRemoveDownloadConfirmation = false
    @State private var showingDeleteConfirmation = false
    @State private var showingAddToPlaylist = false
    @State private var showingEditSheet = false
    @State private var isRefreshing = false
    @State private var isDeleting = false
    /// What went wrong adding the playlist's songs to another playlist, or deleting this one.
    @State private var addToPlaylistError: String?
    @State private var deleteError: String?
    /// The playlist as the server last said it is, after "Refresh" — its song count, length and
    /// changed time replace the ones of the `playlist` this screen was opened with.
    @State private var refreshedPlaylist: PlaylistSummary?
    /// "Remove from playlist" is on its way to the server — a second one waits for it, since each
    /// is a position in the list the first one is changing.
    @State private var isRemovingSong = false
    @State private var removeError: String?
    /// What this screen's removals have taken off the `playlist` it was opened with, whose song
    /// count, length and changed time are from before them.
    @State private var removedSongCount = 0
    @State private var removedDuration = 0
    @State private var changedAfterRemoval: Date?
    /// Where the user last was in the song list, to warm around on resume — see `onAppResume`.
    @State private var lastSeen = LastSeenIndex()
    /// Which rows to warm as the list scrolls.
    @State private var prefetcher = ListPrefetcher()
    /// The song a row's menu opened the "Add to playlist" sheet for.
    @State private var songToAdd: Child?

    init(playlist: PlaylistSummary, zoomNamespace: Namespace.ID? = nil) {
        self.playlist = playlist
        self.zoomNamespace = zoomNamespace
        if let cached = LibraryCacheDatabase.shared.decodedPlaylistSongs(playlistId: playlist.id.raw), !cached.isEmpty {
            _songs = State(initialValue: cached)
            _isLoadingSongs = State(initialValue: false)
        }
        let artworkId = playlist.coverArt ?? playlist.id.raw
        let style = ArtworkBackgroundStyle(stored: UserDefaults.standard.string(forKey: ArtworkBackgroundStyle.storageKey) ?? "")
        _background = State(initialValue: ArtworkBackgroundMemoryCache.shared.background(
            of: .playlist(playlist.id.raw), style: style, artworkId: artworkId
        ))
        _artworkId = State(initialValue: artworkId)
        _artworkURL = State(initialValue: ArtworkRequest.playlistHeader(artworkId).url)
    }

    var body: some View {
        Group {
            if let zoomNamespace {
                playlistList
                    .navigationTransition(.zoom(sourceID: playlist.id, in: zoomNamespace))
            } else {
                playlistList
            }
        }
        .onChange(of: backgroundStyle) {
            if let artworkImage { updateBackground(from: artworkImage) }
        }
        .onAppResume {
            let songs = visibleSongs
            warm(ListPrefetcher.plan(from: lastSeen.index, count: songs.count), in: songs)
        }
        .onAppear { ScrollActivity.shared.pause(for: 0.6) }
        .addToPlaylistSheet(for: $songToAdd)
        .sheet(isPresented: $showingAddToPlaylist) {
            AddAlbumToPlaylistSheet(songs: songs) { songsToAdd, target in
                addToPlaylist(songsToAdd, target)
            }
        }
        .sheet(isPresented: $showingEditSheet) {
            EditPlaylistSheet(playlist: displayedPlaylist, songs: songs, artworkURL: artworkURL) { fresh in
                Task { await apply(fresh) }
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
        .alert("Couldn't delete the playlist", isPresented: Binding(
            get: { deleteError != nil },
            set: { if !$0 { deleteError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteError ?? "")
        }
        .alert("Couldn't remove the song from the playlist", isPresented: Binding(
            get: { removeError != nil },
            set: { if !$0 { removeError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(removeError ?? "")
        }
        .task {
            await loadSongs()
        }
        .onReceive(NotificationCenter.default.publisher(for: .playlistDidChange)) { notification in
            guard let changed = notification.changedPlaylist else { return }
            Task { await playlistChanged(changed) }
        }
    }

    private var backgroundColor: UIColor {
        guard let background else { return .systemBackground }
        return ArtworkBackgroundStyle(stored: backgroundStyle) == .plain
            ? background.color : ArtworkBackgroundEffect.darkened(background.color)
    }
    private var artworkHalo: NativeListArtworkHalo? {
        guard let background, ArtworkBackgroundStyle(stored: backgroundStyle) != .plain else { return nil }
        return NativeListArtworkHalo(
            color: background.color,
            centerY: 15 + artworkFrameSize.height / 2,
            radius: ArtworkBackgroundEffect.lighterAreaRadius
        )
    }

    /// UIKit's list rather than SwiftUI's — see `NativeList`.
    var playlistList: some View {
        // Once for the whole update: it numbers and filters every song.
        let songs = visibleSongs
        return NativeList(
            items: isLoadingSongs || loadError != nil ? [] : songs,
            id: \.instanceID,
            row: { row(for: $0, in: songs) },
            style: NativeListStyle(background: backgroundColor, artworkHalo: artworkHalo, bouncesWhenShort: false),
            // The first song's row leaves 12 pt above its line: with these 8, the line is as far under
            // the buttons as an album's.
            above: [hosted(
                "header", playlistHeader(), insets: EdgeInsets(top: 15, leading: 16, bottom: 8, trailing: 16)
            )] + loadingState(),
            below: [hosted(
                "footer", playlistFooter(), insets: EdgeInsets(top: 2, leading: 16, bottom: 16, trailing: 16)
            )],
            onRowAppear: { index in
                lastSeen.index = index
                if let rows = prefetcher.rows(appearing: index, of: songs.count) { warm(rows, in: songs) }
            },
            onSelect: { track in
                guard let index = songs.firstIndex(where: { $0.instanceID == track.instanceID }) else { return }
                playTrack(at: index)
            },
            menu: { track in
                SongRows.menu(
                    for: track, addToPlaylist: { songToAdd = track },
                    removeFromPlaylist: { removeFromPlaylist(track) }
                )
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
        .song(SongRows.content(
            for: track, displayScale: displayScale,
            // Only while the queue was started from this playlist, or from somewhere that doesn't say.
            isPlaying: SongRows.isCurrent(track) && player.queueOrigin.includesPlaylist(playlist.id.raw),
            layout: .playlist(
                isFirst: track.instanceID == songs.first?.instanceID,
                isLast: track.instanceID == songs.last?.instanceID
            )
        ))
    }

    /// A row of the screen's own: by default with the room a `List` row had round it, and never
    /// lower than one.
    private func hosted(_ id: String, _ view: some View, insets: EdgeInsets? = nil) -> NativeListView {
        NativeListView(
            id: id, insets: insets ?? EdgeInsets(top: 15, leading: 16, bottom: 15, trailing: 16),
            minHeight: 52, view: AnyView(view.tint(.primary))
        )
    }

    /// What stands where the songs go while there are none to show.
    private func loadingState() -> [NativeListView] {
        if isLoadingSongs {
            return [hosted(
                "loading",
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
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
                .padding(.vertical, 24)
        )]
    }

    /// Stale-while-revalidate: shows this playlist's cached songs immediately (no spinner) if
    /// any are cached, then revalidates against the server and only touches the displayed list if
    /// the fresh result actually differs from what's shown. Fetching, comparing and caching happen
    /// in `LibraryLoader`, off the main actor.
    private func loadSongs() async {
        for await event in LibraryLoader.load(.playlistSongs(playlistId: playlist.id.raw), shown: songs) {
            switch event {
            case .cached(let cached):
                songs = cached
                isLoadingSongs = false
            case .fresh(let entries):
                isLoadingSongs = false
                loadError = nil
                songs = entries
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

    /// `songs`, minus any "Show unavailable in playlists" would hide (offline + not downloaded).
    private var visibleSongs: [Child] {
        let numbered = numberedSongs
        guard !networkMonitor.isOnline, !showUnavailableInPlaylists else { return numbered }
        return numbered.filter { downloads.isDownloaded($0.id.raw) }
    }

    /// `songs` with each repeat of a song numbered — see `Child.occurrence`. A playlist can hold
    /// one song several times; the numbering is what lets a row, and the queue entry played from
    /// it, be told from its repeats. Counted over the whole playlist before anything is hidden, so
    /// a row keeps its number whatever's filtered out. `songs` itself stays as loaded, so
    /// `LibraryLoader` still compares it against what the server sent.
    private var numberedSongs: [Child] {
        var seen: [FlexibleID: Int] = [:]
        return songs.map { song in
            let occurrence = seen[song.id, default: 0]
            seen[song.id] = occurrence + 1
            var numbered = song
            numbered.occurrence = occurrence
            return numbered
        }
    }

    /// Warms the thumbnails of `rows` — rows scrolled into view near them, or the app resumed.
    private func warm(_ rows: [Int], in songs: [Child]) {
        let scale = displayScale
        let requests = rows.map { ArtworkRequest.songRow(ListArtwork.shared.artworkId(for: songs[$0]), scale: scale) }
        guard !requests.isEmpty else { return }
        Task { await ImageWarmer.shared.warmAhead(requests, source: "playlist.songs") }
    }

    /// See `AlbumView.playableSongs`'s identical doc comment.
    private var playableSongs: [Child] {
        let numbered = numberedSongs
        return networkMonitor.isOnline ? numbered : numbered.filter { downloads.isDownloaded($0.id.raw) }
    }

    private func playTrack(at index: Int) {
        let visible = visibleSongs
        guard visible.indices.contains(index) else { return }
        let queue = playableSongs
        // By `instanceID`, not `id`: with a song repeated in the playlist, the first repeat's
        // position would be found for a tap on any of them.
        guard let startAt = queue.firstIndex(where: { $0.instanceID == visible[index].instanceID }) else { return }
        player.play(queue: queue, startAt: startAt, fromPlaylist: true, sourceName: displayedPlaylist.name, origin: .playlist(playlist.id.raw))
    }

    /// Takes `song` — this row's instance of it, if the playlist holds it more than once — out of
    /// the playlist. The row goes once the server has taken it out, not before.
    private func removeFromPlaylist(_ song: Child) {
        guard !isRemovingSong else { return }
        isRemovingSong = true
        Task {
            defer { isRemovingSong = false }
            do {
                let removal = try await PlaylistEditor.remove(song, from: playlist)
                songs = removal.songs
                if removal.removed {
                    player.playlistSongRemoved(songId: song.id, occurrence: song.occurrence ?? 0, fromPlaylist: playlist.id.raw)
                    removedSongCount += 1
                    removedDuration += song.duration ?? 0
                    changedAfterRemoval = Date()
                }
            } catch {
                removeError = error.localizedDescription
            }
        }
    }

    /// Adds to the end of the playlist, after the sheet has closed — so a failure (offline, say) is
    /// reported here.
    private func addToPlaylist(_ songsToAdd: [Child], _ target: PlaylistSummary) {
        Task {
            do {
                try await PlaylistEditor.add(songsToAdd, to: target)
            } catch {
                addToPlaylistError = error.localizedDescription
            }
        }
    }

    /// Replaces what this screen and the caches hold for the playlist with a fresh copy from the
    /// server — its songs, and the artwork of the playlist and its songs. Fetches *first* and only
    /// touches anything on success, like `AlbumView.refreshAlbum`. Unlike an album's, it leaves
    /// downloads alone: a playlist's songs are the albums' own, which have their own "Refresh".
    private func refreshPlaylist() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        guard let fresh = try? await PlaylistEditor.refresh(playlist) else { return }
        await apply(fresh)
    }

    /// Shows `fresh`, the playlist as the server has it now — its songs, name and artwork — in
    /// place of what this screen holds, and purges the images of the old copy from the cache.
    private func apply(_ fresh: PlaylistWithSongs) async {
        let freshSongs = fresh.entry ?? []
        await purgeArtwork(replacedBy: PlaylistSummary(fresh), songs: songs + freshSongs)

        songs = freshSongs
        isLoadingSongs = false
        loadError = nil
        refreshedPlaylist = PlaylistSummary(fresh)
        removedSongCount = 0
        removedDuration = 0
        changedAfterRemoval = nil
        // A newly signed URL is what makes `CachedAsyncImage` reload; its stable cache key was just
        // purged, so this refetches the header artwork from the server.
        artworkId = fresh.coverArt ?? playlist.coverArt ?? playlist.id.raw
        artworkURL = try? client.coverArtURL(forId: artworkId, size: ArtworkRequest.coverSize)
        await DownloadedArtwork.shared.requestSync()
    }

    /// Drops the cached images of the playlist's old artwork and of `songs`, so what is shown next
    /// comes from the server — and the background colors taken from the old artwork, so they're
    /// worked out again from the new.
    private func purgeArtwork(replacedBy fresh: PlaylistSummary, songs: [Child]) async {
        await LibraryCacheDatabase.shared.removeCachedBackgroundColors(of: .playlist(playlist.id.raw))
        // Ids from both the old and new copy, in case a cover changed server-side.
        var artworkIds: Set<String> = [
            displayedPlaylist.coverArt ?? playlist.id.raw, fresh.coverArt ?? playlist.id.raw,
        ]
        for song in songs {
            // Its own, and the one its row shows (see `ListArtwork`).
            artworkIds.formUnion([ArtworkRequest.artworkId(of: song), ListArtwork.shared.artworkId(for: song)])
        }
        // The original, the cards' and header's size, and the row-thumbnail sizes song rows and
        // playlist rows request.
        let pixelSizes: [Int?] = [
            nil,
            ArtworkRequest.coverSize,
            ImageCache.RowArtwork.pixels(ImageCache.RowArtwork.song, scale: displayScale),
            ImageCache.RowArtwork.pixels(ImageCache.RowArtwork.playlist, scale: displayScale),
        ]
        let artworkURLs = artworkIds.flatMap { id in
            pixelSizes.compactMap { try? client.coverArtURL(forId: id, size: $0) }
        }
        await Task.detached(priority: .userInitiated) {
            for url in artworkURLs { ImageCache.shared.remove(url) }
        }.value
    }

    /// The playlist was read back from the server by something else — its own edit sheet, or this
    /// same playlist's screen on another tab. Takes over its name, artwork and songs (the song list
    /// is in the cache by now), so a screen that was left open doesn't show the old ones.
    private func playlistChanged(_ changed: PlaylistSummary) async {
        guard changed.id == playlist.id, changed != displayedPlaylist else { return }
        await purgeArtwork(replacedBy: changed, songs: songs)
        refreshedPlaylist = changed
        removedSongCount = 0
        removedDuration = 0
        changedAfterRemoval = nil
        artworkId = changed.coverArt ?? playlist.id.raw
        artworkURL = try? client.coverArtURL(forId: artworkId, size: ArtworkRequest.coverSize)
        await loadSongs()
    }

    /// Deletes the playlist on the server, then leaves its screen.
    private func deletePlaylist() {
        guard !isDeleting else { return }
        isDeleting = true
        Task {
            defer { isDeleting = false }
            do {
                try await PlaylistEditor.delete(playlist)
                dismiss()
            } catch {
                deleteError = error.localizedDescription
            }
        }
    }

    private func shuffle() {
        let queue = playableSongs
        guard !queue.isEmpty else { return }
        player.playShuffled(queue: queue, fromPlaylist: true, sourceName: displayedPlaylist.name, origin: .playlist(playlist.id.raw))
    }

    /// The playlist as last known: the server's copy from a refresh or an edit, else the one this
    /// screen was opened with.
    private var displayedPlaylist: PlaylistSummary { refreshedPlaylist ?? playlist }

    private var trackCountAndDuration: String {
        let summary = displayedPlaylist
        let totalMinutes = max(0, summary.duration - removedDuration) / 60
        let songsText = String(localized: "\(max(0, summary.songCount - removedSongCount)) songs")
        // Hours and minutes from an hour up, as in `AlbumView.trackCountAndDuration`.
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

    func playlistFooter() -> some View {
        Text(trackCountAndDuration)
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

    func playlistArtwork() -> some View {
        // Same URL PlaylistCardView requests (`ArtworkRequest.coverSize`), so this reuses the
        // image straight from ImageCache instead of triggering a second fetch.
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

    /// See `AlbumView.updateBackground(from:)`.
    private func updateBackground(from image: UIImage) {
        let style = backgroundStyle
        let artworkId = artworkId
        Task {
            let result = await ArtworkBackgroundStyle(stored: style)
                .backgroundColor(for: image, of: .playlist(playlist.id.raw), artworkId: artworkId)
            // A newer artwork or setting has an update of its own on the way.
            guard let result, image === artworkImage, style == backgroundStyle, artworkId == self.artworkId else { return }
            background = result
        }
    }

    /// `playlist.changed`, parsed — Navidrome reports it as an ISO 8601 timestamp, with or
    /// without fractional seconds depending on the field.
    private var updatedDate: Date? {
        if let changedAfterRemoval { return changedAfterRemoval }
        guard let changed = (refreshedPlaylist ?? playlist).changed else { return nil }
        return Self.iso8601Fractional.date(from: changed) ?? Self.iso8601.date(from: changed)
    }

    private static let iso8601Fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let iso8601 = ISO8601DateFormatter()

    private var updatedText: String? {
        guard let updatedDate else { return nil }
        let calendar = Calendar.current
        let daysAgo = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: updatedDate),
            to: calendar.startOfDay(for: Date())
        ).day ?? 0

        switch daysAgo {
        case ...0:
            return String(localized: "Updated today")
        case 1:
            return String(localized: "Updated yesterday")
        default:
            return String(localized: "Updated \(daysAgo) days ago")
        }
    }

    func playlistDetails() -> some View {
        Group {
            if let updatedText {
                Text(updatedText)
            }
        }
        .font(.caption)
        .fontWeight(.medium)
        .foregroundColor(.secondary)
    }

    func playlistHeader() -> some View {
        HStack(alignment: .center) {
            Spacer()
            VStack(alignment: .center, spacing: 6) {
                playlistArtwork()
                Text(displayedPlaylist.name)
                    .font(.system(size: 22, weight: .bold))
                    .multilineTextAlignment(.center)
                    .padding(.top, 15)
                Text(playlist.owner ?? "Unknown Creator")
                    .font(.title3)
                    .multilineTextAlignment(.center)
                playlistDetails()
                    .multilineTextAlignment(.center)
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
                showingEditSheet = true
            } label: {
                Image(systemName: "pencil")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 48, height: 48)
                    .background(Color.gray.opacity(0.3))
                    .clipShape(Circle())
            }
            // Edits go to the server, and the songs have to be there to be put in order.
            .disabled(isLoadingSongs || !networkMonitor.isOnline)
        }
        .buttonStyle(.plain)
    }

    /// Whether every song in the playlist has been downloaded — the toolbar button downloads the
    /// whole playlist if not, or offers to remove it if so.
    private var isPlaylistDownloaded: Bool {
        !songs.isEmpty && songs.allSatisfy { downloads.isDownloaded($0.id.raw) }
    }

    @ToolbarContentBuilder
    private var downloadButton: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            // Once per evaluation, not once per use: it's a scan of every song in the playlist.
            let isDownloaded = isPlaylistDownloaded
            Button {
                if isDownloaded {
                    showingRemoveDownloadConfirmation = true
                } else {
                    downloads.downloadAlbum(songs)
                }
            } label: {
                Image(systemName: isDownloaded ? "checkmark" : "arrow.down")
                    .foregroundStyle(.primary)
            }
            .disabled(songs.isEmpty)
            .confirmationDialog(
                "Delete the playlist from this device?",
                isPresented: $showingRemoveDownloadConfirmation,
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    // Not `downloads.removeAlbum(albumId:)` — that filters downloaded records by
                    // a single shared album id, which a playlist's songs (often from many
                    // different albums) don't have.
                    for song in songs {
                        downloads.remove(songId: song.id.raw)
                    }
                }
            }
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
                    Task { await refreshPlaylist() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(isRefreshing || !networkMonitor.isOnline)

                if isPlaylistDownloaded {
                    Button(role: .destructive) {
                        showingRemoveDownloadConfirmation = true
                    } label: {
                        Label { Text("Remove Download") } icon: { redMenuSymbol("checkmark.circle.fill") }
                    }
                }

                Button(role: .destructive) {
                    showingDeleteConfirmation = true
                } label: {
                    Label { Text("Delete playlist") } icon: { redMenuSymbol("trash") }
                }
                .disabled(isDeleting || !networkMonitor.isOnline)
            } label: {
                Image(systemName: "ellipsis")
                    .foregroundStyle(.primary)
            }
            .confirmationDialog(
                "Delete the playlist?",
                isPresented: $showingDeleteConfirmation,
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) { deletePlaylist() }
            } message: {
                Text("It will be deleted from your server for good.")
            }
        }
    }
}

#Preview {
    NavigationStack {
        PlaylistView(
            playlist: PlaylistSummary(
                id: "1", name: "Road Trip", comment: nil, owner: "ivan",
                public: true, songCount: 24, duration: 5400, created: nil, changed: nil, coverArt: nil
            )
        )
    }
}
