import Combine
import SwiftUI
import UIKit

/// One song of the up-next list.
struct QueueEntry: Equatable {
    /// The track's id, and how many times it already is above in the list: a queue can hold a
    /// song twice.
    let id: String
    let track: Child
}

/// The rows of the up-next list, drawn by a `UITableView` rather than SwiftUI's `List`.
///
/// Every row's height is known beforehand, from the text size, so the table knows where each row is
/// without building it. `List` took a guess at the rows it hadn't built and corrected itself as
/// they came on screen. It also holds only the rows on screen, so a queue of thousands of songs
/// costs no more than a short one.
///
/// What the list shows, and what its rows do, is up to `PlayerQueueList`. The rows look and behave
/// as the `SongRow`s of the `List` did: tapped to play, swiped to delete, and dragged by their
/// handle to another place, which the table sees to by itself until the row is dropped.
struct QueueTable: UIViewControllerRepresentable {
    let entries: [QueueEntry]
    /// How many rows, from the top, are out of sight: fading out, or not yet faded in.
    var hiddenCount = 0
    /// Where the queue came from, under the title that scrolls with the rows.
    var sourceName: String?
    /// Off while rows are on their way out after the current track has moved on.
    var allowsReordering = true
    /// The row at this index of `entries` came on screen.
    var onRowAppear: (Int) -> Void = { _ in }
    var onPlay: (QueueEntry) -> Void = { _ in }
    var onDelete: (QueueEntry) -> Void = { _ in }
    /// A row was dragged from one place in `entries` to another, and dropped there.
    var onMove: (_ from: Int, _ to: Int) -> Void = { _, _ in }

    func makeUIViewController(context: Context) -> QueueTableController {
        QueueTableController()
    }

    func updateUIViewController(_ controller: QueueTableController, context: Context) {
        controller.show(self, animated: context.transaction.animation != nil)
    }
}

final class QueueTableController: UIViewController, UITableViewDelegate {
    /// A row being dragged by its handle.
    private struct Drag {
        /// Where it was picked up, and the place it would be dropped now.
        let origin: Int
        var target: Int
        /// Where it was on screen when picked up, and how tall it is.
        let start: CGRect
        /// The queue as it was then: if something else has changed it by the drop, nothing is moved.
        let currentIndex: Int?
        let queueCount: Int
    }

    /// How long rows take to get to their new places: as long as a `List` took over it, whatever
    /// the animation it was given.
    private static let moveDuration = 0.3

    let tableView = UITableView(frame: .zero, style: .plain)
    /// What the table shows. While a row is dragged it stays as it was when the drag began.
    private(set) var entries: [QueueEntry] = []

    private var table = QueueTable(entries: [])
    private var positions: [String: Int] = [:]
    private var hiddenCount = 0
    private var metrics = QueueRowMetrics(traits: UITraitCollection.current)
    private var dataSource: UITableViewDiffableDataSource<Int, String>?
    private var subscriptions: Set<AnyCancellable> = []

    /// Holds the table, and fades out the top of it.
    private let faded = UIView()
    private let fade = CAGradientLayer()
    private let header = UIHostingController(rootView: QueueHeader(sourceName: nil, textSize: .large))
    /// The width the header was last sized for.
    private var headerWidth: CGFloat = 0

    /// Pictures of rows on their way off the screen.
    private var leaving: [UIView] = []
    private var drag: Drag?
    /// The dragged row, drawn over the table at the finger.
    private var floating: QueueRowView?
    /// The place of a dropped row, out of sight until the copy over it has settled there.
    private var settlingIndex: Int?
    private var settling: Task<Void, Never>?
    private let haptic = UIImpactFeedbackGenerator(style: .medium)

    // MARK: - Setting up

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        // Over the player's backdrop, dark whatever the app is.
        view.overrideUserInterfaceStyle = .dark
        metrics = QueueRowMetrics(traits: traitCollection)

