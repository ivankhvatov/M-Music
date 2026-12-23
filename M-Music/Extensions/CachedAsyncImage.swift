import SwiftUI
import ImageIO
import UniformTypeIdentifiers

/// Cache for downloaded images, in three tiers:
///
/// 1. **Memory** — an `NSCache` of decoded bitmaps.
/// 2. **The regular cache** — `Caches/SubsonicImageCache/`. Every image the app shows lives here,
///    and this is the only place `load(_:)` ever looks first. iOS may purge it under storage
///    pressure with no notice.
/// 3. **The permanent cache** — `Application Support/DownloadedArtwork/`, which iOS never purges.
///    Written only by `savePermanently(_:)` — for the artwork of everything that has downloaded
///    music (see `DownloadedArtwork`) — never by browsing, so it doesn't grow unboundedly.
///
/// When an image is missing from the regular cache (never fetched, or purged) it's loaded from the
/// permanent cache if that has it, otherwise from the server — and either way written back to the
/// regular cache, so the next load is a regular-cache hit again.
///
/// `SubsonicClient.url(for:_:)` signs every request with a freshly-randomized salt/token (see
/// its token-auth scheme), so calling `coverArtURL(forId:)` twice for the *same* album returns
/// two *different* URLs. Caching by the raw URL would essentially never hit. Instead,
/// everything here is keyed by a stable form of the URL with the volatile auth query items
/// (`u`, `t`, `s`, `v`, `c`, `f`) stripped out, leaving just what actually identifies the
/// image (host, path, and whatever's left in the query — `id`, `size`, ...).
///
/// The bytes on disk are always whatever the server sent (original size when no `size` param
/// was requested; for a card-sized or larger request, an original that's already on disk is
/// used instead of downloading — see `originalKey(for:)`). What's capped is the *decoded
/// in-memory bitmap*: by default an image is
/// decoded down to `standardMaxPixelSize` on its longest side, since nothing in a list, card,
/// carousel or detail header is displayed anywhere near original resolution, and decoding (and
/// holding) a 3000² cover for a 160pt card is what made opening a screen full of artwork spike
/// every core. Now Playing asks for `nowPlayingMaxPixelSize`; `maxPixelSize: nil` gives the
/// full-resolution bitmap.
final class ImageCache: @unchecked Sendable {
    static let shared = ImageCache()

    /// The size, in pixels, images are decoded to by default — the album/playlist headers'
    /// tier. The largest thing that shows a cover apart from Now Playing is the album header at
    /// 270pt (≈810px at 3x), so this leaves headroom without any visible softness.
    static let standardMaxPixelSize = 900
    /// Cards and grid cells: as many pixels as a cell of a two-column grid is wide on this device
    /// (513 on a 390pt iPhone, 588 on a 440pt one), never under 512. Decoding these at the header
    /// tier would mean up to 3x the pixels for nothing, dozens of times over on a screen full of
    /// covers. Set once at launch, by `setScreenSize(width:scale:)`.
    nonisolated(unsafe) private(set) static var cardMaxPixelSize = 512
    /// The screen's width in pixels — what Now Playing's artwork, in the player and on the lock
    /// screen, is decoded to. Set once at launch, like `cardMaxPixelSize`.
    nonisolated(unsafe) private(set) static var nowPlayingMaxPixelSize = 1320

    /// Sizes the tiers that follow the screen. Called by the app delegate at launch, before
    /// anything has asked for an image.
    static func setScreenSize(width: CGFloat, scale: CGFloat) {
        (cardMaxPixelSize, nowPlayingMaxPixelSize) = screenTiers(width: width, scale: scale)
    }

    static func screenTiers(width: CGFloat, scale: CGFloat) -> (card: Int, nowPlaying: Int) {
        // 48pt: a grid's 16pt on either side and 16pt between its two columns.
        let card = Int(((width - 48) / 2 * scale).rounded(.up))
        return (max(512, card), Int((width * scale).rounded(.up)))
    }

    /// Small round avatars (a 48pt artist row is 144px at 3x).
    static let avatarMaxPixelSize = 256
    /// For sampling dominant colours only (Now Playing background): far smaller than anything shown.
    static let colorSamplingMaxPixelSize = 96

    /// The point size of the artwork in each kind of list row. Rows request a server-downscaled
    /// thumbnail of that size (`coverArtURL(forId:size:)`), and the permanent cache saves exactly
    /// those thumbnails for downloaded content — so both read their sizes from here, or a
    /// mismatch would quietly turn every saved thumbnail into a miss.
    enum RowArtwork {
        static let song: CGFloat = 44
        static let album: CGFloat = 64
        static let playlist: CGFloat = 64
        static let artist: CGFloat = 48

        /// The `size` parameter to request a row thumbnail with, for a screen of this scale.
        static func pixels(_ points: CGFloat, scale: CGFloat) -> Int {
            Int(points * scale)
        }
    }

    private let memory = NSCache<NSString, UIImage>()

    /// The images used most recently, held by strong reference *as well as* in `memory`.
    ///
    /// `NSCache` gives its contents up whenever the system likes — and in practice a backgrounded
    /// app comes back with it empty. Everything on screen kept its own copy, but whatever had just
    /// scrolled away (the start of a carousel scrolled to its end) was gone, and scrolling back to
    /// it showed a placeholder for each card until it was read from disk and decoded again. These
    /// references can't be given up behind the app's back: they're dropped only on an actual
    /// memory warning, and otherwise by least-recent use once they exceed `pinnedCostLimit`.
    private var pinned: [NSString: PinnedImage] = [:]
    private var pinnedCost = 0
    private var pinnedTick = 0
    private let pinLock = NSLock()
    private let pinnedCostLimit: Int
    private var memoryWarningObserver: NSObjectProtocol?

