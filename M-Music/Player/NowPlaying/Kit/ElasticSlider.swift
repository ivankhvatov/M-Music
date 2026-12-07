import SwiftUI

/// A track/scrubber that resists and stretches past its ends when dragged beyond range, like
/// Apple Music's playback and volume sliders.
struct ElasticSlider<LeadingContent: View, TrailingContent: View>: View {
    @Binding private var value: Double
    private let range: ClosedRange<Double>
    private let leadingLabel: LeadingContent?
    private let trailingLabel: TrailingContent?
    @Environment(\.elasticSliderConfig) var config
    @State private var lastStoredValue: CGFloat
    @State private var stretchingValue: CGFloat = 0
    @State private var viewSize: CGSize = .zero
    @GestureState private var isActive: Bool = false
    var onValueChanged: ((Double) -> Void)?
    var onActive: ((Bool) -> Void)?

    init(
        value: Binding<Double>,
        in range: ClosedRange<Double>,
        leadingLabel: (() -> LeadingContent)? = nil,
        trailingLabel: (() -> TrailingContent)? = nil,
        onValueChanged: ((Double) -> Void)? = nil,
        onActive: ((Bool) -> Void)? = nil
    ) {
        _value = value
        self.range = range
        lastStoredValue = value.wrappedValue
        self.leadingLabel = leadingLabel?()
        self.trailingLabel = trailingLabel?()
        self.onValueChanged = onValueChanged
        self.onActive = onActive
    }

    var body: some View {
        Group {
            if config.labelLocation == .bottom {
                bottomLabeledTrack
            } else {
                sideLabeledTrack
            }
        }
        .onChange(of: isActive) {
            if !isActive { settle() }
            onActive?(isActive)
        }
        .onChange(of: value) {
            if !isActive {
                lastStoredValue = value
            }
        }
        .animation(.elasticSliderActivity, value: isActive)
        .sensoryFeedback(.increase, trigger: isValueExtreme) {
            config.defaultSensoryFeedback && $1 && (isActive || config.feedbackWhenUntouched)
        }
    }
}

private extension Animation {
    /// The slider growing under a finger, and shrinking and springing back without it.
    static var elasticSliderActivity: Animation { .smooth(duration: 0.3, extraBounce: 0.3) }
}

/// A capsule filled from its leading end for `fraction` of its length.
///
/// One shape, rather than a capsule masked by a rectangle: as the bar shrank the two could move out
/// of step, and the rectangle's straight edge showed inside the rounded end.
private struct CapsuleFill: Shape {
    var fraction: CGFloat

    var animatableData: CGFloat {
        get { fraction }
        set { fraction = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let capsule = Capsule().path(in: rect)
        guard fraction < 1 else { return capsule }
        // From a point before the capsule, so that no edge of the cut lies along its end.
        let cut = CGRect(x: rect.minX - 1, y: rect.minY, width: rect.width * max(fraction, 0) + 1, height: rect.height)
        return capsule.intersection(Path(cut))
    }
}

private struct SizePreferenceKey: PreferenceKey {
    static let defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        value = nextValue()
    }
}

private extension ElasticSlider {
    /// Takes the stretch out of the track and starts the next drag from where this one left off.
    ///
    /// Called by a drag that ends, and again as the slider stops being active: a cancelled drag
    /// (the system takes the touch for itself) never ends, and left the track stretched, with the
    /// next drag starting from where this one had.
    func settle() {
        lastStoredValue = value
        guard stretchingValue != 0 else { return }
        withAnimation(.elasticSliderActivity) { stretchingValue = 0 }
    }

    var isValueExtreme: Bool {
        value == range.lowerBound || value == range.upperBound
    }

    @ViewBuilder
    func styled(_ content: some View) -> some View {
        if config.syncLabelsStyle {
            ZStack {
                content
                    .foregroundStyle(config.maximumTrackColor)
                    .blendMode(config.blendMode)
                content
                    .foregroundStyle(isActive ? config.minimumTrackActiveColor : config.minimumTrackInactiveColor)
            }
            .animation(nil, value: isActive)
            .blendMode(isActive ? .normal : config.blendMode)
            .transformEffect(.identity)
        } else {
            content
        }
    }

