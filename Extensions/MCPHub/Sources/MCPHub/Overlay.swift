import AppKit
import MetalKit
import ScreenCaptureKit

/// Only the first second needs a drawable. Afterwards the compositor moves four
/// narrow strips of precomputed noise, without a display link in the app.
@MainActor
final class Overlay {
    private var panels: [NSPanel] = []
    private var tasks: [Task<Void, Never>] = []
    private var observers: [NSObjectProtocol] = []

    func start(still: Bool) {
        stop()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                             object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.start(still: still) }
        })
        let reduced = still || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let texture = Self.embers()
        for screen in NSScreen.screens {
            let frame = screen.frame
            let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false, screen: nil)
            panel.setFrame(frame, display: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            panel.isReleasedWhenClosed = false
            panels.append(panel)
            guard let view = panel.contentView else { continue }
            view.wantsLayer = true
            let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            tasks.append(Task {
                let image = reduced ? nil : await Self.snapshot(id)
                guard !Task.isCancelled else { return }
                let wave = reduced ? nil : Wave(frame: view.bounds, image: image)
                if let wave { view.addSubview(wave) }
                panel.orderFrontRegardless()
                if wave != nil { try? await Task.sleep(for: .milliseconds(880)) }
                guard !Task.isCancelled else { return }
                Self.border(view, texture: texture, still: reduced)
                try? await Task.sleep(for: .milliseconds(400))
                wave?.isPaused = true
                wave?.removeFromSuperview()
            })
        }
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        panels.forEach { $0.orderOut(nil) }
        panels.removeAll()
    }

    private static func snapshot(_ id: CGDirectDisplayID?) async -> CGImage? {
        guard CGPreflightScreenCaptureAccess(), let id,
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first(where: { $0.displayID == id }) else { return nil }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = min(2560, display.width * 2)
        config.height = config.width * display.height / display.width
        config.showsCursor = false
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    static func embers() -> CGImage? {
        let w = 1024, h = 40
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let bytes = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        // Periodic value noise keeps the seam invisible as the strip slides.
        var rng: UInt32 = 947
        let values = (0..<w).map { _ -> Double in
            rng = 1664525 &* rng &+ 1013904223
            return Double(rng) / Double(UInt32.max)
        }
        func noise(_ x: Double, _ scale: Int) -> Double {
            let t = x / Double(scale)
            let i = Int(floor(t)), f = t - floor(t)
            let a = values[i & (w/scale - 1)], b = values[(i+1) & (w/scale - 1)]
            return a + (b-a)*f*f*(3-2*f)
        }
        for y in 0..<h {
            for x in 0..<w {
                let v = Double(y)/Double(h)
                let u = Double(x) + 10*v*sin(Double(x)*0.043 + 4*v)
                let n = 0.5*noise(u, 64) + 0.32*noise(u, 16) + 0.18*noise(u, 4)
                let heat = max(0, 1-v/(0.12+0.9*n*n))
                let alpha = (0.32*heat*heat + 0.25*exp(-v*30)) * (0.55+n*0.45)
                let i = 4*(y*w+x)
                bytes[i] = UInt8(255*alpha)
                bytes[i+1] = UInt8((45+125*heat*heat)*alpha)
                bytes[i+2] = UInt8(44*alpha)
                bytes[i+3] = bytes[i]
            }
        }
        return ctx.makeImage()
    }

    static func border(_ view: NSView, texture: CGImage?, still: Bool) {
        let w = view.bounds.width, h = view.bounds.height
        for (i, point) in [CGPoint(x:w/2,y:h), CGPoint(x:w,y:h/2),
                           CGPoint(x:w/2,y:0), CGPoint(x:0,y:h/2)].enumerated() {
            let length = i.isMultiple(of: 2) ? w : h
            let strip = CALayer()
            strip.bounds = CGRect(x: 0, y: 0, width: length, height: 40)
            strip.anchorPoint = CGPoint(x: 0.5, y: 1)
            strip.position = point
            strip.setAffineTransform(CGAffineTransform(rotationAngle: -CGFloat(i) * .pi / 2))
            strip.masksToBounds = true
            view.layer?.addSublayer(strip)
            for pass in 0..<(still ? 1 : 2) {
                let band = CALayer()
                band.frame = CGRect(x: -1024, y: 0, width: length+2048, height: 40)
                band.opacity = pass == 0 ? 0.85 : 0.42
                strip.addSublayer(band)
                for x in stride(from: 0, to: length+2048, by: 1024) {
                    let tile = CALayer()
                    tile.frame = CGRect(x: x, y: 0, width: 1024, height: 40)
                    tile.contents = texture
                    band.addSublayer(tile)
                }
                if !still {
                    let motion = CABasicAnimation(keyPath: "transform.translation.x")
                    motion.fromValue = 0
                    motion.toValue = pass == 0 ? 1024 : -1024
                    motion.duration = pass == 0 ? 29 : 17
                    motion.repeatCount = .infinity
                    band.add(motion, forKey: "drift")
                }
            }
        }
    }
}

