import CoreGraphics
import Foundation
import LassoCore
import Metal
import simd

/// A smoothed stroke ready to become a ribbon: evenly spaced points, their arc
/// length and a width factor each. Closed paths repeat their first point last.
struct PathSample {
    var points: [SIMD2<Float>]
    var s: [Float]
    var widths: [Float]
    var closed: Bool

    var length: Float { s.last ?? 0 }
    var count: Int { points.count }

    init(points: [SIMD2<Float>], widths: [Float], closed: Bool) {
        self.points = points
        self.widths = widths
        self.closed = closed
        var s = [Float](repeating: 0, count: points.count)
        for i in points.indices.dropFirst() { s[i] = s[i - 1] + simd_distance(points[i - 1], points[i]) }
        self.s = s
    }

    /// Index of the segment containing arc length `d`.
    private func segment(at d: Float) -> (Int, Float) {
        guard count > 1 else { return (0, 0) }
        var lo = 0, hi = count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if s[mid] <= d { lo = mid } else { hi = mid }
        }
        let span = s[hi] - s[lo]
        return (lo, span > 0 ? (d - s[lo]) / span : 0)
    }

    func position(at d: Float) -> SIMD2<Float> {
        guard count > 1 else { return points.first ?? .zero }
        var d = d
        if closed, length > 0 { d = d - length * (d / length).rounded(.down) }
        d = min(max(d, 0), length)
        let (i, t) = segment(at: d)
        return simd_mix(points[i], points[i + 1], SIMD2(repeating: t))
    }

    func width(at d: Float) -> Float {
        guard count > 1 else { return widths.first ?? 1 }
        let (i, t) = segment(at: min(max(d, 0), length))
        return widths[i] + (widths[i + 1] - widths[i]) * t
    }

    func tangent(at d: Float) -> SIMD2<Float> {
        let a = position(at: d - 2), b = position(at: d + 2)
        let v = b - a
        let len = simd_length(v)
        return len > 1e-4 ? v / len : SIMD2(1, 0)
    }

    /// `n` points spread evenly by arc length, first to last.
    func spread(_ n: Int) -> [SIMD2<Float>] {
        guard n > 1, count > 1 else { return Array(repeating: points.first ?? .zero, count: max(n, 1)) }
        return (0..<n).map { position(at: length * Float($0) / Float(n - 1)) }
    }

    func spreadWidths(_ n: Int) -> [Float] {
        guard n > 1 else { return [widths.first ?? 1] }
        return (0..<n).map { width(at: length * Float($0) / Float(n - 1)) }
    }
}

enum RibbonBuilder {
    /// Ribbon vertices for a triangle strip. Open paths get straight extensions
    /// of `extend` points at both ends; the shader turns them into round caps.
    /// `taper` narrows open ends (start, end), as a pen does.
    static func vertices(for path: PathSample, taperStart: Float, taperEnd: Float, taperLength: Float = 14,
                         extend: Float, into out: inout [RibbonVertex]) {
        let n = path.count
        guard n > 0 else { return }
        if n == 1 {
            // A dot: a tiny segment, capped round by the shader.
            let p = path.points[0]
            let dot = PathSample(points: [p - SIMD2(0.25, 0), p + SIMD2(0.25, 0)], widths: [path.widths[0], path.widths[0]], closed: false)
            vertices(for: dot, taperStart: 1, taperEnd: 1, extend: extend, into: &out)
            return
        }
        let closed = path.closed && n > 3
        // Closed paths end on their first point; walk the unique points and wrap.
        let unique = closed ? n - 1 : n
        let length = path.length
        out.reserveCapacity(out.count + unique * 2 + 8)

        func taper(_ s: Float) -> Float {
            guard !closed else { return 1 }
            let a = taperStart + (1 - taperStart) * Float(smoothstep(0, Double(taperLength), Double(s)))
            let b = taperEnd + (1 - taperEnd) * Float(smoothstep(0, Double(taperLength), Double(length - s)))
            return a * b
        }

        func tangent(_ i: Int) -> SIMD2<Float> {
            let prev: SIMD2<Float>, next: SIMD2<Float>
            if closed {
                prev = path.points[(i - 1 + unique) % unique]
                next = path.points[(i + 1) % unique]
            } else {
                prev = path.points[max(i - 1, 0)]
                next = path.points[min(i + 1, n - 1)]
            }
            let v = next - prev
            let len = simd_length(v)
            return len > 1e-5 ? v / len : SIMD2(1, 0)
        }

        func emit(_ p: SIMD2<Float>, _ t: SIMD2<Float>, _ s: Float, _ w: Float) {
            let normal = SIMD2(-t.y, t.x)
            out.append(RibbonVertex(center: p, normal: normal, s: s, side: -1, width: w))
            out.append(RibbonVertex(center: p, normal: normal, s: s, side: 1, width: w))
        }

        if !closed {
            let t0 = tangent(0)
            emit(path.points[0] - t0 * extend, t0, -extend, path.widths[0] * taper(0))
        }
        for i in 0..<unique {
            emit(path.points[i], tangent(i), path.s[i], path.widths[i] * taper(path.s[i]))
        }
        if closed {
            emit(path.points[0], tangent(0), length, path.widths[0])
        } else {
            let t1 = tangent(n - 1)
            emit(path.points[n - 1] + t1 * extend, t1, length + extend, path.widths[n - 1] * taper(length))
        }
    }
}

