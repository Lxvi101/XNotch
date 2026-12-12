import AppKit
import CoreGraphics
import CoreText
import Foundation
import LassoCore
@testable import LassoOverlay
import LassoOutput
@preconcurrency import LassoRender
import Metal
import SwiftUI

// A scripted Lasso session rendered to an MP4, frame by frame: the real Metal
// effects and the real SwiftUI chrome (badges, note bubbles, hint pill), driven
// as the controller would drive them. For showing it in action without a screen.
//
//   swift run -j 4 LassoPreview --video [--out DIR]     (debug build: uses @testable)

private final class Flipped: NSView {
    override var isFlipped: Bool { true }
}

/// One spoken note: the words arrive one by one while the user talks.
private struct Speech {
    var mark: Int          // 1-based
    var from: Double
    var to: Double
    var text: String
    var element: UIElementInfo

    func live(at t: Double) -> String {
        let words = text.split(separator: " ")
        let u = min(max((t - from) / (to - from), 0), 1)
        return words.prefix(Int((Double(words.count) * u).rounded(.up))).joined(separator: " ")
    }
}

@MainActor
func renderVideo() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let canvas = CGSize(width: 1512, height: 982)
    let bg = Backgrounds.website(size: canvas, scale: 2)
    let fps = 60.0
    let preRoll = 0.7                  // the page alone, before the key goes down
    let release = 7.9                  // scene time the key is let go
    let copiedAt = 8.7
    let exitAt = 9.4
    let resultAt = exitAt + LassoTiming.exitDuration + 0.25
    let end = resultAt + 4.6
    let outW = 1920, outH = 1248

    let strokes = [
        Strokes.loop(around: bg.targets["primary"]!, start: 0.9, duration: 1.2, margin: 22, seed: 3),
        Strokes.underline(below: bg.targets["heading"]!, start: 3.2, duration: 0.6, inset: 70, seed: 4),
        Strokes.loop(around: bg.targets["card2.image"]!, start: 5.2, duration: 1.1, margin: 16, seed: 5)
    ]
    let speeches = [
        Speech(mark: 1, from: 1.0, to: 2.9, text: "Make this button our brand purple and a bit bigger.",
               element: UIElementInfo(role: "AXButton", label: "Start free trial", domID: "cta-trial", domClasses: ["btn", "btn-primary"], frame: bg.targets["primary"]!)),
        Speech(mark: 2, from: 3.3, to: 4.9, text: "Shorter headline, maybe just “Ship faster”.",
               element: UIElementInfo(role: "AXHeading", label: "Ship your best work, faster.", domClasses: ["hero-title"], frame: bg.targets["heading"]!)),
        Speech(mark: 3, from: 5.3, to: 7.5, text: "Swap this placeholder for a real dashboard screenshot.",
               element: UIElementInfo(role: "AXImage", label: "Insights preview", domClasses: ["feature-card__image"], frame: bg.targets["card2.image"]!))
    ]
    var timeline = Timeline(size: canvas, strokes: strokes, listening: (0.25, release, 0.75))
    timeline.exit = (.commit, exitAt)

    // MARK: Chrome, offscreen

    let model = OverlayModel(micAvailable: true, shortcutText: "⌃⌥A")
    model.phase = .holding
    let meter = LevelMeter()
    let window = NSWindow(contentRect: CGRect(origin: .zero, size: canvas), styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .darkAqua)
    window.isOpaque = false
    window.backgroundColor = .clear
    let container = Flipped(frame: CGRect(origin: .zero, size: canvas))
    let display = ChromeDisplay(id: 1, size: canvas, notchPoint: CGPoint(x: canvas.width / 2, y: 0), isHome: true)
    let host = NSHostingView(rootView: ChromeView(model: model, meter: meter, display: display, hit: HitRegion())
        .environment(\.chromeSnapshot, true)
        .transaction { $0.animation = nil })
    host.frame = container.bounds
    host.sizingOptions = []
    container.addSubview(host)
    window.contentView = container

    var items: [MarkItem?] = Array(repeating: nil, count: strokes.count)

    func updateModel(_ t: Double) {
        model.isListening = t >= 0.25 && t < release
        let speaking = speeches.first { t >= $0.from && t < $0.to + 0.25 }
        meter.level = speaking != nil && model.isListening ? Float(0.55 + 0.3 * sin(t * 9) * sin(t * 3.3 + 1)) : 0.05
        for (i, s) in strokes.enumerated() where t >= s.start {
            let count = s.times.firstIndex { $0 > t } ?? s.times.count
            let pts = Array(s.points.prefix(max(count, 2)))
            let ended = t >= s.end
            if items[i] == nil {
                let stroke = LassoStroke(id: s.id, displayID: 1, points: pts, startedAt: s.start)
                let mark = MarkItem(number: i + 1, stroke: stroke,
                                    bubble: BubblePlacement(anchor: CGPoint(x: pts[0].x + 26, y: pts[0].y + 20), side: .leading))
                items[i] = mark
                model.marks.append(mark)
            }
            let mark = items[i]!
            mark.stroke.points = pts
            if !ended {
                let p = pts.last!
                let anchor = CGPoint(x: p.x + 26, y: p.y + 20)
                if mark.bubble.anchor != anchor { mark.bubble = BubblePlacement(anchor: anchor, side: .leading) }
            } else if mark.isDrawing {
                mark.stroke.endedAt = s.end
                mark.stroke.isClosed = LassoGeometry.isClosedLoop(pts)
                let smooth = LassoGeometry.smooth(pts, closed: mark.stroke.isClosed)
                mark.badge = LassoGeometry.badgeAnchor(for: smooth, in: canvas)
                mark.bubble = LassoController.placeBubble(around: smooth, in: canvas,
                                                          avoiding: LassoController.obstacles(among: model.marks, on: 1, excluding: mark.id))
                mark.isDrawing = false
                // As the overlay does: earlier notes step off the new mark.
                LassoController.reflowBubbles(model.marks, on: 1, in: canvas)
            }
        }
        for sp in speeches where t >= sp.from {
            guard let mark = items[sp.mark - 1] else { continue }
            if t >= sp.from + 1.0, mark.target == nil {
                mark.target = MarkTarget(appName: "Safari", windowTitle: "Northwind", pageURL: "https://northwind.app/",
                                         elements: [sp.element])
            }
            let note = mark.note
            // The words are written down shortly after the next mark starts (or the key is let go).
            let nextStart: Double = sp.mark < strokes.count ? strokes[sp.mark].start : release
            let doneAt: Double = nextStart + (sp.mark == speeches.count ? 0.55 : 0.8)
            if t >= doneAt {
                if note.state != NoteState.done { note.setSpoken(sp.text, failed: false, keepLive: false) }
            } else if t >= nextStart {
                note.live = sp.text
                note.state = NoteState.transcribing
            } else {
                note.live = sp.live(at: t)
                note.state = NoteState.listening
                model.targetID = mark.id
            }
        }
        if t >= release { model.phase = .finishing; model.targetID = nil }
        if t >= copiedAt { model.copied = true; model.pasteTarget = "Claude Code" }
    }

    let chromeRep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(canvas.width * 2), pixelsHigh: Int(canvas.height * 2),
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    chromeRep.size = canvas
    func renderChrome() -> CGImage {
        for _ in 0..<2 {
            container.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.004))
        }
        memset(chromeRep.bitmapData!, 0, chromeRep.bytesPerRow * chromeRep.pixelsHigh)
        container.cacheDisplay(in: container.bounds, to: chromeRep)
        return chromeRep.cgImage!
    }

    // MARK: Metal

    guard let renderer = LassoRenderer() else { fatalError("Metal unavailable") }
    renderer.setBackground(bg.image)
    let target = makeTarget(renderer.device, width: bg.image.width, height: bg.image.height, readable: true)

    // MARK: Encoder

    let file = outDir.appendingPathComponent("lasso-in-action.mp4")
    try? FileManager.default.removeItem(at: file)
    let ffmpeg = Process()
    ffmpeg.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
    ffmpeg.arguments = ["-loglevel", "error", "-y", "-f", "rawvideo", "-pix_fmt", "bgra", "-s", "\(outW)x\(outH)", "-r", "\(Int(fps))",
                        "-i", "-", "-c:v", "libx264", "-preset", "medium", "-crf", "17", "-pix_fmt", "yuv420p",
                        "-movflags", "+faststart", "-threads", "4", file.path]
    let pipe = Pipe()
    ffmpeg.standardInput = pipe
    try! ffmpeg.run()

    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let frameCtx = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: outW * 4, space: space,
                             bitmapInfo: pixelInfo.rawValue)!
    frameCtx.interpolationQuality = .high
    let full = CGRect(x: 0, y: 0, width: outW, height: outH)
    let k = CGFloat(outW) / canvas.width

    // The result card, built once.
    let result = resultCard(bg: bg, canvas: canvas, strokes: strokes, speeches: speeches, size: CGSize(width: outW, height: outH))
    var lastOverlay: CGImage?

    let total = Int(((preRoll + end) * fps).rounded())
    var simT = 0.0
    let start = Date()
    for f in 0..<total {
        let T = Double(f) / fps
        let t = T - preRoll
        frameCtx.clear(full)
        if t >= resultAt {
            let u = min((t - resultAt) / 0.45, 1)
            let e = u * u * (3 - 2 * u)
            if let lastOverlay { frameCtx.draw(lastOverlay, in: full) }
            frameCtx.saveGState()
            frameCtx.setAlpha(e)
            let s = 0.97 + 0.03 * e
            frameCtx.translateBy(x: CGFloat(outW) * (1 - s) / 2, y: CGFloat(outH) * (1 - s) / 2)
            frameCtx.scaleBy(x: s, y: s)
            frameCtx.draw(result, in: full)
            frameCtx.restoreGState()
        } else if t < 0 {
            frameCtx.draw(bg.image, in: full)
            keyHUD(frameCtx, k: k, height: outH, text: nil, alpha: 1)
        } else {
            // Advance the renderer at 120 Hz like the display link, then draw this frame.
            while simT + 1.0 / 120 < t {
                simT += 1.0 / 120
                renderer.advance(scene: timeline.scene(at: simT), time: simT)
            }
            simT = t
            let cb = renderer.commandQueue.makeCommandBuffer()!
            renderer.encode(scene: timeline.scene(at: t), time: t, into: target, commandBuffer: cb)
            cb.commit()
            cb.waitUntilCompleted()
            let overlay = readback(target, space: renderer.colorSpace)
            frameCtx.draw(bg.image, in: full)
            frameCtx.draw(overlay, in: full)

            updateModel(t)
            let chrome = renderChrome()
            // The chrome follows the capture into the notch (the real view animates this in SwiftUI).
            var alpha: CGFloat = 1, scale: CGFloat = 1
            if t >= exitAt {
                let u = CGFloat(min((t - exitAt) / 0.3, 1))
                alpha = 1 - u * u
                scale = 1 - 0.16 * u * u
            }
            if alpha > 0 {
                frameCtx.saveGState()
                frameCtx.setAlpha(alpha)
                frameCtx.translateBy(x: CGFloat(outW) / 2, y: CGFloat(outH))
                frameCtx.scaleBy(x: scale, y: scale)
                frameCtx.translateBy(x: -CGFloat(outW) / 2, y: -CGFloat(outH))
                frameCtx.draw(chrome, in: full)
                frameCtx.restoreGState()
            }
            let holding = t < release
            let hud = holding ? "holding ⌃⌥A · talking" : (t < exitAt ? "let go" : nil)
            keyHUD(frameCtx, k: k, height: outH, text: hud, alpha: t < exitAt ? 1 : max(0, 1 - (t - exitAt) / 0.3))
            if t < resultAt { lastOverlay = frameCtx.makeImage() }
        }
        let data = Data(bytes: frameCtx.data!, count: outW * outH * 4)
        pipe.fileHandleForWriting.write(data)
        if f % 60 == 0 { print(String(format: "  frame %d/%d  (%.1f s elapsed)", f, total, Date().timeIntervalSince(start))) }
    }
    try? pipe.fileHandleForWriting.close()
    ffmpeg.waitUntilExit()
    writePNG(result, outDir.appendingPathComponent("lasso-in-action-result.png"))
    print("wrote \(file.path) (\(total) frames)")
}

