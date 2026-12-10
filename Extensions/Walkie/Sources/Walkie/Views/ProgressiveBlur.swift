import AppKit
import QuartzCore
import SwiftUI

/// A blur of the desktop behind the window that varies in strength across the
/// view: full over the middle, easing to nothing at the edges, so the effect
/// has no edge of its own and nothing shows through twice.
///
/// It's how Control Center draws its window backdrop on macOS 27, read from
/// its binary (`WindowBackdrop.swift`): one window-server-aware
/// `CABackdropLayer` whose `variableBlur` filter takes its strength from a map,
/// a black rounded rectangle softened by a 20 pt gaussian. That filter and
/// layer are private Core Animation classes, so this asks Core Animation for
/// what it has instead of trusting the macOS version, and builds the effect
/// from what's there:
///
/// - `variable`: Control Center's way, one backdrop layer with `variableBlur`.
/// - `stepped`: rings of `gaussianBlur` backdrop layers, each blurring a little
///   more, cross-faded along the same map, for a Core Animation without
///   `variableBlur`. Control Center's screen-sharing picker also stacks a
///   masked gaussian blur under its variable one.
/// - `faded`: public API only. An `NSVisualEffectView` faded out along the map,
///   the old look, if neither private class answers.
struct ProgressiveBlur: View {
    /// Blur radius in points where the map is full.
    var radius: CGFloat = 22
    /// How far in from each edge the blur takes to reach full strength.
    var feather: EdgeInsets
    /// Drawn over the blur along the same map: black dims, white frosts.
    var tint: Color = .clear
    /// Saturation multiplier over the blurred core (1 leaves colour untouched).
    var saturation: CGFloat = 1
    /// Brightness shift over the blurred core (negative dims without going grey).
    var brightness: CGFloat = 0
    /// Contrast multiplier over the blurred core (1 leaves contrast untouched).
    var contrast: CGFloat = 1
    /// How long the edges stay lightly blurred before the blur builds: higher
    /// is softer and saves the full blur for the middle.
    var falloff: CGFloat = 3
    /// Light or dark material for the `faded` renderer.
    var dark = true

    var body: some View {
        ZStack {
            if ProgressiveBlurView.renderer == .faded {
                FadedMaterial(dark: dark)
                    .mask {
                        GeometryReader { proxy in
                            Image(decorative: BlurMap(size: proxy.size, feather: insets, falloff: falloff).image(), scale: 1)
                                .resizable()
                        }
                    }
            }
            Layers(style: .init(radius: radius, feather: insets, tint: NSColor(tint),
                                saturation: saturation, brightness: brightness, contrast: contrast,
                                falloff: falloff))
        }
        .allowsHitTesting(false)
    }

    private var insets: ProgressiveBlurView.Insets {
        .init(top: feather.top, left: feather.leading, bottom: feather.bottom, right: feather.trailing)
    }

    private struct Layers: NSViewRepresentable {
        let style: ProgressiveBlurView.Style

        func makeNSView(context: Context) -> ProgressiveBlurView { ProgressiveBlurView() }
        func updateNSView(_ view: ProgressiveBlurView, context: Context) { view.style = style }
    }

    private struct FadedMaterial: NSViewRepresentable {
        let dark: Bool

        func makeNSView(context: Context) -> NSVisualEffectView {
            let view = NSVisualEffectView()
            view.material = .fullScreenUI
            view.blendingMode = .behindWindow
            view.state = .active
            updateNSView(view, context: context)
            return view
        }

        func updateNSView(_ view: NSVisualEffectView, context: Context) {
            let name: NSAppearance.Name = dark ? .darkAqua : .aqua
            if view.appearance?.name != name { view.appearance = NSAppearance(named: name) }
        }
    }
}

final class ProgressiveBlurView: NSView {
    struct Insets: Equatable {
        var top, left, bottom, right: CGFloat
    }

    struct Style: Equatable {
        var radius: CGFloat = 22
        var feather = Insets(top: 48, left: 48, bottom: 48, right: 48)
        var tint: NSColor = .clear
        var saturation: CGFloat = 1
        var brightness: CGFloat = 0
        var contrast: CGFloat = 1
        var falloff: CGFloat = 3
    }

