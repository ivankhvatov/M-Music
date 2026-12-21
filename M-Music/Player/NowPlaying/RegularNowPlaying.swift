import SwiftUI
import UIKit

/// What the expanded player shows in place of its big artwork — set by the bottom row's toggles.
/// Only one at a time: the queue and the lyrics are mutually exclusive.
enum PlayerPanel: Equatable {
    /// Neither: the big artwork.
    case artwork
    /// The up-next list.
    case queue
    /// The song's lyrics.
    case lyrics
}

/// The full-screen expanded Now Playing layout's chrome — drag grip and playback controls — with
/// an invisible placeholder reserving the artwork's spot. Kept separate from the artwork itself
/// (see `RegularArtwork`) so `ExpandableNowPlaying` can swap the two independently: nesting a
/// `matchedGeometryEffect` view inside a `.transition()`-ed parent breaks that parent's own
/// removal animation (it cuts short instead of animating), which is what made this chrome vanish
/// instantly on collapse instead of fading out with the rest of the shrink.
struct RegularChrome: View {
    var size: CGSize
    var colors: [Color]
    var onCollapse: () -> Void
    var marqueesActive = true
    var marqueeRestartToken = 0
    /// What is showing instead of the big artwork, if anything — see `lowerRegion`.
    @Binding var panel: PlayerPanel
    /// The room a panel has once it's showing — see `lowerRegion`. 0 until first measured.
    @State private var panelHeight: CGFloat = 0
    /// Whether the queue list is mounted while hidden. It's mounted shortly after the player first
    /// appears, rather than when the queue is first toggled on, so building its rows doesn't
    /// stall the start of that animation.
    @State private var mountsQueueList = false
    /// Whether the (mounted) queue list is held at zero height. Once the queue has been shown,
    /// the list would otherwise stay at its full height — masked, transparent, and moved every
    /// frame of every expand/collapse — for as long as the player lives, which is what made
    /// those animations stutter from then on. Hidden at rest it's parked, exactly as it was
    /// before the queue was ever opened, and only sized up as the queue is turned on.
    @State private var parksQueueList = true
    /// Whether the lyrics view is mounted. Unlike the queue list it isn't built ahead of time —
    /// it needs the song's lyrics, which are fetched when it appears — but it's mounted, hidden,
    /// just before the lyrics are turned on (see `panelBinding`), and removed again once they've
    /// left, so it isn't carried through every expand and collapse.
    @State private var mountsLyrics = false
    /// While one panel is replaced by the other (see `panelBinding`): the panel that's being
    /// switched to, which the buttons already show as on, and whether the panel content is faded
    /// out for the swap.
    @State private var pendingPanel: PlayerPanel?
    @State private var hidesPanel = false
    @State private var swapTask: Task<Void, Never>?
    @State private var releaseTask: Task<Void, Never>?

    /// With a panel showing, the artwork is small and beside the title instead of above it.
    private var isCompact: Bool { panel != .artwork }

    var body: some View {
        VStack(spacing: RegularNowPlayingLayout.Const.stackSpacing) {
            grip
            Color.clear
                .frame(height: RegularNowPlayingLayout.artworkHeight(for: size, compact: isCompact))
                .padding(.top, RegularNowPlayingLayout.artworkTopPadding(for: size, compact: isCompact))
                .padding(.bottom, RegularNowPlayingLayout.artworkBottomPadding(for: size, compact: isCompact))
                .padding(.horizontal, RegularNowPlayingLayout.Const.horizontalPadding)
            lowerRegion
        }
        .padding(.top, NowPlayingLayout.safeAreaInsets.top)
        .padding(.bottom, NowPlayingLayout.safeAreaInsets.bottom)
        .task(id: marqueesActive) {
            guard marqueesActive, !mountsQueueList else { return }
            try? await Task.sleep(for: .milliseconds(800))
            mountsQueueList = true
        }
        // Parks the queue list, and unmounts the lyrics, once they've finished leaving.
        .onChange(of: panel) { scheduleRelease() }
        // Parked, the list isn't kept up with the player; unparked, it catches up.
        .onChange(of: parksQueueList, initial: true) { PlayerQueueState.shared.isListShown = !parksQueueList }
        // From the tap: what's shown changes then, though a panel that has to be built first
        // starts to move a moment later.
        .onChange(of: pendingPanel ?? panel) {
            PlayerPresentation.shared.contentMoves(for: Animation.playerQueueAnimationDuration + 0.2)
        }
    }

