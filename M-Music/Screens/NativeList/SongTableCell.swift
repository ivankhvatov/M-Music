import UIKit

/// What a song's row shows.
struct SongRowContent {
    var track: Child
    var artworkURL: URL?
    var isAvailable: Bool
    var download: DownloadState
    var isPlaying = false
    /// Replaces the artist's line — the search results say what the item is there.
    var subtitle: String?
    var layout = SongRowLayout.songs
}

/// How a screen sets its song rows, as it did `SongRow`s.
struct SongRowLayout: Equatable {
    var artworkSide = ImageCache.RowArtwork.song
    /// Room above and below the content.
    var padding: CGFloat = 6
    /// And more of it above a list's first row or below its last.
    var extraTop: CGFloat = 0
    var extraBottom: CGFloat = 0
    var minContentHeight: CGFloat = 0
    /// Title and second line at 18 and 14 points whatever the text size, as the search results
    /// have them, rather than in the callout and caption styles.
    var hasFixedFonts = false
    /// The row's own lines, as a playlist's tracklist draws them: one above the first row, and one
    /// under each — starting at the title, but for the last row's.
    var hasRules = false
    var isFirst = false
    var isLast = false
    /// A row that isn't available shows its second line as strong as its title, as the songs
    /// list's rows did; the other lists' keep it fainter.
    var isEvenlyDimmed = false

    static let songs = SongRowLayout(isEvenlyDimmed: true)
    static let search = SongRowLayout(artworkSide: 56, minContentHeight: 56, hasFixedFonts: true)

    static func playlist(isFirst: Bool, isLast: Bool) -> SongRowLayout {
        SongRowLayout(
            padding: 8, extraTop: isFirst ? 12 : 0, extraBottom: isLast ? 12 : 0, hasRules: true,
            isFirst: isFirst, isLast: isLast
        )
    }
}

/// One song's row in a `NativeList`: the same artwork, title and artist, download status and menu
/// as `SongRow`, drawn by UIKit.
final class SongTableCell: NativeListCell {
    private enum Metrics {
        static let side: CGFloat = 16
        static let spacing: CGFloat = 12
        /// Between the text and the trailing controls: `SongRow`'s spacing on both sides of its
        /// spacer, and the spacer's own least width.
        static let textToControls: CGFloat = 32
        /// The menu button, around its glyph: the menu opens from it.
        static let menuHeight: CGFloat = 20
    }

    static let sideInset = Metrics.side

    /// Where the text starts, and so the separators of a list of these rows.
    static func textLeading(artworkSide: CGFloat) -> CGFloat { Metrics.side + artworkSide + Metrics.spacing }

    private var track: Child?
    private var subtitle: String?
    private var layout = SongRowLayout.songs

    private let content = UIView()
    private let artwork = RowArtworkView()
    private let title = UILabel()
    private let artist = UILabel()
    private let status = SongTableDownloadStatus()
    private lazy var menuButton = makeMenuButton()
    private let topRule = RowRule()
    private let bottomRule = RowRule()
    private weak var badge: UIView?
    private var isAvailable = true

    private static let artworkStyle = RowArtworkView.Style(tint: NativeListCell.buttonSecondary)

