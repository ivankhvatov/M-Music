import Combine
import SwiftUI

/// The up-next list shown in the expanded player while the queue toggle is on: every track after
/// the current one, on a transparent background, so the player's backdrop shows through.
///
/// The rows are a `QueueTable`'s. This view decides what it shows, step by step as the current
/// track moves on, and makes the changes its rows ask for.
struct PlayerQueueList: View, Equatable {
    private let player = PlayerManager.shared
    /// What redraws the list when the player changes — see `PlayerQueueState`.
    @ObservedObject private var queueState = PlayerQueueState.shared
    @Environment(\.displayScale) private var displayScale

    /// The current track moving (see `player.queueAdvance`) changes the list in two steps, which
    /// these two follow for the latest such move. Ahead — a skip, the song ending, a tap on a
    /// row: the rows that moved out, the one that became current and any skipped before it, fade
    /// where they are, held on screen as they were (`player` has already moved on, and its
    /// `upcoming` no longer has them) — `fadingChainID`; then, `releasedAdvanceID`, the rest move up
    /// to the top. Back — the previous button — it's the reverse: first the rows
    /// move down (`releasedAdvanceID`), making room, and then the row that's back fades in
    /// (`arrivedAdvanceID`).
    ///
    /// Skipping on again while the rows are still fading carries on the same fade (a run of
    /// advances shares a `chainID`), and the rest move up once, when the skipping has paused.
    /// Going back again and again, the rows likewise move down once more when that has paused (see
    /// `showMoveBack`).
    @State private var fadingChainID: Int?
    @State private var releasedAdvanceID: Int?
    @State private var arrivedAdvanceID: Int?
    /// When the current track last moved back, and the wait to move the rows down for it.
    @State private var lastMoveBack: ContinuousClock.Instant?
    @State private var pendingMoveBack: Task<Void, Never>?
    /// Where in the list the user last was, to warm the thumbnails around on resume.
    @State private var lastSeen = LastSeenIndex()
    /// Which rows to warm as the list scrolls.
    @State private var prefetcher = ListPrefetcher()

