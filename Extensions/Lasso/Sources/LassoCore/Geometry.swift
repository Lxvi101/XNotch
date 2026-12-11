import CoreGraphics
import Foundation

/// Path helpers shared by the renderer, the overlay and the export, so a
/// stroke looks the same everywhere it is drawn.
public enum LassoGeometry {
    /// Bounding box; `.null` for no points.
    public static func bounds(of points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .null }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in points.dropFirst() {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    public static func length(of points: [CGPoint]) -> CGFloat {
        guard points.count > 1 else { return 0 }
        var total: CGFloat = 0
        for i in 1..<points.count { total += distance(points[i - 1], points[i]) }
        return total
    }

    @inline(__always)
    public static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(a.x - b.x, a.y - b.y)
    }

    /// A loop: the pen came back near where it started, relative to the
    /// stroke's size, and travelled far enough to enclose something.
    public static func isClosedLoop(_ points: [CGPoint]) -> Bool {
        guard points.count > 8, let first = points.first, let last = points.last else { return false }
        let box = bounds(of: points)
        let extent = max(box.width, box.height)
        guard extent > 24 else { return false }
        let gap = distance(first, last)
        return gap < max(36, extent * 0.35) && length(of: points) > extent * 2.2
    }

    /// Drops points closer than `spacing` to the previous kept one.
    public static func simplify(_ points: [CGPoint], spacing: CGFloat = 1.5) -> [CGPoint] {
        guard var last = points.first else { return [] }
        var out = [last]
        for p in points.dropFirst() where distance(p, last) >= spacing {
            out.append(p)
            last = p
        }
        if let end = points.last, out.last != end, points.count > 1 { out.append(end) }
        return out
    }

    /// Evenly spaced points along the path.
    public static func resample(_ points: [CGPoint], spacing: CGFloat) -> [CGPoint] {
        guard points.count > 1, spacing > 0 else { return points }
        var out = [points[0]]
        var carry: CGFloat = 0
        for i in 1..<points.count {
            var a = points[i - 1]
            let b = points[i]
            var segment = distance(a, b)
            while carry + segment >= spacing {
                let t = (spacing - carry) / segment
                let p = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
                out.append(p)
                a = p
                segment = distance(a, b)
                carry = 0
            }
            carry += segment
        }
        if let last = points.last, let end = out.last, distance(end, last) > spacing * 0.25 { out.append(last) }
        return out
    }

    /// A smooth version of a hand-drawn stroke: resampled, then Chaikin-smoothed.
    /// Closed strokes wrap around so the loop has no corner where it meets itself.
    /// The result is what every surface draws.
    public static func smooth(_ points: [CGPoint], closed: Bool, spacing: CGFloat = 3, iterations: Int = 2) -> [CGPoint] {
        var path = resample(simplify(closed ? trimmingOvershoot(points) : points), spacing: spacing)
        guard path.count > 2 else { return path }
        for _ in 0..<iterations {
            var next: [CGPoint] = []
            next.reserveCapacity(path.count * 2)
            let count = path.count
            let segments = closed ? count : count - 1
            if !closed { next.append(path[0]) }
            for i in 0..<segments {
                let a = path[i], b = path[(i + 1) % count]
                next.append(CGPoint(x: a.x * 0.75 + b.x * 0.25, y: a.y * 0.75 + b.y * 0.25))
                next.append(CGPoint(x: a.x * 0.25 + b.x * 0.75, y: a.y * 0.25 + b.y * 0.75))
            }
            if !closed { next.append(path[count - 1]) }
            path = next
        }
        if closed, let first = path.first { path.append(first) }
        return path
    }

    /// A loop drawn by hand usually runs past its start. Closing it as drawn
    /// doubles back into a spike, so it is cut where the pen passes closest to
    /// where it began (searched in the last third of the stroke).
    public static func trimmingOvershoot(_ points: [CGPoint]) -> [CGPoint] {
        guard points.count > 12, let start = points.first else { return points }
        var cut = points.count - 1
        var nearest = distance(points[cut], start)
        for j in (points.count * 2 / 3)..<points.count {
            let d = distance(points[j], start)
            if d < nearest {
                nearest = d
                cut = j
            }
        }
        return Array(points[...cut])
    }

    /// Area-weighted centroid of a closed polygon; the mean point for open strokes
    /// or degenerate loops.
    public static func centroid(of points: [CGPoint]) -> CGPoint {
        guard !points.isEmpty else { return .zero }
        var area: CGFloat = 0, cx: CGFloat = 0, cy: CGFloat = 0
        for i in 0..<points.count {
            let a = points[i], b = points[(i + 1) % points.count]
            let cross = a.x * b.y - b.x * a.y
            area += cross
            cx += (a.x + b.x) * cross
            cy += (a.y + b.y) * cross
        }
        if abs(area) > 1 {
            return CGPoint(x: cx / (3 * area), y: cy / (3 * area))
        }
        let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: sum.x / CGFloat(points.count), y: sum.y / CGFloat(points.count))
    }

    /// Even-odd point-in-polygon.
    public static func contains(_ polygon: [CGPoint], _ p: CGPoint) -> Bool {
        guard polygon.count > 2 else { return false }
        var inside = false
        var j = polygon.count - 1
        for i in 0..<polygon.count {
            let a = polygon[i], b = polygon[j]
            if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x {
                inside.toggle()
            }
            j = i
        }
        return inside
    }

    /// Where a mark's number badge sits: the stroke's top-left-most point,
    /// nudged outward, kept inside `canvas`.
    public static func badgeAnchor(for points: [CGPoint], in canvas: CGSize, radius: CGFloat = 13) -> CGPoint {
        guard let first = points.min(by: { ($0.x + $0.y) < ($1.x + $1.y) }) else { return .zero }
        let p = CGPoint(x: first.x - radius * 0.6, y: first.y - radius * 0.6)
        return CGPoint(x: min(max(p.x, radius + 2), canvas.width - radius - 2),
                       y: min(max(p.y, radius + 2), canvas.height - radius - 2))
    }
}
