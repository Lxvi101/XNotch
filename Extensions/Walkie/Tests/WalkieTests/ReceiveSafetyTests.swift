import XCTest
@testable import Walkie

final class WalkieReceiveSafetyTests: XCTestCase {
    /// A sender naming an absurd file size gets a malformed message, not a crash
    /// (which would repeat on every launch while the message waits on the server).
    func testHugeAttachmentSizeIsRefusedNotACrash() throws {
        var message = WireMessage(kind: .files)
        message.files = [.init(name: "a", size: Int.max)]
        let body = try WireCodec.encode(message, attachments: [Data([1, 2, 3])])
        XCTAssertThrowsError(try WireCodec.decode(body))
    }

    /// A header listing thousands of empty files would tie up the Mac saving them.
    func testTooManyFilesIsMalformed() throws {
        var message = WireMessage(kind: .files)
        message.files = Array(repeating: .init(name: "a", size: 0), count: WireCodec.maxFiles + 1)
        XCTAssertThrowsError(try WireCodec.decode(try WireCodec.encode(message)))
        message.files = Array(repeating: .init(name: "a", size: 0), count: WireCodec.maxFiles)
        XCTAssertNoThrow(try WireCodec.decode(try WireCodec.encode(message)))
    }

    /// A voice note's length comes from the sender; any number must draw without trapping.
    func testAnyDurationDraws() {
        XCTAssertEqual(Durations.clock(.nan), "0:00")
        XCTAssertEqual(Durations.clock(.infinity), "0:00")
        XCTAssertEqual(Durations.clock(-1e30), "0:00")
        XCTAssertEqual(Durations.clock(1e30), "6000:00")
        XCTAssertEqual(Durations.clock(75.9), "1:15")
    }

    func testFilesRoundTrip() throws {
        var message = WireMessage(kind: .files)
        message.files = [.init(name: "a.txt", size: 2), .init(name: "b.txt", size: 3)]
        let (decoded, attachments) = try WireCodec.decode(try WireCodec.encode(message, attachments: [Data([1, 2]), Data([3, 4, 5])]))
        XCTAssertEqual(decoded.files, message.files)
        XCTAssertEqual(attachments, [Data([1, 2]), Data([3, 4, 5])])
    }

    @MainActor
    func testSameNamedFilesGetDistinctNames() {
        XCTAssertEqual(WalkieStore.uniqueName("photo.png", among: []), "photo.png")
        XCTAssertEqual(WalkieStore.uniqueName("photo.png", among: ["Photo.PNG"]), "photo 2.png")
        XCTAssertEqual(WalkieStore.uniqueName("photo.png", among: ["photo.png", "photo 2.png"]), "photo 3.png")
        XCTAssertEqual(WalkieStore.uniqueName("README", among: ["README"]), "README 2")
    }

    /// Without the mailbox lock (another copy of XNotch has it) nothing is written.
    func testNothingIsWrittenWithoutTheLock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = WalkieDisk(root: root), other = WalkieDisk(root: root)
        XCTAssertTrue(owner.lockMailbox())
        XCTAssertFalse(other.lockMailbox())
        XCTAssertThrowsError(try other.store(Data([1]), box: "b", folder: "f", name: "x"))
        XCTAssertFalse(other.save([], for: "b"))
        XCTAssertTrue(owner.save([], for: "b"))
        other.removeChat("b")
        XCTAssertEqual(owner.loadChat("b"), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Chats/b.json").path))
        owner.unlockMailbox()
        XCTAssertTrue(other.lockMailbox(), "free once the owner lets go")
    }

    /// Names a sender chose that a disk would refuse (NUL, too many UTF-8 bytes)
    /// become ones it takes, so the message saves instead of blocking the inbox.
    func testSafeNamesFitAnyDisk() throws {
        XCTAssertEqual(WalkieDisk.safeName("a\0b.txt"), "a-b.txt")
        XCTAssertEqual(WalkieDisk.safeName("../../x"), "-..-x")
        XCTAssertEqual(WalkieDisk.safeName(".."), "file")
        let long = String(repeating: "漢", count: 100) + ".png"  // 304 bytes
        let safe = WalkieDisk.safeName(long)
        XCTAssertLessThanOrEqual(safe.utf8.count, 200)
        XCTAssertTrue(safe.hasSuffix(".png"))
        XCTAssertEqual(WalkieDisk.safeName(safe), safe, "applying it twice changes nothing")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = WalkieDisk(root: root)
        XCTAssertTrue(disk.lockMailbox())
        XCTAssertNoThrow(try disk.store(Data([1]), box: "box", folder: String(repeating: "é", count: 300) + "\0", name: long))
    }

    @MainActor
    func testUniqueLongNamesStayDistinctAndKeepTheirExtension() {
        let long = String(repeating: "x", count: 250) + ".png"
        let first = WalkieStore.uniqueName(long, among: [])
        let second = WalkieStore.uniqueName(long, among: [first])
        XCTAssertNotEqual(first.lowercased(), second.lowercased())
        XCTAssertTrue(second.hasSuffix(" 2.png"), second)
        XCTAssertEqual(WalkieDisk.safeName(second), second)
    }

    /// A message id is chosen by the sender; it must not lead out of the media folder.
    func testMediaStaysInsideItsFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = WalkieDisk(root: root)
        XCTAssertTrue(disk.lockMailbox())
        let path = try disk.store(Data([1]), box: "box", folder: "../../../escape", name: "x")
        let url = disk.url(forMedia: path).standardizedFileURL
        XCTAssertTrue(url.path.hasPrefix(disk.media.standardizedFileURL.path + "/"), url.path)
    }
}