    enum Renderer: String {
        case variable, stepped, faded
    }

    /// Picked once per process from what Core Animation offers. In a debug build,
    /// `WALKIE_BLUR=stepped` (or `faded`) forces a fallback to compare them.
    static let renderer: Renderer = {
        #if DEBUG
        if let forced = ProcessInfo.processInfo.environment["WALKIE_BLUR"].flatMap(Renderer.init) { return forced }
        #endif
        guard Backdrop.isAvailable, CAFilterBox.supports("gaussianBlur") else { return .faded }
        return CAFilterBox.supports("variableBlur") ? .variable : .stepped
    }()

    /// Gaussian rings in the stepped renderer: more is smoother and costs a pass each.
    private static let steps = 5

    var style = Style() {
        didSet { if style != oldValue { rebuild() } }
    }

    /// The backdrop layers, made once per style. A resize (every frame while the
    /// panel's height animates) only moves them and redraws their maps: a new
    /// backdrop layer makes the window server set up a fresh capture of the desktop.
    private var blurLayers: [CALayer] = []
    /// The blur filter's layer in the variable renderer, the rings in the stepped
    /// one, and the colour grading layer, each with the map it's masked by.
    private var variableLayer: CALayer?
    private var ringLayers: [CALayer] = []
    private var gradeLayer: CALayer?
    private let tintLayer = CALayer()
    private var builtSize: CGSize = .zero
    private var renderer: Renderer?
    private var reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    private var observer: NSObjectProtocol?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        observer = NotificationCenter.default.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: NSWorkspace.shared, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
                    self.rebuild()
                }
            }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        if bounds.size != builtSize { resize() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        rebuild()
    }

    // MARK: Building

    /// Makes the layers for the current style, then sizes them.
    private func rebuild() {
        guard let host = layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        blurLayers.forEach { $0.removeFromSuperlayer() }
        blurLayers = []
        variableLayer = nil
        ringLayers = []
        gradeLayer = nil
        let renderer: Renderer? = reduceTransparency ? nil : Self.renderer
        self.renderer = renderer

        // The faded renderer's blur is drawn by `ProgressiveBlur` in SwiftUI;
        // only the tint is drawn here.
        switch renderer {
        case .variable:
            let backdrop = Backdrop.make()
            variableLayer = backdrop
            blurLayers = [backdrop]
        case .stepped:
            // One shared capture of the desktop for every ring, so each blurs the
            // raw backdrop rather than the ring beneath it.
            let group = "walkie.progressive-blur.\(ObjectIdentifier(self).hashValue)"
            ringLayers = (1...Self.steps).map { step in
                let backdrop = Backdrop.make(group: group)
                backdrop.filters = [CAFilterBox.make("gaussianBlur", [
                    "inputRadius": style.radius * CGFloat(step) / CGFloat(Self.steps),
                    "inputNormalizeEdges": true
                ])].compactMap { $0 }
                backdrop.mask = CALayer()
                return backdrop
            }
            blurLayers = ringLayers
        case .faded, nil:
            break
        }
        // Colour grading (saturation, brightness, contrast) runs on its own
        // backdrop layer masked by the strength map, so it fades out cleanly
        // with the blur instead of leaving a seam at the sharp outer edge.
        if renderer == .variable || renderer == .stepped {
            let gradeFilters = [
                style.saturation != 1 ? CAFilterBox.make("colorSaturate", ["inputAmount": style.saturation]) : nil,
                style.contrast != 1 ? CAFilterBox.make("colorContrast", ["inputAmount": style.contrast]) : nil,
                style.brightness != 0 ? CAFilterBox.make("colorBrightness", ["inputAmount": style.brightness]) : nil
            ].compactMap { $0 }
            if !gradeFilters.isEmpty {
                let grade = Backdrop.make()
                grade.filters = gradeFilters
                grade.mask = CALayer()
                gradeLayer = grade
                blurLayers.append(grade)
            }
        }
        blurLayers.forEach { host.addSublayer($0) }

        // The tint sits over the blur along the same map. With Reduce
        // Transparency there is no blur, so it stands in, nearly solid.
        var tint = style.tint
        if renderer == nil {
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            tint = dark ? NSColor(white: 0.08, alpha: 0.9) : NSColor(white: 0.94, alpha: 0.9)
        }
        tintLayer.backgroundColor = tint.cgColor
        if tintLayer.mask == nil { tintLayer.mask = CALayer() }
        tintLayer.isHidden = tint.alphaComponent == 0
        // Last, so it stays over the rebuilt blur layers.
        tintLayer.removeFromSuperlayer()
        host.addSublayer(tintLayer)

        builtSize = .zero
        resize()
    }

    /// Fits the layers and their maps to the view's size, keeping the layers.
    private func resize() {
        let size = bounds.size
        builtSize = size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let empty = size.width < 1 || size.height < 1
        blurLayers.forEach { $0.isHidden = empty }
        guard !empty else {
            tintLayer.isHidden = true
            return
        }
        let map = BlurMap(size: size, feather: style.feather, falloff: style.falloff)
        let strengths = map.strengths()
        let maskImage = map.image(strengths)

        if let variableLayer {
            variableLayer.frame = bounds
            variableLayer.filters = [CAFilterBox.make("variableBlur", [
                "inputRadius": style.radius,
                "inputMaskImage": maskImage,
                "inputNormalizeEdges": true
            ])].compactMap { $0 }
        }
        for (index, ring) in ringLayers.enumerated() {
            ring.frame = bounds
            ring.mask?.frame = bounds
            ring.mask?.contents = map.image(strengths, band: index + 1, of: Self.steps)
        }
        if let gradeLayer {
            gradeLayer.frame = bounds
            gradeLayer.mask?.frame = bounds
            gradeLayer.mask?.contents = maskImage
        }
        tintLayer.frame = bounds
        tintLayer.mask?.frame = tintLayer.bounds
        tintLayer.mask?.contents = maskImage
        let tint = tintLayer.backgroundColor.flatMap { NSColor(cgColor: $0) }
        tintLayer.isHidden = (tint?.alphaComponent ?? 0) == 0
    }
}

