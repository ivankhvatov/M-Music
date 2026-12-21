import Combine
import SwiftUI
import UIKit

/// What one row of a `NativeList` shows.
enum NativeRow {
    case song(SongRowContent)
    case media(MediaRowContent)
    case track(TrackRowContent)

    /// Offline, what can't be played or opened can't be touched.
    var isAvailable: Bool {
        switch self {
        case .song(let content): content.isAvailable
        case .media(let content): content.isAvailable
        case .track(let content): content.isAvailable
        }
    }

    /// Where the list's line under the row starts, which is under its text, as a `List` puts it.
    /// `nil` for the rows that draw their own.
    @MainActor
    var separatorLeading: CGFloat? {
        switch self {
        case .song(let content):
            content.layout.hasRules ? nil : SongTableCell.textLeading(artworkSide: content.layout.artworkSide)
        case .media(let content): MediaRowCell.textLeading(artworkSide: content.artworkSide)
        case .track: nil
        }
    }
}

/// A SwiftUI view in a row of its own above or below a list's rows: buttons, a header, a footer.
/// Hosted apart from the screen, it takes nothing from its environment: a tint, say, has to be set
/// on it.
struct NativeListView {
    let id: String
    var insets = EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16)
    /// A row lower than this is made this tall, with the view in its middle.
    var minHeight: CGFloat = 0
    let view: AnyView
}

/// How a `NativeList` looks and behaves, beyond what its rows show.
struct NativeListStyle {
    var background = UIColor.systemBackground
    /// What shows below the last row when the list is pulled past its end, if not `background`.
    var backgroundBelow: UIColor?
    /// A lighter colour centered on the artwork, in the list's scrolling content coordinates.
    var artworkHalo: NativeListArtworkHalo?
    /// Off, a list shorter than the screen doesn't bounce.
    var bouncesWhenShort = true
    /// Whether the keyboard goes away when the list is dragged.
    var dismissesKeyboard = false
}

struct NativeListArtworkHalo {
    let color: UIColor
    let centerY: CGFloat
    let radius: CGFloat
}

/// A transparent radial colour behind the cells. The collection view's `backgroundView` owns it,
/// so UIKit keeps it below the hosted header and track rows even as cells are inserted or reused.
private final class NativeListArtworkHaloView: UIView {
    var color: UIColor = .clear {
        didSet { if !color.isEqual(oldValue) { setNeedsDisplay() } }
    }
    var radius: CGFloat = 0 {
        didSet { if radius != oldValue { setNeedsDisplay() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        isUserInteractionEnabled = false
        backgroundColor = .clear
        // The gradient is redrawn when its inputs change. Resizing the navigation screen during
        // a zoom should scale the existing backing image instead of sampling a new gradient.
        contentMode = .scaleToFill
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: NativeListArtworkHaloView, _) in
            view.setNeedsDisplay()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used from a storyboard") }

    override func draw(_ rect: CGRect) {
        guard radius > 0, let context = UIGraphicsGetCurrentContext() else { return }
        let resolved = color.resolvedColor(with: traitCollection)
        let colors = [resolved.cgColor, resolved.cgColor, resolved.withAlphaComponent(0).cgColor] as CFArray
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.4, 1]
        ) else { return }
        let center = CGPoint(x: bounds.midX, y: radius)
        context.drawRadialGradient(
            gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius,
            options: []
        )
    }
}

/// A screen's list, drawn by a `UICollectionView` rather than SwiftUI's `List`.
///
/// `List` built its rows too slowly for a fast scroll through a long list: in measurements the songs
/// screen stalled for about a third of the time while flinging, however much the rows were pared
/// down. UIKit reuses its cells and the stalls are gone. The rows look and behave as the SwiftUI
/// ones did (`SongTableCell`, `MediaRowCell`, `TrackRowCell`), with hosted SwiftUI views above and
/// below them for what there's only one of.
///
/// Anything a row shows that isn't in its item — whether it's downloaded, playing, available — is
/// read by `row` each time, and the rows on screen are asked again when one of those changes.
struct NativeList<Item: Equatable>: UIViewControllerRepresentable {
    let items: [Item]
    /// Unique among `items`.
    let id: (Item) -> String
    let row: (Item) -> NativeRow
    var style = NativeListStyle()
    var above: [NativeListView] = []
    var below: [NativeListView] = []
    /// A title over the rows that stays at the top while they're scrolled under it.
    var title: AnyView?
    /// The row at this index of `items` came on screen.
    var onRowAppear: (Int) -> Void = { _ in }
    var onSelect: (Item) -> Void = { _ in }
    var onRefresh: (() async -> Void)?
    /// A row's menu, asked for when it's opened.
    var menu: (Item) -> [UIMenuElement] = { _ in [] }
    /// Set for a list whose rows can be swiped away.
    var onDelete: ((Item) -> Void)?

