import SwiftUI
import Testing
import UIKit
@testable import M_Music

/// A list stays where it is while a screen opens over it, though UIKit gives it more room at the
/// top meanwhile — its large title's — and lets go of its place only once that room is gone.
@MainActor
struct NativeListInsetTests {
    private let title: CGFloat = 52
    private let scrolled: CGFloat = 400

    @Test func aListKeepsItsPlaceUntilItHasItsRoomBack() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        let list = NativeListController<String>()
        let screen = UIViewController()
        let navigation = UINavigationController(rootViewController: screen)
        window.rootViewController = navigation
        window.isHidden = false
        screen.addChild(list)
        list.view.frame = screen.view.bounds
        screen.view.addSubview(list.view)
        list.didMove(toParent: screen)
        list.show(NativeList(
            items: (0..<100).map(String.init),
            id: { $0 },
            row: { id in
                .media(MediaRowContent(key: id, title: id, artworkSide: 64, symbol: "music.note", isAvailable: true))
            }
        ), environment: EnvironmentValues())
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let collection = try #require(list.collectionView)
        collection.contentOffset.y = scrolled
        var isHeld: Bool { collection.contentInsetAdjustmentBehavior == .never }

        // A screen starts to open over the list, which is given the title's room.
        navigation.pushViewController(UIViewController(), animated: true)
        screen.additionalSafeAreaInsets.top = title
        window.layoutIfNeeded()
        #expect(isHeld)
        #expect(collection.contentOffset.y == scrolled)

        // It's closed before it has opened: the list is on top again, with that room still.
        navigation.popViewController(animated: false)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(700))
        #expect(navigation.topViewController === screen)
        #expect(isHeld)
        #expect(collection.contentOffset.y == scrolled)

        // The list's own room again.
        screen.additionalSafeAreaInsets.top = 0
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        #expect(!isHeld)
        #expect(collection.contentOffset.y == scrolled)
    }
}
