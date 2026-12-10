import XCTest
@testable import Walkie

/// Saves that can wait go to disk in the background. They must never land out
/// of order: an older snapshot written after a newer one would lose messages.
final class DiskWriterTests: XCTestCase {
    private func item(_ id: String) -> ChatItem {
        ChatItem(id: id, fromMe: true, at: Date(timeIntervalSince1970: 1_000), kind: .text, text: id, delivery: .sent)
    }

    func testBackgroundSavesKeepTheNewest() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = WalkieDisk(root: root)
        XCTAssertTrue(disk.lockMailbox())
        disk.saveLater([item("a")], for: "x")
        disk.saveLater([item("a"), item("b")], for: "x")
        disk.flush()
        XCTAssertEqual(disk.loadChat("x").map(\.id), ["a", "b"])
    }

    /// A save that has to be on disk now wins over an older one still waiting.
    func testSavingNowDropsAnOlderWaitingSave() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = WalkieDisk(root: root)
        XCTAssertTrue(disk.lockMailbox())
        disk.saveLater([item("a")], for: "x")
        XCTAssertTrue(disk.save([item("a"), item("b"), item("c")], for: "x"))
        // Past the moment the waiting save would have been written.
        Thread.sleep(forTimeInterval: 0.2)
        disk.flush()
        XCTAssertEqual(disk.loadChat("x").map(\.id), ["a", "b", "c"])
    }

    /// Letting go of the mailbox writes what's waiting first, while it's still ours.
    func testUnlockingWritesWhatsWaiting() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = WalkieDisk(root: root)
        XCTAssertTrue(disk.lockMailbox())
        disk.saveLater([item("a")], for: "x")
        disk.unlockMailbox()
        XCTAssertEqual(WalkieDisk(root: root).loadChat("x").map(\.id), ["a"])
    }

    /// A removed conversation stays removed, whatever save was on its way.
    func testRemovingAChatDropsItsWaitingSave() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = WalkieDisk(root: root)
        XCTAssertTrue(disk.lockMailbox())
        disk.saveLater([item("a")], for: "x")
        disk.removeChat("x")
        disk.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Chats/x.json").path))
    }
}
