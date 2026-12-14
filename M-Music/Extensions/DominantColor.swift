import CoreGraphics
import simd

extension CGImage {
    /// The colour most of the image is made of, as sRGB from 0 to 1 — what the album and playlist
    /// screens' background starts from with "Dominant" chosen (see `ArtworkBackgroundStyle`).
    func dominantRGB() -> SIMD3<Float>? {
        guard let pixels = DominantColor.pixels(of: self),
              let color = DominantColor.densestColor(of: pixels)
        else { return nil }
        return color / 255
    }
}

/// The steps of the "Dominant" background: `CGImage.dominantRGB()`, then `background(from:)`. The
/// numbers here were fitted to the background colours another player shows for the same artworks,
/// so change them together with a comparison.
enum DominantColor {
    /// Raise this whenever the same artwork starts giving a different color: the colors cached
    /// before (see `ArtworkBackgroundStyle.cacheVersion`) are then worked out again. (2 was a
    /// variant that was tried and dropped, but may still be cached on a device.)
    static let version = 3

    private static let side = 100
    /// Bins per channel of the colour histogram.
    private static let bins = 24
    /// The standard deviation, in bins, of the blur over the histogram.
    private static let blur: Float = 1.6
    /// How near the winning colour (in 8-bit levels) a pixel has to be to count towards it.
    private static let reach: Float = 20
    private static let refinements = 5
    private static let saturationBoost: Float = 2.4
    private static let maxLightness: Float = 0.1
    /// A colour whose highest and lowest channels are closer than this counts as gray.
    private static let grayChroma: Float = 6 / 255

    /// The image's pixels (channels from 0 to 255) after shrinking it to 100×100. Without
    /// interpolation: mixing neighbors would invent in-between colours and thin out the flat areas
    /// that decide the result.
    static func pixels(of image: CGImage) -> [SIMD3<Float>]? {
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                  space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let data = context.data else { return nil }

        let bytes = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        return (0..<(side * side)).map { index in
            let offset = index * 4
            return SIMD3(Float(bytes[offset]), Float(bytes[offset + 1]), Float(bytes[offset + 2]))
        }
    }

    /// The colour around which the most pixels crowd: the peak of a blurred colour histogram,
    /// then moved to the average of the pixels near it. The blur makes the many close shades of one
    /// area (a cloudy sky, say) count together, and since only the share of each colour matters,
    /// the same artwork gives the same result whatever size it was decoded at.
    static func densestColor(of pixels: [SIMD3<Float>]) -> SIMD3<Float>? {
        guard !pixels.isEmpty else { return nil }

        var histogram = [Float](repeating: 0, count: bins * bins * bins)
        for pixel in pixels {
            let bin = SIMD3<Int>(pixel * (Float(bins) / 256), rounding: .down)
            histogram[(bin.x * bins + bin.y) * bins + bin.z] += 1
        }
        // One channel at a time; `stride` is the distance between neighbors along it.
        for stride in [bins * bins, bins, 1] {
            histogram = blurred(histogram, stride: stride)
        }
        guard let peak = histogram.indices.max(by: { histogram[$0] < histogram[$1] }) else { return nil }
        let peakBin = SIMD3(Float(peak / (bins * bins)), Float(peak / bins % bins), Float(peak % bins))

        var color = (peakBin + 0.5) * (256 / Float(bins))
        for _ in 0..<refinements {
            var sum = SIMD3<Float>.zero
            var count: Float = 0
            for pixel in pixels where simd_distance_squared(pixel, color) <= reach * reach {
                sum += pixel
                count += 1
            }
            guard count > 0 else { break }
            color = sum / count
        }
        return color
    }

    /// A Gaussian blur of the histogram along one channel. Past the ends of the channel there's
    /// nothing.
    private static func blurred(_ histogram: [Float], stride: Int) -> [Float] {
        let radius = Int(3 * blur) + 1
        let curve = (-radius...radius).map { exp(-Float($0 * $0) / (2 * blur * blur)) }
        let total = curve.reduce(0, +)
        let weights = curve.map { $0 / total }

        var result = [Float](repeating: 0, count: histogram.count)
        for (index, count) in histogram.enumerated() where count > 0 {
            // Spread this bin's count over its neighbors: most bins are empty.
            let position = index / stride % bins
            for offset in max(-radius, -position)...min(radius, bins - 1 - position) {
                result[index + offset * stride] += count * weights[offset + radius]
            }
        }
        return result
    }

    /// `color` with its hue kept, its HSL saturation raised and its HSL lightness capped. A color
    /// that's practically gray comes out exactly gray, since raising its saturation would only
    /// amplify a tint nobody sees.
    static func background(from color: SIMD3<Float>) -> SIMD3<Float> {
        let highest = color.max()
        let lowest = color.min()
        let chroma = highest - lowest
        let lightness = (highest + lowest) / 2
        let newLightness = min(lightness, maxLightness)
        guard chroma >= grayChroma else { return SIMD3(repeating: newLightness) }

        let saturation = chroma / (1 - abs(2 * lightness - 1))
        let newChroma = min(saturation * saturationBoost, 1) * (1 - abs(2 * newLightness - 1))
        // The hue is where each channel sits between the lowest and the highest one.
        let hue = (color - SIMD3(repeating: lowest)) / chroma
        return SIMD3(repeating: newLightness - newChroma / 2) + hue * newChroma
    }
}
