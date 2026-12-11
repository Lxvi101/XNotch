import CoreGraphics
import Foundation
import LassoCore

/// The geometry of one mark, in display-local points: what kind of gesture it
/// is, where to probe the app beneath it, and how well an element's frame fits
/// it. No Accessibility here, so all of it is unit-tested.
struct MarkShape {
    enum Gesture: Equatable {
        /// A tiny stroke or a click: the element under one point.
        case dot
        /// A loop around something.
        case loop
        /// A roughly horizontal line: an underline or a strike-through.
        case line
        /// Any other open stroke: an arrow pointing at its end.
        case arrow
    }

    let points: [CGPoint]
    let bounds: CGRect
    let gesture: Gesture

    init(points: [CGPoint], closed: Bool) {
        self.points = points
        let box = LassoGeometry.bounds(of: points)
        bounds = box.isNull ? .zero : box
        gesture = Self.gesture(points: points, closed: closed, bounds: bounds)
    }

    static func gesture(points: [CGPoint], closed: Bool, bounds: CGRect) -> Gesture {
        let extent = max(bounds.width, bounds.height)
        if points.count < 2 || extent < 12 { return .dot }
        if closed { return .loop }
        // An open curl that went most of the way round still means "this thing".
        if min(bounds.width, bounds.height) > 20, LassoGeometry.length(of: points) > extent * 2.2 { return .loop }
        if bounds.height <= max(16, bounds.width * 0.35) { return .line }
        return .arrow
    }

    /// The end the pen finished on and the direction it was moving, for arrows.
    var tip: (point: CGPoint, direction: CGVector) {
        guard let last = points.last else { return (.zero, .zero) }
        var back = last
        var travelled: CGFloat = 0
        for p in points.reversed() {
            travelled += LassoGeometry.distance(p, back)
            back = p
            if travelled >= 24 { break }
        }
        let dx = last.x - back.x, dy = last.y - back.y
        let len = max(hypot(dx, dy), 0.001)
        return (last, CGVector(dx: dx / len, dy: dy / len))
    }

    /// Display-local points to hit-test, most telling first, kept inside `clip`
    /// (the window under the mark). Loops: the centroid plus a grid inside the
    /// loop. Lines: along the line and just above it, where underlined text
    /// sits. Arrows: at and just past the tip.
    func samples(clippedTo clip: CGRect? = nil, limit: Int = 18) -> [CGPoint] {
        var out: [CGPoint] = []
        func add(_ p: CGPoint) {
            if let clip, !clip.contains(p) { return }
            if out.contains(where: { LassoGeometry.distance($0, p) < 3 }) { return }
            out.append(p)
        }
        switch gesture {
        case .dot:
            add(CGPoint(x: bounds.midX, y: bounds.midY))
        case .loop:
            add(LassoGeometry.centroid(of: points))
            add(CGPoint(x: bounds.midX, y: bounds.midY))
            let grid = 4
            var inside: [CGPoint] = []
            var all: [CGPoint] = []
            for row in 0..<grid {
                for col in 0..<grid {
                    let p = CGPoint(x: bounds.minX + bounds.width * (CGFloat(col) + 0.5) / CGFloat(grid),
                                    y: bounds.minY + bounds.height * (CGFloat(row) + 0.5) / CGFloat(grid))
                    all.append(p)
                    if LassoGeometry.contains(points, p) { inside.append(p) }
                }
            }
            // A scribbled figure-eight may contain none of the grid: use the box.
            for p in (inside.isEmpty ? all : inside) { add(p) }
        case .line:
            let count = min(7, max(3, Int(bounds.width / 40) + 1))
            let along = LassoGeometry.resample(points, spacing: max(LassoGeometry.length(of: points) / CGFloat(count), 1))
            let picks = stride(from: 0, to: along.count, by: max(1, along.count / count)).map { along[$0] }
            for offset in [CGFloat(-10), 0, -20] {
                for p in picks { add(CGPoint(x: p.x, y: p.y + offset)) }
            }
        case .arrow:
            let (end, dir) = tip
            for step in [CGFloat(0), 8, 18, 30] {
                add(CGPoint(x: end.x + dir.dx * step, y: end.y + dir.dy * step))
            }
            if let start = points.first { add(start) }
        }
        return Array(out.prefix(limit))
    }

