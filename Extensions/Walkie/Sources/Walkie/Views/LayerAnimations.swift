import AppKit
import QuartzCore
import SwiftUI

// The faces' moving decorations: ripples while someone talks to you, the ring
// that breathes while you talk live, the halo that follows your voice and the
// ring that fills as a note plays.
//
// They're Core Animation layers rather than SwiftUI animations. SwiftUI moves
// an animation in this process, redrawing the faces around it on every frame
// of the display; Core Animation moves these in the window server, so a live
// talk that ripples for minutes costs the app nothing while it does.

/// An NSView that only holds layers: it never takes a click, and lets its
/// layers reach past its edges (the ripples grow to nearly twice its size).
class LayerView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        if let layer { setUp(layer) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// SwiftUI sizes the view by setting its frame, which doesn't always ask for a
    /// layout pass: fit the layers right then.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitLayers()
    }

    override func layout() {
        super.layout()
        fitLayers()
    }

    private var fitted: CGSize?

    private func fitLayers() {
        guard bounds.size != fitted else { return }
        fitted = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutLayers(bounds)
        CATransaction.commit()
    }

    /// A layer taken out of a window loses its animations: start them again when it's back.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { windowDidAttach() }
    }

    func setUp(_ root: CALayer) {}
    func layoutLayers(_ bounds: CGRect) {}
    func windowDidAttach() {}

    /// Animates `keyPath` from where it shows now to `value`, and leaves it there.
    static func move(_ layer: CALayer, _ keyPath: String, to value: Any, with animation: CABasicAnimation) {
        animation.keyPath = keyPath
        animation.fromValue = layer.presentation()?.value(forKeyPath: keyPath) ?? layer.value(forKeyPath: keyPath)
        animation.toValue = value
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setValue(value, forKeyPath: keyPath)
        CATransaction.commit()
        layer.add(animation, forKey: keyPath)
    }

    /// SwiftUI's `.smooth(duration:)`: a critically damped spring.
    static func smooth(_ duration: CFTimeInterval) -> CABasicAnimation {
        let spring = CASpringAnimation(perceptualDuration: duration, bounce: 0)
        spring.duration = spring.settlingDuration
        return spring
    }
}

// MARK: Ripples

/// Rings that keep leaving a face while someone is talking to you.
struct TalkingRipples: NSViewRepresentable {
    let color: Color

    func makeNSView(context: Context) -> RippleView { RippleView() }

    func updateNSView(_ view: RippleView, context: Context) {
        view.color = NSColor(color)
    }
}

final class RippleView: LayerView {
    /// A ring takes this long to grow and fade; the three leave a third of it apart.
    private static let period: CFTimeInterval = 1.6
    private static let stagger: CFTimeInterval = 0.53
    private let rings = (0..<3).map { _ in CAShapeLayer() }

    var color: NSColor = .white {
        didSet { if color != oldValue { paint() } }
    }

    override func setUp(_ root: CALayer) {
        for ring in rings {
            ring.fillColor = nil
            ring.lineWidth = 1.5
            ring.opacity = 0.9
            root.addSublayer(ring)
        }
        paint()
    }

    override func layoutLayers(_ bounds: CGRect) {
        for ring in rings {
            ring.frame = bounds
            ring.path = CGPath(ellipseIn: bounds, transform: nil)
        }
    }

    override func windowDidAttach() {
        for (index, ring) in rings.enumerated() {
            let grow = CABasicAnimation(keyPath: "transform.scale")
            grow.fromValue = 1
            grow.toValue = 1.9
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.9
            fade.toValue = 0
            let group = CAAnimationGroup()
            group.animations = [grow, fade]
            group.duration = Self.period
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            group.repeatCount = .infinity
            group.isRemovedOnCompletion = false
            group.beginTime = ring.convertTime(CACurrentMediaTime(), from: nil) + Double(index) * Self.stagger
            ring.add(group, forKey: "ripple")
        }
    }

    private func paint() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let stroke = color.withAlphaComponent(color.alphaComponent * 0.7).cgColor
        for ring in rings { ring.strokeColor = stroke }
        CATransaction.commit()
    }
}

// MARK: Live ring

/// Around a face that hears you live: tightens in as you start, breathes
/// while you talk, and lets go when you stop.
struct LiveRing: View {
    static let color = Color(red: 1.0, green: 0.42, blue: 0.24)
    let active: Bool

    var body: some View {
        LiveRingLayer(active: active).padding(-2.5)
    }
}

private struct LiveRingLayer: NSViewRepresentable {
    let active: Bool