        tableView.backgroundColor = .clear
        tableView.separatorStyle = .none
        tableView.showsVerticalScrollIndicator = false
        tableView.allowsSelection = false
        tableView.contentInsetAdjustmentBehavior = .never
        // The first and last rows rest clear of the fades.
        tableView.contentInset = UIEdgeInsets(
            top: PlayerQueueList.FadeMask.topFade, left: 0, bottom: PlayerQueueList.FadeMask.bottomFade, right: 0
        )
        // A margin set by hand isn't scrolled into by itself.
        tableView.contentOffset.y = -PlayerQueueList.FadeMask.topFade
        tableView.sectionHeaderTopPadding = 0
        // Nothing is estimated: each row's height is asked for, and known.
        tableView.estimatedRowHeight = 0
        tableView.estimatedSectionHeaderHeight = 0
        tableView.estimatedSectionFooterHeight = 0
        tableView.register(QueueCell.self, forCellReuseIdentifier: QueueCell.reuseIdentifier)
        tableView.delegate = self
        dataSource = makeDataSource()

        addChild(header)
        header.view.backgroundColor = .clear
        header.safeAreaRegions = []
        header.didMove(toParent: self)

        fade.colors = [UIColor.clear.cgColor, UIColor.black.cgColor, UIColor.black.cgColor]
        faded.layer.mask = fade
        faded.addSubview(tableView)
        view.addSubview(faded)