    var body: some View {
        VStack(spacing: 0) {
            // Outside the list, so it stays put while the rows scroll under it.
            buttons
            QueueTable(
                entries: displayedUpcoming,
                hiddenCount: hiddenCount,
                sourceName: sourceName,
                allowsReordering: heldAdvance == nil,
                onRowAppear: { rowAppeared(at: $0) },
                onPlay: { playEntry($0) },
                onDelete: { deleteEntry($0) },
                onMove: { player.moveQueueItem(fromUpcomingIndex: $0, toUpcomingIndex: $1) }
            )
            .onAppResume {
                let position = (player.currentIndex ?? -1) + 1 + lastSeen.index
                warmThumbnails(at: ListPrefetcher.plan(from: position, count: player.queue.count))
            }
        }
        .environment(\.colorScheme, .dark)
        .onChange(of: player.queueVersion) { _, _ in prefetcher.reset() }
        .onChange(of: player.queueAdvance) { _, advance in
            guard let advance else { return }
            // A wait to move the rows down for an earlier press has been overtaken.
            pendingMoveBack?.cancel()
            if advance.toIndex > advance.fromIndex {
                // The rows that moved out fade, and then the rest move up.
                fadingChainID = advance.chainID
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(220))
                    withAnimation(.smooth(duration: 0.35)) { releasedAdvanceID = advance.id }
                    player.releaseQueueAdvance(id: advance.id)
                }
            } else {
                showMoveBack(advance)
            }
        }
    }

    /// Back: the rows move down, and then the row that's back fades in. Pressed back again straight
    /// away, the rows hold still until the presses pause, and move down once for all that came
    /// back: moved at every press, they made going back through the songs stutter.
    private func showMoveBack(_ advance: PlayerManager.QueueAdvance) {
        let now = ContinuousClock.now
        let isPressedAgain = lastMoveBack.map { now - $0 < PlayerManager.skipSettleTime } ?? false
        lastMoveBack = now
        guard isPressedAgain else {
            moveDown(for: advance)
            return
        }
        pendingMoveBack = Task { @MainActor in
            try? await Task.sleep(for: PlayerManager.skipSettleTime)
            guard !Task.isCancelled else { return }
            moveDown(for: advance)
        }
    }

    private func moveDown(for advance: PlayerManager.QueueAdvance) {
        withAnimation(.smooth(duration: 0.35)) { releasedAdvanceID = advance.id }
        player.releaseQueueAdvance(id: advance.id)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            arrivedAdvanceID = advance.id
        }
    }

    /// `PlayerQueueList()` takes no initializer parameters and reads only its own `@ObservedObject`/
    /// `@State`/`@Environment` — nothing external that two instances could differ on — so any two
    /// instances are interchangeable from the outside. `.equatable()` at the call site
    /// (`RegularNowPlaying.swift`) relies on this to skip reconstructing this view (and rebuilding
    /// `upcoming`) every time the enclosing `GeometryReader` reruns during the player's 0.3s
    /// expand/collapse morph — which happens every rendered frame, for a reason entirely unrelated
    /// to the queue's own contents. This doesn't block the view's own reactivity: its
    /// `@ObservedObject`/`@State` still invalidate and re-render it normally, independent of this
    /// check.
    static func == (lhs: Self, rhs: Self) -> Bool { true }

    /// Plays `entry`, from a tap on its row. The tracks between the current one and it are
    /// skipped, and leave the list like any track that's moved on (see `PlayerManager.playUpcoming`
    /// and `heldAdvance`). Looks the entry's index up fresh, for the same reason as `deleteEntry`.
    private func playEntry(_ entry: QueueEntry) {
        guard let index = upcoming.firstIndex(where: { $0.id == entry.id }) else { return }
        player.playUpcoming(atUpcomingIndex: index)
    }

    /// Removes `entry` from the queue — called from the row's swipe-to-delete action. Looks the
    /// entry's index up fresh rather than trusting a captured one: the queue may have moved on.
    private func deleteEntry(_ entry: QueueEntry) {
        guard let index = upcoming.firstIndex(where: { $0.id == entry.id }) else { return }
        withAnimation(.spring(response: 0.4, dampingFraction: 0.65)) {
            player.removeFromQueue(atUpcomingIndex: index)
        }
    }

    /// The shuffle, repeat and non-stop buttons, sharing the row's width. The non-stop one doesn't
    /// do anything yet.
    private var buttons: some View {
        HStack(spacing: 8) {
            HeaderButton(symbol: "shuffle", isActive: player.isShuffled, label: "Shuffle") {
                // The rows keep their ids, so the list moves them to their new places.
                withAnimation(.smooth(duration: 0.5)) { player.toggleShuffle() }
            }
            // Off, then on for the queue, then on for the song — which has a symbol of its own.
            HeaderButton(
                symbol: player.repeatMode == .one ? "repeat.1" : "repeat",
                isActive: player.repeatMode != .off,
                label: player.repeatMode == .one ? "Repeat One" : "Repeat"
            ) {
                player.cycleRepeatMode()
            }
            HeaderButton(symbol: "infinity", label: "Non-Stop") {}
        }
        .padding(.horizontal, NowPlayingLayout.cardPaddings)
        .padding(.top, 8)
    }

    /// Falls back to the current song's album when the queue wasn't started from a screen that
    /// named it (a lone song from a list, or a queue restored after a relaunch).
    private var sourceName: String? {
        player.queueSourceName ?? player.currentTrack?.album
    }

    /// A capsule-shaped button with a symbol, as wide as the row gives it: a transparent gray
    /// capsule with the symbol in transparent white — or, while it's on, a capsule of transparent
    /// white with the symbol cut out of it, so that what's behind shows through.
    private struct HeaderButton: View {
        let symbol: String
        var isActive = false
        let label: LocalizedStringKey
        let action: () -> Void

        private var glyph: some View {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .semibold))
                // A different symbol (repeat, repeat that song) takes the place of the one before it at
                // once, without a transition of its own.
                .contentTransition(.identity)
                .transaction { $0.animation = nil }
        }

        /// Dimmed while it's pressed and back to full the moment it's let go. With the plain style
        /// the button came back from being pressed over half a second, so a symbol that changed
        /// with the tap — repeat to repeat that song — was seen to fade in, dimmed, rather than
        /// to change.
        private struct PressStyle: ButtonStyle {
            func makeBody(configuration: Configuration) -> some View {
                configuration.label
                    .opacity(configuration.isPressed ? 0.7 : 1)
                    .animation(nil, value: configuration.isPressed)
            }
        }

        var body: some View {
            Button(action: action) {
                ZStack {
                    Capsule()
                        .fill(Color.white.opacity(0.15))
                        .overlay { glyph.foregroundStyle(Color.transparentWhite) }
                        .opacity(isActive ? 0 : 1)
                    Capsule()
                        .fill(Color.transparentWhite)
                        // The mask is opaque but for the symbol, which is cut out of it.
                        .mask {
                            Rectangle()
                                .overlay { glyph.blendMode(.destinationOut) }
                                .compositingGroup()
                        }
                        .opacity(isActive ? 1 : 0)
                }
                .animation(.easeInOut(duration: 0.2), value: isActive)
                .frame(maxWidth: .infinity)
                .frame(height: 42)
                .contentShape(.capsule)
            }
            .buttonStyle(PressStyle())
            .accessibilityLabel(label)
            .accessibilityAddTraits(isActive ? .isSelected : [])
        }
    }

    /// Fades the bottom `bottomFade` points of whatever it masks out, instead of cutting it off
    /// hard. Applied by `RegularChrome` to the list's *container* rather than to the list itself,
    /// so the fade stays put — ending exactly on the scrubber's top edge — while the list slides
    /// in or out behind it. Fixed-size pieces only, so nothing in it depends on the size it's
    /// given and it needn't be redrawn when that changes.
    struct BottomFade: View {
        var body: some View {
            VStack(spacing: 0) {
                Rectangle()
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: FadeMask.bottomFade)
            }
        }
    }

    /// The top-edge counterpart, for the list's own mask.
    struct TopFade: View {
        var body: some View {
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                    .frame(height: FadeMask.topFade)
                Rectangle()
            }
        }
    }

    /// The fade sizes, shared with the list's content margins so its first and last rows rest
    /// clear of them.
    enum FadeMask {
        static let topFade: CGFloat = 20
        static let bottomFade: CGFloat = 56
    }

    /// The tracks after the current one.
    private var upcoming: [QueueEntry] {
        upcoming(after: player.currentIndex)
    }

    private func upcoming(after index: Int?) -> [QueueEntry] {
        guard let index, player.queue.indices.contains(index) else { return [] }
        return Self.upcomingMemo.rows(after: index, of: player.queue, version: player.queueVersion)
    }

    private static var upcomingMemo = UpcomingRows()

    /// The rows that follow a place in the queue, built as rarely as they can be: a queue can hold
    /// thousands of songs, `body` asks for them on every publish it follows, and a skip made all of
    /// it afresh.
    private struct UpcomingRows {
        private var version: Int?
        /// An id for each place in the queue, made once per queue: its track's id, plus how many
        /// times that track is above it (a queue can hold the same song twice) — so a row keeps its
        /// id as playback advances, and the table sees the same rows moving up.
        private var ids: [String] = []
        /// The last two lists asked for, the latest first. As the current track moves on those are
        /// the rows from before the move and the ones after it. Handed out again, the very same
        /// array, it's told from a new one at a glance; built again, it was compared song by song.
        private var built: [(index: Int, rows: [QueueEntry])] = []

        mutating func rows(after index: Int, of queue: [Child], version: Int) -> [QueueEntry] {
            if version != self.version {
                self.version = version
                ids = Self.ids(for: queue)
                built = []
            }
            if let found = built.first(where: { $0.index == index }) { return found.rows }
            let rows = ((index + 1) ..< queue.count).map { QueueEntry(id: ids[$0], track: queue[$0]) }
            built = [(index, rows)] + built.prefix(1)
            return rows
        }

        private static func ids(for queue: [Child]) -> [String] {
            var seen: [String: Int] = [:]
            return queue.map { track in
                let occurrence = seen[track.id.raw, default: 0]
                seen[track.id.raw] = occurrence + 1
                return "\(track.id.raw)#\(occurrence)"
            }
        }
    }

    /// A row scrolled into view. Every few rows (see `ListPrefetcher`), the thumbnails ahead are
    /// warmed.
    private func rowAppeared(at index: Int) {
        lastSeen.index = index
        // By the row's place in the whole queue, so that skipping on warms ahead as scrolling does.
        let position = (player.currentIndex ?? -1) + 1 + index
        if let positions = prefetcher.rows(appearing: position, of: player.queue.count) {
            warmThumbnails(at: positions)
        }
    }

    /// Warms the thumbnails of the songs at `positions` in the queue — rows have appeared near
    /// them, or the app resumed — so scrolling the queue finds them decoded.
    private func warmThumbnails(at positions: [Int]) {
        let queue = player.queue
        let scale = displayScale
        let requests = positions.filter(queue.indices.contains)
            .map { ArtworkRequest.songRow(ListArtwork.shared.artworkId(for: queue[$0]), scale: scale) }
        guard !requests.isEmpty else { return }
        Task { await ImageWarmer.shared.warmAhead(requests, source: "nowPlaying.queue") }
    }

    private var displayedUpcoming: [QueueEntry] {
        heldRows ?? upcoming
    }

    /// The latest move of the current track ahead, until its rows have moved up too — not when
    /// the queue has since changed under it.
    private var heldAdvance: PlayerManager.QueueAdvance? {
        guard let advance = player.queueAdvance, advance.id != releasedAdvanceID,
              advance.toIndex == player.currentIndex else { return nil }
        return advance
    }

    /// The rows as they were before that move.
    private var heldRows: [QueueEntry]? {
        heldAdvance.map { upcoming(after: $0.fromIndex) }
    }

    /// How many rows, from the top, are out of sight: fading out, going forward; or not yet faded
    /// in, going back.
    private var hiddenCount: Int {
        guard let advance = player.queueAdvance, advance.toIndex == player.currentIndex else { return 0 }
        if advance.toIndex > advance.fromIndex {
            return heldAdvance != nil && advance.chainID == fadingChainID ? advance.toIndex - advance.fromIndex : 0
        }
        return advance.id == releasedAdvanceID && advance.id != arrivedAdvanceID ? advance.fromIndex - advance.toIndex : 0
    }
}