    /// Parks the queue list and unmounts the lyrics, whichever isn't what's showing, once they've
    /// finished leaving. Held off by any new request for a panel (see `panelBinding`), and decided
    /// by the panel being asked for, not only the one showing: a request that came in while this
    /// was waiting has already got its panel ready — mounted, or unparked — and parking it again
    /// from under that request left the queue as just its buttons, with no list.
    private func scheduleRelease() {
        releaseTask?.cancel()
        guard (panel != .queue && !parksQueueList) || (panel != .lyrics && mountsLyrics) else { return }
        releaseTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(Animation.playerQueueAnimationDuration + 0.15))
            guard !Task.isCancelled else { return }
            let target = pendingPanel ?? panel
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                if target != .queue { parksQueueList = true }
                if target != .lyrics { mountsLyrics = false }
            }
        }
    }

    /// Everything below the artwork placeholder, top to bottom: the title/artist, the queue list or
    /// lyrics, the scrubber, then the button rows.
    ///
    /// The same views are laid out in all modes, with different numbers, so toggling a panel
    /// animates as a move rather than a swap. Without a panel the title sits at its natural
    /// height, the panel has none, and the button rows spread through the space that's left. With
    /// one, the title is pulled up (by a negative bottom padding that cancels the space it took,
    /// plus an offset in `PlayerTrackTitle`) onto the artwork's row beside it, the panel takes all
    /// the room the button rows don't need, and those shrink to their natural height. Going from
    /// the queue to the lyrics (or back) leaves all that as it is and just swaps what's in the
    /// panel: the one leaving moves down and fades while the one arriving moves up and fades in.
    private var lowerRegion: some View {
        // The reader takes exactly the room left under the artwork, its content pinned to the top.
        GeometryReader { _ in
            VStack(spacing: 0) {
                PlayerTrackTitle(
                    isCompact: isCompact,
                    width: size.width,
                    marqueesActive: marqueesActive,
                    marqueeRestartToken: marqueeRestartToken
                )
                .padding(.bottom, isCompact ? -RegularNowPlayingLayout.queueTitleRise : RegularNowPlayingLayout.titleBottomPadding(for: size))
                // Pinned to the top of this frame, which is itself pinned to the title's bottom
                // edge: the panel is carried up (and back down) rigidly with the title, at exactly
                // its speed, rising out from behind the scrubber below — whose top edge the clip
                // below cuts it off at — rather than being revealed in place by the artwork
                // shrinking away above it. (A move transition instead measured its distance
                // against the frame's own, still-growing height, so it lagged the title.)
                //
                // The panel is always its final height (`panelHeight`) and merely overflows
                // this frame while it's still growing, so the scroll view is never resized —
                // relaying out a UIKit scroll view and its rows every frame is what made the
                // toggle stutter.
                ZStack(alignment: .top) {
                    if mountsQueueList || panel == .queue {
                        PlatformHosted(content: PlayerQueueList())
                            .frame(
                                maxWidth: .infinity,
                                minHeight: listHeight,
                                maxHeight: listHeight,
                                alignment: .top
                            )
                            // The panel takes its size at once; only its place and fade move. The
                            // size was otherwise animated along with the button lighting up, and
                            // the list resized and laid out again on every frame of its way in.
                            .transaction { $0.animation = nil }
                            .geometryGroup()
                            .panelPlacement(isShowing: panel == .queue, isFadedOut: hidesPanel)
                    }
                    if mountsLyrics || panel == .lyrics {
                        PlayerLyricsView(width: size.width, panelHeight: panelHeight)
                            .frame(
                                maxWidth: .infinity,
                                minHeight: panelHeight,
                                maxHeight: panelHeight > 0 ? panelHeight : .infinity,
                                alignment: .top
                            )
                            .panelPlacement(isShowing: panel == .lyrics, isFadedOut: hidesPanel)
                    }
                }
                // Full width even while empty, or the clip would grow out from the center as the
                // panel comes in and shrink back into it as it leaves.
                // The height is the layout's alone (`minHeight: 0`), never the panel's inside it.
                .frame(maxWidth: .infinity, minHeight: 0, maxHeight: isCompact ? .infinity : 0, alignment: .top)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    // The final height, which layout reports as soon as a panel is toggled on;
                    // only ever grown, so a value read mid-animation can't shrink the panel.
                    if isCompact, height > panelHeight + 0.5 { panelHeight = height }
                }
                // Clips the panel to this frame and fades its bottom edge (the top one is the
                // panel's own, so it travels with it). It's applied here, to the frame, rather
                // than inside the panel, so the fade is there while it slides in or out too.
                // The mask is a fixed size, bottom-aligned to the frame, so it only ever moves
                // instead of being redrawn at a new size every frame.
                .mask(alignment: .bottom) {
                    PlayerQueueList.BottomFade()
                        .frame(maxHeight: panelHeight > 0 ? panelHeight : .infinity)
                }
                // Reaches down over the empty top of the scrubber's frame (its bar sits a little
                // below it), so the fade ends right on the bar rather than a gap above it. A
                // negative padding, after the mask: the frame — and so the mask — gets that much
                // taller, the layout doesn't.
                .padding(.bottom, isCompact ? -RegularNowPlayingLayout.scrubberBarInset : 0)
                PlayerProgress()
                PlayerControls(panel: panelBinding, shownPanel: pendingPanel ?? panel)
                    .equatable()
            }
        }
    }

    /// The height the queue list is laid out at: its final height, or none while parked — offered
    /// the whole panel area then, which the lyrics may be showing in, the hidden list would be
    /// laid out at full height, and moved, every frame of every expand and collapse. Before the
    /// panel's height has been measured — until the first panel of the launch is shown — a guess
    /// at it, so that the list builds its rows while it's being got ready, and not on top of the
    /// move that follows.
    private var listHeight: CGFloat {
        if parksQueueList { return 0 }
        return panelHeight > 0 ? panelHeight : size.height * Self.guessedPanelShare
    }

    /// Somewhat less than a panel's share of the screen's height.
    private static let guessedPanelShare: CGFloat = 0.4

    /// What the controls' queue and lyrics buttons set. Normally that's `panel` itself; but if
    /// the panel being turned on isn't ready — the queue list isn't mounted yet (it's built
    /// shortly after the player first opens, and a first tap can come before then or while it's
    /// still building) or is parked at zero height, or the lyrics aren't mounted — doing that in
    /// the same animated update would *insert* it, or grow it, already at its final place:
    /// there's nothing for its offset and fade to animate from, so the buttons, "Up next" header
    /// and rows just appeared while the title and artwork moved. So it's mounted and sized first,
    /// hidden and without animation, and the animated change starts a beat later, once it's
    /// there.
    ///
    /// Going from one panel straight to the other isn't a move: the one showing fades out, and
    /// then the other fades in, in the same place.
    private var panelBinding: Binding<PlayerPanel> {
        Binding(
            get: { pendingPanel ?? panel },
            set: { newValue in
                swapTask?.cancel()
                // Whatever's waiting to park the queue or unmount the lyrics mustn't undo what
                // this prepares; the panel changing (see `scheduleRelease`) sets it going again.
                releaseTask?.cancel()
                let current = pendingPanel ?? panel
                if current != .artwork, newValue != .artwork, newValue != current {
                    swapPanel(to: newValue)
                    return
                }
                // Anything else cancels a swap that's under way.
                pendingPanel = nil
                hidesPanel = false
                let needsPreparing = switch newValue {
                case .queue: !mountsQueueList || parksQueueList
                case .lyrics: !mountsLyrics
                case .artwork: false
                }
                guard needsPreparing else {
                    panel = newValue
                    return
                }
                prepare(newValue)
                pendingPanel = newValue
                swapTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(80))
                    guard !Task.isCancelled else { return }
                    withAnimation(.playerQueueAnimation) {
                        panel = newValue
                        pendingPanel = nil
                    }
                }
            }
        )
    }

    /// Mounts and sizes `newValue`'s panel without animation, so it's there to be shown.
    private func prepare(_ newValue: PlayerPanel) {
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            if newValue == .queue {
                mountsQueueList = true
                parksQueueList = false
            } else if newValue == .lyrics {
                mountsLyrics = true
            }
        }
    }

    /// Replaces the panel showing with the other: it fades out, the other is built and put in its
    /// place (out of sight, and without animation), and fades in. Built only once nothing is
    /// showing: during the fade-out, building it held the fade up.
    private func swapPanel(to newValue: PlayerPanel) {
        pendingPanel = newValue
        let fadeOut = 0.15
        let fadeIn = 0.2
        swapTask = Task { @MainActor in
            withAnimation(.easeOut(duration: fadeOut)) { hidesPanel = true }
            try? await Task.sleep(for: .seconds(fadeOut))
            guard !Task.isCancelled else { return }
            prepare(newValue)
            // As long as a panel that isn't ready is given at the start of a move (see
            // `panelBinding`).
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                panel = newValue
                pendingPanel = nil
            }
            // A frame or two, so the swap above is settled before the fade starts.
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: fadeIn)) { hidesPanel = false }
        }
    }

    private var grip: some View {
        Capsule()
            .fill(.white.opacity(0.3))
            .frame(width: 70, height: RegularNowPlayingLayout.Const.gripCapsuleHeight)
            .padding(.vertical, RegularNowPlayingLayout.Const.gripVerticalPadding)
            .contentShape(.rect)
            .onTapGesture(perform: onCollapse)
    }
}

