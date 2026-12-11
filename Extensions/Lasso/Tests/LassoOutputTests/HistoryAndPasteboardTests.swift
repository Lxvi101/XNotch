import AppKit
import LassoCore
import XCTest
@testable import LassoOutput

@MainActor
final class HistoryTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("lasso-history-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func export(markCount: Int = 1) throws -> LassoExport {
        let image = Fixtures.solid(width: 1200, height: 800)
        let url = folder.appendingPathComponent("lasso-\(UUID().uuidString).png")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try LassoComposer.writePNG(image, to: url, description: "")
        return LassoExport(imageURLs: [url], images: [image], prompt: "Brief \(UUID())", markCount: markCount)
    }

    func testRoundTrip() throws {
        let history = LassoHistory(directory: folder)
        let first = history.add(try export(markCount: 2))
        let second = history.add(try export(markCount: 3))
        XCTAssertEqual(history.entries.map(\.id), [second.id, first.id])
        history.flush()

        let reloaded = LassoHistory(directory: folder)
        XCTAssertEqual(reloaded.entries, history.entries)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("history.json").path))
    }

    func testLimitAndRemoveKeepPictures() throws {
        let history = LassoHistory(directory: folder)
        var added: [LassoHistory.Entry] = []
        for _ in 0..<(LassoHistory.limit + 3) { added.append(history.add(try export())) }
        XCTAssertEqual(history.entries.count, LassoHistory.limit)
        XCTAssertEqual(history.entries.first?.id, added.last?.id)

        let gone = history.entries[1]
        history.remove(gone.id)
        XCTAssertFalse(history.entries.contains(gone))
        XCTAssertTrue(FileManager.default.fileExists(atPath: gone.imagePaths[0]), "the user's PNG stays")
        history.flush()
        XCTAssertEqual(LassoHistory(directory: folder).entries.count, LassoHistory.limit - 1)
    }

    func testThumbnailArrivesWithoutBlocking() async throws {
        let history = LassoHistory(directory: folder)
        let added = history.add(try export())
        history.flush()
        // A fresh history has nothing cached in memory: it must load from disk in the background.
        let reloaded = LassoHistory(directory: folder)
        let entry = try XCTUnwrap(reloaded.entries.first { $0.id == added.id })
        _ = reloaded.thumbnail(for: entry)
        var image: NSImage?
        for _ in 0..<100 {
            image = reloaded.thumbnail(for: entry)
            if image != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let thumb = try XCTUnwrap(image)
        let rep = try XCTUnwrap(thumb.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertLessThanOrEqual(max(rep.width, rep.height), LassoHistory.thumbnailSize)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("thumbs/\(added.id.uuidString).png").path))
    }
}

final class PasteboardTests: XCTestCase {
    func testOneItemCarriesPictureAndBrief() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("lasso-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let images = [Fixtures.solid(width: 300, height: 200), Fixtures.solid(width: 200, height: 100, gray: 0.2)]
        let export = LassoExport(imageURLs: [], images: images, prompt: "1. Fix this.\n\n[Image 1] /tmp/x.png", markCount: 1)
        LassoPasteboard.write(export, to: pasteboard)

        let items = try XCTUnwrap(pasteboard.pasteboardItems)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].string(forType: .string), export.prompt)
        XCTAssertNotNil(items[0].data(forType: .png))
        XCTAssertTrue(items[0].types.contains(.tiff))
        XCTAssertNil(items[1].string(forType: .string))
        XCTAssertNotNil(items[1].data(forType: .png))
        XCTAssertFalse(items[0].types.contains(.fileURL))
        let tiff = try XCTUnwrap(items[0].data(forType: .tiff))
        XCTAssertEqual(NSBitmapImageRep(data: tiff)?.pixelsWide, 300)
    }
}
