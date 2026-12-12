import AppKit
import Observation

struct FiledItem: Codable, Hashable, Identifiable {
    /// BarItem.id
    var id: String
    var name: String
    var bundleID: String?
}

struct BarFolder: Codable, Hashable, Identifiable {
    var id = UUID()
    var name: String
    var items: [FiledItem] = []
    /// An SF Symbol for the folder's face; nil shows the icons inside it.
    var symbol: String?
}

/// The folders and what's in them, plus the last picture of each item.
@MainActor @Observable
final class FolderStore {
    private(set) var folders: [BarFolder] = []
    /// Icons kept out of sight and out of every folder. It has no icon of its
    /// own on the bar: Option-clicking a folder opens it.
    private(set) var hidden = BarFolder(id: FolderStore.hiddenID, name: "Always Hidden")
    nonisolated static let hiddenID = UUID(uuidString: "A1A1A1A1-0000-4000-8000-0000000000AD")!

    /// The folders, then the always hidden section.
    var allFolders: [BarFolder] { folders + [hidden] }
    /// Keyed by BarItem.id. Kept on disk so a folder draws before its items
    /// have been captured this launch.
    private(set) var images: [String: NSImage] = [:]

    @ObservationIgnored private var defaults: UserDefaults?
    @ObservationIgnored private var imageDirectory: URL?
    private static let key = "folders"
    private static let hiddenKey = "alwaysHidden"

    func load(defaults: UserDefaults, directory: URL) {
        self.defaults = defaults
        imageDirectory = directory.appendingPathComponent("Icons", isDirectory: true)
        try? FileManager.default.createDirectory(at: imageDirectory!, withIntermediateDirectories: true)
        if let data = defaults.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([BarFolder].self, from: data) {
            folders = saved
        }
        if let data = defaults.data(forKey: Self.hiddenKey),
           let saved = try? JSONDecoder().decode(BarFolder.self, from: data) {
            hidden.items = saved.items
        }
        if folders.isEmpty {
            // Saved now: the folder's ID names its status item, and with it
            // the item's place in the menu bar.
            folders = [BarFolder(name: "Folder")]
            save()
        }
        for item in allFolders.flatMap(\.items) {
            if let url = imageURL(for: item.id), let image = NSImage(contentsOf: url),
               let pixels = image.representations.first {
                // Saved at the screen's pixel size; shown at its point size.
                let scale = NSScreen.main?.backingScaleFactor ?? 2
                image.size = NSSize(width: CGFloat(pixels.pixelsWide) / scale, height: CGFloat(pixels.pixelsHigh) / scale)
                images[item.id] = image
            }
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(folders), let hiddenData = try? JSONEncoder().encode(hidden) else { return }
        defaults?.set(data, forKey: Self.key)
        defaults?.set(hiddenData, forKey: Self.hiddenKey)
    }

    /// Everything behind the divider: every folder's icons and the always hidden ones.
    var filedIDs: Set<String> { Set(allFolders.flatMap { $0.items.map(\.id) }) }

    func folder(_ id: UUID) -> BarFolder? {
        id == Self.hiddenID ? hidden : folders.first { $0.id == id }
    }

    // MARK: On the bar now

    /// Icons the bar has right now, by BarItem.id. A quit app's icon
    /// stays filed and comes back when the app does, but the drawer only
    /// shows what can be opened. Nil until the bar has been read once.
    private(set) var presentIDs: Set<String>?

    /// Updates which filed icons are in the bar. Only touches observers when
    /// that changes.
    @discardableResult
    func updatePresence(_ items: [BarItem]) -> Bool {
        // An empty read is the window server failing, not a bar with nothing on it.
        guard !items.isEmpty else { return false }
        // Every icon, filed or not, so one filed a moment from now shows at once.
        var ids = Set(items.map(\.id))
        // Without Screen Recording no item has a title and every ID loses its
        // title part, so match those by app instead of hiding everything.
        if !items.contains(where: { $0.title?.isEmpty == false }) {
            let apps = Set(items.compactMap(\.bundleID))
            for item in allFolders.flatMap(\.items) where item.bundleID.map(apps.contains) == true {
                ids.insert(item.id)
            }
        }
        guard ids != presentIDs else { return false }
        presentIDs = ids
        return true
    }

    func isPresent(_ item: FiledItem) -> Bool { presentIDs?.contains(item.id) ?? true }

    /// The folder as the drawer shows it: only the icons in the bar now.
    func shownFolder(_ id: UUID) -> BarFolder? {
        guard var folder = folder(id) else { return nil }
        folder.items.removeAll { !isPresent($0) }
        return folder
    }

    func folder(containing itemID: String) -> BarFolder? {
        allFolders.first { $0.items.contains { $0.id == itemID } }
    }

    /// Changes a folder or the always hidden section in place.
    private func update(_ id: UUID, _ change: (inout BarFolder) -> Void) {
        if id == Self.hiddenID {
            change(&hidden)
        } else if let index = folders.firstIndex(where: { $0.id == id }) {
            change(&folders[index])
        }
    }

    @discardableResult
    func addFolder(named name: String = "Folder") -> BarFolder {
        let folder = BarFolder(name: name)
        folders.append(folder)
        save()
        return folder
    }

    /// Returns the items that were inside, which go back to the menu bar.
    func removeFolder(_ id: UUID) -> [FiledItem] {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return [] }
        let items = folders.remove(at: index).items
        save()
        return items
    }