private extension View {
    /// Where a panel's content sits while it's showing and while it isn't. The title travels its
    /// layout move plus its own offset (`queueTitleRise`); the panel, hung from the title's layout
    /// position, gets that offset too, so the two cover the same distance in the same time. It
    /// fades along with the move, rather than only being cut off at the scrubber.
    ///
    /// `isFadedOut` hides the panel where it sits, without moving it: how one panel gives way to
    /// the other.
    func panelPlacement(isShowing: Bool, isFadedOut: Bool = false) -> some View {
        offset(y: isShowing ? 0 : RegularNowPlayingLayout.queueTitleRise)
            .opacity(isShowing && !isFadedOut ? 1 : 0)
            .allowsHitTesting(isShowing && !isFadedOut)
            .accessibilityHidden(!isShowing)
    }
}

/// The large expanded-state artwork alone, positioned via a placeholder-grip/trailing-spacer
/// VStack that mirrors `RegularChrome`'s own layout exactly (same spacing, same grip-sized first
/// child) so the two align pixel-for-pixel without duplicating layout constants by hand. See
/// `RegularChrome`'s doc comment for why the two are kept apart.
struct RegularArtwork: View {
    @ObservedObject private var player = PlayerManager.shared
    var size: CGSize
    var animationNamespace: Namespace.ID
    /// With the queue or lyrics showing, the artwork shrinks to a small square at the top left —
    /// the same view with different numbers, so the toggle animates as a shrink and move.
    var isCompact = false
    var loadDelay: Duration = .zero
    /// Observed, for the one thing: the player being up and at rest.
    private let presentation = PlayerPresentation.shared
    /// The cover last given to Core Animation to show, and what the player stood like — see
    /// `heldCover`.
    @State private var handover: Handover?

