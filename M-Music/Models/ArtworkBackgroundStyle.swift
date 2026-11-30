import SwiftUI
import UIKit

/// How the album and playlist screens take their background colour from the artwork —
/// user-selectable in `AppearanceSettingsView`, persisted via `@AppStorage`.
enum ArtworkBackgroundStyle: LocalizedStringKey, CaseIterable {
    /// The mean of the whole artwork, darkened if it's bright.
    case average = "Average"
    /// The colour most of the artwork is made of, made richer and very dark.
    case dominant = "Dominant"

    static let storageKey = "albums.backgroundColor"

    /// Stable, non-localized identifier for persisting the selection — `rawValue` is a
    /// `LocalizedStringKey` and isn't suitable for storage.
    var stored: String {
        switch self {
        case .average: return "average"
        case .dominant: return "dominant"
        }
    }

    init(stored: String) {
        self = Self.allCases.first { $0.stored == stored } ?? .average
    }

    /// A screen's background for `image`, or nil when the image can't be read. Reads the bitmap,
    /// so call it off the main actor.
    func backgroundColor(for image: UIImage) -> Color? {
        switch self {
        case .average:
            return image.averageColor()?.darkened()
        case .dominant:
            return image.cgImage?.dominantBackgroundRGB().map(Self.color)
        }
    }

    /// `backgroundColor(for:)` for an album's or a playlist's screen. A dominant color is worked
    /// out once for each and read from the library cache from then on, until it has another cover
    /// (`artworkId`) or the screen drops the cached one to fetch the artwork anew ("Refresh", and
    /// for a playlist any change read back from the server). The average color is cheap enough to
    /// take from the image each time.
    func backgroundColor(for image: UIImage, of owner: BackgroundColorOwner, artworkId: String) async -> Color? {
        guard self == .dominant else { return backgroundColor(for: image) }
        let cache = LibraryCacheDatabase.shared
        if let cached = await cache.cachedDominantColor(of: owner),
           cached.artworkId == artworkId, cached.version == DominantColor.version {
            return Self.color(cached.rgb)
        }
        guard let rgb = image.cgImage?.dominantBackgroundRGB() else { return nil }
        await cache.cacheDominantColor(
            CachedDominantColor(artworkId: artworkId, version: DominantColor.version, rgb: rgb), of: owner
        )
        return Self.color(rgb)
    }

    private static func color(_ rgb: SIMD3<Float>) -> Color {
        Color(red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z))
    }
}

/// Whose screen a cached "Dominant" background is for, by its id.
enum BackgroundColorOwner: Sendable {
    case album(String)
    case playlist(String)
}

/// A "Dominant" background as the library cache keeps it.
struct CachedDominantColor: Codable, Equatable, Sendable {
    /// The cover it was taken from. Navidrome gives a changed cover a new id.
    let artworkId: String
    /// `DominantColor.version` when it was worked out.
    let version: Int
    /// sRGB, 0 to 1.
    let rgb: SIMD3<Float>
}
