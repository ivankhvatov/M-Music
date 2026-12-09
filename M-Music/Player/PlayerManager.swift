import AVFoundation
import Foundation
import Combine
import MediaPlayer
import UIKit

/// Owns playback of the current queue via `PlayerEngine`, resolving each track through a
/// three-tier lookup — an already-downloaded file (`LocalDownloadIndex`), a prefetched stream
/// cache file (`StreamCacheService`), or a live `SubsonicClient.streamURL(forId:)` — the same way
/// across the app (mini player, full-screen player, and whatever starts playback).
///
/// Supports background playback (a `.playback` audio session plus the `audio` background mode,
/// with lock screen / Control Center integration via `MPNowPlayingInfoCenter` and
/// `MPRemoteCommandCenter`), true gapless transitions between tracks for the natural
/// end-of-queue-track case (`PlayerEngine.preloadForGapless`, backed by an `AVQueuePlayer` that
/// performs the handoff itself rather than a fresh item being swapped in after the fact), and
/// persists the current queue, track, and position across launches.
/// Where the current queue was started from, so a list showing one of its tracks only marks it as
/// playing when it's the list the user actually played from — the same song can sit in the
/// songs list, its album and a playlist at once.
enum QueueOrigin: Codable, Equatable {
    case songs
    case album(String)
    case playlist(String)
    /// Anything else (an artist's Play/Shuffle, a queue from before this was recorded): every
    /// list containing the track marks it, as they did before.
    case other

    func includesAlbum(_ albumId: String) -> Bool {
        switch self {
        case .songs, .playlist: return false
        case .album(let id): return id == albumId
        case .other: return true
        }
    }

    func includesPlaylist(_ playlistId: String) -> Bool {
        switch self {
        case .songs, .album: return false
        case .playlist(let id): return id == playlistId
        case .other: return true
        }
    }
}

@MainActor
final class PlayerManager: ObservableObject {
    static let shared = PlayerManager()

    /// Where a track's playable URL actually came from — surfaced to `PlayerView`'s optional
    /// audio-info line, distinct from the internal 3-tier lookup order in `streamURL(for:)`:
    /// `StreamCacheService`'s ephemeral prefetch is lumped in with `.stream` here (it's just an
    /// implementation detail of live streaming, not the user-facing persistent "gapless cache").
    enum PlaybackSource: Equatable {
        case stream
        case gaplessCache
        case downloaded

        var displayName: String {
            switch self {
            case .stream: return String(localized: "Stream")
            case .gaplessCache: return String(localized: "Cache")
            case .downloaded: return String(localized: "Downloaded")
            }
        }
    }

    /// The full play queue, e.g. an album's track list. `currentIndex` points into it, so tracks
    /// before it are playback history (reachable via `previous()`) and tracks after it play next.
    @Published private(set) var queue: [Child] = [] {
        didSet {
            queueVersion &+= 1
            // Anything other than the background restore replacing the placeholder queue means the
            // user has moved on; the restored queue must no longer be swapped in.
            if !isApplyingRestoredQueue { awaitingFullQueue = false }
        }
    }
    /// What happens when the queue (or the song) ends — see `cycleRepeatMode()`.
    enum RepeatMode: Int, Sendable {
        case off
        /// The queue starts over after its last track.
        case all
        /// The current track plays again after it ends.
        case one
    }

    /// Whether the up-next part of the queue was shuffled with `toggleShuffle()` — the queue as it
    /// was before is in `unshuffledQueue`.
    @Published private(set) var isShuffled = false
    @Published private(set) var repeatMode: RepeatMode = .off
    /// The queue as it was when it was shuffled, to put it back in order again.
    private var unshuffledQueue: [Child] = []
    /// Whether the shuffle was started by a shuffle button on a screen (`playShuffled`) rather than
    /// switched on in the queue: then it belongs to that queue alone, and the next queue that's
    /// started plays in order, instead of shuffled for as long as the queue's own button is on.
    private var shuffleBelongsToQueue = false

    /// The album or playlist the current queue was started from, when the caller said — shown as
    /// "From …" above the queue list. Not persisted, so it's `nil` again after a relaunch.
    @Published private(set) var queueSourceName: String?
    /// Which list the current queue was started from — see `QueueOrigin`. Only starting a new
    /// queue replaces it; `playNext`/`addToQueue` leave it be.
    @Published private(set) var queueOrigin: QueueOrigin = .other
    @Published private(set) var currentIndex: Int?
    @Published private(set) var isPlaying = false
    /// Not `@Published`: it changes twice a second during playback, and publishing it here made
    /// every view observing `PlayerManager` re-render on each tick. Mirrored into
    /// `PlaybackProgress`, which the scrubber observes instead.
    private(set) var currentTime: TimeInterval = 0 {
        didSet { PlaybackProgress.shared.update(currentTime: currentTime) }
    }
    private(set) var duration: TimeInterval = 0 {
        didSet { PlaybackProgress.shared.update(duration: duration) }
    }
    /// True while the current track is being downloaded into the gapless cache before playback
    /// can start — only possible while `GaplessCacheSettings.isEnabled`, since that setting means
    /// nothing is ever streamed live; a track with nothing cached yet has to be fully downloaded
    /// first. Lets the mini/full player show a loading state instead of a play/pause icon that
    /// would otherwise look unresponsive for however long that download takes.
    @Published private(set) var isBuffering = false
    /// Where the current track is actually being played from — `nil` until the first track ever
    /// loads. Set alongside `audioFormatInfo` below; both feed `PlayerView`'s optional audio-info
    /// line (`AudioInfoDisplaySettings.isEnabled`).
    @Published private(set) var playbackSource: PlaybackSource?
    /// The current track's real codec and bitrate/bit-depth, read off the loaded `AVPlayerItem`
    /// itself (`PlayerEngine.currentAudioFormat(matching:)`) rather than assumed from settings —
    /// a transcode can change the actual codec regardless of the source file's own format.
    /// `nil` while that read is still in flight (briefly, on every track change) or unavailable.
    @Published private(set) var audioFormatInfo: PlayerEngine.AudioFormatInfo?
    /// Whether that read is in flight for the current track. Unlike `audioFormatInfo == nil` it
    /// ends when the read fails too, so the audio-info line can show a "Loading…" placeholder
    /// that keeps the line's height instead of hiding it (and shifting the layout) per track change.
    @Published private(set) var isLoadingAudioFormat = false
    /// Whether the current track is starred, kept in sync with the lock screen / Control
    /// Center's "favorite" toggle (`MPRemoteCommandCenter.likeCommand`) as well as `PlayerView`'s
    /// own star button — both call `toggleStarred()` below.
    @Published private(set) var isCurrentTrackStarred = false
    /// The current track's cover at its original size (no `size` param) — what the mini and full
    /// player show. (Cards and headers ask for covers server-sized: `ArtworkRequest.coverSize`.)
    /// Recomputed once per track load rather than on every access: `SubsonicClient.url(for:_:)`
    /// signs each call with a fresh random token, so a computed property here would return a
    /// different URL string on every read even for the same track — defeating both
    /// `CachedAsyncImage`'s change detection and `ImageCache`'s no-op-on-same-url fast path.
    @Published private(set) var artworkURL: URL?

    var currentTrack: Child? {
        guard let currentIndex, queue.indices.contains(currentIndex) else { return nil }
        return queue[currentIndex]
    }

    /// The internet radio station being streamed, if any. Radio bypasses the queue entirely —
    /// while this is set, `queue`/`currentIndex` are empty and `currentTrack` is `nil`.
    @Published private(set) var currentRadioStation: InternetRadioStation?

    var isRadio: Bool { currentRadioStation != nil }

    /// What the mini/full player and lock screen show as the title/subtitle, whether that's a
    /// track or a radio station.
    var nowPlayingTitle: String {
        currentRadioStation?.name ?? currentTrack?.title ?? String(localized: "Not Playing")
    }

    var nowPlayingSubtitle: String {
        if currentRadioStation != nil { return String(localized: "Live Radio") }
        return currentTrack?.artist ?? ""
    }

    private let client: SubsonicClient
    private let engine = PlayerEngine()

    /// Where the song is right now: the player's own clock, which a view drawn on every frame can
    /// ask for, and the last reported position while that isn't there (nothing loaded yet, or a
    /// seek under way — `PlayerEngine.exactTime` is `nil` then). `currentTime` itself changes only
    /// twice a second.
    var livePosition: TimeInterval { engine.exactTime ?? currentTime }

