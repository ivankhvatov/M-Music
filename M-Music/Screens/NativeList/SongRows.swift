import SwiftUI
import UIKit

/// What the screens that list songs in a `NativeList` share: what a row shows of the stores, and
/// its menu.
@MainActor
enum SongRows {
    /// Offline, only what's downloaded can be played.
    static func isAvailable(_ track: Child) -> Bool {
        NetworkMonitor.shared.isOnline || DownloadStore.shared.isDownloaded(track.id.raw)
    }

    /// `track`'s row as it is now. `isPlaying`: whether it gets the playing indicator.
    static func content(
        for track: Child, displayScale: CGFloat, isPlaying: Bool, subtitle: String? = nil,
        layout: SongRowLayout = .songs
    ) -> SongRowContent {
        SongRowContent(
            track: track,
            artworkURL: ArtworkRequest.songRow(
                ListArtwork.shared.artworkId(for: track), scale: displayScale, points: layout.artworkSide
            ).url,
            isAvailable: isAvailable(track),
            download: DownloadStore.shared.state(for: track.id.raw),
            isPlaying: isPlaying,
            subtitle: subtitle,
            layout: layout
        )
    }

    /// Whether `track` is the one playing — for a list that may hold a song several times, the
    /// repeat the queue is on (see `SongNowPlayingOverlay`).
    static func isCurrent(_ track: Child) -> Bool {
        guard let current = PlayerManager.shared.currentTrack, current.id == track.id else { return false }
        guard let occurrence = track.occurrence, let currentOccurrence = current.occurrence else { return true }
        return occurrence == currentOccurrence
    }

    /// A song row's menu, as `SongRow` has it.
    static func menu(
        for track: Child,
        addToPlaylist: @escaping () -> Void,
        showsGoToActions: Bool = true,
        removeFromPlaylist: (() -> Void)? = nil
    ) -> [UIMenuElement] {
        func action(
            _ title: String, _ symbol: String, attributes: UIMenuElement.Attributes = [],
            _ handler: @escaping () -> Void
        ) -> UIAction {
            UIAction(title: title, image: UIImage(systemName: symbol), attributes: attributes) { _ in handler() }
        }
        let player = PlayerManager.shared
        let downloads = DownloadStore.shared
        let starred = StarStore.shared.isStarred(track)
        var items: [UIMenuElement] = [
            action(
                starred ? String(localized: "Remove from Favorites") : String(localized: "Add to Favorites"),
                starred ? "star.slash.fill" : "star.fill"
            ) { StarStore.shared.toggleStarred(track) },
            action(String(localized: "Play next"), "text.line.first.and.arrowtriangle.forward") {
                player.playNext(track)
            },
            action(String(localized: "Add to queue"), "text.line.last.and.arrowtriangle.forward") {
                player.addToQueue(track)
            },
            action(String(localized: "Add to playlist"), "text.badge.plus", addToPlaylist),
        ]
        if showsGoToActions {
            if let albumID = track.albumId?.raw {
                items.append(action(String(localized: "Go to album"), "opticaldisc") {
                    AppNavigation.shared.open(.album(id: albumID), fromPlayer: false)
                })
            }
            // The song's own artist; the album's, for a song that doesn't name one.
            let artistRoute: AppRoute? = track.artistId.map { .artistWithID($0.raw) }
                ?? track.albumId.map { .artist(ofAlbum: $0.raw) }
            if let artistRoute {
                items.append(action(String(localized: "Go to artist"), AppRoute.artistSymbol) {
                    AppNavigation.shared.open(artistRoute, fromPlayer: false)
                })
            }
        }
        if let removeFromPlaylist {
            items.append(action(
                String(localized: "Remove from playlist"), "text.badge.xmark", attributes: .destructive,
                removeFromPlaylist
            ))
        }
        switch downloads.state(for: track.id.raw) {
        case .completed:
            items.append(action(String(localized: "Remove Download"), "checkmark.circle.fill", attributes: .destructive) {
                downloads.remove(songId: track.id.raw)
            })
        case .queued, .downloading:
            items.append(action(String(localized: "Downloading…"), "arrow.down.circle", attributes: .disabled) {})
        case .none, .failed:
            items.append(action(String(localized: "Download"), "arrow.down.circle") { downloads.download(track) })
        }
        return items
    }
}

extension View {
    /// The "Add to playlist" sheet for the song chosen in a row's menu, and the alert if adding it
    /// fails — once for a whole list.
    func addToPlaylistSheet(for song: Binding<Child?>) -> some View {
        modifier(AddSongToPlaylist(song: song))
    }
}

private struct AddSongToPlaylist: ViewModifier {
    @Binding var song: Child?
    @State private var error: String?

    func body(content: Content) -> some View {
        content
            .sheet(item: $song) { chosen in
                AddToPlaylistSheet(song: chosen) { playlist in add(chosen, to: playlist) }
            }
            .alert("Couldn't add the song to the playlist", isPresented: Binding(
                get: { error != nil },
                set: { if !$0 { error = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
    }

    /// Adds to the end of the playlist, after the sheet has closed — so a failure (offline, say) is
    /// reported here.
    private func add(_ song: Child, to playlist: PlaylistSummary) {
        Task {
            do {
                try await PlaylistEditor.add(song, to: playlist)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