    private struct PinnedImage {
        let image: UIImage
        let cost: Int
        var tick: Int
    }
    private let fileManager = FileManager.default
    private let sessionOverride: URLSession?
    /// Built on first use — see `lockedSession()`.
    private var ownSession: URLSession?
    /// The regular cache (`Caches/`) — see the type's doc comment.
    private let regularDirectory: URL?
    /// The permanent cache (`Application Support/`) — see the type's doc comment.
    private let permanentDirectory: URL?

    private let lock = NSLock()
    /// Requests in flight, keyed by the same stable key plus size tier as the memory cache, so a
    /// view's own load (or several views wanting the same image at once) share one fetch instead
    /// of racing duplicate ones.
    private var inFlightTasks: [String: InFlight] = [:]

    /// One shared load, and how many callers are still waiting for it. When the last one leaves
    /// (its view scrolled away, its screen was popped) the load is cancelled — see `load`.
    private final class InFlight: @unchecked Sendable {
        let task: Task<UIImage?, Never>
        var waiters = 1
        init(task: Task<UIImage?, Never>) { self.task = task }
    }

    /// Makes sure one caller only leaves an `InFlight` once, whether it finished or was cancelled.
    private final class Departure: @unchecked Sendable {
        private let lock = NSLock()
        private var left = false
        func claim() -> Bool { lock.withLock { defer { left = true }; return !left } }
    }

    /// Decodes run one at a time, each followed by `decodeCooldown` of idle time before the next
    /// may start. Decoding is the CPU-heavy part of loading an image; without a bound, opening a
    /// screen with a dozen covers starts a dozen decodes at the same instant, one per core, which
    /// is the multi-hundred-percent spike this exists to prevent. Serializing caps the burst at
    /// one core, and the cooldown (a decode is ~10-100ms) keeps that one core from being pinned
    /// solid while a queue drains. Only cold decodes pay this: anything already in memory is
    /// returned before reaching the gate. Raise `limit` / lower the cooldown to trade CPU for
    /// artwork appearing sooner.
    private let decodeGate = AsyncLimiter(limit: 2)
    /// The one lane warm-up decodes go through before the gate — see `fetch`.
    private let backgroundLane = AsyncLimiter(limit: 1)
    private static let decodeCooldown: Duration = .milliseconds(10)
    /// Every download goes through here: one per image, a few at a time, what's on screen first.
    private var downloadQueue: ArtworkDownloadQueue!
    /// `preload`'s own gate: warm-ups queue up here one at a time, so at most one of them is ever
    /// waiting at the `decodeGate` — an on-screen cell's decode is never stuck behind a backlog of
    /// them — and the pause after each keeps a long warm-up from pinning a core.
    private let warmGate = AsyncLimiter(limit: 1)
    private static let warmCooldown: Duration = .milliseconds(40)