    override init(frame: CGRect) {
        super.init(frame: frame)
        // No highlight or selection colour: a touched row dims, as a plain SwiftUI button does.
        automaticallyUpdatesBackgroundConfiguration = false
        backgroundConfiguration = .clear()

        title.numberOfLines = 0
        artist.textColor = Self.buttonSecondary
        artist.numberOfLines = 0
        setFonts()

        [artwork, title, artist].forEach(content.addSubview)
        [content, status, menuButton, topRule, bottomRule].forEach(contentView.addSubview)
        // The song is one button to VoiceOver, as a `List` row was; the menu is another.
        content.isAccessibilityElement = true
        content.accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used from a storyboard") }

    private func setFonts() {
        if layout.hasFixedFonts {
            title.font = .systemFont(ofSize: 18)
            artist.font = .systemFont(ofSize: 14)
        } else {
            title.font = .preferredFont(forTextStyle: .callout)
            artist.font = .preferredFont(forTextStyle: .caption1)
        }
        title.adjustsFontForContentSizeCategory = !layout.hasFixedFonts
        artist.adjustsFontForContentSizeCategory = !layout.hasFixedFonts
    }

    // MARK: - Content

    /// Cheap when nothing has changed, as when a cell that was prepared ahead comes on screen.
    func show(_ row: SongRowContent) {
        if row.layout != layout {
            let fontsChange = row.layout.hasFixedFonts != layout.hasFixedFonts
            layout = row.layout
            if fontsChange { setFonts() }
            setNeedsLayout()
        }
        topRule.isHidden = !(layout.hasRules && layout.isFirst)
        bottomRule.isHidden = !layout.hasRules
        if row.track != track || row.subtitle != subtitle {
            track = row.track
            subtitle = row.subtitle
            let second = row.subtitle ?? row.track.artist
            title.text = row.track.title
            artist.text = second
            artist.isHidden = second == nil
            content.accessibilityLabel = [row.track.title, second].compactMap { $0 }.joined(separator: ", ")
            setNeedsLayout()
        }
        if status.show(row.download) { setNeedsLayout() }
        isAvailable = row.isAvailable
        // As a disabled row of a `List` was drawn: dimmed twice over.
        content.alpha = isAvailable ? 1 : 0.2
        artist.textColor = !isAvailable && layout.isEvenlyDimmed ? .label : Self.buttonSecondary
        menuButton.isEnabled = isAvailable
        content.accessibilityTraits = isAvailable ? .button : [.button, .notEnabled]
        artwork.show(row.artworkURL, style: Self.artworkStyle, isMuted: !isAvailable)
    }

    /// The view marking the song that's playing, over the artwork — or none.
    func showBadge(_ view: UIView?) {
        if let badge, badge !== view, badge.superview === contentView { badge.removeFromSuperview() }
        badge = view
        guard let view else { return }
        if view.superview !== contentView { contentView.addSubview(view) }
        setNeedsLayout()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        artwork.reset()
        showBadge(nil)
        track = nil
    }

    /// A held row dims as a plain SwiftUI button does.
    override var isHighlighted: Bool {
        didSet { contentView.alpha = isHighlighted && isAvailable ? 0.75 : 1 }
    }

    // MARK: - Layout

    private struct TextLayout {
        let width: CGFloat
        let titleHeight: CGFloat
        let artistHeight: CGFloat
        let spacing: CGFloat
        var height: CGFloat { titleHeight + (artistHeight > 0 ? spacing + artistHeight : 0) }
    }

    private var textLeading: CGFloat { Self.textLeading(artworkSide: layout.artworkSide) }

    private var menuGlyphWidth: CGFloat { ceil(menuButton.image(for: .normal)?.size.width ?? 22) }

    /// Where the trailing controls start, for a row `width` wide.
    private func controlsLeading(in width: CGFloat) -> CGFloat {
        let menu = width - Metrics.side - menuGlyphWidth
        return status.isShowing ? menu - Metrics.spacing - status.side : menu
    }

    private func textLayout(in width: CGFloat) -> TextLayout {
        let textWidth = max(0, controlsLeading(in: width) - Metrics.textToControls - textLeading)
        let fitting = CGSize(width: textWidth, height: .greatestFiniteMagnitude)
        return TextLayout(
            width: textWidth,
            titleHeight: title.sizeThatFits(fitting).height,
            artistHeight: artist.isHidden ? 0 : artist.sizeThatFits(fitting).height,
            spacing: spacing(above: artist.font)
        )
    }

    override func rowHeight(in width: CGFloat) -> CGFloat {
        let content = max(layout.artworkSide, textLayout(in: width).height, layout.minContentHeight)
        return pixel(content) + 2 * layout.padding + layout.extraTop + layout.extraBottom
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        content.frame = bounds
        // The row itself, without the room a first or last row has besides.
        let top = layout.extraTop
        let height = bounds.height - layout.extraTop - layout.extraBottom
        let side = layout.artworkSide
        let text = textLayout(in: bounds.width)
        // A search result whose text is taller than its artwork: a `List` left both exactly in
        // the middle, between pixels where that's where it is.
        let isTallResult = layout.hasFixedFonts && text.height > side
        let place = { (value: CGFloat) in isTallResult ? value : self.pixel(value) }
        artwork.frame = CGRect(x: Metrics.side, y: top + place((height - side) / 2), width: side, height: side)
        // Unless it has moved on to another cell meanwhile.
        if badge?.superview === contentView { badge?.frame = artwork.frame }

        // On whole pixels, as `List` put it: a block no taller than the artwork on the one below.
        let centred = (height - text.height) / 2
        // The hundredth keeps a value already on a pixel from being pushed to the next.
        let textTop = top + (text.height < side
            ? (centred * screenScale - 0.01).rounded(.up) / screenScale : place(centred))
        title.frame = CGRect(x: textLeading, y: textTop, width: text.width, height: text.titleHeight)
        artist.frame = CGRect(
            x: textLeading, y: textTop + text.titleHeight + text.spacing,
            width: text.width, height: text.artistHeight
        )

        menuButton.frame = CGRect(
            x: bounds.width - Metrics.side - menuGlyphWidth, y: top + pixel((height - Metrics.menuHeight) / 2),
            width: menuGlyphWidth, height: Metrics.menuHeight
        )
        status.frame = CGRect(
            x: controlsLeading(in: bounds.width), y: top + pixel((height - status.side) / 2),
            width: status.side, height: status.side
        )

        let line = 1 / screenScale
        topRule.frame = CGRect(x: Metrics.side, y: top, width: bounds.width - 2 * Metrics.side, height: line)
        let leading = layout.isLast ? Metrics.side : textLeading
        bottomRule.frame = CGRect(
            x: leading, y: bounds.height - layout.extraBottom - line,
            width: bounds.width - Metrics.side - leading, height: line
        )
    }
}

/// `DownloadStatusIndicator` in UIKit: a filled glyph once a song is downloaded, a ring while it
/// is on its way.
final class SongTableDownloadStatus: UIView {
    private let glyph = UIImageView(
        image: UIImage(
            systemName: "arrow.down.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12)
        )
    )
    private let track = CAShapeLayer()
    private let progress = CAShapeLayer()
    private(set) var isShowing = false
    private var isRing = false
    private var shown: DownloadState?

