import AppKit
import Aurora
import MetalKit
import ScreenCaptureKit
import SwiftUI

/// Glow colours sampled from Jakub Antalik's distortion-waves reference video. Each value is the
/// median sRGB of the bright pixels between the 95th and 99th chroma percentile in one OKLCH hue
/// bin. The iridescent rim comes from the upload pill (4.0–6.2 s). The success green comes from
/// the card wave (7.9–9.3 s) at the 88th–92nd percentile, since higher ones pick up the check icon.
enum Rim {
    static let pink = rgb(235, 181, 211)
    static let violet = rgb(218, 182, 238)
    static let sky = rgb(89, 212, 253)
    static let mint = rgb(122, 218, 169)
    static let yellow = rgb(249, 221, 110)
    static let peach = rgb(238, 184, 153)
    static let success = rgb(159, 226, 162)

    /// The order the colours flow around the wavefront.
    static let iridescent = [pink, violet, sky, mint, yellow, peach]

    /// Moves a colour away from its luma. Partly transparent pastels turn white over light desktops
    /// and grey over dark ones, so the edge glow gains chroma on both, and more on dark.
    static func vivid(_ color: SIMD3<Float>, by amount: Float) -> SIMD3<Float> {
        let luma = simd_dot(color, SIMD3(0.2126, 0.7152, 0.0722))
        return simd_clamp(luma + (color - luma) * amount, .zero, .one)
    }

    static func palette(dark: Float) -> AuroraGlow.Palette {
        let amount = 1.4 + 0.2 * dark
        return AuroraGlow.Palette(base: vivid(violet, by: amount),
                                  anchors: [pink, sky, yellow, mint].map { vivid($0, by: amount) })
    }

    /// 1 over a dark desktop, 0 over a light one. The same ramp runs per pixel in the wave shader.
    static func darkness(_ luminance: Float) -> Float {
        let x = simd_clamp((luminance - 0.22) / 0.4, 0, 1)
        return 1 - x * x * (3 - 2 * x)
    }

    /// Mean luma of a capture. Without one, the system appearance is the best guess for the wallpaper.
    @MainActor static func luminance(_ image: CGImage?) -> Float {
        guard let image, let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            return NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0.15 : 0.75
        }
        var pixels = [UInt8](repeating: 0, count: 32 * 20 * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 32, height: 20, bitsPerComponent: 8,
                                          bytesPerRow: 128, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 20))
            return true
        }
        guard drawn else { return 0.5 }
        var sum: Float = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            sum += 0.2126 * Float(pixels[i]) + 0.7152 * Float(pixels[i + 1]) + 0.0722 * Float(pixels[i + 2])
        }
        return sum / Float(pixels.count / 4) / 255
    }

    private static func rgb(_ r: Float, _ g: Float, _ b: Float) -> SIMD3<Float> { SIMD3(r, g, b) / 255 }
}

/// Timing of the entry sequence in seconds from the first wave frame.
enum Entry {
    static let wave = 1.5
    static let intro: Float = 0.5
    static let hold = 1.3
    static let outro: Float = 0.8

    /// The wave front's radius as a fraction of the distance from the notch to a bottom corner.
    static func front(_ time: Double) -> Double { (1 - pow(max(0, 1 - time / 1.48), 1.45)) * 1.14 }

    /// The Aurora bursts in when the wave reaches the nearest side or bottom edge.
    static func burst(_ size: CGSize) -> Double {
        let radius = min(size.width / 2, size.height) / hypot(size.width / 2, size.height)
        return 1.48 * (1 - pow(1 - radius / 1.14, 1 / 1.45))
    }

    /// Narrow and portrait displays reach their edges early, so the dissolve never starts before 1.9 s.
    static func fade(_ size: CGSize) -> Double { max(burst(size) + hold, 1.9) }
    static func end(_ size: CGSize) -> Double { fade(size) + Double(outro) + 0.05 }

    static func glow(_ palette: AuroraGlow.Palette) -> AuroraGlow {
        AuroraGlow(.dramatic)
            .palette(palette)
            .cornerRadius(14).borderWidth(6).glowSize(72)
            .introStyle(.thicknessGrow).introDuration(intro)
            .direction(.topToBottom).washSweepDuration(0.35).washPulseWidth(0.5).washPeak(0.08)
            .speed(0.16)
            .outroStyle(.dissolve).outroDuration(outro)
    }
}

