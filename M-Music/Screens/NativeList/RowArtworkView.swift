import UIKit

/// A row's artwork in a `NativeList`, as `CachedAsyncImage` shows it in a SwiftUI row: a
/// placeholder with a symbol until the picture is loaded, then the picture, either fitted into the
/// square (keeping its own shape, with rounded corners and a hairline following it) or filling a
/// circle.
final class RowArtworkView: UIView {
    struct Style: Equatable {
        var isCircle = false
        /// The hairline round the picture, centred on its edge as SwiftUI strokes it. A layer's
        /// own border is drawn inside the edge, and one this thin doesn't show.
        var borderWidth: CGFloat = 0.1
        var symbol = "music.note"
        /// The colour of the hairline and the symbol, and, fainter, of the placeholder.
        var tint: UIColor
        var placeholderOpacity: CGFloat = 0.15
    }

    private static let cornerRadius: CGFloat = 4

    private let placeholder = UIView()
    private let symbol = UIImageView()
    private let picture = UIImageView()
    private let outline = CAShapeLayer()

    /// The picture that's showing, before any muting.
    private(set) var image: UIImage?

    private var style: Style?
    private var url: URL?
    private var loading: Task<Void, Never>?
    private var isMuted = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        symbol.contentMode = .center
        symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body)
        placeholder.addSubview(symbol)
        picture.clipsToBounds = true
        outline.fillColor = nil
        // It moves with the picture, without animating on its own.
        outline.actions = ["bounds": NSNull(), "position": NSNull(), "path": NSNull(), "hidden": NSNull()]
        addSubview(placeholder)
        addSubview(picture)
        layer.addSublayer(outline)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: RowArtworkView, _) in
            view.updateBorderColor()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used from a storyboard") }

    /// Cheap when nothing has changed, as when a cell that was prepared ahead comes on screen.
    /// `isMuted` takes most of the colour out: artwork of what isn't available offline.
    func show(_ url: URL?, maxPixelSize: Int? = ImageCache.standardMaxPixelSize, style: Style, isMuted: Bool = false) {
        if style != self.style { apply(style) }
        let muteChanged = isMuted != self.isMuted
        self.isMuted = isMuted
        if url != self.url || (image == nil && loading == nil) {
            load(url, maxPixelSize: maxPixelSize)
        } else if muteChanged {
            showArtwork(image)
        }
    }

    /// Forgets what it showed: its cell is about to show something else.
    func reset() {
        loading?.cancel()
        loading = nil
        url = nil
        image = nil
    }

    private func apply(_ style: Style) {
        self.style = style
        symbol.image = UIImage(systemName: style.symbol)
        symbol.tintColor = style.tint
        placeholder.backgroundColor = UIColor { [tint = style.tint, opacity = style.placeholderOpacity] in
            let color = tint.resolvedColor(with: $0)
            return color.withAlphaComponent(color.cgColor.alpha * opacity)
        }
        picture.contentMode = style.isCircle ? .scaleAspectFill : .scaleToFill
        outline.lineWidth = style.borderWidth
        updateBorderColor()
        setNeedsLayout()
    }

    private func updateBorderColor() {
        outline.strokeColor = style?.tint.resolvedColor(with: traitCollection).cgColor
    }

    private func load(_ url: URL?, maxPixelSize: Int?) {
        loading?.cancel()
        loading = nil
        self.url = url
        let cached = url.flatMap { ImageCache.shared.image(for: $0, maxPixelSize: maxPixelSize) }
        showArtwork(cached)
        guard cached == nil, let url else { return }
        loading = Task { @MainActor [weak self] in
            let image = await ImageCache.shared.load(url, maxPixelSize: maxPixelSize)
            guard !Task.isCancelled, let self, self.url == url else { return }
            self.loading = nil
            guard let image else { return }
            self.showArtwork(image)
        }
    }

    private func showArtwork(_ image: UIImage?) {
        self.image = image
        picture.image = isMuted ? image?.muted() : image
        picture.isHidden = image == nil
        outline.isHidden = image == nil || style?.isCircle == true
        placeholder.isHidden = image != nil
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let isCircle = style?.isCircle == true
        let radius = isCircle ? bounds.width / 2 : Self.cornerRadius
        // SwiftUI's rounded rectangles have continuous corners.
        for layer in [picture.layer, placeholder.layer] { layer.cornerCurve = isCircle ? .circular : .continuous }
        placeholder.frame = bounds
        placeholder.layer.cornerRadius = radius
        symbol.frame = placeholder.bounds
        // The picture keeps its own shape (its longer side filling the square), and the rounded
        // corners and outline follow it. In a circle it fills the whole of it.
        if !isCircle, let size = image?.size, size.width > 0, size.height > 0 {
            let ratio = min(bounds.width / size.width, bounds.height / size.height)
            let fitted = CGSize(width: size.width * ratio, height: size.height * ratio)
            picture.frame = CGRect(
                x: bounds.midX - fitted.width / 2, y: bounds.midY - fitted.height / 2,
                width: fitted.width, height: fitted.height
            )
        } else {
            picture.frame = bounds
        }
        picture.layer.cornerRadius = radius
        outline.frame = picture.frame
        if outline.path?.boundingBoxOfPath.size != picture.bounds.size {
            outline.path = UIBezierPath(roundedRect: outline.bounds, cornerRadius: Self.cornerRadius).cgPath
        }
    }
}

private extension UIImage {
    /// With most of its colour taken out: the look of artwork that isn't available offline.
    func muted() -> UIImage {
        guard let source = CIImage(image: self) else { return self }
        let filtered = source.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.3])
        guard let result = CIContext.muting.createCGImage(filtered, from: filtered.extent) else { return self }
        return UIImage(cgImage: result, scale: scale, orientation: imageOrientation)
    }
}

private extension CIContext {
    static let muting = CIContext()
}
