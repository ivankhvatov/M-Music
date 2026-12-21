import SwiftUI
import UIKit

/// How the album and playlist screens take their background colour from the artwork —
/// user-selectable in `AppearanceSettingsView`, persisted via `@AppStorage`.
///
/// Each style says how it darkens a colour for dark mode. Light mode is the exact reverse: where
/// dark mode takes a colour towards black, light mode takes it just as far towards white (see
/// `background(from:)`).
enum ArtworkBackgroundStyle: LocalizedStringKey, CaseIterable {
    /// The mean of the whole artwork, darkened if it's brighter than `averageMaxBrightness`.
    case average = "Average"
    /// The colour most of the artwork is made of, made richer and very dark (or very light).
    case dominant = "Dominant"
    /// The artwork's most common colour apart from near-black and near-white (see
    /// `UIImage.dominantColors(count:)`), darkened to `prominentMaxBrightness` if it's brighter.
    case prominent = "Prominent"
    /// No colour from the artwork: black in dark mode, white in light mode.
    case plain = "Plain"

    static let storageKey = "albums.backgroundColor"

    /// The brightest an "Average" background gets in dark mode: HSB brightness, from 0 (black) to
    /// 1. In light mode, it's how far from white the darkest channel can be.
    static let averageMaxBrightness: Float = 0.35

    /// `averageMaxBrightness` for "Prominent". Applied each time a colour is shown, not to the
    /// cached one, so a new value takes effect at once.
    static let prominentMaxBrightness: Float = 0.25

    /// Stable, non-localized identifier for persisting the selection — `rawValue` is a
    /// `LocalizedStringKey` and isn't suitable for storage.
    var stored: String {
        switch self {
        case .average: return "average"
        case .dominant: return "dominant"
        case .prominent: return "prominent"
        case .plain: return "plain"
        }
    }

    init(stored: String) {
        self = Self.allCases.first { $0.stored == stored } ?? .average
    }

    /// For a style whose colour is cached, the version of how it's worked out: raise it whenever
    /// the same artwork starts giving a different colour, and the colours cached before are worked
    /// out again. Nil for the average colour, which is cheap enough to take from the image each
    /// time, and for `plain`, which takes nothing from it.
    var cacheVersion: Int? {
        switch self {
        case .average, .plain: return nil
        case .dominant: return DominantColor.version
        case .prominent: return 2
        }
    }

    /// A screen's background for `image`, or nil when the image can't be read. Reads the bitmap,
    /// so call it off the main actor.
    func backgroundColor(for image: UIImage) -> ArtworkBackground? {
        extractedRGB(for: image).map(background(from:))
    }

    /// `backgroundColor(for:)` for an album's or a playlist's screen. A style with a
    /// `cacheVersion` works its colour out once for each and reads it from the library cache from
    /// then on. All styles also keep their ready-to-display colour in memory for the first frame,
    /// until there is another cover (`artworkId`) or the screen drops the cached colours
    /// to fetch the artwork anew ("Refresh", and for a playlist any change read back from the
    /// server). What's cached is the artwork's colour, which both appearances start from.
    func backgroundColor(
        for image: UIImage, of owner: BackgroundColorOwner, artworkId: String
    ) async -> ArtworkBackground? {
        let memory = ArtworkBackgroundMemoryCache.shared
        let revision = memory.revision()
        if let ready = memory.background(of: owner, style: self, artworkId: artworkId) { return ready }
        guard let version = cacheVersion else {
            let result = backgroundColor(for: image)
            if let result { memory.store(result, of: owner, style: self, artworkId: artworkId, revision: revision) }
            return result
        }
        let cache = LibraryCacheDatabase.shared
        if let cached = await cache.cachedBackgroundColor(of: owner, style: self),
           cached.artworkId == artworkId, cached.version == version {
            let result = background(from: cached.rgb)
            memory.store(result, of: owner, style: self, artworkId: artworkId, revision: revision)
            return result
        }
        guard let rgb = extractedRGB(for: image) else { return nil }
        await cache.cacheBackgroundColor(
            CachedBackgroundColor(artworkId: artworkId, version: version, rgb: rgb), of: owner, style: self
        )
        let result = background(from: rgb)
        memory.store(result, of: owner, style: self, artworkId: artworkId, revision: revision)
        return result
    }

    /// What goes behind an album's related albums, given the screen's background (nil until it's
    /// known). Plain's black or white has no further shade to step to, so it gets the system's
    /// gray, which doesn't wait for the artwork.
    func relatedSectionColor(for background: ArtworkBackground?) -> UIColor {
        if self == .plain { return .secondarySystemBackground }
        return background?.relatedSectionColor ?? .systemBackground
    }

