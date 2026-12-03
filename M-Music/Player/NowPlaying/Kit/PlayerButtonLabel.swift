import SwiftUI

enum PlayerButtonType {
    case play
    case pause
    case backward
    case forward
}

/// Restarts an `AnimatedForwardLabel`'s morph animation. Alternates between two cases (rather
/// than a single toggled bool) so a rapid double-tap always triggers a fresh `onChange`, even if
/// it would otherwise land back on the same value.
enum PlayerButtonTrigger: Equatable {
    case one(bouncing: Bool)
    case another(bouncing: Bool)

    mutating func toggle(bouncing: Bool) {
        switch self {
        case .one: self = .another(bouncing: bouncing)
        case .another: self = .one(bouncing: bouncing)
        }
    }
}

struct PlayerButtonLabel: View {
    let type: PlayerButtonType
    let size: CGFloat
    var animationTrigger: PlayerButtonTrigger

    init(type: PlayerButtonType, size: CGFloat, animationTrigger: PlayerButtonTrigger? = nil) {
        self.type = type
        self.size = size
        self.animationTrigger = animationTrigger ?? .one(bouncing: false)
    }

    var body: some View {
        switch type {
        case .forward:
            AnimatedForwardLabel(size: size, trigger: animationTrigger)
        case .backward:
            AnimatedForwardLabel(size: size, trigger: animationTrigger)
                .scaleEffect(x: -1)
        default:
            Image(systemName: type.systemImageName)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
        }
    }
}

private extension PlayerButtonType {
    var systemImageName: String {
        switch self {
        case .play: "play.fill"
        case .pause: "pause.fill"
        case .backward: "backward.fill"
        case .forward: "forward.fill"
        }
    }
}

/// A forward/back "double triangle" glyph that morphs its two triangles into one as it bounces,
/// like Apple Music's skip buttons.
struct AnimatedForwardLabel: View {
    let size: CGFloat
    var trigger: PlayerButtonTrigger
    var animationDuration: Double = 0.22
    /// How many morphs have been asked for: a whole number at rest. The glyph is drawn at the
    /// fraction, and a finished morph looks just like one not yet begun — so a tap in the middle
    /// of a morph adds the next one onto it, and the triangles carry on forward.
    @State private var morphs: Double = 0
    @State private var bouncing: Bool = false

    var body: some View {
        ForwardLabelAnimationWrapper(size: size, linear: !bouncing, morphs: morphs)
            .onChange(of: trigger) {
                switch trigger {
                case let .one(bouncing): self.bouncing = bouncing
                case let .another(bouncing): self.bouncing = bouncing
                }
                withAnimation(.linear(duration: animationDuration)) {
                    morphs += 1
                }
            }
    }
}

private struct ForwardLabel: View {
    let size: CGFloat
    var linear: Bool = false
    var progress: Double
    let sideFraction = 0.3

    /// Three triangles in a row: one growing in, one moving along and one shrinking away. Each is
    /// laid out once, at full size, and from then on only scaled and moved: laid out at their new
    /// sizes on every frame, they were measured and drawn afresh all through the morph.
    var body: some View {
        ZStack {
            triangle(width: leftWidth, at: leftOffset)
                .opacity(progress)
            triangle(width: size / 2, at: leftOffset + leftWidth)
            triangle(width: rightWidth, at: leftOffset + leftWidth + size / 2)
                .opacity(1 - progress)
        }
        .frame(width: width, height: size)
    }

    var side: CGFloat { size * sideFraction }
    var width: CGFloat { size + side * 2 }

    var leftOffset: CGFloat {
        min(sideFraction, progress) * size
            + (1 - leftGrowthProgress) * side
            + rightProtrusionProgress * side
    }

    var rightOffset: CGFloat {
        max(0, sideFraction - progress) * size + rightShrinkProgress * side
    }

    var rightWidth: CGFloat {
        lerp(0, size / 2, 1 - scaleProgress)
    }

    /// What the rest of the row leaves the triangle growing in.
    var leftWidth: CGFloat {
        width - leftOffset - size / 2 - rightWidth - rightOffset
    }

    var scaleProgress: Double {
        max(0, (progress - sideFraction) / (1.0 - sideFraction))
    }

    var leftGrowthProgress: Double {
        let progress = min(1, progress / sideFraction)
        return linear ? progress : sqrt(progress)
    }

    var linearRightShrinkProgress: Double {
        max(0, scaleProgress - (1 - sideFraction * 2)) / sideFraction / 2
    }

    var rightShrinkProgress: Double {
        linear ? linearRightShrinkProgress : linearRightShrinkProgress * linearRightShrinkProgress
    }

    var rightProtrusionProgress: Double {
        linearRightShrinkProgress - rightShrinkProgress
    }

    /// A triangle `triangleWidth` wide, with its left edge `x` in from the row's.
    private func triangle(width triangleWidth: CGFloat, at x: CGFloat) -> some View {
        Image(systemName: "play.fill")
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: size / 2)
            // Never quite nothing, which has no transform to be drawn with.
            .scaleEffect(max(triangleWidth / (size / 2), 0.001))
            .offset(x: x + triangleWidth / 2 - width / 2)
    }
}

private struct ForwardLabelAnimationWrapper: View, Animatable {
    let size: CGFloat
    let linear: Bool
    var morphs: Double

    var animatableData: Double {
        get { morphs }
        set { morphs = newValue }
    }

    var body: some View {
        ForwardLabel(size: size, linear: linear, progress: morphs - morphs.rounded(.down))
    }
}