/// A small caption in the corner saying which key is held: the one thing a
/// screen recording can't show.
private func keyHUD(_ ctx: CGContext, k: CGFloat, height: Int, text: String?, alpha: Double) {
    let label = text ?? "press and hold ⌃⌥A"
    let font = CTFontCreateWithName("SF Pro Text Semibold" as CFString, 15 * k, nil)
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: attrs))
    let w = CTLineGetTypographicBounds(line, nil, nil, nil)
    let rect = CGRect(x: 22 * k, y: CGFloat(height) - 104 * k, width: CGFloat(w) + 36 * k, height: 34 * k)
    ctx.saveGState()
    ctx.setAlpha(alpha)
    ctx.setFillColor(CGColor(gray: 0.05, alpha: 0.82))
    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 17 * k, cornerHeight: 17 * k, transform: nil))
    ctx.fillPath()
    let dot = CGRect(x: rect.minX + 13 * k, y: rect.midY - 4 * k, width: 8 * k, height: 8 * k)
    ctx.setFillColor(text == nil ? CGColor(gray: 0.6, alpha: 1) : CGColor(srgbRed: 1, green: 0.3, blue: 0.35, alpha: 1))
    ctx.fillEllipse(in: dot)
    ctx.textPosition = CGPoint(x: rect.minX + 28 * k, y: rect.minY + 11 * k)
    CTLineDraw(line, ctx)
    ctx.restoreGState()
}

