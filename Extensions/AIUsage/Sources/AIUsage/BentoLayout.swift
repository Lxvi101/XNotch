import CoreGraphics
import Foundation

/// How much room a subscription's tile takes on the page, in cells of a two-row grid.
enum TileSize: String, Codable, CaseIterable, Identifiable, Sendable {
    /// One cell: the tightest limit, as one number.
    case small
    /// Two cells side by side: two limits in a row.
    case wide
    /// Two cells stacked, the full page height: two limits with their resets.
    case tall
    /// Four cells: up to four limits.
    case large

    var id: String { rawValue }

    var columns: Int { self == .wide || self == .large ? 2 : 1 }
    var rows: Int { self == .tall || self == .large ? 2 : 1 }

    var title: String {
        switch self {
        case .small: "Small"
        case .wide: "Wide"
        case .tall: "Tall"
        case .large: "Large"
        }
    }

    /// How many limits fit.
    var lanes: Int {
        switch self {
        case .small: 1
        case .wide, .tall: 2
        case .large: 4
        }
    }

    /// The size that fills both rows, for a tile left alone in its columns.
    var filled: TileSize {
        switch self {
        case .small: .tall
        case .wide: .large
        case .tall, .large: self
        }
    }
}

/// The user's arrangement of the page: the order of the tiles and each one's size.
struct UsageLayout: Equatable, Sendable {
    var order: [AIProviderID] = AIProviderID.allCases
    var sizes: [AIProviderID: TileSize] = [:]

    static let defaultSize = TileSize.tall

    func size(of id: AIProviderID) -> TileSize { sizes[id] ?? Self.defaultSize }

    /// `ids` in the user's order; any the order doesn't know yet go last.
    func arranged(_ ids: [AIProviderID]) -> [AIProviderID] {
        let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        return ids.enumerated().sorted { a, b in
            (rank[a.element] ?? order.count + a.offset) < (rank[b.element] ?? order.count + b.offset)
        }.map(\.element)
    }

    /// Moves `id` to `index` among `visible`, keeping hidden providers where they were relative to the rest.
    mutating func move(_ id: AIProviderID, to index: Int, among visible: [AIProviderID]) {
        var shown = arranged(visible).filter { $0 != id }
        shown.insert(id, at: min(max(0, index), shown.count))
        let hidden = arranged(AIProviderID.allCases).filter { !shown.contains($0) }
        order = shown + hidden
    }

    var isDefault: Bool { order == AIProviderID.allCases && sizes.values.allSatisfy { $0 == Self.defaultSize } }

    /// Whether the page shows `visible` as it would out of the box: only what's on the page counts.
    func looksDefault(with visible: [AIProviderID]) -> Bool {
        arranged(visible) == AIProviderID.allCases.filter(visible.contains)
            && visible.allSatisfy { size(of: $0) == Self.defaultSize }
    }

    // MARK: Persistence

    var encoded: [String: Any] {
        ["order": order.map(\.rawValue), "sizes": Dictionary(uniqueKeysWithValues: sizes.map { ($0.key.rawValue, $0.value.rawValue) })]
    }

    init() {}

    init(encoded: Any?) {
        guard let root = encoded as? [String: Any] else { return }
        if let order = root["order"] as? [String] {
            var seen = Set<AIProviderID>()
            let known = order.compactMap(AIProviderID.init(rawValue:)).filter { seen.insert($0).inserted }
            self.order = known + AIProviderID.allCases.filter { !seen.contains($0) }
        }
        for (key, value) in root["sizes"] as? [String: String] ?? [:] {
            if let id = AIProviderID(rawValue: key), let size = TileSize(rawValue: value) { sizes[id] = size }
        }
    }
}

/// Packs tiles into a two-row grid, column by column, the way a bento box fills: each tile takes the first
/// spot that fits, reading down then across. The grid is as wide as the tiles need, so a few tiles share the
/// page's width and a sixth narrows the rest. A one-row tile left alone in its columns grows to fill them,
/// so the page never shows a hole.
struct BentoGrid: Equatable {
    static let rows = 2