    init(
        regularDirectory: URL? = ImageCache.defaultRegularDirectory(),
        permanentDirectory: URL? = ImageCache.defaultPermanentDirectory(),
        session: URLSession? = nil,
        pinnedCostLimit: Int = 96 * 1024 * 1024
    ) {
        self.pinnedCostLimit = pinnedCostLimit
        memory.totalCostLimit = 200 * 1024 * 1024
        self.regularDirectory = regularDirectory
        self.permanentDirectory = permanentDirectory
        self.sessionOverride = session
        downloadQueue = ArtworkDownloadQueue(
            fetch: { [weak self] url in
                guard let self else { return nil }
                let session = self.lock.withLock { self.lockedSession() }
                return await Self.fetchImageData(url, session: session)
            },
            store: { [weak self] data, key in self?.writeRegular(data, forKey: key) }
        )
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.dropPinned() }
    }

    deinit {
        if let memoryWarningObserver { NotificationCenter.default.removeObserver(memoryWarningObserver) }
    }

    /// How many bytes of images are pinned right now, for tests.
    var pinnedCostForTesting: Int { pinLock.withLock { pinnedCost } }

    /// What the system does to the `NSCache` when it sees fit, for tests: the pinned images stay.
    func simulateSystemPurge() {
        memory.removeAllObjects()
    }

    private static func defaultRegularDirectory() -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = caches.appendingPathComponent("SubsonicImageCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func defaultPermanentDirectory() -> URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        var dir = support.appendingPathComponent("DownloadedArtwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir
    }

    /// In-memory-only lookup, synchronous — used by `CachedAsyncImage` at init so a warm
    /// in-memory hit can render on the very first frame. Doesn't consult disk; use `load(_:)`
    /// for the full memory → disk → network lookup.
    func image(for url: URL, maxPixelSize: Int? = ImageCache.standardMaxPixelSize) -> UIImage? {
        cachedImage(forKey: memoryKey(stableKey(for: url), maxPixelSize: maxPixelSize))
    }

    /// `memory`, then the pinned images (an image the `NSCache` has given up on comes back from
    /// there and goes into it again). A hit also counts as a use for the pinned images' recency.
    private func cachedImage(forKey key: NSString) -> UIImage? {
        if let image = memory.object(forKey: key) {
            pin(image, forKey: key)
            return image
        }
        let pinnedImage: UIImage? = pinLock.withLock {
            guard var entry = pinned[key] else { return nil }
            pinnedTick += 1
            entry.tick = pinnedTick
            pinned[key] = entry
            return entry.image
        }
        if let pinnedImage {
            memory.setObject(pinnedImage, forKey: key, cost: Self.cost(of: pinnedImage))
        }
        return pinnedImage
    }

    private static func cost(of image: UIImage) -> Int {
        image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
    }

    private func pin(_ image: UIImage, forKey key: NSString) {
        let cost = Self.cost(of: image)
        pinLock.withLock {
            pinnedTick += 1
            if let old = pinned[key] { pinnedCost -= old.cost }
            pinned[key] = PinnedImage(image: image, cost: cost, tick: pinnedTick)
            pinnedCost += cost
            guard pinnedCost > pinnedCostLimit else { return }
            // Least recently used first, down to 80% of the limit so this doesn't run on every pin.
            let target = pinnedCostLimit / 5 * 4
            for (key, entry) in pinned.sorted(by: { $0.value.tick < $1.value.tick }) {
                guard pinnedCost > target else { break }
                pinned[key] = nil
                pinnedCost -= entry.cost
            }
        }
    }

    private func unpin(_ key: NSString) {
        pinLock.withLock {
            if let old = pinned.removeValue(forKey: key) { pinnedCost -= old.cost }
        }
    }

    private func dropPinned() {
        pinLock.withLock {
            pinned.removeAll()
            pinnedCost = 0
        }
    }

    /// Returns the cached image for `url` if present (memory, then the regular cache), otherwise
    /// loads it from the permanent cache or the server — see `originalData(for:key:)` — and
    /// caches the result.
    ///
    /// An `.interactive` load (a view that is showing, or about to show, the image — the default)
    /// takes its turn at the decode gate ahead of every `.background` one (a warm-up). Without
    /// that, a screen's own cells waited behind however many warm-up decodes were already queued —
    /// after a resume, one look-ahead per carousel on Home.
    @discardableResult
    func load(
        _ url: URL, maxPixelSize: Int? = ImageCache.standardMaxPixelSize, priority: LoadPriority = .interactive
    ) async -> UIImage? {
        let key = stableKey(for: url)
        let memKey = memoryKey(key, maxPixelSize: maxPixelSize)
        if let cached = cachedImage(forKey: memKey) { return cached }

        let (entry, entryKey) = joinOrStart(memKey: memKey, key: key, url: url, maxPixelSize: maxPixelSize, priority: priority)
        let departure = Departure()
        // A caller that goes away — a row scrolled off screen, a popped screen — stops waiting;
        // once nobody is left waiting the load itself is cancelled, so a fast scroll doesn't leave
        // a queue of decodes for images that are no longer visible ahead of the ones that are.
        let result = await withTaskCancellationHandler {
            await entry.task.value
        } onCancel: {
            leave(entry, key: entryKey, departure)
        }
        leave(entry, key: entryKey, departure)
        return result
    }

    /// `.interactive`: something showing, or about to show, the image waits. `.prefetch`: a row
    /// about to scroll into view will want it. `.list`: the rest of a short list, behind the two
    /// above but during a scroll too. `.background`: warming ahead that waits its turn, and for
    /// scrolling to stop.
    enum LoadPriority { case interactive, prefetch, list, background }

    /// Returns the in-flight load for `memKey` — counting the caller among its waiters — or
    /// creates and registers a new one, atomically, so two concurrent callers for the same key
    /// can't both decide to start their own fetch. Synchronous (unlike `load` itself) so the
    /// locking stays a plain, provably-safe critical section instead of straddling `async`
    /// suspension points.
    ///
    /// Loads of the same image at different priorities are separate entries (the lower ones are
    /// registered under suffixed keys): a caller never joins a load slower than its own — a
    /// background one may be sitting far back in the decode queue, or waiting for a scroll to end.
    /// Whichever decodes first stores the image; the others then find it in memory and skip the
    /// decode. A caller does join a faster load.
    private func joinOrStart(
        memKey: NSString, key: String, url: URL, maxPixelSize: Int?, priority: LoadPriority
    ) -> (InFlight, String) {
        let interactiveKey = memKey as String
        // Fastest first; the caller's own is the last of them it may join.
        let joinable: [String] = switch priority {
        case .interactive: [interactiveKey]
        case .prefetch: [interactiveKey, interactiveKey + "|pf"]
        case .list: [interactiveKey, interactiveKey + "|pf", interactiveKey + "|ls"]
        case .background: [interactiveKey, interactiveKey + "|pf", interactiveKey + "|ls", interactiveKey + "|bg"]
        }
        return lock.withLock {
            for key in joinable {
                if let existing = inFlightTasks[key] {
                    existing.waiters += 1
                    return (existing, key)
                }
            }
            let task = Task<UIImage?, Never> { [weak self] in
                await self?.fetch(url, key: key, memKey: memKey, maxPixelSize: maxPixelSize, priority: priority)
            }
            let entry = InFlight(task: task)
            let entryKey = joinable[joinable.count - 1]
            inFlightTasks[entryKey] = entry
            return (entry, entryKey)
        }
    }

    /// A caller stops waiting for `entry`. The last one out unregisters it (so a later request
    /// starts fresh rather than joining a cancelled load) and cancels it.
    private func leave(_ entry: InFlight, key: String, _ departure: Departure) {
        guard departure.claim() else { return }
        let isLast = lock.withLock { () -> Bool in
            entry.waiters -= 1
            guard entry.waiters == 0 else { return false }
            if inFlightTasks[key] === entry { inFlightTasks[key] = nil }
            return true
        }
        if isLast { entry.task.cancel() }
    }

    private func fetch(
        _ url: URL, key: String, memKey: NSString, maxPixelSize: Int?, priority: LoadPriority
    ) async -> UIImage? {
        // Network and disk reads happen outside the decode gate: they aren't CPU-bound, and
        // gating them would just let a slow download hold up unrelated decodes.
        let downloadPriority: ArtworkDownloadQueue.Priority = switch priority {
        case .interactive: .visible
        case .prefetch: .ahead
        case .list, .background: .destination
        }
        guard let data = await originalData(for: url, key: key, priority: downloadPriority) else { return nil }

        // Warm-up decodes are rationed: one at a time on their own lane, which then rests for as
        // long as the decode took (see below). Cards that are showing, or are about to, skip the
        // lane and the rest.
        let isBackground = priority == .background
        // After unlock, remembered covers and destination look-ahead can otherwise decode at
        // the same time as the first navigation or player morph. On-screen loads skip this wait.
        switch priority {
        case .interactive: break
        case .prefetch: await ScrollActivity.shared.waitUntilTransitionIdle()
        case .list, .background: await ScrollActivity.shared.waitUntilIdle()
        }
        if isBackground {
            await backgroundLane.acquire()
        }
        // A transition can begin while this request is queued behind another decode. Recheck
        // after acquiring the slot so the queued warm-up does not enter the new animation.
        while true {
            await decodeGate.acquire(priority: priority == .interactive ? .high : .low)
            let shouldYield = switch priority {
            case .interactive: false
            case .prefetch: ScrollActivity.shared.isPaused()
            case .list, .background: ScrollActivity.shared.isBusy()
            }
            guard shouldYield, !Task.isCancelled else { break }
            await decodeGate.release()
            switch priority {
            case .interactive: break
            case .prefetch: await ScrollActivity.shared.waitUntilTransitionIdle()
            case .list, .background: await ScrollActivity.shared.waitUntilIdle()
            }
        }
        // Cancelled while waiting its turn (nobody wants this image any more), or already decoded
        // by the other class of load meanwhile: give the slots straight back, with no decode and
        // no cooldown.
        if Task.isCancelled {
            await decodeGate.release()
            if isBackground { await backgroundLane.release() }
            return nil
        }
        if let existing = cachedImage(forKey: memKey) {
            await decodeGate.release()
            if isBackground { await backgroundLane.release() }
            return existing
        }
        let started = ContinuousClock.now
        let image = decodedImage(from: data, maxPixelSize: maxPixelSize)
        let spent = ContinuousClock.now - started
        if let image {
            store(image, forKey: memKey)
            PerfLog.artworkDecoded(took: spent, bitmapBytes: Self.cost(of: image))
        }
        // The rests run in their own tasks, holding the slots, so this image is handed back to its
        // caller right now — only the *next* decode waits out the pause. A background decode frees
        // the shared gate at once (a card that's showing must never wait on it) and keeps only its
        // own lane for as long as it ran: warming a long queue then costs about half a core, not
        // every core it can get.
        let gate = decodeGate
        if isBackground {
            let lane = backgroundLane
            Task {
                await gate.release()
                try? await Task.sleep(for: max(Self.decodeCooldown, spent))
                await lane.release()
            }
        } else {
            // A list's thumbnails decode in a millisecond or so, and a scroll wants one after
            // another: the rest after one loaded ahead is no longer than the decode was.
            let rest = priority == .interactive ? Self.decodeCooldown : min(spent, Self.decodeCooldown)
            Task {
                try? await Task.sleep(for: rest)
                await gate.release()
            }
        }

        return image
    }

    /// The bytes for `url`: from disk if they're there — `url`'s own, or else the original's
    /// where that can stand in (see `originalKey(for:)`) — and from the server otherwise.
    private func originalData(for url: URL, key: String, priority: ArtworkDownloadQueue.Priority) async -> Data? {
        if let data = readStored(key) { return data }
        if let original = originalKey(for: url), let data = readStored(original) { return data }
        // Not to be had from the server: a saved stand-in will do, kept out of `key` so that the
        // right file is still fetched once it can be.
        if let data = await downloadImageData(url, priority: priority) { return data }
        return Task.isCancelled ? nil : albumRowStandIn(for: url)
    }

    /// A song row that shows its album's cover asks for it at the song rows' size. Downloads made
    /// by an earlier version of the app saved it only at the album rows' (larger) size.
    private func albumRowStandIn(for url: URL) -> Data? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems,
              let size = items.first(where: { $0.name == "size" })?.value.flatMap(Int.init),
              size <= Self.largestThumbnailSize
        else { return nil }
        let albumRowSize = Int(CGFloat(size) * RowArtwork.album / RowArtwork.song)
        components.queryItems = items.map {
            $0.name == "size" ? URLQueryItem(name: "size", value: String(albumRowSize)) : $0
        }
        return components.url.flatMap { readStored(stableKey(for: $0)) }
    }

    /// `key`'s bytes from the regular cache, else — it was never fetched, or iOS purged it — from
    /// the permanent one, written back to the regular cache so every later load finds them there.
    private func readStored(_ key: String) -> Data? {
        if let data = readRegular(key) { return data }
        guard let data = readPermanent(key) else { return nil }
        writeRegular(data, forKey: key)
        return data
    }

    private func isStored(_ key: String) -> Bool {
        fileExists(regularURL(forKey: key)) || fileExists(permanentURL(forKey: key))
    }

    /// For a cover asked of the server at card size or above: the key of the original image, which
    /// serves just as well if it's already on disk — saved by an earlier version of the app, or
    /// as the Now Playing artwork of a download — so that nothing is fetched twice and downloaded
    /// music keeps its covers offline. `nil` for row thumbnails: decoding an original for each
    /// of those would cost far more than they do.
    private func originalKey(for url: URL) -> String? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems,
              let size = items.first(where: { $0.name == "size" })?.value.flatMap(Int.init),
              size > Self.largestThumbnailSize
        else { return nil }
        components.queryItems = items.filter { $0.name != "size" }
        return components.url.map { stableKey(for: $0) }
    }

    /// Row thumbnails are asked for at up to 64pt, 192px at 3x.
    private static let largestThumbnailSize = 256

    /// Makes sure `url`'s bytes are in the regular cache, without decoding anything — for warming
    /// the cache ahead of a screen that will want the large cover (e.g. so opening an album from
    /// a list doesn't wait on the network), without paying for a decode of an image that may never
    /// be shown at that size. Cancellable: call it from a `.task`, which cancels it when the row
    /// scrolls away. `priority` is who is waiting — see `ArtworkDownloadQueue`.
    func prefetchOriginalData(_ url: URL?, priority: ArtworkDownloadQueue.Priority = .destination) async {
        guard let url else { return }
        let key = stableKey(for: url)
        // Anything on disk that will do is brought into the regular cache; nothing is fetched then.
        for candidate in [key, originalKey(for: url)].compactMap({ $0 }) {
            if fileExists(regularURL(forKey: candidate)) { return }
            if let data = readPermanent(candidate) {
                writeRegular(data, forKey: candidate)
                return
            }
        }

        guard !Task.isCancelled else { return }
        _ = await downloadImageData(url, priority: priority)
    }

    /// Whether `url`'s image is on disk — it, or an original that serves for it.
    func isSaved(_ url: URL) -> Bool {
        isStored(stableKey(for: url)) || (originalKey(for: url).map(isStored) ?? false)
    }

    /// Whether `request`'s decoded image is already in memory.
    func isCached(_ request: ArtworkRequest) -> Bool {
        guard let url = request.url else { return false }
        return image(for: url, maxPixelSize: request.maxPixelSize) != nil
    }

    /// Decodes `request`'s image into memory ahead of the screen that will show it, so that screen
    /// opens with the image already on its first frame (`CachedAsyncImage` reads memory at init)
    /// instead of a placeholder that fills in after a disk read and a decode.
    ///
    /// Warm-ups go through their own gate — one at a time, with a longer pause after each — and
    /// then through the ordinary `load`, so they never start a burst of decodes, and a view that
    /// wants the same image meanwhile just joins the in-flight load. Cancellable (call it from a
    /// task that's cancelled when the screen or row goes away). Without `allowNetwork` an image
    /// that isn't already on disk is skipped: bulk warming must never fan out into downloads.
    /// `paced: false` skips the warm-up gate and its pause, for a screen that's already open and
    /// waiting on these images (it still goes through the decode gate, one at a time).
    /// Returns whether the image is in memory afterwards.
    @discardableResult
    func preload(
        _ request: ArtworkRequest, allowNetwork: Bool = false, paced: Bool = true, priority: LoadPriority = .background
    ) async -> Bool {
        guard let url = request.url else { return false }
        return await preload(url, maxPixelSize: request.maxPixelSize, allowNetwork: allowNetwork, paced: paced, priority: priority)
    }

    /// `preload(_:allowNetwork:paced:)` for a URL that's already in hand (Now Playing's `artworkURL`).
    @discardableResult
    func preload(
        _ url: URL, maxPixelSize: Int?, allowNetwork: Bool = false, paced: Bool = true,
        priority: LoadPriority = .background
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        let key = stableKey(for: url)
        let memKey = memoryKey(key, maxPixelSize: maxPixelSize)
        if cachedImage(forKey: memKey) != nil { return true }
        if !allowNetwork, !isStored(key), !(originalKey(for: url).map(isStored) ?? false) {
            return false
        }
        guard paced else { return await load(url, maxPixelSize: maxPixelSize, priority: priority) != nil }

        await warmGate.acquire()
        let gate = warmGate
        defer {
            Task {
                try? await Task.sleep(for: Self.warmCooldown)
                await gate.release()
            }
        }
        guard !Task.isCancelled else { return false }
        if cachedImage(forKey: memKey) != nil { return true }
        return await load(url, maxPixelSize: maxPixelSize, priority: priority) != nil
    }

    /// Makes sure `url`'s image is saved in *both* the regular cache and the permanent one,
    /// fetching it from the server only if neither has it — whichever one has it supplies the
    /// other. For the artwork of downloaded content, so it's still available offline even after
    /// iOS purges the regular cache. Returns whether the image ended up in both — `false` only on
    /// a genuine failure (offline, deleted on the server, ...). Only stores bytes; it doesn't
    /// decode anything into the in-memory cache, since nothing needs it warm.
    @discardableResult
    func savePermanently(_ url: URL) async -> Bool {
        let key = stableKey(for: url)
        if isStored(key) { return keepInBothCaches(key) }
        // The original is here already: keeping it is as good, and costs no download.
        if let original = originalKey(for: url), isStored(original) { return keepInBothCaches(original) }
        // Saved even if whoever asked goes away, and behind everything that someone is waiting for.
        guard let data = await downloadImageData(url, priority: .bulk, cancellable: false) else { return false }
        writeToPermanent(data, forKey: key)
        return true
    }

    /// Copies what one disk cache has of `key` into the other, if that lacks it.
    private func keepInBothCaches(_ key: String) -> Bool {
        let inRegular = fileExists(regularURL(forKey: key))
        let inPermanent = fileExists(permanentURL(forKey: key))
        if inRegular && inPermanent { return true }
        if inRegular, let data = readRegular(key) {
            writeToPermanent(data, forKey: key)
            return fileExists(permanentURL(forKey: key))
        }
        if inPermanent, let data = readPermanent(key) {
            writeRegular(data, forKey: key)
            return fileExists(regularURL(forKey: key))
        }
        return false
    }

    /// Drops `url`'s image from every tier — each in-memory size tier, the regular cache and the
    /// permanent one — so the next load refetches it from the server. Keyed the same stable way
    /// as everything else here, so any freshly-signed URL for the same image works.
    func remove(_ url: URL) {
        let key = stableKey(for: url)
        let tiers: [Int?] = [
            nil, Self.nowPlayingMaxPixelSize, Self.standardMaxPixelSize, Self.cardMaxPixelSize,
            Self.avatarMaxPixelSize, Self.colorSamplingMaxPixelSize,
        ]
        for tier in tiers {
            let memKey = memoryKey(key, maxPixelSize: tier)
            memory.removeObject(forKey: memKey)
            unpin(memKey)
        }
        if let fileURL = regularURL(forKey: key) { try? fileManager.removeItem(at: fileURL) }
        if let fileURL = permanentURL(forKey: key) { try? fileManager.removeItem(at: fileURL) }
    }

    /// Drops every cached entry from memory and the regular cache, e.g. when switching to a
    /// different server. The permanent cache is left alone: it's keyed by the server's host, so
    /// it can't be mistaken for another server's artwork, and it's what keeps downloaded content's
    /// artwork available offline.
    func invalidateAll() {
        downloadQueue.cancelAll()
        memory.removeAllObjects()
        dropPinned()
        guard let regularDirectory else { return }
        try? fileManager.removeItem(at: regularDirectory)
        try? fileManager.createDirectory(at: regularDirectory, withIntermediateDirectories: true)
    }

    // MARK: - Network

    /// `url`'s bytes, but only if the server answered successfully *and* what came back is
    /// actually an image. Without the second check, an error body (Subsonic reports a missing
    /// cover as a JSON error) would be written to disk — and, for downloaded content, to the
    /// permanent cache — as if it were the artwork, and never retried.
    ///
    /// The bytes are in the regular cache by the time they're returned. One download per image at
    /// a time, and the queue decides when it runs — see `ArtworkDownloadQueue`.
    private func downloadImageData(
        _ url: URL, priority: ArtworkDownloadQueue.Priority, cancellable: Bool = true
    ) async -> Data? {
        await downloadQueue.data(for: url, key: stableKey(for: url), priority: priority, cancellable: cancellable)
    }

    /// The session artwork is downloaded with. Call with `lock` held.
    private func lockedSession() -> URLSession {
        if let existing = sessionOverride ?? ownSession { return existing }
        let created = URLSession(configuration: Self.sessionConfiguration)
        ownSession = created
        return created
    }

    /// Artwork's own session, with no URL cache: every cover URL carries a fresh random salt, so
    /// one could never answer a request — the shared session still wrote each image to it, next to
    /// the copy kept here. And a few connections at most, so that a screenful of covers doesn't
    /// crowd out the audio stream.
    static var sessionConfiguration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = 4
        // A request that gets nowhere mustn't hold one of the few download slots for a minute.
        configuration.timeoutIntervalForRequest = 30
        return configuration
    }

    private static func fetchImageData(_ url: URL, session: URLSession) async -> Data? {
        guard let (data, response) = try? await session.data(from: url) else { return nil }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return nil }
        guard isImage(data) else { return nil }
        PerfLog.artworkDownloaded(bytes: data.count)
        return data
    }

    private static func isImage(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return CGImageSourceGetCount(source) > 0
    }

    // MARK: - Memory layer

    /// Stable key plus the size tier — an image decoded down to 900px and the same image at
    /// original size are different bitmaps, and must not be handed out for each other.
    private func memoryKey(_ key: String, maxPixelSize: Int?) -> NSString {
        (maxPixelSize.map { "\(key)@\($0)" } ?? key) as NSString
    }

    private func store(_ image: UIImage, forKey key: NSString) {
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        memory.setObject(image, forKey: key, cost: cost)
        pin(image, forKey: key)
    }

    // MARK: - Stable cache key

    /// Memoized per URL: building the key parses the URL, filters and sorts its query items and
    /// rebuilds the string, and it's asked for on every cell build and re-render on the main thread
    /// (`CachedAsyncImage.init`) and for every request a warm-up looks at. The URLs are the same
    /// few objects over and over (`SubsonicClient.cachedCoverArtURL` memoizes them too).
    func stableKey(for url: URL) -> String {
        let nsURL = url as NSURL
        if let known = stableKeys.object(forKey: nsURL) { return known as String }
        let key = computeStableKey(for: url)
        stableKeys.setObject(key as NSString, forKey: nsURL)
        return key
    }

    private let stableKeys: NSCache<NSURL, NSString> = {
        let cache = NSCache<NSURL, NSString>()
        cache.countLimit = 4000
        return cache
    }()

    func computeStableKey(for url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        let volatileParams: Set<String> = ["u", "t", "s", "v", "c", "f"]
        components.queryItems = components.queryItems?
            .filter { !volatileParams.contains($0.name) }
            .sorted { $0.name < $1.name }
        return components.url?.absoluteString ?? url.absoluteString
    }

    // MARK: - Disk tiers

    private func regularURL(forKey key: String) -> URL? {
        regularDirectory.map { $0.appendingPathComponent(fileName(forKey: key)) }
    }

    private func permanentURL(forKey key: String) -> URL? {
        permanentDirectory.map { $0.appendingPathComponent(fileName(forKey: key)) }
    }

    /// The on-disk file name for a cache key (`<md5 of the key>.img`), memoized: every disk lookup
    /// of an image needs it, and the same few hundred keys come up again and again.
    func fileName(forKey key: String) -> String {
        let nsKey = key as NSString
        if let known = fileNames.object(forKey: nsKey) { return known as String }
        let name = SubsonicClient.md5Hex(key) + ".img"
        fileNames.setObject(name as NSString, forKey: nsKey)
        return name
    }

    private let fileNames: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 4000
        return cache
    }()

    private func fileExists(_ url: URL?) -> Bool {
        url.map { fileManager.fileExists(atPath: $0.path) } ?? false
    }

    private func readRegular(_ key: String) -> Data? {
        regularURL(forKey: key).flatMap { try? Data(contentsOf: $0) }
    }

    private func readPermanent(_ key: String) -> Data? {
        permanentURL(forKey: key).flatMap { try? Data(contentsOf: $0) }
    }

    private func writeRegular(_ data: Data, forKey key: String) {
        guard let fileURL = regularURL(forKey: key) else { return }
        write(data, to: fileURL)
    }

    private func writeToPermanent(_ data: Data, forKey key: String) {
        guard let fileURL = permanentURL(forKey: key) else { return }
        write(data, to: fileURL)
    }

    /// Recreates the directory first if it's gone — iOS can purge `Caches/` wholesale, folder
    /// included, while the app is running, and the images that purge took out are exactly the ones
    /// that need writing back.
    private func write(_ data: Data, to fileURL: URL) {
        let directory = fileURL.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: directory.path) {
            try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try? data.write(to: fileURL, options: .atomic)
    }

    // MARK: - Decoding

    /// Decodes `data` into a plain, fully-decoded device-RGB bitmap, right away, off the main
    /// thread — rather than handing back a `UIImage` that lazily decodes (via ImageIO's newer
    /// block-based decoder) whenever UIKit/SwiftUI first draws it. That lazy path has a real,
    /// filed Apple bug (rdar://143602439, logged as "kCGImageBlockFormatBGRx8 is called for
    /// 24-bpp (8-bpc) image") that can hang the *main* thread mid-decode for certain JPEGs —
    /// which read as a random app freeze, since it only fires whenever some particular image
    /// happens to first scroll/switch into view. Forcing the real decode here means the image
    /// handed to SwiftUI is already a plain bitmap with nothing left to lazily (and buggily)
    /// decode on the main thread.
    ///
    /// With a `maxPixelSize`, an oversized image is decoded at reduced size instead of decoded
    /// whole and shrunk afterwards — measured, cold-opening a screen of ~12 covers, the full
    /// decode plus the resample-and-convert passes after it were the largest app-controlled CPU
    /// cost. For a JPEG (nearly every cover) that's ImageIO's DCT sub-sampling: it decodes at
    /// 1/2, 1/4 or 1/8 scale directly, skipping most of the IDCT work and needing no resample at
    /// all. The factor is the largest power of two that still leaves the result at least
    /// `maxPixelSize` on its longest side; the redraw that follows then takes it down to the cap
    /// exactly. Other formats far over the cap take ImageIO's thumbnail path (which does
    /// resample). Everything else — a JPEG under 2x the cap, another format near it, and
    /// `maxPixelSize == nil` — is decoded whole, and the redraw shrinks whatever is still over
    /// the cap: no bitmap is kept bigger than its tier.
    private func decodedImage(from data: Data, maxPixelSize: Int?) -> UIImage? {
        if let maxPixelSize, let source = CGImageSourceCreateWithData(data as CFData, nil),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? Int,
           let height = properties[kCGImagePropertyPixelHeight] as? Int {
            let longest = max(width, height)

            if longest > maxPixelSize, let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to: .jpeg) == true {
                var factor = 1
                while factor < 8, longest / (factor * 2) >= maxPixelSize { factor *= 2 }
                if factor > 1 {
                    let options: [CFString: Any] = [
                        kCGImageSourceShouldCacheImmediately: true,
                        kCGImageSourceSubsampleFactor: factor,
                    ]
                    if let reduced = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) {
                        return normalizedBitmap(from: reduced, scale: 1, orientation: .up, longestSide: maxPixelSize)
                    }
                }
            } else if Double(longest) > Double(maxPixelSize) * Self.downsampleThreshold {
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                ]
                if let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                    return normalizedBitmap(from: thumbnail, scale: 1, orientation: .up)
                }
            }
        }
        guard let source = UIImage(data: data), let cgImage = source.cgImage else { return nil }
        return normalizedBitmap(from: cgImage, scale: source.scale, orientation: .up, longestSide: maxPixelSize) ?? source
    }

    /// How many times over the cap an image has to be before it's worth downsampling — see
    /// `decodedImage(from:maxPixelSize:)`.
    private static let downsampleThreshold = 1.5

    /// Redraws `cgImage` into a plain device-RGB, premultiplied-alpha bitmap — the workaround
    /// described on `decodedImage(from:maxPixelSize:)`.
    /// With `longestSide`, the bitmap is drawn at most that big — in the same pass that makes it a
    /// plain bitmap, so a decode that's still over the target (by up to 2x) shrinks to exactly the
    /// target instead of being kept at up to four times the pixels it will ever be shown with.
    private func normalizedBitmap(
        from cgImage: CGImage, scale: CGFloat, orientation: UIImage.Orientation, longestSide: Int? = nil
    ) -> UIImage? {
        var width = cgImage.width
        var height = cgImage.height
        if let longestSide, max(width, height) > longestSide {
            let ratio = Double(longestSide) / Double(max(width, height))
            width = max(1, Int((Double(width) * ratio).rounded()))
            height = max(1, Int((Double(height) * ratio).rounded()))
        }
        guard width > 0, height > 0, let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let normalized = context.makeImage() else { return nil }
        return UIImage(cgImage: normalized, scale: scale, orientation: orientation)
    }
}