    /// How wide and tall it is.
    var side: CGFloat { isRing ? 12 : ceil(glyph.image?.size.width ?? 14) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        glyph.tintColor = NativeListCell.buttonSecondary
        glyph.contentMode = .center
        addSubview(glyph)
        for ring in [track, progress] {
            ring.fillColor = nil
            ring.lineWidth = 2
            // From twelve o'clock, clockwise.
            ring.path = UIBezierPath(
                arcCenter: CGPoint(x: 6, y: 6), radius: 6, startAngle: -.pi / 2, endAngle: 3 * .pi / 2, clockwise: true
            ).cgPath
            layer.addSublayer(ring)
        }
        progress.lineCap = .round
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: SongTableDownloadStatus, _) in
            view.updateColors()
        }
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used from a storyboard") }

    private func updateColors() {
        let secondary = NativeListCell.buttonSecondary.resolvedColor(with: traitCollection)
        track.strokeColor = secondary.withAlphaComponent(secondary.cgColor.alpha * 0.25).cgColor
        progress.strokeColor = secondary.cgColor
    }

    /// Returns whether what's shown has changed.
    func show(_ state: DownloadState) -> Bool {
        guard state != shown else { return false }
        shown = state
        let fraction: Double?
        switch state {
        case .completed: fraction = nil
        case .queued: fraction = 0
        case .downloading(let value): fraction = value
        case .none, .failed:
            isShowing = false
            isHidden = true
            return true
        }
        isShowing = true
        isHidden = false
        isRing = fraction != nil
        glyph.isHidden = isRing
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.isHidden = !isRing
        progress.isHidden = !isRing
        // A stub stays visible even at nothing, so "queued" doesn't look like nothing at all.
        progress.strokeEnd = max(0.03, min(fraction ?? 0, 1))
        CATransaction.commit()
        setNeedsLayout()
        return true
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glyph.frame = bounds
    }
}
