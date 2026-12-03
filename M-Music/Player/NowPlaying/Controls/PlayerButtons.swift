import SwiftUI

/// The big back/play-pause/forward transport row.
struct PlayerButtons: View {
    @ObservedObject private var player = PlayerManager.shared
    let spacing: CGFloat
    let imageSize: CGFloat = 36
    @State private var backwardArrows = SkipArrowsMotion()
    @State private var forwardArrows = SkipArrowsMotion()
    @State private var playPause = PlayPauseMotion()

    var body: some View {
        HStack(spacing: spacing) {
            PlayerButton(
                label: {
                    PlayerButtonLabel(type: .backward, size: imageSize, arrows: backwardArrows)
                },
                onEnded: {
                    // First: they're on their way while the skip holds up the main thread.
                    backwardArrows.play()
                    player.previous()
                }
            )
            .disabled(player.isRadio)
            .opacity(player.isRadio ? 0.3 : 1)

            PlayerButton(
                label: { playPauseLabel },
                onEnded: pressPlayPause
            )

            PlayerButton(
                label: {
                    PlayerButtonLabel(type: .forward, size: imageSize, arrows: forwardArrows)
                },
                onEnded: {
                    forwardArrows.play()
                    player.next()
                }
            )
            .disabled(player.isRadio)
            .opacity(player.isRadio ? 0.3 : 1)
        }
        .playerButtonStyle(.expandedPlayer)
    }

    private func pressPlayPause() {
        player.togglePlayPause(showing: { playing in
            ArtworkMotion.shared.show(playing: playing)
            // Last: it sends both off to be drawn.
            playPause.show(playing: playing)
        })
    }

    @ViewBuilder
    private var playPauseLabel: some View {
        if player.isBuffering {
            ProgressView()
        } else {
            PlayerButtonLabel(type: player.isPlaying ? .pause : .play, size: imageSize, playPause: playPause)
        }
    }
}

extension PlayerButtonConfig {
    static var expandedPlayer: Self {
        Self(
            circleScale: 0.85,
            labelColor: .white,
            tint: Color.white.opacity(0.3),
            pressedColor: .white
        )
    }
}