/// A minimal async counting semaphore: at most `limit` callers between `acquire()` and
/// `release()` at once; the rest suspend until a slot frees up — every `.high` waiter first, in
/// FIFO order, then the `.low` ones. The two classes are what keep a screen's own images from
/// queueing behind a backlog of warm-ups.
actor AsyncLimiter {
    enum Priority { case high, low }

    private let limit: Int
    private var running = 0
    private var highWaiters: [CheckedContinuation<Void, Never>] = []
    private var lowWaiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        self.limit = limit
    }

    func acquire(priority: Priority = .high) async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { continuation in
            switch priority {
            case .high: highWaiters.append(continuation)
            case .low: lowWaiters.append(continuation)
            }
        }
    }

    func release() {
        if !highWaiters.isEmpty {
            highWaiters.removeFirst().resume()
        } else if !lowWaiters.isEmpty {
            lowWaiters.removeFirst().resume()
        } else {
            running -= 1
        }
    }
}

/// A drop-in replacement for `AsyncImage(url:content:placeholder:)` that checks `ImageCache`
/// first — synchronously, at init — so a cache hit renders on the very first frame instead of
/// flashing the placeholder while a redundant fetch happens.
struct CachedAsyncImage<Content: View, Placeholder: View>: View {
    private let url: URL?
    /// See `ImageCache.load(_:maxPixelSize:)` — the standard cap unless a caller (Now Playing)
    /// needs the full-resolution bitmap.
    private let maxPixelSize: Int?
    /// A smaller tier to show *immediately* if `maxPixelSize`'s isn't decoded yet but this one is
    /// — e.g. an album header opened from a card, whose (smaller) card image is already in
    /// memory: it stands in during the zoom transition instead of a placeholder, then the
    /// full-tier image replaces it once decoded.
    private let fallbackMaxPixelSize: Int?
    /// How long to wait before starting to load an image that isn't already in memory. The load
    /// runs in this view's `.task`, so a cell that scrolls away (or a screen that's popped) during
    /// the wait cancels it and never pays for the decode — and covers a screen opens with don't
    /// all start decoding on top of the navigation push's own main-thread burst.
    private let loadDelay: Duration
    /// Fires once per `url` when a `UIImage` is obtained for it (a cache hit or a fresh load) —
    /// lets a caller that needs the raw bitmap itself (e.g. to sample its average color) get it
    /// directly, instead of re-deriving one from the wrapped `Image` via `ImageRenderer`, which
    /// would mean redundantly re-rendering an image that's already been decoded.
    private let onLoad: ((UIImage) -> Void)?
    private let content: (Image) -> Content
    private let placeholder: () -> Placeholder