/// Announces the changes the up-next list draws: to the queue, and to how it's played. The list
/// stays mounted while hidden and goes through every row it holds each time it's redrawn, so it
/// doesn't follow the player's other changes — play and pause, buffering, the star — which came in
/// the middle of the player's animations. And while it's out of sight it isn't told of any: it
/// catches up as it's about to be shown. Redrawn at every skip, behind the artwork, it was much of
/// what made skipping stutter with a long queue.
@MainActor
final class PlayerQueueState: ObservableObject {
    static let shared = PlayerQueueState()

    private var subscriptions: Set<AnyCancellable> = []
    /// Whether the queue has changed since `refreshIfChanged()` last redrew the list.
    private var hasChanged = false
    /// Whether the list is where it could be seen, rather than parked (see `RegularChrome`).
    var isListShown = false {
        didSet { if isListShown, !oldValue { refreshIfChanged() } }
    }

    private init() {
        let player = PlayerManager.shared
        // Each as it's about to change — like the player's own `objectWillChange`, and so within
        // the animation the change is made in, if any — and not for the value there is to begin with.
        Publishers.MergeMany(
            player.$queue.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            player.$currentIndex.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(),
            player.$isShuffled.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(),
            player.$repeatMode.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(),
            player.$queueSourceName.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(),
            player.$queueAdvance.dropFirst().map { _ in () }.eraseToAnyPublisher()
        )
        .sink { [weak self] in
            guard let self else { return }
            hasChanged = true
            if isListShown { objectWillChange.send() }
        }
        .store(in: &subscriptions)
        // A change made just before the app left the screen can have its update dropped — see
        // `PlayerManager`'s republishing on activation.
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                guard let self, isListShown else { return }
                objectWillChange.send()
            }
            .store(in: &subscriptions)
    }

    /// Redraws a list that can be seen, if the queue has changed since the last time: as it comes
    /// out of hiding, and for the expand, like `PlayerManager.republishForExpandIfNeeded()`, in case
    /// it missed that while collapsed.
    func refreshIfChanged() {
        guard hasChanged, isListShown else { return }
        hasChanged = false
        objectWillChange.send()
    }
}
