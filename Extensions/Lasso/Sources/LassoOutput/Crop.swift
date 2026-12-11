import CoreGraphics
import Foundation
import LassoCore

/// Decides how much of a display the export shows, the way Aqua Pen does: the
/// windows the marks are on, with a small margin, rather than the whole screen.
enum CropPlanner {
    /// Margin around cropped windows, in points: shows a little desktop, like a
    /// window screenshot.
    static let margin: CGFloat = 16
    /// A box around marks on the desktop is at least this big, so there is context.
    static let minimumBox = CGSize(width: 720, height: 450)
    /// Above this share of the display, the whole display is clearer than a crop.
    static let wholeDisplayShare: CGFloat = 0.85
    /// A window is included when it holds this much of all the ink…
    static let inkShare: CGFloat = 0.10
    /// …or most of one stroke.
    static let strokeShare: CGFloat = 0.5

    /// The part of the display to export, in display-local points.
    static func crop(for marks: [LassoMark], in shot: DisplayShot) -> CGRect {
        let display = CGRect(origin: .zero, size: shot.size)
        guard display.width > 0, display.height > 0 else { return display }

        // Nothing marked (only a spoken note): the window in front, if any.
        guard !marks.isEmpty else {
            guard let front = shot.windows.first else { return display }
            return finish(front.frame.insetBy(dx: -margin, dy: -margin), in: display)
        }

        let strokes = marks.map { inkPoints($0.stroke.points) }
        let inkBox = strokes.reduce(CGRect.null) { $0.union(LassoGeometry.bounds(of: $1)) }
            .insetBy(dx: -12, dy: -12)

        let windows = windowsUnder(strokes, in: shot)
        if windows.isEmpty {
            // On the desktop or with no window list: a box around the marks.
            var box = inkBox.insetBy(dx: -24, dy: -24)
            if box.width < minimumBox.width { box = box.insetBy(dx: -(minimumBox.width - box.width) / 2, dy: 0) }
            if box.height < minimumBox.height { box = box.insetBy(dx: 0, dy: -(minimumBox.height - box.height) / 2) }
            return finish(shifted(box, into: display), in: display)
        }
        let union = windows.reduce(inkBox) { $0.union($1.frame) }
        return finish(union.insetBy(dx: -margin, dy: -margin), in: display)
    }

    /// Windows holding at least 10% of the ink, or most of one stroke, frontmost first.
    static func windowsUnder(_ strokes: [[CGPoint]], in shot: DisplayShot) -> [ShotWindow] {
        guard !shot.windows.isEmpty else { return [] }
        var total = 0
        var counts: [UInt32: Int] = [:]
        var chosen: Set<UInt32> = []
        for stroke in strokes {
            var local: [UInt32: Int] = [:]
            for p in stroke {
                guard let window = shot.window(at: p) else { continue }
                local[window.windowID, default: 0] += 1
            }
            total += stroke.count
            for (id, count) in local {
                counts[id, default: 0] += count
                if CGFloat(count) > CGFloat(stroke.count) * strokeShare { chosen.insert(id) }
            }
        }
        for (id, count) in counts where total > 0 && CGFloat(count) >= CGFloat(total) * inkShare { chosen.insert(id) }
        return shot.windows.filter { chosen.contains($0.windowID) }
    }

    /// The window holding most of a stroke, for naming the app a mark is on.
    static func dominantWindow(for points: [CGPoint], in shot: DisplayShot) -> ShotWindow? {
        guard !shot.windows.isEmpty else { return nil }
        var counts: [UInt32: Int] = [:]
        for p in inkPoints(points) {
            if let window = shot.window(at: p) { counts[window.windowID, default: 0] += 1 }
        }
        guard let best = counts.max(by: { $0.value < $1.value })?.key else { return nil }
        return shot.windows.first { $0.windowID == best }
    }

    /// Evenly spaced points, so ink is weighed by length rather than by how fast the pen moved.
    private static func inkPoints(_ points: [CGPoint]) -> [CGPoint] {
        points.count > 1 ? LassoGeometry.resample(points, spacing: 4) : points
    }

    private static func shifted(_ box: CGRect, into display: CGRect) -> CGRect {
        var b = box
        if b.width > display.width { b.origin.x = display.minX; b.size.width = display.width }
        if b.height > display.height { b.origin.y = display.minY; b.size.height = display.height }
        b.origin.x = min(max(b.minX, display.minX), display.maxX - b.width)
        b.origin.y = min(max(b.minY, display.minY), display.maxY - b.height)
        return b
    }

    /// Kept on the display, and the whole display when the crop would be most of it anyway.
    private static func finish(_ rect: CGRect, in display: CGRect) -> CGRect {
        let clipped = rect.intersection(display)
        guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1 else { return display }
        if clipped.width * clipped.height >= display.width * display.height * wholeDisplayShare { return display }
        return clipped
    }
}
