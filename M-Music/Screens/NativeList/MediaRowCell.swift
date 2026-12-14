import SwiftUI
import UIKit

/// The artwork a row's screen zooms out of: what its `navigationTransition` names.
struct ZoomSource {
    let id: FlexibleID
    let namespace: Namespace.ID
}

/// What the row of an artist, album, playlist or radio station shows.
struct MediaRowContent {
    enum Accessory: Equatable {
        /// The chevron a `NavigationLink` draws; the row stays marked until the list is back.
        case disclosure
        /// The search results' own chevron, on a row that dims when touched.
        case searchChevron
        /// The row's menu, on a row that dims when touched.
        case menu
    }

    /// What the row is of: a new one starts `warm` again.
    var key: String
    var title: String
    var subtitle: String?
    /// The artist list's names are in the body style, on as many lines as they need.
    var hasBodyTitle = false
    /// Gets the playing indicator over its artwork — see `showBadge(_:)`.
    var isPlaying = false
    var artworkURL: URL?
    var maxPixelSize: Int? = ImageCache.standardMaxPixelSize
    var artworkSide: CGFloat
    var isCircle = false
    var symbol: String
    var borderWidth: CGFloat = 0.1
    var placeholderOpacity: CGFloat = 0.15
    /// Room above and below the content.
    var padding: CGFloat = 8
    var minContentHeight: CGFloat = 0
    var accessory = Accessory.disclosure
    var isAvailable: Bool
    /// Gets what the row leads to ready while it's on screen.
    var warm: (@Sendable () async -> Void)?
    /// Set for a row whose screen zooms out of its artwork.
    var zoom: ZoomSource?
}

/// One row of artwork and a line or two of text in a `NativeList`, drawn by UIKit as the SwiftUI
/// rows of a `List` drew an album, artist, playlist or radio station.
final class MediaRowCell: NativeListCell {
    private enum Metrics {
        static let side: CGFloat = 16
        /// Between the artwork and the text.
        static let spacing: CGFloat = 16
        static let titleToSubtitle: CGFloat = 2
        /// After the text of a row with the disclosure indicator, from where a `List` cut a long
        /// title off: the indicator, and the room around it.
        static let disclosure: CGFloat = 38
        /// A search result's chevron and what's before it.
        static let beforeSearchChevron: CGFloat = 8
        static let menuSize = CGSize(width: 32, height: 44)
    }

    /// Where the text starts, and so the separators of a list of these rows.
    static func textLeading(artworkSide: CGFloat) -> CGFloat { Metrics.side + artworkSide + Metrics.spacing }

    private var row: MediaRowContent?
    private let content = UIView()
    private let artwork = RowArtworkView()
    private let title = UILabel()
    private let subtitle = UILabel()
    private let chevron = UIImageView()
    private lazy var menuButton: UIButton = {
        let button = makeMenuButton()
        button.contentHorizontalAlignment = .trailing
        contentView.addSubview(button)
        return button
    }()
    private var warming: Task<Void, Never>?
    private weak var badge: UIView?
    private var isShowingMenu = false
    /// The SwiftUI copy of the artwork that's over it while the row's screen is open.
    private var zoomView: UIView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        subtitle.textColor = Self.buttonSecondary
        subtitle.font = .systemFont(ofSize: 14)
        // What `.tertiary` is inside a plain button.
        chevron.tintColor = UIColor { UIColor.label.resolvedColor(with: $0).withAlphaComponent(0.25) }
        chevron.contentMode = .center
        [artwork, title, subtitle].forEach(content.addSubview)
        [content, chevron].forEach(contentView.addSubview)
        content.isAccessibilityElement = true
        content.accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used from a storyboard") }

    // MARK: - Content

