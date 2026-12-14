import UIKit

/// The soft pool of the artwork's original background colour in album and playlist headers.
/// Only Average, Dominant and Prominent use it; Plain keeps its solid system colours.
enum ArtworkBackgroundEffect {
    /// Fraction by which the background's RGB brightness is reduced away from the artwork.
    /// For example, 0.12 makes the list and related albums 12% darker. Change this to adjust
    /// the strength of the effect without changing any saved artwork colours.
    static let darkness: CGFloat = 0.25

    /// Distance in points from the artwork's centre to where the lighter colour fades out.
    /// Raise this to spread the lighter area farther down the header; lower it to tighten the
    /// glow around the artwork. It can extend beyond the header into the track list.
    static let lighterAreaRadius: CGFloat = 420

    /// Darkens an adaptive colour separately for light and dark appearances. Keeping the result
    /// adaptive lets the list switch modes while it is open, without extracting the artwork again.
    static func darkened(_ color: UIColor) -> UIColor {
        UIColor { traits in
            let resolved = color.resolvedColor(with: traits)
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
            guard resolved.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else {
                return resolved
            }
            let factor = 1 - darkness
            return UIColor(red: red * factor, green: green * factor, blue: blue * factor, alpha: alpha)
        }
    }
}