        registerForTraitChanges(
            [UITraitPreferredContentSizeCategory.self, UITraitDisplayScale.self]
        ) { (controller: QueueTableController, _) in
            controller.textSizeChanged()
        }
        watchForChanges()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        faded.frame = view.bounds
        tableView.frame = faded.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = faded.bounds
        let end = faded.bounds.height > 0 ? min(1, PlayerQueueList.FadeMask.topFade / faded.bounds.height) : 0
        fade.locations = [0, NSNumber(value: Double(end)), 1]
        CATransaction.commit()
        if tableView.bounds.width != headerWidth { sizeHeader() }
    }

    private func sizeHeader() {
        // The title is told the text size: left to hear of a new one by itself, it would be
        // measured at the old.
        header.rootView = QueueHeader(
            sourceName: table.sourceName,
            textSize: DynamicTypeSize(traitCollection.preferredContentSizeCategory) ?? .large
        )
        let width = tableView.bounds.width
        guard width > 0 else { return }
        headerWidth = width
        let height = header.sizeThatFits(in: CGSize(width: width, height: 10_000)).height
        header.view.frame = CGRect(x: 0, y: 0, width: width, height: height)
        // Given again, for the table to take the new height.
        tableView.tableHeaderView = header.view
    }

    private func textSizeChanged() {
        metrics = QueueRowMetrics(traits: traitCollection)
        sizeHeader()
        tableView.reloadData()
    }

    private func makeDataSource() -> UITableViewDiffableDataSource<Int, String> {
        let source = UITableViewDiffableDataSource<Int, String>(tableView: tableView) {
            [weak self] tableView, path, _ in
            let cell = tableView.dequeueReusableCell(withIdentifier: QueueCell.reuseIdentifier, for: path)
            guard let self, let cell = cell as? QueueCell else { return cell }
            watchHandle(of: cell)
            configure(cell, at: path.row)
            return cell
        }
        source.defaultRowAnimation = .fade
        return source
    }

    /// What can change a row that's on screen. Each of these publishes before the value changes,
    /// so the rows are read a turn later.
    private func watchForChanges() {
        NetworkMonitor.shared.$isOnline.removeDuplicates().dropFirst().map { _ in () }
            .merge(with: DownloadStore.shared.objectWillChange.map { _ in () })
            .merge(with: NotificationCenter.default.publisher(for: ListArtwork.didChange).map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.refreshVisibleRows() }
            .store(in: &subscriptions)
    }

    // MARK: - Content

    /// Shows what `table` holds — moving the rows to their new places, if `animated` and the list
    /// is on screen to see it.
    func show(_ table: QueueTable, animated: Bool) {
        loadViewIfNeeded()
        self.table = table
        if header.rootView.sourceName != table.sourceName { sizeHeader() }
        // A drag has the list's order in hand: this is taken up at the drop.
        guard drag == nil else { return }
        apply(animated: animated)
    }

    private func apply(animated: Bool) {
        let hiddenChanged = hiddenCount != table.hiddenCount
        hiddenCount = table.hiddenCount
        // As a rule the very same array as before, which is told at a glance.
        guard table.entries != entries else {
            refreshVisibleRows(fading: hiddenChanged)
            return
        }
        let idsChanged = table.entries.count != entries.count
            || zip(table.entries, entries).contains { $0.id != $1.id }
        let old = entries
        entries = table.entries
        guard idsChanged else {
            refreshVisibleRows(fading: hiddenChanged)
            return
        }
        let shift = shift(from: old, to: entries)
        let held = shift.flatMap(heldPlace(after:))
        let snapshot = takeSnapshot()
        if animated, !old.isEmpty, held?.isOutOfSight != true, view.window != nil, tableView.bounds.height > 0 {
            move(from: old, to: snapshot, scrollingTo: held?.offset, shiftedBy: shift)
        } else {
            dataSource?.applySnapshotUsingReloadData(snapshot)
            if let held { tableView.contentOffset.y = held.offset }
        }
        refreshVisibleRows()
    }

    /// Puts the rows in their new places, each one that is on screen before or after moving there
    /// from where it was, as in a `List`. The table's own animations don't do: they leave out a
    /// change as big as a shuffle of the queue.
    private func move(
        from old: [QueueEntry], to snapshot: NSDiffableDataSourceSnapshot<Int, String>,
        scrollingTo offset: CGFloat?, shiftedBy shift: CGFloat?
    ) {
        removeLeavingRows()
        let start = tableView.contentOffset.y
        // Where on screen every row was, and a picture of each that may have to be seen off.
        var wasAt: [String: CGFloat] = [:]
        var top = (tableView.tableHeaderView?.frame.height ?? 0) - start
        for entry in old {
            wasAt[entry.id] = top
            top += height(of: entry)
        }
        // Taking a picture of a row isn't cheap: none is taken of one that can't be seen, nor, where
        // the queue has simply moved and so where every row will be is known, of one that stays.
        let pictures = visibleRows.compactMap { index, cell -> (id: String, picture: UIView)? in
            if let shift, stays(rowAt: index, shiftedBy: shift, scrolledTo: offset ?? start) { return nil }
            guard old.indices.contains(index), cell.row.alpha > 0,
                  let picture = cell.snapshotView(afterScreenUpdates: false)
            else { return nil }
            return (old[index].id, picture)
        }

        dataSource?.applySnapshotUsingReloadData(snapshot)
        if let offset { tableView.contentOffset.y = offset }
        tableView.layoutIfNeeded()
        let end = tableView.contentOffset.y

        // The rows now on screen start from where they were; one that's new to the list fades in.
        var arrived: Set<String> = []
        let rows = visibleRows.filter { entries.indices.contains($0.index) }
        for (index, cell) in rows {
            let id = entries[index].id
            arrived.insert(id)
            if let from = wasAt[id] {
                let now = tableView.rectForRow(at: IndexPath(row: index, section: 0)).minY - end
                cell.transform = CGAffineTransform(translationX: 0, y: from - now)
            } else {
                cell.alpha = 0
            }
        }
        // Those no longer on screen are seen off by their pictures.
        var destinations: [(picture: UIView, top: CGFloat?)] = []
        for (id, picture) in pictures where !arrived.contains(id) {
            guard let from = wasAt[id] else { continue }
            picture.frame.origin = CGPoint(x: 0, y: end + from)
            tableView.addSubview(picture)
            leaving.append(picture)
            destinations.append((picture, positions[id].map {
                tableView.rectForRow(at: IndexPath(row: $0, section: 0)).minY
            }))
        }
        // The title stays with the rows if the list has been scrolled.
        header.view.transform = CGAffineTransform(translationX: 0, y: end - start)

        UIView.animate(springDuration: Self.moveDuration, bounce: 0, options: .allowUserInteraction) {
            self.header.view.transform = .identity
            for (_, cell) in rows {
                cell.transform = .identity
                cell.alpha = 1
            }
            for (picture, top) in destinations {
                if let top { picture.frame.origin.y = top } else { picture.alpha = 0 }
            }
        } completion: { _ in
            for (picture, _) in destinations { picture.removeFromSuperview() }
        }
    }

    /// Whether the row now at `index` will still be on screen once the rows have moved by `shift`
    /// (see `shift(from:to:)`) and the list is scrolled to `offset`.
    private func stays(rowAt index: Int, shiftedBy shift: CGFloat, scrolledTo offset: CGFloat) -> Bool {
        let now = tableView.rectForRow(at: IndexPath(row: index, section: 0))
        // Not if it's one of those taken off the top of the list.
        guard now.minY - (tableView.tableHeaderView?.frame.height ?? 0) + shift > -0.5 else { return false }
        return now.maxY + shift > offset && now.minY + shift < offset + tableView.bounds.height
    }

    /// Drops the pictures of rows still on their way off the screen from the move before.
    private func removeLeavingRows() {
        leaving.forEach { $0.removeFromSuperview() }
        leaving = []
    }

    /// The queue moving on takes rows off the top of the list, and moving back puts them there:
    /// the height it has grown by in that way, negative if it shrank. Nil for any other change.
    private func shift(from old: [QueueEntry], to new: [QueueEntry]) -> CGFloat? {
        guard old.count != new.count else { return nil }
        let (longer, shorter) = old.count > new.count ? (old, new) : (new, old)
        // By the songs: the ids of a song that's in the queue twice change as the first one leaves.
        guard longer.suffix(shorter.count).elementsEqual(shorter, by: { $0.track.id.raw == $1.track.id.raw })
        else { return nil }
        let moved = longer.prefix(longer.count - shorter.count).reduce(0) { $0 + height(of: $1) }
        return old.count > new.count ? -moved : moved
    }

    /// With the title scrolled out of sight, the rows on screen stay where they are as the queue
    /// moves, as they did in a `List`: where to scroll to for that, and whether nothing on screen
    /// changes. While the title shows, it stays put instead, and the rows move under it.
    private func heldPlace(after shift: CGFloat) -> (offset: CGFloat, isOutOfSight: Bool)? {
        let header = tableView.tableHeaderView?.frame.height ?? 0
        let offset = tableView.contentOffset.y
        guard offset >= header else { return nil }
        guard shift < 0 else { return (offset + shift, true) }
        // Where rows that were on screen have gone, the list goes no further up than its top.
        return (max(offset + shift, -tableView.contentInset.top), header - shift <= offset)
    }

    private func height(of entry: QueueEntry) -> CGFloat {
        metrics.height(hasArtist: entry.track.artist != nil)
    }

    /// The table's rows as `entries` now has them.
    private func takeSnapshot() -> NSDiffableDataSourceSnapshot<Int, String> {
        // In one plain loop: over a queue of thousands, in a debug build, more time went into `map`
        // over the enumerated entries than into anything made of what it returned.
        positions = Dictionary(minimumCapacity: entries.count)
        var ids: [String] = []
        ids.reserveCapacity(entries.count)
        for index in entries.indices {
            let id = entries[index].id
            // An id given twice would be a crash: the first row keeps it.
            guard positions[id] == nil else { continue }
            positions[id] = index
            ids.append(id)
        }
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(ids)
        return snapshot
    }

    private func configure(_ cell: QueueCell, at index: Int) {
        guard entries.indices.contains(index) else { return }
        cell.row.show(entries[index].track, displayScale: traitCollection.displayScale)
        place(cell, at: index)
    }

    /// Whether the row shows, and where: out of sight as the current track moves on or while the
    /// copy of it is dragged, and moved aside to make room for a dragged row.
    private func place(_ cell: QueueCell, at index: Int) {
        let isHidden = index < hiddenCount || index == drag?.origin || index == settlingIndex
        cell.row.alpha = isHidden ? 0 : 1
        cell.row.transform = CGAffineTransform(translationX: 0, y: aside(at: index))
    }

    /// How far the row at `index` is slid, to take the slot the dragged one left or give up the one
    /// it's taken.
    private func aside(at index: Int) -> CGFloat {
        guard let drag else { return 0 }
        if index > drag.origin, index <= drag.target { return -drag.start.height }
        if index < drag.origin, index >= drag.target { return drag.start.height }
        return 0
    }

    private var visibleRows: [(index: Int, cell: QueueCell)] {
        tableView.visibleCells.compactMap { cell in
            guard let cell = cell as? QueueCell, let path = tableView.indexPath(for: cell) else { return nil }
            return (path.row, cell)
        }
    }

    /// The rows on screen show what's so now. `fading`: some are to go out of sight, or back.
    private func refreshVisibleRows(fading: Bool = false) {
        for (index, cell) in visibleRows {
            guard fading else {
                configure(cell, at: index)
                continue
            }
            UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                self.configure(cell, at: index)
            }
        }
    }

    // MARK: - UITableViewDelegate

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        guard entries.indices.contains(indexPath.row) else { return metrics.height(hasArtist: true) }
        return height(of: entries[indexPath.row])
    }

    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        // Prepared ahead, so it may have missed a change made since.
        if let cell = cell as? QueueCell { configure(cell, at: indexPath.row) }
        table.onRowAppear(indexPath.row)
    }

    func tableView(
        _ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath
    ) -> UISwipeActionsConfiguration? {
        guard drag == nil, entries.indices.contains(indexPath.row) else { return nil }
        let entry = entries[indexPath.row]
        let delete = UIContextualAction(style: .destructive, title: String(localized: "Delete")) {
            [weak self] _, _, done in
            self?.delete(entry)
            done(true)
        }
        delete.image = UIImage(systemName: "minus.circle.fill")
        return UISwipeActionsConfiguration(actions: [delete])
    }

    /// The row leaves at once, the way it was swiped, while the song is taken out of the queue.
    private func delete(_ entry: QueueEntry) {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries.remove(at: index)
        dataSource?.defaultRowAnimation = .left
        dataSource?.apply(takeSnapshot(), animatingDifferences: true)
        dataSource?.defaultRowAnimation = .fade
        table.onDelete(entry)
    }

    // MARK: - Tapping and dragging

    private func watchHandle(of cell: QueueCell) {
        guard cell.onHandlePan == nil else { return }
        cell.onHandlePan = { [weak self, weak cell] pan in
            guard let self, let cell else { return }
            handlePan(pan, from: cell)
        }
        cell.row.onTap = { [weak self, weak cell] in
            guard let self, let cell, drag == nil, let path = tableView.indexPath(for: cell),
                  entries.indices.contains(path.row), SongRows.isAvailable(entries[path.row].track)
            else { return }
            table.onPlay(entries[path.row])
        }
        // A drag that starts on the handle moves the row, not the list.
        tableView.panGestureRecognizer.require(toFail: cell.handlePan)
    }

    private func handlePan(_ pan: UIPanGestureRecognizer, from cell: QueueCell) {
        let translation = pan.translation(in: view).y
        switch pan.state {
        case .began:
            lift(cell)
            move(by: translation)
        case .changed:
            move(by: translation)
        case .ended, .cancelled, .failed:
            drop()
        default:
            break
        }
    }

    /// Picks up the row of `cell`: a copy of it takes its place on top of the table, and only then
    /// lifts.
    private func lift(_ cell: QueueCell) {
        guard drag == nil, table.allowsReordering, let path = tableView.indexPath(for: cell),
              entries.indices.contains(path.row)
        else { return }
        finishSettling()
        let player = PlayerManager.shared
        let start = view.convert(cell.row.bounds, from: cell.row)
        let copy = QueueRowView(frame: start)
        copy.isUserInteractionEnabled = false
        copy.show(entries[path.row].track, displayScale: traitCollection.displayScale)
        view.addSubview(copy)
        copy.layoutIfNeeded()
        floating = copy
        drag = Drag(
            origin: path.row, target: path.row, start: start,
            currentIndex: player.currentIndex, queueCount: player.queue.count
        )
        place(cell, at: path.row)
        haptic.prepare()
        UIView.animate(withDuration: 0.15, delay: 0, options: .curveEaseOut) { copy.setLifted(true) }
    }

    /// The finger has moved `translation` points from where it picked the row up.
    private func move(by translation: CGFloat) {
        guard var drag else { return }
        // The row follows the finger and nothing else.
        floating?.center.y = drag.start.midY + translation
        let steps = Int((translation / drag.start.height).rounded())
        let target = min(max(drag.origin + steps, 0), entries.count - 1)
        guard target != drag.target else { return }
        drag.target = target
        self.drag = drag
        UIView.animate(springDuration: 0.25, bounce: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            for (index, cell) in visibleRows { place(cell, at: index) }
        }
        haptic.impactOccurred()
    }

    private func drop() {
        guard let drag else { return }
        let player = PlayerManager.shared
        let moves = drag.origin != drag.target && player.currentIndex == drag.currentIndex
            && player.queue.count == drag.queueCount
        self.drag = nil
        settlingIndex = moves ? drag.target : drag.origin
        // The rows' offsets go back to nothing in the same step as the move puts them where those
        // offsets had them, so nothing seems to move.
        UIView.performWithoutAnimation {
            if moves {
                let entry = entries.remove(at: drag.origin)
                entries.insert(entry, at: drag.target)
                dataSource?.applySnapshotUsingReloadData(takeSnapshot())
                tableView.layoutIfNeeded()
            }
            for (index, cell) in visibleRows { place(cell, at: index) }
        }
        // The one change made to the queue for the whole drag.
        if moves {
            table.onMove(drag.origin, drag.target)
        } else {
            apply(animated: false)
        }
        // It settles into its slot, and is then put back into the list in its place.
        let slot = CGFloat(drag.target - drag.origin) * drag.start.height
        let copy = floating
        UIView.animate(springDuration: 0.3, bounce: 0.2) {
            copy?.center.y = drag.start.midY + slot
            copy?.setLifted(false)
        }
        settling = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.finishSettling()
        }
    }

    private func finishSettling() {
        settling?.cancel()
        settling = nil
        floating?.removeFromSuperview()
        floating = nil
        guard settlingIndex != nil else { return }
        settlingIndex = nil
        for (index, cell) in visibleRows { place(cell, at: index) }
    }
}

