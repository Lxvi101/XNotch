import SwiftUI
import XNotchKit

/// Whether the pills show names. The user's pick in Settings always stands;
/// until they make one, the names go once enough extensions are on that the
/// row would get crowded.
enum PillLabels {
    static let iconOnlyFromExtensions = 4

    @MainActor static func iconOnly(_ preferences: Preferences, _ extensions: ExtensionManager) -> Bool {
        preferences.pillsIconOnlyChoice ?? (extensions.activeCount >= iconOnlyFromExtensions)
    }
}

/// Shared by the shell, drawing and AppKit hit testing. Coordinates are
/// relative to the camera's top centre. Leave the entire resting surface free.
struct DestinationGrid {
    let geometry: NotchShellGeometry
    let frames: [CGRect]
    let iconOnly: Bool
    let overflow: Int

    init(count: Int, resting: NotchShellGeometry, iconOnly: Bool) {
        self.iconOnly = iconOnly
        let capacity = iconOnly ? 6 : 4
        let slots = min(count, capacity * 3)
        overflow = count > slots ? count - slots + 1 : 0
        let rows = max(1, (slots + capacity - 1) / capacity)
        let columns = max(1, (slots + rows - 1) / rows)
        let pitch: CGFloat = iconOnly ? 40 : 102
        var shell = resting
        shell.width = max(shell.width, CGFloat(columns) * pitch + 24)
        shell.height += CGFloat(rows) * 32 + 6
        shell.bottomRadius = max(19, shell.bottomRadius)
        geometry = shell
        frames = (0..<slots).map { index in
            let row = index / columns
            let length = min(columns, slots - row * columns)
            let x = (CGFloat(index % columns) - CGFloat(length) / 2) * pitch
            return CGRect(x: x, y: resting.height + CGFloat(row) * 32, width: pitch, height: 32)
        }
    }

    var moreFrame: CGRect? { overflow > 0 ? frames.last : nil }
}

struct DestinationPills: View {
    let grid: DestinationGrid
    let destinations: [PageInfo]
    let highlighted: OpenPage?

    var body: some View {
        let visible = destinations.prefix(destinations.count - grid.overflow)
        ZStack(alignment: .topLeading) {
            ForEach(Array(visible.enumerated()), id: \.element.id) { index, info in
                let frame = grid.frames[index]
                let selected = highlighted == info.page
                HStack(spacing: 5) {
                    Image(systemName: info.symbol)
                        .drawingGroup()
                    if !grid.iconOnly {
                        Text(info.title).lineLimit(1).minimumScaleFactor(0.85)
                        if info.badge > 0 {
                            Text(info.badge > 99 ? "99+" : String(info.badge))
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                .foregroundStyle(KitStyle.green).fixedSize()
                        }
                    }
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(selected ? 1 : 0.64))
                .padding(.horizontal, 5)
                .frame(width: frame.width - 4, height: 26)
                .background(.white.opacity(selected ? 0.16 : 0), in: Capsule())
                .overlay(alignment: .topTrailing) {
                    if grid.iconOnly && info.badge > 0 { PageBadge(count: info.badge) }
                }
                .animation(Motion.reduceMotion ? nil : Motion.track, value: selected)
                .position(x: NotchMetrics.canvasSize.width / 2 + frame.midX, y: frame.midY)
            }
            if let frame = grid.moreFrame {
                Text("+\(grid.overflow)")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.8))
                    .position(x: NotchMetrics.canvasSize.width / 2 + frame.midX, y: frame.midY)
            }
        }
        .frame(width: NotchMetrics.canvasSize.width, height: NotchMetrics.canvasSize.height, alignment: .topLeading)
    }
}

struct PageBadge: View {
    let count: Int

    var body: some View {
        Text(count > 99 ? "99+" : String(count))
            .font(.system(size: 8.5, weight: .bold, design: .rounded))
            .foregroundStyle(.black)
            .padding(.horizontal, 3)
            .frame(minWidth: 13, minHeight: 13)
            .background(KitStyle.green, in: Capsule())
            .fixedSize()
            .contentTransition(.numericText())
            .offset(x: 2, y: -2)
    }
}

extension PageInfo {
    var menuTitle: String { badge > 0 ? "\(title)  ·  \(badge)" : title }
}