    func makeUIViewController(context: Context) -> NativeListController<Item> {
        NativeListController()
    }

    func updateUIViewController(_ controller: NativeListController<Item>, context: Context) {
        controller.show(self, environment: context.environment)
    }
}

/// A `UICollectionViewController`, which keeps its content clear of the keyboard by itself.
final class NativeListController<Item: Equatable>: UICollectionViewController {
    private enum Part: Int, CaseIterable {
        case above, rows, below
    }

    private var list: NativeList<Item>?
    private var items: [Item] = []
    private var ids: [String] = []
    private var positions: [String: Int] = [:]
    private var aboveIDs: [String] = []
    private var belowIDs: [String] = []
    private var hasTitle = false
    private var displayScale: CGFloat = 0
    /// The most rows that are added to a list on screen; more, and it's built afresh.
    private let rowsAddedAtMost = 500
    private var dataSource: UICollectionViewDiffableDataSource<Part, String>?
    private var subscriptions: Set<AnyCancellable> = []
    private var contentSizeObservation: NSKeyValueObservation?
    /// A row has just been swiped away: it leaves as a `List`'s does.
    private var isDeleting = false
    /// The row whose screen is open and zoomed out of its artwork.
    private var zoomed: String?
    /// A row opened while the screen before it was still closing, so before the list was back.
    private var openedEarly: String?
    /// The list has come all the way onto the screen, and hasn't started to leave it.
    private var isOnScreen = false
    /// The room at the top that the screen was last given while another was over it.
    private var coveredRoom: CGFloat = 0
    private lazy var underlay = UIView()
    private lazy var artworkHalo = NativeListArtworkHaloView()
    private var artworkHaloBackground: UIView?
    private var artworkHaloCenterY: CGFloat = 0

    /// The views marking what's playing, each moved to whichever cell shows it.
    private var badges: [PlayingBadgeKind: UIHostingController<PlayingBadge>] = [:]

    init() {
        super.init(collectionViewLayout: UICollectionViewFlowLayout())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used from a storyboard") }

    override func viewDidLoad() {
        super.viewDidLoad()
        collectionView.setCollectionViewLayout(makeLayout(), animated: false)
        dataSource = makeDataSource()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: NativeListController, _) in
            controller.reload()
        }
        watchForChanges()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        deselectRows(animated: animated)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isOnScreen = true
        // In case the screen is on top again without its room having changed.
        holdInsetsWhileCovered()
        // What led to the screen that has closed is done with. But a row opened while that screen
        // was still closing ends the closing at once, which is what brings the list here, with the
        // new row's screen about to open: that row keeps what its zoom starts from, and its mark.
        zoomed = openedEarly
        openedEarly = nil
        let opening = zoomed.flatMap { dataSource?.indexPath(for: $0) }
        let openingCell = opening.flatMap { collectionView.cellForItem(at: $0) }
        for case let cell as MediaRowCell in collectionView.visibleCells where cell !== openingCell {
            cell.removeZoomSource()
        }
        // Nothing else stays marked on a list that's back. A swipe back while the row's screen is
        // still opening leaves it to this: the animation that was to clear the mark never runs.
        for path in collectionView.indexPathsForSelectedItems ?? [] where path != opening {
            collectionView.deselectItem(at: path, animated: animated)
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isOnScreen = false
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        ScrollState.shared.set(scrolling: false)
    }

