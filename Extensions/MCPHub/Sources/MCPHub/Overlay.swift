import AppKit
import Aurora
import MetalKit
import ScreenCaptureKit
import SwiftUI

/// Median sRGB samples from the upload pill (frame 300) and success ring (486).
enum Rim {
    static let colors: [SIMD3<Float>] = [
        .init(231, 201, 210), .init(218, 204, 239), .init(189, 219, 247),
        .init(203, 243, 246), .init(245, 226, 202), .init(219, 244, 223)
    ].map { $0 / 255 }
    static let palette = AuroraGlow.Palette(base: colors[3], anchors: [colors[0], colors[1], colors[2], colors[4]])
}

private final class Visibility: ObservableObject {
    @Published var visible = true
}

private struct AuroraEdge: View {
    @ObservedObject var state: Visibility
    let animated: Bool
    let intro: Bool
    var body: some View {
        if animated {
            AuroraGlow(.standard)
                .palette(Rim.palette)
                .cornerRadius(14).borderWidth(4.5).glowSize(48)
                .introStyle(.thicknessGrow).introDuration(0.52)
                .introOnAppear(intro).burstsOnAppear(intro)
                .washSweepDuration(0.45).washPeak(0.07)
                .speed(0.14).isVisible(state.visible)
                .outroStyle(.dissolve).outroDuration(0.48)
                .ignoresSafeArea()
        } else {
            let gradient = AngularGradient(colors: Rim.colors.map {
                Color(red: Double($0.x), green: Double($0.y), blue: Double($0.z))
            }, center: .center)
            RoundedRectangle(cornerRadius: 14).strokeBorder(gradient, lineWidth: 3)
                .background(RoundedRectangle(cornerRadius: 14).strokeBorder(gradient, lineWidth: 12).blur(radius: 12))
        }
    }
}

@MainActor
final class Overlay {
    private var panels: [NSPanel] = []
    private var tasks: [Task<Void, Never>] = []
    private var observer: NSObjectProtocol?
    private var visibility = Visibility()
    private var animatedAurora = false
    private var retiring: [NSPanel] = []
    private var outro: Task<Void, Never>?