    func makeNSView(context: Context) -> LiveRingView { LiveRingView() }

    func updateNSView(_ view: LiveRingView, context: Context) {
        view.setActive(active)
    }
}

final class LiveRingView: LayerView {
    /// Fades and tightens in or out.
    private let holder = CALayer()
    /// Breathes while active.
    private let ring = CAShapeLayer()
    private var active = false

    override func setUp(_ root: CALayer) {
        ring.fillColor = nil
        ring.strokeColor = NSColor(LiveRing.color).cgColor
        ring.lineWidth = 2
        holder.addSublayer(ring)
        holder.opacity = 0
        holder.setValue(1.25, forKeyPath: "transform.scale")
        root.addSublayer(holder)
    }

    override func layoutLayers(_ bounds: CGRect) {
        holder.bounds = CGRect(origin: .zero, size: bounds.size)
        holder.position = CGPoint(x: bounds.midX, y: bounds.midY)
        ring.frame = holder.bounds
        // `strokeBorder`: the line sits inside the edge.
        ring.path = CGPath(ellipseIn: holder.bounds.insetBy(dx: 1, dy: 1), transform: nil)
    }

    override func windowDidAttach() {
        if active { breathe() }
    }

    func setActive(_ on: Bool) {
        guard on != active else { return }
        active = on
        Self.move(holder, "opacity", to: on ? 1 : 0, with: Self.smooth(0.3))
        Self.move(holder, "transform.scale", to: on ? 1 : 1.25, with: Self.smooth(0.3))
        if on {
            breathe()
        } else {
            ring.removeAnimation(forKey: "breathe")
            Self.move(ring, "transform.scale", to: 1, with: Self.smooth(0.3))
        }
    }

    private func breathe() {
        let breath = CABasicAnimation(keyPath: "transform.scale")
        breath.fromValue = 1
        breath.toValue = 1.08
        breath.duration = 0.7
        breath.autoreverses = true
        breath.repeatCount = .infinity
        breath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        breath.isRemovedOnCompletion = false
        ring.add(breath, forKey: "breathe")
    }
}

// MARK: Recording halo

/// The glow behind a held face, swelling with your voice.
///
/// It follows the recorder itself rather than through SwiftUI: the voice
/// changes ~47 times a second, and each change goes straight to its layer
/// without SwiftUI looking at the faces at all.
struct HaloLayer: NSViewRepresentable {
    let recorder: VoiceRecorder
    let color: NSColor

    func makeNSView(context: Context) -> HaloView {
        let view = HaloView()
        view.follow(recorder)
        return view
    }

    func updateNSView(_ view: HaloView, context: Context) {
        view.update(color: color)
    }
}

final class HaloView: LayerView {
    /// Holds the blur, so its radius stays put while the circle inside it scales.
    private let blurred = CALayer()
    private let circle = CAShapeLayer()
    private var level: CGFloat?
    private var color: NSColor?
    private var watch: Watch<CGFloat>?

    /// The loudest of the last few levels, 0…1.
    func follow(_ recorder: VoiceRecorder) {
        watch = Watch({ [weak recorder] in CGFloat(recorder?.levels.suffix(3).max() ?? 0) }) { [weak self] level in
            self?.update(level: level)
        }
    }

    override func setUp(_ root: CALayer) {
        blurred.masksToBounds = false
        if let blur = CAFilterBox.make("gaussianBlur", ["inputRadius": 4, "inputNormalizeEdges": false]) {
            blurred.filters = [blur]
        }
        blurred.addSublayer(circle)
        root.addSublayer(blurred)
    }

    override func layoutLayers(_ bounds: CGRect) {
        blurred.frame = bounds
        circle.bounds = CGRect(origin: .zero, size: bounds.size)
        circle.position = CGPoint(x: bounds.midX, y: bounds.midY)
        circle.path = CGPath(ellipseIn: circle.bounds, transform: nil)
    }

    private func update(level: CGFloat) {
        let scale = 1.15 + level * 0.55
        if self.level == nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            circle.setValue(scale, forKeyPath: "transform.scale")
            CATransaction.commit()
        } else if level != self.level {
            Self.move(circle, "transform.scale", to: scale, with: Self.smooth(0.2))
        }
        self.level = level
    }

    func update(color: NSColor) {
        if color != self.color {
            if self.color == nil {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                circle.fillColor = color.cgColor
                CATransaction.commit()
            } else {
                let fade = CABasicAnimation()
                fade.duration = 0.25
                fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                Self.move(circle, "fillColor", to: color.cgColor, with: fade)
            }
            self.color = color
        }
    }
}

// MARK: Recording dot