private final class Visibility: ObservableObject {
    @Published var visible = true
}

private struct EdgeBurst: View {
    @ObservedObject var state: Visibility
    let palette: AuroraGlow.Palette
    var body: some View {
        Entry.glow(palette).isVisible(state.visible).ignoresSafeArea()
    }
}

/// With Reduce Motion the edge glow only dissolves in and out.
private struct StillEdge: View {
    @ObservedObject var state: Visibility
    let dark: Float
    @State private var shown = false
    var body: some View {
        let colors = Rim.iridescent.map { Rim.vivid($0, by: 1.4 + 0.2 * dark) }.map {
            Color(.sRGB, red: Double($0.x), green: Double($0.y), blue: Double($0.z))
        }
        let gradient = AngularGradient(colors: colors + [colors[0]], center: .center)
        let visible = shown && state.visible
        RoundedRectangle(cornerRadius: 14).strokeBorder(gradient, lineWidth: 4)
            .background(RoundedRectangle(cornerRadius: 14).strokeBorder(gradient, lineWidth: 18).blur(radius: 16))
            .opacity(visible ? 1 : 0)
            .animation(.easeInOut(duration: visible ? 0.35 : Double(Entry.outro)), value: visible)
            .onAppear { shown = true }
            .ignoresSafeArea()
    }
}

/// Plays the Lock-in entry on every display: a shockwave from the notch, an Aurora edge burst
/// when it reaches the edges, then a dissolve. Each window is closed when its sequence ends,
/// so nothing renders while Lock-in stays active.
@MainActor
final class Overlay {
    private var panels: [NSPanel] = []
    private var tasks: [Task<Void, Never>] = []

    var isShowing: Bool { !panels.isEmpty }

    func play(fixture: CGImage? = nil, reduced: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) {
        stop()
        if !reduced && fixture == nil { Self.explainCapture() }
        for screen in NSScreen.screens {
            let panel = Self.panel(screen.frame)
            panels.append(panel)
            let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            tasks.append(Task { [weak self] in
                await Self.run(panel, display: id, reduced: reduced, fixture: fixture)
                self?.close(panel)
            })
        }
    }

    /// Closes every window at once. Ending Lock-in plays no effect.
    func stop() {
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        panels.forEach(Self.tearDown)
        panels.removeAll()
    }

    private func close(_ panel: NSPanel) {
        Self.tearDown(panel)
        panels.removeAll { $0 === panel }
        if panels.isEmpty { tasks.removeAll() }
    }

    private static func tearDown(_ panel: NSPanel) {
        for case let wave as Wave in panel.contentView?.subviews ?? [] { wave.isPaused = true }
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
    }

    private static func panel(_ frame: CGRect) -> NSPanel {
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
        panel.contentView?.wantsLayer = true
        return panel
    }

    private static func run(_ panel: NSPanel, display: CGDirectDisplayID?, reduced: Bool, fixture: CGImage?) async {
        guard let view = panel.contentView else { return }
        let size = view.bounds.size
        let state = Visibility()
        var image = fixture
        if image == nil && !reduced { image = await snapshot(display) }
        guard !Task.isCancelled else { return }
        let dark = Rim.darkness(Rim.luminance(image))
        let clock = ContinuousClock()

        if reduced {
            host(StillEdge(state: state, dark: dark), in: view)
            panel.orderFrontRegardless()
            let start = clock.now
            guard await wait(until: start + .seconds(Entry.fade(size)), clock) else { return }
            state.visible = false
            _ = await wait(until: start + .seconds(Entry.end(size)), clock)
            return
        }

        let wave = Wave(frame: view.bounds, image: image, dark: dark)
        if let wave { view.addSubview(wave) }
        panel.orderFrontRegardless()
        let start = clock.now
        guard await wait(until: start + .seconds(Entry.burst(size)), clock) else { return }
        host(EdgeBurst(state: state, palette: Rim.palette(dark: dark)), in: view)
        guard await wait(until: start + .seconds(Entry.wave), clock) else { return }
        wave?.isPaused = true
        wave?.removeFromSuperview()
        guard await wait(until: start + .seconds(Entry.fade(size)), clock) else { return }
        state.visible = false
        _ = await wait(until: start + .seconds(Entry.end(size)), clock)
    }

