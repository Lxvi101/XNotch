import CoreGraphics
import Foundation
import LassoCore
import LassoRender

/// A hand-drawn stroke with a timestamp per point, as the overlay would see
/// input arrive (120 Hz).
struct ScriptStroke {
    var id = UUID()
    var points: [CGPoint]
    var times: [Double]

    var start: Double { times.first ?? 0 }
    var end: Double { times.last ?? 0 }
}

/// Deterministic wobble for strokes.
struct Wobble {
    var phases: [Double]

    init(seed: Int) {
        var s = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 | 1
        phases = (0..<8).map { _ in
            s ^= s << 13; s ^= s >> 7; s ^= s << 17
            return Double(s % 10_000) / 10_000 * 2 * .pi
        }
    }

    func value(_ x: Double) -> Double {
        0.6 * sin(2 * x + phases[0]) + 0.3 * sin(3 * x + phases[1]) + 0.15 * sin(5 * x + phases[2])
    }
}

enum Strokes {
    /// A loop around `rect`, starting top-left, clockwise on screen, ending a
    /// little past where it began (as people circle things).
    static func loop(around rect: CGRect, start: Double, duration: Double, margin: CGFloat = 20, seed: Int = 1,
                     overshoot: Double = 0.42) -> ScriptStroke {
        let w = Wobble(seed: seed)
        let c = CGPoint(x: rect.midX + 3, y: rect.midY - 2)
        let rx = Double(rect.width / 2 + margin), ry = Double(rect.height / 2 + margin * 0.9)
        let theta0 = -2.35
        let sweep = 2 * Double.pi + overshoot
        let tilt = -0.05
        let n = max(Int(duration * 120), 12)
        var pts: [CGPoint] = [], times: [Double] = []
        for i in 0...n {
            let t = Double(i) / Double(n)
            // Slow start, quick middle, easing out at the end, like a real hand.
            let u = t - sin(2 * .pi * t) / (2 * .pi) * 0.55
            let th = theta0 + sweep * u
            let r = 1 + 0.035 * w.value(th) - 0.05 * u
            var x = cos(th) * rx * r, y = sin(th) * ry * r
            (x, y) = (x * cos(tilt) - y * sin(tilt), x * sin(tilt) + y * cos(tilt))
            // Slight hand tremor, snapped to the 2x pixel grid like real pointer input.
            let tremor = 0.6 * sin(t * 37 + w.phases[3])
            pts.append(CGPoint(x: ((c.x + CGFloat(x + tremor)) * 2).rounded() / 2, y: ((c.y + CGFloat(y - tremor)) * 2).rounded() / 2))
            times.append(start + duration * t)
        }
        return ScriptStroke(points: pts, times: times)
    }

    /// An underline below `rect`, slightly arched, flicked up at the end.
    static func underline(below rect: CGRect, start: Double, duration: Double, inset: CGFloat = 40, seed: Int = 2) -> ScriptStroke {
        let w = Wobble(seed: seed)
        let x0 = Double(rect.minX + inset), x1 = Double(rect.maxX - inset)
        let y0 = Double(rect.maxY + 10)
        let n = max(Int(duration * 120), 12)
        var pts: [CGPoint] = [], times: [Double] = []
        for i in 0...n {
            let t = Double(i) / Double(n)
            let u = t - sin(2 * .pi * t) / (2 * .pi) * 0.4
            let x = x0 + (x1 - x0) * u
            var y = y0 + 4 * sin(.pi * u) + 1.2 * w.value(u * 6)
            if u > 0.93 { y -= pow((u - 0.93) / 0.07, 2) * 9 }
            pts.append(CGPoint(x: (x * 2).rounded() / 2, y: (y * 2).rounded() / 2))
            times.append(start + duration * t)
        }
        return ScriptStroke(points: pts, times: times)
    }
}

/// A session played back over time.
struct Timeline {
    var size: CGSize
    var strokes: [ScriptStroke]
    var effects: EffectLevel = .full
    var listening: (from: Double, to: Double, level: Float)?
    var exit: (kind: OverlayExit, at: Double)?
    /// Takes back (⌘Z) the last stroke at this time.
    var undoAt: Double?
    var appearedAt: Double = 0

    func scene(at t: Double) -> LassoScene {
        var scene = LassoScene(size: size, appearedAt: appearedAt, effects: effects)
        var number = 0
        var pointer: CGPoint?
        var penDown = false
        var lastEnd: (CGPoint, Double)?
        let kept = undoAt.map { t >= $0 ? Array(strokes.dropLast()) : strokes } ?? strokes
        for s in kept where s.start <= t {
            number += 1
            let count = s.times.firstIndex { $0 > t } ?? s.times.count
            let pts = Array(s.points.prefix(max(count, 1)))
            let ended = t >= s.end
            let closed = ended && LassoGeometry.isClosedLoop(pts)
            scene.strokes.append(RenderStroke(id: s.id, points: pts, startedAt: s.start, endedAt: ended ? s.end : nil,
                                              isClosed: closed, number: number))
            if !ended {
                pointer = pts.last
                penDown = true
            } else {
                lastEnd = (s.points.last!, s.end)
            }
        }
        if pointer == nil {
            // Between strokes the pen drifts from where it lifted toward the next start.
            let next = strokes.first { $0.start > t }
            if let (p, at) = lastEnd, let next {
                let u = smooth((t - at) / max(next.start - at, 0.01))
                let q = next.points[0]
                pointer = CGPoint(x: p.x + (q.x - p.x) * u, y: p.y + (q.y - p.y) * u)
            } else if let (p, _) = lastEnd {
                pointer = CGPoint(x: p.x + 14, y: p.y + 10)
            } else if let next {
                pointer = CGPoint(x: next.points[0].x - 60, y: next.points[0].y + 40)
            }
        }
        scene.pointer = pointer
        scene.isPenDown = penDown
        if let l = listening, t >= l.from, t < l.to {
            scene.isListening = true
            // A speaking voice: hovering around the level with syllable bumps.
            scene.voiceLevel = l.level * Float(0.8 + 0.2 * sin(t * 9) * sin(t * 3.3 + 1))
        }
        if let e = exit, t >= e.at {
            scene.exit = e.kind
            scene.exitAt = e.at
            scene.notchPoint = CGPoint(x: size.width / 2, y: 0)
            scene.pointer = nil
        }
        return scene
    }

    private func smooth(_ x: Double) -> Double {
        let t = min(max(x, 0), 1)
        return t * t * (3 - 2 * t)
    }
}