// MARK: The map

/// How strongly each point is blurred: 1 over the core (the bounds less the
/// feather), falling to 0 at the bounds along `(1 - t²)³`. Past a corner of
/// the core the distance is measured as an ellipse, so the falloff rounds the
/// corners the way Control Center's blurred rounded rectangle does.
struct BlurMap {
    let size: CGSize
    let feather: ProgressiveBlurView.Insets
    var falloff: CGFloat = 3

    /// Points per pixel of the map. It only steers a blur, so a coarse map is
    /// plenty, and the filter interpolates it.
    private static let pointsPerPixel: CGFloat = 4

    func strength(x: CGFloat, y: CGFloat) -> CGFloat {
        let dx: CGFloat
        if x < feather.left { dx = (feather.left - x) / max(feather.left, 0.001) }
        else if x > size.width - feather.right { dx = (x - (size.width - feather.right)) / max(feather.right, 0.001) }
        else { dx = 0 }
        let dy: CGFloat
        if y < feather.top { dy = (feather.top - y) / max(feather.top, 0.001) }
        else if y > size.height - feather.bottom { dy = (y - (size.height - feather.bottom)) / max(feather.bottom, 0.001) }
        else { dy = 0 }
        let t = min(1, (dx * dx + dy * dy).squareRoot())
        // Gaussian-like bell with flat ends: spreads the small radii across the
        // full feather instead of dropping sharply in the middle.
        return pow(1 - t * t, falloff)
    }