    @State private var uiImage: UIImage?
    /// The url `uiImage` was actually loaded for, so a changed `url` on an otherwise-identical
    /// view (e.g. the mini player swapping tracks) is recognized as needing a reload — `@State`
    /// survives across re-inits of this struct, so checking `uiImage == nil` alone would leave
    /// the previous track's artwork on screen forever once one image had loaded.
    @State private var loadedURL: URL?
    /// The url `onLoad` has already fired for. This struct is re-initialized on every parent
    /// re-render, and `onLoad` used to fire from `init` on a cache hit — so a parent that
    /// re-rendered a few times right after opening (downloads publishing, its own `@State`
    /// loading in) re-ran whatever expensive thing `onLoad` does (color extraction) every time.
    @State private var notifiedURL: URL?
    /// The url whose smaller stand-in (see `fallbackMaxPixelSize`) `uiImage` was set from at init.
    /// After `url` changes, `uiImage` still holds the *previous* url's image until the new one
    /// loads, and that must not be passed to `onLoad` as if it were the new image's.
    @State private var standInURL: URL?

    init(
        url: URL?,
        maxPixelSize: Int? = ImageCache.standardMaxPixelSize,
        fallbackMaxPixelSize: Int? = nil,
        loadDelay: Duration = .zero,
        onLoad: ((UIImage) -> Void)? = nil,
        @ViewBuilder content: @escaping (Image) -> Content,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.url = url
        self.maxPixelSize = maxPixelSize
        self.fallbackMaxPixelSize = fallbackMaxPixelSize
        self.loadDelay = loadDelay
        self.onLoad = onLoad
        self.content = content
        self.placeholder = placeholder
        let cached = url.flatMap { ImageCache.shared.image(for: $0, maxPixelSize: maxPixelSize) }
        let standIn = cached ?? fallbackMaxPixelSize.flatMap { tier in
            url.flatMap { ImageCache.shared.image(for: $0, maxPixelSize: tier) }
        }
        _uiImage = State(initialValue: standIn)
        _loadedURL = State(initialValue: cached != nil ? url : nil)
        _standInURL = State(initialValue: cached == nil && standIn != nil ? url : nil)
    }

