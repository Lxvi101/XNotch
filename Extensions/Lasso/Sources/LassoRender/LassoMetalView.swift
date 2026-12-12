import AppKit
import LassoCore
import Metal
import QuartzCore

/// Draws one display's frozen screenshot with Lasso's effects on top, at the
/// display's refresh rate while started. Mouse events pass through to the
/// overlay's input view above it (`hitTest` returns nil).
///
/// The layer takes the screenshot's colour space and its exact pixels, so
/// when the overlay appears only the intro effect changes what's on screen.
/// Without Metal it still shows the frozen screenshot, just without effects.
@MainActor
public final class LassoMetalView: NSView {
    public let clock: SessionClock
    /// Set on every change; read on the next frame.
    public var scene: LassoScene
    /// Frames drawn since `start()`, for diagnostics.
    public private(set) var framesDrawn = 0

    private let background: CGImage
    private let scale: CGFloat
    private var renderer: LassoRenderer?
    private var metalLayer: CAMetalLayer?
    private var displayLink: CADisplayLink?
    private var reduceMotion = false
    private var clearedAfterExit = false
    /// Frames handed to the GPU and not finished yet.
    private var framesInFlight = 0

    /// Compiles the shaders in the background; call when the extension activates.
    public static func warmUp() { LassoRenderer.warmUp() }

    /// `background` is the display's screenshot, `scene.size * scale` pixels.
    public init(frame: NSRect, background: CGImage, scale: CGFloat, clock: SessionClock, scene: LassoScene) {
        self.clock = clock
        self.scene = scene
        self.background = background
        self.scale = scale
        super.init(frame: frame)

        if let renderer = LassoRenderer(), renderer.setBackground(background) {
            self.renderer = renderer
            let layer = CAMetalLayer()
            layer.device = renderer.device
            layer.pixelFormat = LassoRenderer.pixelFormat
            layer.colorspace = renderer.colorSpace
            layer.framebufferOnly = true
            layer.isOpaque = false
            layer.maximumDrawableCount = 3
            layer.contentsScale = scale
            layer.drawableSize = CGSize(width: frame.width * scale, height: frame.height * scale)
            layer.backgroundColor = .clear
            metalLayer = layer
            self.layer = layer
        } else {
            // No Metal: the frozen screen alone, so a session still works.
            let layer = CALayer()
            layer.contents = background
            layer.contentsGravity = .resize
            layer.contentsScale = scale
            self.layer = layer
        }
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Starts drawing every frame. Draws the first frame right away so the
    /// overlay never shows empty.
    public func start() {
        guard metalLayer != nil, displayLink == nil else { return }
        if renderer?.hasBackground == false { _ = renderer?.setBackground(background) }
        metalLayer?.isHidden = false
        reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        clearedAfterExit = false
        framesDrawn = 0
        let link = displayLink(target: DisplayLinkTarget(self), selector: #selector(DisplayLinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        render()
    }

    /// Stops the display link and frees GPU memory. Never waits for the GPU:
    /// hide the window first. The layer drops its last frame.
    public func stop() {
        displayLink?.invalidate()
        displayLink = nil
        renderer?.releaseResources()
        if let metalLayer {
            // No new drawable (that may block on a stalled GPU): just stop showing the old one.
            metalLayer.isHidden = true
        } else {
            layer?.contents = nil
        }
    }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }
    public override var isOpaque: Bool { false }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        guard let layer = metalLayer else { return }
        let s = window?.backingScaleFactor ?? scale
        layer.contentsScale = s
        let size = CGSize(width: (bounds.width * s).rounded(), height: (bounds.height * s).rounded())
        if size.width > 0, size.height > 0, layer.drawableSize != size { layer.drawableSize = size }
    }

    fileprivate func render() {
        guard let renderer, let layer = metalLayer else { return }
        let time = clock.now()
        var scene = self.scene
        if scene.size.width <= 0 || scene.size.height <= 0 { scene.size = bounds.size }
        if reduceMotion { scene.effects = .subtle }
        let finished = renderer.isFinished(scene, at: time)
        if finished && clearedAfterExit { return }
        // A GPU that's behind: drop this frame rather than wait for a drawable
        // on the main thread (that wait can last a second).
        guard framesInFlight < 2 else { return }
        guard let drawable = layer.nextDrawable(), let cb = renderer.commandQueue.makeCommandBuffer() else { return }
        cb.label = "Lasso"
        renderer.encode(scene: scene, time: time, into: drawable.texture, commandBuffer: cb)
        cb.present(drawable)
        framesInFlight += 1
        cb.addCompletedHandler { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.framesInFlight -= 1 } }
        }
        cb.commit()
        clearedAfterExit = finished
        framesDrawn += 1
    }
}

/// Holds the view weakly, so a forgotten `stop()` can't keep the view (and its
/// screenshot) alive through the display link.
@MainActor
private final class DisplayLinkTarget: NSObject {
    weak var view: LassoMetalView?

    init(_ view: LassoMetalView) { self.view = view }

    @objc func tick(_ link: CADisplayLink) {
        guard let view else {
            link.invalidate()
            return
        }
        view.render()
    }
}
