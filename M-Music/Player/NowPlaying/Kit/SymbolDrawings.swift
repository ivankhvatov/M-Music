import SwiftUI
import UIKit

/// Symbols as SwiftUI draws them, for the views whose symbols Core Animation moves. Kept, as the
/// player's buttons are built afresh each time the app comes back.
@MainActor
enum SymbolDrawings {
    private static var drawn: [String: UIImage] = [:]

    static func image(of content: some View, named name: String, scale: CGFloat) -> UIImage? {
        let key = "\(name) \(scale)"
        if let image = drawn[key] { return image }
        let renderer = ImageRenderer(content: content)
        renderer.scale = scale
        let image = renderer.uiImage
        drawn[key] = image
        return image
    }
}