    /// How well an element with this display-local frame matches the mark,
    /// from 0 (not at all) up. Loops favour the element whose frame fills the
    /// loop and lies inside it; lines favour the element right above or on the
    /// line and as wide as it; arrows the small element at the tip.
    func fit(_ frame: CGRect) -> Double {
        guard frame.width > 0, frame.height > 0, !frame.isNull, !frame.isInfinite else { return 0 }
        let area = Double(frame.width * frame.height)
        switch gesture {
        case .dot:
            let p = CGPoint(x: bounds.midX, y: bounds.midY)
            guard frame.insetBy(dx: -2, dy: -2).contains(p) else { return 0 }
            return 1 / (1 + area / (240 * 60))
        case .loop:
            let markArea = Double(max(bounds.width, 1) * max(bounds.height, 1))
            let overlap = frame.intersection(bounds)
            guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { return 0 }
            let inter = Double(overlap.width * overlap.height)
            let iou = inter / (area + markArea - inter)
            let inside = inter / area
            var score = 0.6 * iou + 0.4 * inside
            // Far bigger than the loop: a container the loop merely sits in.
            if area > markArea * 4 { score *= 0.5 }
            return score
        case .line:
            let lo = max(frame.minX, bounds.minX), hi = min(frame.maxX, bounds.maxX)
            guard hi > lo else { return 0 }
            let across = Double(hi - lo) / Double(max(frame.width, bounds.width))
            let lineY = bounds.midY
            let band = max(24, min(80, bounds.width * 0.2))
            var near: Double
            if lineY >= frame.minY - 4 && lineY <= frame.maxY + 6 {
                near = 1
            } else if frame.maxY < lineY {
                near = max(0, 1 - Double((lineY - frame.maxY) / band))
            } else {
                near = max(0, 1 - Double((frame.minY - lineY) / (band * 0.5))) * 0.7
            }
            // A tall block the line runs through is a container, not the underlined words.
            if frame.height > band * 2.5 { near *= Double(band * 2.5 / frame.height) }
            return across * near
        case .arrow:
            let (end, _) = tip
            let start = points.first ?? end
            let toEnd = Double(distance(from: end, to: frame))
            let toStart = Double(distance(from: start, to: frame))
            // The pen usually finishes on the target; the start only counts when nothing is at the tip.
            let proximity = max(1 / (1 + toEnd / 24), 0.3 / (1 + toStart / 24))
            let smallness = 1 / (1 + area / (160 * 80))
            return proximity * (0.5 + 0.5 * smallness)
        }
    }

    /// Distance from a point to the nearest edge of a rect; 0 inside it.
    func distance(from p: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - p.x, 0, p.x - rect.maxX)
        let dy = max(rect.minY - p.y, 0, p.y - rect.maxY)
        return hypot(dx, dy)
    }

    /// The fit plus a small bonus for the kind of element, so a button beats
    /// the label inside it when both fit equally. Zero for anything that
    /// doesn't fit at all, whatever its kind.
    func score(frame: CGRect, kind: RoleKind) -> Double {
        guard kind != .none else { return 0 }
        let base = fit(frame)
        return base > 0.02 ? base + kind.prior : 0
    }
}

/// Coordinate conversions between display-local points and the global,
/// top-left-origin space Accessibility and Core Graphics windows use.
enum InspectSpace {
    /// The display's top-left corner in global Core Graphics coordinates.
    /// Falls back to deriving it from the AppKit frame when the display is gone.
    static func displayOrigin(for shot: DisplayShot) -> CGPoint {
        let bounds = CGDisplayBounds(shot.displayID)
        if bounds.width > 0, bounds.height > 0 { return bounds.origin }
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        return origin(appKitFrame: shot.frame, mainDisplayHeight: mainHeight)
    }

    /// AppKit frames grow up from the main display's bottom-left; Core
    /// Graphics grows down from its top-left.
    static func origin(appKitFrame frame: CGRect, mainDisplayHeight: CGFloat) -> CGPoint {
        CGPoint(x: frame.minX, y: mainDisplayHeight - frame.maxY)
    }

    static func global(_ p: CGPoint, origin: CGPoint) -> CGPoint {
        CGPoint(x: p.x + origin.x, y: p.y + origin.y)
    }

    static func local(_ r: CGRect, origin: CGPoint) -> CGRect {
        r.offsetBy(dx: -origin.x, dy: -origin.y)
    }

    /// The window a mark is on: each point counts for the frontmost window
    /// under it (later windows are hidden there), the centroid counts double,
    /// and the window with the most votes wins; ties go to the front one.
    static func window(for points: [CGPoint], closed: Bool, in windows: [ShotWindow]) -> ShotWindow? {
        guard !windows.isEmpty, !points.isEmpty else { return nil }
        var votes = [Int](repeating: 0, count: windows.count)
        func vote(_ p: CGPoint, weight: Int) {
            if let i = windows.firstIndex(where: { $0.frame.contains(p) }) { votes[i] += weight }
        }
        let probe = points.count > 64 ? LassoGeometry.resample(points, spacing: LassoGeometry.length(of: points) / 64) : points
        for p in probe { vote(p, weight: 1) }
        let center = closed ? LassoGeometry.centroid(of: points) : (points.last ?? points[0])
        vote(center, weight: max(2, probe.count / 4))
        guard let best = votes.indices.max(by: { votes[$0] < votes[$1] || (votes[$0] == votes[$1] && $0 > $1) }),
              votes[best] > 0 else { return nil }
        return windows[best]
    }
}