    /// Every pixel's strength, row 0 at the top. Worked out from each column's
    /// and each row's distance into the feather, so only pixels in the feather
    /// cost a `pow`; the core is all 1.
    func strengths() -> Strengths {
        let width = max(2, Int((size.width / Self.pointsPerPixel).rounded(.up)) + 1)
        let height = max(2, Int((size.height / Self.pointsPerPixel).rounded(.up)) + 1)
        func across(_ position: CGFloat, _ length: CGFloat, _ near: CGFloat, _ far: CGFloat) -> CGFloat {
            if position < near { return (near - position) / max(near, 0.001) }
            if position > length - far { return (position - (length - far)) / max(far, 0.001) }
            return 0
        }
        let dx2 = (0..<width).map { column -> CGFloat in
            let d = across(CGFloat(column) / CGFloat(width - 1) * size.width, size.width, feather.left, feather.right)
            return d * d
        }
        let dy2 = (0..<height).map { row -> CGFloat in
            let d = across(CGFloat(row) / CGFloat(height - 1) * size.height, size.height, feather.top, feather.bottom)
            return d * d
        }
        var values = [CGFloat](repeating: 1, count: width * height)
        for row in 0..<height {
            let dy = dy2[row]
            for column in 0..<width {
                let t2 = dx2[column] + dy
                guard t2 > 0 else { continue }
                values[row * width + column] = t2 >= 1 ? 0 : pow(1 - t2, falloff)
            }
        }
        return Strengths(width: width, height: height, values: values)
    }

    struct Strengths {
        let width: Int
        let height: Int
        let values: [CGFloat]
    }

    /// The map as an image, row 0 at the top. White with the strength as alpha,
    /// premultiplied, so it reads the same whether a filter looks at alpha or
    /// at brightness. With `band`, the share of that stepped ring instead: 0
    /// below its step, rising to 1 across it.
    func image(band: Int? = nil, of steps: Int = 1) -> CGImage {
        image(strengths(), band: band, of: steps)
    }

    func image(_ strengths: Strengths, band: Int? = nil, of steps: Int = 1) -> CGImage {
        let width = strengths.width, height = strengths.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for index in 0..<(width * height) {
            var value = strengths.values[index]
            if let band {
                let t = min(1, max(0, value * CGFloat(steps) - CGFloat(band - 1)))
                value = t * t * (3 - 2 * t)
            }
            let byte = UInt8((value * 255).rounded())
            pixels[index * 4] = byte
            pixels[index * 4 + 1] = byte
            pixels[index * 4 + 2] = byte
            pixels[index * 4 + 3] = byte
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
    }
}

// MARK: Private Core Animation

/// `CABackdropLayer`: a layer that shows, and filters, what's behind it. With
/// `windowServerAware` that's the windows and desktop behind the window, which
/// is how `NSVisualEffectView` and Control Center blur behind themselves.
private enum Backdrop {
    static let layerClass = NSClassFromString("CABackdropLayer") as? CALayer.Type

    static var isAvailable: Bool {
        guard let layerClass else { return false }
        return layerClass.instancesRespond(to: NSSelectorFromString("setWindowServerAware:"))
    }

    static func make(group: String? = nil) -> CALayer {
        let layer = (layerClass ?? CALayer.self).init()
        layer.setValue(true, forKey: "windowServerAware")
        if let group, layer.responds(to: NSSelectorFromString("setGroupName:")) {
            layer.setValue(group, forKey: "groupName")
        }
        layer.allowsEdgeAntialiasing = false
        layer.allowsGroupOpacity = false
        return layer
    }
}

/// `CAFilter`, the filter class `CALayer.filters` takes on macOS.
enum CAFilterBox {
    private static let filterClass = NSClassFromString("CAFilter") as? NSObject.Type

    private static let types: Set<String> = {
        guard let filterClass, filterClass.responds(to: NSSelectorFromString("filterTypes")),
              let types = filterClass.perform(NSSelectorFromString("filterTypes"))?.takeUnretainedValue() as? [String]
        else { return [] }
        return Set(types)
    }()

    static func supports(_ type: String) -> Bool { types.contains(type) }

    static func make(_ type: String, _ values: [String: Any]) -> NSObject? {
        let selector = NSSelectorFromString("filterWithType:")
        guard supports(type), let filterClass, filterClass.responds(to: selector),
              let filter = filterClass.perform(selector, with: type)?.takeUnretainedValue() as? NSObject
        else { return nil }
        for (key, value) in values { filter.setValue(value, forKey: key) }
        return filter
    }
}
