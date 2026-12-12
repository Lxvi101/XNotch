import CoreGraphics
import Foundation
import LassoCore
import Metal
import simd

/// Draws one display's Lasso frame into any texture: the frozen screenshot,
/// dimmed and lit, with ripples, the edge glow, glowing strokes, the pen and
/// sparkles. `LassoMetalView` uses it for the screen; the preview tool renders
/// offscreen with the very same code.
///
/// Stateful: it remembers strokes, sparkles and smoothed levels between frames,
/// so feed it frames in time order (`advance` steps without drawing).
/// Not thread-safe; use it from one thread.
public final class LassoRenderer {
    /// The pixel format of targets passed to `encode`.
    public static var pixelFormat: MTLPixelFormat { LassoPipelines.colorFormat }

    /// Compiles the shaders in the background, so the first session opens
    /// without a hitch. Safe to call any number of times.
    public static func warmUp() {
        DispatchQueue.global(qos: .utility).async { _ = LassoPipelines.shared }
    }

    public var device: MTLDevice { pipes.device }
    public var commandQueue: MTLCommandQueue { pipes.queue }
    /// The screenshot's colour space; give it to the layer (or PNG) so the
    /// frozen frame matches the live screen exactly.
    public private(set) var colorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    public var hasBackground: Bool { shot != nil }

    private let pipes: LassoPipelines
    private let empty: MTLTexture
    private var shot: MTLTexture?
    private var glow: MTLTexture?
    private var settledMask: MTLTexture?
    private var activeMask: MTLTexture?
    private var settledKey: [UUID] = []
    private var activeKey: UUID?
    private var maskSize: CGSize = .zero

    private var states: [UUID: StrokeState] = [:]
    private var order: [UUID] = []
    private var ghosts: [Ghost] = []
    private var particles = ParticleSystem()
    private var rng = SplitMix64(seed: 0x5EED_1A55)

    private var lastTime: Double?
    private var voice: Float = 0
    private var listen: Float = 0
    private var pen: Float = 0
    private var edgePhase: Float = 0
    private var blobPhase: Float = 0
    private var lastPointer: SIMD2<Float>?
    private var tipTravel: Float = 0
    private var dustForExit: Double?

    private var scratch: [RibbonVertex] = []
    private var sprites: [SpriteInstance] = []
    private var glowSprites: [SpriteInstance] = []
    private let inFlight = DispatchSemaphore(value: 3)
    private var frameBuffers: [MTLBuffer?] = [nil, nil, nil]
    private var frameIndex = 0

    /// A stroke taken back (⌘Z) dissolving away.
    private struct Ghost {
        var state: StrokeState
        var path: PathSample
        var vertices: [RibbonVertex]
        var removedAt: Double
    }

    private struct StrokeDraw {
        var buffer: MTLBuffer?
        var offset: Int
        var count: Int
        var uniforms: StrokeUniforms
        var narrowHW: Float
        var glowHW: Float
    }

    // Shape of the ink, in points.
    private enum Ink {
        static let hueScale: Float = 1.0 / 260
        static let extend: Float = 44
        static let relax = 0.32
        static let pulse = 0.62
        static let ripple = 0.72
        static let fill = 1.0
        static let ghost = 0.42
    }

    /// nil without Metal (or when the shaders failed); show the plain screenshot then.
    public init?() {
        guard let pipes = LassoPipelines.shared, let empty = LoopMask.empty(device: pipes.device) else { return nil }
        self.pipes = pipes
        self.empty = empty
    }

    // MARK: Background

