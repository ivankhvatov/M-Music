import CoreGraphics
import SwiftUI
import Testing
import UIKit
@testable import M_Music

/// A 100×100 artwork of one color, with its top left quarter in `patch` when given.
private func artwork(_ color: SIMD3<Float>, patch: SIMD3<Float>? = nil) -> CGImage {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.preferredRange = .standard
    return UIGraphicsImageRenderer(size: CGSize(width: 100, height: 100), format: format).image { context in
        func fill(_ color: SIMD3<Float>, _ rect: CGRect) {
            UIColor(red: CGFloat(color.x), green: CGFloat(color.y), blue: CGFloat(color.z), alpha: 1).setFill()
            context.fill(rect)
        }
        fill(color, CGRect(x: 0, y: 0, width: 100, height: 100))
        if let patch { fill(patch, CGRect(x: 0, y: 0, width: 50, height: 50)) }
    }.cgImage!
}

/// An artwork whose left 60% is a sky shading over a dozen close levels and whose rest is black.
private func skyArtwork(side: Int = 100) -> CGImage {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.preferredRange = .standard
    return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
        UIColor.black.setFill()
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        for column in 0..<60 {
            let shade = CGFloat(column * 13 / 60)
            UIColor(red: (150 + shade) / 255, green: (180 + shade) / 255, blue: (186 + shade) / 255, alpha: 1).setFill()
            context.fill(CGRect(x: column * side / 100, y: 0, width: side / 100, height: side))
        }
    }.cgImage!
}

/// Whether `color` is `expected`, give or take the rounding to 8 bits.
private func isClose(_ color: SIMD3<Float>?, to expected: SIMD3<Float>) -> Bool {
    guard let color else { return false }
    return abs(color - expected).max() < 0.01
}

/// Whether the image's dominant background in dark mode is `expected`.
private func background(of image: CGImage, is expected: SIMD3<Float>) -> Bool {
    isClose(ArtworkBackgroundStyle.dominant.backgroundColor(for: UIImage(cgImage: image))?.dark, to: expected)
}

private func abs(_ vector: SIMD3<Float>) -> SIMD3<Float> {
    SIMD3(Swift.abs(vector.x), Swift.abs(vector.y), Swift.abs(vector.z))
}

struct ArtworkBackgroundTests {
    @Test func theColorCoveringMostOfTheArtworkWins() {
        // Mostly white: the red quarter doesn't tint the result, as it would an average.
        let image = artwork([1, 1, 1], patch: [0.8, 0, 0])
        #expect(background(of: image, is: [0.1, 0.1, 0.1]))
    }

    @Test func manyCloseShadesCountAsOneColor() {
        // No single shade of the sky covers as much as the black does.
        #expect(background(of: skyArtwork(), is: [0.047, 0.136, 0.153]))
    }

    @Test func theSameArtworkGivesTheSameColorAtAnySize() throws {
        let small = try #require(skyArtwork(side: 300).dominantRGB())
        #expect(isClose(skyArtwork(side: 900).dominantRGB(), to: small))
    }

    @Test func aColorKeepsItsHueAndGetsRicherAndVeryDark() {
        // HSL saturation 10% becomes 24%, lightness 50% becomes 10%.
        #expect(background(of: artwork([0.45, 0.5, 0.55]), is: [0.076, 0.1, 0.124]))
        // Saturation stops at 100%.
        #expect(background(of: artwork([0.2, 0.4, 0.6]), is: [0, 0.1, 0.2]))
    }

    @Test func aColorDarkerThanTheCapKeepsItsLightness() {
        #expect(background(of: artwork([0.06, 0.02, 0.02]), is: [0.08, 0, 0]))
    }

    @Test func aPracticallyGrayColorComesOutGray() {
        #expect(background(of: artwork([0.5, 0.5, 0.51]), is: [0.1, 0.1, 0.1]))
        #expect(background(of: artwork([0, 0, 0]), is: [0, 0, 0]))
    }

