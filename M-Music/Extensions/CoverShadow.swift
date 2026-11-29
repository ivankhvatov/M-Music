import SwiftUI
import UIKit

extension View {
    /// The size, rounded corners and hairline of a screen's large cover.
    func largeCoverOutline(_ size: CGSize) -> some View {
        frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: CoverShadow.cornerRadius))
            .overlay(
                RoundedRectangle(cornerRadius: CoverShadow.cornerRadius)
                    .stroke(Color.secondary, lineWidth: 0.15)
            )
    }
}

/// The soft shadow under a screen's large cover, drawn by a layer that's told its outline.
///
/// SwiftUI's `.shadow` leaves the system to work the outline out of the picture itself, again for
/// every frame in which anything over it is drawn: with the expanded player over such a screen,
/// that alone dropped frames throughout the player's animations. This looks the same under an
/// opaque picture, which a cover is; the see-through placeholder keeps `.shadow`.
struct CoverShadow: UIViewRepresentable {
    static let cornerRadius: CGFloat = 10

    func makeUIView(context: Context) -> Surface {
        Surface()
    }

    func updateUIView(_ view: Surface, context: Context) {}

    final class Surface: UIView {
        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            layer.shadowColor = UIColor.black.cgColor
            layer.shadowOpacity = 0.5
            layer.shadowRadius = 20
            layer.shadowOffset = .zero
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: CoverShadow.cornerRadius).cgPath
        }
    }
}
