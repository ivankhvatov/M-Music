import SwiftUI
import UIKit

/// How many times the app has come back to the foreground.
///
/// Read through `Observation`, so a view that reads it in its body is updated when it changes. It is
/// fed by the application's notification rather than `scenePhase`: that isn't reliably delivered
/// inside every hosting hierarchy (the tab bar's bottom accessory, notably), and the player's buttons
/// live in several.
///
/// The player's buttons use it to start over each time the app returns: an animation that was in
/// flight when the app left the screen isn't always finished, or replayed, on the way back, and the
/// view is then left standing in the middle of it — see `PlayerButton`.
@MainActor
@Observable
final class AppActivity {
    static let shared = AppActivity()

    /// Bumped each time the app is about to come back from the background. Used as a view identity,
    /// so what hangs on it is built afresh on every return.
    ///
    /// On the way in (`willEnterForeground`), before anything can be touched — not once the app is
    /// active again, which comes about half a second later, with the app already on screen and
    /// taking taps: rebuilding then destroyed a button's press under the finger.
    private(set) var foregroundCount = 0

    private init() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                ScrollActivity.shared.pause(for: 1.0)
                self?.foregroundCount &+= 1
            }
        }
    }
}