struct RecordingDotLayer: NSViewRepresentable {
    let color: NSColor
    let dim: Double
    let fades: Bool

    func makeNSView(context: Context) -> RecordingDotView { RecordingDotView() }

    func updateNSView(_ view: RecordingDotView, context: Context) {
        view.configure(color: color, dim: dim, fades: fades)
    }
}

final class RecordingDotView: LayerView {
    private let dot = CAShapeLayer()
    private var color: NSColor?
    private var blink: (dim: Double, fades: Bool)?

    override func setUp(_ root: CALayer) {
        root.addSublayer(dot)
    }

    override func layoutLayers(_ bounds: CGRect) {
        dot.frame = bounds
        dot.path = CGPath(ellipseIn: bounds, transform: nil)
    }

    override func windowDidAttach() {
        startBlinking()
    }

    func configure(color: NSColor, dim: Double, fades: Bool) {
        if color != self.color {
            if self.color == nil {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                dot.fillColor = color.cgColor
                CATransaction.commit()
            } else {
                let fade = CABasicAnimation()
                fade.duration = 0.25
                fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                Self.move(dot, "fillColor", to: color.cgColor, with: fade)
            }
            self.color = color
        }
        if blink?.dim != dim || blink?.fades != fades {
            blink = (dim, fades)
            if window != nil { startBlinking() }
        }
    }

    /// Lit for the first half second, then a second-long cycle: down to `dim`
    /// and back, each change on the half second.
    private func startBlinking() {
        guard let blink else { return }
        let cycle = CAKeyframeAnimation(keyPath: "opacity")
        cycle.duration = 1
        cycle.repeatCount = .infinity
        cycle.isRemovedOnCompletion = false
        if blink.fades {
            cycle.values = [1, blink.dim, blink.dim, 1, 1]
            cycle.keyTimes = [0, 0.4, 0.5, 0.9, 1]
            let ease = CAMediaTimingFunction(name: .easeInEaseOut), hold = CAMediaTimingFunction(name: .linear)
            cycle.timingFunctions = [ease, hold, ease, hold]
        } else {
            cycle.values = [blink.dim, 1]
            cycle.keyTimes = [0, 0.5, 1]
            cycle.calculationMode = .discrete
        }
        cycle.beginTime = dot.convertTime(CACurrentMediaTime(), from: nil) + 0.5
        dot.add(cycle, forKey: "blink")
    }
}

// MARK: Playback ring

/// A ring that fills as a voice note plays. It follows the player's progress
/// itself (30 ticks a second) and Core Animation fills it between ticks, so
/// SwiftUI redraws nothing while a note plays.
struct PlaybackRing: NSViewRepresentable {
    let player: VoicePlayer

    func makeNSView(context: Context) -> PlaybackRingView {
        let view = PlaybackRingView()
        view.follow(player)
        return view
    }

    func updateNSView(_ view: PlaybackRingView, context: Context) {}
}

final class PlaybackRingView: LayerView {
    private let ring = CAShapeLayer()
    private var progress: Double?
    private var watch: Watch<Double>?

    func follow(_ player: VoicePlayer) {
        watch = Watch({ [weak player] in player?.progress ?? 0 }) { [weak self] progress in self?.update(progress) }
    }

    override func setUp(_ root: CALayer) {
        ring.fillColor = nil
        ring.strokeColor = NSColor.white.cgColor
        ring.lineWidth = 2.5
        ring.lineCap = .round
        ring.strokeEnd = 0.001
        root.addSublayer(ring)
    }

    override func layoutLayers(_ bounds: CGRect) {
        ring.frame = bounds
        // From the top, clockwise on screen (the view is flipped).
        var turn = CGAffineTransform(translationX: bounds.midX, y: bounds.midY).rotated(by: -.pi / 2)
            .translatedBy(x: -bounds.midX, y: -bounds.midY)
        ring.path = CGPath(ellipseIn: bounds, transform: &turn)
    }

    func update(_ progress: Double) {
        let end = max(0.001, min(1, progress.isFinite ? progress : 0))
        defer { self.progress = progress }
        guard let previous = self.progress, end > previous else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ring.removeAnimation(forKey: "strokeEnd")
            ring.strokeEnd = end
            CATransaction.commit()
            return
        }
        // The player ticks 30 times a second: glide to each tick, as SwiftUI's linear animation did.
        let glide = CABasicAnimation()
        glide.duration = 1.0 / 30
        glide.timingFunction = CAMediaTimingFunction(name: .linear)
        Self.move(ring, "strokeEnd", to: end, with: glide)
    }
}