    var bottomLabeledTrack: some View {
        VStack(spacing: 0) {
            track
            HStack(spacing: 0) {
                let padding = (isActive ? 0 : config.growth) + config.maxStretch
                styled(leadingLabel)
                    .padding(.leading, padding - leadingStretch)

                Spacer()
                styled(trailingLabel)
                    .padding(.trailing, padding - trailingStretch)
            }
        }
    }

    var sideLabeledTrack: some View {
        HStack(spacing: 0) {
            let padding = (isActive ? 0 : config.growth) + config.maxStretch
            styled(leadingLabel)
                .offset(x: padding - leadingStretch)
            track

            styled(trailingLabel)
                .offset(x: trailingStretch - padding)
        }
    }

    var track: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack {
                Capsule()
                    .fill(config.maximumTrackColor)
                    .blendMode(config.blendMode)

                let fillWidth = max(0, normalized(value)
                    * trackWidth(for: size.width, active: isActive)
                    - leadingStretch
                    + trailingStretch)
                // The capsule's own length, which the stretch adds to.
                let length = trackWidth(for: size.width, active: isActive) + leadingStretch + trailingStretch
                CapsuleFill(fraction: length > 0 ? min(fillWidth / length, 1) : 0)
                    .fill(isActive ? config.minimumTrackActiveColor : config.minimumTrackInactiveColor)
                    .blendMode(isActive ? .normal : config.blendMode)
            }
            .preference(key: SizePreferenceKey.self, value: size)
            .frame(
                height: isActive
                    ? config.activeHeight - abs(normalizedStretchingValue) * config.stretchNarrowing
                    : config.inactiveHeight
            )
            .padding(.horizontal, isActive ? 0 : config.growth)
            .padding(.leading, config.maxStretch - leadingStretch)
            .padding(.trailing, config.maxStretch - trailingStretch)
            .onPreferenceChange(SizePreferenceKey.self) { [$viewSize] value in
                guard viewSize != value else { return }
                $viewSize.wrappedValue = value
            }
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .updating($isActive) { _, out, _ in
                        out = true
                    }
                    .onChanged { value in
                        let progress = (value.translation.width / trackWidth(for: size.width, active: true))
                            * range.distance
                            + lastStoredValue
                        self.value = Double(progress).clamped(to: range)
                        if progress < range.lowerBound {
                            stretchingValue = normalized(progress - range.lowerBound)
                        }
                        if progress > range.upperBound {
                            stretchingValue = normalized(progress - range.upperBound)
                        }
                        onValueChanged?(self.value)
                    }
                    .onEnded { _ in
                        settle()
                    }
            )
        }
        .frame(
            height: max(0, isActive
                ? config.activeHeight - abs(normalizedStretchingValue) * config.stretchNarrowing
                : config.inactiveHeight)
        )
    }

    var normalizedStretchingValue: CGFloat {
        guard config.maxStretch != 0 else { return 0 }
        let trackWidth = activeTrackWidth
        guard trackWidth != 0, viewSize.width > config.maxStretch * 2 else { return 0 }
        let max = config.maxStretch / trackWidth / config.pushStretchRatio
        return stretchingValue.clamped(to: -max ... max) / max
    }

    var leadingStretch: CGFloat {
        let value = normalizedStretchingValue
        let stretch = abs(value) * config.maxStretch
        return value < 0 ? stretch : -stretch * config.pullStretchRatio
    }

    var trailingStretch: CGFloat {
        let value = normalizedStretchingValue
        let stretch = abs(value) * config.maxStretch
        return stretchingValue > 0 ? stretch : -stretch * config.pullStretchRatio
    }

    func normalized(_ value: CGFloat) -> CGFloat {
        (value - range.lowerBound) / range.distance
    }

    var activeTrackWidth: CGFloat {
        trackWidth(for: viewSize.width, active: true)
    }

    func trackWidth(for viewWidth: CGFloat, active: Bool) -> CGFloat {
        max(0, viewWidth - config.maxStretch * 2 - (active ? 0 : config.growth * 2))
    }
}

