import SwiftUI

/// Cover artwork with a subtle border, used by both the compact mini player and the expanded Now
/// Playing screen. Square unless the actual image isn't — in which case it's fit (not cropped)
/// within the square tile, and the rounded corners and border apply to the image's own bounds
/// rather than to a square background behind it, so there's no visible letterboxing.
struct TrackArtworkView: View {
    let url: URL?
    var cornerRadius: CGFloat = 8
    /// A cached smaller tier can be shown at once while an uncached full-size tier waits for the
    /// Now Playing shape animation to finish. A full-size memory hit still appears immediately.
    var loadDelay: Duration = .zero

    var body: some View {
        // Decoded as wide as the screen, not at the standard capped size — the expanded Now
        // Playing artwork is the one place a cover is shown large enough (~1050px at 3x) for that
        // cap to be visible. Never at the original's full size: a 3000px cover is 36 MB as a
        // bitmap, and nothing here shows more than the screen's width of it.
        CachedAsyncImage(
            url: url,
            maxPixelSize: ImageCache.nowPlayingMaxPixelSize,
            fallbackMaxPixelSize: ImageCache.standardMaxPixelSize,
            loadDelay: loadDelay
        ) { image in
            image
                .resizable()
                .aspectRatio(contentMode: .fit)
                .roundedArtworkBorder(cornerRadius: cornerRadius)
        } placeholder: {
            ZStack {
                Color(.systemGray5)
                Image(systemName: "music.note")
                    .font(.system(size: 20))
                    .foregroundStyle(.secondary)
            }
            .aspectRatio(1, contentMode: .fit)
            .roundedArtworkBorder(cornerRadius: cornerRadius)
        }
    }
}

private extension View {
    /// The rounded corners + subtle hairline border shared by every artwork tile — applied to
    /// each case's own actual bounds (the fit-sized image, or the square placeholder) rather than
    /// to a common square wrapper, so a non-square image's rounding follows its own edges instead
    /// of the outer square it's letterboxed within.
    func roundedArtworkBorder(cornerRadius: CGFloat) -> some View {
        let border = UIScreen.hairlineWidth
        return clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .inset(by: border / 2)
                    .stroke(Color.black.opacity(0.15), lineWidth: border)
            )
    }
}