/// How tall the rows are at a text size.
@MainActor
struct QueueRowMetrics {
    private let titleHeight: CGFloat
    private let artistHeight: CGFloat
    private let spacing: CGFloat
    private let scale: CGFloat

    init(traits: UITraitCollection) {
        scale = max(traits.displayScale, 1)
        // Measured as the rows measure their own labels.
        let height = { (style: UIFont.TextStyle) -> (CGFloat, UIFont) in
            let label = UILabel()
            label.font = .preferredFont(forTextStyle: style, compatibleWith: traits)
            label.text = "Ag"
            return (label.sizeThatFits(CGSize(width: 10_000, height: 10_000)).height, label.font)
        }
        titleHeight = height(.callout).0
        let artist = height(.caption1)
        artistHeight = artist.0
        // What a `VStack` leaves between two `Text`s: the lower one's leading, up to a whole pixel.
        spacing = (max(0, artist.1.leading) * scale).rounded(.up) / scale
    }

    func height(hasArtist: Bool) -> CGFloat {
        let text = titleHeight + (hasArtist ? spacing + artistHeight : 0)
        let content = max(ImageCache.RowArtwork.song, text)
        return (content * scale).rounded() / scale + 2 * QueueRowView.verticalInset
    }
}

/// One song of the up-next list: its artwork, title and artist, and the handle it's dragged by.
final class QueueRowView: UIView {
    static let verticalInset: CGFloat = 6
    private static let sideInset = NowPlayingLayout.cardPaddings
    private static let spacing: CGFloat = 12
    /// Between the text and the handle: the row's spacing on both sides of its spacer, and the
    /// spacer's own least width.
    private static let textToHandle: CGFloat = 32
    private static let handleHeight: CGFloat = 20