    @Test(arguments: [false, true])
    func aDominantColorIsKeptUntilTheCoverChangesOrItIsDropped(forPlaylist: Bool) async {
        let id = "test-\(UUID().uuidString)"
        let owner: BackgroundColorOwner = forPlaylist ? .playlist(id) : .album(id)
        let blue = UIImage(cgImage: artwork([0.2, 0.4, 0.6]))
        let red = UIImage(cgImage: artwork([0.8, 0, 0]))
        func color(_ image: UIImage, cover: String) async -> ArtworkBackground? {
            await ArtworkBackgroundStyle.dominant.backgroundColor(for: image, of: owner, artworkId: cover)
        }
        let blueColor = ArtworkBackgroundStyle.dominant.backgroundColor(for: blue)
        let redColor = ArtworkBackgroundStyle.dominant.backgroundColor(for: red)
        #expect(blueColor != redColor)

        let first = await color(blue, cover: "c1")
        #expect(first == blueColor)
        // Another picture under the same cover id: the kept color, so nothing was worked out.
        let kept = await color(red, cover: "c1")
        #expect(kept == blueColor)

        let changed = await color(red, cover: "c2")
        #expect(changed == redColor)
        let replaced = await color(blue, cover: "c2")
        #expect(replaced == redColor)

        // What "Refresh" does.
        await LibraryCacheDatabase.shared.removeCachedBackgroundColors(of: owner)
        let refreshed = await color(blue, cover: "c2")
        #expect(refreshed == blueColor)
        await LibraryCacheDatabase.shared.removeCachedBackgroundColors(of: owner)
    }

    @Test func anAlbumAndAPlaylistWithTheSameIdKeepTheirOwnColors() async {
        let id = "test-\(UUID().uuidString)"
        let blue = UIImage(cgImage: artwork([0.2, 0.4, 0.6]))
        let red = UIImage(cgImage: artwork([0.8, 0, 0]))
        let style = ArtworkBackgroundStyle.dominant

        let album = await style.backgroundColor(for: blue, of: .album(id), artworkId: "c1")
        let playlist = await style.backgroundColor(for: red, of: .playlist(id), artworkId: "c1")
        #expect(album == style.backgroundColor(for: blue))
        #expect(playlist == style.backgroundColor(for: red))
        await LibraryCacheDatabase.shared.removeCachedBackgroundColors(of: .album(id))
        await LibraryCacheDatabase.shared.removeCachedBackgroundColors(of: .playlist(id))
    }

    @Test func aColorKeptByAnOlderVersionIsWorkedOutAgain() async {
        let album = "test-\(UUID().uuidString)"
        let blue = UIImage(cgImage: artwork([0.2, 0.4, 0.6]))
        let old = CachedBackgroundColor(artworkId: "c1", version: DominantColor.version - 1, rgb: .zero)
        await LibraryCacheDatabase.shared.cacheBackgroundColor(old, of: .album(album), style: .dominant)

        let color = await ArtworkBackgroundStyle.dominant.backgroundColor(for: blue, of: .album(album), artworkId: "c1")
        #expect(color == ArtworkBackgroundStyle.dominant.backgroundColor(for: blue))
        let kept = await LibraryCacheDatabase.shared.cachedBackgroundColor(of: .album(album), style: .dominant)
        #expect(kept?.version == DominantColor.version)
        await LibraryCacheDatabase.shared.removeCachedBackgroundColors(of: .album(album))
    }

    @Test func eachCachedStyleKeepsItsOwnColorAndARefreshDropsThemAll() async {
        let album = "test-\(UUID().uuidString)"
        let blue = UIImage(cgImage: artwork([0.2, 0.4, 0.6]))
        let red = UIImage(cgImage: artwork([0.8, 0, 0]))
        func color(_ style: ArtworkBackgroundStyle, _ image: UIImage) async -> ArtworkBackground? {
            await style.backgroundColor(for: image, of: .album(album), artworkId: "c1")
        }

        let prominent = await color(.prominent, blue)
        #expect(prominent == ArtworkBackgroundStyle.prominent.backgroundColor(for: blue))
        // Dominant has its own, worked out from the picture it's given.
        let dominant = await color(.dominant, red)
        #expect(dominant == ArtworkBackgroundStyle.dominant.backgroundColor(for: red))
        // Another picture under the same cover id: the kept color.
        let kept = await color(.prominent, red)
        #expect(kept == prominent)

        await LibraryCacheDatabase.shared.removeCachedBackgroundColors(of: .album(album))
        for style in [ArtworkBackgroundStyle.prominent, .dominant] {
            let left = await LibraryCacheDatabase.shared.cachedBackgroundColor(of: .album(album), style: style)
            #expect(left == nil)
        }
    }

