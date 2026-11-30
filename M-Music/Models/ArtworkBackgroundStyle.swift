import SwiftUI
import UIKit

/// How the album and playlist screens take their background colour from the artwork —
/// user-selectable in `AppearanceSettingsView`, persisted via `@AppStorage`.
enum ArtworkBackgroundStyle: LocalizedStringKey, CaseIterable {
    /// The mean of the whole artwork, darkened if it's bright.
    case average = "Average"
    /// The colour most of the artwork is made of, made richer and very dark.
    case dominant = "Dominant"
    /// The artwork's most common colour apart from near-black and near-white (see
    /// `UIImage.dominantColors(count:)`), darkened to `prominentMaxBrightness` if it's brighter.
    case prominent = "Prominent"

    static let storageKey = "albums.backgroundColor"

    /// The brightest a "Prominent" background gets: HSB brightness, from 0 (black) to 1. Applied
    /// each time a colour is shown, not to the cached one, so a new value takes effect at once.
    static let prominentMaxBrightness: CGFloat = 0.25

    /// Stable, non-localized identifier for persisting the selection — `rawValue` is a
    /// `LocalizedStringKey` and isn't suitable for storage.
    var stored: String {
        switch self {
        case .average: return "average"
        case .dominant: return "dominant"
        case .prominent: return "prominent"
        }
    }

    init(stored: String) {
        self = Self.allCases.first { $0.stored == stored } ?? .average
    }

    /// For a style whose colour is cached, the version of how it's worked out: raise it whenever
    /// the same artwork starts giving a different colour, and the colours cached before are worked
    /// out again. Nil for the average colour, which is cheap enough to take from the image each
    /// time.
    var cacheVersion: Int? {
        switch self {
        case .average: return nil
        case .dominant: return DominantColor.version
        case .prominent: return 2
        }
    }

    /// A screen's background for `image`, or nil when the image can't be read. Reads the bitmap,
    /// so call it off the main actor.
    func backgroundColor(for image: UIImage) -> Color? {
        switch self {
        case .average:
            return image.averageColor()?.darkened()
        case .dominant, .prominent:
            return extractedRGB(for: image).map(background(from:))
        }
    }

    /// `backgroundColor(for:)` for an album's or a playlist's screen. A style with a
    /// `cacheVersion` works its colour out once for each and reads it from the library cache from
    /// then on, until there is another cover (`artworkId`) or the screen drops the cached colours
    /// to fetch the artwork anew ("Refresh", and for a playlist any change read back from the
    /// server).
    func backgroundColor(for image: UIImage, of owner: BackgroundColorOwner, artworkId: String) async -> Color? {
        guard let version = cacheVersion else { return backgroundColor(for: image) }
        let cache = LibraryCacheDatabase.shared
        if let cached = await cache.cachedBackgroundColor(of: owner, style: self),
           cached.artworkId == artworkId, cached.version == version {
            return background(from: cached.rgb)
        }
        guard let rgb = extractedRGB(for: image) else { return nil }
        await cache.cacheBackgroundColor(
            CachedBackgroundColor(artworkId: artworkId, version: version, rgb: rgb), of: owner, style: self
        )
        return background(from: rgb)
    }

    /// The colour a cached style takes from the artwork, as sRGB from 0 to 1.
    private func extractedRGB(for image: UIImage) -> SIMD3<Float>? {
        switch self {
        case .average:
            return nil
        case .dominant:
            return image.cgImage?.dominantBackgroundRGB()
        case .prominent:
            // An artwork that's all near-black and near-white has no such colour: its average
            // stands in.
            guard let color = image.dominantColors(count: 1).first ?? image.averageColor() else { return nil }
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
            UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            return SIMD3(Float(red), Float(green), Float(blue))
        }
    }

    /// The screen's background for a cached style's colour. Dominant's is final as it is.
    private func background(from rgb: SIMD3<Float>) -> Color {
        let color = Color(red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z))
        return self == .prominent ? color.darkened(maxBrightness: Self.prominentMaxBrightness) : color
    }
}

/// Whose screen a cached background is for, by its id.
enum BackgroundColorOwner: Sendable {
    case album(String)
    case playlist(String)
}

/// A background colour as the library cache keeps it.
struct CachedBackgroundColor: Codable, Equatable, Sendable {
    /// The cover it was taken from. Navidrome gives a changed cover a new id.
    let artworkId: String
    /// The style's `cacheVersion` when it was worked out.
    let version: Int
    /// sRGB, 0 to 1.
    let rgb: SIMD3<Float>
}