    let handle = UIImageView(
        image: UIImage(
            systemName: "line.3.horizontal", withConfiguration: UIImage.SymbolConfiguration(pointSize: 22)
        )
    )
    /// The artwork and the text were tapped.
    var onTap: (() -> Void)?

    /// Behind a row that's being dragged.
    private let backing = UIView()
    private let content = UIView()
    private let artwork = RowArtworkView()
    private let title = UILabel()
    private let artist = UILabel()
    /// What a tap plays the song from: the artwork and the text, not the room beside them.
    private let touchArea = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backing.backgroundColor = UIColor.white.withAlphaComponent(0.1)
        backing.layer.cornerRadius = 8
        backing.layer.cornerCurve = .continuous
        backing.alpha = 0
        title.font = .preferredFont(forTextStyle: .callout)
        title.textColor = .label
        artist.font = .preferredFont(forTextStyle: .caption1)
        artist.textColor = .secondaryLabel
        title.adjustsFontForContentSizeCategory = true
        artist.adjustsFontForContentSizeCategory = true
        handle.tintColor = .secondaryLabel
        handle.contentMode = .center
        handle.isUserInteractionEnabled = true
        touchArea.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        [artwork, title, artist, touchArea].forEach(content.addSubview)
        [backing, content, handle].forEach(addSubview)
        // The song is one button to VoiceOver, as a `List` row was.
        touchArea.isAccessibilityElement = true
        touchArea.accessibilityTraits = .button
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowRadius = 8
        layer.shadowOffset = CGSize(width: 0, height: 4)
        layer.shadowOpacity = 0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used from a storyboard") }

