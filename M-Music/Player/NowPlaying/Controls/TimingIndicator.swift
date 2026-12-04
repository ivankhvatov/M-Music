import SwiftUI

/// The scrubber row: elapsed/remaining time labels around an `ElasticSlider` bound to real
/// playback position, seeking on release.
///
/// While the song plays, Core Animation moves the bar's fill on (`GlidingFill`), and a
/// `TimelineView` draws the labels `framesPerSecond` times a second, each time from where the player
/// says the song is (`PlayerManager.livePosition`), which the fill is held to as well. It only runs
/// on while the song is really advancing: carried forward on the clock from when playing was asked
/// for, it drifted ahead of the song, and was pulled back at pauses and after skips.
struct TimingIndicator: View {
    /// Often enough for the times to turn over when they should, and to catch a bar that's off.
    private static let framesPerSecond: Double = 10

    private let player = PlayerManager.shared
    /// Its changes — a pause or a seek landing, a new song — draw the bar when no frames do.
    @ObservedObject private var playback = PlaybackProgress.shared
    /// The finger's position, while the bar is dragged.
    @State private var progress: Double = 0
    @State private var isDragging = false
    /// Whether the song is advancing (see `PlayerManager.isAdvancingPublisher`).
    @State private var advancing = false
    /// Observed for one thing: the player being on screen.
    private let presentation = PlayerPresentation.shared
    @AppStorage(SkipHapticsSettings.Keys.isEnabled) private var skipHaptics = true

    /// The haptic felt on skipping a song is the bar's own, for reaching an end of its range, as
    /// the position jumps back to the start. Under the finger it's felt whatever the setting.
    private var sliderConfig: ElasticSliderConfig {
        var config = ElasticSliderConfig.playbackProgress
        config.feedbackWhenUntouched = skipHaptics
        return config
    }

    private var range: ClosedRange<Double> { 0 ... max(playback.duration, 1) }

    /// There's something to see move: the song advancing, with the player on screen, and no finger
    /// on the bar. The player's own animations don't come into it — held until one was over, the
    /// bar stood still and then jumped to where the song had got to.
    private var isMoving: Bool { advancing && !presentation.accessoryVisible && !isDragging }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / Self.framesPerSecond, paused: !isMoving)) { _ in
            // Asked for once per frame, so the bar and the labels agree.
            let position = isDragging ? progress : player.livePosition
            ElasticSlider(
                value: Binding(get: { position }, set: { progress = $0 }),
                in: range,
                // A second of the song a second, once there's a length to measure it against.
                rate: isMoving && playback.duration > 0 ? 1 : 0,
                leadingLabel: { TimeLabel(seconds: position).equatable() },
                trailingLabel: { TimeLabel(seconds: position - range.upperBound).equatable() },
                onActive: { active in
                    isDragging = active
                    if !active {
                        player.seek(to: progress)
                    }
                }
            )
        }
        .sliderStyle(sliderConfig)
        .frame(height: 60)
        .transformEffect(.identity)
        .onReceive(player.isAdvancingPublisher) { advancing = $0 }
    }
}

/// A time as `m:ss` (negative for the time left). Equatable on the whole second it shows, so that
/// drawing it on every frame only formats it — which isn't cheap — when it changes.
private struct TimeLabel: View, Equatable {
    let seconds: Double

    var body: some View {
        Text(seconds.asTimeString)
            .font(.caption2.monospacedDigit())
            .padding(.top, 11)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        Int(lhs.seconds.rounded(.towardZero)) == Int(rhs.seconds.rounded(.towardZero))
    }
}

extension ElasticSliderConfig {
    static var playbackProgress: Self {
        Self(
            labelLocation: .bottom,
            maxStretch: 0,
            minimumTrackActiveColor: .white,
            minimumTrackInactiveColor: .white,
            maximumTrackColor: .white.opacity(0.3),
            blendMode: .normal,
            syncLabelsStyle: true
        )
    }
}

private extension BinaryFloatingPoint {
    var asTimeString: String {
        TimeFormatter.shared.string(from: TimeInterval(self)) ?? ""
    }
}

/// One shared formatter: it runs for both labels on every scrubber update, and allocating and
/// configuring a `DateComponentsFormatter` each time costs far more than formatting.
private enum TimeFormatter {
    static let shared: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.minute, .second]
        formatter.unitsStyle = .positional
        formatter.zeroFormattingBehavior = .pad
        return formatter
    }()
}