/// What the agent receives: the annotated export and the brief, as pasted.
@MainActor
private func resultCard(bg: Background, canvas: CGSize, strokes: [ScriptStroke], speeches: [Speech], size: CGSize) -> CGImage {
    let shot = DisplayShot(displayID: 1, frame: CGRect(origin: .zero, size: canvas), scale: 2, image: bg.image,
                           appName: "Safari", windowTitle: "Northwind",
                           windows: [ShotWindow(windowID: 1, pid: 1, appName: "Safari", bundleID: "com.apple.Safari",
                                                title: "Northwind", frame: CGRect(origin: .zero, size: canvas))])
    let marks = strokes.enumerated().map { i, s -> LassoMark in
        let closed = LassoGeometry.isClosedLoop(s.points)
        let stroke = LassoStroke(id: s.id, displayID: 1, points: s.points, startedAt: s.start, endedAt: s.end, isClosed: closed)
        let sp = speeches[i]
        return LassoMark(number: i + 1, stroke: stroke, note: sp.text, noteState: .done,
                         target: MarkTarget(appName: "Safari", windowTitle: "Northwind", pageURL: "https://northwind.app/",
                                            elements: [sp.element]))
    }
    let capture = LassoCapture(shots: [shot], marks: marks, generalNote: "")
    let image = LassoComposer.render(capture, shot: shot)
    let prompt = LassoComposer.prompt(for: capture, imagePaths: ["~/Pictures/Lasso/lasso-2026-12-12-101532.png"],
                                      includeAppContext: true)
    writePNG(image, outDir.appendingPathComponent("lasso-in-action-export.png"))
    try? prompt.write(to: outDir.appendingPathComponent("lasso-in-action-brief.txt"), atomically: true, encoding: .utf8)

    let w = Int(size.width), h = Int(size.height)
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: pixelInfo.rawValue)!
    ctx.interpolationQuality = .high
    ctx.setFillColor(CGColor(srgbRed: 0.055, green: 0.055, blue: 0.075, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    // A faint purple bloom from the top, like the notch it flew into.
    let bloom = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                           colors: [CGColor(srgbRed: 0.64, green: 0.36, blue: 1, alpha: 0.28), CGColor(srgbRed: 0.64, green: 0.36, blue: 1, alpha: 0)] as CFArray,
                           locations: [0, 1])!
    ctx.drawRadialGradient(bloom, startCenter: CGPoint(x: w / 2, y: h), startRadius: 0, endCenter: CGPoint(x: w / 2, y: h),
                           endRadius: CGFloat(h) * 0.8, options: [])

    func text(_ s: String, _ x: CGFloat, _ yTop: CGFloat, size: CGFloat, weight: NSFont.Weight = .regular, mono: Bool = false,
              alpha: CGFloat = 1) {
        let font: NSFont = mono ? .monospacedSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [
            .font: font, .foregroundColor: NSColor(white: 1, alpha: alpha)]))
        ctx.textPosition = CGPoint(x: x, y: CGFloat(h) - yTop - size)
        CTLineDraw(line, ctx)
    }
    let pad: CGFloat = 64
    text("What your agent gets", pad, 52, size: 34, weight: .bold)
    text("Pasted into Claude Code: the annotated screenshot, and a brief naming each thing you circled.", pad, 100, size: 18,
         alpha: 0.6)

    // Left: the export image, fitted.
    let leftW = CGFloat(w) * 0.56 - pad
    let imgAspect = CGFloat(image.height) / CGFloat(image.width)
    let imgRect = CGRect(x: pad, y: CGFloat(h) - 160 - leftW * imgAspect, width: leftW, height: leftW * imgAspect)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 40, color: CGColor(gray: 0, alpha: 0.6))
    ctx.addPath(CGPath(roundedRect: imgRect, cornerWidth: 14, cornerHeight: 14, transform: nil))
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(CGPath(roundedRect: imgRect, cornerWidth: 14, cornerHeight: 14, transform: nil))
    ctx.clip()
    ctx.draw(image, in: imgRect)
    ctx.restoreGState()

    // Right: the brief in a terminal panel.
    let panel = CGRect(x: imgRect.maxX + 36, y: imgRect.minY, width: CGFloat(w) - imgRect.maxX - 36 - pad, height: imgRect.height)
    ctx.addPath(CGPath(roundedRect: panel, cornerWidth: 14, cornerHeight: 14, transform: nil))
    ctx.setFillColor(CGColor(srgbRed: 0.09, green: 0.09, blue: 0.11, alpha: 1))
    ctx.fillPath()
    ctx.addPath(CGPath(roundedRect: panel.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 14, cornerHeight: 14, transform: nil))
    ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.12))
    ctx.strokePath()
    for (i, c) in [(1.0, 0.37, 0.34), (1.0, 0.74, 0.18), (0.16, 0.79, 0.25)].enumerated() {
        ctx.setFillColor(CGColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: panel.minX + 18 + CGFloat(i) * 20, y: panel.maxY - 28, width: 12, height: 12))
    }
    let top = CGFloat(h) - panel.maxY + 50
    text("> ", panel.minX + 20, top, size: 14, weight: .bold, mono: true, alpha: 0.5)
    // Wrap the brief to the panel.
    let maxChars = Int((panel.width - 56) / 8.45)
    var lines: [String] = []
    for raw in prompt.components(separatedBy: "\n") {
        var rest = Substring(raw)
        if rest.isEmpty { lines.append(""); continue }
        while rest.count > maxChars {
            let cut = rest.prefix(maxChars).lastIndex(of: " ") ?? rest.index(rest.startIndex, offsetBy: maxChars)
            lines.append(String(rest[..<cut]))
            rest = rest[cut...].drop { $0 == " " }
            rest = Substring("   " + rest)
        }
        lines.append(String(rest))
    }
    for (i, line) in lines.enumerated() {
        let y = top + CGFloat(i) * 21
        guard y < CGFloat(h) - panel.minY - 24 else { break }
        text(line, panel.minX + 40, y, size: 14, mono: true, alpha: line.hasPrefix("[Image") ? 0.95 : 0.85)
    }
    return ctx.makeImage()!
}
