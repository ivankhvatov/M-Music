import UIKit

/// What the rows of a `NativeList` have in common: their frames are worked out by hand, so that
/// building one during a fast scroll takes next to no time, and their height follows from their
/// width.
class NativeListCell: UICollectionViewListCell {
    /// What `.secondary` is inside a `List` row's button: the text colour, at half strength.
    static let buttonSecondary = UIColor { UIColor.label.resolvedColor(with: $0).withAlphaComponent(0.5) }

    /// What a row's menu button and download mark are drawn in.
    static let accessory = UIColor.secondaryLabel

    /// A menu button that can't be used: half as strong again.
    static let accessoryDisabled = UIColor {
        let color = UIColor.secondaryLabel.resolvedColor(with: $0)
        return color.withAlphaComponent(color.cgColor.alpha / 2)
    }
    
    static let download = UIColor.tertiaryLabel

    /// The row's menu, asked for when it's opened.
    var menuElements: (() -> [UIMenuElement])?

    /// How tall the row is, `width` wide.
    func rowHeight(in width: CGFloat) -> CGFloat { 44 }

    override func preferredLayoutAttributesFitting(
        _ attributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        let result = attributes.copy() as? UICollectionViewLayoutAttributes ?? attributes
        result.size.height = rowHeight(in: attributes.size.width)
        return result
    }

    /// `value` on a whole pixel.
    func pixel(_ value: CGFloat) -> CGFloat {
        (value * screenScale).rounded() / screenScale
    }

    var screenScale: CGFloat { max(traitCollection.displayScale, 1) }

    /// What a `VStack` leaves between two `Text`s unless told otherwise: the lower one's leading,
    /// up to a whole pixel. It depends on the font — 2 points under the standard callout size, none
    /// at the smallest and largest.
    func spacing(above font: UIFont) -> CGFloat {
        (max(0, font.leading) * screenScale).rounded(.up) / screenScale
    }

    /// The menu button of a row: its glyph alone, as small as it looks, with the menu made when
    /// it's opened — for what the cell shows then, not for every row scrolled by.
    func makeMenuButton(pointSize: CGFloat = 18) -> UIButton {
        let button = RowMenuButton(type: .custom)
        let dots = UIImage(systemName: "ellipsis", withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize))
        button.setImage(dots, for: .normal)
        // Offline, for what can't be used: dimmer still, as a disabled `Menu` is.
        button.setImage(dots?.withTintColor(Self.accessoryDisabled, renderingMode: .alwaysOriginal), for: .disabled)
        button.tintColor = Self.accessory
        button.showsMenuAsPrimaryAction = true
        button.accessibilityLabel = String(localized: "More")
        button.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                completion(self?.menuElements?() ?? [])
            }
        ])
        return button
    }
}

/// A button as small as its glyph that is easy to touch all the same.
private final class RowMenuButton: UIButton {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -11, dy: -12).contains(point)
    }
}

/// A line one pixel thick, for the rows that draw their own.
final class RowRule: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        // `Color.secondary.opacity(0.75)`.
        backgroundColor = UIColor { UIColor.secondaryLabel.resolvedColor(with: $0).withAlphaComponent(0.45) }
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used from a storyboard") }
}
