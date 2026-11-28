import SwiftUI

/// The rows of artists, albums, playlists and radio stations in a `NativeList`, as their lists and
/// the search results show them.
@MainActor
enum MediaRows {
    /// The search results' rows: one artwork size for every kind, a little more room around it
    /// than in the library lists, and their own chevron.
    static func inSearch(_ row: MediaRowContent) -> MediaRowContent {
        var row = row
        row.padding = 6
        row.minContentHeight = 56
        row.accessory = .searchChevron
        return row
    }

    /// `subtitle` puts a second line under the name — the search results say "Artist" there. The
    /// artist list has none, and its names are in the body style.
    static func artist(
        _ artist: ArtistID3, displayScale: CGFloat, subtitle: String? = nil,
        points: CGFloat = ImageCache.RowArtwork.artist
    ) -> MediaRowContent {
        let artworkId = artist.coverArt ?? artist.id.raw
        let id = artist.id.raw
        return MediaRowContent(
            key: "artist-\(id)",
            title: artist.name,
            subtitle: subtitle,
            hasBodyTitle: subtitle == nil,
            artworkURL: ArtworkRequest.artistRow(artworkId, scale: displayScale, points: points).url,
            maxPixelSize: ImageCache.avatarMaxPixelSize,
            artworkSide: points,
            isCircle: true,
            symbol: "music.mic",
            isAvailable: NetworkMonitor.shared.isOnline || DownloadStore.shared.hasDownloadedSong(byArtist: artist.name),
            // The artist's own screen opens with its picture and first albums' covers decoded.
            warm: { await ImageWarmer.shared.warmArtist(id: id, artworkId: artworkId) }
        )
    }

    /// `subtitle` replaces the artist's line — the search results put the release type there.
    static func album(
        _ album: AlbumID3, displayScale: CGFloat, subtitle: String? = nil,
        points: CGFloat = ImageCache.RowArtwork.album
    ) -> MediaRowContent {
        let artworkId = album.coverArt ?? album.id.raw
        let id = album.id.raw
        return MediaRowContent(
            key: "album-\(id)",
            title: album.name + (album.version.map { " (\($0))" } ?? ""),
            subtitle: subtitle ?? album.artist ?? "Unknown Artist",
            artworkURL: ArtworkRequest.albumRow(artworkId, scale: displayScale, points: points).url,
            artworkSide: points,
            symbol: "music.note",
            isAvailable: NetworkMonitor.shared.isOnline || DownloadStore.shared.hasDownloadedSong(inAlbum: id),
            // The album screen opens with its large cover already decoded.
            warm: { await ImageWarmer.shared.warmAlbum(id: id, artworkId: artworkId) }
        )
    }

    /// `subtitle` replaces the creator's line — the search results put the item type there.
    static func playlist(
        _ playlist: PlaylistSummary, displayScale: CGFloat, subtitle: String? = nil,
        points: CGFloat = ImageCache.RowArtwork.playlist
    ) -> MediaRowContent {
        let artworkId = playlist.coverArt ?? playlist.id.raw
        let id = playlist.id.raw
        return MediaRowContent(
            key: "playlist-\(id)",
            title: playlist.name,
            subtitle: subtitle ?? playlist.owner ?? "Unknown Creator",
            artworkURL: ArtworkRequest.playlistRow(artworkId, scale: displayScale, points: points).url,
            artworkSide: points,
            symbol: "music.note.list",
            borderWidth: 0.15,
            placeholderOpacity: 0.1,
            isAvailable: isAvailable(playlist),
            // The playlist screen opens with its cover and first songs' thumbnails decoded.
            warm: { await ImageWarmer.shared.warmPlaylist(id: id, artworkId: artworkId) }
        )
    }

    /// Offline, a playlist with at least one downloaded song can be opened.
    static func isAvailable(_ playlist: PlaylistSummary) -> Bool {
        guard !NetworkMonitor.shared.isOnline else { return true }
        let songIds = LibraryCacheStatus.shared.songIds(forPlaylist: playlist.id.raw) ?? []
        return songIds.contains { DownloadStore.shared.isDownloaded($0) }
    }

    /// A radio station: its website under the name, and its menu at the end of the row.
    static func station(
        _ station: InternetRadioStation, isPlaying: Bool, displayScale: CGFloat
    ) -> MediaRowContent {
        let side: CGFloat = 64
        return MediaRowContent(
            key: "station-\(station.id.raw)",
            title: station.name,
            subtitle: stationSubtitle(station),
            isTitleHighlighted: isPlaying,
            // `ArtworkRequest.url` is the same URL every time, as a row asked again needs.
            artworkURL: station.coverArt.flatMap { stationArtwork($0, displayScale: displayScale).url },
            artworkSide: side,
            symbol: "dot.radiowaves.left.and.right",
            accessory: .menu,
            isAvailable: NetworkMonitor.shared.isOnline
        )
    }

    static func stationArtwork(_ coverArt: String, displayScale: CGFloat) -> ArtworkRequest {
        ArtworkRequest(id: coverArt, size: Int(64 * displayScale), maxPixelSize: ImageCache.standardMaxPixelSize)
    }

    /// The station's website host ("www." dropped), or a generic label when it has none.
    private static func stationSubtitle(_ station: InternetRadioStation) -> String {
        guard let host = station.homepageUrl.flatMap({ URL(string: $0)?.host }), !host.isEmpty else {
            return String(localized: "Live Radio")
        }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}
