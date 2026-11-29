import SwiftUI
import Testing
import UIKit
@testable import M_Music

/// The screen a list's row opens zooms out of the row's artwork, which needs the row to have its
/// zoom source for as long as that screen is opening, open or closing.
@MainActor
struct NativeListZoomTests {
    private let ids = ["a", "b", "c"]

    /// A list as the album list is, in a window of its own, not yet on screen as far as it knows.
    @MainActor
    private final class Screen {
        let controller = NativeListController<String>()
        private let window: UIWindow

        init(ids: [String]) throws {
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            window.isHidden = false
            controller.view.frame = window.bounds
            window.addSubview(controller.view)
            let namespace = Namespace().wrappedValue
            controller.show(NativeList(
                items: ids,
                id: { $0 },
                row: { id in
                    .media(MediaRowContent(
                        key: id, title: id, artworkSide: 64, symbol: "music.note", isAvailable: true,
                        zoom: ZoomSource(id: FlexibleID(id), namespace: namespace)
                    ))
                }
            ), environment: EnvironmentValues())
            controller.view.layoutIfNeeded()
        }

        /// The list starts to come onto the screen; `finishAppearing` brings it all the way.
        func startAppearing() { controller.beginAppearanceTransition(true, animated: false) }

        func finishAppearing() { controller.endAppearanceTransition() }

        func appear() {
            startAppearing()
            finishAppearing()
        }

        func disappear() {
            controller.beginAppearanceTransition(false, animated: false)
            controller.endAppearanceTransition()
        }

        /// As a touch does: the row is selected, and the list is told.
        func tap(_ row: Int) {
            let path = IndexPath(item: row, section: 1)
            controller.collectionView.selectItem(at: path, animated: false, scrollPosition: [])
            controller.collectionView(controller.collectionView, didSelectItemAt: path)
        }

        func rowsWithZoomSource() throws -> [Int] {
            try (0..<3).filter { row in
                let cell = controller.collectionView.cellForItem(at: IndexPath(item: row, section: 1))
                return try #require(cell as? MediaRowCell).hasZoomSource
            }
        }

        var markedRows: [Int] { (controller.collectionView.indexPathsForSelectedItems ?? []).map(\.item) }
    }

    @Test func aRowKeepsItsZoomSourceUntilTheListIsBack() throws {
        let screen = try Screen(ids: ids)
        screen.appear()
        screen.tap(0)
        screen.disappear()
        #expect(try screen.rowsWithZoomSource() == [0])
        screen.startAppearing()
        #expect(try screen.rowsWithZoomSource() == [0])
        screen.finishAppearing()
        #expect(try screen.rowsWithZoomSource() == [])
        #expect(screen.markedRows == [])
    }

    /// Tapping a row while the last one's screen is still closing ends the closing at once, so the
    /// list appears with the new row's screen about to open.
    @Test(arguments: [2, 0]) func aRowOpenedWhileTheLastScreenIsClosingKeepsItsZoomSource(_ next: Int) throws {
        let screen = try Screen(ids: ids)
        screen.appear()
        screen.tap(0)
        screen.disappear()
        screen.startAppearing()
        screen.tap(next)
        screen.finishAppearing()
        #expect(try screen.rowsWithZoomSource() == [next])
        #expect(screen.markedRows == [next])

        // Its screen opens, and closes in its own time.
        screen.disappear()
        screen.appear()
        #expect(try screen.rowsWithZoomSource() == [])
        #expect(screen.markedRows == [])
    }
}
