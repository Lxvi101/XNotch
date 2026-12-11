import AppKit
import CoreGraphics
import CoreText
import Foundation
import LassoCore

/// Fake screenshots and hand-drawn-looking marks for the export tests.
enum Fixtures {
    // MARK: Marks

    /// A loose hand-drawn loop around `rect`: wobbly, overshooting its start a little.
    static func loop(around rect: CGRect, seed: UInt64 = 1, overshoot: CGFloat = 0.1) -> [CGPoint] {
        var rng = SeededRandom(seed: seed)
        let cx = rect.midX, cy = rect.midY
        let rx = rect.width / 2, ry = rect.height / 2
        let start = CGFloat.pi * (1.1 + rng.next() * 0.3)
        let steps = 90
        let sweep = 2 * CGFloat.pi * (1 + overshoot)
        var wobble: CGFloat = 0
        return (0...steps).map { i in
            let t = CGFloat(i) / CGFloat(steps)
            let angle = start + sweep * t
            wobble = wobble * 0.85 + (rng.next() - 0.5) * 0.04
            let grow = 1 + wobble + t * 0.04
            return CGPoint(x: cx + cos(angle) * rx * grow, y: cy + sin(angle) * ry * grow)
        }
    }

    /// A slightly wavy line from `a` to `b` (an underline or strike-through).
    static func line(from a: CGPoint, to b: CGPoint, seed: UInt64 = 2) -> [CGPoint] {
        var rng = SeededRandom(seed: seed)
        let steps = 40
        var drift: CGFloat = 0
        return (0...steps).map { i in
            let t = CGFloat(i) / CGFloat(steps)
            drift = drift * 0.8 + (rng.next() - 0.5) * 1.2
            return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t + drift)
        }
    }

    static func mark(_ number: Int, _ points: [CGPoint], note: String, display: DisplayID = 1) -> LassoMark {
        let closed = LassoGeometry.isClosedLoop(points)
        let stroke = LassoStroke(displayID: display, points: points, startedAt: Double(number), endedAt: Double(number) + 1, isClosed: closed)
        return LassoMark(number: number, stroke: stroke, note: note, noteState: note.isEmpty ? .empty : .done)
    }

    /// A shot whose one window fills the display, unless `windows` says otherwise.
    static func shot(_ image: CGImage, scale: CGFloat, display: DisplayID = 1, app: String? = "Safari",
                     title: String? = "Pricing · Acme", windows: [ShotWindow]? = nil) -> DisplayShot {
        let frame = CGRect(x: 0, y: 0, width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        let list = windows ?? [ShotWindow(windowID: 1, pid: 100, appName: app, bundleID: nil, title: title,
                                          frame: CGRect(origin: .zero, size: frame.size))]
        return DisplayShot(displayID: display, frame: frame, scale: scale, image: image, appName: app, windowTitle: title,
                           windows: list)
    }

    /// The desktop scene's windows, frontmost first (display-local points).
    static let browserWindow = ShotWindow(windowID: 11, pid: 200, appName: "Safari", bundleID: "com.apple.Safari",
                                          title: "Pricing · Acme", frame: CGRect(x: 60, y: 60, width: 1058.4, height: 687.4))
    static let editorWindow = ShotWindow(windowID: 12, pid: 300, appName: "Xcode", bundleID: "com.apple.dt.Xcode",
                                         title: "LassoController.swift", frame: CGRect(x: 760, y: 420, width: 720, height: 450))

    /// A 1512×982 pt desktop: wallpaper, an editor window behind a browser window.
    static func desktop(scale: CGFloat = 2) -> CGImage {
        let size = CGSize(width: 1512, height: 982)
        return draw(size: size, scale: scale) { d in
            let colors = [CGColor(srgbRed: 0.12, green: 0.2, blue: 0.42, alpha: 1), CGColor(srgbRed: 0.45, green: 0.25, blue: 0.5, alpha: 1)]
            let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: [0, 1])!
            d.ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            d.fill(CGRect(x: 0, y: 0, width: size.width, height: 26), CGColor(gray: 0.1, alpha: 0.6))
            d.text("Safari   File   Edit   View", at: CGPoint(x: 40, y: 5), size: 13, weight: .medium, color: CGColor(gray: 1, alpha: 1))
            for (window, zoom, body) in [(editorWindow, 0.5, darkAppBody(_:size:)), (browserWindow, 0.7, websiteBody(_:size:))] {
                let f = window.frame
                d.ctx.saveGState()
                d.ctx.setShadow(offset: CGSize(width: 0, height: 10), blur: 30, color: CGColor(gray: 0, alpha: 0.5))
                d.round(f, 10, CGColor(gray: 0.5, alpha: 1))
                d.ctx.restoreGState()
                d.ctx.saveGState()
                d.ctx.addPath(CGPath(roundedRect: f, cornerWidth: 10, cornerHeight: 10, transform: nil))
                d.ctx.clip()
                d.ctx.translateBy(x: f.minX, y: f.minY)
                let inner = CGSize(width: f.width / zoom, height: f.height / zoom)
                d.ctx.scaleBy(x: zoom, y: zoom)
                body(d, inner)
                d.ctx.restoreGState()
            }
        }
    }


    // MARK: Screenshots

    /// A plain-coloured image of the given pixel size.
    static func solid(width: Int, height: Int, gray: CGFloat = 0.9) -> CGImage {
        let ctx = context(width: width, height: height)
        ctx.setFillColor(CGColor(gray: gray, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    /// A white pricing web page in Safari, 1512×982 pt.
    static func website(scale: CGFloat = 2) -> CGImage {
        let size = CGSize(width: 1512, height: 982)
        return draw(size: size, scale: scale) { websiteBody($0, size: size) }
    }

    static func websiteBody(_ d: Drawer, size: CGSize) {
        do {
            d.fill(CGRect(origin: .zero, size: size), CGColor(gray: 1, alpha: 1))
            // Browser chrome.
            d.fill(CGRect(x: 0, y: 0, width: size.width, height: 52), CGColor(gray: 0.95, alpha: 1))
            d.fill(CGRect(x: 0, y: 52, width: size.width, height: 1), CGColor(gray: 0.82, alpha: 1))
            for (i, c) in [CGColor(srgbRed: 1, green: 0.37, blue: 0.34, alpha: 1), CGColor(srgbRed: 1, green: 0.74, blue: 0.18, alpha: 1),
                           CGColor(srgbRed: 0.16, green: 0.79, blue: 0.25, alpha: 1)].enumerated() {
                d.circle(CGPoint(x: 22 + CGFloat(i) * 20, y: 26), 6, c)
            }
            d.round(CGRect(x: 456, y: 13, width: 600, height: 27), 8, CGColor(gray: 0.89, alpha: 1))
            d.text("acme.com/pricing", at: CGPoint(x: 700, y: 19), size: 13, color: CGColor(gray: 0.3, alpha: 1))
            // Cookie banner.
            d.fill(CGRect(x: 0, y: 53, width: size.width, height: 40), CGColor(srgbRed: 1, green: 0.96, blue: 0.8, alpha: 1))
            d.text("We use cookies to improve your experience. Learn more", at: CGPoint(x: 40, y: 65), size: 13, color: CGColor(gray: 0.3, alpha: 1))
            d.round(CGRect(x: 1380, y: 61, width: 92, height: 24), 6, CGColor(gray: 0.15, alpha: 1))
            d.text("Accept", at: CGPoint(x: 1405, y: 66), size: 12, weight: .semibold, color: CGColor(gray: 1, alpha: 1))
            // Nav.
            d.text("Acme", at: CGPoint(x: 64, y: 118), size: 22, weight: .bold, color: CGColor(gray: 0.08, alpha: 1))
            for (i, item) in ["Product", "Customers", "Pricing", "Docs"].enumerated() {
                d.text(item, at: CGPoint(x: 520 + CGFloat(i) * 110, y: 122), size: 15, weight: .medium, color: CGColor(gray: 0.25, alpha: 1))
            }
            d.text("Sign in", at: CGPoint(x: 1300, y: 122), size: 15, weight: .medium, color: CGColor(gray: 0.25, alpha: 1))
            d.round(CGRect(x: 1374, y: 112, width: 100, height: 36), 8, CGColor(srgbRed: 0.1, green: 0.1, blue: 0.12, alpha: 1))
            d.text("Sign up", at: CGPoint(x: 1396, y: 121), size: 15, weight: .semibold, color: CGColor(gray: 1, alpha: 1))
            // Hero.
            d.text("Simple pricing for every team", at: CGPoint(x: 424, y: 210), size: 46, weight: .bold, color: CGColor(gray: 0.06, alpha: 1))
            d.text("Start free, upgrade when you grow. No credit card needed.", at: CGPoint(x: 545, y: 280), size: 18, color: CGColor(gray: 0.4, alpha: 1))
            // Cards.
            let plans = [("Starter", "$0", "For individuals"), ("Team", "$24", "For growing teams"), ("Enterprise", "Custom", "For large orgs")]
            for (i, plan) in plans.enumerated() {
                let x = 216 + CGFloat(i) * 368
                let card = CGRect(x: x, y: 360, width: 340, height: 440)
                d.round(card, 16, CGColor(gray: i == 1 ? 0.97 : 1, alpha: 1))
                d.strokeRound(card, 16, CGColor(gray: i == 1 ? 0.2 : 0.88, alpha: 1), width: i == 1 ? 2 : 1)
                d.text(plan.0, at: CGPoint(x: x + 32, y: 396), size: 20, weight: .semibold, color: CGColor(gray: 0.1, alpha: 1))
                d.text(plan.2, at: CGPoint(x: x + 32, y: 428), size: 14, color: CGColor(gray: 0.45, alpha: 1))
                d.text(plan.1, at: CGPoint(x: x + 32, y: 470), size: 44, weight: .bold, color: CGColor(gray: 0.06, alpha: 1))
                for j in 0..<5 {
                    d.text("✓  Feature number \(j + 1) included", at: CGPoint(x: x + 32, y: 560 + CGFloat(j) * 30), size: 14,
                           color: CGColor(gray: 0.3, alpha: 1))
                }
                let button = CGRect(x: x + 32, y: 724, width: 276, height: 44)
                d.round(button, 10, i == 1 ? CGColor(srgbRed: 0.1, green: 0.1, blue: 0.12, alpha: 1) : CGColor(gray: 0.93, alpha: 1))
                d.text("Get started", at: CGPoint(x: x + 130, y: 737), size: 15, weight: .semibold,
                       color: i == 1 ? CGColor(gray: 1, alpha: 1) : CGColor(gray: 0.1, alpha: 1))
            }
            d.text("Questions? Talk to sales →", at: CGPoint(x: 660, y: 860), size: 15, weight: .medium, color: CGColor(srgbRed: 0.2, green: 0.4, blue: 0.9, alpha: 1))
            d.fill(CGRect(x: 0, y: 920, width: size.width, height: 62), CGColor(gray: 0.97, alpha: 1))
            d.text("© 2026 Acme Inc.   Privacy   Terms", at: CGPoint(x: 64, y: 942), size: 13, color: CGColor(gray: 0.5, alpha: 1))
        }
    }

    /// A dark code editor, 1440×900 pt.
    static func darkApp(scale: CGFloat = 2) -> CGImage {
        let size = CGSize(width: 1440, height: 900)
        return draw(size: size, scale: scale) { darkAppBody($0, size: size) }
    }

    static func darkAppBody(_ d: Drawer, size: CGSize) {
        do {
            d.fill(CGRect(origin: .zero, size: size), CGColor(srgbRed: 0.11, green: 0.115, blue: 0.13, alpha: 1))
            d.fill(CGRect(x: 0, y: 0, width: size.width, height: 38), CGColor(srgbRed: 0.15, green: 0.155, blue: 0.17, alpha: 1))
            d.text("XNotch — LassoController.swift", at: CGPoint(x: 600, y: 11), size: 13, weight: .medium, color: CGColor(gray: 0.7, alpha: 1))
            d.fill(CGRect(x: 0, y: 38, width: 250, height: size.height - 38), CGColor(srgbRed: 0.135, green: 0.14, blue: 0.155, alpha: 1))
            let files = ["Package.swift", "Sources", "  LassoCore", "  LassoOutput", "    Composer.swift", "    History.swift",
                         "  LassoOverlay", "    LassoController.swift", "  LassoRender", "Tests", "README.md"]
            for (i, f) in files.enumerated() {
                if i == 7 { d.fill(CGRect(x: 8, y: 60 + CGFloat(i) * 26 - 4, width: 234, height: 24), CGColor(srgbRed: 0.2, green: 0.3, blue: 0.5, alpha: 1)) }
                d.text(f, at: CGPoint(x: 20, y: 60 + CGFloat(i) * 26), size: 13, color: CGColor(gray: 0.78, alpha: 1))
            }
            let palette = [CGColor(srgbRed: 0.98, green: 0.47, blue: 0.62, alpha: 1), CGColor(srgbRed: 0.6, green: 0.8, blue: 1, alpha: 1),
                           CGColor(srgbRed: 0.85, green: 0.85, blue: 0.85, alpha: 1), CGColor(srgbRed: 0.6, green: 0.9, blue: 0.6, alpha: 1),
                           CGColor(srgbRed: 1, green: 0.8, blue: 0.5, alpha: 1)]
            let code = ["import Foundation", "import LassoCore", "", "@MainActor", "public final class LassoController {",
                        "    public private(set) var isActive = false", "    private var marks: [LassoMark] = []",
                        "    private let settings: LassoSettings", "", "    public func hotKeyPressed() {",
                        "        guard !isActive else { return }", "        isActive = true", "        Task { await begin() }",
                        "    }", "", "    public func hotKeyReleased() {", "        finish()", "    }", "",
                        "    private func finish() {", "        let capture = LassoCapture(shots: shots, marks: marks)",
                        "        let export = try LassoComposer.export(capture, to: folder)", "        LassoPasteboard.copy(export)",
                        "    }", "}"]
            for (i, line) in code.enumerated() {
                let y = 62 + CGFloat(i) * 22
                d.text("\(i + 1)", at: CGPoint(x: 272, y: y), size: 13, color: CGColor(gray: 0.4, alpha: 1), mono: true)
                d.text(line, at: CGPoint(x: 316, y: y), size: 13, color: palette[(i * 7 + line.count) % palette.count], mono: true)
            }
            d.fill(CGRect(x: 250, y: 640, width: size.width - 250, height: 1), CGColor(gray: 0.25, alpha: 1))
            d.text("TERMINAL", at: CGPoint(x: 272, y: 656), size: 11, weight: .semibold, color: CGColor(gray: 0.6, alpha: 1))
            d.text("$ swift build -j 4 --target LassoOutput", at: CGPoint(x: 272, y: 684), size: 13, color: CGColor(gray: 0.85, alpha: 1), mono: true)
            d.text("Build complete! (2.42s)", at: CGPoint(x: 272, y: 706), size: 13, color: CGColor(srgbRed: 0.5, green: 0.9, blue: 0.5, alpha: 1), mono: true)
            d.fill(CGRect(x: 0, y: size.height - 24, width: size.width, height: 24), CGColor(srgbRed: 0.25, green: 0.35, blue: 0.75, alpha: 1))
            d.text("main  ✓  Swift 6.4  Ln 21, Col 9", at: CGPoint(x: 12, y: size.height - 19), size: 12, color: CGColor(gray: 1, alpha: 1))
        }
    }

    // MARK: Drawing helpers

    static func context(width: Int, height: Int) -> CGContext {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    }

    struct Drawer {
        let ctx: CGContext

        func fill(_ rect: CGRect, _ color: CGColor) {
            ctx.setFillColor(color)
            ctx.fill(rect)
        }

        func round(_ rect: CGRect, _ radius: CGFloat, _ color: CGColor) {
            ctx.setFillColor(color)
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.fillPath()
        }

        func strokeRound(_ rect: CGRect, _ radius: CGFloat, _ color: CGColor, width: CGFloat) {
            ctx.setStrokeColor(color)
            ctx.setLineWidth(width)
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.strokePath()
        }

        func circle(_ c: CGPoint, _ r: CGFloat, _ color: CGColor) {
            ctx.setFillColor(color)
            ctx.fillEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        }

        /// Top-left of the text's line box at `p`.
        func text(_ s: String, at p: CGPoint, size: CGFloat, weight: NSFont.Weight = .regular, color: CGColor, mono: Bool = false) {
            let font = (mono ? NSFont.monospacedSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)) as CTFont
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attributes))
            ctx.saveGState()
            ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            ctx.textPosition = CGPoint(x: p.x, y: p.y + CTFontGetAscent(font))
            CTLineDraw(line, ctx)
            ctx.restoreGState()
        }
    }

    static func draw(size: CGSize, scale: CGFloat, _ body: (Drawer) -> Void) -> CGImage {
        let ctx = context(width: Int(size.width * scale), height: Int(size.height * scale))
        ctx.translateBy(x: 0, y: size.height * scale)
        ctx.scaleBy(x: scale, y: -scale)
        body(Drawer(ctx: ctx))
        return ctx.makeImage()!
    }
}

/// Deterministic noise in 0..<1 so fixtures look the same on every run.
struct SeededRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed &* 0x9E3779B97F4A7C15 | 1 }

    mutating func next() -> CGFloat {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return CGFloat(state % 1_000_000) / 1_000_000
    }
}
