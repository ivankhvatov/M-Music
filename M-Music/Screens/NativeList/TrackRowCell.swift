import UIKit

/// What a track's row on an album's screen shows.
struct TrackRowContent {
    var track: Child
    /// The track's artist, when it isn't the album's.
    var artist: String?
    var isAvailable: Bool
    var download: DownloadState
    var isPlaying: Bool
    var isFirst: Bool
    var isLast: Bool
}

/// One track's row in an album's list: its number (or the playing indicator), title and artist,
/// download status and menu, between lines of the row's own — drawn by UIKit.
final class TrackRowCell: NativeListCell {
    private enum Metrics {
        /// The screen's margin, and the row's own inside it.
        static let side: CGFloat = 16
        static let inset: CGFloat = 4
        static let vertical: CGFloat = 16
        static let spacing: CGFloat = 12
        /// The narrowest the number's column is; the playing indicator is as wide.
        static let glyph: CGFloat = 20
        static let indicatorHeight: CGFloat = 18
        static let menuHeight: CGFloat = 20
    }

    /// Where the lines between rows start: under the titles.
    private static let ruleLeading = Metrics.side + Metrics.inset + Metrics.glyph + Metrics.spacing

    private var row: TrackRowContent?
    private let content = UIView()
    private let number = UILabel()
    private let title = UILabel()
    private let artist = UILabel()
    private let status = SongTableDownloadStatus()
    private lazy var menuButton = makeMenuButton()
    private let topRule = RowRule()
    private let bottomRule = RowRule()
    private weak var badge: UIView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        automaticallyUpdatesBackgroundConfiguration = false
        backgroundConfiguration = .clear()

        number.font = .preferredFont(forTextStyle: .callout)
        number.textColor = .secondaryLabel
        title.font = .preferredFont(forTextStyle: .callout)
        title.numberOfLines = 0
        artist.font = .preferredFont(forTextStyle: .caption1)
        artist.textColor = .secondaryLabel
        artist.numberOfLines = 0
        for label in [number, title, artist] { label.adjustsFontForContentSizeCategory = true }

        [number, title, artist].forEach(content.addSubview)
        [content, status, menuButton, topRule, bottomRule].forEach(contentView.addSubview)
        content.isAccessibilityElement = true
        content.accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used from a storyboard") }

    // MARK: - Content

    /// Cheap when nothing has changed, as when a cell that was prepared ahead comes on screen.
    func show(_ row: TrackRowContent) {
        let old = self.row
        self.row = row
        if old?.track != row.track || old?.artist != row.artist {
            number.text = row.track.track.map(String.init) ?? ""
            title.text = row.track.title
            artist.text = row.artist
            artist.isHidden = row.artist == nil
            content.accessibilityLabel = [number.text, row.track.title, row.artist]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
            setNeedsLayout()
        }
        if old?.isPlaying != row.isPlaying { setNeedsLayout() }
        number.isHidden = row.isPlaying
        if status.show(row.download) { setNeedsLayout() }
        // As `dimmedIfUnavailable` and a disabled button drew it.
        content.alpha = row.isAvailable ? 1 : 0.2
        menuButton.isEnabled = row.isAvailable
        content.accessibilityTraits = row.isAvailable ? .button : [.button, .notEnabled]
        topRule.isHidden = !row.isFirst
    }

    /// The playing indicator, in the number's place — or none.
    func showBadge(_ view: UIView?) {
        if let badge, badge !== view, badge.superview === contentView { badge.removeFromSuperview() }
        badge = view
        guard let view else { return }
        if view.superview !== contentView { contentView.addSubview(view) }
        setNeedsLayout()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        showBadge(nil)
        row = nil
    }

    /// A held row dims as a plain SwiftUI button does.
    override var isHighlighted: Bool {
        didSet { contentView.alpha = isHighlighted && row?.isAvailable == true ? 0.75 : 1 }
    }

    // MARK: - Layout

    private var menuGlyphWidth: CGFloat { ceil(menuButton.image(for: .normal)?.size.width ?? 22) }

    private var glyphWidth: CGFloat {
        guard row?.isPlaying != true else { return Metrics.glyph }
        let fitting = CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        return max(Metrics.glyph, number.sizeThatFits(fitting).width)
    }

    private var textLeading: CGFloat { Metrics.side + Metrics.inset + glyphWidth + Metrics.spacing }

    /// Where the trailing controls start, for a row `width` wide.
    private func controlsLeading(in width: CGFloat) -> CGFloat {
        let menu = width - Metrics.side - Metrics.inset - menuGlyphWidth
        return status.isShowing ? menu - Metrics.spacing - status.side : menu
    }

    private func textHeights(in width: CGFloat) -> (width: CGFloat, title: CGFloat, artist: CGFloat) {
        let textWidth = max(0, controlsLeading(in: width) - Metrics.spacing - textLeading)
        let fitting = CGSize(width: textWidth, height: .greatestFiniteMagnitude)
        return (
            textWidth, title.sizeThatFits(fitting).height,
            artist.isHidden ? 0 : artist.sizeThatFits(fitting).height
        )
    }

    private func blockHeight(title: CGFloat, artist height: CGFloat) -> CGFloat {
        title + (height > 0 ? spacing(above: artist.font) + height : 0)
    }

    override func rowHeight(in width: CGFloat) -> CGFloat {
        let text = textHeights(in: width)
        return pixel(max(Metrics.menuHeight, blockHeight(title: text.title, artist: text.artist)))
            + 2 * Metrics.vertical
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        content.frame = bounds
        let leading = Metrics.side + Metrics.inset
        let text = textHeights(in: bounds.width)
        let top = pixel((bounds.height - blockHeight(title: text.title, artist: text.artist)) / 2)
        title.frame = CGRect(x: textLeading, y: top, width: text.width, height: text.title)
        artist.frame = CGRect(
            x: textLeading, y: top + text.title + spacing(above: artist.font),
            width: text.width, height: text.artist
        )
        // Centred in its column on whole pixels, as SwiftUI places a text.
        let size = number.intrinsicContentSize
        number.frame = CGRect(
            x: leading + pixel((glyphWidth - size.width) / 2), y: pixel((bounds.height - size.height) / 2),
            width: size.width, height: size.height
        )
        // Unless it has moved on to another cell meanwhile.
        if badge?.superview === contentView {
            badge?.frame = CGRect(
                x: leading, y: pixel((bounds.height - Metrics.indicatorHeight) / 2),
                width: Metrics.glyph, height: Metrics.indicatorHeight
            )
        }
        menuButton.frame = CGRect(
            x: bounds.width - leading - menuGlyphWidth, y: pixel((bounds.height - Metrics.menuHeight) / 2),
            width: menuGlyphWidth, height: Metrics.menuHeight
        )
        status.frame = CGRect(
            x: controlsLeading(in: bounds.width), y: pixel((bounds.height - status.side) / 2),
            width: status.side, height: status.side
        )

        let line = 1 / screenScale
        topRule.frame = CGRect(x: Metrics.side, y: 0, width: bounds.width - 2 * Metrics.side, height: line)
        let ruleLeading = row?.isLast == true ? Metrics.side : Self.ruleLeading
        bottomRule.frame = CGRect(
            x: ruleLeading, y: bounds.height - line, width: bounds.width - Metrics.side - ruleLeading, height: line
        )
    }
}
