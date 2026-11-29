import QuartzCore
import SwiftUI

struct MulticolorGradient: View, Animatable {
    let library = ShaderLibrary.default
    var points: ColorPoints
    /// Limits how often the points' drift is drawn.
    let sampler: GradientSampler
    var animationUpdateHandler: ((ColorPoints) -> Void)?

    var uniforms: Uniforms {
        Uniforms(params: GradientParams(points: sampler.sample(points), bias: 0.05, power: 2.5, noise: 2))
    }

    var animatableData: ColorPointsAnimatableData {
        get {
            points.animatableData
        }
        set {
            points = ColorPoints(newValue)
            animationUpdateHandler?(points)
        }
    }

    var body: some View {
        Rectangle()
            .colorEffect(
                library.gradient(.boundingRect, .uniforms(uniforms))
            )
    }
}

/// Draws the gradient's drift `framesPerSecond` times a second rather than on every frame.
///
/// The points move too slowly for that to show — about a point at most from one drawing to the
/// next, on a gradient with no edges — while each drawing is a shader pass over the whole screen.
/// Together with the blurs and fades of the lyrics and the queue on top of it, that was more than
/// a frame had time for, and lines changing and panels opening and closing dropped frames. A frame
/// given the same points as the one before draws nothing new. A change of colour is still drawn
/// on every frame.
final class GradientSampler {
    static let framesPerSecond: Double = 20
    /// How much short of the interval still counts, so that a frame landing a hair early isn't
    /// put off to the next one.
    private static let tolerance: CFTimeInterval = 0.004

    private var shown: ColorPoints?
    private var shownAt: CFTimeInterval = 0

    /// The points to draw, now that they're at `latest`.
    func sample(_ latest: ColorPoints, at time: CFTimeInterval = CACurrentMediaTime()) -> ColorPoints {
        if let shown, shown.hasSameColors(as: latest),
           time - shownAt < 1 / Self.framesPerSecond - Self.tolerance {
            return shown
        }
        shown = latest
        shownAt = time
        return latest
    }

    /// Forgets what's been drawn: the next points are drawn whenever they come.
    func reset() {
        shown = nil
    }
}

private extension Shader.Argument {
    static func uniforms(_ param: Uniforms) -> Shader.Argument {
        var copy = param
        return .data(Data(bytes: &copy, count: MemoryLayout<Uniforms>.stride))
    }
}
