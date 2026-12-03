/// Tells a run of skips from skips by themselves, and how long a run is waited on for another press.
///
/// What each skip costs the screen most is putting its song into the audio player, so in a run that
/// waits until the presses stop. A run is any pace of pressing through songs, not only a fast one:
/// told apart at a third of a second, presses half a second apart each paid in full.
struct SkipPace {
    /// Skips closer together than this are one run.
    static let runGap: Duration = .milliseconds(700)
    private static let waits: ClosedRange<Duration> = .milliseconds(350) ... .milliseconds(750)

    private var last: ContinuousClock.Instant?

    /// Notes a skip made at `now`. `nil` for one by itself, to be seen to at once. For one that
    /// follows another closely: how long to wait for the next before taking the run to be over —
    /// somewhat longer than the gap before this press, so that a steady pace isn't taken to have
    /// stopped between two of them.
    mutating func note(at now: ContinuousClock.Instant = .now) -> Duration? {
        defer { last = now }
        guard let last else { return nil }
        let gap = now - last
        guard gap < Self.runGap else { return nil }
        return min(max(gap * 13 / 10, Self.waits.lowerBound), Self.waits.upperBound)
    }
}