    /// Cheap when nothing has changed, as when a cell that was prepared ahead comes on screen.
    func show(_ row: MediaRowContent) {
        let old = self.row
        self.row = row
        if old?.key != row.key { removeZoomSource() }
        if old?.accessory != row.accessory || old?.isAvailable != row.isAvailable { apply(row) }
        if old?.hasBodyTitle != row.hasBodyTitle || old == nil {
            title.font = row.hasBodyTitle ? .preferredFont(forTextStyle: .body) : .systemFont(ofSize: 18)
            title.adjustsFontForContentSizeCategory = row.hasBodyTitle
            title.numberOfLines = row.hasBodyTitle ? 0 : 1
        }
        title.text = row.title
        title.textColor = .label
        subtitle.text = row.subtitle
        subtitle.isHidden = row.subtitle == nil
        // As `dimmedIfUnavailable` and a disabled row of a `List` drew it: the artwork and text
        // dimmed twice over, the chevron by half, a menu greyed and dimmed.
        content.alpha = row.isAvailable ? 1 : 0.2
        chevron.alpha = row.isAvailable ? 1 : 0.5
        if isShowingMenu {
            menuButton.isEnabled = row.isAvailable
            menuButton.alpha = row.isAvailable ? 1 : 0.4
        }
        content.accessibilityLabel = [row.title, row.subtitle].compactMap { $0 }.joined(separator: ", ")
        content.accessibilityTraits = row.isAvailable ? .button : [.button, .notEnabled]
        artwork.show(
            row.artworkURL, maxPixelSize: row.maxPixelSize,
            style: RowArtworkView.Style(
                isCircle: row.isCircle, borderWidth: row.borderWidth, symbol: row.symbol, tint: Self.buttonSecondary,
                placeholderOpacity: row.placeholderOpacity
            ),
            isMuted: !row.isAvailable
        )
        if old?.key != row.key, warming != nil { startWarming() }
        setNeedsLayout()
    }

    private func apply(_ row: MediaRowContent) {
        let accessory = row.accessory
        isShowingMenu = accessory == .menu
        if isShowingMenu { menuButton.isHidden = false }
        chevron.isHidden = isShowingMenu
        switch accessory {
        case .disclosure:
            // The chevron and the highlight a `NavigationLink` has: the system's, the highlight
            // staying while the row is selected.
            let tint: UIColor? = row.isAvailable ? nil : UIColor {
                let color = UIColor.tertiaryLabel.resolvedColor(with: $0)
                return color.withAlphaComponent(color.cgColor.alpha / 2)
            }
            accessories = [.disclosureIndicator(options: .init(tintColor: tint))]
            chevron.image = nil
            automaticallyUpdatesBackgroundConfiguration = true
            backgroundConfiguration = .listPlainCell()
        case .searchChevron, .menu:
            accessories = []
            chevron.image = isShowingMenu ? nil : UIImage(
                systemName: "chevron.forward",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
            )
            automaticallyUpdatesBackgroundConfiguration = false
            backgroundConfiguration = .clear()
        }
    }

    /// The view marking what's playing, over the artwork — or none.
    func showBadge(_ view: UIView?) {
        if let badge, badge !== view, badge.superview === contentView { badge.removeFromSuperview() }
        badge = view
        guard let view else { return }
        if view.superview !== contentView { contentView.addSubview(view) }
        setNeedsLayout()
    }

    /// Starts getting ready what the row leads to; the work waits a moment itself, so a row flung
    /// past costs nothing.
    func startWarming() {
        warming?.cancel()
        guard let warm = row?.warm else { return warming = nil }
        warming = Task { await warm() }
    }

    func stopWarming() {
        warming?.cancel()
        warming = nil
    }

    /// The row's screen is about to open, zooming out of the artwork. SwiftUI's transition only
    /// starts from a view of its own, so one is put over the artwork, drawn as the row draws it —
    /// only now: a row scrolled by costs nothing for it.
    func installZoomSource() {
        guard zoomView == nil, let row, let zoom = row.zoom else { return }
        let copy = ZoomArtwork(row: row, zoom: zoom, image: artwork.image)
        let view = UIHostingConfiguration { copy }
            .margins(.all, 0)
            .minSize(width: 0, height: 0)
            .makeContentView()
        view.isUserInteractionEnabled = false
        view.frame = artwork.frame
        content.addSubview(view)
        view.layoutIfNeeded()
        artwork.isHidden = true
        zoomView = view
    }

    /// Whether the row has what its screen's zoom starts from, and comes back to.
    var hasZoomSource: Bool { zoomView != nil }

    /// The list is back: the row's own artwork again.
    func removeZoomSource() {
        zoomView?.removeFromSuperview()
        zoomView = nil
        artwork.isHidden = false
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        stopWarming()
        removeZoomSource()
        showBadge(nil)
        artwork.reset()
        row = nil
    }