    /// Cheap when nothing has changed, as when a cell that was prepared ahead comes on screen.
    func show(_ track: Child, displayScale: CGFloat) {
        if title.text != track.title || artist.text != track.artist {
            title.text = track.title
            artist.text = track.artist
            artist.isHidden = track.artist == nil
            touchArea.accessibilityLabel = [track.title, track.artist].compactMap { $0 }.joined(separator: ", ")
            setNeedsLayout()
        }
        let isAvailable = SongRows.isAvailable(track)
        // As `dimmedIfUnavailable` draws what can't be played offline.
        content.alpha = isAvailable ? 1 : 0.4
        touchArea.accessibilityTraits = isAvailable ? .button : [.button, .notEnabled]
        artwork.show(
            ArtworkRequest.songRow(
                ListArtwork.shared.artworkId(for: track), scale: displayScale, points: ImageCache.RowArtwork.song
            ).url,
            style: RowArtworkView.Style(tint: .secondaryLabel), isMuted: !isAvailable
        )
    }

    /// Forgets what it showed: its cell is about to show another song.
    func reset() {
        artwork.reset()
        title.text = nil
    }

    /// The look of a row that's been picked up.
    func setLifted(_ isLifted: Bool) {
        backing.alpha = isLifted ? 1 : 0
        layer.shadowOpacity = isLifted ? 0.3 : 0
        transform = isLifted ? CGAffineTransform(scaleX: 1.02, y: 1.02) : .identity
    }

