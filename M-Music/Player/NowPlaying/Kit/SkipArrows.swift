import SwiftUI
import UIKit

/// Sets a skip button's arrows moving, straight from its tap — see `SkipArrows`.
@MainActor
final class SkipArrowsMotion {
    fileprivate weak var view: SkipArrowsView?

    /// Starts a morph and sends it off to be drawn before returning: what the tap does next holds up
    /// the main thread.
    func play() {
        view?.play()
        CATransaction.flush()
    }
}

/// The double triangle of a skip button. Pressed, it shrinks the front triangle away, moves the other
/// up into its place and grows a new one in behind, like Apple Music's.
///
/// Drawn by Core Animation, whose render server carries a morph on while the main thread is busy
/// putting the next song into the audio player. Worked out on the main thread, frame by frame, the
/// arrows stood still then, in the middle of their move.
struct SkipArrows: UIViewRepresentable {
    /// How tall the arrows' frame is.
    let size: CGFloat
    var motion: SkipArrowsMotion?

    func makeUIView(context: Context) -> SkipArrowsView {
        SkipArrowsView(size: size)
    }

    func updateUIView(_ view: SkipArrowsView, context: Context) {
        motion?.view = view
        view.displayScale = context.environment.displayScale
        let color = context.environment.playerButtonForeground.resolve(in: context.environment)
        view.show(UIColor(cgColor: color.cgColor), fading: context.transaction.animation != nil)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: SkipArrowsView, context: Context) -> CGSize? {
        CGSize(width: SkipArrowsShape.width(for: size), height: size)
    }
}

/// Where a skip button's three triangles are, how big and how clear, `progress` of the way through a
/// morph. At 1 they look just as at 0, each in the place of the one ahead of it.
struct SkipArrowsShape {
    struct Triangle {
        /// Its middle, from the left of the frame.
        let centre: CGFloat
        /// Of a triangle half the frame's height wide.
        let scale: CGFloat
        let opacity: CGFloat
    }

    /// Growing in at the back, moving up, and shrinking away at the front.
    let triangles: [Triangle]

    /// The room beside the pair of triangles that they move into, as a part of the frame's height.
    private static let sideFraction = 0.3

    static func width(for size: CGFloat) -> CGFloat {
        size * (1 + 2 * sideFraction)
    }

    init(progress: Double, size: CGFloat) {
        let sideFraction = Self.sideFraction
        let side = size * sideFraction
        let full = size / 2
        let shrinking = max(0, (progress - sideFraction) / (1 - sideFraction))
        // The one growing in and the one shrinking away ease in and out, past their straight lines.
        let growth = min(1, progress / sideFraction).squareRoot()
        let straight = max(0, shrinking - (1 - sideFraction * 2)) / sideFraction / 2
        let eased = straight * straight

        let leftOffset = min(sideFraction, progress) * size + (1 - growth) * side + (straight - eased) * side
        let rightOffset = max(0, sideFraction - progress) * size + eased * side
        let rightWidth = full * (1 - shrinking)
        // What the others leave the one growing in.
        let leftWidth = Self.width(for: size) - leftOffset - full - rightWidth - rightOffset

        triangles = [
            Triangle(centre: leftOffset + leftWidth / 2, scale: leftWidth / full, opacity: progress),
            Triangle(centre: leftOffset + leftWidth + full / 2, scale: 1, opacity: 1),
            Triangle(centre: leftOffset + leftWidth + full + rightWidth / 2, scale: rightWidth / full, opacity: 1 - progress),
        ]
    }
}

final class SkipArrowsView: UIView {
    /// How long one morph takes.
    private static let duration: CFTimeInterval = 0.22
    /// Steps of a morph worked out for each second of it: as many as a screen shows.
    private static let stepsPerSecond: Double = 120

    private let size: CGFloat
    /// The pair at rest, and the three that stand in for it while a morph runs. Each is a patch of the
    /// colour cut to its shape: the colour can then change while it moves.
    private let pair = UIView()
    private let triangles = [UIView(), UIView(), UIView()]
    private let pairShape = UIImageView()
    private let triangleShapes = [UIImageView(), UIImageView(), UIImageView()]
    /// When each morph still under way was asked for.
    private var starts: [CFTimeInterval] = []
    private var color: UIColor?