    /// Whether the song is advancing: playing as asked, and past loading, buffering, seeking and the
    /// other waits between asking and hearing it. `isPlaying` is the request, and runs ahead of the
    /// audio by however long those take — for anything following the song's position by carrying
    /// it forward on the clock, the difference is a clock that runs ahead and then has to be put
    /// back. (After a relaunch, Play loads the song and seeks to where it was left, which takes a
    /// while; the player says it's playing meanwhile.)
    var isAdvancingPublisher: AnyPublisher<Bool, Never> {
        Publishers.CombineLatest3($isPlaying, engine.$isActuallyPlaying, engine.$isSeeking)
            .map { $0 && $1 && !$2 }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
    private var subscriptions: Set<AnyCancellable> = []
    private var backgroundObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var didConfigureAudioSession = false
    /// Whether playback was active right before the interruption currently in progress (a phone
    /// call, Siri, another app taking audio focus, ...) — so `.ended` only resumes what we were
    /// actually doing, not something the user had already paused themselves before it started.
    private var wasPlayingBeforeInterruption = false
    /// Whether `engine.play(url:)` has ever been called for the current `PlayerManager` instance
    /// — mirrors the old "is there an `AVPlayer` yet" check: after a cold launch, session state
    /// is restored (queue/position) without actually streaming anything until playback resumes.
    private var hasLoadedItem = false
    /// The queue has played out and is back at its first song, which is shown but not loaded: Play
    /// loads it (see `finishQueue()`).
    private var isRewound = false

    /// The queue index `engine.preloadForGapless(url:)` was last called for, so the natural
    /// end-of-track callback can tell whether `PlayerEngine`'s `AVQueuePlayer` already performed
    /// the gapless handoff to it internally (nothing further to load) or whether it needs a fresh
    /// `engine.play(url:)` call (nothing was ready in time, or the queue changed since).
    private var gaplessPreloadedIndex: Int?
    /// The track that was preloaded, which the handoff checks as well as the index: the queue can
    /// change under an index (a shuffle) without anything being done to what's preloaded, when that
    /// is put off (see `refreshNextItem()`).
    private var gaplessPreloadedTrackID: String?

    /// The source of whatever `engine.preloadForGapless(url:)` was last called with, paired with
    /// `gaplessPreloadedIndex` — applied to `playbackSource` once `handleTrackFinishedNaturally()`
    /// confirms the swap actually happened, since that path never goes through `startPlayback(...)`
    /// (the engine already resolved the transition internally by the time it runs).
    private var gaplessPreloadedSource: PlaybackSource?
    /// Whether what was preloaded is a live stream rather than a file — see `preferCachedNextItem`.
    private var gaplessPreloadedFromNetwork = false

    /// The song id `GaplessCacheService.enqueue` was last asked to cache, while that download is
    /// still in flight — cleared once it lands (or is superseded). Lets `prepareNextItem()` cancel
    /// a now-stale download if the "next" track changes again before it finishes.
    private var gaplessCachingSongId: String?

    /// The song id `cacheThenPlay(...)` is currently awaiting a mandatory cache-before-play
    /// download for — distinct from `gaplessCachingSongId` above, which is about the *next*
    /// track's ahead-of-time prefetch. Guards against a stale download (superseded by a later
    /// skip before it finished) going on to start playback for a track that isn't current
    /// anymore; cleared once it lands (or is superseded).
    private var pendingCacheSongId: String?

    private var skipPace = SkipPace()
    /// Loads the song a run of skips has come to, once it pauses.
    private var skipLoadTask: Task<Void, Never>?
    /// After a skip, gets the song after it ready once this one has been stayed with a moment —
    /// see `prepareNextItemLater()`. `nil` when nothing is being held back.
    private var heldBackPreparation: Task<Void, Never>?
    private static let preparationHoldBack: Duration = .seconds(3)
    /// How long the first song of a queue that has played out is shown before its audio is loaded:
    /// until the screen has stopped changing songs.
    private static let rewoundLoadDelay: Duration = .seconds(2)

    /// Whether "Keep cached for" is set to "Never" — routes the upcoming/current-track gapless
    /// cache through `EphemeralGaplessCacheService` (a temp file, deleted once its track has left
    /// the queue) instead of `GaplessCacheService`'s persistent, retention-bounded
    /// `Application Support` store. Both publish into the same `GaplessCacheStatus`, so only the
    /// call sites that *write* to a backend need this — reads (`entry(for:)`) are unchanged.
    private var usesEphemeralGaplessCache: Bool { GaplessCacheSettings.retention == .never }

    /// Throttles how often playback position is written to disk — every time-observer tick would
    /// mean a disk write twice a second for as long as something is playing.
    private var ticksSincePersist = 0

    /// What's needed to decide when the current track counts as "listened to" for scrobbling —
    /// see `handleTimeUpdate` and `finishScrobbleTracking()`. `scrobbleListened` only accumulates
    /// real forward playback (small tick-to-tick deltas), so seeking ahead doesn't count as
    /// having listened to what was skipped.
    private var scrobbleSongId: String?
    /// The tracked song's own length, captured up front — `duration` above is overwritten by the
    /// engine as soon as a gapless handoff advances it, which can happen before the finish
    /// callback that needs the *finished* track's length runs.
    private var scrobbleDuration: TimeInterval = 0
    private var scrobbleListened: TimeInterval = 0
    private var scrobbleLastTick: TimeInterval?
    private var scrobbleStartedAt: Date?
    private var didScrobbleCurrent = false
    /// Whether the current queue was started from a playlist — see `play(queue:startAt:fromPlaylist:)`.
    private var isPlaylistQueue = false
    /// Set by `stopRadio(ifPlaying:)` — see `persistState()`.
    private var didStopRadio = false

    private let starStore = StarStore.shared

    /// Bumped on every change to `queue`, so `persistState()` only hands the queue to `QueueStore`
    /// when it actually changed rather than on every playback tick — and readable so views can
    /// cache anything derived from the queue against it instead of rebuilding on every publish.
    private(set) var queueVersion = 0

    /// The current track moved in the queue — ahead, with a skip, the song ending, a tap on a queue
    /// row; or back, with the previous button — as the queue list needs to know it, to show the
    /// rows as they were while the ones that moved out fade away, or the ones that are back come
    /// in (see `PlayerQueueList`). It's gone again a moment later; it only says that the queue
    /// itself is as it was, bar the current track moving.
    struct QueueAdvance: Equatable {
        let id: Int
        /// The `id` of the first advance of the run this carries on (see `moveCurrent`) — its own
        /// if it's the first.
        let chainID: Int
        let fromIndex: Int
        let toIndex: Int
    }
    @Published private(set) var queueAdvance: QueueAdvance?
    private var queueAdvanceCount = 0
    /// Whether the queue list has got past the first step of showing `queueAdvance` (see
    /// `releaseQueueAdvance`).
    private var queueAdvanceReleased = false

    /// The queue list says it has moved on from `queueAdvance`'s first step — for a move ahead,
    /// the rows that moved out have faded and the rest start to move up. Another move ahead after
    /// that starts a new advance; before it, it carries on the one under way (see `moveCurrent`).
    func releaseQueueAdvance(id: Int) {
        if queueAdvance?.id == id { queueAdvanceReleased = true }
    }

    /// Moves the current track to `newIndex` in the queue, noting it in `queueAdvance`.
    private func moveCurrent(to newIndex: Int) {
        if let old = currentIndex, newIndex != old {
            // Skipping on again before the rows of the last skip have faded, or back again before
            // they've moved down for the last, carries on that advance rather than starting another
            // that cuts the first short: one fade for all the rows passed, and one move once the
            // skipping pauses, however fast it goes.
            var from = old
            queueAdvanceCount += 1
            var chain = queueAdvanceCount
            if let active = queueAdvance, !queueAdvanceReleased, active.toIndex == old,
               (active.fromIndex < active.toIndex) == (newIndex > old) {
                from = active.fromIndex
                chain = active.chainID
            }
            queueAdvanceReleased = false
            let advance = QueueAdvance(id: queueAdvanceCount, chainID: chain, fromIndex: from, toIndex: newIndex)
            queueAdvance = advance
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1))
                if self?.queueAdvance == advance { self?.queueAdvance = nil }
            }
        }
        currentIndex = newIndex
    }
    private var persistedQueueVersion = -1
    /// At launch only the current track is restored synchronously (the queue can be thousands of
    /// tracks); `queue` is a one-element placeholder until the full queue has been read off the
    /// main thread. While that's pending nothing is persisted, or the placeholder would overwrite
    /// the real queue and index.
    private var awaitingFullQueue = false
    private var isApplyingRestoredQueue = false
    /// Whether anything has published since the last `republishForExpandIfNeeded()` — i.e. whether
    /// a view mounted at opacity 0 could have missed an update.
    private var needsExpandRepublish = false

    /// Bounds how many times `recoverFromPlaybackFailure(error:)` will retry the *same* song
    /// before giving up on it — see that method. Reset whenever the failing track differs from
    /// `retryingTrackId`, so each song gets its own fresh budget.
    private var streamFailureRetryPolicy = RemoteStreamFailureRetryPolicy()
    private var retryingTrackId: String?

    init(client: SubsonicClient = .shared) {
        self.client = client
        restorePersistedState()
        subscribeToEngine()
        objectWillChange
            .sink { [weak self] in self?.needsExpandRepublish = true }
            .store(in: &subscriptions)
        // Lock-screen/Control Center plumbing isn't needed for the first frame: registering the
        // remote commands and publishing Now Playing info are IPC-heavy, and used to run
        // synchronously here, on the main thread, before anything was on screen.
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            configureRemoteCommandCenter()
            updateNowPlayingInfo()
        }
        // Eagerly, so an already-cached track (from an earlier session) resolves correctly the
        // very first time it's tapped, rather than only after some other download happens to run
        // first and trigger this as a side effect — see `GaplessCacheService.preload()`.
        Task(priority: .utility) { await GaplessCacheService.shared.preload() }
        // Sweeps leftover ephemeral temp files from a previous launch that was killed before its
        // own cleanup ran — unconditional, regardless of the current "Keep cached for" setting,
        // since the user may have switched away from "Never" since the last launch.
        Task(priority: .utility) { await EphemeralGaplessCacheService.shared.cleanupOrphanedFiles() }
        // Sends any scrobbles left pending from an earlier session, and again whenever the device
        // comes back online (`ScrobbleService` itself retries on a timer for "online but the
        // server's down").
        Task(priority: .utility) { await ScrobbleService.shared.flush() }
        NetworkMonitor.shared.$isOnline
            .removeDuplicates()
            .filter { $0 }
            .sink { _ in Task { await ScrobbleService.shared.flush() } }
            .store(in: &subscriptions)
        // Same reasoning, but for real downloads: `DownloadStore.shared` (which is what actually
        // populates `LocalDownloadIndex`) is otherwise only ever referenced from SwiftUI views —
        // referencing it here is what makes it exist at all in a session that never visits one of
        // those screens before starting playback.
        _ = DownloadStore.shared
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.isPlaying, let exact = self.engine.exactTime { self.currentTime = exact }
                self.persistState()
            }
        }
        // A change published just before the app left the foreground (a play/pause tap right
        // before going Home, a lock-screen toggle while suspended, ...) can have its SwiftUI update
        // dropped, leaving views that read this object — the expanded player's transport buttons,
        // notably — showing the old state until something else happens to change. Republishing on
        // activation makes every observer re-read the current values.
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.objectWillChange.send() }
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            Task { @MainActor in self?.handleInterruption(notification) }
        }
    }

    /// Republishes for the expanded player's chrome — which sits mounted at opacity 0 while
    /// collapsed, where an update SwiftUI dropped would otherwise only show, visibly, inside the
    /// expand animation — but only if something has actually published since the last time. An
    /// unconditional republish on every tap invalidated every observer of this object (and
    /// rebuilt the queue list) on the first frame of the morph, even when nothing had changed.
    func republishForExpandIfNeeded() {
        guard needsExpandRepublish else { return }
        objectWillChange.send()
        // The send above publishes, which sets the flag again through the sink in `init`.
        needsExpandRepublish = false
    }

    private func subscribeToEngine() {
        // Ends the timing of a track load — see `PerfLog`.
        isAdvancingPublisher
            .filter { $0 }
            .sink { [weak self] _ in
                PerfLog.audioStarted(source: self?.playbackSource.map { String(describing: $0) } ?? "unknown")
            }
            .store(in: &subscriptions)
        engine.$currentTime
            // Not the value it starts with, which `@Published` hands to a new subscriber at once:
            // the engine hasn't played anything, and its 0 would replace the position restored
            // from the last session.
            .dropFirst()
            .sink { [weak self] time in self?.handleTimeUpdate(time) }
            .store(in: &subscriptions)
        engine.$duration
            .sink { [weak self] duration in
                guard let self, duration > 0 else { return }
                self.duration = duration
            }
            .store(in: &subscriptions)
        engine.$isPlaying
            .sink { [weak self] isPlaying in
                guard let self, self.isPlaying != isPlaying else { return }
                self.isPlaying = isPlaying
            }
            .store(in: &subscriptions)
        // Keeps `isCurrentTrackStarred` (and the lock screen's "favorite" toggle) in sync with
        // every star/unstar change — including ones made elsewhere, like `AlbumView` or
        // `SongsListView` starring a track that happens to be the one currently playing.
        // Reads the overrides straight from this sink's payload rather than re-reading
        // `starStore.overrides` afterward: `@Published` publishes from `willSet`, so a
        // synchronous re-read from inside this closure would still see the pre-update
        // dictionary, flipping `isCurrentTrackStarred` to the opposite of what was just set.
        starStore.$overrides
            .sink { [weak self] overrides in
                guard let self, let track = self.currentTrack else { return }
                let starred = overrides[track.id.raw] ?? track.isStarred
                if self.isCurrentTrackStarred != starred { self.isCurrentTrackStarred = starred }
                self.updateNowPlayingFeedback()
            }
            .store(in: &subscriptions)
        engine.onTrackFinished = { [weak self] handedOffGapless in
            Task { @MainActor in self?.handleTrackFinishedNaturally(handedOffGapless: handedOffGapless) }
        }
        engine.onPlaybackFailed = { [weak self] error in
            Task { @MainActor in self?.recoverFromPlaybackFailure(error: error) }
        }
        // Once the upcoming track's `StreamCacheService` file lands, the player gets that in place
        // of the live stream. A turn of the run loop later: `@Published` announces from `willSet`.
        StreamCacheStatus.shared.$cachedURLs
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.preferCachedNextItem() }
            .store(in: &subscriptions)
        // Once the upcoming track's gapless-cache download lands, preload it — this is what
        // actually delivers a gapless transition for a cached track, since `prepareNextItem()`
        // itself only kicks off the download (see its doc comment).
        GaplessCacheStatus.shared.$cachedEntries
            .sink { [weak self] entries in
                guard let self, let nextIndex = upcomingIndex(afterFinishing: true) else { return }
                let nextTrack = queue[nextIndex]
                guard let entry = entries[nextTrack.id.raw] else { return }
                if gaplessCachingSongId == nextTrack.id.raw {
                    gaplessCachingSongId = nil
                }
                guard gaplessPreloadedIndex == nil, heldBackPreparation == nil,
                      isGaplessCacheEntry(entry, validFor: nextTrack)
                else { return }
                guard engine.preloadForGapless(url: entry.url) else { return }
                notePreloaded(at: nextIndex)
                gaplessPreloadedSource = .gaplessCache
            }
            .store(in: &subscriptions)
    }

    /// The system pauses output itself for the duration of an interruption (a phone call, Siri,
    /// another app taking audio focus, ...) — without this, nothing here ever finds out, so
    /// `isPlaying`/the lock screen keep claiming playback is active while it's actually silent,
    /// and nothing resumes it once the interruption is over.
    private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue)
        else { return }
        switch type {
        case .began:
            wasPlayingBeforeInterruption = isPlaying
            pause()
        case .ended:
            defer { wasPlayingBeforeInterruption = false }
            let optionsValue = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            guard wasPlayingBeforeInterruption,
                  AVAudioSession.InterruptionOptions(rawValue: optionsValue).contains(.shouldResume)
            else { return }
            // Same reasoning as `configureAudioSessionIfNeeded`: move the blocking reactivation
            // off the main thread, and only resume once it's actually done.
            Task.detached(priority: .userInitiated) { [weak self] in
                try? AVAudioSession.sharedInstance().setActive(true)
                await self?.resume()
            }
        @unknown default:
            break
        }
    }

    /// Starts streaming the track at `index` in `newQueue`. Tracks before it become playback
    /// history (reachable via `previous()`); tracks after it play next — e.g. pass an album's
    /// full track list and the tapped track's index to queue the rest of the album.
    ///
    /// `fromPlaylist` records that the queue came from a playlist, so "Scrobble from playlists"
    /// can exclude its plays. It describes the queue's origin and stays put through
    /// `playNext`/`addToQueue`; only starting a new queue replaces it. `sourceName` is the album or
    /// playlist's name, for display. `origin` is which list it was started from.
    func play(
        queue newQueue: [Child],
        startAt index: Int,
        fromPlaylist: Bool = false,
        sourceName: String? = nil,
        origin: QueueOrigin = .other
    ) {
        guard newQueue.indices.contains(index) else { return }
        currentRadioStation = nil
        // A shuffle that was this queue's alone ends with it.
        if isShuffled, shuffleBelongsToQueue {
            isShuffled = false
            unshuffledQueue = []
            shuffleBelongsToQueue = false
            persistShuffle()
        }
        // With shuffle on, the new queue plays shuffled too: the track it starts from first, the
        // rest of it in a random order.
        if isShuffled {
            unshuffledQueue = newQueue
            queue = Self.shuffledUpcoming(of: newQueue, after: index)
            persistShuffle()
        } else {
            queue = newQueue
        }
        beginQueue(at: index, fromPlaylist: fromPlaylist, sourceName: sourceName, origin: origin)
    }

    /// What a screen's shuffle button does: plays `newQueue` in a random order from a random song,
    /// with the queue's shuffle button on. Switching that off puts the songs in the order `newQueue`
    /// was given in, from where the song that's playing then is in it.
    func playShuffled(
        queue newQueue: [Child],
        fromPlaylist: Bool = false,
        sourceName: String? = nil,
        origin: QueueOrigin = .other
    ) {
        guard !newQueue.isEmpty else { return }
        currentRadioStation = nil
        unshuffledQueue = newQueue
        isShuffled = true
        shuffleBelongsToQueue = true
        queue = newQueue.shuffled()
        persistShuffle()
        beginQueue(at: 0, fromPlaylist: fromPlaylist, sourceName: sourceName, origin: origin)
    }

    /// Starts playing the track at `index` of the `queue` that was just set.
    private func beginQueue(at index: Int, fromPlaylist: Bool, sourceName: String?, origin: QueueOrigin) {
        didStopRadio = false
        isPlaylistQueue = fromPlaylist
        queueSourceName = sourceName
        queueOrigin = origin
        currentIndex = index
        clearGaplessPreload()
        loadCurrentItem(autoplay: true)
    }

    func togglePlayPause() {
        isPlaying ? pause() : resume()
    }

    /// `togglePlayPause()` for a button that animates. Where the toggle takes at once, `show` is told
    /// which way it goes before any of the work is done, which may hold up the main thread. Where it
    /// doesn't — the first play after a launch loads the song first — it isn't, and the button goes
    /// by `isPlaying`.
    func togglePlayPause(showing show: (_ playing: Bool) -> Void) {
        if isPlaying || hasLoadedItem || isRewound { show(!isPlaying) }
        togglePlayPause()
    }

    func next() {
        guard currentIndex != nil else { return }
        guard let nextIndex = upcomingIndex(afterFinishing: false) else {
            finishQueue()
            return
        }
        moveCurrent(to: nextIndex)
        clearGaplessPreload()
        loadSkippedToItem()
    }

    /// Where the queue goes on from the current track: the next one, and — with the queue set to
    /// repeat — back to the first one after the last. `afterFinishing`: the track has played to
    /// its end (rather than being skipped), when repeating the track means playing it again. `nil`
    /// when the queue is over.
    private func upcomingIndex(afterFinishing: Bool) -> Int? {
        guard let currentIndex else { return nil }
        if afterFinishing, repeatMode == .one { return currentIndex }
        let next = currentIndex + 1
        if queue.indices.contains(next) { return next }
        return repeatMode == .all && !queue.isEmpty ? 0 : nil
    }

    func previous() {
        guard let currentIndex else { return }
        // Scrubbed past the first few seconds: restart the current track, like most players.
        if currentTime > 3 {
            seek(to: 0)
            return
        }
        let previousIndex = currentIndex - 1
        if queue.indices.contains(previousIndex) {
            moveCurrent(to: previousIndex)
            clearGaplessPreload()
            loadSkippedToItem()
        } else {
            seek(to: 0)
        }
    }

    /// Inserts `track` right after the currently playing one, so it plays next — or starts
    /// playing it immediately if nothing is queued yet.
    func playNext(_ track: Child) {
        guard let currentIndex else {
            play(queue: [track], startAt: 0)
            return
        }
        queue.insert(track, at: currentIndex + 1)
        // Whatever was preloaded (if anything) was built for whatever used to sit at
        // `currentIndex + 1`, which has now shifted one slot later — rebuild it against the
        // newly-inserted track.
        refreshNextItem()
        persistState()
    }

    /// Appends `track` to the end of the queue — or starts playing it immediately if nothing is
    /// queued yet.
    func addToQueue(_ track: Child) {
        guard currentIndex != nil else {
            play(queue: [track], startAt: 0)
            return
        }
        queue.append(track)
        // The queue may have just been exhausted (nothing left to prepare), in which case this
        // newly-appended track is now the one that should be buffering ahead of time — or, with
        // the queue repeating, what was buffering (the queue's first track) isn't what plays next
        // any more.
        if gaplessPreloadedIndex != upcomingIndex(afterFinishing: true) {
            refreshNextItem()
        }
        persistState()
    }

    /// Moves a track within the up-next portion of the queue — the part after the currently
    /// playing track — from one position to another, both counted from zero directly after
    /// `currentIndex`. Used by the queue list's drag-to-reorder handle: dragging a row up moves
    /// it earlier in the queue (it plays sooner), dragging it down moves it later.
    func moveQueueItem(fromUpcomingIndex source: Int, toUpcomingIndex destination: Int) {
        guard let currentIndex, source != destination else { return }
        let base = currentIndex + 1
        let sourceIndex = base + source
        let destinationIndex = base + destination
        guard queue.indices.contains(sourceIndex), queue.indices.contains(destinationIndex) else { return }
        // One assignment to `queue`, not two separate mutations: each write to this `@Published`
        // property fans out to every view holding `PlayerManager.shared` as an `@ObservedObject`
        // (roughly a dozen, app-wide) — halving the publish count per swap halves that redundant
        // re-render fan-out during a drag, where this gets called repeatedly.
        var newQueue = queue
        let track = newQueue.remove(at: sourceIndex)
        newQueue.insert(track, at: destinationIndex)
        queue = newQueue
        if source == 0 || destination == 0 {
            refreshNextItem()
        }
        persistState()
    }

    /// Starts playing a track from the up-next portion of the queue — counted from zero directly
    /// after `currentIndex` — skipping the ones before it: they, like the track that was playing,
    /// become playback history (reachable via `previous()`), and the queue's order is untouched.
    /// Used by the queue list's tap on a row.
    func playUpcoming(atUpcomingIndex index: Int) {
        guard let currentIndex else { return }
        let queueIndex = currentIndex + 1 + index
        guard queue.indices.contains(queueIndex) else { return }
        moveCurrent(to: queueIndex)
        clearGaplessPreload()
        loadCurrentItem(autoplay: true)
    }

    /// Removes a track from the up-next portion of the queue — the part after the currently
    /// playing track — counted from zero directly after `currentIndex`. Used by the queue list's
    /// swipe-to-delete.
    func removeFromQueue(atUpcomingIndex index: Int) {
        guard let currentIndex else { return }
        let queueIndex = currentIndex + 1 + index
        guard queue.indices.contains(queueIndex) else { return }
        queue.remove(at: queueIndex)
        if index == 0 {
            refreshNextItem()
        }
        persistState()
    }

    /// Follows a song being removed from a playlist: takes that instance of it — repeat
    /// `occurrence` of `songId`, see `Child.occurrence` — out of the queue, and renumbers the later
    /// repeats of it so the playing entry still matches its row. If it's the playing instance that
    /// went, playback skips on to the song after it, as `next()` would. Only a queue that was
    /// started from this playlist is numbered by it.
    func playlistSongRemoved(songId: FlexibleID, occurrence: Int, fromPlaylist playlistId: String) {
        guard queueOrigin == .playlist(playlistId), !awaitingFullQueue else { return }

        func isRemoved(_ track: Child) -> Bool {
            track.id == songId && track.occurrence == occurrence
        }
        func remaining(_ tracks: [Child]) -> [Child] {
            tracks.compactMap { track in
                guard track.id == songId, let number = track.occurrence else { return track }
                if number == occurrence { return nil }
                var track = track
                if number > occurrence { track.occurrence = number - 1 }
                return track
            }
        }

        let updated = remaining(queue)
        guard updated != queue else { return }
        unshuffledQueue = remaining(unshuffledQueue)

        guard let oldIndex = currentIndex, queue.indices.contains(oldIndex) else {
            queue = updated
            persistState()
            return
        }
        let removedCurrent = isRemoved(queue[oldIndex])
        // Where the current track — or, if it's the one that went, the song after it — now is.
        let newIndex = oldIndex - queue[..<oldIndex].filter(isRemoved).count
        queue = updated

        if !removedCurrent {
            currentIndex = newIndex
            refreshNextItem()
            persistState()
        } else if updated.indices.contains(newIndex) {
            currentIndex = newIndex
            clearGaplessPreload()
            loadCurrentItem(autoplay: true)
            persistState()
        } else if repeatMode == .all, !updated.isEmpty {
            currentIndex = 0
            clearGaplessPreload()
            loadCurrentItem(autoplay: true)
            persistState()
        } else {
            finishQueue()
        }
        persistShuffle()
    }

    // MARK: - Shuffle and repeat

    /// Shuffles the up-next part of the queue — the tracks after the current one, which plays on —
    /// or, if it's shuffled already, puts the queue back in the order it was in.
    func toggleShuffle() {
        // Only the current track is in the queue until the rest has been read back (see
        // `restorePersistedState()`).
        guard !awaitingFullQueue else { return }
        if isShuffled {
            unshuffleQueue()
        } else {
            shuffleQueue()
        }
        persistShuffle()
    }

    /// Off, then the queue repeating, then the current track repeating, then off again.
    func cycleRepeatMode() {
        repeatMode = switch repeatMode {
        case .off: .all
        case .all: .one
        case .one: .off
        }
        UserDefaults.standard.set(repeatMode.rawValue, forKey: Self.repeatModeKey)
        // What plays after the current track is not what was preloaded.
        refreshNextItem()
    }

    private func shuffleQueue() {
        unshuffledQueue = queue
        isShuffled = true
        shuffleBelongsToQueue = false
        guard let currentIndex else { return }
        let shuffled = Self.shuffledUpcoming(of: queue, after: currentIndex)
        guard shuffled != queue else { return }
        queue = shuffled
        refreshNextItem()
        persistState()
    }

    /// The queue as it was before it was shuffled, from where the current track now is in it: the
    /// tracks that are still in the queue in their old order, and any that were added since after
    /// them. The track that's playing keeps playing.
    private func unshuffleQueue() {
        let original = unshuffledQueue
        unshuffledQueue = []
        isShuffled = false
        shuffleBelongsToQueue = false
        guard let currentIndex, !original.isEmpty else { return }
        // Each track of the queue takes the first place that's left for its id in the old order —
        // a track in the queue twice has two.
        var places: [String: [Int]] = [:]
        for (place, track) in original.enumerated() { places[track.id.raw, default: []].append(place) }
        var placed: [(place: Int, index: Int)] = []
        var added: [Int] = []
        for (index, track) in queue.enumerated() {
            if var open = places[track.id.raw], !open.isEmpty {
                placed.append((open.removeFirst(), index))
                places[track.id.raw] = open
            } else {
                added.append(index)
            }
        }
        placed.sort { $0.place < $1.place }
        let order = placed.map(\.index) + added
        guard let newCurrent = order.firstIndex(of: currentIndex) else { return }
        let restored = order.map { queue[$0] }
        guard restored != queue else { return }
        queue = restored
        self.currentIndex = newCurrent
        refreshNextItem()
        persistState()
    }

    /// `queue` with the tracks after `index` in a random order (a different one, if there's a
    /// choice).
    private static func shuffledUpcoming(of queue: [Child], after index: Int) -> [Child] {
        guard queue.indices.contains(index) else { return queue }
        let upcoming = Array(queue[(index + 1)...])
        guard upcoming.count > 1 else { return queue }
        var shuffled = upcoming.shuffled()
        if shuffled == upcoming { shuffled = upcoming.shuffled() }
        return Array(queue[...index]) + shuffled
    }

    private static let shuffleKey = "PlayerManager.isShuffled"
    private static let shuffleBelongsToQueueKey = "PlayerManager.shuffleBelongsToQueue"
    private static let repeatModeKey = "PlayerManager.repeatMode"
    /// The queue as it was before shuffling, for putting it back after a relaunch.
    private static let unshuffledQueueStore = QueueStore(
        fileURL: QueueStore.defaultFileURL.deletingLastPathComponent().appendingPathComponent("PlayerQueueUnshuffled.json")
    )

    private func persistShuffle() {
        UserDefaults.standard.set(isShuffled, forKey: Self.shuffleKey)
        UserDefaults.standard.set(shuffleBelongsToQueue, forKey: Self.shuffleBelongsToQueueKey)
        let original = unshuffledQueue
        let shuffled = isShuffled
        Task(priority: .utility) {
            if shuffled {
                await Self.unshuffledQueueStore.save(queue: original)
            } else {
                await Self.unshuffledQueueStore.clear()
            }
        }
    }

    /// Starts streaming `station` live, replacing whatever was playing. Radio has no queue,
    /// duration or seeking, and is never scrobbled or cached — see `isRadio`.
    func playRadio(_ station: InternetRadioStation) {
        guard URL(string: station.streamUrl) != nil else { return }
        configureAudioSessionIfNeeded()
        scrobbleSongId = nil
        queue = []
        queueSourceName = nil
        queueOrigin = .other
        currentIndex = nil
        isPlaylistQueue = false
        clearGaplessPreload()
        skipLoadTask?.cancel()
        dropHeldBackPreparation()
        currentRadioStation = station
        duration = 0
        currentTime = 0
        playbackSource = nil
        audioFormatInfo = nil
        isLoadingAudioFormat = false
        isBuffering = false
        startRadioStream(station)
        updateArtworkURL()
        updateNowPlayingInfo()
    }

    /// (Re)connects to `station`'s live stream — also how a paused station resumes, since
    /// unpausing would replay the stale buffered audio instead of jumping back to live.
    private func startRadioStream(_ station: InternetRadioStation) {
        guard let url = URL(string: station.streamUrl) else { return }
        hasLoadedItem = true
        engine.play(url: url)
        engine.setReplayGainVolume(Float(min(ReplayGainSettings.untaggedLinearGain, 1)))
    }

    /// Stops playback and empties the player if the station with `stationId` is the one on it,
    /// playing or paused — for when that station has been deleted.
    func stopRadio(ifPlaying stationId: FlexibleID) {
        guard currentRadioStation?.id == stationId else { return }
        engine.stop()
        hasLoadedItem = false
        currentRadioStation = nil
        didStopRadio = true
        updateArtworkURL()
        updateNowPlayingInfo()
    }

    func seek(to time: TimeInterval) {
        guard !isRadio else { return }
        let clamped = min(max(time, 0), duration)
        currentTime = clamped
        engine.seek(to: clamped)
        updateNowPlayingPlaybackState()
        persistState()
    }

    /// Stars/unstars the current track via the shared `StarStore` — used by `PlayerView`'s star
    /// button and the lock screen / Control Center "favorite" toggle, so both stay in sync and do
    /// the same thing. `isCurrentTrackStarred` picks up the result via the `starStore.$overrides`
    /// subscription in `subscribeToEngine()`, same as any other star change from `AlbumView` or
    /// `SongsListView`.
    func toggleStarred() {
        guard let track = currentTrack else { return }
        starStore.toggleStarred(track)
    }

    // MARK: - Playback control

    private func resume() {
        if let station = currentRadioStation {
            startRadioStream(station)
            updateNowPlayingPlaybackState()
            return
        }
        guard currentTrack != nil else { return }
        guard hasLoadedItem else {
            // The queue played out, with everything already read: no waiting.
            if isRewound {
                loadCurrentItem(autoplay: true, startTime: currentTime)
                return
            }
            // Lazily restored from a previous session: nothing's been streamed yet, so build the
            // item now and pick up from the restored `currentTime`. First, explicitly wait for
            // both the gapless-cache and downloads indexes to load (each kicked off in init(),
            // but not awaited there) — without this, a Play tap landing right after launch can
            // race those still-suspended Tasks and resolve this track's URL before either index
            // is actually populated, streaming live even though it's genuinely downloaded/cached.
            // Both are cheap once already finished elsewhere (idempotent, guarded/re-readable).
            Task {
                await GaplessCacheService.shared.preload()
                await EphemeralGaplessCacheService.shared.cleanupOrphanedFiles()
                await DownloadStore.shared.reload()
                loadCurrentItem(autoplay: true, startTime: currentTime)
            }
            return
        }
        engine.resume()
        updateNowPlayingPlaybackState()
        persistState()
    }

    /// Pauses playback; the sleep timer's end too (`SleepTimer`).
    func pause() {
        SleepTimer.shared.cancelWaitingForSongEnd()
        guard hasLoadedItem, isPlaying else { return }
        PerfLog.trackLoadCancelled()
        // Where the song really is, not where it was at the last update: a pause is where it's
        // picked up from — the lyrics' dots too — including after a relaunch.
        if let exact = engine.exactTime { currentTime = exact }
        engine.pause()
        updateNowPlayingPlaybackState()
        persistState()
    }

    /// Reached the end of the queue: rewind to the first track and stop, like Apple Music.
    ///
    /// The first track is shown at once, and its audio loaded a moment later (`rewoundLoadDelay`),
    /// or when Play comes first. Loaded here, it put an item into the audio player and lined up the
    /// next one, as the screen changed songs, and the player's callbacks held up the main thread then.
    private func finishQueue() {
        clearGaplessPreload()
        skipLoadTask?.cancel()
        dropHeldBackPreparation()
        nextItemRefreshTask?.cancel()
        engine.stop()
        hasLoadedItem = false
        guard let first = queue.first else {
            currentIndex = nil
            persistState()
            return
        }
        currentIndex = 0
        isRewound = true
        duration = TimeInterval(first.duration ?? 0)
        currentTime = 0
        audioFormatInfo = nil
        isLoadingAudioFormat = false
        updateArtworkURL()
        updateNowPlayingInfo()
        updateNowPlayingPlaybackState()
        persistState()
        skipLoadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.rewoundLoadDelay)
            // Not if a load of any kind has come first: it cancels this one.
            guard !Task.isCancelled, let self, isRewound else { return }
            loadCurrentItem(autoplay: false, startTime: currentTime)
        }
    }

    // MARK: - Item loading

    /// Resolves `currentTrack` to a playable URL and hands it to `PlayerEngine` — or, while
    /// `GaplessCacheSettings.isEnabled` and nothing playable is cached for it yet, kicks off
    /// `cacheThenPlay(...)` instead, since that setting means the engine is never handed a live
    /// network URL at all: everything it plays has to already be a real local file.
    private func loadCurrentItem(autoplay: Bool, startTime: TimeInterval = 0, afterSkip: Bool = false) {
        isRewound = false
        nextItemRefreshTask?.cancel()
        skipLoadTask?.cancel()
        dropHeldBackPreparation()
        configureAudioSessionIfNeeded()
        guard let track = currentTrack else {
            isPlaying = false
            return
        }
        if autoplay { PerfLog.trackLoadStarted() } else { PerfLog.trackLoadCancelled() }
        // A reconnect after a playback failure reloads the same track mid-way (`startTime > 0`)
        // — that's the same listen, so keep accumulating rather than starting over.
        if startTime == 0 || scrobbleSongId != track.id.raw {
            beginScrobbleTracking(for: track)
        }
        if usesEphemeralGaplessCache {
            // Ephemeral mode keeps a cached file for as long as its track is anywhere in the queue
            // (before or after the current one, so going back or replaying doesn't re-download) —
            // only tracks that have left the queue, i.e. after `play(queue:startAt:)` replaced it,
            // get pruned.
            let keepIds = Set(queue.map { $0.id.raw })
            Task { await EphemeralGaplessCacheService.shared.prune(keeping: keepIds) }
        }
        if let localURL = downloadURL(for: track) {
            pendingCacheSongId = nil
            isBuffering = false
            startPlayback(for: track, url: localURL, source: .downloaded, autoplay: autoplay, startTime: startTime, afterSkip: afterSkip)
            return
        }
        if GaplessCacheSettings.isEnabled {
            if let entry = GaplessCacheStatus.shared.entry(for: track.id.raw), isGaplessCacheEntry(entry, validFor: track) {
                pendingCacheSongId = nil
                isBuffering = false
                if usesEphemeralGaplessCache {
                    Task { await EphemeralGaplessCacheService.shared.touch(songId: track.id.raw) }
                } else {
                    Task { await GaplessCacheService.shared.touch(songId: track.id.raw) }
                }
                startPlayback(for: track, url: entry.url, source: .gaplessCache, autoplay: autoplay, startTime: startTime, afterSkip: afterSkip)
                return
            }
            cacheThenPlay(track: track, autoplay: autoplay, startTime: startTime)
            return
        }
        guard let url = try? streamURL(for: track) else {
            isPlaying = false
            return
        }
        startPlayback(for: track, url: url, source: .stream, autoplay: autoplay, startTime: startTime, afterSkip: afterSkip)
    }

    /// Loads the song a skip has landed on — at once, for a skip by itself. In a run of them (see
    /// `SkipPace`) each song is only shown, and the audio of the one it comes to is loaded when the
    /// presses stop: putting a song into the audio player and taking it out again at every press held
    /// up the main thread, and the screen stuttered. Off screen (the lock screen, headphones) it
    /// loads at once, as there is nothing to stutter, and an app that's gone quiet back there may not
    /// be kept running.
    private func loadSkippedToItem() {
        guard let wait = skipPace.note(), UIApplication.shared.applicationState != .background,
              let track = currentTrack
        else {
            loadCurrentItem(autoplay: true, afterSkip: true)
            return
        }
        nextItemRefreshTask?.cancel()
        skipLoadTask?.cancel()
        dropHeldBackPreparation()
        // A download an earlier song of the run was waiting on isn't to start it any more.
        if let waitedFor = pendingCacheSongId {
            pendingCacheSongId = nil
            isBuffering = false
            cancelCaching(songId: waitedFor)
        }
        engine.unload()
        // As good as loaded: pause, play and seek are taken meanwhile, and heeded by the load.
        hasLoadedItem = true
        duration = TimeInterval(track.duration ?? 0)
        currentTime = 0
        audioFormatInfo = nil
        isLoadingAudioFormat = true
        updateArtworkURL()
        updateNowPlayingInfo()
        persistState()
        skipLoadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self, currentTrack?.id == track.id else { return }
            // Playing, unless it's been paused meanwhile; from the start, unless it's been sought.
            loadCurrentItem(autoplay: isPlaying, startTime: currentTime, afterSkip: true)
        }
    }

    /// `prepareNextItem()` for after a skip: the next song's cover is got ready at once, so that
    /// another skip still shows it, but its audio only if this song is stayed with a moment. Queued
    /// at once and taken out again at the next skip, it added to what each skip held the screen up by
    /// — at a skip a second, a fifth of it.
    private func prepareNextItemLater() {
        dropHeldBackPreparation()
        guard let next = upcomingIndex(afterFinishing: true) else { return }
        prepareArtwork(for: queue[next])
        heldBackPreparation = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.preparationHoldBack)
            guard !Task.isCancelled, let self else { return }
            heldBackPreparation = nil
            prepareNextItem()
        }
    }

    private func dropHeldBackPreparation() {
        heldBackPreparation?.cancel()
        heldBackPreparation = nil
    }

    private func cancelCaching(songId: String) {
        if usesEphemeralGaplessCache {
            Task { await EphemeralGaplessCacheService.shared.cancelInFlight(songId: songId) }
        } else {
            Task { await GaplessCacheService.shared.cancel(songId: songId) }
        }
    }

    /// The actual "give this URL to `PlayerEngine` and start/prepare playback" step, shared by
    /// every `loadCurrentItem(...)` outcome — a URL that was already sitting there ready
    /// (download, valid gapless-cache entry, or a live stream when caching is disabled) as well
    /// as the "just finished caching it" continuation from `cacheThenPlay(...)` below.
    private func startPlayback(
        for track: Child, url: URL, source: PlaybackSource, autoplay: Bool, startTime: TimeInterval, afterSkip: Bool = false
    ) {
        hasLoadedItem = true
        engine.play(url: url)
        if !autoplay {
            engine.pause()
        }
        engine.setReplayGainVolume(replayGainVolume(for: track))

        duration = TimeInterval(track.duration ?? 0)
        currentTime = startTime
        playbackSource = source
        refreshAudioFormatInfo(for: track, matching: url)

        updateArtworkURL()
        updateNowPlayingInfo()
        // Deferred until any seek below completes, rather than run right away regardless —
        // `prepareNextItem()` can insert the next track into `PlayerEngine`'s `AVQueuePlayer`
        // queue (`preloadForGapless`), and doing that while a seek on the just-created current
        // item is still in flight is a plausible trigger for the queue player to stop reliably
        // advancing its own playback rate once it later reaches that preloaded item — surfacing,
        // much later, as "the next track becomes current but plays no audio, and play/pause does
        // nothing." A seek only happens here when resuming a persisted position (effectively:
        // the very first `resume()` after a fresh launch) or during `recoverFromPlaybackFailure`'s
        // reconnect — every other track load passes `startTime: 0` and hits the `else` branch
        // exactly as before.
        if startTime > 0 {
            engine.seek(to: startTime) { [weak self] _ in
                self?.prepareNextItem()
            }
        } else if afterSkip {
            prepareNextItemLater()
        } else {
            prepareNextItem()
        }
        updateNowPlayingPlaybackState()
        persistState()
    }

    /// `GaplessCacheSettings.isEnabled` means `PlayerEngine` never sees a live network URL — a
    /// track with nothing downloaded or already gapless-cached for it has to be fully downloaded
    /// to a real file first. Stops whatever was playing before (rather than letting it run on for
    /// however long the download takes) and shows `isBuffering` until the cached file lands, then
    /// starts playback from it via `startPlayback(...)`.
    ///
    /// A later call for a *different* track (the user skipped away before this one finished)
    /// cancels this download rather than leaving it to run unbounded in the background — see the
    /// `pendingCacheSongId` guard below and its cancellation of the previous id.
    private func cacheThenPlay(track: Child, autoplay: Bool, startTime: TimeInterval) {
        let songId = track.id.raw
        // Already in the middle of caching exactly this track (e.g. the user tapped play/pause
        // again while it was buffering) — let the existing wait finish rather than redundantly
        // tearing down and re-arming the engine for no reason.
        guard pendingCacheSongId != songId else { return }
        guard let liveURL = try? liveStreamURL(for: track) else {
            isPlaying = false
            return
        }
        if let stale = pendingCacheSongId, stale != songId {
            cancelCaching(songId: stale)
        }
        pendingCacheSongId = songId
        isBuffering = true
        engine.stop()
        hasLoadedItem = false
        duration = TimeInterval(track.duration ?? 0)
        currentTime = startTime
        updateArtworkURL()
        updateNowPlayingInfo()
        updateNowPlayingPlaybackState()
        persistState()

        let isTranscode = shouldTranscode(track)
        let format = isTranscode ? TranscodingSettings.format.rawValue : "raw"
        let bitrate = isTranscode ? TranscodingSettings.bitrate.rawValue : 0
        let fallbackExtension = isTranscode ? TranscodingSettings.format.rawValue : (track.suffix ?? "mp3")
        let ephemeral = usesEphemeralGaplessCache
        Task {
            let cachedURL = ephemeral
                ? await EphemeralGaplessCacheService.shared.cacheAndWait(
                    song: track, url: liveURL, format: format, bitrate: bitrate, fallbackExtension: fallbackExtension
                  )
                : await GaplessCacheService.shared.cacheAndWait(
                    song: track, url: liveURL, format: format, bitrate: bitrate, fallbackExtension: fallbackExtension
                  )
            guard pendingCacheSongId == songId else { return }
            pendingCacheSongId = nil
            isBuffering = false
            guard let cachedURL else {
                isPlaying = false
                return
            }
            startPlayback(for: track, url: cachedURL, source: .gaplessCache, autoplay: autoplay, startTime: startTime)
        }
    }

    /// Reads `track`'s real codec/bitrate off whatever `PlayerEngine` just loaded for `url`,
    /// publishing it to `audioFormatInfo` once available — `PlayerView`'s optional audio-info line.
    /// `nil`led out first so a stale reading doesn't linger on screen while the new one loads.
    private func refreshAudioFormatInfo(for track: Child, matching url: URL) {
        audioFormatInfo = nil
        isLoadingAudioFormat = true
        let trackId = track.id.raw
        Task { [weak self] in
            guard let self else { return }
            let info = await self.engine.currentAudioFormat(matching: url)
            guard self.currentTrack?.id.raw == trackId else { return }
            self.audioFormatInfo = info
            self.isLoadingAudioFormat = false
        }
    }

    /// The natural end of the current track — as opposed to an explicit `next()`/`previous()`
    /// tap. If `prepareNextItem()` had already preloaded this next track into `PlayerEngine`'s
    /// `AVQueuePlayer`, it has already performed the seamless handoff internally by the time this
    /// runs (that's what makes the transition gapless) and there's nothing left to load — just
    /// bookkeeping. Otherwise (nothing was ready in time), fall back to a fresh load.
    private func handleTrackFinishedNaturally(handedOffGapless: Bool) {
        if isRadio {
            // A live stream shouldn't end; if the server closes it cleanly, just stop.
            engine.pause()
            updateNowPlayingPlaybackState()
            return
        }
        // A sleep timer that's waited for this song to end: the next one is lined up, but not played.
        let stopsAfterThisSong = SleepTimer.shared.consumeSongEnd()
        guard currentIndex != nil else { return }
        nextItemRefreshTask?.cancel()
        finishScrobbleTracking()
        guard let nextIndex = upcomingIndex(afterFinishing: true) else {
            finishQueue()
            return
        }
        moveCurrent(to: nextIndex)

        if handedOffGapless, gaplessPreloadedIndex == nextIndex, gaplessPreloadedTrackID == queue[nextIndex].id.raw {
            gaplessPreloadedIndex = nil
            gaplessPreloadedTrackID = nil
            gaplessPreloadedFromNetwork = false
            let track = queue[nextIndex]
            duration = TimeInterval(track.duration ?? 0)
            currentTime = 0
            beginScrobbleTracking(for: track)
            engine.setReplayGainVolume(replayGainVolume(for: track))
            // The gapless-swap path never re-resolves the URL (it was already handed to the
            // engine back when this was preloaded), so `streamURL(for:)`'s own touch doesn't run
            // for this case — do it here instead, for whichever track just became current.
            if let entry = GaplessCacheStatus.shared.entry(for: track.id.raw), isGaplessCacheEntry(entry, validFor: track) {
                if usesEphemeralGaplessCache {
                    Task { await EphemeralGaplessCacheService.shared.touch(songId: track.id.raw) }
                } else {
                    Task { await GaplessCacheService.shared.touch(songId: track.id.raw) }
                }
            }
            playbackSource = gaplessPreloadedSource
            gaplessPreloadedSource = nil
            if let url = engine.currentPlaybackURL {
                refreshAudioFormatInfo(for: track, matching: url)
            }
            updateArtworkURL()
            updateNowPlayingInfo()
            prepareNextItem()
            if stopsAfterThisSong {
                // The engine has already begun the next song; take it back to its start, paused.
                engine.pause()
                engine.seek(to: 0)
            }
            updateNowPlayingPlaybackState()
            persistState()
        } else {
            clearGaplessPreload()
            loadCurrentItem(autoplay: !stopsAfterThisSong)
        }
    }

    /// A stream failed mid-playback (e.g. a transient network hiccup, or the server closing an
    /// idle connection partway through — this can happen well into a live-transcoded track, not
    /// just at a transition) — without this, nothing else happens: `isPlaying` stays true with no
    /// audio and no progress, forever.
    ///
    /// Bounded via `streamFailureRetryPolicy` (ported from Shelv) rather than always retrying: if
    /// the failure isn't a transient network error, or this song has already used its small retry
    /// budget, skip to the next track instead — otherwise a persistent, recurring cause (e.g. a
    /// fixed-duration connection limit somewhere between here and the server) would retry forever,
    /// hitting the exact same failure every time.
    ///
    /// When it does retry, a live-transcoded track with no local copy gets `startTime: 0` instead
    /// of the current position: the reconnect is necessarily a **fresh** transcode (Navidrome has
    /// no "resume this transcode at time X"), and seeking that into a nonzero position is exactly
    /// what produced the reported glitch/restart — an honest restart from 0 is broken but not
    /// corrupted. A raw stream, a download, or a gapless-cache hit can still seek back to
    /// `currentTime` correctly, since a real file (or a plain static stream) genuinely supports
    /// resuming via Range.
    private func recoverFromPlaybackFailure(error: Error?) {
        if let station = currentRadioStation {
            let retryKey = "radio:\(station.id.raw)"
            if retryKey != retryingTrackId {
                streamFailureRetryPolicy.reset()
                retryingTrackId = retryKey
            }
            if streamFailureRetryPolicy.shouldRetry(for: error) {
                startRadioStream(station)
            } else {
                engine.pause()
                updateNowPlayingPlaybackState()
            }
            return
        }
        guard let track = currentTrack else { return }
        if track.id.raw != retryingTrackId {
            streamFailureRetryPolicy.reset()
            retryingTrackId = track.id.raw
        }
        guard streamFailureRetryPolicy.shouldRetry(for: error) else {
            next()
            return
        }
        clearGaplessPreload()
        let hasLocalCopy = downloadURL(for: track) != nil
            || GaplessCacheStatus.shared.entry(for: track.id.raw).map { isGaplessCacheEntry($0, validFor: track) } == true
        let startTime = (!hasLocalCopy && shouldTranscode(track)) ? 0 : currentTime
        loadCurrentItem(autoplay: isPlaying, startTime: startTime)
    }

    /// Codecs that store audio without loss — the only ones worth transcoding under
    /// `TranscodeFileScope.losslessOnly`, since re-encoding an already-lossy file only loses more
    /// quality without the bandwidth win that matters for lossless sources.
    private static let losslessCodecs: Set<String> = ["flac", "alac", "wav", "aiff", "aif", "ape", "wv", "dsf", "dff"]

    private func shouldTranscode(_ track: Child) -> Bool {
        guard TranscodingSettings.isEnabled else { return false }
        if TranscodingSettings.fileScope == .losslessOnly {
            guard let suffix = track.suffix?.lowercased(), Self.losslessCodecs.contains(suffix) else { return false }
        }
        switch TranscodingSettings.network {
        case .both: return true
        case .wifi: return NetworkMonitor.shared.isOnWiFi
        case .cellular: return NetworkMonitor.shared.isOnCellular
        }
    }

    /// The live network URL for `track` per the current streaming transcoding settings — source
    /// quality if transcoding is off, doesn't apply to this file scope, or the current network
    /// doesn't match. Used both as `streamURL(for:)`'s final fallback and as the URL
    /// `StreamCacheService` prefetches ahead of the track boundary.
    private func liveStreamURL(for track: Child) throws -> URL {
        guard shouldTranscode(track) else {
            return try client.streamURL(forId: track.id.raw)
        }
        return try client.streamURL(
            forId: track.id.raw, maxBitRate: TranscodingSettings.bitrate.rawValue, format: TranscodingSettings.format.rawValue
        )
    }

    /// A playable URL for `track`, checked in order: an already-downloaded file, a
    /// `GaplessCacheService` hit (only while the feature is enabled), a prefetched
    /// `StreamCacheService` file, then the live network stream (transcoded per
    /// `TranscodingSettings`).
    private func streamURL(for track: Child) throws -> URL {
        if let localURL = downloadURL(for: track) {
            return localURL
        }
        if GaplessCacheSettings.isEnabled,
           let entry = GaplessCacheStatus.shared.entry(for: track.id.raw), isGaplessCacheEntry(entry, validFor: track) {
            if usesEphemeralGaplessCache {
                Task { await EphemeralGaplessCacheService.shared.touch(songId: track.id.raw) }
            } else {
                Task { await GaplessCacheService.shared.touch(songId: track.id.raw) }
            }
            return entry.url
        }
        if let cachedURL = StreamCacheStatus.shared.url(for: track.id.raw) {
            return cachedURL
        }
        return try liveStreamURL(for: track)
    }

    /// Whether a `GaplessCacheStatus` entry still matches what `track` would currently resolve
    /// to — a settings change (streaming format/bitrate, or transcoding turned off/on) makes an
    /// old entry a stale miss instead of serving the wrong quality.
    private func isGaplessCacheEntry(_ entry: GaplessCacheStatus.Entry, validFor track: Child) -> Bool {
        if shouldTranscode(track) {
            return entry.format == TranscodingSettings.format.rawValue && entry.bitrate == TranscodingSettings.bitrate.rawValue
        }
        return entry.format == "raw"
    }

    /// `track`'s downloaded file, or `nil` if there isn't one (or it's on disk but no longer
    /// trusted for playback — see below). Every `LocalDownloadIndex` lookup used for actual
    /// playback resolution should go through this rather than `LocalDownloadIndex.shared.url(
    /// songId:)` directly, so the validity check below is never accidentally skipped somewhere.
    private func downloadURL(for track: Child) -> URL? {
        guard let entry = LocalDownloadIndex.shared.entry(songId: track.id.raw), isDownloadEntry(entry, validFor: track)
        else { return nil }
        return FileManager.default.fileExists(atPath: entry.path) ? URL(fileURLWithPath: entry.path) : nil
    }

    /// Whether a downloaded file is still trusted for playback. With
    /// `DownloadTranscodingSettings.prioritizeDownloads` on (the default), any download always
    /// wins — matches the app's original behavior, from before this check existed. With it off, a
    /// download only counts if its own format still matches the *current* streaming quality
    /// (`TranscodingSettings`) — same reasoning as `isGaplessCacheEntry` above, just against the
    /// download-format fields `DownloadRecord`/`LocalDownloadIndex.Entry` carry instead. A `nil`
    /// `format` (a download made before that field existed) is always trusted — there's nothing
    /// on record to compare against.
    private func isDownloadEntry(_ entry: LocalDownloadIndex.Entry, validFor track: Child) -> Bool {
        guard !DownloadTranscodingSettings.prioritizeDownloads, let format = entry.format else { return true }
        if shouldTranscode(track) {
            return format == TranscodingSettings.format.rawValue && entry.bitRate == TranscodingSettings.bitrate.rawValue
        }
        return format == "raw"
    }

    /// The player-wide volume for `track`'s ReplayGain adjustment. Applied via
    /// `PlayerEngine.setReplayGainVolume` rather than a per-item `AVAudioMix`: an audio mix needs
    /// the item's audio track loaded asynchronously before it takes effect, and in practice
    /// that's too easy to lose the race against playback starting — even building the item a
    /// whole track ahead of time (`prepareNextItem`) wasn't reliably enough lead time. The
    /// engine's volume takes effect synchronously and instantly, at the cost of only being able
    /// to attenuate: values above 1 are clamped to no change, since this can't express a boost
    /// the way a mix could.
    private func replayGainVolume(for track: Child) -> Float {
        Float(min(ReplayGainSettings.linearGain(for: track), 1))
    }

    /// Gets the next track ready for a gapless transition: hands `PlayerEngine` its file — a
    /// download, or `StreamCacheService`'s copy — to preload into its `AVQueuePlayer`. With
    /// neither there yet, it starts the `StreamCacheService` download and waits for the file;
    /// only in the song's last seconds, or offline, is the live stream queued instead.
    ///
    /// A live-transcoded stream is generated on the fly for one request and can't be paused and
    /// resumed, so queued far ahead it could sit idle long enough to go stale — audible as a
    /// glitch at the transition. Waiting for the file keeps that to the fallback.
    /// `GaplessCacheSettings.isEnabled` ("Cache upcoming track") never queues a stream at all:
    /// `prepareNextItemViaGaplessCache` below only preloads a finished local file.
    private func prepareNextItem() {
        guard let currentIndex, let nextIndex = upcomingIndex(afterFinishing: true),
              gaplessPreloadedIndex != nextIndex
        else { return }
        let nextTrack = queue[nextIndex]
        prepareArtwork(for: nextTrack)

        if GaplessCacheSettings.isEnabled {
            prepareNextItemViaGaplessCache(nextTrack, at: nextIndex)
            return
        }

        let downloadFileURL = downloadURL(for: nextTrack)
        let localURL = downloadFileURL ?? StreamCacheStatus.shared.url(for: nextTrack.id.raw)

        // Only the current and upcoming track are worth keeping cached — without this, every
        // track prefetched over the course of a long listening session would sit in the cache
        // forever.
        let keepIds = Set([queue[currentIndex].id.raw, nextTrack.id.raw])
        Task { await StreamCacheService.shared.trim(keeping: keepIds) }

        if localURL == nil, let liveURL = try? liveStreamURL(for: nextTrack) {
            Task {
                await StreamCacheService.shared.prefetch(
                    songId: nextTrack.id.raw, url: liveURL, codec: nextTrack.suffix ?? "", bitrate: 0
                )
            }
            // The file is on its way. Given the live stream now, the player would fetch the same
            // track alongside it — it starts buffering what's queued at once. It gets the file
            // when that lands (`preferCachedNextItem`), or the stream if the song reaches its
            // last seconds first (`handleTimeUpdate` calls this again then).
            if NetworkMonitor.shared.hasNetwork, duration - livePosition > Self.streamFallbackLead { return }
        }

        guard let url = try? streamURL(for: nextTrack) else { return }
        if engine.preloadForGapless(url: url) {
            notePreloaded(at: nextIndex)
            gaplessPreloadedSource = downloadFileURL != nil ? .downloaded : .stream
            gaplessPreloadedFromNetwork = !url.isFileURL
        }
    }

    /// With this much of a song left and the next one's file still not there, the player is given
    /// its live stream instead: time enough for it to buffer a gapless hand-off.
    private static let streamFallbackLead: TimeInterval = 15

    /// Decodes the next track's cover, and the sample its colours are taken from, ahead of the
    /// change — so a skip or the natural hand-off shows them at once, not the previous cover.
    private func prepareArtwork(for track: Child) {
        guard let url = client.cachedCoverArtURL(forId: ArtworkRequest.artworkId(of: track)) else { return }
        Task(priority: .utility) {
            let tiers = [ImageCache.nowPlayingMaxPixelSize, ImageCache.colorSamplingMaxPixelSize]
            for tier in tiers {
                await ImageCache.shared.preload(url, maxPixelSize: tier, allowNetwork: true, paced: false)
            }
        }
    }

    /// The `GaplessCacheSettings.isEnabled` path: caches the upcoming track — raw or transcoded —
    /// to a real file ahead of the boundary, superseding `StreamCacheService`'s lighter, raw-only
    /// prefetch. Only kicks off the download here; the `GaplessCacheStatus.$cachedEntries`
    /// subscription in `subscribeToEngine()` is what actually calls `engine.preloadForGapless`
    /// once it lands, since there's no safe URL to preload until then.
    private func prepareNextItemViaGaplessCache(_ nextTrack: Child, at nextIndex: Int) {
        if let downloadFileURL = downloadURL(for: nextTrack) {
            // This track may have started (or even finished) gapless-caching before its real
            // download landed — now that it's confirmed downloaded, that copy is redundant.
            if gaplessCachingSongId == nextTrack.id.raw { gaplessCachingSongId = nil }
            if usesEphemeralGaplessCache {
                Task { await EphemeralGaplessCacheService.shared.removeIfPresent(songId: nextTrack.id.raw) }
            } else {
                Task { await GaplessCacheService.shared.removeIfPresent(songId: nextTrack.id.raw) }
            }
            guard engine.preloadForGapless(url: downloadFileURL) else { return }
            notePreloaded(at: nextIndex)
            gaplessPreloadedSource = .downloaded
            return
        }
        if let entry = GaplessCacheStatus.shared.entry(for: nextTrack.id.raw), isGaplessCacheEntry(entry, validFor: nextTrack) {
            guard engine.preloadForGapless(url: entry.url) else { return }
            notePreloaded(at: nextIndex)
            gaplessPreloadedSource = .gaplessCache
            return
        }

        guard gaplessCachingSongId != nextTrack.id.raw else { return }
        let ephemeral = usesEphemeralGaplessCache
        if let stale = gaplessCachingSongId {
            if ephemeral {
                Task { await EphemeralGaplessCacheService.shared.cancelInFlight(songId: stale) }
            } else {
                Task { await GaplessCacheService.shared.cancel(songId: stale) }
            }
        }
        guard let url = try? liveStreamURL(for: nextTrack) else {
            gaplessCachingSongId = nil
            return
        }
        let isTranscode = shouldTranscode(nextTrack)
        let format = isTranscode ? TranscodingSettings.format.rawValue : "raw"
        let bitrate = isTranscode ? TranscodingSettings.bitrate.rawValue : 0
        let fallbackExtension = isTranscode ? TranscodingSettings.format.rawValue : (nextTrack.suffix ?? "mp3")
        gaplessCachingSongId = nextTrack.id.raw
        Task {
            if ephemeral {
                await EphemeralGaplessCacheService.shared.enqueue(
                    song: nextTrack, url: url, format: format, bitrate: bitrate, fallbackExtension: fallbackExtension
                )
            } else {
                await GaplessCacheService.shared.enqueue(
                    song: nextTrack, url: url, format: format, bitrate: bitrate, fallbackExtension: fallbackExtension
                )
            }
        }
    }

    private func clearGaplessPreload() {
        gaplessPreloadedIndex = nil
        gaplessPreloadedTrackID = nil
        gaplessPreloadedSource = nil
        gaplessPreloadedFromNetwork = false
    }

    private func notePreloaded(at index: Int) {
        gaplessPreloadedIndex = index
        gaplessPreloadedTrackID = queue[index].id.raw
    }

    /// How long before the end of a track `AVQueuePlayer` is already preparing the one queued
    /// after it. Taking that one out or putting another in then is not free: it blocks the main
    /// thread for a good part of a tenth of a second, and playback stops for about as long — heard,
    /// and seen in the position, as the song jumping back. A little more than the longest of it
    /// that's been measured.
    private static let nextItemPrepareWindow: TimeInterval = 6
    /// How long before the end of the track a swap that's been put off is made: late enough that
    /// the stop falls on the end of the song, early enough for what's put in to be ready.
    private static let nextItemSwapLead: TimeInterval = 0.45
    private var nextItemRefreshTask: Task<Void, Never>?

    /// The track that plays next has changed (the queue was reordered, the repeat mode changed):
    /// what was preloaded is taken back, and what's now next is preloaded.
    ///
    /// Not while it'd be heard: with the track in its last seconds (see `nextItemPrepareWindow`)
    /// the swap is put off until just before it ends, and with the track that's already preloaded
    /// still the next one — a repeat turned on in the middle of the queue, or a shuffle that
    /// happens to keep it — nothing is touched at all.
    private func refreshNextItem() {
        nextItemRefreshTask?.cancel()
        if let next = upcomingIndex(afterFinishing: true), gaplessPreloadedIndex != nil,
           gaplessPreloadedTrackID == queue[next].id.raw {
            gaplessPreloadedIndex = next
            return
        }
        let remaining = duration - livePosition
        guard isPlaying, remaining < Self.nextItemPrepareWindow, remaining > Self.nextItemSwapLead else {
            swapNextItem()
            return
        }
        nextItemRefreshTask = Task { @MainActor [weak self] in
            // Checked again after each wait: the song may have been paused, or sought, meanwhile.
            while let self, !Task.isCancelled, self.isPlaying {
                let remaining = self.duration - self.livePosition
                guard remaining < Self.nextItemPrepareWindow, remaining > Self.nextItemSwapLead else { break }
                try? await Task.sleep(for: .seconds(remaining - Self.nextItemSwapLead))
            }
            guard !Task.isCancelled, let self else { return }
            self.swapNextItem()
        }
    }

    /// The next track's whole file has been downloaded (`StreamCacheService`): the player is
    /// given it — in place of the live stream, if that was queued meanwhile, so the track isn't
    /// fetched further and the hand-off no longer depends on the network.
    ///
    /// A queued stream is only taken out while there's time: once the player may be preparing the
    /// item, taking it out is heard (see `nextItemPrepareWindow`), and the stream is left in.
    private func preferCachedNextItem() {
        guard !GaplessCacheSettings.isEnabled, hasLoadedItem, heldBackPreparation == nil,
              let next = upcomingIndex(afterFinishing: true),
              StreamCacheStatus.shared.url(for: queue[next].id.raw) != nil
        else { return }
        if gaplessPreloadedIndex == nil {
            prepareNextItem()
        } else if gaplessPreloadedFromNetwork, gaplessPreloadedTrackID == queue[next].id.raw,
                  duration - livePosition > Self.nextItemPrepareWindow + 1 {
            swapNextItem()
        }
    }

    private func swapNextItem() {
        engine.cancelGaplessPreload()
        clearGaplessPreload()
        prepareNextItem()
    }

    // MARK: - Scrobbling

    private func beginScrobbleTracking(for track: Child) {
        scrobbleSongId = track.id.raw
        scrobbleDuration = TimeInterval(track.duration ?? 0)
        scrobbleListened = 0
        scrobbleLastTick = nil
        scrobbleStartedAt = nil
        didScrobbleCurrent = false
    }

    /// Adds the time since the previous tick to what's been listened to (ignoring seeks, which
    /// show up as big or negative jumps) and scrobbles as soon as the user's threshold is met.
    /// A threshold of 100% is never met here — it's only checked once the track actually ends,
    /// in `finishScrobbleTracking()`.
    private func trackScrobbleProgress(at time: TimeInterval) {
        defer { scrobbleLastTick = time }
        guard scrobbleSongId != nil, isPlaying, !isBuffering else { return }
        if scrobbleStartedAt == nil { scrobbleStartedAt = Date() }
        if let last = scrobbleLastTick {
            let delta = time - last
            if delta > 0, delta < 2 { scrobbleListened += delta }
        }
        let threshold = ScrobbleSettings.threshold
        guard threshold < 1, !didScrobbleCurrent, ScrobbleSettings.isEnabled else { return }
        if scrobbleListened >= threshold * scrobbleTrackLength { submitScrobble() }
    }

    /// Called when the current track plays to its natural end, before the queue advances: this
    /// is where a 100% threshold is decided, and it also catches a lower threshold whose last
    /// tick was missed. The 2 s of slack covers tick granularity; a real skip or scrub can't
    /// hide inside it.
    private func finishScrobbleTracking() {
        defer { scrobbleSongId = nil }
        let length = scrobbleTrackLength
        guard scrobbleSongId != nil, !didScrobbleCurrent, ScrobbleSettings.isEnabled, length > 0 else { return }
        let threshold = ScrobbleSettings.threshold
        let required = threshold >= 1 ? length - 2 : threshold * length
        if scrobbleListened >= required { submitScrobble() }
    }

    private var scrobbleTrackLength: TimeInterval {
        scrobbleDuration > 0 ? scrobbleDuration : duration
    }

    private func submitScrobble() {
        guard let songId = scrobbleSongId else { return }
        didScrobbleCurrent = true
        if isPlaylistQueue, !ScrobbleSettings.scrobbleFromPlaylists { return }
        let playedAt = scrobbleStartedAt ?? Date()
        Task { await ScrobbleService.shared.submit(songId: songId, playedAt: playedAt) }
    }

    private func handleTimeUpdate(_ time: TimeInterval) {
        currentTime = time
        trackScrobbleProgress(at: time)
        ticksSincePersist += 1
        if ticksSincePersist >= 10 {
            ticksSincePersist = 0
            // Corrects any drift between the real elapsed time and what Control Center is
            // extrapolating on its own from the last rate/elapsed-time update.
            updateNowPlayingPlaybackState()
            persistState()
        }
        // Retry preparing the next item if it wasn't ready right after loading (e.g. a transient
        // network hiccup) — give it another shot as the current track nears its end.
        if gaplessPreloadedIndex == nil, duration > 0, duration - time < Self.streamFallbackLead {
            prepareNextItem()
        }
    }

    private func updateArtworkURL() {
        if let station = currentRadioStation {
            setArtworkURL(station.coverArt.flatMap { try? client.coverArtURL(forId: $0) })
            return
        }
        guard let track = currentTrack else {
            setArtworkURL(nil)
            return
        }
        let artId = track.coverArt ?? track.albumId?.raw ?? track.id.raw
        setArtworkURL(try? client.coverArtURL(forId: artId))
    }

    /// Every signing mints a different URL for the same image (random salt), so a bare assignment
    /// published a "new" `artworkURL` several times per track change — re-rendering every observer
    /// and re-running the palette extraction each time — even though `ImageCache` (which keys on
    /// the URL with the auth items stripped) would load the very same image. Only a URL that
    /// identifies a different image is worth publishing.
    private func setArtworkURL(_ url: URL?) {
        if let url, let current = artworkURL,
           ImageCache.shared.stableKey(for: url) == ImageCache.shared.stableKey(for: current) {
            return
        }
        guard artworkURL != url else { return }
        artworkURL = url
    }

    /// Activating an audio session is a synchronous, "relatively time consuming" call by Apple's
    /// own documentation, which warns against making it from a thread where blocking is a
    /// problem — the main thread. `PlayerManager` is `@MainActor`, so doing this inline here
    /// would do exactly that; `Task.detached` moves the actual system call off the main thread.
    /// Fire-and-forget is safe: this only ever runs once per app launch (guarded below), well
    /// before the engine actually needs to render anything from `loadCurrentItem`'s remaining,
    /// non-trivial (URL resolution, engine setup) work.
    private func configureAudioSessionIfNeeded() {
        guard !didConfigureAudioSession else { return }
        didConfigureAudioSession = true
        Task.detached(priority: .userInitiated) {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try? AVAudioSession.sharedInstance().setActive(true)
        }
    }

    // MARK: - Now Playing / remote control (lock screen, Control Center)

    /// Recomputes `isCurrentTrackStarred` from `StarStore` for whichever track is current right
    /// now — called on every track change and on every store-wide star/unstar change, so this
    /// stays correct however the current track's starred state got updated.
    private func syncCurrentTrackStarredState() {
        guard let track = currentTrack else {
            isCurrentTrackStarred = false
            updateNowPlayingFeedback()
            return
        }
        isCurrentTrackStarred = starStore.isStarred(track)
        updateNowPlayingFeedback()
    }

    private func updateNowPlayingInfo() {
        updateRemoteCommandAvailability()
        if let station = currentRadioStation {
            isCurrentTrackStarred = false
            updateNowPlayingFeedback()
            MPNowPlayingInfoCenter.default().nowPlayingInfo = [
                MPMediaItemPropertyTitle: station.name,
                MPMediaItemPropertyArtist: String(localized: "Live Radio"),
                MPNowPlayingInfoPropertyIsLiveStream: true,
                MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
            ]
            loadNowPlayingArtwork()
            return
        }
        guard let track = currentTrack else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            syncCurrentTrackStarredState()
            return
        }
        syncCurrentTrackStarredState()
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist ?? "",
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if let album = track.album {
            info[MPMediaItemPropertyAlbumTitle] = album
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        loadNowPlayingArtwork()
    }

    /// Updates elapsed time and playback rate together. Control Center doesn't just display
    /// `MPNowPlayingInfoPropertyElapsedPlaybackTime` verbatim — it extrapolates position locally
    /// from that value and `MPNowPlayingInfoPropertyPlaybackRate` as of the last update. Changing
    /// only the rate (e.g. on pause) while leaving a stale elapsed time in place makes it snap
    /// back to whatever position was last recorded there, which is why these two must always be
    /// set together.
    private func updateNowPlayingPlaybackState() {
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        if !isRadio {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        }
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Keeps the lock screen / Control Center "favorite" toggle's filled/outline state in sync
    /// with `isCurrentTrackStarred`.
    private func updateNowPlayingFeedback() {
        MPRemoteCommandCenter.shared().likeCommand.isActive = isCurrentTrackStarred
    }

    private func loadNowPlayingArtwork() {
        guard let artworkURL else { return }
        Task { [weak self] in
            // As many pixels as the screen is wide: the lock screen shows the cover that large.
            let tier = ImageCache.nowPlayingMaxPixelSize
            guard let self, let uiImage = await ImageCache.shared.load(artworkURL, maxPixelSize: tier) else { return }
            await MainActor.run {
                guard self.artworkURL == artworkURL, var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
                info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: uiImage.size) { _ in uiImage }
                MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            }
        }
    }

    /// Radio has no next/previous track, scrubbing or favorite — grey those out on the lock
    /// screen / Control Center while it's playing, and restore them for normal tracks.
    private func updateRemoteCommandAvailability() {
        let center = MPRemoteCommandCenter.shared()
        let enabled = !isRadio
        center.nextTrackCommand.isEnabled = enabled
        center.previousTrackCommand.isEnabled = enabled
        center.changePlaybackPositionCommand.isEnabled = enabled
        center.likeCommand.isEnabled = enabled
    }

    private func configureRemoteCommandCenter() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            self?.resume()
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            self?.pause()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            self?.next()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            self?.previous()
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self, let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self.seek(to: event.positionTime)
            return .success
        }

        // The lock screen / Control Center "favorite" toggle — same star/unstar call as
        // `PlayerView`'s star button. `MPFeedbackCommand` has no star glyph option; the system
        // renders `likeCommand` as a heart, but it drives the identical underlying action.
        center.likeCommand.isEnabled = true
        center.likeCommand.localizedTitle = String(localized: "Favorite")
        center.likeCommand.addTarget { [weak self] _ in
            self?.toggleStarred()
            return .success
        }
    }

    // MARK: - Persistence across launches

    /// The pre-`QueueStore` format: the whole queue inside one `UserDefaults` blob. Only read once,
    /// to migrate.
    private struct LegacyPersistedState: Codable {
        let queue: [Child]
        let currentIndex: Int
        let currentTime: TimeInterval
        /// Optional so state persisted before this existed still decodes.
        let isPlaylistQueue: Bool?
    }

    /// Everything about the current session except the queue itself: small enough (one track) to
    /// read synchronously at launch and rewrite every few seconds — as a file, see
    /// `PlayerSnapshotStore`.
    private struct PersistedSnapshot: Codable {
        let track: Child
        let index: Int
        let currentTime: TimeInterval
        let isPlaylistQueue: Bool
        /// Optional so a snapshot written before this existed still decodes.
        let queueOrigin: QueueOrigin?
    }

    /// Where the snapshot was kept before `PlayerSnapshotStore`; only read to migrate.
    private static let snapshotKey = "PlayerManager.snapshot"
    private static let legacyPersistenceKey = "PlayerManager.state"

    /// Takes the old `UserDefaults` copies of the saved state out — only the ones that are there,
    /// since even removing a key that isn't announces a change to every `@AppStorage` view.
    private static func removeLegacyDefaults() {
        let defaults = UserDefaults.standard
        for key in [snapshotKey, legacyPersistenceKey] where defaults.object(forKey: key) != nil {
            defaults.removeObject(forKey: key)
        }
    }

    private func persistState() {
        // Radio leaves the last real queue on disk untouched, so it's restored next launch — also
        // once it's been stopped and the player is empty, until a new queue starts.
        guard !isRadio, !(didStopRadio && currentIndex == nil) else { return }
        // See `awaitingFullQueue`.
        guard !awaitingFullQueue else { return }
        guard let currentIndex, queue.indices.contains(currentIndex) else {
            PlayerSnapshotStore.clear()
            Self.removeLegacyDefaults()
            persistedQueueVersion = queueVersion
            Task(priority: .utility) { await QueueStore.shared.clear() }
            return
        }
        let snapshot = PersistedSnapshot(
            track: queue[currentIndex], index: currentIndex, currentTime: currentTime,
            isPlaylistQueue: isPlaylistQueue, queueOrigin: queueOrigin
        )
        if let data = try? JSONEncoder().encode(snapshot) {
            PlayerSnapshotStore.save(data)
        }
        if queueVersion != persistedQueueVersion {
            persistedQueueVersion = queueVersion
            let queue = queue
            Task(priority: .utility) { await QueueStore.shared.save(queue: queue) }
        }
    }

    /// Restores the last session's current track and position — without starting playback or
    /// streaming anything yet. Actual streaming resumes lazily on the first
    /// `resume()`/`togglePlayPause()` call, so this doesn't require server access just to launch
    /// the app or show the mini player.
    ///
    /// Only the current track is restored synchronously (that's all the first frame needs); the
    /// rest of the queue is read and decoded off the main thread and swapped in afterwards.
    private func restorePersistedState() {
        let defaults = UserDefaults.standard
        repeatMode = RepeatMode(rawValue: defaults.integer(forKey: Self.repeatModeKey)) ?? .off
        isShuffled = defaults.bool(forKey: Self.shuffleKey)
        shuffleBelongsToQueue = defaults.bool(forKey: Self.shuffleBelongsToQueueKey)
        let fileData = PlayerSnapshotStore.load()
        // A snapshot from before it was a file is moved over, once.
        if let data = fileData ?? defaults.data(forKey: Self.snapshotKey),
           let snapshot = try? JSONDecoder().decode(PersistedSnapshot.self, from: data) {
            if fileData == nil {
                PlayerSnapshotStore.save(data)
                Self.removeLegacyDefaults()
            }
            isApplyingRestoredQueue = true
            queue = [snapshot.track]
            isApplyingRestoredQueue = false
            awaitingFullQueue = true
            isPlaylistQueue = snapshot.isPlaylistQueue
            queueOrigin = snapshot.queueOrigin ?? .other
            currentIndex = 0
            currentTime = snapshot.currentTime
            duration = TimeInterval(snapshot.track.duration ?? 0)
            updateArtworkURL()
            // Not while the launch is still busy building the first screens: nothing needs the rest
            // of the queue until someone skips or opens the queue.
            Task(priority: .utility) {
                try? await Task.sleep(for: .milliseconds(1500))
                await restoreFullQueue(matching: snapshot)
            }
            return
        }
        // Migrate the old single-blob format once.
        guard let data = defaults.data(forKey: Self.legacyPersistenceKey),
              let state = try? JSONDecoder().decode(LegacyPersistedState.self, from: data),
              state.queue.indices.contains(state.currentIndex)
        else { return }
        queue = state.queue
        isPlaylistQueue = state.isPlaylistQueue ?? false
        currentIndex = state.currentIndex
        currentTime = state.currentTime
        duration = TimeInterval(state.queue[state.currentIndex].duration ?? 0)
        updateArtworkURL()
        Self.removeLegacyDefaults()
        persistState()
    }

    private func restoreFullQueue(matching snapshot: PersistedSnapshot) async {
        guard let full = await QueueStore.shared.load() else { return }
        // Shuffled when it was last run: the order it was shuffled from comes back with the queue.
        let unshuffled = isShuffled ? await Self.unshuffledQueueStore.load() : nil
        // Skip if the user already started something else, or the file doesn't line up.
        guard awaitingFullQueue, currentTrack?.id == snapshot.track.id,
              full.indices.contains(snapshot.index), full[snapshot.index].id == snapshot.track.id
        else { return }
        isApplyingRestoredQueue = true
        queue = full
        isApplyingRestoredQueue = false
        currentIndex = snapshot.index
        awaitingFullQueue = false
        if isShuffled {
            // Or, if that's gone, the queue stays as it is and isn't shuffled any more.
            unshuffledQueue = unshuffled ?? []
            if unshuffledQueue.isEmpty {
                isShuffled = false
                persistShuffle()
            }
        }
        // What's on disk is exactly this queue.
        persistedQueueVersion = queueVersion
    }
}