    @Test func anArtworkOfOnlyBlackAndWhiteStillGivesAProminentBackground() {
        let white = UIImage(cgImage: artwork([1, 1, 1], patch: [0, 0, 0]))
        #expect(ArtworkBackgroundStyle.prominent.backgroundColor(for: white) != nil)
    }

    @Test func aProminentBackgroundIsNoBrighterThanItsLimit() throws {
        let bright = UIImage(cgImage: artwork([0.2, 0.4, 0.9]))
        let color = try #require(ArtworkBackgroundStyle.prominent.backgroundColor(for: bright))
        #expect(Swift.abs(color.dark.max() - ArtworkBackgroundStyle.prominentMaxBrightness) < 0.01)
        // In light mode, the same distance from white.
        #expect(Swift.abs(color.light.min() - (1 - ArtworkBackgroundStyle.prominentMaxBrightness)) < 0.01)
    }

    @Test func lightModeIsDarkModeReversed() {
        let blue = UIImage(cgImage: artwork([0.2, 0.4, 0.6]))
        let average = ArtworkBackgroundStyle.average.backgroundColor(for: blue)
        #expect(isClose(average?.dark, to: [0.117, 0.233, 0.35]))
        #expect(isClose(average?.light, to: [0.65, 0.737, 0.825]))

        // HSL saturation 10% becomes 24%, lightness 50% becomes 90%.
        let grayBlue = UIImage(cgImage: artwork([0.45, 0.5, 0.55]))
        let dominant = ArtworkBackgroundStyle.dominant.backgroundColor(for: grayBlue)
        #expect(isClose(dominant?.light, to: [0.876, 0.9, 0.924]))
    }

    @Test func aColorAlreadyLightEnoughStaysAsItIsInLightMode() {
        let white = UIImage(cgImage: artwork([1, 1, 1]))
        for style in ArtworkBackgroundStyle.allCases {
            #expect(isClose(style.backgroundColor(for: white)?.light, to: [1, 1, 1]))
        }
    }

    @Test func aPlainBackgroundIsBlackOrWhiteWhateverTheArtwork() {
        let blue = UIImage(cgImage: artwork([0.2, 0.4, 0.6]))
        let background = ArtworkBackgroundStyle.plain.backgroundColor(for: blue)
        #expect(background == ArtworkBackground(dark: [0, 0, 0], light: [1, 1, 1]))
        // Its related albums are on gray, even before there's an artwork.
        #expect(ArtworkBackgroundStyle.plain.relatedSectionColor(for: nil) == .secondarySystemBackground)
    }

    @Test func theBackgroundFollowsTheAppearance() {
        let background = ArtworkBackground(dark: [0.1, 0.2, 0.3], light: [0.7, 0.8, 0.9])
        func channels(_ color: UIColor, _ appearance: UIUserInterfaceStyle) -> SIMD3<Float> {
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
            color.resolvedColor(with: UITraitCollection(userInterfaceStyle: appearance))
                .getRed(&red, green: &green, blue: &blue, alpha: nil)
            return SIMD3(Float(red), Float(green), Float(blue))
        }
        #expect(isClose(channels(background.color, .dark), to: background.dark))
        #expect(isClose(channels(background.color, .light), to: background.light))
        // The related albums' backdrop goes a step further the same way in each.
        #expect(isClose(channels(background.relatedSectionColor, .dark), to: [0.08, 0.16, 0.24]))
        #expect(isClose(channels(background.relatedSectionColor, .light), to: [0.76, 0.84, 0.92]))
    }

    @Test func theAverageColorIsNotCached() async {
        let album = "test-\(UUID().uuidString)"
        let blue = UIImage(cgImage: artwork([0.2, 0.4, 0.6]))

        let color = await ArtworkBackgroundStyle.average.backgroundColor(for: blue, of: .album(album), artworkId: "c1")
        #expect(color != nil)
        for style in ArtworkBackgroundStyle.allCases {
            let kept = await LibraryCacheDatabase.shared.cachedBackgroundColor(of: .album(album), style: style)
            #expect(kept == nil)
        }
    }

    @Test func theChosenStyleSurvivesStorageAndDefaultsToAverage() {
        for style in ArtworkBackgroundStyle.allCases {
            #expect(ArtworkBackgroundStyle(stored: style.stored) == style)
        }
        #expect(ArtworkBackgroundStyle(stored: "") == .average)
    }
}