    /// A held row that isn't a link dims as a plain SwiftUI button does.
    override var isHighlighted: Bool {
        didSet {
            let dims = row?.accessory != .disclosure && row?.isAvailable == true
            content.alpha = isHighlighted && dims ? 0.75 : (row?.isAvailable == false ? 0.2 : 1)
            chevron.alpha = isHighlighted && dims ? 0.75 : (row?.isAvailable == false ? 0.5 : 1)
        }
    }

    // MARK: - Layout

    private var textLeading: CGFloat { Self.textLeading(artworkSide: row?.artworkSide ?? 0) }

    /// How much of a row `width` wide the text may use.
    private func textWidth(in width: CGFloat) -> CGFloat {
        let trailing: CGFloat
        switch row?.accessory {
        case .disclosure: trailing = Metrics.disclosure
        case .searchChevron: trailing = 2 * Metrics.beforeSearchChevron + chevronWidth + Metrics.side
        // The button is wider than its glyph, which leaves the same gap before it as the album
        // rows have before their chevron.
        case .menu: trailing = Metrics.menuSize.width + Metrics.side
        case nil: trailing = Metrics.side
        }
        return max(0, width - textLeading - trailing)
    }

    private var chevronWidth: CGFloat { ceil(chevron.image?.size.width ?? 0) }

    private func textHeights(in width: CGFloat) -> (title: CGFloat, subtitle: CGFloat) {
        let fitting = CGSize(width: textWidth(in: width), height: .greatestFiniteMagnitude)
        return (title.sizeThatFits(fitting).height, subtitle.isHidden ? 0 : subtitle.sizeThatFits(fitting).height)
    }

    private func textHeight(_ heights: (title: CGFloat, subtitle: CGFloat)) -> CGFloat {
        heights.title + (heights.subtitle > 0 ? Metrics.titleToSubtitle + heights.subtitle : 0)
    }

    override func rowHeight(in width: CGFloat) -> CGFloat {
        guard let row else { return 44 }
        let content = max(row.artworkSide, textHeight(textHeights(in: width)), row.minContentHeight)
        return pixel(content) + 2 * row.padding
    }

    override func layoutSubviews() {
        // The system's disclosure indicator a pixel further out, where a `List`'s row had it.
        if row?.accessory == .disclosure { directionalLayoutMargins.trailing = Metrics.side - 1 / screenScale }
        super.layoutSubviews()
        guard let row else { return }
        // Narrower than the row where the system's disclosure indicator takes its place.
        let bounds = contentView.bounds
        content.frame = bounds
        let side = row.artworkSide
        artwork.frame = CGRect(x: Metrics.side, y: pixel((bounds.height - side) / 2), width: side, height: side)
        zoomView?.frame = artwork.frame
        // Unless it has moved on to another cell meanwhile.
        if badge?.superview === contentView { badge?.frame = artwork.frame }

        let width = textWidth(in: self.bounds.width)
        let heights = textHeights(in: self.bounds.width)
        let top = pixel((bounds.height - textHeight(heights)) / 2)
        title.frame = CGRect(x: textLeading, y: top, width: width, height: heights.title)
        subtitle.frame = CGRect(
            x: textLeading, y: top + heights.title + Metrics.titleToSubtitle, width: width, height: heights.subtitle
        )
        // A pixel right of and below the middle, where SwiftUI draws the symbol.
        chevron.frame = CGRect(
            x: bounds.width - Metrics.side - chevronWidth + 1 / screenScale, y: 1 / screenScale,
            width: chevronWidth, height: bounds.height
        )
        if isShowingMenu {
            menuButton.frame = CGRect(
                x: bounds.width - Metrics.side - Metrics.menuSize.width,
                y: pixel((bounds.height - Metrics.menuSize.height) / 2),
                width: Metrics.menuSize.width, height: Metrics.menuSize.height
            )
        }
    }
}

/// A row's artwork in SwiftUI, as `RowArtworkView` draws it, for the zoom transition to start from
/// and come back to.
private struct ZoomArtwork: View {
    let row: MediaRowContent
    let zoom: ZoomSource
    let image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(Color.secondary, lineWidth: row.borderWidth)
                    )
            } else {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.secondary.opacity(row.placeholderOpacity))
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        Image(systemName: row.symbol)
                            .foregroundStyle(.secondary)
                    }
            }
        }
        .frame(width: row.artworkSide, height: row.artworkSide)
        .matchedTransitionSource(id: zoom.id, in: zoom.namespace)
    }
}
