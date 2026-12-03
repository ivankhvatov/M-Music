import SwiftUI

enum PlayerButtonType {
    case play
    case pause
    case backward
    case forward
}

struct PlayerButtonLabel: View {
    let type: PlayerButtonType
    let size: CGFloat
    /// What sets a skip button's arrows moving.
    var arrows: SkipArrowsMotion?
    /// What swaps the play button's symbol.
    var playPause: PlayPauseMotion?

    var body: some View {
        switch type {
        case .forward:
            SkipArrows(size: size, motion: arrows)
        case .backward:
            SkipArrows(size: size, motion: arrows)
                .scaleEffect(x: -1)
        case .play, .pause:
            // The symbol says what a tap does: pause, while the player is playing.
            PlayPauseGlyph(isPlaying: type == .pause, size: size, motion: playPause)
        }
    }
}