    /// What can move the cover, or change it, other than play and pause.
    private struct Standing: Equatable {
        let isSettled: Bool
        let isCompact: Bool
        let artworkURL: URL?
    }

    private struct Handover {
        let standing: Standing
        let cover: UIImage
    }

    /// What the wait for a handover starts afresh on.
    private struct Wait: Equatable {
        let standing: Standing
        let isPlaying: Bool
    }

    private var standing: Standing {
        Standing(isSettled: presentation.isSettledExpanded, isCompact: isCompact, artworkURL: player.artworkURL)
    }

    /// The cover for Core Animation to show (`PlayingArtwork`): the large one, once the player has
    /// stood up and still with it for a moment. `nil` otherwise, and SwiftUI draws it — through
    /// every move of the player's, from the update that starts it.
    private var heldCover: UIImage? {
        handover?.standing == standing ? handover?.cover : nil
    }

    /// Gives the cover to Core Animation once nothing has moved it for a moment: longer than the
    /// queue's and lyrics' moves, and than a grow or shrink SwiftUI may be in the middle of.
    private func handOverWhenStill() async {
        let standing = standing
        // Handed over already: play and pause are `PlayingArtwork`'s to move.
        guard handover?.standing != standing, standing.isSettled, !standing.isCompact, let url = standing.artworkURL
        else { return }
        func decoded() -> UIImage? {
            ImageCache.shared.image(for: url, maxPixelSize: ImageCache.nowPlayingMaxPixelSize)
        }
        var wasThere = decoded() != nil
        // A cover still on its way is looked for again, and has been on screen as long when taken.
        for _ in 0 ..< 20 {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            let cover = decoded()
            if wasThere, let cover {
                handover = Handover(standing: standing, cover: cover)
                return
            }
            wasThere = cover != nil
        }
    }

