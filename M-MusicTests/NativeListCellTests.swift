import SwiftUI
import Testing
import UIKit
@testable import M_Music

private let textSizes: [(UIContentSizeCategory, DynamicTypeSize)] = [
    (.extraSmall, .xSmall), (.small, .small), (.medium, .medium), (.large, .large), (.extraLarge, .xLarge),
    (.extraExtraLarge, .xxLarge), (.extraExtraExtraLarge, .xxxLarge), (.accessibilityMedium, .accessibility1),
    (.accessibilityLarge, .accessibility2), (.accessibilityExtraLarge, .accessibility3),
    (.accessibilityExtraExtraLarge, .accessibility4), (.accessibilityExtraExtraExtraLarge, .accessibility5),
]

private let shortAndLong = [
    song("Amber", by: "Sky Paper 6"),
    song("Amber", by: nil),
    song(
        "A much longer song title that has to wrap onto further lines of its row",
        by: "An artist with a long name that wraps as well, and then some more"
    ),
]

private func song(_ title: String, by artist: String?) -> Child {
    Child(
        id: FlexibleID("NativeListCellTests"), title: title, album: nil, artist: artist, track: 3, year: nil,
        genre: nil, coverArt: nil, size: nil, contentType: nil, suffix: nil, duration: nil, bitRate: nil,
        discNumber: nil, starred: nil, albumId: nil, artistId: nil, replayGain: nil
    )
}

/// The lists draw their rows with UIKit, to the heights SwiftUI's rows had.
@MainActor
struct NativeListCellTests {
    private let width: CGFloat = 402

    /// Calls `body` for each text size, with a window whose rows have it.
    private func atEveryTextSize(_ body: (UIWindow, UIContentSizeCategory, DynamicTypeSize) throws -> Void) throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.isHidden = false
        defer { window.isHidden = true }
        for (category, textSize) in textSizes {
            window.traitOverrides.preferredContentSizeCategory = category
            try body(window, category, textSize)
        }
    }

    /// The height `cell`, new, asks for in `window` once `show` has filled it.
    private func height<Cell: NativeListCell>(
        of cell: Cell, in window: UIWindow, show: (Cell) -> Void
    ) -> CGFloat {
        cell.frame = CGRect(x: 0, y: 0, width: width, height: 60)
        window.addSubview(cell)
        defer { cell.removeFromSuperview() }
        cell.updateTraitsIfNeeded()
        show(cell)
        let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: 1, section: 0))
        attributes.size = CGSize(width: width, height: 60)
        return cell.preferredLayoutAttributesFitting(attributes).size.height
    }

    /// The height SwiftUI gives `view` in a row with 16 points at each side.
    private func height(of view: some View, at textSize: DynamicTypeSize, scale: CGFloat) -> CGFloat {
        let sized = view
            .environment(\.dynamicTypeSize, textSize)
            .environment(\.displayScale, scale)
        return UIHostingController(rootView: sized).sizeThatFits(in: CGSize(width: width - 32, height: 10_000)).height
    }

    @Test func aSongRowIsAsTallAsASongRowInEachList() throws {
        try atEveryTextSize { window, category, textSize in
            let scale = window.traitCollection.displayScale
            // How each list sets the row, and the room it leaves above and below `SongRow`.
            let lists: [(name: String, layout: SongRowLayout, subtitle: String?, around: CGFloat)] = [
                ("songs", .songs, nil, 12),
                ("playlist", .playlist(isFirst: true, isLast: false), nil, 28),
                ("search", .search, "Song • Sky Paper 6", 12),
            ]
            for list in lists {
                for track in shortAndLong {
                    let native = height(of: SongTableCell(frame: .zero), in: window) { cell in
                        cell.show(SongRowContent(
                            track: track, artworkURL: nil, isAvailable: true, download: .none,
                            subtitle: list.subtitle, layout: list.layout
                        ))
                    }
                    let row = SongRow(
                        track: track, rowArtworkSize: list.layout.artworkSide, displayScale: scale,
                        showsGoToActions: true, showsAddToPlaylist: true, subtitle: list.subtitle
                    )
                    .frame(minHeight: list.layout.minContentHeight > 0 ? list.layout.minContentHeight : nil)
                    let hosted = height(of: row, at: textSize, scale: scale)
                    #expect(
                        abs(native - (hosted + list.around)) < 0.05,
                        "\(list.name), \(category.rawValue), \(track.title.prefix(8)), artist \(track.artist != nil)"
                    )
                }
            }
        }
    }

    @Test func aTrackRowIsAsTallAsItsTextAndRoomAroundIt() throws {
        try atEveryTextSize { window, category, textSize in
            let scale = window.traitCollection.displayScale
            for track in shortAndLong {
                let native = height(of: TrackRowCell(frame: .zero), in: window) { cell in
                    cell.show(TrackRowContent(
                        track: track, artist: track.artist, isAvailable: true, download: .none, isPlaying: false,
                        isFirst: false, isLast: false
                    ))
                }
                // The album screen's row: the number, the title and artist, and the menu's glyph.
                let row = HStack(spacing: 12) {
                    HStack(spacing: 12) {
                        Text("3").font(.callout).frame(minWidth: 20)
                        VStack(alignment: .leading) {
                            Text(track.title).font(.callout)
                            if let artist = track.artist { Text(artist).font(.caption) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Image(systemName: "ellipsis").font(.system(size: 18)).frame(height: 20)
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 16)
                let hosted = height(of: row, at: textSize, scale: scale)
                #expect(abs(native - hosted) < 0.05, "\(category.rawValue), \(track.title.prefix(8))")
            }
        }
    }

    @Test func rowsWithArtworkAreAsTallAsTheListsRows() throws {
        try atEveryTextSize { window, category, textSize in
            let scale = window.traitCollection.displayScale
            let album = AlbumID3(
                id: "NativeListCellTests", name: "A much longer album title that is cut off at the end",
                artist: "Sky Paper 6", artistId: nil, coverArt: nil, songCount: 1, duration: 1, playCount: nil,
                created: nil, starred: nil, year: nil, genre: nil, userRating: nil
            )
            // Fixed fonts, one line each: as tall as the artwork and the room around it.
            let rows: [(MediaRowContent, CGFloat)] = [
                (MediaRows.album(album, displayScale: scale), 80),
                (MediaRows.inSearch(MediaRows.album(album, displayScale: scale, points: 56)), 68),
            ]
            for (row, expected) in rows {
                let native = height(of: MediaRowCell(frame: .zero), in: window) { $0.show(row) }
                #expect(abs(native - expected) < 0.05, "\(category.rawValue), \(expected)")
            }
            // The artist list's names are in the body style and wrap: the row is as tall as its
            // 48 point circle until the name is taller.
            let artist = ArtistID3(
                id: "NativeListCellTests", name: "An artist with a long name that wraps, and then some more of it",
                coverArt: nil, albumCount: nil, starred: nil, userRating: nil
            )
            let native = height(of: MediaRowCell(frame: .zero), in: window) { cell in
                cell.show(MediaRows.artist(artist, displayScale: scale))
            }
            #expect(native >= 64, "\(category.rawValue), artist")
            if textSize == .accessibility5 { #expect(native > 150, "\(category.rawValue), artist") }
        }
    }
}