final class Wave: MTKView, MTKViewDelegate {
    private var pipeline: MTLRenderPipelineState?
    private var commands: MTLCommandQueue?
    private var texture: MTLTexture?
    private var hasCapture = false
    private var start: CFTimeInterval?

    init?(frame: CGRect, image: CGImage?) {
        guard let gpu = MTLCreateSystemDefaultDevice() else { return nil }
        super.init(frame: frame, device: gpu)
        guard let library = try? gpu.makeLibrary(source: Self.shader, options: nil) else { return nil }
        let spec = MTLRenderPipelineDescriptor()
        spec.vertexFunction = library.makeFunction(name: "waveVertex")
        spec.fragmentFunction = library.makeFunction(name: "front")
        spec.colorAttachments[0].pixelFormat = colorPixelFormat
        pipeline = try? gpu.makeRenderPipelineState(descriptor: spec)
        commands = gpu.makeCommandQueue()
        if let image {
            texture = try? MTKTextureLoader(device: gpu).newTexture(cgImage: image, options: [.SRGB: false])
        }
        hasCapture = texture != nil
        if !hasCapture {
            texture = gpu.makeTexture(descriptor: .texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1,
                                                                      height: 1, mipmapped: false))
        }
        layer?.isOpaque = false
        clearColor = MTLClearColorMake(0, 0, 0, 0)
        preferredFramesPerSecond = 60
        delegate = self
    }

    required init(coder: NSCoder) { fatalError() }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let pipeline, let drawable = currentDrawable, let descriptor = currentRenderPassDescriptor,
              let command = commands?.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else { return }
        let now = CACurrentMediaTime()
        if start == nil { start = now }
        var params = SIMD4<Float>(Float(drawableSize.width), Float(drawableSize.height),
                                  Float(now - (start ?? now)), hasCapture ? 1 : 0)
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&params, length: 16, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        command.present(drawable)
        command.commit()
    }

    static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    vertex float4 waveVertex(uint i [[vertex_id]]) {
        return float4(i == 1 ? 3. : -1., i == 2 ? 3. : -1., 0, 1);
    }
    float randomCell(float2 p) { return fract(sin(dot(p,float2(41.31,289.1)))*43758.5); }
    fragment float4 front(float4 pos [[position]], constant float4 &s [[buffer(0)]],
                          texture2d<float> desktop [[texture(0)]]) {
        float2 uv = pos.xy / s.xy, p = pos.xy - float2(s.x*.5,0);
        float extent = length(float2(s.x*.5,s.y));
        float r = length(p)/extent;
        float d = r - (1.0-pow(max(0.,1.-s.z*.8),1.6))*1.15;
        if (d > .1 || d < -.55) return 0;
        float2 dir = p/max(length(p),1.);
        float lens = exp(-680.*d*d);
        float wake = exp(-16.*abs(d+.055)) * (1.-smoothstep(-.04,.04,d));
        float fade = 1.-smoothstep(.88,1.22,s.z);
        float3 tint = mix(float3(1,.27,.12),float3(1,.76,.35), .5+.5*sin(46.*d+dir.x*6.));
        float2 grid = pos.xy/13.;
        float seed = randomCell(floor(grid));
        float spark = step(.93,seed)*(1.-smoothstep(0.,.115,length(fract(grid)-.5)));
        float glow = .27*wake + .28*exp(-6000.*d*d) + spark*wake;
        float3 color = tint*glow;
        float alpha = min(1.,glow);
        if (s.w > 0 && lens > .001) {
            constexpr sampler smp(filter::linear, address::clamp_to_edge);
            float2 offset = dir*extent/s.xy;
            float2 q = uv + offset * (.026*lens*cos(d*58.));
            float3 blur = 0;
            for (int i=-4; i<=4; i++) {
                float2 a = q+offset*lens*.0018*float(i);
                blur += float3(desktop.sample(smp,a+offset*lens*.002).r,
                               desktop.sample(smp,a).g,desktop.sample(smp,a-offset*lens*.002).b);
            }
            color += blur*(lens/9.)*(1.-alpha);
            alpha += lens*(1.-alpha);
        }
        return float4(color,alpha)*fade;
    }
    """
}
