import AppKit
import XCTest
@testable import MenuBarFolders

final class FolderTests: XCTestCase {
    let divider = CGRect(x: 120, y: 0, width: 10, height: 24)
    let folder = CGRect(x: 180, y: 0, width: 24, height: 24)

    func item(_ window: CGWindowID, _ title: String, x: CGFloat, onScreen: Bool = true) -> BarItem {
        BarItem(id: "example|\(title)", windowID: window, pid: 123, bundleID: "example", title: title,
                bounds: CGRect(x: x, y: 0, width: 20, height: 24), appName: "Example", isOnScreen: onScreen)
    }

    @MainActor
    func testRestoredAssignmentsNeedAnExactLiveWindow() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let original = FolderStore()
        original.load(defaults: defaults, directory: directory)
        let id = try XCTUnwrap(original.folders.first?.id)
        let first = item(42, "First", x: 80)
        let second = item(43, "Second", x: 100)
        original.file(first, in: id)
        original.file(second, in: FolderStore.hiddenID)

        let store = FolderStore()
        store.load(defaults: defaults, directory: directory)
        XCTAssertEqual(store.shownFolder(id)?.items.count, 0)
        store.updatePresence([item(44, "", x: 90)], parked: [:])
        XCTAssertEqual(store.shownFolder(id)?.items.count, 0)
        XCTAssertEqual(store.shownFolder(FolderStore.hiddenID)?.items.count, 0)

        let parked = item(42, "First", x: -3000, onScreen: false)
        let stale = item(43, "Second", x: 100, onScreen: false)
        store.updatePresence([parked, stale], parked: [42: first.id])
        XCTAssertEqual(store.shownFolder(id)?.items.map(\.id), [first.id])
        XCTAssertEqual(store.shownFolder(FolderStore.hiddenID)?.items.count, 0)
        store.updatePresence([], parked: [42: first.id])
        XCTAssertEqual(store.shownFolder(id)?.items.count, 0)
        XCTAssertEqual(store.filedIDs, [first.id, second.id])
        store.updatePresence([item(55, "First", x: 90)], parked: [:])
        XCTAssertEqual(store.shownFolder(id)?.items.map(\.id), [first.id])
        XCTAssertFalse(store.isCrowdedOut(id))

        // Off the bar with no divider: macOS ran out of room, nothing is lost.
        store.updatePresence([item(55, "First", x: 90, onScreen: false)], parked: [:])
        XCTAssertEqual(store.shownFolder(id)?.items.count, 0)
        XCTAssertTrue(store.isCrowdedOut(id))
        XCTAssertFalse(store.isCrowdedOut(FolderStore.hiddenID))
        store.updatePresence([], parked: [:])
        XCTAssertFalse(store.isCrowdedOut(id))
    }

    func testDividerRequiresVerifiedPlacementAndAnAccessibleFolder() throws {
        let filed = item(10, "Filed", x: 80)
        let loose = item(20, "Loose", x: 140)
        func layout(_ items: [BarItem], folders: [CGRect], own: [CGRect] = []) -> DividerLayout? {
            DividerLayout(at: divider, items: items, filed: [filed.id], candidates: [10, 20],
                          previouslyOffscreen: [], folderFrames: folders, otherOwnFrames: own)
        }
        XCTAssertNil(layout([], folders: [folder]))
        XCTAssertNil(layout([filed, loose], folders: []))
        XCTAssertNil(layout([filed, loose], folders: [filed.bounds]))
        XCTAssertNil(layout([filed, loose], folders: [folder], own: [filed.bounds]))
        XCTAssertNil(layout([item(10, "Filed", x: 160), loose], folders: [folder]))
        XCTAssertNil(layout([filed, item(20, "Loose", x: 50)], folders: [folder]))

        let valid = try XCTUnwrap(layout([filed, loose], folders: [folder]))
        XCTAssertEqual(valid.parked, [10: filed.id])
        let stretched = CGRect(x: -3000, y: 0, width: 3160, height: 24)
        let hidden = item(10, "Filed", x: -3020, onScreen: false)
        XCTAssertFalse(valid.needsRelease([hidden, loose], filed: [filed.id], divider: stretched))
        XCTAssertTrue(valid.needsRelease([loose], filed: [filed.id], divider: stretched))
        XCTAssertTrue(valid.needsRelease([hidden, loose], filed: [], divider: stretched))
        XCTAssertTrue(valid.needsRelease([hidden, item(20, "Loose", x: 50, onScreen: false)], filed: [filed.id], divider: stretched))
        XCTAssertTrue(valid.needsRelease([hidden, item(21, "New", x: -3040, onScreen: false)], filed: [filed.id], divider: stretched))
    }

    func testNativePressMatchesOnlyTheStatusWindowAtItsParkedPosition() {
        let parked = CGRect(x: -3010, y: 0, width: 30, height: 24)
        XCTAssertTrue(StatusItemAction.matchesStatusWindow(parked.insetBy(dx: 2, dy: 2), parked))
        XCTAssertFalse(StatusItemAction.matchesStatusWindow(parked.offsetBy(dx: 30, dy: 0), parked))
        XCTAssertFalse(StatusItemAction.matchesStatusWindow(parked.offsetBy(dx: 0, dy: 24), parked))
        XCTAssertFalse(StatusItemAction.matchesStatusWindow(.zero, parked))
    }
}