    // MARK: - Insets

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        // The screen's new room, ahead of the list's.
        if isCovered, view.window != nil { coveredRoom = view.safeAreaInsets.top }
        holdInsetsWhileCovered()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutArtworkHalo()
        // The list has its new room by now, which it hadn't when the safe area changed.
        if isHoldingInsets { holdInsetsWhileCovered() }
    }

    private var isHoldingInsets: Bool { collectionView.contentInsetAdjustmentBehavior == .never }

    private var isCovered: Bool {
        // The screen the navigation stack holds: this list is somewhere inside it.
        let screen = sequence(first: self as UIViewController, next: \.parent)
            .first { $0.parent is UINavigationController }
        return screen.map { ($0.parent as? UINavigationController)?.topViewController !== $0 } ?? false
    }

    /// Keeps the list where it is while another screen opens over it. Part way into that push
    /// UIKit gives this screen the room of its large title again, scrolled away as the title may
    /// be, and the list dropped by that much just as the row's screen began to zoom out of it.
    /// SwiftUI's own lists stay put, so this one holds the insets it had until its screen is on
    /// top again, and no longer has the room it was given while covered.
    ///
    /// A screen closed while it's still opening leaves this one on top for a moment with that
    /// room still. Letting go then moved the list up by the title's height as soon as the room
    /// changed. `regardless` lets go all the same, for a list that's being dragged.
    private func holdInsetsWhileCovered(regardless: Bool = false) {
        let isCovered = isCovered
        guard isCovered != isHoldingInsets else { return }
        let room = collectionView.safeAreaInsets.top
        let hasCoveredRoom = room == coveredRoom && room != collectionView.contentInset.top
        guard isCovered || !hasCoveredRoom || regardless else { return }
        if isCovered { coveredRoom = view.safeAreaInsets.top }
        // The scroll view hasn't yet moved its content for the new safe area: this is called first.
        let offset = collectionView.contentOffset
        if isCovered {
            let insets = collectionView.adjustedContentInset
            collectionView.contentInsetAdjustmentBehavior = .never
            collectionView.contentInset = insets
        } else {
            collectionView.contentInset = .zero
            collectionView.contentInsetAdjustmentBehavior = .automatic
        }
        collectionView.contentOffset = offset
    }

    // MARK: - Content

    func show(_ list: NativeList<Item>, environment: EnvironmentValues) {
        loadViewIfNeeded()
        self.list = list
        apply(list.style)
        if list.onRefresh == nil {
            collectionView.refreshControl = nil
        } else if collectionView.refreshControl == nil {
            collectionView.refreshControl = makeRefreshControl()
        }

        let ids = list.items.map(list.id)
        let aboveIDs = list.above.map { "above." + $0.id }
        let belowIDs = list.below.map { "below." + $0.id }
        let hasTitle = list.title != nil
        let rescaled = displayScale != environment.displayScale
        displayScale = environment.displayScale
        guard rescaled || ids != self.ids || aboveIDs != self.aboveIDs || belowIDs != self.belowIDs
            || hasTitle != self.hasTitle
        else {
            items = list.items
            // What a row shows may come from the screen's own state, not only from its item.
            refreshVisibleRows()
            refreshHostedViews()
            return
        }
        let animates = isDeleting && ids.count == self.ids.count - 1 && view.window != nil
        isDeleting = false
        let oldIDsWereEmpty = self.ids.isEmpty && self.aboveIDs.isEmpty && self.belowIDs.isEmpty
        // Rows that arrive on a screen already showing its views above or below them, or such a
        // view that comes or goes, are added to what's there. Building the list afresh built those
        // views again too, and started their loading over, while the screen was still opening.
        // Rows that change or move are laid out afresh, as are very many arriving at once.
        let adds = !rescaled && hasTitle == self.hasTitle
            && !(self.aboveIDs.isEmpty && self.belowIDs.isEmpty)
            && (ids == self.ids || self.ids.isEmpty && ids.count <= rowsAddedAtMost)
        items = list.items
        self.ids = ids
        positions = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        self.aboveIDs = aboveIDs
        self.belowIDs = belowIDs
        if hasTitle != self.hasTitle {
            self.hasTitle = hasTitle
            collectionView.collectionViewLayout.invalidateLayout()
        }
        var snapshot = NSDiffableDataSourceSnapshot<Part, String>()
        snapshot.appendSections(Part.allCases)
        snapshot.appendItems(aboveIDs, toSection: .above)
        // An id given twice would be a crash: the first row keeps it.
        snapshot.appendItems(ids.count == positions.count ? ids : ids.enumerated().compactMap {
            positions[$1] == $0 ? $1 : nil
        }, toSection: .rows)
        snapshot.appendItems(belowIDs, toSection: .below)
        if animates {
            dataSource?.apply(snapshot, animatingDifferences: true)
        } else if adds {
            dataSource?.apply(snapshot, animatingDifferences: false)
        } else {
            dataSource?.applySnapshotUsingReloadData(snapshot)
        }
        // The new snapshot configures its cells through the data-source registrations. On the
        // first display there are no old cells to refresh; doing so here repeats header hosting
        // and row layout work on the same navigation frame as the zoom's first frame.
        if !oldIDsWereEmpty {
            refreshVisibleRows()
            refreshHostedViews()
        }
    }

    private func reload() {
        guard let dataSource else { return }
        dataSource.applySnapshotUsingReloadData(dataSource.snapshot())
    }

    private func apply(_ style: NativeListStyle) {
        collectionView.backgroundColor = style.background
        collectionView.alwaysBounceVertical = style.bouncesWhenShort
        collectionView.keyboardDismissMode = style.dismissesKeyboard ? .onDrag : .none
        if let halo = style.artworkHalo {
            artworkHalo.color = halo.color
            artworkHalo.radius = halo.radius
            artworkHaloCenterY = halo.centerY
            let backgroundView = makeArtworkHaloBackground()
            if collectionView.backgroundView !== backgroundView {
                collectionView.backgroundView = backgroundView
            }
            layoutArtworkHalo()
        } else {
            if let artworkHaloBackground, collectionView.backgroundView === artworkHaloBackground {
                collectionView.backgroundView = nil
            }
        }
        guard let below = style.backgroundBelow else {
            underlay.removeFromSuperview()
            contentSizeObservation = nil
            return
        }
        underlay.backgroundColor = below
        if underlay.superview == nil {
            collectionView.insertSubview(underlay, at: 0)
            contentSizeObservation = collectionView.observe(\.contentSize, options: [.initial, .new]) {
                [weak self] collectionView, _ in
                MainActor.assumeIsolated {
                    self?.underlay.frame = CGRect(
                        x: 0, y: collectionView.contentSize.height,
                        width: collectionView.contentSize.width, height: 10_000
                    )
                }
            }
        }
    }

    private func makeArtworkHaloBackground() -> UIView {
        if let artworkHaloBackground { return artworkHaloBackground }
        let view = UIView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isUserInteractionEnabled = false
        view.addSubview(artworkHalo)
        artworkHaloBackground = view
        return view
    }

    private func layoutArtworkHalo() {
        guard let artworkHaloBackground, collectionView.backgroundView === artworkHaloBackground else { return }
        let radius = artworkHalo.radius
        let center = collectionView.convert(
            CGPoint(x: collectionView.bounds.midX, y: artworkHaloCenterY), to: artworkHaloBackground
        )
        artworkHalo.frame = CGRect(
            x: center.x - collectionView.bounds.width / 2, y: center.y - radius,
            width: collectionView.bounds.width, height: 2 * radius
        )
    }

    private func makeRefreshControl() -> UIRefreshControl {
        let refresh = UIRefreshControl()
        refresh.addAction(UIAction { [weak self, weak refresh] _ in
            Task { @MainActor in
                await self?.list?.onRefresh?()
                refresh?.endRefreshing()
            }
        }, for: .valueChanged)
        return refresh
    }

    // MARK: - Layout

    private func makeLayout() -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { [weak self] index, environment in
            var configuration = UICollectionLayoutListConfiguration(appearance: .plain)
            configuration.backgroundColor = .clear
            configuration.headerTopPadding = 0
            let isRows = Part(rawValue: index) == .rows
            configuration.showsSeparators = isRows
            configuration.itemSeparatorHandler = { path, separator in
                var separator = separator
                guard let self, let item = self.item(at: path), let list = self.list,
                      let separatorLeading = list.row(item).separatorLeading
                else {
                    separator.topSeparatorVisibility = .hidden
                    separator.bottomSeparatorVisibility = .hidden
                    return separator
                }
                // A list that starts with its rows has a line above the first too, as a `List` does.
                separator.topSeparatorVisibility = path.item == 0 && list.above.isEmpty && list.title == nil
                    ? .visible : .hidden
                separator.bottomSeparatorVisibility = .visible
                let insets = NSDirectionalEdgeInsets(top: 0, leading: separatorLeading, bottom: 0, trailing: 16)
                separator.topSeparatorInsets = insets
                separator.bottomSeparatorInsets = insets
                return separator
            }
            if isRows {
                if self?.hasTitle == true { configuration.headerMode = .supplementary }
                if self?.list?.onDelete != nil {
                    configuration.trailingSwipeActionsConfigurationProvider = { path in
                        self?.swipeActions(at: path)
                    }
                }
            }
            return NSCollectionLayoutSection.list(using: configuration, layoutEnvironment: environment)
        }
    }

    private func swipeActions(at path: IndexPath) -> UISwipeActionsConfiguration? {
        guard let item = item(at: path) else { return nil }
        let delete = UIContextualAction(style: .destructive, title: String(localized: "Delete")) {
            [weak self] _, _, done in
            self?.isDeleting = true
            self?.list?.onDelete?(item)
            done(true)
        }
        delete.image = UIImage(systemName: "trash")
        return UISwipeActionsConfiguration(actions: [delete])
    }

    // MARK: - Cells

    private func makeDataSource() -> UICollectionViewDiffableDataSource<Part, String> {
        let hosted = UICollectionView.CellRegistration<UICollectionViewListCell, String> { [weak self] cell, _, id in
            cell.automaticallyUpdatesBackgroundConfiguration = false
            cell.backgroundConfiguration = .clear()
            self?.host(id, in: cell)
        }
        let songs = UICollectionView.CellRegistration<SongTableCell, String> { [weak self] cell, _, id in
            self?.configure(cell, id: id)
        }
        let media = UICollectionView.CellRegistration<MediaRowCell, String> { [weak self] cell, _, id in
            self?.configure(cell, id: id)
        }
        let tracks = UICollectionView.CellRegistration<TrackRowCell, String> { [weak self] cell, _, id in
            self?.configure(cell, id: id)
        }
        let titles = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader
        ) { [weak self] cell, _, _ in
            self?.showTitle(in: cell)
        }
        let source = UICollectionViewDiffableDataSource<Part, String>(collectionView: collectionView) {
            [weak self] collectionView, path, id in
            guard let self, Part(rawValue: path.section) == .rows,
                  let position = positions[id], items.indices.contains(position), let list
            else { return collectionView.dequeueConfiguredReusableCell(using: hosted, for: path, item: id) }
            switch list.row(items[position]) {
            case .song: return collectionView.dequeueConfiguredReusableCell(using: songs, for: path, item: id)
            case .media: return collectionView.dequeueConfiguredReusableCell(using: media, for: path, item: id)
            case .track: return collectionView.dequeueConfiguredReusableCell(using: tracks, for: path, item: id)
            }
        }
        source.supplementaryViewProvider = { collectionView, _, path in
            collectionView.dequeueConfiguredReusableSupplementary(using: titles, for: path)
        }
        return source
    }

    private func hostedView(_ id: String) -> NativeListView? {
        if let index = aboveIDs.firstIndex(of: id) { return list?.above[index] }
        if let index = belowIDs.firstIndex(of: id) { return list?.below[index] }
        return nil
    }

    private func host(_ id: String, in cell: UICollectionViewListCell) {
        guard let hosted = hostedView(id) else { return }
        cell.contentConfiguration = UIHostingConfiguration { hosted.view }
            .margins(.top, hosted.insets.top)
            .margins(.leading, hosted.insets.leading)
            .margins(.bottom, hosted.insets.bottom)
            .margins(.trailing, hosted.insets.trailing)
            .minSize(width: 0, height: hosted.minHeight)
    }

    private func showTitle(in cell: UICollectionViewListCell) {
        guard let title = list?.title else { return }
        cell.contentConfiguration = UIHostingConfiguration { title }
            .margins(.horizontal, 16)
    }

    /// The hosted views show what the screen has now.
    private func refreshHostedViews() {
        for cell in collectionView.visibleCells {
            guard let cell = cell as? UICollectionViewListCell, let path = collectionView.indexPath(for: cell),
                  Part(rawValue: path.section) != .rows, let id = dataSource?.itemIdentifier(for: path)
            else { continue }
            host(id, in: cell)
        }
        for cell in collectionView.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionHeader) {
            if let cell = cell as? UICollectionViewListCell { showTitle(in: cell) }
        }
    }

    private func item(at path: IndexPath) -> Item? {
        guard Part(rawValue: path.section) == .rows, let id = dataSource?.itemIdentifier(for: path),
              let position = positions[id], items.indices.contains(position)
        else { return nil }
        return items[position]
    }

    private func configure(_ cell: UICollectionViewCell, id: String) {
        guard let position = positions[id], items.indices.contains(position), let list else { return }
        let item = items[position]
        let menu: () -> [UIMenuElement] = { [weak self] in self?.list?.menu(item) ?? [] }
        switch list.row(item) {
        case .song(let content):
            guard let cell = cell as? SongTableCell else { return }
            cell.menuElements = menu
            cell.show(content)
            cell.showBadge(content.isPlaying ? badge(.song(side: content.layout.artworkSide)) : nil)
        case .media(let content):
            guard let cell = cell as? MediaRowCell else { return }
            cell.menuElements = menu
            cell.show(content)
            cell.showBadge(content.isPlaying ? badge(.song(side: content.artworkSide)) : nil)
            // Reloaded while its screen is open: the zoom still has somewhere to come back to.
            if id == zoomed { cell.installZoomSource() }
        case .track(let content):
            guard let cell = cell as? TrackRowCell else { return }
            cell.menuElements = menu
            cell.show(content)
            cell.showBadge(content.isPlaying ? badge(.track) : nil)
        }
    }

    private func badge(_ kind: PlayingBadgeKind) -> UIView {
        if let badge = badges[kind] { return badge.view }
        let hosting = UIHostingController(rootView: PlayingBadge(kind: kind))
        hosting.view.backgroundColor = .clear
        hosting.view.isUserInteractionEnabled = false
        hosting.safeAreaRegions = []
        addChild(hosting)
        hosting.didMove(toParent: self)
        badges[kind] = hosting
        return hosting.view
    }

    private func refreshVisibleRows() {
        for cell in collectionView.visibleCells {
            guard let path = collectionView.indexPath(for: cell), Part(rawValue: path.section) == .rows,
                  let id = dataSource?.itemIdentifier(for: path)
            else { continue }
            let height = cell.bounds.height
            configure(cell, id: id)
            // A download's mark, say, narrows the text, which may then need another line.
            guard let attributes = collectionView.layoutAttributesForItem(at: path) else { continue }
            let wanted = cell.preferredLayoutAttributesFitting(attributes).size.height
            if abs(wanted - height) > 0.5 { cell.invalidateIntrinsicContentSize() }
        }
    }

    /// What can change a row that's on screen. Each of these publishes before the value changes,
    /// so the rows are read a turn later.
    private func watchForChanges() {
        let player = PlayerManager.shared
        NetworkMonitor.shared.$isOnline.removeDuplicates().dropFirst().map { _ in () }
            .merge(with: DownloadStore.shared.objectWillChange.map { _ in () })
            .merge(with: DownloadProgressStore.shared.objectWillChange.map { _ in () })
            .merge(with: LibraryCacheStatus.shared.objectWillChange.map { _ in () })
            .merge(with: NotificationCenter.default.publisher(for: ListArtwork.didChange).map { _ in () })
            .merge(with: player.$currentIndex.dropFirst().map { _ in () })
            .merge(with: player.$queue.dropFirst().map { _ in () })
            .merge(with: player.$currentRadioStation.dropFirst().map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.refreshVisibleRows() }
            .store(in: &subscriptions)
    }

    // MARK: - UICollectionViewDelegate

    override func collectionView(
        _ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath
    ) {
        guard Part(rawValue: indexPath.section) == .rows, let id = dataSource?.itemIdentifier(for: indexPath),
              let position = positions[id]
        else {
            // Prepared ahead, so it may have missed a change made since.
            if let cell = cell as? UICollectionViewListCell, let id = dataSource?.itemIdentifier(for: indexPath) {
                host(id, in: cell)
            }
            return
        }
        configure(cell, id: id)
        (cell as? MediaRowCell)?.startWarming()
        list?.onRowAppear(position)
    }

    override func collectionView(
        _ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath
    ) {
        (cell as? MediaRowCell)?.stopWarming()
    }

    override func collectionView(
        _ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath
    ) -> Bool {
        guard let item = item(at: indexPath), let list else { return false }
        return list.row(item).isAvailable
    }

    override func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let item = item(at: indexPath), let list else { return }
        if let cell = collectionView.cellForItem(at: indexPath) as? MediaRowCell {
            zoomed = dataSource?.itemIdentifier(for: indexPath)
            if !isOnScreen { openedEarly = zoomed }
            cell.installZoomSource()
        }
        // A row that leads to a screen stays marked until the list is back, as a link's does.
        if case .media(let content) = list.row(item), content.accessory == .disclosure {
        } else {
            collectionView.deselectItem(at: indexPath, animated: false)
        }
        list.onSelect(item)
    }

    private func deselectRows(animated: Bool) {
        guard let paths = collectionView.indexPathsForSelectedItems, !paths.isEmpty else { return }
        let deselect = { [collectionView] in
            for path in paths { collectionView?.deselectItem(at: path, animated: animated) }
        }
        guard let coordinator = transitionCoordinator else { return deselect() }
        coordinator.animate(alongsideTransition: { _ in deselect() }) { [weak self] context in
            // A swipe back that was let go, which takes the list away again: the row is marked again.
            // A swipe back that cuts the opening short is reported as cancelled too — it's the
            // opening that was — but there the list has come to stay.
            guard context.isCancelled, let self, !isOnScreen else { return }
            for path in paths { collectionView.selectItem(at: path, animated: false, scrollPosition: []) }
        }
    }

    // MARK: - Scrolling

    override func scrollViewDidScroll(_ scrollView: UIScrollView) {
        layoutArtworkHalo()
    }

    /// What's loaded behind the scroll waits for it to stop — see `ScrollActivity`.
    override func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        // Whatever room a list that's back has been given, a finger moves it within that.
        if isHoldingInsets { holdInsetsWhileCovered(regardless: true) }
        ScrollState.shared.set(scrolling: true)
    }

    override func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { ScrollState.shared.set(scrolling: false) }
    }

    override func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        ScrollState.shared.set(scrolling: false)
    }

    override func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        ScrollState.shared.set(scrolling: false)
    }
}