    @objc private func tapped() {
        onTap?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = max(traitCollection.displayScale, 1)
        let pixel = { (value: CGFloat) in (value * scale).rounded() / scale }
        let side = ImageCache.RowArtwork.song
        let top = Self.verticalInset
        let height = bounds.height - 2 * Self.verticalInset
        content.frame = bounds
        // Past the content's edges, as far as the row's own insets.
        backing.frame = bounds.insetBy(dx: Self.sideInset - 8, dy: 0)
        artwork.frame = CGRect(x: Self.sideInset, y: top + pixel((height - side) / 2), width: side, height: side)

        let handleWidth = ceil(handle.image?.size.width ?? 22)
        handle.frame = CGRect(
            x: bounds.width - Self.sideInset - handleWidth, y: top + pixel((height - Self.handleHeight) / 2),
            width: handleWidth, height: Self.handleHeight
        )

        let leading = Self.sideInset + side + Self.spacing
        let width = max(0, handle.frame.minX - Self.textToHandle - leading)
        let unbounded = CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        let titleSize = title.sizeThatFits(unbounded)
        let artistSize = artist.isHidden ? .zero : artist.sizeThatFits(unbounded)
        let spacing = artist.isHidden ? 0 : (max(0, artist.font.leading) * scale).rounded(.up) / scale
        let textHeight = titleSize.height + spacing + artistSize.height
        // On whole pixels, as `List` put it: a block no taller than the artwork on the one below.
        let centred = (height - textHeight) / 2
        // The hundredth keeps a value already on a pixel from being pushed to the next.
        let textTop = top + (textHeight < side ? (centred * scale - 0.01).rounded(.up) / scale : pixel(centred))
        title.frame = CGRect(x: leading, y: textTop, width: width, height: titleSize.height)
        artist.frame = CGRect(
            x: leading, y: textTop + titleSize.height + spacing, width: width, height: artistSize.height
        )
        let textWidth = min(width, max(titleSize.width, artistSize.width))
        touchArea.frame = artwork.frame.union(
            CGRect(x: leading, y: textTop, width: textWidth, height: textHeight)
        )
    }
}