    var body: some View {
        VStack(spacing: RegularNowPlayingLayout.Const.stackSpacing) {
            Color.clear
                .frame(width: 70, height: RegularNowPlayingLayout.Const.gripCapsuleHeight)
                .padding(.vertical, RegularNowPlayingLayout.Const.gripVerticalPadding)
            artwork
                .padding(.top, RegularNowPlayingLayout.artworkTopPadding(for: size, compact: isCompact))
                .padding(.bottom, RegularNowPlayingLayout.artworkBottomPadding(for: size, compact: isCompact))
                .padding(.horizontal, isCompact ? NowPlayingLayout.cardPaddings : RegularNowPlayingLayout.Const.horizontalPadding)
                .frame(maxWidth: .infinity, alignment: isCompact ? .leading : .center)
            Spacer(minLength: 0)
        }
        .padding(.top, NowPlayingLayout.safeAreaInsets.top)
        .padding(.bottom, NowPlayingLayout.safeAreaInsets.bottom)
        // The grow or shrink below (not with the small artwork, which doesn't).
        .onChange(of: player.isPlaying) {
            if !isCompact { PlayerPresentation.shared.contentMoves(for: Self.playPauseDuration) }
        }
        // Taken back for good at any move: one that ends where it began, as a queue opened and shut
        // again, isn't to find the cover still handed over, half-way home.
        .onChange(of: standing) { handover = nil }
        .task(id: Wait(standing: standing, isPlaying: player.isPlaying)) {
            await handOverWhenStill()
        }
    }

    /// How long the artwork takes to grow or shrink: `.smooth`'s half second, and a frame or two.
    private static let playPauseDuration: TimeInterval = 0.55

    /// The paused/playing shrink is expressed as this view's own size (fed into
    /// `matchedGeometryEffect`) rather than, as it was, a fixed-size box with inner padding —
    /// `matchedGeometryEffect` only ever interpolates the frame it's actually given, so a fixed
    /// outer frame with the shrink hidden inside as padding never took part in the expand/collapse
    /// handoff to `CompactArtwork`: collapsing snapped straight back to full size before the
    /// (unrelated, un-inset) compact frame took over, instead of shrinking smoothly into it.
    @ViewBuilder
    private var artwork: some View {
        // The paused shrink doesn't apply to the small queue-mode artwork.
        let small = !player.isPlaying && !isCompact
        let fullSide = RegularNowPlayingLayout.artworkHeight(for: size, compact: isCompact)
        let shrunkSide = fullSide - RegularNowPlayingLayout.Const.pausedInset * 2
        let softShadow = small || isCompact
        let held = heldCover
        TrackArtworkView(url: player.artworkURL, cornerRadius: isCompact ? 6 : 10, loadDelay: loadDelay)
            .shadow(color: Color(.sRGBLinear, white: 0, opacity: small ? 0.13 : 0.33), radius: softShadow ? 3 : 8, y: softShadow ? 3 : 10)
            .matchedGeometryEffect(id: PlayerMatchedGeometry.artwork, in: animationNamespace)
            .frame(width: small ? shrunkSide : fullSide, height: small ? shrunkSide : fullSide)
            // Reserves the full, un-shrunk square regardless of `small`, so the smaller box stays
            // centered with even margins instead of the surrounding VStack reflowing around it.
            .frame(width: fullSide, height: fullSide)
            // Out of sight under `PlayingArtwork`, it takes its new size at once.
            .animation(held == nil ? .smooth : nil, value: player.isPlaying)
            // Only the swap is instant: a queue or lyrics move starting with it still animates.
            .animation(nil) { $0.opacity(held == nil ? 1 : 0) }
            .overlay {
                if let held {
                    PlayingArtwork(image: held, isPlaying: player.isPlaying)
                        .allowsHitTesting(false)
                        .transition(.identity)
                }
            }
    }
}