/// Which mark lies on the row of what's playing.
enum PlayingBadgeKind: Hashable {
    /// Over a song row's artwork, darkening it.
    case song(side: CGFloat)
    /// In place of an album track's number.
    case track
}

struct PlayingBadge: View {
    let kind: PlayingBadgeKind
    @ObservedObject private var player = PlayerManager.shared

    var body: some View {
        switch kind {
        case .song(let side):
            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.black.opacity(0.45))
                PlayingIndicator(isPlaying: player.isPlaying, color: .white)
            }
            .frame(width: side, height: side)
        case .track:
            PlayingIndicator(isPlaying: player.isPlaying)
        }
    }
}

extension UIAlertController {
    /// Asks, from the control that was touched, before doing something that can't be undone — as
    /// SwiftUI's `confirmationDialog` does from the view it's on.
    static func confirm(_ question: String, with button: String, from sender: Any?, action: @escaping () -> Void) {
        guard let source = sender as? UIView,
              let presenter = sequence(first: source as UIResponder, next: \.next)
                  .first(where: { $0 is UIViewController }) as? UIViewController
        else { return }
        let alert = UIAlertController(title: question, message: nil, preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: button, style: .destructive) { _ in action() })
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.popoverPresentationController?.sourceItem = source
        presenter.present(alert, animated: true)
    }
}
