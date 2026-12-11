import AppKit
import Observation
import QuartzCore
import SwiftUI

// The chrome's moving bits: the sheen that sweeps a note while it listens or
// is being written down, and the bars that follow the voice. They are Core
// Animation layers, not SwiftUI animations, so the window server moves them
// and the overlay's SwiftUI views stay still while someone talks for minutes
// (Kit/README "Staying light").

/// An NSView that only holds layers and never takes a click.
class ChromeLayerView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        if let layer { setUp(layer) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutLayers(bounds)
        CATransaction.commit()
        if window != nil { restart() }
    }

    /// A layer taken out of a window loses its animations.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { restart() }
    }

    func setUp(_ root: CALayer) {}
    func layoutLayers(_ bounds: CGRect) {}
    func restart() {}
}

// MARK: Sheen

/// A soft band of light that sweeps across a note bubble now and then.
struct Sheen: NSViewRepresentable {
    /// Seconds per sweep; faster reads as busier.
    var period: Double
    var intensity: CGFloat

    func makeNSView(context: Context) -> SheenView { SheenView() }

    func updateNSView(_ view: SheenView, context: Context) {
        view.configure(period: period, intensity: intensity)
    }
}

final class SheenView: ChromeLayerView {
    private let band = CAGradientLayer()
    private var period: Double = 2.4
    private var intensity: CGFloat = 0.2

    override func setUp(_ root: CALayer) {
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        root.addSublayer(band)
        paint()
    }

    func configure(period: Double, intensity: CGFloat) {
        guard period != self.period || intensity != self.intensity else { return }
        self.period = period
        self.intensity = intensity
        paint()
        restart()
    }

    private func paint() {
        let white = NSColor.white
        band.colors = [white.withAlphaComponent(0).cgColor, white.withAlphaComponent(intensity * 0.45).cgColor,
                       white.withAlphaComponent(intensity).cgColor, white.withAlphaComponent(intensity * 0.45).cgColor,
                       white.withAlphaComponent(0).cgColor]
        band.locations = [0, 0.3, 0.5, 0.7, 1]
    }

    override func layoutLayers(_ bounds: CGRect) {
        let width = max(80, bounds.width * 0.45)
        band.bounds = CGRect(x: 0, y: 0, width: width, height: bounds.height * 3)
        band.position = CGPoint(x: -width, y: bounds.midY)
        band.setAffineTransform(CGAffineTransform(rotationAngle: .pi / 9))
    }

    override func restart() {
        band.removeAllAnimations()
        guard bounds.width > 0 else { return }
        let width = band.bounds.width
        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.fromValue = -width
        sweep.toValue = bounds.width + width
        sweep.duration = period * 0.62
        sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        let group = CAAnimationGroup()
        group.animations = [sweep]
        group.duration = period
        group.repeatCount = .infinity
        group.isRemovedOnCompletion = false
        group.beginTime = band.convertTime(CACurrentMediaTime(), from: nil) + 0.15
        band.add(group, forKey: "sweep")
    }
}

// MARK: Level bars

/// Four little bars that follow the voice, like dictation's.
struct LevelBars: NSViewRepresentable {
    let meter: LevelMeter
    var active: Bool
    var color: Color = .white

    func makeNSView(context: Context) -> LevelBarsView { LevelBarsView(frame: CGRect(x: 0, y: 0, width: 17, height: 14)) }

    func updateNSView(_ view: LevelBarsView, context: Context) {
        view.color = NSColor(color)
        view.active = active
        view.meter = meter
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LevelBarsView, context: Context) -> CGSize? {
        CGSize(width: 17, height: 14)
    }
}

final class LevelBarsView: ChromeLayerView {
    private static let barWidth: CGFloat = 2.5
    private static let gap: CGFloat = 2.3
    private static let shape: [CGFloat] = [0.55, 1, 0.78, 0.62]
    private var bars: [CALayer] = []
    private var phase: Double = 0

    var color: NSColor = .white {
        didSet { if color != oldValue { bars.forEach { $0.backgroundColor = color.cgColor } } }
    }

    var active = false {
        didSet { if active != oldValue { update() } }
    }

    /// Watched with Observation, re-armed after every change: the level reaches
    /// these layers without touching SwiftUI.
    var meter: LevelMeter? {
        didSet { if meter !== oldValue { observe() } }
    }

    override func setUp(_ root: CALayer) {
        root.masksToBounds = false
        bars = Self.shape.map { _ in
            let bar = CALayer()
            bar.backgroundColor = color.cgColor
            bar.cornerRadius = Self.barWidth / 2
            root.addSublayer(bar)
            return bar
        }
    }

    override func layoutLayers(_ bounds: CGRect) { update(animated: false) }

    private func observe() {
        guard let meter else { return }
        withObservationTracking {
            _ = meter.level
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.update()
                self.observe()
            }
        }
        update()
    }

    private func update(animated: Bool = true) {
        let level = active ? CGFloat(min(max(meter?.level ?? 0, 0), 1)) : 0
        phase += 0.9
        let height = bounds.height
        let minHeight: CGFloat = Self.barWidth
        let totalWidth = CGFloat(bars.count) * Self.barWidth + CGFloat(bars.count - 1) * Self.gap
        var x = (bounds.width - totalWidth) / 2
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? 0.09 : 0)
        CATransaction.setDisableActions(!animated)
        for (index, bar) in bars.enumerated() {
            // A little independent wobble per bar, so a steady voice still looks alive.
            let wobble = 0.82 + 0.18 * CGFloat(sin(phase + Double(index) * 1.7))
            let h = max(minHeight, min(height, minHeight + (height - minHeight) * level * Self.shape[index] * wobble * 1.6))
            bar.frame = CGRect(x: x, y: (height - h) / 2, width: Self.barWidth, height: h)
            bar.opacity = active ? 1 : 0.55
            x += Self.barWidth + Self.gap
        }
        CATransaction.commit()
    }
}
