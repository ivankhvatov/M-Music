import SwiftUI
import Testing
import UIKit
@testable import M_Music

private let textSizes: [(UIContentSizeCategory, DynamicTypeSize)] = [
    (.extraSmall, .xSmall), (.small, .small), (.medium, .medium), (.large, .large), (.extraLarge, .xLarge),
    (.extraExtraLarge, .xxLarge), (.extraExtraExtraLarge, .xxxLarge), (.accessibilityMedium, .accessibility1),
    (.accessibilityLarge, .accessibility2), (.accessibilityExtraLarge, .accessibility3),
    (.accessibilityExtraExtraLarge, .accessibility4), (.accessibilityExtraExtraExtraLarge, .accessibility5),
]

private func song(_ number: Int, artist: String? = "Sky Paper 6") -> Child {
    Child(
        id: FlexibleID("QueueTableTests-\(number)"), title: "Amber \(number)", album: nil, artist: artist,
        track: nil, year: nil, genre: nil, coverArt: nil, size: nil, contentType: nil, suffix: nil, duration: nil,
        bitRate: nil, discNumber: nil, starred: nil, albumId: nil, artistId: nil, replayGain: nil
    )
}

private func entries(_ count: Int) -> [QueueEntry] {
    (0..<count).map { QueueEntry(id: "QueueTableTests-\($0)#0", track: song($0)) }
}

/// The up-next list is a table that knows every row's height before it builds any of them.
@MainActor
struct QueueTableTests {
    private let width: CGFloat = 402