    var body: some View {
        Group {
            if let uiImage {
                content(Image(uiImage: uiImage))
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            await load()
        }
    }

    private func load() async {
        guard let url else {
            uiImage = nil
            loadedURL = nil
            return
        }
        if loadedURL == url {
            // Already showing this url's image (a cache hit at init) — nothing to load, but
            // `onLoad` hasn't fired for it yet.
            notifyLoaded()
            return
        }
        if let cached = ImageCache.shared.image(for: url, maxPixelSize: maxPixelSize) {
            uiImage = cached
            loadedURL = url
            notifyLoaded()
            return
        }
        // Showing a smaller stand-in already (see `fallbackMaxPixelSize`): it's good enough for
        // `onLoad`'s purposes (e.g. an average color), so don't make that wait for the full decode.
        if standInURL == url { notifyLoaded() }
        if loadDelay > .zero {
            try? await Task.sleep(for: loadDelay)
            if Task.isCancelled { return }
        }
        guard let image = await ImageCache.shared.load(url, maxPixelSize: maxPixelSize) else { return }
        await MainActor.run {
            if self.url == url {
                uiImage = image
                loadedURL = url
                notifyLoaded()
            }
        }
    }

    private func notifyLoaded() {
        guard let uiImage, notifiedURL != url else { return }
        notifiedURL = url
        onLoad?(uiImage)
    }
}
