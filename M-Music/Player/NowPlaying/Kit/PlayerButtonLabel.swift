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

    var body: some View {
        switch type {
        case .forward:
            SkipArrows(size: size, motion: arrows)
        case .backward:
            SkipArrows(size: size, motion: arrows)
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