enum RegularNowPlayingLayout {
    enum Const {
        static let horizontalPadding: CGFloat = 20
        /// See `mediaSpacing(for:)`: what the room above the progress bar is worked out from. Raising
        /// any of these widens all three gaps, moving the progress bar down and leaving the buttons
        /// less room.
        static let artworkMargin: CGFloat = 30
        static let smallScreenArtworkMargin: CGFloat = 10
        static let titleGapShare: CGFloat = 0.08
        static let gripCapsuleHeight: CGFloat = 5
        /// Above and below the grip's capsule.
        static let gripVerticalPadding: CGFloat = 12
        /// Between the grip, the artwork and what's under it, in `RegularChrome` and `RegularArtwork`.
        static let stackSpacing: CGFloat = 12
        /// How much the artwork shrinks (per side) while paused — see `RegularArtwork.artwork`.
        static let pausedInset: CGFloat = 48
        /// Side of the artwork's small top-left square while the queue is showing.
        static let queueArtworkSide: CGFloat = 60
    }

    /// Side of the artwork square — full-width normally, small with the queue or lyrics showing.
    static func artworkHeight(for size: CGSize, compact: Bool = false) -> CGFloat {
        compact ? Const.queueArtworkSide : size.width - Const.horizontalPadding * 2
    }

    /// The one gap seen three times down the player: from the grip capsule to the artwork, from the
    /// artwork to the song's title, and from the artist's name (or the audio-info line under it) to
    /// the progress bar.
    ///
    /// It's the average of what the three would be with the artwork given `artworkMargin` above and
    /// below and the title `titleGapShare` of the room left under it. So it only moves the artwork
    /// and the title: the three add up to the same, and the progress bar and the buttons under it
    /// stay where that would have put them, with the same space between them.
    static func mediaSpacing(for size: CGSize) -> CGFloat {
        let margin = size.height < 700 ? Const.smallScreenArtworkMargin : Const.artworkMargin
        let insets = NowPlayingLayout.safeAreaInsets
        let gripHeight = Const.gripCapsuleHeight + Const.gripVerticalPadding * 2
        let roomUnderArtwork = size.height - insets.top - insets.bottom - gripHeight
            - Const.stackSpacing * 2 - artworkHeight(for: size) - margin * 2
        let gripToArtwork = Const.gripVerticalPadding + Const.stackSpacing + margin
        let artworkToTitle = margin + Const.stackSpacing + titleCapInset
        let artistToBar = artistDescent + max(roomUnderArtwork, 0) * Const.titleGapShare + scrubberBarInset
        return (gripToArtwork + artworkToTitle + artistToBar) / 3
    }

    /// How far below the top of its frame the title's capitals start.
    private static var titleCapInset: CGFloat {
        let font = UIFont.preferred(.title3, weight: .semibold)
        return font.ascender - font.capHeight
    }

    /// How far the artist's frame goes on below its baseline.
    private static var artistDescent: CGFloat {
        -UIFont.preferred(.body).descender
    }

    /// The space above the artwork's placeholder that makes the grip-to-artwork gap `mediaSpacing`:
    /// what the grip leaves under its capsule and the stack's spacing already give part of it.
    static func artworkTopPadding(for size: CGSize, compact: Bool = false) -> CGFloat {
        compact ? 0 : mediaSpacing(for: size) - Const.gripVerticalPadding - Const.stackSpacing
    }

    /// The space below the artwork that puts the top of the title's capitals `mediaSpacing` under it.
    static func artworkBottomPadding(for size: CGSize, compact: Bool = false) -> CGFloat {
        compact ? 0 : max(mediaSpacing(for: size) - Const.stackSpacing - titleCapInset, 0)
    }

    /// The space under the title block that puts the progress bar `mediaSpacing` below the artist's
    /// baseline (the scrubber's frame starts above its bar).
    static func titleBottomPadding(for size: CGSize) -> CGFloat {
        max(mediaSpacing(for: size) - artistDescent - scrubberBarInset, 0)
    }

    /// How far right of its normal edge the title/artist start with the queue showing: past the
    /// artwork and a gap.
    static let queueTitleInset = Const.queueArtworkSide + 14

    /// How far below the top of the scrubber's 60pt frame its bar starts: the bar and the time
    /// labels under it (about 31pt together) are centered in that frame, leaving ~14pt above.
    static let scrubberBarInset: CGFloat = 14

    /// How far up the title/artist move with the queue showing: from just below the artwork's row
    /// (the artwork's height plus `RegularChrome`'s 12pt spacing) onto it.
    static let queueTitleRise = Const.queueArtworkSide + Const.stackSpacing
}

extension Animation {
    /// The move between the big-artwork and queue layouts.
    static let playerQueueAnimationDuration: TimeInterval = 0.4
    static var playerQueueAnimation: Animation { .smooth(duration: playerQueueAnimationDuration) }
}
