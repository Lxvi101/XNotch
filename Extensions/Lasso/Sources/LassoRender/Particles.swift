import simd

/// Sparkles shed by the pen and the loop pulse, and the dust strokes turn into
/// when cancelled. Simulated on the CPU (a few hundred at most) and drawn as
/// instanced sprites.
struct Particle {
    var position: SIMD2<Float>
    var velocity: SIMD2<Float>
    var age: Float = 0
    var life: Float
    var size: Float
    var color: SIMD3<Float>
    var rotation: Float
    var rays: Float
    var seed: Float
    /// Upward drift (points/s²); dust floats more than sparkles.
    var lift: Float
}

struct ParticleSystem {
    static let capacity = 300
    private(set) var items: [Particle] = []
    var rng = SplitMix64(seed: 0x1A55_0C0D)

    var isEmpty: Bool { items.isEmpty }

    mutating func removeAll() { items.removeAll(keepingCapacity: true) }

    mutating func add(_ p: Particle) {
        if items.count >= Self.capacity { items.removeFirst(items.count - Self.capacity + 1) }
        items.append(p)
    }

    /// A glint from the pen tip or the pulse head.
    mutating func sparkle(at p: SIMD2<Float>, direction: SIMD2<Float>, hue: Float, spread: Float = 1) {
        let normal = SIMD2(-direction.y, direction.x)
        let side = rng.range(-1, 1)
        let v = normal * side * rng.range(18, 60) * spread - direction * rng.range(4, 30) + SIMD2(0, -rng.range(4, 22))
        let color = simd_mix(LassoPalette.color(hue + rng.range(-0.25, 0.25)), SIMD3(repeating: 1), SIMD3(repeating: rng.range(0.1, 0.4)))
        add(Particle(position: p + normal * side * rng.range(0, 3), velocity: v, life: rng.range(0.45, 1.05),
                     size: rng.range(0.8, 2.0), color: color, rotation: rng.range(0, .pi),
                     rays: rng.unit() < 0.25 ? rng.range(0.45, 0.8) : 0, seed: rng.range(0, 100), lift: rng.range(10, 28)))
    }

    /// Dust from a dissolving stroke; gone within `maxLife`.
    mutating func dust(at p: SIMD2<Float>, normal: SIMD2<Float>, color: SIMD3<Float>, maxLife: Float) {
        let side: Float = rng.unit() < 0.5 ? -1 : 1
        let v = normal * side * rng.range(10, 55) + SIMD2(rng.range(-12, 12), -rng.range(15, 55))
        add(Particle(position: p + normal * side * rng.range(0, 2.5), velocity: v, life: rng.range(maxLife * 0.6, maxLife),
                     size: rng.range(0.9, 2.2), color: simd_mix(color, SIMD3(repeating: 1), SIMD3(repeating: 0.25)),
                     rotation: rng.range(0, .pi), rays: 0, seed: rng.range(0, 100), lift: rng.range(30, 70)))
    }

    mutating func step(_ dt: Float) {
        guard dt > 0, !items.isEmpty else { return }
        let damping = exp(-dt * 2.4)
        for i in items.indices {
            var p = items[i]
            p.age += dt
            // A gentle curl so sparkles drift like embers, not in straight lines.
            let swirl = sin(p.age * 5.5 + p.seed) * 22
            p.velocity = p.velocity * damping + SIMD2(swirl, -p.lift) * dt
            p.position += p.velocity * dt
            p.rotation += dt * 1.6
            items[i] = p
        }
        items.removeAll { $0.age >= $0.life }
    }

    /// Envelope: quick fade-in, slow fade-out, a little twinkle.
    static func brightness(_ p: Particle) -> Float {
        let u = p.age / p.life
        let fadeIn = min(p.age / 0.06, 1)
        let twinkle = 0.78 + 0.22 * sin(p.age * 23 + p.seed * 3)
        return fadeIn * pow(max(1 - u, 0), 1.4) * twinkle
    }
}