    /// The colour the style takes from the artwork, as sRGB from 0 to 1.
    private func extractedRGB(for image: UIImage) -> SIMD3<Float>? {
        let color: Color?
        switch self {
        case .average:
            color = image.averageColor()
        case .dominant:
            return image.cgImage?.dominantRGB()
        case .prominent:
            // An artwork that's all near-black and near-white has no such colour: its average
            // stands in.
            color = image.dominantColors(count: 1).first ?? image.averageColor()
        case .plain:
            // Any colour does, `darkened` drops it — so the image isn't read.
            return .zero
        }
        guard let color else { return nil }
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return SIMD3(Float(red), Float(green), Float(blue))
    }

    /// Light mode darkens the artwork colour's negative and turns the result back, which mirrors
    /// what dark mode does and keeps the hue.
    private func background(from rgb: SIMD3<Float>) -> ArtworkBackground {
        let white = SIMD3<Float>(repeating: 1)
        return ArtworkBackground(dark: darkened(rgb), light: white - darkened(white - rgb))
    }

    private func darkened(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        switch self {
        case .average:
            return Self.capping(rgb, atBrightness: Self.averageMaxBrightness)
        case .dominant:
            return DominantColor.background(from: rgb)
        case .prominent:
            return Self.capping(rgb, atBrightness: Self.prominentMaxBrightness)
        case .plain:
            // All the way to black, and so all the way to white in light mode.
            return .zero
        }
    }

    /// `rgb` with its HSB brightness (its highest channel) no higher than `limit`.
    private static func capping(_ rgb: SIMD3<Float>, atBrightness limit: Float) -> SIMD3<Float> {
        let brightness = rgb.max()
        return brightness > limit ? rgb * (limit / brightness) : rgb
    }
}

/// An album's or a playlist's background for one artwork: sRGB from 0 to 1, in both appearances.
/// The `UIColor`s follow the appearance on their own, so a screen needn't be told when it changes.
struct ArtworkBackground: Equatable, Sendable {
    let dark: SIMD3<Float>
    let light: SIMD3<Float>

    /// Behind the screen.
    var color: UIColor {
        Self.adaptive(dark: dark, light: light)
    }

    /// Behind an album's related albums: a step further the same way, towards black in dark mode
    /// and towards white in light mode.
    var relatedSectionColor: UIColor {
        let white = SIMD3<Float>(repeating: 1)
        return Self.adaptive(dark: dark * 0.8, light: white - (white - light) * 0.8)
    }

    private static func adaptive(dark: SIMD3<Float>, light: SIMD3<Float>) -> UIColor {
        UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1)
        }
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

/// A tiny, synchronous first-frame cache. The library database keeps Dominant and Prominent
/// across launches; this keeps the ready-to-display adaptive colour in memory while navigating.
/// Look-ahead warming fills it before a zoom push, and the screen fills it after a cold load.
final class ArtworkBackgroundMemoryCache: @unchecked Sendable {
    static let shared = ArtworkBackgroundMemoryCache()

    private final class Entry {
        let artworkId: String
        let version: Int?
        let background: ArtworkBackground

        init(artworkId: String, version: Int?, background: ArtworkBackground) {
            self.artworkId = artworkId
            self.version = version
            self.background = background
        }
    }

    private let entries = NSCache<NSString, Entry>()
    private let lock = NSLock()
    private var currentRevision: UInt64 = 0

    func revision() -> UInt64 { lock.withLock { currentRevision } }

    func background(of owner: BackgroundColorOwner, style: ArtworkBackgroundStyle, artworkId: String) -> ArtworkBackground? {
        if style == .plain {
            return ArtworkBackground(dark: .zero, light: SIMD3<Float>(repeating: 1))
        }
        guard let entry = entries.object(forKey: key(owner, style)),
              entry.artworkId == artworkId, entry.version == style.cacheVersion else { return nil }
        return entry.background
    }

    func store(
        _ background: ArtworkBackground, of owner: BackgroundColorOwner,
        style: ArtworkBackgroundStyle, artworkId: String, revision: UInt64
    ) {
        lock.withLock {
            guard currentRevision == revision else { return }
            entries.setObject(
                Entry(artworkId: artworkId, version: style.cacheVersion, background: background),
                forKey: key(owner, style)
            )
        }
    }

    func remove(_ owner: BackgroundColorOwner) {
        lock.withLock {
            currentRevision &+= 1
            for style in ArtworkBackgroundStyle.allCases {
                entries.removeObject(forKey: key(owner, style))
            }
        }
    }

    func removeAll() {
        lock.withLock {
            currentRevision &+= 1
            entries.removeAllObjects()
        }
    }

    private func key(_ owner: BackgroundColorOwner, _ style: ArtworkBackgroundStyle) -> NSString {
        switch owner {
        case .album(let id): return "album:\(id):\(style.stored)" as NSString
        case .playlist(let id): return "playlist:\(id):\(style.stored)" as NSString
        }
    }
}