    struct Placement: Equatable, Identifiable {
        var id: AIProviderID
        var column: Int
        var row: Int
        /// What the tile shows: its chosen size, or that size grown to fill its columns.
        var size: TileSize
        var chosen: TileSize
    }

    var placements: [Placement]
    var columns: Int

    init(_ tiles: [(id: AIProviderID, size: TileSize)]) {
        var taken = Set<[Int]>()
        var placed: [Placement] = []
        func fits(_ size: TileSize, _ column: Int, _ row: Int) -> Bool {
            guard row + size.rows <= Self.rows else { return false }
            for c in column..<(column + size.columns) {
                for r in row..<(row + size.rows) where taken.contains([c, r]) { return false }
            }
            return true
        }
        for tile in tiles {
            var column = 0
            search: while true {
                for row in 0..<Self.rows where fits(tile.size, column, row) {
                    for c in column..<(column + tile.size.columns) {
                        for r in row..<(row + tile.size.rows) { taken.insert([c, r]) }
                    }
                    placed.append(Placement(id: tile.id, column: column, row: row, size: tile.size, chosen: tile.size))
                    break search
                }
                column += 1
            }
        }
        // Fill: a one-row tile with nothing above or below it takes both rows.
        for index in placed.indices where placed[index].size.rows == 1 {
            let tile = placed[index]
            let other = tile.row == 0 ? 1 : 0
            let free = (tile.column..<(tile.column + tile.size.columns)).allSatisfy { !taken.contains([$0, other]) }
            if free {
                placed[index].row = 0
                placed[index].size = tile.size.filled
                for c in tile.column..<(tile.column + tile.size.columns) { taken.insert([c, other]) }
            }
        }
        // A hole beside a small tile, in the same row, widens that tile into it.
        let width = placed.map { $0.column + $0.size.columns }.max() ?? 0
        for row in 0..<Self.rows {
            for column in 0..<width where !taken.contains([column, row]) {
                if let index = placed.firstIndex(where: { $0.row == row && $0.size == .small && $0.column + 1 == column }) {
                    placed[index].size = .wide
                    taken.insert([column, row])
                }
            }
        }
        placements = placed
        columns = max(1, placed.map { $0.column + $0.size.columns }.max() ?? 1)
    }

    /// Each tile's frame in a page `width` wide and `height` tall.
    func frames(width: CGFloat, height: CGFloat, gap: CGFloat) -> [AIProviderID: CGRect] {
        let columnWidth = (width - gap * CGFloat(columns - 1)) / CGFloat(columns)
        let rowHeight = (height - gap * CGFloat(Self.rows - 1)) / CGFloat(Self.rows)
        var frames: [AIProviderID: CGRect] = [:]
        for tile in placements {
            frames[tile.id] = CGRect(
                x: CGFloat(tile.column) * (columnWidth + gap), y: CGFloat(tile.row) * (rowHeight + gap),
                width: CGFloat(tile.size.columns) * columnWidth + CGFloat(tile.size.columns - 1) * gap,
                height: CGFloat(tile.size.rows) * rowHeight + CGFloat(tile.size.rows - 1) * gap)
        }
        return frames
    }

    /// Where `id` would land if dropped at `point`: the index in `order` whose layout puts it closest.
    static func dropIndex(for id: AIProviderID, at point: CGPoint, order: [AIProviderID], sizes: (AIProviderID) -> TileSize,
                          width: CGFloat, height: CGFloat, gap: CGFloat) -> Int {
        let others = order.filter { $0 != id }
        var best = (index: order.firstIndex(of: id) ?? 0, distance: CGFloat.infinity)
        for index in 0...others.count {
            var candidate = others
            candidate.insert(id, at: index)
            let grid = BentoGrid(candidate.map { ($0, sizes($0)) })
            guard let frame = grid.frames(width: width, height: height, gap: gap)[id] else { continue }
            let distance = hypot(frame.midX - point.x, frame.midY - point.y)
            if distance < best.distance - 0.5 { best = (index, distance) }
        }
        return best.index
    }
}
