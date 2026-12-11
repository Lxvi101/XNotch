import Foundation
import Metal
import os

let renderLog = Logger(subsystem: "lasso", category: "render")

/// The Metal device, queue and pipelines, compiled once per process and shared
/// by every display's renderer. Compiling the shaders takes a moment, so the
/// extension warms this up when it activates (`LassoRenderer.warmUp()`).
final class LassoPipelines {
    /// `_srgb` so blending and glows happen in linear light. The stored bytes
    /// stay in the screenshot's own encoding, so untouched pixels round-trip exactly.
    static let colorFormat: MTLPixelFormat = .bgra8Unorm_srgb
    /// The strokes' soft light, at low resolution, combined with `max` so
    /// crossing strokes don't double up.
    static let glowFormat: MTLPixelFormat = .rgba16Float

    let device: MTLDevice
    let queue: MTLCommandQueue
    /// Indexed by `compositeIndex(ripples:sweep:card:)`.
    let composites: [MTLRenderPipelineState]
    let ribbon: MTLRenderPipelineState
    let ribbonGlow: MTLRenderPipelineState
    let sprite: MTLRenderPipelineState
    let spriteGlow: MTLRenderPipelineState
    let sampler: MTLSamplerState

    /// nil without a Metal device or when the shaders fail to compile; the view
    /// then shows the frozen screen without effects, so a session still works.
    /// A `static let` initialises once, thread-safely: a warm-up running in the
    /// background and a view asking on the main thread share the one compile.
    static let shared: LassoPipelines? = {
        do {
            let start = CFAbsoluteTimeGetCurrent()
            let pipes = try LassoPipelines()
            let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
            renderLog.debug("Lasso shaders ready in \(ms) ms")
            return pipes
        } catch {
            renderLog.error("Lasso effects unavailable: \(String(describing: error), privacy: .public)")
            return nil
        }
    }()

    func composite(ripples: Bool, sweep: Bool, card: Bool) -> MTLRenderPipelineState {
        composites[(ripples ? 1 : 0) | (sweep ? 2 : 0) | (card ? 4 : 0)]
    }

    private enum Failure: Error {
        case noDevice
        case noFunction(String)
        case noSampler
    }

    private enum Blend {
        /// Premultiplied "over": alpha 0 with colour adds light, colour 0 with alpha shades.
        case over
        case max
    }

    private init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw Failure.noDevice
        }
        self.device = device
        self.queue = queue
        queue.label = "Lasso"
        let library = try device.makeLibrary(source: LassoShaders.source, options: MTLCompileOptions())

        func make(_ vertex: String, _ fragment: String, _ format: MTLPixelFormat, _ blend: Blend,
                  constants: MTLFunctionConstantValues? = nil) throws -> MTLRenderPipelineState {
            guard let v = library.makeFunction(name: vertex) else { throw Failure.noFunction(vertex) }
            let f = try constants.map { try library.makeFunction(name: fragment, constantValues: $0) } ?? library.makeFunction(name: fragment)
            guard let f else { throw Failure.noFunction(fragment) }
            let desc = MTLRenderPipelineDescriptor()
            desc.label = fragment
            desc.vertexFunction = v
            desc.fragmentFunction = f
            let color = desc.colorAttachments[0]!
            color.pixelFormat = format
            color.isBlendingEnabled = true
            switch blend {
            case .over:
                color.rgbBlendOperation = .add
                color.alphaBlendOperation = .add
                color.sourceRGBBlendFactor = .one
                color.sourceAlphaBlendFactor = .one
                color.destinationRGBBlendFactor = .oneMinusSourceAlpha
                color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            case .max:
                color.rgbBlendOperation = .max
                color.alphaBlendOperation = .max
                color.sourceRGBBlendFactor = .one
                color.sourceAlphaBlendFactor = .one
                color.destinationRGBBlendFactor = .one
                color.destinationAlphaBlendFactor = .one
            }
            return try device.makeRenderPipelineState(descriptor: desc)
        }

        composites = try (0..<8).map { i in
            let values = MTLFunctionConstantValues()
            var ripples = i & 1 != 0, sweep = i & 2 != 0, card = i & 4 != 0
            values.setConstantValue(&ripples, type: .bool, index: 0)
            values.setConstantValue(&sweep, type: .bool, index: 1)
            values.setConstantValue(&card, type: .bool, index: 2)
            return try make("compositeVertex", "compositeFragment", Self.colorFormat, .over, constants: values)
        }
        ribbon = try make("ribbonVertex", "ribbonFragment", Self.colorFormat, .over)
        ribbonGlow = try make("ribbonVertex", "ribbonGlowFragment", Self.glowFormat, .max)
        sprite = try make("spriteVertex", "spriteFragment", Self.colorFormat, .over)
        spriteGlow = try make("spriteVertex", "spriteGlowFragment", Self.glowFormat, .max)

        let s = MTLSamplerDescriptor()
        s.minFilter = .linear
        s.magFilter = .linear
        s.mipFilter = .linear
        s.sAddressMode = .clampToEdge
        s.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: s) else { throw Failure.noSampler }
        self.sampler = sampler
    }
}
