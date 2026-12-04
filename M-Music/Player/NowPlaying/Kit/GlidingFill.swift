import SwiftUI
import UIKit

/// The filled part of a slider's track, filling on by itself between one word of where it is and
/// the next — see `ElasticSlider`'s `rate`.
///
/// Drawn by Core Animation, whose render server moves it on while the main thread is busy. Drawn by
/// SwiftUI it moved only when the main thread drew it: often enough to look smooth, that weighed on
/// the player's animations, and any less often, it went in steps.
struct GlidingFill: UIViewRepresentable {
    /// How much of the width is filled now, from 0 to 1.
    let fraction: Double
    /// How much more of the width fills in a second: none while it stands still.
    let speed: Double
    let color: Color
    /// When this was said. It makes each word news, one saying the same as the last included, as
    /// when the position stops moving: the bar has to hear of that, to be held back.
    private let said = CACurrentMediaTime()

    func makeUIView(context: Context) -> GlidingFillView {
        GlidingFillView()
    }

    func updateUIView(_ view: GlidingFillView, context: Context) {
        view.color = UIColor(cgColor: color.resolve(in: context.environment).cgColor)
        view.show(fraction: fraction, speed: speed)
    }
}

final class GlidingFillView: UIView {
    /// How far, in points, the bar may be from where it's said to be and be left as it is.
    private static let slack: CGFloat = 0.5
    /// A moving bar this far out, in points, or further has jumped — a seek, another song — and is
    /// put there at once. Nearer, it makes the difference up as it goes.
    private static let jump: CGFloat = 4
    private static let catchUp: CFTimeInterval = 0.5
    private static let animation = "glide"
    private static let correction = "catchUp"

    private let bar = CALayer()
    /// The last word on where the bar is: filled to `fraction` at the time `since`, and filling on
    /// from there at `speed`.
    private var fraction: Double = 0
    private var speed: Double = 0
    private var since: CFTimeInterval = 0
    /// Where the bar was left standing: `fraction`, or just beside it.
    private var standing: Double = 0
    /// The size last drawn for.
    private var laidOut: CGSize = .zero

    var color: UIColor? {
        didSet {
            guard color != oldValue else { return }
            withoutActions { bar.backgroundColor = color?.cgColor }
        }
    }

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        bar.anchorPoint = .zero
        // Or its end would move a whole pixel at a time.
        bar.allowsEdgeAntialiasing = true
        layer.addSublayer(bar)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOut else { return }
        laidOut = bounds.size
        redraw()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { redraw() }
    }

    func show(fraction new: Double, speed newSpeed: Double) {
        let new = min(max(new, 0), 1)
        let now = CACurrentMediaTime()
        let width = bounds.width
        let drawn = drawnFraction
        if newSpeed > 0 {
            // On its way as it should be. (Its animation is gone after a spell in the background.)
            let expected = fraction + speed * (now - since)
            if newSpeed == speed, abs(new - expected) * width <= Self.slack,
               new >= 1 || bar.animation(forKey: Self.animation) != nil {
                return rest(at: new)
            }
            let isNear = speed > 0 && abs(new - drawn) * width < Self.jump
            (fraction, speed, since) = (new, newSpeed, now)
            glide(from: isNear ? drawn : new, at: now)
        } else {
            guard speed > 0 || new != fraction else { return }
            // Stopping, it stays where it's got to, if that's about where it stopped: word of that
            // comes a moment late, and the bar would otherwise be seen to go back.
            let stays = speed > 0 && abs(new - drawn) * width <= Self.slack * 2
            (fraction, speed, since) = (new, 0, now)
            stand(at: stays ? drawn : new)
        }
    }

    /// How much of the width is filled on screen.
    private var drawnFraction: Double {
        guard bounds.width > 0 else { return fraction }
        return Double((bar.presentation() ?? bar).bounds.width / bounds.width)
    }

    /// Draws the bar afresh, as when its size has changed.
    private func redraw() {
        guard speed > 0 else { return stand(at: standing) }
        let now = CACurrentMediaTime()
        glide(from: min(1, fraction + speed * (now - since)), at: now)
    }

    private func stand(at place: Double) {
        standing = place
        withoutActions {
            bar.removeAnimation(forKey: Self.animation)
            bar.removeAnimation(forKey: Self.correction)
            rest(at: place)
        }
    }

    /// Sets how far the bar is filled with no animation moving it — as it shows if one is taken
    /// away, which they all are when the app goes into the background.
    private func rest(at place: Double) {
        withoutActions {
            bar.bounds.size = CGSize(width: bounds.width * place, height: bounds.height)
        }
    }

    /// Sets the bar off for the end of the track along the course it's been told of, from `place`:
    /// if that's to one side of the course, it joins it within `catchUp`.
    private func glide(from place: Double, at now: CFTimeInterval) {
        let width = bounds.width
        let expected = fraction + speed * (now - since)
        // How long until the end, going by the last word.
        let left = (1 - expected) / speed
        // Not laid out yet: it's drawn once it is.
        guard width > 0 else { return }
        guard left > 0 else { return stand(at: 1) }
        let glide = movement(by: width * expected, to: width, over: left, from: now)
        // The difference from the course is a second movement on top of that one, dying away.
        // (As one movement with a bend in it, the bar was held up for a moment at the bend.)
        let aside = width * (place - expected)
        withoutActions {
            rest(at: expected)
            bar.add(glide, forKey: Self.animation)
            if aside == 0 {
                bar.removeAnimation(forKey: Self.correction)
            } else {
                let correction = movement(by: aside, to: 0, over: Self.catchUp, from: now)
                correction.isAdditive = true
                bar.add(correction, forKey: Self.correction)
            }
        }
    }

    private func movement(
        by start: CGFloat, to end: CGFloat, over duration: CFTimeInterval, from now: CFTimeInterval
    ) -> CABasicAnimation {
        let movement = CABasicAnimation(keyPath: "bounds.size.width")
        movement.fromValue = start
        movement.toValue = end
        movement.duration = duration
        movement.beginTime = bar.convertTime(now, from: nil)
        movement.fillMode = .backwards
        // A song's bar creeps: this is smooth, and spares a faster screen drawing it more often.
        movement.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 60, preferred: 30)
        return movement
    }

    private func withoutActions(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }
}