extension ElasticSlider where LeadingContent == EmptyView {
    init(
        value: Binding<Double>,
        in range: ClosedRange<Double>,
        trailingLabel: (() -> TrailingContent)? = nil,
        onValueChanged: ((Double) -> Void)? = nil,
        onActive: ((Bool) -> Void)? = nil
    ) {
        _value = value
        self.range = range
        lastStoredValue = value.wrappedValue
        leadingLabel = nil
        self.trailingLabel = trailingLabel?()
        self.onValueChanged = onValueChanged
        self.onActive = onActive
    }
}

extension ElasticSlider where LeadingContent == EmptyView, TrailingContent == EmptyView {
    init(
        value: Binding<Double>,
        in range: ClosedRange<Double>,
        onValueChanged: ((Double) -> Void)? = nil,
        onActive: ((Bool) -> Void)? = nil
    ) {
        _value = value
        self.range = range
        lastStoredValue = value.wrappedValue
        leadingLabel = nil
        trailingLabel = nil
        self.onValueChanged = onValueChanged
        self.onActive = onActive
    }
}

struct ElasticSliderConfig {
    enum LabelLocation {
        case bottom
        case side
    }

    let labelLocation: LabelLocation
    let activeHeight: CGFloat
    let inactiveHeight: CGFloat
    let growth: CGFloat
    let stretchNarrowing: CGFloat
    let maxStretch: CGFloat
    let pushStretchRatio: CGFloat
    let pullStretchRatio: CGFloat
    let minimumTrackActiveColor: Color
    let minimumTrackInactiveColor: Color
    let maximumTrackColor: Color
    let blendMode: BlendMode
    let syncLabelsStyle: Bool
    let defaultSensoryFeedback: Bool
    /// Whether, with `defaultSensoryFeedback`, reaching an end of the range is felt with no finger
    /// on the slider too: when its value is set from outside.
    var feedbackWhenUntouched = true

    init(
        labelLocation: ElasticSliderConfig.LabelLocation = .side,
        activeHeight: CGFloat = 17,
        inactiveHeight: CGFloat = 7,
        growth: CGFloat = 9,
        stretchNarrowing: CGFloat = 4,
        maxStretch: CGFloat = 9,
        pushStretchRatio: CGFloat = 0.2,
        pullStretchRatio: CGFloat = 0.5,
        minimumTrackActiveColor: Color = .init(UIColor.tintColor),
        minimumTrackInactiveColor: Color = .init(UIColor.systemGray3),
        maximumTrackColor: Color = .init(UIColor.systemGray6),
        blendMode: BlendMode = .normal,
        syncLabelsStyle: Bool = false,
        defaultSensoryFeedback: Bool = true
    ) {
        self.labelLocation = labelLocation
        self.activeHeight = activeHeight
        self.inactiveHeight = inactiveHeight
        self.growth = growth
        self.stretchNarrowing = stretchNarrowing
        self.maxStretch = maxStretch
        self.pushStretchRatio = pushStretchRatio
        self.pullStretchRatio = pullStretchRatio
        self.minimumTrackActiveColor = minimumTrackActiveColor
        self.minimumTrackInactiveColor = minimumTrackInactiveColor
        self.maximumTrackColor = maximumTrackColor
        self.blendMode = blendMode
        self.syncLabelsStyle = syncLabelsStyle
        self.defaultSensoryFeedback = defaultSensoryFeedback
    }
}

extension View {
    func sliderStyle(_ config: ElasticSliderConfig) -> some View {
        environment(\.elasticSliderConfig, config)
    }
}

extension EnvironmentValues {
    @Entry var elasticSliderConfig = ElasticSliderConfig()
}
