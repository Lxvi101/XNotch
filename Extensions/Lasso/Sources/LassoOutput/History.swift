import AppKit
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

/// Recent captures, newest first, for the notch page. Index in `directory`.
///
/// `history.json` is small, so it is read once at init; every save is encoded
/// and written on a background queue. Thumbnails live in `directory/thumbs/`.
@MainActor
@Observable
public final class LassoHistory {
    public struct Entry: Codable, Identifiable, Hashable, Sendable {
        public var id: UUID
        public var date: Date
        public var imagePaths: [String]
        public var prompt: String
        public var markCount: Int

        public init(id: UUID = UUID(), date: Date, imagePaths: [String], prompt: String, markCount: Int) {
            self.id = id
            self.date = date
            self.imagePaths = imagePaths
            self.prompt = prompt
            self.markCount = markCount
        }

        public var imageURLs: [URL] { imagePaths.map { URL(fileURLWithPath: $0) } }
    }

    public private(set) var entries: [Entry] = []
    /// How many are kept; older entries are dropped from the list (their PNGs stay).
    nonisolated public static let limit = 30
    /// Longest side of a thumbnail, in pixels.
    nonisolated public static let thumbnailSize = 320

    /// Loaded thumbnails. Views read it through `thumbnail(for:)`, so a new one
    /// redraws the rows that asked.
    private var thumbnails: [UUID: NSImage] = [:]
    @ObservationIgnored private var loading: Set<UUID> = []
    @ObservationIgnored private var unavailable: Set<UUID> = []
    @ObservationIgnored private let store: HistoryStore

    public init(directory: URL) {
        store = HistoryStore(directory: directory)
        entries = store.load()
    }

    @discardableResult
    public func add(_ export: LassoExport) -> Entry {
        let entry = Entry(date: Date(), imagePaths: export.imageURLs.map(\.path), prompt: export.prompt, markCount: export.markCount)
        entries.insert(entry, at: 0)
        if entries.count > Self.limit {
            let dropped = entries[Self.limit...].map(\.id)
            entries.removeLast(entries.count - Self.limit)
            forgetThumbnails(dropped)
        }
        store.save(entries)
        // The picture is already in memory: shrink it rather than decode the PNG again.
        if let image = export.images.first {
            loading.insert(entry.id)
            let store = store, id = entry.id
            Task.detached(priority: .utility) { [weak self] in
                let thumb = HistoryStore.shrink(image, to: LassoHistory.thumbnailSize)
                if let thumb { store.writeThumbnail(thumb, for: id) }
                await self?.finishThumbnail(id, thumb)
            }
        }
        return entry
    }

    public func remove(_ id: UUID) {
        guard entries.contains(where: { $0.id == id }) else { return }
        entries.removeAll { $0.id == id }
        forgetThumbnails([id])
        store.save(entries)
    }

    /// A small cached thumbnail of the entry's first image; never touches disk on
    /// the main thread. Returns nil until it's ready, then the view redraws.
    public func thumbnail(for entry: Entry) -> NSImage? {
        if let image = thumbnails[entry.id] { return image }
        guard !loading.contains(entry.id), !unavailable.contains(entry.id), let source = entry.imageURLs.first else { return nil }
        loading.insert(entry.id)
        let store = store, id = entry.id
        Task.detached(priority: .utility) { [weak self] in
            let thumb = store.thumbnail(for: id, source: source)
            await self?.finishThumbnail(id, thumb)
        }
        return nil
    }

    private func finishThumbnail(_ id: UUID, _ image: CGImage?) {
        loading.remove(id)
        guard entries.contains(where: { $0.id == id }) else { return }
        guard let image else {
            unavailable.insert(id)
            return
        }
        // Points at 2×: thumbnails are drawn on Retina notches.
        thumbnails[id] = NSImage(cgImage: image, size: CGSize(width: CGFloat(image.width) / 2, height: CGFloat(image.height) / 2))
    }

    private func forgetThumbnails(_ ids: [UUID]) {
        for id in ids {
            thumbnails[id] = nil
            unavailable.remove(id)
        }
        store.deleteThumbnails(ids)
    }

    /// Waits for queued writes; for tests.
    nonisolated func flush() {
        store.flush()
    }
}

// MARK: - Disk

/// Everything that touches disk for the history, off the main thread except
/// the one-time index read.
final class HistoryStore: @unchecked Sendable {
    private struct Index: Codable {
        var version: Int
        var entries: [LassoHistory.Entry]
    }

    let directory: URL
    private let queue = DispatchQueue(label: "XNotch.Lasso.history", qos: .utility)
    private let lock = NSLock()
    private var pending: [LassoHistory.Entry]?

    init(directory: URL) {
        self.directory = directory
    }

    private var indexURL: URL { directory.appendingPathComponent("history.json") }
    private var thumbsURL: URL { directory.appendingPathComponent("thumbs", isDirectory: true) }

    func thumbnailURL(for id: UUID) -> URL {
        thumbsURL.appendingPathComponent(id.uuidString).appendingPathExtension("png")
    }

    func load() -> [LassoHistory.Entry] {
        guard let data = try? Data(contentsOf: indexURL),
              let index = try? JSONDecoder().decode(Index.self, from: data) else { return [] }
        return Array(index.entries.prefix(LassoHistory.limit))
    }

    /// Folds saves that pile up while one is being written into a single write
    /// of the newest list.
    func save(_ entries: [LassoHistory.Entry]) {
        lock.withLock { pending = entries }
        queue.async { [self] in
            guard let entries = lock.withLock({ () -> [LassoHistory.Entry]? in
                defer { pending = nil }
                return pending
            }) else { return }
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(Index(version: 1, entries: entries)).write(to: indexURL, options: .atomic)
            } catch {
                NSLog("Lasso: couldn't save history: %@", error.localizedDescription)
            }
        }
    }

    func flush() {
        queue.sync {}
    }

    /// The cached thumbnail, or one made from the image and cached.
    func thumbnail(for id: UUID, source: URL) -> CGImage? {
        let cached = thumbnailURL(for: id)
        if let image = Self.decode(cached, maxPixels: nil) { return image }
        guard let image = Self.decode(source, maxPixels: LassoHistory.thumbnailSize) else { return nil }
        writeThumbnail(image, for: id)
        return image
    }

    func writeThumbnail(_ image: CGImage, for id: UUID) {
        queue.async { [self] in
            try? FileManager.default.createDirectory(at: thumbsURL, withIntermediateDirectories: true)
            let url = thumbnailURL(for: id)
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(destination, image, nil)
            CGImageDestinationFinalize(destination)
        }
    }

    func deleteThumbnails(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        queue.async { [self] in
            for id in ids { try? FileManager.default.removeItem(at: thumbnailURL(for: id)) }
        }
    }

    static func decode(_ url: URL, maxPixels: Int?) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        guard let maxPixels else { return CGImageSourceCreateImageAtIndex(source, 0, nil) }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    static func shrink(_ image: CGImage, to maxPixels: Int) -> CGImage? {
        let longest = max(image.width, image.height)
        guard longest > 0 else { return nil }
        let scale = min(1, CGFloat(maxPixels) / CGFloat(longest))
        let w = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let h = max(1, Int((CGFloat(image.height) * scale).rounded()))
        let space = image.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
}
