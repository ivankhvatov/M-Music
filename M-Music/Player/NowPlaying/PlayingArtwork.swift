import SwiftUI
import UIKit

/// Sets the expanded player's cover growing or shrinking straight from the tap that plays or pauses
/// — while `PlayingArtwork` is showing it.
@MainActor
final class ArtworkMotion {
    static let shared = ArtworkMotion()
    fileprivate weak var view: PlayingArtworkView?

    func show(playing: Bool) {
        view?.show(playing: playing, animated: true)
    }
}

/// The expanded player's large cover while the player stands still: grown while a song plays, shrunk
/// while it's paused, as `RegularArtwork` draws it in SwiftUI.
///
/// Drawn by Core Animation, whose render server carries the grow or shrink on while the main thread
/// is busy. Laid out by SwiftUI frame by frame, the cover stood still then, and didn't start until
/// the main thread was free. Everything else that moves the cover — the player opening and closing,
/// the queue and the lyrics — is SwiftUI's, and so is the cover then.
struct PlayingArtwork: UIViewRepresentable {
    let image: UIImage
    let isPlaying: Bool

    func makeUIView(context: Context) -> PlayingArtworkView {
        PlayingArtworkView()
    }

    func updateUIView(_ view: PlayingArtworkView, context: Context) {
        ArtworkMotion.shared.view = view
        view.image = image
        view.show(playing: isPlaying, animated: true)
    }
}

final class PlayingArtworkView: UIView {
    private static let cornerRadius: CGFloat = 10

    /// How the cover's shadow falls.
    private struct Shadow {
        let opacity: Float
        let radius: CGFloat
        let drop: CGFloat

        static let playing = Shadow(opacity: 0.33, radius: 8, drop: 10)
        static let paused = Shadow(opacity: 0.13, radius: 3, drop: 3)
    }

    private let shadow = CALayer()
    private let cover = CALayer()
    private var isPlaying: Bool?
    /// The size last laid out for.
    private var laidOut: CGSize = .zero

    var image: UIImage? {
        didSet {
            guard image !== oldValue else { return }
            cover.contents = image?.cgImage
            laidOut = .zero
            setNeedsLayout()
        }
    }

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        shadow.shadowColor = UIColor.black.cgColor
        cover.cornerRadius = Self.cornerRadius
        cover.cornerCurve = .continuous
        cover.masksToBounds = true
        cover.borderWidth = UIScreen.hairlineWidth
        cover.borderColor = UIColor.black.withAlphaComponent(0.15).cgColor
        layer.addSublayer(shadow)
        layer.addSublayer(cover)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOut else { return }
        laidOut = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        apply(playing: isPlaying ?? true)
        CATransaction.commit()
    }

    func show(playing: Bool, animated: Bool) {
        guard playing != isPlaying else { return }
        let isFirst = isPlaying == nil
        isPlaying = playing
        guard !bounds.isEmpty else { return }
        // Where everything is on screen now, mid-way or not.
        let wasCover = cover.presentation() ?? cover
        let wasShadow = shadow.presentation() ?? shadow
        let from: [(CALayer, String, Any?)] = [
            (cover, "bounds", NSValue(cgRect: wasCover.bounds)),
            (shadow, "bounds", NSValue(cgRect: wasShadow.bounds)),
            (shadow, "shadowPath", wasShadow.shadowPath),
            (shadow, "shadowRadius", wasShadow.shadowRadius),
            (shadow, "shadowOpacity", wasShadow.shadowOpacity),
            (shadow, "shadowOffset", NSValue(cgSize: wasShadow.shadowOffset)),
        ]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        apply(playing: playing)
        CATransaction.commit()
        guard animated, !isFirst, window != nil else { return }
        for (layer, keyPath, value) in from {
            // SwiftUI's `.smooth`.
            let spring = CASpringAnimation(perceptualDuration: 0.5, bounce: 0)
            spring.keyPath = keyPath
            spring.fromValue = value
            spring.duration = spring.settlingDuration
            layer.add(spring, forKey: keyPath)
        }
    }

    private func apply(playing: Bool) {
        let inset = playing ? 0 : RegularNowPlayingLayout.Const.pausedInset
        let square = bounds.insetBy(dx: inset, dy: inset)
        // A cover that isn't square is fitted into the square.
        let size = image?.size ?? square.size
        let fit = min(square.width / max(size.width, 1), square.height / max(size.height, 1))
        let fitted = CGRect(x: 0, y: 0, width: size.width * fit, height: size.height * fit)
        let centre = CGPoint(x: bounds.midX, y: bounds.midY)
        for layer in [cover, shadow] {
            layer.bounds = fitted
            layer.position = centre
        }
        let falls = playing ? Shadow.playing : Shadow.paused
        shadow.shadowPath = UIBezierPath(roundedRect: fitted, cornerRadius: Self.cornerRadius).cgPath
        shadow.shadowOpacity = falls.opacity
        shadow.shadowRadius = falls.radius
        shadow.shadowOffset = CGSize(width: 0, height: falls.drop)
    }
}