/// What the renderer remembers about one stroke between frames.
final class StrokeState {
    let id: UUID
    let seed: Float
    var number = 0
    var startedAt: Double
    var endedAt: Double? {
        didSet { if endedAt == nil { resetFinal() } }
    }
    /// Set at pen-up; a change rebuilds the final path.
    var isClosed = false {
        didSet { if oldValue != isClosed { resetFinal() } }
    }

    private(set) var raw: [CGPoint] = []
    private(set) var times: [Double] = []
    /// Arc length along the raw input, and the pen-speed width factor there.
    private var rawArc: [Float] = []
    private var rawFactor: [Float] = []
    private var smoothedSpeed: Float = 0

    /// The live, open path; rebuilt when points arrive.
    private(set) var live: PathSample?
    private(set) var liveVertices: [RibbonVertex] = []
    private var liveCount = -1
    private var liveExtend: Float = 0

    /// After pen-up: the path everything settles into.
    private(set) var final: PathSample?
    var finalBuffer: MTLBuffer?
    var finalVertexCount = 0
    private(set) var centroid = SIMD2<Float>(0, 0)
    private(set) var radius: Float = 0

    /// Arc length up to which the pulse has shed sparkles.
    var pulseSparkAt: Float = 0

    init(id: UUID, startedAt: Double, seed: Float) {
        self.id = id
        self.startedAt = startedAt
        self.seed = seed
    }

    /// Takes the stroke's latest points. Points first seen now are stamped
    /// between the previous frame and now (or spread over the stroke's life
    /// when it arrives whole), which gives the pen speed for the width.
    func update(points: [CGPoint], previousFrame: Double?, now: Double) {
        if points.count < raw.count || (raw.count > 0 && points.first != raw.first) {
            raw = []; times = []; rawArc = []; rawFactor = []; smoothedSpeed = 0
            liveCount = -1
        }
        let k = raw.count
        let n = points.count
        guard n > k else { return }
        let end = max(min(endedAt ?? now, now), startedAt)
        let from = max(min(previousFrame ?? end, end), times.last ?? startedAt)
        for i in k..<n {
            let t: Double
            if k == 0 {
                t = n > 1 ? startedAt + (end - startedAt) * Double(i) / Double(n - 1) : startedAt
            } else {
                t = from + (end - from) * Double(i - k + 1) / Double(n - k)
            }
            let p = points[i]
            if let last = raw.last, let lastT = times.last {
                let d = Float(LassoGeometry.distance(last, p))
                let dt = Float(max(t - lastT, 1.0 / 240))
                let speed = d / dt
                smoothedSpeed += (speed - smoothedSpeed) * 0.22
                rawArc.append((rawArc.last ?? 0) + d)
            } else {
                rawArc.append(0)
            }
            // Faster strokes run a little thinner, like ink from a real pen.
            let fast = Float(smoothstep(160, 1500, Double(smoothedSpeed)))
            rawFactor.append(1.12 - 0.26 * fast)
            raw.append(p)
            times.append(t)
        }
    }