    /// Uploads the frozen screenshot. Pixels are copied in the image's own
    /// colour space (no conversion), so the overlay matches the screen 1:1.
    @discardableResult
    public func setBackground(_ image: CGImage) -> Bool {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return false }
        let space = Self.drawingSpace(for: image)
        let rowBytes = w * 4
        guard let staging = device.makeBuffer(length: rowBytes * h, options: .storageModeShared) else { return false }
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: staging.contents(), width: w, height: h, bitsPerComponent: 8, bytesPerRow: rowBytes,
                                  space: space, bitmapInfo: info) else { return false }
        ctx.setBlendMode(.copy)
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: LassoPipelines.colorFormat, width: w, height: h, mipmapped: true)
        // A few mip levels: the glow reads the local brightness from a small one,
        // and the shrinking card samples them instead of shimmering.
        desc.mipmapLevelCount = min(desc.mipmapLevelCount, 7)
        desc.usage = .shaderRead
        desc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: desc),
              let cb = commandQueue.makeCommandBuffer(),
              let blit = cb.makeBlitCommandEncoder() else { return false }
        tex.label = "Lasso screenshot"
        blit.copy(from: staging, sourceOffset: 0, sourceBytesPerRow: rowBytes, sourceBytesPerImage: rowBytes * h,
                  sourceSize: MTLSize(width: w, height: h, depth: 1), to: tex, destinationSlice: 0, destinationLevel: 0,
                  destinationOrigin: MTLOrigin())
        blit.generateMipmaps(for: tex)
        blit.endEncoding()
        cb.commit()
        shot = tex
        colorSpace = space
        return true
    }

    private static func drawingSpace(for image: CGImage) -> CGColorSpace {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        guard var space = image.colorSpace, space.model == .rgb, space.supportsOutput else { return srgb }
        if CGColorSpaceUsesExtendedRange(space) { space = CGColorSpaceCreateCopyWithStandardRange(space) }
        return space
    }

    /// Frees every texture and buffer. `setBackground` again before drawing.
    public func releaseResources() {
        shot = nil
        glow = nil
        settledMask = nil
        activeMask = nil
        settledKey = []
        activeKey = nil
        frameBuffers = [nil, nil, nil]
        states.removeAll()
        order.removeAll()
        ghosts.removeAll()
        particles.removeAll()
        scratch = []
        sprites = []
        glowSprites = []
        lastTime = nil
    }

    // MARK: Simulation

    /// Steps strokes, sparkles and levels to `time` without drawing.
    public func advance(scene: LassoScene, time: Double) {
        let previous = lastTime
        if let previous, time <= previous { return }
        let dt = Float(min(max(time - (previous ?? time), 0), 0.1))
        lastTime = time
        let full = scene.effects == .full
        let exiting = scene.exit != nil

        var seen = Set<UUID>()
        var newOrder: [UUID] = []
        for rs in scene.strokes {
            seen.insert(rs.id)
            newOrder.append(rs.id)
            let st: StrokeState
            if let existing = states[rs.id] {
                st = existing
            } else {
                st = StrokeState(id: rs.id, startedAt: rs.startedAt, seed: rng.unit())
                states[rs.id] = st
            }
            st.number = rs.number
            st.startedAt = rs.startedAt
            st.isClosed = rs.isClosed
            st.endedAt = rs.endedAt
            st.update(points: rs.points, previousFrame: previous, now: time)
            if rs.endedAt != nil { st.finish() }
        }
        for id in order where !seen.contains(id) {
            guard let st = states.removeValue(forKey: id) else { continue }
            guard !exiting, let path = st.final ?? st.live else { continue }
            var verts: [RibbonVertex] = []
            RibbonBuilder.vertices(for: path, taperStart: 0.4, taperEnd: 0.4, extend: Ink.extend, into: &verts)
            ghosts.append(Ghost(state: st, path: path, vertices: verts, removedAt: time))
            if full { dust(along: path, state: st, time: time, budget: 110, maxLife: 0.6) }
        }
        order = newOrder
        ghosts.removeAll { time - $0.removedAt > Ink.ghost }

        // Levels: the voice rises fast and falls slowly, so the glow breathes
        // instead of flickering.
        let targetVoice = scene.isListening ? min(max(scene.voiceLevel, 0), 1) : 0
        voice += (targetVoice - voice) * (1 - exp(-dt * (targetVoice > voice ? 16 : 4)))
        listen += ((scene.isListening ? 1 : 0) - listen) * (1 - exp(-dt * 5))
        pen += ((scene.isPenDown ? 1 : 0) - pen) * (1 - exp(-dt * 16))
        if full {
            edgePhase += dt * (0.035 * (1 - listen) + listen * (0.09 + 0.42 * voice))
            blobPhase += dt * (0.45 * (1 - listen) + listen * (1.1 + 2.8 * voice))
        }

        guard full else {
            particles.removeAll()
            lastPointer = scene.pointer?.simd
            return
        }

        // Sparkles shed from the pen tip while drawing.
        if let ptr = scene.pointer?.simd, !exiting {
            if let last = lastPointer, scene.isPenDown, let active = drawingStroke() {
                // A jump (a new stroke far from the last one) sheds nothing.
                let d = simd_distance(ptr, last)
                let dir = d > 0.01 ? (ptr - last) / d : SIMD2<Float>(1, 0)
                tipTravel = d > 120 ? 0 : tipTravel + d
                let hue = huePhase(active, time: time, full: true) + (active.live?.length ?? 0) * Ink.hueScale
                var back = tipTravel
                while tipTravel >= 5.5 {
                    tipTravel -= 5.5
                    back -= 5.5
                    if rng.unit() < 0.72 { particles.sparkle(at: ptr - dir * max(back, 0), direction: dir, hue: hue) }
                }
            }
            lastPointer = ptr
        } else {
            lastPointer = nil
        }

        // The pulse running round a finished stroke throws a few sparks.
        if !exiting {
            for id in order {
                guard let st = states[id], let te = st.endedAt, let path = st.final else { continue }
                let age = time - te
                guard age >= 0, age < Ink.pulse else { continue }
                let head = pulsePosition(age: age, length: path.length)
                while st.pulseSparkAt + 11 < head {
                    st.pulseSparkAt += 11
                    let p = path.position(at: st.pulseSparkAt)
                    let hue = huePhase(st, time: time, full: true) + st.pulseSparkAt * hueScale(st, path: path, time: time)
                    if rng.unit() < 0.6 { particles.sparkle(at: p, direction: path.tangent(at: st.pulseSparkAt), hue: hue, spread: 0.7) }
                }
            }
        }

        // Cancel: every stroke turns to dust.
        if scene.exit == .cancel, let exitAt = scene.exitAt, dustForExit != exitAt {
            dustForExit = exitAt
            let paths = order.compactMap { id -> (StrokeState, PathSample)? in
                guard let st = states[id], let p = st.final ?? st.live else { return nil }
                return (st, p)
            }
            let total = paths.reduce(Float(0)) { $0 + $1.1.length }
            for (st, p) in paths {
                let share = total > 0 ? p.length / total : 0
                dust(along: p, state: st, time: time, budget: Int(Float(ParticleSystem.capacity - 20) * share),
                     maxLife: Float(LassoTiming.exitDuration) * 0.92)
            }
        }

        particles.step(dt)
    }

    private func dust(along path: PathSample, state: StrokeState, time: Double, budget: Int, maxLife: Float) {
        guard budget > 0, path.length > 0 else { return }
        let spacing = max(path.length / Float(budget), 4)
        var s: Float = rng.range(0, spacing)
        let phase = huePhase(state, time: time, full: true)
        let scale = hueScale(state, path: path, time: time)
        while s < path.length {
            let t = path.tangent(at: s)
            particles.dust(at: path.position(at: s), normal: SIMD2(-t.y, t.x), color: LassoPalette.color(phase + s * scale),
                           maxLife: maxLife)
            s += spacing
        }
    }

    private func drawingStroke() -> StrokeState? {
        for id in order.reversed() {
            if let st = states[id], st.endedAt == nil { return st }
        }
        return nil
    }

    // MARK: Stroke animation

    /// Hue flows quickly along a stroke while it's drawn, then slows to a drift.
    private func huePhase(_ st: StrokeState, time: Double, full: Bool) -> Float {
        let base = st.seed * 2
        guard full else { return base }
        let fast = 0.42, slow = 0.07, tau = 0.7
        let t0 = st.startedAt
        if let te = st.endedAt, time > te {
            let a = fast * max(te - t0, 0) + slow * (time - te) + (fast - slow) * tau * (1 - exp(-(time - te) / tau))
            return base + Float(a)
        }
        return base + Float(fast * max(time - t0, 0))
    }

    /// Palette units per point; loops fit a whole number of colour cycles so
    /// there is no seam where they close.
    private func hueScale(_ st: StrokeState, path: PathSample, time: Double) -> Float {
        guard path.closed, path.length > 0 else { return Ink.hueScale }
        let k = max(1, (path.length * Ink.hueScale / 2).rounded())
        let fitted = 2 * k / path.length
        let e = Float(easeOutCubic((time - (st.endedAt ?? time)) / Ink.relax))
        return Ink.hueScale + (fitted - Ink.hueScale) * e
    }

    private func pulsePosition(age: Double, length: Float) -> Float {
        let u = clamp01(age / Ink.pulse)
        return length * Float((1 - cos(.pi * u)) / 2)
    }

    // MARK: Drawing

    /// The exit animation has finished; only transparent frames from here.
    public func isFinished(_ scene: LassoScene, at time: Double) -> Bool {
        LassoMotion.exitFinished(scene, at: time)
    }

    /// Clears `target` to transparent.
    public func encodeClear(into target: MTLTexture, commandBuffer: MTLCommandBuffer) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        commandBuffer.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
    }

    /// Steps to `time` and encodes the frame into `target` (`pixelFormat`,
    /// covering the display). Commit and present are up to the caller.
    public func encode(scene: LassoScene, time: Double, into target: MTLTexture, commandBuffer: MTLCommandBuffer) {
        advance(scene: scene, time: time)
        guard shot != nil, !isFinished(scene, at: time) else {
            encodeClear(into: target, commandBuffer: commandBuffer)
            return
        }
        // Never block the main thread for long on a stalled GPU (the overlay
        // must stay escapable, on every display at once): after a few
        // milliseconds draw with a one-off buffer instead.
        let gotSlot = inFlight.wait(timeout: .now() + 0.004) == .success
        if gotSlot {
            let semaphore = inFlight
            commandBuffer.addCompletedHandler { _ in semaphore.signal() }
        }
        frameIndex = (frameIndex + 1) % frameBuffers.count

        var size = scene.size
        if size.width <= 0 || size.height <= 0 { size = CGSize(width: target.width / 2, height: target.height / 2) }
        let full = scene.effects == .full
        var f = frameUniforms(scene: scene, size: size, time: time, full: full)
        let litK = f.dim.w
        updateMasks(size: size, time: time, full: full, litK: litK, frame: &f, commandBuffer: commandBuffer)
        if settledMask == nil { f.dim.w = 0 }

        // Strokes, sprites and their per-frame vertices.
        scratch.removeAll(keepingCapacity: true)
        sprites.removeAll(keepingCapacity: true)
        glowSprites.removeAll(keepingCapacity: true)
        var draws = strokeDraws(scene: scene, time: time, full: full)
        buildSprites(scene: scene, time: time, full: full)

        let ribbonBytes = scratch.count * MemoryLayout<RibbonVertex>.stride
        let spriteOffset = align(ribbonBytes)
        let spriteBytes = sprites.count * MemoryLayout<SpriteInstance>.stride
        let glowOffset = align(spriteOffset + spriteBytes)
        let glowBytes = glowSprites.count * MemoryLayout<SpriteInstance>.stride
        let frameBuffer = gotSlot ? self.frameBuffer(length: max(glowOffset + glowBytes, 256))
            : device.makeBuffer(length: max(glowOffset + glowBytes, 256), options: .storageModeShared)
        if let frameBuffer {
            let base = frameBuffer.contents()
            scratch.withUnsafeBytes { if let p = $0.baseAddress { base.copyMemory(from: p, byteCount: ribbonBytes) } }
            sprites.withUnsafeBytes { if let p = $0.baseAddress { (base + spriteOffset).copyMemory(from: p, byteCount: spriteBytes) } }
            glowSprites.withUnsafeBytes { if let p = $0.baseAddress { (base + glowOffset).copyMemory(from: p, byteCount: glowBytes) } }
        }
        for i in draws.indices where draws[i].buffer == nil { draws[i].buffer = frameBuffer }

        // Pass 1: soft light at low resolution.
        let glowTex = glowTexture(size: size)
        if let glowTex {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = glowTex
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) {
                enc.label = "Lasso glow"
                enc.setRenderPipelineState(pipes.ribbonGlow)
                enc.setVertexBytes(&f, length: MemoryLayout<FrameUniforms>.stride, index: 1)
                enc.setFragmentBytes(&f, length: MemoryLayout<FrameUniforms>.stride, index: 0)
                for draw in draws where draw.buffer != nil {
                    var u = draw.uniforms
                    u.extra.y = draw.glowHW
                    enc.setVertexBuffer(draw.buffer, offset: draw.offset, index: 0)
                    enc.setVertexBytes(&u, length: MemoryLayout<StrokeUniforms>.stride, index: 2)
                    enc.setFragmentBytes(&u, length: MemoryLayout<StrokeUniforms>.stride, index: 1)
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: draw.count)
                }
                if !glowSprites.isEmpty, let frameBuffer {
                    enc.setRenderPipelineState(pipes.spriteGlow)
                    enc.setVertexBuffer(frameBuffer, offset: glowOffset, index: 0)
                    enc.setVertexBytes(&f, length: MemoryLayout<FrameUniforms>.stride, index: 1)
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: glowSprites.count)
                }
                enc.endEncoding()
            }
        }

        // Pass 2: the frame itself, then crisp ink, the pen and sparkles.
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.label = "Lasso frame"
        let hasRipples = f.ripple.0.w > 0 || f.ripple.1.w > 0 || f.ripple.2.w > 0 || f.ripple.3.w > 0
        enc.setRenderPipelineState(pipes.composite(ripples: hasRipples, sweep: f.edge2.z > 0, card: f.cardFx.x > 0))
        enc.setVertexBytes(&f, length: MemoryLayout<FrameUniforms>.stride, index: 0)
        enc.setFragmentBytes(&f, length: MemoryLayout<FrameUniforms>.stride, index: 0)
        enc.setFragmentTexture(shot ?? empty, index: 0)
        enc.setFragmentTexture(glowTex ?? empty, index: 1)
        enc.setFragmentTexture(settledMask ?? empty, index: 2)
        enc.setFragmentTexture(activeMask ?? empty, index: 3)
        enc.setFragmentSamplerState(pipes.sampler, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

        if !draws.isEmpty {
            enc.setRenderPipelineState(pipes.ribbon)
            enc.setVertexBytes(&f, length: MemoryLayout<FrameUniforms>.stride, index: 1)
            enc.setFragmentTexture(shot ?? empty, index: 0)
            for draw in draws where draw.buffer != nil {
                var u = draw.uniforms
                u.extra.y = draw.narrowHW
                enc.setVertexBuffer(draw.buffer, offset: draw.offset, index: 0)
                enc.setVertexBytes(&u, length: MemoryLayout<StrokeUniforms>.stride, index: 2)
                enc.setFragmentBytes(&u, length: MemoryLayout<StrokeUniforms>.stride, index: 1)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: draw.count)
            }
        }
        if !sprites.isEmpty, let frameBuffer {
            enc.setRenderPipelineState(pipes.sprite)
            enc.setVertexBuffer(frameBuffer, offset: spriteOffset, index: 0)
            enc.setVertexBytes(&f, length: MemoryLayout<FrameUniforms>.stride, index: 1)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: sprites.count)
        }
        enc.endEncoding()
    }

    private func align(_ n: Int) -> Int { (n + 255) & ~255 }

    private func frameBuffer(length: Int) -> MTLBuffer? {
        if let b = frameBuffers[frameIndex], b.length >= length { return b }
        let b = device.makeBuffer(length: max(length * 3 / 2, 64 * 1024), options: .storageModeShared)
        b?.label = "Lasso frame data"
        frameBuffers[frameIndex] = b
        return b
    }

    private func glowTexture(size: CGSize) -> MTLTexture? {
        let w = max(Int((size.width / 2).rounded(.up)), 1)
        let h = max(Int((size.height / 2).rounded(.up)), 1)
        if let glow, glow.width == w, glow.height == h { return glow }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: LassoPipelines.glowFormat, width: w, height: h, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private
        glow = device.makeTexture(descriptor: desc)
        glow?.label = "Lasso glow"
        return glow
    }

    // MARK: Frame state

    private func frameUniforms(scene: LassoScene, size: CGSize, time: Double, full: Bool) -> FrameUniforms {
        var f = FrameUniforms()
        let w = Float(size.width), h = Float(size.height)
        f.view = SIMD4(w, h, Float(time.truncatingRemainder(dividingBy: 10_000)), full ? 0 : 1)
        let since = time - scene.appearedAt

        // Intro: light sweeps in from the edges and settles into the edge glow
        // while the screen dims.
        var dim: Double, edgeIn: Double
        var sweepD = 0.0, sweepI = 0.0, sweepW = 40.0
        if full {
            let u = clamp01(since / 0.6)
            sweepD = easeOutCubic(u) * Double(min(w, h)) * 0.14
            sweepI = 0.9 * smoothstep(0, 0.04, since) * pow(1 - u, 2)
            sweepW = 10 + 34 * u
            // The rim lights up first, a little brighter than it settles.
            edgeIn = smoothstep(0, 0.45, u) * (1 + 0.5 * (1 - smoothstep(0.3, 1, u)))
            dim = easeOutCubic(since / LassoTiming.introDuration)
        } else {
            edgeIn = smoothstep(0, LassoTiming.introDuration, since)
            dim = edgeIn
        }

        // Exit.
        let pres = LassoMotion.exitPresentation(for: scene, at: time)
        var alpha = 1.0, dimK = 1.0, edgeK = 1.0, litK = 1.0, flash = 0.0
        var margin: Float = 0, cardShadow: Float = 0
        if let exit = scene.exit, let exitAt = scene.exitAt {
            let e = clamp01((time - exitAt) / LassoTiming.exitDuration)
            sweepI = 0
            alpha = pres.opacity
            if full, exit == .commit {
                flash = exp(-pow((e - 0.1) / 0.07, 2)) * 0.3
                dimK = 1 - smoothstep(0.12, 0.6, e)
                edgeK = 1 - smoothstep(0, 0.35, e)
                if pres.scale < 0.9999 {
                    margin = Float(min(46 / pres.scale, 2000))
                    cardShadow = Float(0.32 * smoothstep(0, 0.12, 1 - pres.scale))
                }
            } else if full {
                dimK = 1 - smoothstep(0, 0.7, e)
                edgeK = 1 - smoothstep(0, 0.45, e)
                litK = dimK
            }
        }
        f.card = SIMD4(Float(pres.anchor.x), Float(pres.anchor.y), Float(pres.scale), Float(pres.cornerRadius))
        f.cardFx = SIMD4(margin, cardShadow, Float(alpha), Float(flash))
        f.dim = SIMD4(Float(dim * dimK), 0.14, 0.06, Float(litK))

        // Edge glow: calm while idle, breathing with the voice while listening.
        var intensity: Float, thick: Float, rim: Float
        if full {
            let breath = Float(0.9 + 0.1 * sin(time * 2 * .pi / 4.2))
            intensity = 0.4 * breath * (1 - listen) + listen * (0.55 + 0.6 * voice)
            thick = 22 * (1 - listen) + listen * (30 + 44 * voice)
            rim = 0.5 * (1 - listen) + listen * (0.7 + 0.5 * voice)
        } else {
            intensity = 0.4 + listen * (0.12 + 0.3 * voice)
            thick = 24
            rim = 0.5
        }
        let edgeAmt = Float(edgeIn * edgeK)
        f.edge = SIMD4(intensity * edgeAmt, thick, rim * edgeAmt, edgePhase)
        f.edge2 = SIMD4(blobPhase, Float(sweepD), Float(sweepI), Float(sweepW))
        f.glowFx = SIMD4(1.0, 1.7, 0.95, 10)

        // Ripples from strokes that just finished.
        if full, scene.exit == nil {
            var n = 0
            for id in order.reversed() {
                guard n < 4, let st = states[id], let te = st.endedAt, let path = st.final else { continue }
                let age = time - te
                guard age >= 0, age < Ink.ripple else { continue }
                let u = age / Ink.ripple
                let closed = path.closed
                let rMax = closed ? Double(st.radius) * 1.3 + 90 : min(70 + Double(path.length) * 0.15, 240)
                let amp = (closed ? 6.0 : 3.5) * pow(1 - u, 2) * smoothstep(0, 0.06, u)
                let crest = (closed ? 0.26 : 0.14) * pow(1 - u, 2)
                let radius = rMax * (1 - pow(1 - u, 2.2))
                f.setRipple(n, SIMD4(st.centroid.x, st.centroid.y, Float(radius), Float(amp)),
                            SIMD4(Float(14 + 30 * u), Float(crest), 0, 0))
                n += 1
            }
        }
        return f
    }

    /// The lit areas: loops older than a moment are baked into one mask; the
    /// newest one has its own, revealed as its ripple spreads.
    private func updateMasks(size: CGSize, time: Double, full: Bool, litK: Float, frame f: inout FrameUniforms,
                             commandBuffer: MTLCommandBuffer) {
        var settled: [StrokeState] = []
        var newest: StrokeState?
        for id in order {
            guard let st = states[id], st.isClosed, let te = st.endedAt, let path = st.final, path.closed else { continue }
            if time - te < Ink.fill, newest.map({ te > ($0.endedAt ?? 0) }) ?? true {
                if let previous = newest { settled.append(previous) }
                newest = st
            } else {
                settled.append(st)
            }
        }
        if size != maskSize {
            maskSize = size
            settledKey = []
            activeKey = nil
            settledMask = nil
            activeMask = nil
        }
        let key = settled.map(\.id)
        if key != settledKey {
            settledKey = key
            settledMask = key.isEmpty ? nil : LoopMask.texture(for: settled.compactMap(\.final), size: size, commandBuffer: commandBuffer)
        }
        if newest?.id != activeKey {
            activeKey = newest?.id
            activeMask = newest.flatMap { st in st.final.flatMap { LoopMask.texture(for: [$0], size: size, commandBuffer: commandBuffer) } }
        }
        guard let st = newest, let te = st.endedAt else {
            f.active = .zero
            return
        }
        let age = time - te
        if full {
            let u = clamp01(age / Ink.ripple)
            let reach = (Double(st.radius) * 1.3 + 90) * (1 - pow(1 - u, 2.2)) + 40
            f.active = SIMD4(st.centroid.x, st.centroid.y, Float(reach), litK)
        } else {
            f.active = SIMD4(st.centroid.x, st.centroid.y, -1, Float(smoothstep(0, 0.45, age)) * litK)
        }
    }

    private func strokeDraws(scene: LassoScene, time: Double, full: Bool) -> [StrokeDraw] {
        var draws: [StrokeDraw] = []
        var exitE: Double?
        if scene.exit != nil, let exitAt = scene.exitAt { exitE = clamp01((time - exitAt) / LassoTiming.exitDuration) }

        for id in order {
            guard let st = states[id] else { continue }
            let age = st.endedAt.map { time - $0 }
            let settle = age.map { smoothstep(0.5, 1.25, $0) } ?? 0
            var u = StrokeUniforms()
            let band = mix(3.0, 2.2, settle), core = mix(1.25, 0.72, settle)
            let sigma = mix(7.5, 6.0, settle)
            var halo = mix(0.62, 0.36, settle)
            if full { halo *= mix(1, 0.84 + 0.16 * sin(time * 2 * .pi / 3.8 + Double(st.seed) * 6.28), settle) }
            let shade = mix(0.42, 0.34, settle)

            // Geometry: live, relaxing into the smooth path, or the cached final mesh.
            var draw = StrokeDraw(buffer: nil, offset: 0, count: 0, uniforms: u, narrowHW: Float(band * 1.15 * 1.3 + 1.5),
                                  glowHW: Float(sigma * 1.45 * 3.6))
            let path: PathSample
            var closedFlag: Float = 0
            if let age, let final = st.final {
                let e = st.isClosed ? easeOutCubic(age / Ink.relax) : 1
                if e < 1, let relaxed = st.relaxed(Float(e)) {
                    path = relaxed
                    draw.offset = scratch.count * MemoryLayout<RibbonVertex>.stride
                    let before = scratch.count
                    RibbonBuilder.vertices(for: relaxed, taperStart: Float(mix(0.4, 1, e)), taperEnd: Float(mix(0.7, 1, e)),
                                           extend: Ink.extend, into: &scratch)
                    draw.count = scratch.count - before
                } else {
                    path = final
                    closedFlag = final.closed ? 1 : 0
                    if st.finalBuffer == nil {
                        var verts: [RibbonVertex] = []
                        RibbonBuilder.vertices(for: final, taperStart: 0.4, taperEnd: 0.4, extend: Ink.extend, into: &verts)
                        st.finalBuffer = verts.withUnsafeBytes {
                            device.makeBuffer(bytes: $0.baseAddress!, length: max($0.count, 32), options: .storageModeShared)
                        }
                        st.finalVertexCount = verts.count
                    }
                    draw.buffer = st.finalBuffer
                    draw.count = st.finalVertexCount
                }
            } else {
                let verts = st.liveRibbon(extend: Ink.extend)
                guard let live = st.live else { continue }
                path = live
                draw.offset = scratch.count * MemoryLayout<RibbonVertex>.stride
                scratch.append(contentsOf: verts)
                draw.count = verts.count
            }
            guard draw.count >= 4 else { continue }

            let length = path.length
            var alpha = 1.0, dissolve = 0.0, flashPos = 0.0, flashK = 0.0
            var pulsePos: Float = 0, pulseK = 0.0
            if full, let age, age >= 0, age < Ink.pulse, scene.exit == nil {
                pulsePos = pulsePosition(age: age, length: length)
                pulseK = smoothstep(0, 0.05, age) * (1 - smoothstep(0.8, 1, age / Ink.pulse))
            }
            if let e = exitE {
                switch (scene.exit, full) {
                case (.commit?, true):
                    flashPos = Double(length) * easeOutCubic(e / 0.4)
                    flashK = smoothstep(0, 0.04, e) * (1 - smoothstep(0.3, 0.5, e)) * 1.1
                case (.cancel?, true):
                    dissolve = smoothstep(0, 0.65, e)
                    alpha = 1 - smoothstep(0.35, 0.75, e)
                default:
                    break
                }
            }
            u.shape = SIMD4(Float(band), Float(core), Float(sigma), Float(halo))
            u.hue = SIMD4(huePhase(st, time: time, full: full), hueScale(st, path: st.final ?? path, time: time), length, closedFlag)
            u.pulse = SIMD4(pulsePos, Float(pulseK), 24, Float(alpha))
            u.fx = SIMD4(Float(dissolve), Float(flashPos), Float(flashK), st.seed)
            u.extra = SIMD4(Float(shade), 0, 0, 0)
            draw.uniforms = u
            draws.append(draw)
        }

        // Strokes taken back dissolve where they were.
        for ghost in ghosts {
            let g = clamp01((time - ghost.removedAt) / Ink.ghost)
            var u = StrokeUniforms()
            u.shape = SIMD4(2.2, 0.72, 6, 0.36)
            u.hue = SIMD4(huePhase(ghost.state, time: time, full: full), Ink.hueScale, ghost.path.length, ghost.path.closed ? 1 : 0)
            u.pulse = SIMD4(0, 0, 24, Float(1 - smoothstep(full ? 0.5 : 0, 1, g)))
            u.fx = SIMD4(full ? Float(smoothstep(0, 1, g)) : 0, 0, 0, ghost.state.seed)
            u.extra = SIMD4(0.34, 0, 0, 0)
            let offset = scratch.count * MemoryLayout<RibbonVertex>.stride
            scratch.append(contentsOf: ghost.vertices)
            draws.append(StrokeDraw(buffer: nil, offset: offset, count: ghost.vertices.count, uniforms: u,
                                    narrowHW: 2.2 * 1.15 * 1.3 + 1.5, glowHW: 6 * 1.45 * 3.6))
        }
        return draws
    }

    private func buildSprites(scene: LassoScene, time: Double, full: Bool) {
        // The pen: a white-hot point in a ring of ink, brighter while drawing.
        if let ptr = scene.pointer?.simd, scene.exit == nil {
            let hue: Float
            if let active = drawingStroke() {
                hue = huePhase(active, time: time, full: full) + (active.live?.length ?? 0) * Ink.hueScale
            } else {
                hue = full ? Float(time * 0.05) : 0.4
            }
            let color = LassoPalette.color(hue)
            let p = pen
            sprites.append(SpriteInstance(posSize: SIMD4(ptr.x, ptr.y, 10, 0), color: SIMD4(color, 1),
                                          params: SIMD4(1.6 + 0.9 * p, 0, 0, 0.95)))
            let sigma = 5 + 7 * p
            glowSprites.append(SpriteInstance(posSize: SIMD4(ptr.x, ptr.y, sigma * 3.6, 0), color: SIMD4(color, 0.25 + 0.55 * p),
                                              params: SIMD4(sigma, 0.22 + 0.16 * p, 0, 0)))
        }
        guard full else { return }
        for item in particles.items {
            let b = ParticleSystem.brightness(item)
            guard b > 0.01 else { continue }
            let quad = item.size * (item.rays > 0 ? 6.5 : 2.8)
            sprites.append(SpriteInstance(posSize: SIMD4(item.position.x, item.position.y, quad, 1), color: SIMD4(item.color, b),
                                          params: SIMD4(item.size, item.rays, item.rotation, 1)))
            glowSprites.append(SpriteInstance(posSize: SIMD4(item.position.x, item.position.y, item.size * 7, 0),
                                              color: SIMD4(item.color, 0.4 * b), params: SIMD4(item.size * 2.2, 0, 0, 0)))
        }
    }
}
