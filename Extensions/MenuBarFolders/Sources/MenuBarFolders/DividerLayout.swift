import CoreGraphics

/// Records the windows this particular divider parked. A saved assignment or
/// a window already hidden by macOS is insufficient evidence of a drawer tile.
struct DividerLayout {
    let parked: [CGWindowID: String]
    private let protectedWindows: Set<CGWindowID>
    private let previouslyOffscreen: Set<CGWindowID>

    init?(at divider: CGRect, items: [BarItem], filed: Set<String>, candidates: Set<CGWindowID>,
          previouslyOffscreen: Set<CGWindowID>, folderFrames: [CGRect], otherOwnFrames: [CGRect]) {
        guard divider.minX > 0, !folderFrames.isEmpty,
              (folderFrames + otherOwnFrames).allSatisfy({ $0.midX > divider.midX }) else { return nil }

        var parked: [CGWindowID: String] = [:]
        for item in items where item.bounds.midX < divider.midX {
            if item.isMovable, filed.contains(item.id), candidates.contains(item.windowID) {
                parked[item.windowID] = item.id
            } else if item.isOnScreen || !previouslyOffscreen.contains(item.windowID) {
                return nil
            }
        }
        guard !parked.isEmpty else { return nil }
        protectedWindows = Set(items.filter { candidates.contains($0.windowID) && !filed.contains($0.id) }.map(\.windowID))
        self.parked = parked
        self.previouslyOffscreen = previouslyOffscreen
    }

    func needsRelease(_ items: [BarItem], filed: Set<String>, divider: CGRect) -> Bool {
        var hasFiledItem = false
        for item in items {
            if protectedWindows.contains(item.windowID), !item.isVisibleOnBar { return true }
            guard item.bounds.maxX <= divider.minX + 1 else { continue }
            if !item.isVisibleOnBar, item.isMovable, parked[item.windowID] == item.id, filed.contains(item.id) {
                hasFiledItem = true
            } else if !previouslyOffscreen.contains(item.windowID) {
                return true
            }
        }
        return !hasFiledItem
    }
}