    /// Width factor at a fraction of the raw stroke's length.
    private func factor(atFraction u: Float) -> Float {
        guard rawArc.count > 1, let total = rawArc.last, total > 0 else { return rawFactor.first ?? 1 }
        let d = u * total
        var lo = 0, hi = rawArc.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if rawArc[mid] <= d { lo = mid } else { hi = mid }
        }
        let span = rawArc[hi] - rawArc[lo]
        let t = span > 0 ? (d - rawArc[lo]) / span : 0
        return rawFactor[lo] + (rawFactor[hi] - rawFactor[lo]) * t
    }

    private func sample(_ points: [CGPoint], closed: Bool) -> PathSample {
        let pts = LassoGeometry.resample(points, spacing: 2).map(\.simd)
        var tmp = PathSample(points: pts, widths: Array(repeating: 1, count: pts.count), closed: closed)
        let total = max(tmp.length, 1e-3)
        tmp.widths = tmp.s.map { factor(atFraction: $0 / total) }
        return tmp
    }

    /// The live ribbon, cached until new points arrive.
    func liveRibbon(extend: Float) -> [RibbonVertex] {
        if liveCount != raw.count || liveExtend != extend {
            liveCount = raw.count
            liveExtend = extend
            let smooth = LassoGeometry.smooth(raw, closed: false)
            live = sample(smooth.isEmpty ? raw : smooth, closed: false)
            liveVertices.removeAll(keepingCapacity: true)
            if let live { RibbonBuilder.vertices(for: live, taperStart: 0.4, taperEnd: 0.7, extend: extend, into: &liveVertices) }
        }
        return liveVertices
    }

    private func resetFinal() {
        final = nil
        finalBuffer = nil
        finalVertexCount = 0
        pulseSparkAt = 0
    }

    /// Settles the stroke once the pen is up: the smoothed final path, its
    /// centre and size. Loops are cut where they cross themselves (or come
    /// closest to their start) and their join is eased, so the closed ring has
    /// no lead-in, retraced tail or kink.
    func finish() {
        guard final == nil else { return }
        if live == nil || liveCount != raw.count { _ = liveRibbon(extend: liveExtend) }
        let source = isClosed ? Self.closeLoop(raw) : raw
        let smooth = LassoGeometry.smooth(source, closed: isClosed)
        var path = sample(smooth.isEmpty ? raw : smooth, closed: isClosed && smooth.count > 3)
        if path.closed { path = Self.easeSeam(path) }
        final = path
        let pts = (final?.points ?? []).map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)) }
        let c = isClosed ? LassoGeometry.centroid(of: pts) : LassoGeometry.bounds(of: pts).center
        centroid = c.simd
        radius = pts.reduce(0) { max($0, Float(LassoGeometry.distance($1, c))) }
    }

    /// The path while relaxing from the hand-drawn one into the final one.
    func relaxed(_ e: Float) -> PathSample? {
        guard let final else { return nil }
        guard let live, live.count > 1, e < 1 else { return final }
        let n = max(final.count, live.count)
        let a = live.spread(n), b = final.spread(n)
        let wa = live.spreadWidths(n), wb = final.spreadWidths(n)
        let pts = zip(a, b).map { simd_mix($0, $1, SIMD2(repeating: e)) }
        let ws = zip(wa, wb).map { $0 + ($1 - $0) * e }
        return PathSample(points: pts, widths: ws, closed: false)
    }

    /// The ring a hand-drawn loop means: between the two passes through the
    /// point where it crosses itself, or, when it doesn't quite meet, up to
    /// where it comes back closest to its start.
    static func closeLoop(_ points: [CGPoint]) -> [CGPoint] {
        let n = points.count
        guard n > 12 else { return points }
        let headEnd = Int(Double(n) * 0.4)
        let tailStart = Int(Double(n) * 0.55)
        var best: (i: Int, k: Int, p: CGPoint)?
        for k in stride(from: n - 2, through: tailStart, by: -1) {
            if let b = best, n - 1 - k >= b.i + (n - 1 - b.k) { break }
            for i in 0..<min(headEnd, k - 2) {
                if let b = best, i + (n - 1 - k) >= b.i + (n - 1 - b.k) { break }
                if let x = intersection(points[i], points[i + 1], points[k], points[k + 1]) {
                    best = (i, k, x)
                    break
                }
            }
        }
        if let b = best {
            return [b.p] + Array(points[(b.i + 1)...b.k])
        }
        guard let start = points.first else { return points }
        var cut = n - 1
        var closest = CGFloat.greatestFiniteMagnitude
        for i in Int(Double(n) * 0.6)..<n {
            let d = LassoGeometry.distance(points[i], start)
            if d < closest { closest = d; cut = i }
        }
        return Array(points[...cut])
    }

    private static func intersection(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> CGPoint? {
        let r = CGPoint(x: b.x - a.x, y: b.y - a.y), s = CGPoint(x: d.x - c.x, y: d.y - c.y)
        let denom = r.x * s.y - r.y * s.x
        guard abs(denom) > 1e-9 else { return nil }
        let t = ((c.x - a.x) * s.y - (c.y - a.y) * s.x) / denom
        let u = ((c.x - a.x) * r.y - (c.y - a.y) * r.x) / denom
        guard t >= 0, t <= 1, u >= 0, u <= 1 else { return nil }
        return CGPoint(x: a.x + r.x * t, y: a.y + r.y * t)
    }

    /// Blends the points near a closed path's start/end toward their local
    /// average, so the join reads as one continuous curve.
    static func easeSeam(_ path: PathSample) -> PathSample {
        let unique = path.count - 1
        guard unique > 24 else { return path }
        var pts = Array(path.points[0..<unique])
        let reach = 14, window = 6
        for _ in 0..<2 {
            let src = pts
            for j in -reach...reach {
                let idx = (j + unique) % unique
                var sum = SIMD2<Float>(0, 0)
                for o in -window...window { sum += src[(idx + o + unique) % unique] }
                let w = Float(1 - smoothstep(0, Double(reach), Double(abs(j))))
                pts[idx] = simd_mix(src[idx], sum / Float(2 * window + 1), SIMD2(repeating: w))
            }
        }
        pts.append(pts[0])
        return PathSample(points: pts, widths: path.widths, closed: true)
    }
}

extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