final class QueueCell: UITableViewCell {
    static let reuseIdentifier = "QueueCell"

    let row = QueueRowView(frame: .zero)
    let handlePan = UIPanGestureRecognizer()
    var onHandlePan: ((UIPanGestureRecognizer) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundConfiguration = .clear()
        contentView.addSubview(row)
        // The player's drag-to-close waits for a recognizer of this name to give a touch up.
        handlePan.name = PanGesture.reorderHandleTag
        handlePan.addTarget(self, action: #selector(handlePanned))
        row.handle.addGestureRecognizer(handlePan)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used from a storyboard") }

    @objc private func handlePanned() {
        onHandlePan?(handlePan)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        // It may be taken for another row while the one it showed is still moving.
        layer.removeAllAnimations()
        transform = .identity
        alpha = 1
        row.reset()
        row.transform = .identity
        row.alpha = 1
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Not the frame: the row may be slid aside.
        row.bounds = CGRect(origin: .zero, size: contentView.bounds.size)
        row.center = CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
    }
}

/// "Up next", and where the queue came from beneath it.
struct QueueHeader: View {
    let sourceName: String?
    let textSize: DynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Up next")
                .font(.headline)
                .foregroundStyle(.white)
            if let sourceName {
                Text("From \(sourceName)")
                    .font(.caption)
                    .foregroundStyle(Color.transparentWhite)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 12)
        .padding(.horizontal, NowPlayingLayout.cardPaddings)
        // What a row of the list leaves above and below what it holds.
        .padding(.vertical, QueueRowView.verticalInset)
        .environment(\.colorScheme, .dark)
        .environment(\.dynamicTypeSize, textSize)
    }
}
