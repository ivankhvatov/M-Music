import SwiftUI
import UIKit

/// Swaps a button's play and pause symbol straight from its tap — see `PlayPauseGlyph`.
@MainActor
final class PlayPauseMotion {
    fileprivate weak var view: PlayPauseGlyphView?

    /// Starts the swap to the symbol for a player that is, or isn't, playing, and sends it off to be
    /// drawn before returning: what the tap does next holds up the main thread.
    func show(playing: Bool) {
        view?.show(playing: playing, animated: true)
        CATransaction.flush()
    }
}

/// The play or pause symbol of a button, swapped as SwiftUI's replace transition swaps them at 1.3
/// times its speed: the one shrinks to half its size, and the other grows from there.
///
/// Drawn by Core Animation, whose render server carries the swap on while the main thread is busy.
/// SwiftUI's transition, and UIKit's, stood still then, and didn't start until it was free.
struct PlayPauseGlyph: UIViewRepresentable {
    let isPlaying: Bool
    let size: CGFloat
    var motion: PlayPauseMotion?

    func makeUIView(context: Context) -> PlayPauseGlyphView {
        PlayPauseGlyphView(size: size)
    }

    func updateUIView(_ view: PlayPauseGlyphView, context: Context) {
        motion?.view = view
        view.displayScale = context.environment.displayScale
        let color = context.environment.playerButtonForeground.resolve(in: context.environment)
        view.show(UIColor(cgColor: color.cgColor), fading: context.transaction.animation != nil)
        view.show(playing: isPlaying, animated: context.environment.playerButtonSymbolTransitions)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PlayPauseGlyphView, context: Context) -> CGSize? {
        CGSize(width: size, height: size)
    }
}

final class PlayPauseGlyphView: UIView {
    /// The old symbol's size, as a part of its own, on the way down to the swap — in even steps of
    /// time, as measured from SwiftUI's transition. The new one comes up by the same steps.
    private static let shrink: [CGFloat] = [1, 0.978, 0.952, 0.905, 0.83, 0.72, 0.56, 0.49]
    private static let duration: CFTimeInterval = 0.35
    /// How much further down SwiftUI draws each symbol on screen than in `ImageRenderer`'s picture
    /// of it, which has it on whole pixels: play and then pause, in points, as measured.
    private static let drops: [CGFloat] = [0.05, 0.27]

    private let size: CGFloat
    /// One for each symbol, play and then pause: a patch of the colour cut to its shape.
    private let patches = [UIView(), UIView()]
    private let shapes = [UIImageView(), UIImageView()]
    private var color: UIColor?
    /// Whether the player the symbol is for is playing, and so which symbol shows: pause, if it is.
    private var isPlaying: Bool?

    var displayScale: CGFloat = 0 {
        didSet { if displayScale != oldValue { drawShapes() } }
    }

    init(size: CGFloat) {
        self.size = size
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        for (patch, shape) in zip(patches, shapes) {
            patch.mask = shape
            patch.alpha = 0
            addSubview(patch)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func drawShapes() {
        for (index, name) in ["play.fill", "pause.fill"].enumerated() {
            let image = SymbolDrawings.image(
                of: Image(systemName: name).resizable().aspectRatio(contentMode: .fit).frame(width: size, height: size),
                named: "\(name) \(size)", scale: displayScale
            )
            guard let image else { continue }
            patches[index].bounds.size = image.size
            shapes[index].image = image
            shapes[index].frame = CGRect(origin: .zero, size: image.size)
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for (patch, drop) in zip(patches, Self.drops) {
            patch.center = CGPoint(x: bounds.midX, y: bounds.midY + drop)
        }
    }

    func show(_ color: UIColor, fading: Bool) {
        guard color != self.color else { return }
        let apply = { self.patches.forEach { $0.backgroundColor = color } }
        if fading, self.color != nil, window != nil {
            UIView.animate(withDuration: 0.3, delay: 0, options: .allowUserInteraction, animations: apply)
        } else {
            apply()
        }
        self.color = color
    }

    func show(playing: Bool, animated: Bool) {
        guard playing != isPlaying else { return }
        let isFirst = isPlaying == nil
        isPlaying = playing
        let (shown, hidden) = playing ? (patches[1], patches[0]) : (patches[0], patches[1])
        patches.forEach { $0.layer.removeAllAnimations() }
        shown.alpha = 1
        hidden.alpha = 0
        guard animated, !isFirst, window != nil else { return }
        // Down, then up the way it came: the smallest size ends the one half and starts the other.
        let scales = Self.shrink + Self.shrink.reversed()
        let half = Self.shrink.count
        let times = scales.indices.map { index in
            NSNumber(value: Double(index < half ? index : index - 1) / Double(2 * half - 2))
        }
        for (patch, opacities) in [(hidden, [1, 0]), (shown, [0, 1])] {
            let scale = CAKeyframeAnimation(keyPath: "transform.scale")
            scale.values = scales
            scale.keyTimes = times
            scale.duration = Self.duration
            patch.layer.add(scale, forKey: scale.keyPath)
            let opacity = CAKeyframeAnimation(keyPath: "opacity")
            opacity.values = opacities
            opacity.calculationMode = .discrete
            opacity.keyTimes = [0, 0.5, 1]
            opacity.duration = Self.duration
            patch.layer.add(opacity, forKey: opacity.keyPath)
        }
    }
}
