import CoreGraphics
import simd

// GPU-side layouts, mirrored in `LassoShaders.swift`. Everything is packed in
// float4s so Swift and Metal agree on alignment without surprises.

struct FrameUniforms {
    var view = SIMD4<Float>()
    var card = SIMD4<Float>()
    var cardFx = SIMD4<Float>()
    var dim = SIMD4<Float>()
    var edge = SIMD4<Float>()
    var edge2 = SIMD4<Float>()
    var active = SIMD4<Float>()
    var glowFx = SIMD4<Float>()
    var ripple: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) = (.zero, .zero, .zero, .zero)
    var rippleW: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) = (.zero, .zero, .zero, .zero)

    mutating func setRipple(_ i: Int, _ a: SIMD4<Float>, _ b: SIMD4<Float>) {
        switch i {
        case 0: ripple.0 = a; rippleW.0 = b
        case 1: ripple.1 = a; rippleW.1 = b
        case 2: ripple.2 = a; rippleW.2 = b
        case 3: ripple.3 = a; rippleW.3 = b
        default: break
        }
    }
}

struct StrokeUniforms {
    var shape = SIMD4<Float>()
    var hue = SIMD4<Float>()
    var pulse = SIMD4<Float>()
    var fx = SIMD4<Float>()
    var extra = SIMD4<Float>()
}

struct RibbonVertex {
    var center: SIMD2<Float>
    var normal: SIMD2<Float>
    var s: Float
    var side: Float
    var width: Float
    var pad: Float = 0
}

struct SpriteInstance {
    var posSize: SIMD4<Float>
    var color: SIMD4<Float>
    var params: SIMD4<Float>
}

/// The shader palette on the CPU, so sparkles and the pen tip match the ink.
enum LassoPalette {
    private static let stops: [SIMD3<Float>] = [
        SIMD3(0.0331, 0.7106, 1.0000),
        SIMD3(0.0470, 0.1873, 1.0000),
        SIMD3(0.3186, 0.1065, 1.0000),
        SIMD3(1.0000, 0.0890, 0.5072),
        SIMD3(1.0000, 0.3672, 0.0470)
    ]

    static func color(_ x: Float) -> SIMD3<Float> {
        let f2 = x * 0.5 - (x * 0.5).rounded(.down)
        let t = abs(f2 * 2 - 1) * 4
        let i = min(Int(t), 3)
        var f = t - Float(i)
        f = f * f * (3 - 2 * f)
        return simd_mix(stops[i], stops[i + 1], SIMD3(repeating: f))
    }
}

// MARK: Easing

@inline(__always) func clamp01(_ x: Double) -> Double { min(max(x, 0), 1) }
@inline(__always) func clamp01(_ x: Float) -> Float { min(max(x, 0), 1) }

@inline(__always) func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
    let t = clamp01((x - a) / (b - a))
    return t * t * (3 - 2 * t)
}

@inline(__always) func easeOutCubic(_ x: Double) -> Double {
    let t = 1 - clamp01(x)
    return 1 - t * t * t
}

@inline(__always) func easeInCubic(_ x: Double) -> Double {
    let t = clamp01(x)
    return t * t * t
}

@inline(__always) func easeInOutCubic(_ x: Double) -> Double {
    let t = clamp01(x)
    return t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
}

@inline(__always) func mix(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }

extension CGPoint {
    var simd: SIMD2<Float> { SIMD2(Float(x), Float(y)) }
}

/// Small deterministic random numbers, so preview frames are reproducible.
struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// 0…1
    mutating func unit() -> Float { Float(next() >> 40) / Float(1 << 24) }

    mutating func range(_ a: Float, _ b: Float) -> Float { a + (b - a) * unit() }
}
