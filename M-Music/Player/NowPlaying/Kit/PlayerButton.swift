import SwiftUI

/// A circular playback control button that scales down and shows a translucent backing circle
/// while pressed, matching Apple Music's transport buttons.
struct PlayerButton<Content: View>: View {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.playerButtonConfig) var config
    @Environment(\.playerButtonSymbolTransitions) private var symbolTransitions
    @State private var showCircle = false
    @State private var pressed = false
    /// Puts the highlight out a moment after a press ends. A press that comes sooner calls it off:
    /// left to run, it took the highlight from under the finger during quick taps.
    @State private var highlightFade: Task<Void, Never>?
    private let activity = AppActivity.shared
    private let onEnded: (() -> Void)?
    private let label: Content?

    init(label: (() -> Content)? = nil, onEnded: (() -> Void)? = nil) {
        self.label = label?()
        self.onEnded = onEnded
    }

    var body: some View {
        content
            // Built afresh each time the app comes back, and not just re-evaluated: an animation that
            // was running when the app left the screen — the press shrinking back, the highlight
            // fading, the symbol swapping, the skip glyph morphing — isn't always finished or
            // replayed on the way back, and the button is left standing in the middle of it. Its
            // state is already at rest then (`pressed` false, the symbol the final one), so nothing
            // changes to make SwiftUI draw it again, and it stays like that until the next press.
            // A new identity starts every layer at its resting value, whatever was left over — and
            // drops a symbol swap made in the background, which would otherwise play on the way back.
            .id(activity.foregroundCount)
            .onChange(of: activity.foregroundCount) {
                // The press state goes too, with no animation: a press the system cancelled by
                // taking the app away never reaches `onEnded`.
                var instant = Transaction()
                instant.disablesAnimations = true
                withTransaction(instant) {
                    pressed = false
                    showCircle = false
                }
            }
    }

    private var content: some View {
        label
            .scaleEffect(pressed ? 0.9 : 1)
            .frame(width: config.size, height: config.size)
            .foregroundStyle(color)
            .environment(\.playerButtonForeground, color)
            .background {
                // A separate, smaller circle rather than filling the whole `config.size` frame
                // (which is also the tap target) — that let the highlight read as oversized next
                // to the icon it's behind.
                Circle()
                    .fill(showCircle ? config.tint : .clear)
                    .frame(width: config.size * config.circleScale, height: config.size * config.circleScale)
            }
            .scaleEffect(pressed ? 0.85 : 1)
            .contentShape(.circle)
            .onPressGesture(
                interval: config.updateInterval,
                onPressed: {
                    guard isEnabled else { return }
                    highlightFade?.cancel()
                    withAnimation(.playerButtonPress) {
                        showCircle = true
                        pressed = true
                    }
                },
                onEnded: {
                    guard isEnabled else { return }
                    highlightFade?.cancel()
                    highlightFade = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(150))
                        guard !Task.isCancelled else { return }
                        withAnimation(.playerButtonPress) { showCircle = false }
                    }
                    withAnimation(.playerButtonPress) { pressed = false }
                    onEnded?()
                }
            )
            .contentTransition(symbolTransitions ? .symbolEffect(.replace, options: .speed(1.3)) : .identity)
    }
}

private extension Animation {
    /// A button going down and coming back up, and its highlight: quicker than the default spring.
    static var playerButtonPress: Animation { .spring(duration: 0.4, bounce: 0) }
}

private extension PlayerButton {
    var color: Color {
        isEnabled ? (showCircle ? config.pressedColor : config.labelColor) : config.disabledColor
    }
}

extension View {
    func playerButtonStyle(_ config: PlayerButtonConfig) -> some View {
        environment(\.playerButtonConfig, config)
    }
}

extension EnvironmentValues {
    @Entry var playerButtonConfig = PlayerButtonConfig()
    /// The colour of a button's label as it is now, for one that doesn't take it from the
    /// foreground style: `SkipArrows`, which isn't drawn by SwiftUI.
    @Entry var playerButtonForeground = Color.primary
    /// Whether a symbol change (play <-> pause) animates with the replace transition. That
    /// transition is played by the render layer, so for a button that's currently hidden (the
    /// expanded chrome while collapsed, the mini player while expanded) it would be held back until
    /// the button next appears, and then play in front of the user — a stale symbol first, then the
    /// swap. Hidden buttons switch this off so they change instantly and are already right.
    @Entry var playerButtonSymbolTransitions = true
}

struct PlayerButtonConfig {
    let updateInterval: TimeInterval
    let size: CGFloat
    /// The pressed-state highlight circle's diameter, as a fraction of `size` (the tap target
    /// itself is unaffected).
    let circleScale: CGFloat
    let labelColor: Color
    let tint: Color
    let pressedColor: Color
    let disabledColor: Color

    init(
        updateInterval: TimeInterval = 0.1,
        size: CGFloat = 68,
        circleScale: CGFloat = 0.7,
        labelColor: Color = .init(UIColor.label),
        tint: Color = .init(UIColor.tintColor),
        pressedColor: Color = .init(UIColor.secondaryLabel),
        disabledColor: Color = .init(UIColor.tertiaryLabel)
    ) {
        self.updateInterval = updateInterval
        self.size = size
        self.circleScale = circleScale
        self.labelColor = labelColor
        self.tint = tint
        self.pressedColor = pressedColor
        self.disabledColor = disabledColor
    }
}