    private static func host(_ content: some View, in view: NSView) {
        let host = NSHostingView(rootView: content)
        host.frame = view.bounds
        host.autoresizingMask = [.width, .height]
        view.addSubview(host)
    }

    /// False when the sequence was cancelled.
    private static func wait(until deadline: ContinuousClock.Instant, _ clock: ContinuousClock) async -> Bool {
        do { try await clock.sleep(until: deadline) } catch { return false }
        return !Task.isCancelled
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
}

/// Draws one frame of the shockwave at a given time. The fixture renderer uses it offscreen.
final class WaveRenderer {
    let device: MTLDevice
    private let pipeline: MTLRenderPipelineState
    private let texture: MTLTexture
    private let hasCapture: Bool
    private var look: [SIMD4<Float>]

    init?(device: MTLDevice, image: CGImage?, dark: Float, pixelFormat: MTLPixelFormat) {
        guard let library = try? device.makeLibrary(source: Self.shader, options: nil) else { return nil }
        let spec = MTLRenderPipelineDescriptor()
        spec.vertexFunction = library.makeFunction(name: "waveVertex")
        spec.fragmentFunction = library.makeFunction(name: "front")
        spec.colorAttachments[0].pixelFormat = pixelFormat
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: spec) else { return nil }
        // Mipmaps let each blur tap read a pre-filtered level, so a wide blur needs few taps.
        let capture = image.flatMap {
            try? MTKTextureLoader(device: device).newTexture(cgImage: $0, options: [.SRGB: false, .generateMipmaps: true])
        }
        guard let texture = capture ?? device.makeTexture(descriptor: .texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)) else { return nil }
        self.device = device
        self.pipeline = pipeline
        self.texture = texture
        hasCapture = capture != nil
        look = Rim.iridescent.map { SIMD4($0, 0) } + [SIMD4(Rim.success, dark)]
    }

    func encode(_ command: MTLCommandBuffer, pass: MTLRenderPassDescriptor, size: CGSize, time: Double) {
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
        var params = SIMD4<Float>(Float(size.width), Float(size.height), Float(time), hasCapture ? 1 : 0)
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&params, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        look.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }

    static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Look { float4 rim[6]; float4 wake; };
    vertex float4 waveVertex(uint i [[vertex_id]]) {
        return float4(i == 1 ? 3. : -1., i == 2 ? 3. : -1., 0, 1);
    }
    float hash(float2 p) { return fract(sin(dot(p, float2(41.31, 289.1))) * 43758.5); }
    float luma(float3 c) { return dot(c, float3(.2126, .7152, .0722)); }
    float3 vivid(float3 c, float amount) { float l = luma(c); return clamp(l + (c - l) * amount, 0., 1.); }
    float4 over(float4 under, float3 color, float alpha) { return float4(color * alpha, alpha) + under * (1. - alpha); }
    fragment float4 front(float4 pos [[position]], constant float4 &s [[buffer(0)]],
                          constant Look &look [[buffer(1)]], texture2d<float> desktop [[texture(0)]]) {
        constexpr sampler smp(filter::linear, mip_filter::linear, address::clamp_to_edge);
        float2 p = pos.xy - float2(s.x * .5, 0);
        float extent = length(float2(s.x * .5, s.y));
        float t = s.z;
        float d = length(p) / extent - (1. - pow(max(0., 1. - t / 1.48), 1.45)) * 1.14;
        float fade = 1. - smoothstep(.88, 1.48, t);
        float2 dir = p / max(length(p), 1.);

        // The captured desktop as a pressure wave. The surface flexes as the wave launches. Content
        // bulges outward ahead of the front, is pulled in behind it and springs back, and a wide band
        // around the front goes soft and doubled, its colour channels split along the wave.
        float4 color = float4(0);
        if (s.w > 0) {
            float energy = smoothstep(0., .1, t) * (1. - .45 * t / 1.48);
            float flex = 1. + .008 * sin(t * 16.) * exp(-t * 5.5);
            float k = d / .035;
            float push = k * exp(.5 - .5 * k * k) + (d < 0. ? .5 * sin(d * 60.) * exp(d / .06) : 0.);
            float2 q = float2(s.x * .5, 0) + p / flex - dir * push * .02 * extent * energy;
            float soft = exp(-pow((d + .025) / .07, 2.)) * energy;
            float3 base;
            if (soft > .02) {
                float spread = .012 * extent * soft, split = .0045 * extent * soft;
                level lod(clamp(log2(max(spread * .5, 1.)), 0., 4.));
                float2 across = float2(-dir.y, dir.x) * spread * .6;
                float3 sum = 0;
                float total = 0;
                for (int i = -7; i <= 7; i++) {
                    float o = float(i) / 7.;
                    // Two lobes double the image; the smaller centre keeps it legible.
                    float w = exp(-pow((o - .55) / .3, 2.)) + .8 * exp(-pow((o + .55) / .3, 2.)) + .5 * exp(-pow(o / .25, 2.));
                    float2 a = q + dir * o * spread * 1.6 + across * ((i & 1) ? 1. : -1.);
                    sum += w * float3(desktop.sample(smp, (a + dir * split) / s.xy, lod).r,
                                      desktop.sample(smp, a / s.xy, lod).g,
                                      desktop.sample(smp, (a - dir * split) / s.xy, lod).b);
                    total += w;
                }
                base = sum / total;
            } else {
                base = desktop.sample(smp, q / s.xy, level(0)).rgb;
            }
            color = float4(base, 1);
        }
        float dark = s.w > 0 ? 1. - smoothstep(.22, .62, luma(color.rgb)) : look.wake.w;

        // Success green trailing the front and fading inward. Over dark desktops a faint pastel reads
        // as olive, so there the trail is shorter and more saturated.
        float wake = (.82 - .2 * dark) * (d < 0. ? exp(d / mix(.1, .05, dark)) : exp(-d / .014));
        color = over(color, vivid(look.wake.rgb, 1.35 + .65 * dark), wake);

        // Iridescent rim: the sampled colours flow around the ring and along it over time.
        float phase = fract(.5 + atan2(dir.x, dir.y) * .35 + t * .4 - d * 2.) * 6.;
        uint i0 = uint(phase) % 6;
        float3 rim = mix(look.rim[i0].rgb, look.rim[(i0 + 1) % 6].rgb, smoothstep(0., 1., fract(phase)));
        // Thin and partly additive, so the warped desktop shows through it.
        float edge = exp(-pow(d / .0075, 2.));
        float cover = mix(.75, .65, dark) * edge;
        color = float4(vivid(rim, 1. + .3 * dark) * cover * mix(1., 1.1, dark), cover) + color * (1. - cover);

        // Fine specks the front pushes outward, dark over light desktops and light over dark ones.
        float2 cell = (pos.xy - dir * 70. * t) / 10.;
        float seed = hash(floor(cell));
        float2 center = .25 + .5 * float2(fract(seed * 13.7), hash(floor(cell) + 7.));
        float grain = step(.972, seed) * (1. - smoothstep(.06, .14, length(fract(cell) - center)));
        float zone = smoothstep(-.2, -.04, d) * (1. - smoothstep(-.014, .002, d));
        color = over(color, mix(float3(.24, .27, .25), float3(.92, 1., .94), dark), .85 * grain * zone);
        return color * fade;
    }
    """
}

final class Wave: MTKView, MTKViewDelegate {
    private let renderer: WaveRenderer
    private let commands: MTLCommandQueue
    private var start: CFTimeInterval?

    init?(frame: CGRect, image: CGImage?, dark: Float) {
        guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue(),
              let renderer = WaveRenderer(device: gpu, image: image, dark: dark, pixelFormat: .bgra8Unorm) else { return nil }
        self.renderer = renderer
        commands = queue
        super.init(frame: frame, device: gpu)
        colorPixelFormat = .bgra8Unorm
        layer?.isOpaque = false
        clearColor = MTLClearColorMake(0, 0, 0, 0)
        preferredFramesPerSecond = 60
        autoresizingMask = [.width, .height]
        delegate = self
    }

    required init(coder: NSCoder) { fatalError() }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        let time = now - (start ?? now)
        if start == nil { start = now }
        guard time < Entry.wave else { isPaused = true; return }
        guard let drawable = currentDrawable, let pass = currentRenderPassDescriptor,
              let command = commands.makeCommandBuffer() else { return }
        renderer.encode(command, pass: pass, size: drawableSize, time: time)
        command.present(drawable)
        command.commit()
    }
}
