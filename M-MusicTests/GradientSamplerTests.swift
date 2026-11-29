import SwiftUI
import Testing
@testable import M_Music

@MainActor
struct GradientSamplerTests {
    private func points(x: CGFloat, color: Color = .red) -> ColorPoints {
        ColorPoints(points: [ColorPoint(position: UnitPoint(x: x, y: 0.5), color: color)])
    }

    @Test func theDriftIsDrawnOnlySoOften() {
        let sampler = GradientSampler()
        #expect(sampler.sample(points(x: 0.1), at: 10).point0.position.x == 0.1)
        // The frames right after, at 60 a second: still what was drawn.
        #expect(sampler.sample(points(x: 0.2), at: 10 + 1.0 / 60).point0.position.x == 0.1)
        #expect(sampler.sample(points(x: 0.3), at: 10 + 2.0 / 60).point0.position.x == 0.1)
        #expect(sampler.sample(points(x: 0.4), at: 10 + 3.0 / 60).point0.position.x == 0.4)
    }

    @Test func aChangeOfColourIsDrawnAtOnce() {
        let sampler = GradientSampler()
        _ = sampler.sample(points(x: 0.1), at: 10)
        #expect(sampler.sample(points(x: 0.2, color: .blue), at: 10.001).point0.color == .blue)
    }

    @Test func afterAResetTheNextPointsAreDrawn() {
        let sampler = GradientSampler()
        _ = sampler.sample(points(x: 0.1), at: 10)
        sampler.reset()
        #expect(sampler.sample(points(x: 0.2), at: 10.001).point0.position.x == 0.2)
    }
}
