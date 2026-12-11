import AppKit
import ImageIO
import LassoCore
import LassoOutput
import Observation

/// Something that stopped a session, kept so the notch page can explain it
/// after the alert has gone.
struct LassoProblem: Equatable {
    var message: String
    var needsScreenRecording: Bool
}

/// What the notch page and the Settings pane show and do. Lives as long as
/// the extension is on, so nothing resets when the page closes.
@MainActor
@Observable
final class LassoModel {
    let settings: LassoSettings
    let history: LassoHistory
    /// Another app (or Walkie) holds the Lasso keys.
    var shortcutTaken = false
    /// The keys as text, "⌃⌥A": worked out once per change, since naming a
    /// key asks the keyboard layout, which `body` shouldn't.
    var shortcutText: String?
    var problem: LassoProblem?
    /// Small pictures of recent captures, read off the main thread.
    private(set) var thumbnails: [UUID: CGImage] = [:]
    /// The capture just copied again from the page, for its "Copied" moment.
    private(set) var copiedID: UUID?

    // What the page and pane do through the host, set by the extension.
    @ObservationIgnored var tick: () -> Void = {}
    @ObservationIgnored var reveal: ([URL]) -> Void = { _ in }
    @ObservationIgnored var openSettings: () -> Void = {}
    @ObservationIgnored var fixScreenRecording: () -> Void = {}
    @ObservationIgnored var guideAccessibility: () async -> Bool = { false }
    @ObservationIgnored var chooseFolder: () -> URL? = { nil }
    /// The hot key steps aside while Settings records new keys.
    @ObservationIgnored var pauseHotKey: (Bool) -> Void = { _ in }

    @ObservationIgnored private var loading: Set<UUID> = []
    @ObservationIgnored private var copiedReset: Task<Void, Never>?

    init(settings: LassoSettings, history: LassoHistory) {
        self.settings = settings
        self.history = history
    }

    // MARK: Thumbnails

    /// Fetches pictures for captures that have none yet, and forgets removed ones.
    func loadThumbnails() {
        let ids = Set(history.entries.map(\.id))
        if thumbnails.keys.contains(where: { !ids.contains($0) }) {
            thumbnails = thumbnails.filter { ids.contains($0.key) }
        }
        let missing = history.entries.filter { thumbnails[$0.id] == nil && !loading.contains($0.id) }
        guard !missing.isEmpty else { return }
        loading.formUnion(missing.map(\.id))
        let jobs = missing.map { ($0.id, $0.imagePaths.first) }
        Task.detached(priority: .utility) { [weak self] in
            var loaded: [UUID: CGImage] = [:]
            for (id, path) in jobs {
                if let path, let image = Self.thumbnail(atPath: path, maxPixels: 360) { loaded[id] = image }
            }
            await self?.received(loaded, for: jobs.map(\.0))
        }
    }

    /// One update for the whole batch, so the row redraws once.
    private func received(_ loaded: [UUID: CGImage], for ids: [UUID]) {
        loading.subtract(ids)
        guard !loaded.isEmpty else { return }
        thumbnails.merge(loaded) { _, new in new }
    }

    /// A downscaled decode: ImageIO reads only what the size needs.
    nonisolated static func thumbnail(atPath path: String, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    // MARK: Actions

    /// Puts a capture back on the clipboard: its pictures and brief, as when it was made.
    func copy(_ entry: LassoHistory.Entry) {
        flashCopied(entry.id)
        Task {
            let export = await LassoExport.rebuilt(from: entry)
            if export.imageURLs.isEmpty {
                // The pictures were moved or deleted: the brief still says what was meant.
                LassoPasteboard.copyText(entry.prompt)
            } else {
                LassoPasteboard.copy(export)
            }
        }
    }

    func copyBrief(_ entry: LassoHistory.Entry) {
        LassoPasteboard.copyText(entry.prompt)
        flashCopied(entry.id)
    }

    func showInFinder(_ entry: LassoHistory.Entry) {
        let urls = entry.imageURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
        reveal(urls.isEmpty ? [settings.saveFolder] : urls)
    }

    func remove(_ entry: LassoHistory.Entry) {
        history.remove(entry.id)
        thumbnails[entry.id] = nil
        if copiedID == entry.id { copiedID = nil }
    }

    private func flashCopied(_ id: UUID) {
        tick()
        copiedID = id
        copiedReset?.cancel()
        copiedReset = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled else { return }
            self?.copiedID = nil
        }
    }

    func cancelTasks() {
        copiedReset?.cancel()
        copiedReset = nil
    }
}

extension LassoExport {
    /// A history entry as an export again, reading its pictures off the main thread.
    static func rebuilt(from entry: LassoHistory.Entry) async -> LassoExport {
        let paths = entry.imagePaths
        let found: [(URL, CGImage)] = await Task.detached(priority: .userInitiated) {
            paths.compactMap { path -> (URL, CGImage)? in
                let url = URL(fileURLWithPath: path)
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
                return (url, image)
            }
        }.value
        return LassoExport(imageURLs: found.map(\.0), images: found.map(\.1), prompt: entry.prompt,
                           markCount: entry.markCount)
    }
}