    func rename(_ id: UUID, to name: String) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].name = name.trimmingCharacters(in: .whitespaces).isEmpty ? "Folder" : name
        save()
    }

    func setSymbol(_ id: UUID, to symbol: String?) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].symbol = symbol
        save()
    }

    func file(_ item: BarItem, in folderID: UUID) {
        guard folder(folderID) != nil else { return }
        unfile(item.id, persist: false)
        update(folderID) { $0.items.append(FiledItem(id: item.id, name: item.name, bundleID: item.bundleID)) }
        save()
    }

    /// From one folder (or the always hidden section) to another.
    func move(_ itemID: String, to folderID: UUID) {
        guard let filed = folder(containing: itemID)?.items.first(where: { $0.id == itemID }),
              folder(folderID) != nil else { return }
        unfile(itemID, persist: false)
        update(folderID) { $0.items.append(filed) }
        save()
    }

    func unfile(_ itemID: String, persist: Bool = true) {
        for index in folders.indices {
            folders[index].items.removeAll { $0.id == itemID }
        }
        hidden.items.removeAll { $0.id == itemID }
        if persist { save() }
    }

    /// Moves within the drawer, whose indices count only the icons it shows.
    /// Absent icons keep their places among the rest.
    func moveShownItem(in folderID: UUID, from: Int, to: Int) {
        guard let all = folder(folderID)?.items, let shown = shownFolder(folderID)?.items,
              shown.indices.contains(from),
              let source = all.firstIndex(where: { $0.id == shown[from].id }) else { return }
        let destination: Int
        if to < shown.count {
            destination = all.firstIndex { $0.id == shown[to].id } ?? all.count
        } else {
            destination = shown.last.flatMap { last in all.firstIndex { $0.id == last.id } }.map { $0 + 1 } ?? all.count
        }
        update(folderID) { $0.items.move(fromOffsets: IndexSet(integer: source), toOffset: destination) }
        save()
    }

    // MARK: Pictures

    /// Captures the item's icon. Off the main thread for the capture itself.
    func capture(_ items: [BarItem]) async {
        let targets = items.map { ($0.id, $0.windowID, $0.bounds.size) }
        let captured: [(String, CGImage, CGSize)] = await Task.detached(priority: .userInitiated) {
            targets.compactMap { id, window, size in
                guard let image = WindowServer.image(of: window), let trimmed = Self.trimmed(image) else { return nil }
                let scale = CGFloat(image.width) / max(size.width, 1)
                return (id, trimmed, CGSize(width: CGFloat(trimmed.width) / scale, height: CGFloat(trimmed.height) / scale))
            }
        }.value
        for (id, cgImage, size) in captured {
            let image = NSImage(cgImage: cgImage, size: size)
            images[id] = image
            if let url = imageURL(for: id), let data = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) {
                try? data.write(to: url)
            }
        }
    }

    /// Crops the item's window to the icon inside it. The window carries the
    /// bar's full height and padding either side; the icon is all that's
    /// wanted in a folder. Nil when nothing is drawn, which is what a capture
    /// without Screen Recording comes back as.
    nonisolated private static func trimmed(_ image: CGImage) -> CGImage? {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            for x in 0..<width where pixels[(y * width + x) * 4 + 3] > 12 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX else { return nil }
        // A pixel of air keeps antialiased edges whole.
        let rect = CGRect(x: max(minX - 1, 0), y: max(minY - 1, 0),
                          width: min(maxX - minX + 3, width), height: min(maxY - minY + 3, height))
        return image.cropping(to: rect)
    }

    func image(for item: FiledItem) -> NSImage {
        if let image = images[item.id] { return image }
        if let bundleID = item.bundleID,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSImage(systemSymbolName: "questionmark.square.dashed", accessibilityDescription: nil) ?? NSImage()
    }

    private func imageURL(for id: String) -> URL? {
        let safe = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        return imageDirectory?.appendingPathComponent(safe).appendingPathExtension("png")
    }
}