    var displayScale: CGFloat = 0 {
        didSet { if displayScale != oldValue { drawShapes() } }
    }

    init(size: CGFloat) {
        self.size = size
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        pair.mask = pairShape
        addSubview(pair)
        for (triangle, shape) in zip(triangles, triangleShapes) {
            triangle.mask = shape
            triangle.alpha = 0
            addSubview(triangle)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Has SwiftUI draw the pair as it looks at rest, and one triangle of it: to the pixel, then, as
    /// the arrows have always stood.
    private func drawShapes() {
        let triangle = Image(systemName: "play.fill").resizable().aspectRatio(contentMode: .fit).frame(width: size / 2)
        draw("triangle", triangle, in: triangleShapes, of: triangles)
        draw(
            "pair",
            ZStack {
                triangle.offset(x: -size / 4)
                triangle.offset(x: size / 4)
            }
            .frame(width: SkipArrowsShape.width(for: size), height: size),
            in: [pairShape], of: [pair]
        )
        setNeedsLayout()
    }

    /// What's been drawn, by shape, size and screen: the buttons are built afresh each time the app
    /// comes back.
    private static var drawings: [String: UIImage] = [:]

    private func draw(_ name: String, _ content: some View, in shapes: [UIImageView], of views: [UIView]) {
        let key = "\(name) \(size) \(displayScale)"
        if Self.drawings[key] == nil {
            let renderer = ImageRenderer(content: content)
            renderer.scale = displayScale
            Self.drawings[key] = renderer.uiImage
        }
        guard let image = Self.drawings[key] else { return }
        for (view, shape) in zip(views, shapes) {
            view.bounds.size = image.size
            shape.image = image
            shape.frame = CGRect(origin: .zero, size: image.size)
        }
    }

    func show(_ color: UIColor, fading: Bool) {
        guard color != self.color else { return }
        let apply = { ([self.pair] + self.triangles).forEach { $0.backgroundColor = color } }
        if fading, self.color != nil, window != nil {
            UIView.animate(withDuration: 0.3, delay: 0, options: .allowUserInteraction, animations: apply)
        } else {
            apply()
        }
        self.color = color
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        pair.frame.origin = .zero
        for triangle in triangles {
            triangle.center = CGPoint(x: bounds.midX, y: bounds.midY)
        }
    }

    private func x(of triangle: SkipArrowsShape.Triangle) -> CGFloat {
        bounds.midX - SkipArrowsShape.width(for: size) / 2 + triangle.centre
    }

    /// Never quite nothing, which has no transform to be drawn with.
    private func drawn(_ scale: CGFloat) -> CGFloat {
        max(scale, 0.001)
    }

    /// Hands Core Animation the whole of a morph. A press during one adds another onto it, and the
    /// triangles carry on forward: a finished morph looks just like one not yet begun, so all that
    /// shows is how far into one they are, counting what is under way.
    fileprivate func play() {
        let now = CACurrentMediaTime()
        starts.removeAll { now - $0 >= Self.duration }
        starts.append(now)
        let count = Int((Self.duration * Self.stepsPerSecond).rounded(.up))
        let shapes = (0 ..< count).map { step in
            let time = now + Self.duration * Double(step) / Double(count)
            let morphs = starts.reduce(0) { $0 + min(max((time - $1) / Self.duration, 0), 1) }
            return SkipArrowsShape(progress: morphs - morphs.rounded(.down), size: size)
        }
        // The pair at rest makes way for as long as this takes.
        animate(pair.layer, "opacity", through: [0])
        for (index, view) in triangles.enumerated() {
            let steps = shapes.map { $0.triangles[index] }
            animate(view.layer, "position.x", through: steps.map { x(of: $0) })
            animate(view.layer, "transform.scale", through: steps.map { drawn($0.scale) })
            animate(view.layer, "opacity", through: steps.map(\.opacity))
        }
    }

    private func animate(_ layer: CALayer, _ keyPath: String, through values: [CGFloat]) {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = values
        // Each step held until the next: eased between them, the triangles would pass through places
        // they're never in where one morph ends and another begins.
        animation.calculationMode = .discrete
        animation.keyTimes = (0 ... values.count).map { NSNumber(value: Double($0) / Double(values.count)) }
        animation.duration = Self.duration
        layer.add(animation, forKey: keyPath)
    }
}