    func start(still: Bool, aurora: Bool, fixture: CGImage? = nil) {
        stop(immediate: true)
        let reduced = still || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !reduced && fixture == nil { Self.explainCapture() }
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.observer != nil else { return }
                self.clear()
                self.present(reduced: reduced, aurora: aurora, intro: false, fixture: nil)
            }
        }
        present(reduced: reduced, aurora: aurora, intro: !reduced, fixture: fixture)
    }

    private static func explainCapture() {
        let key = "MCPHub.ExplainedScreenCapture"
        guard !CGPreflightScreenCaptureAccess(), !UserDefaults.standard.bool(forKey: key) else { return }
        let alert = NSAlert()
        alert.messageText = "Refract the desktop during Lock-in?"
        alert.informativeText = "XNotch uses Screen Recording to take one still image per display when Lock-in starts. It stays in memory during the wave and is never saved or sent. Without access, you’ll see a glow instead."
        alert.addButton(withTitle: "Request Screen Recording")
        alert.addButton(withTitle: "Use Glow Only")
        UserDefaults.standard.set(true, forKey: key)
        if alert.runModal() == .alertFirstButtonReturn { _ = CGRequestScreenCaptureAccess() }
    }

    private func present(reduced: Bool, aurora: Bool, intro: Bool, fixture: CGImage?) {
        animatedAurora = aurora && !reduced
        visibility = Visibility()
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
            tasks.append(Task { [visibility] in
                let image = intro && fixture == nil ? await Self.snapshot(id) : fixture
                guard !Task.isCancelled else { return }
                let wave = intro ? Wave(frame: view.bounds, image: image) : nil
                if let wave { view.addSubview(wave) }
                defer {
                    wave?.isPaused = true
                    wave?.removeFromSuperview()
                }
                panel.orderFrontRegardless()
                if wave != nil {
                    // Inverse of the wave's ease-out radius at the first side or bottom edge.
                    let radius = min(frame.width / 2, frame.height) / hypot(frame.width / 2, frame.height)
                    let delay = 1.48 * (1 - pow(1 - radius / 1.14, 1 / 1.45))
                    try? await Task.sleep(for: .seconds(delay))
                }
                guard !Task.isCancelled else { return }
                if aurora {
                    let glow = NSHostingView(rootView: AuroraEdge(state: visibility, animated: !reduced, intro: intro))
                    glow.frame = view.bounds
                    view.addSubview(glow)
                } else {
                    Self.border(view, texture: Self.embers(), still: reduced)
                }
                if let wave {
                    while !Task.isCancelled && !wave.finished {
                        try? await Task.sleep(for: .milliseconds(16))
                    }
                }
            })
        }
    }

    private func clear() {
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        panels.forEach { $0.orderOut(nil); $0.contentView = nil }
        panels.removeAll()
    }

    func stop(immediate: Bool = false) {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        outro?.cancel()
        retiring.forEach { $0.orderOut(nil); $0.contentView = nil }
        retiring.removeAll()
        if animatedAurora && !immediate && !panels.isEmpty {
            visibility.visible = false
            retiring = panels
            panels = []
            let windows = retiring
            outro = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(520))
                windows.forEach { $0.orderOut(nil); $0.contentView = nil }
                if !Task.isCancelled { self?.retiring.removeAll() }
            }
        }
        clear()
    }

    private static func snapshot(_ id: CGDirectDisplayID?) async -> CGImage? {
        guard CGPreflightScreenCaptureAccess(), let id,
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first(where: { $0.displayID == id }) else { return nil }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = Int(CGDisplayCopyDisplayMode(id)?.pixelWidth ?? display.width)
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
    private let created = CACurrentMediaTime()
    var finished: Bool { CACurrentMediaTime() - (start ?? created) >= 1.5 }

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
        Rim.colors.withUnsafeBytes { bytes in
            encoder.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: 1)
        }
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
                          constant float3 *rim [[buffer(1)]], texture2d<float> desktop [[texture(0)]]) {
        float2 uv = pos.xy / s.xy, p = pos.xy - float2(s.x*.5,0);
        float extent = length(float2(s.x*.5,s.y));
        float r = length(p)/extent;
        float d = r - (1.-pow(max(0.,1.-s.z/1.48),1.45))*1.14;
        float fade = 1.-smoothstep(.88,1.48,s.z);
        constexpr sampler smp(filter::linear, address::clamp_to_edge);
        float2 dir = p/max(length(p),1.);
        float lens = exp(-580.*d*d);
        float wake = exp(-15.*abs(d+.052))*(1.-smoothstep(-.04,.04,d));
        float phase = fract(.58 + .41*dir.x + .21*sin(dir.y*8.+s.z*3.) + d*2.7)*5.;
        uint index = uint(phase);
        float3 tint = mix(rim[index],rim[(index+1)%5],smoothstep(0.,1.,fract(phase)));
        tint = mix(tint,rim[5],smoothstep(.56,1.22,s.z)*.85);
        float2 grid = pos.xy / 12.;
        float seed = randomCell(floor(grid));
        float2 center = .25+.5*float2(seed,randomCell(floor(grid)+7.));
        float spark = step(.93,seed)*(1.-smoothstep(.018,.138,length(fract(grid)-center)));
        float glow = .38*wake + .19*exp(-5000.*d*d) + spark*wake;
        float3 color = tint*glow;
        float alpha = min(1.,glow);
        if (s.w > 0) {
            float3 base = desktop.sample(smp,uv).rgb;
            if (lens > .001) {
                float2 offset = dir*extent/s.xy;
                float2 q = uv + offset * (.029*lens*cos(d*58.));
                float3 blur = 0;
                for (int i=-6; i<=6; i++) {
                    float2 a = q+offset*lens*.0016*float(i);
                    blur += float3(desktop.sample(smp,a+offset*lens*.0028).r,
                                   desktop.sample(smp,a).g,desktop.sample(smp,a-offset*lens*.0028).b);
                }
                base = mix(base,blur/13.,lens);
            }
            color += base*(1.-alpha);
            alpha = 1.;
        }
        return float4(color,alpha)*fade;
    }
    """
}