    private func window() throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: width, height: 874)
        window.isHidden = false
        return window
    }

    @Test func aRowIsAsTallAsTheSwiftUIListsRowWas() throws {
        let window = try window()
        defer { window.isHidden = true }
        for (category, textSize) in textSizes {
            window.traitOverrides.preferredContentSizeCategory = category
            window.updateTraitsIfNeeded()
            let metrics = QueueRowMetrics(traits: window.traitCollection)
            for track in [song(1), song(2, artist: nil)] {
                // The artwork, the title and artist on a line each, and the handle.
                let row = HStack(spacing: 12) {
                    HStack(spacing: 12) {
                        Color.clear.frame(width: 44, height: 44)
                        VStack(alignment: .leading) {
                            Text(track.title).font(.callout)
                            if let artist = track.artist { Text(artist).font(.caption) }
                        }
                        .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "line.3.horizontal").font(.system(size: 22)).frame(height: 20)
                }
                .environment(\.dynamicTypeSize, textSize)
                .environment(\.displayScale, window.traitCollection.displayScale)
                let hosted = UIHostingController(rootView: row)
                    .sizeThatFits(in: CGSize(width: width - 64, height: 10_000)).height
                #expect(
                    abs(metrics.height(hasArtist: track.artist != nil) - (hosted + 12)) < 0.05,
                    "\(category.rawValue), artist \(track.artist != nil)"
                )
            }
        }
    }

    @Test func theWholeQueueIsLaidOutWithOnlyTheRowsOnScreenBuilt() throws {
        let window = try window()
        defer { window.isHidden = true }
        let controller = QueueTableController()
        window.rootViewController = controller
        controller.view.frame = CGRect(x: 0, y: 0, width: width, height: 389)
        controller.show(QueueTable(entries: entries(2445), sourceName: "Songs"), animated: false)
        controller.view.layoutIfNeeded()

        let table = controller.tableView
        let header = try #require(table.tableHeaderView).frame.height
        let height = QueueRowMetrics(traits: controller.traitCollection).height(hasArtist: true)
        // At rest the title sits below the fade at the top.
        #expect(table.contentOffset.y == -PlayerQueueList.FadeMask.topFade)
        #expect(table.numberOfRows(inSection: 0) == 2445)
        #expect(abs(table.contentSize.height - (header + 2445 * height)) < 0.5)
        #expect(table.visibleCells.count < 12)
        // Where a row far down is, is known without the rows above it ever having been built.
        let far = table.rectForRow(at: IndexPath(row: 2000, section: 0))
        #expect(abs(far.minY - (header + 2000 * height)) < 0.5)
        table.contentOffset.y = far.minY
        table.layoutIfNeeded()
        #expect(abs(table.contentSize.height - (header + 2445 * height)) < 0.5)
    }

    @Test func theTitleTakesItsNewHeightAsTheTextSizeChanges() throws {
        let window = try window()
        defer { window.isHidden = true }
        window.traitOverrides.preferredContentSizeCategory = .large
        let controller = QueueTableController()
        window.rootViewController = controller
        controller.view.frame = CGRect(x: 0, y: 0, width: width, height: 389)
        controller.show(QueueTable(entries: entries(20), sourceName: "Songs"), animated: false)
        controller.view.layoutIfNeeded()

        for (category, textSize) in [textSizes[7], textSizes[1], textSizes[11]] {
            window.traitOverrides.preferredContentSizeCategory = category
            window.updateTraitsIfNeeded()
            controller.view.layoutIfNeeded()
            let expected = UIHostingController(rootView: QueueHeader(sourceName: "Songs", textSize: textSize))
                .sizeThatFits(in: CGSize(width: width, height: 10_000)).height
            let header = try #require(controller.tableView.tableHeaderView)
            #expect(abs(header.frame.height - expected) < 0.5, "\(category.rawValue)")
        }
    }

    @Test func scrolledDownTheRowsStayPutAsTheQueueMovesOnAndBack() throws {
        let window = try window()
        defer { window.isHidden = true }
        let controller = QueueTableController()
        window.rootViewController = controller
        controller.view.frame = CGRect(x: 0, y: 0, width: width, height: 389)
        let all = entries(100)
        controller.show(QueueTable(entries: all, sourceName: "Songs"), animated: false)
        controller.view.layoutIfNeeded()

        let table = controller.tableView
        let height = QueueRowMetrics(traits: controller.traitCollection).height(hasArtist: true)
        table.contentOffset.y = 1000
        table.layoutIfNeeded()

        // Three rows leave from above the screen, and one comes back.
        controller.show(QueueTable(entries: Array(all.dropFirst(3)), sourceName: "Songs"), animated: false)
        #expect(abs(table.contentOffset.y - (1000 - 3 * height)) < 0.5)
        controller.show(QueueTable(entries: Array(all.dropFirst(2)), sourceName: "Songs"), animated: true)
        #expect(abs(table.contentOffset.y - (1000 - 2 * height)) < 0.5)

        // Rows that were on screen leave too: no further up than the top.
        controller.show(QueueTable(entries: Array(all.dropFirst(40)), sourceName: "Songs"), animated: false)
        #expect(table.contentOffset.y == -PlayerQueueList.FadeMask.topFade)

        // With the title in sight it stays put, and the rows move under it.
        controller.show(QueueTable(entries: Array(all.dropFirst(41)), sourceName: "Songs"), animated: false)
        #expect(table.contentOffset.y == -PlayerQueueList.FadeMask.topFade)

        // Another order is not the queue moving on: the list stays where it is.
        controller.show(QueueTable(entries: all, sourceName: "Songs"), animated: false)
        table.contentOffset.y = 1000
        controller.show(QueueTable(entries: Array(all.reversed()), sourceName: "Songs"), animated: false)
        #expect(table.contentOffset.y == 1000)
    }

    @Test func everyRowOnScreenMovesToItsPlaceInANewOrder() throws {
        let window = try window()
        defer { window.isHidden = true }
        let controller = QueueTableController()
        window.rootViewController = controller
        controller.view.frame = CGRect(x: 0, y: 0, width: width, height: 389)
        let all = entries(2445)
        controller.show(QueueTable(entries: all, sourceName: "Songs"), animated: false)
        controller.view.layoutIfNeeded()

        let table = controller.tableView
        controller.show(QueueTable(entries: all.reversed(), sourceName: "Songs"), animated: true)

        // The rows that have come on screen are all on their way there, from far down the list.
        let cells = table.visibleCells.compactMap { $0 as? QueueCell }
        #expect(!cells.isEmpty)
        for cell in cells {
            #expect(cell.layer.animationKeys()?.isEmpty == false)
            #expect(cell.transform == .identity)
            #expect(cell.alpha == 1)
        }
        #expect(table.contentOffset.y == -PlayerQueueList.FadeMask.topFade)
    }

    @Test func rowsOnTheirWayOutAreOutOfSight() throws {
        let window = try window()
        defer { window.isHidden = true }
        let controller = QueueTableController()
        window.rootViewController = controller
        controller.view.frame = CGRect(x: 0, y: 0, width: width, height: 389)
        controller.show(QueueTable(entries: entries(20)), animated: false)
        controller.view.layoutIfNeeded()
        controller.show(QueueTable(entries: entries(20), hiddenCount: 2), animated: false)

        func alpha(_ row: Int) -> CGFloat? {
            (controller.tableView.cellForRow(at: IndexPath(row: row, section: 0)) as? QueueCell)?.row.alpha
        }
        #expect(alpha(0) == 0)
        #expect(alpha(1) == 0)
        #expect(alpha(2) == 1)

        controller.show(QueueTable(entries: Array(entries(20).dropFirst(2))), animated: false)
        controller.view.layoutIfNeeded()
        #expect(controller.tableView.numberOfRows(inSection: 0) == 18)
        #expect(alpha(0) == 1)
    }
}
