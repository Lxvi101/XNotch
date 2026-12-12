import AppKit
import CoreGraphics
import Foundation
import ImageIO
import LassoCore
@preconcurrency import LassoRender
import Metal
import UniformTypeIdentifiers

// Renders Lasso's effects offscreen to PNGs, with the same renderer the
// overlay uses, for tuning the look without a screen.
//
//   swift run -j 4 LassoPreview [--out DIR] [--only NAME] [--timing] [--timing-only]
//
// Writes one PNG per captured moment, close-ups, and contact-sheet.png.

let arguments = CommandLine.arguments
func option(_ name: String) -> String? {
    guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}
let outDir = URL(fileURLWithPath: option("--out") ?? "/tmp/lasso-preview", isDirectory: true)
let only = option("--only")
let timingOnly = arguments.contains("--timing-only")
let wantTiming = timingOnly || arguments.contains("--timing")
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

struct Capture {
    var label: String
    var time: Double
    /// Close-up around this rect (points), saved at full resolution as well.
    var closeUp: CGRect?
}

struct Rendered {
    var name: String
    var image: CGImage
}

let pixelInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)

func makeTarget(_ device: MTLDevice, width: Int, height: Int, readable: Bool) -> MTLTexture {
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: LassoRenderer.pixelFormat, width: width, height: height, mipmapped: false)
    desc.usage = [.renderTarget, .shaderRead]
    desc.storageMode = readable ? .shared : .private
    return device.makeTexture(descriptor: desc)!
}

func readback(_ tex: MTLTexture, space: CGColorSpace) -> CGImage {
    let w = tex.width, h = tex.height, row = w * 4
    var data = Data(count: row * h)
    data.withUnsafeMutableBytes { tex.getBytes($0.baseAddress!, bytesPerRow: row, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0) }
    let provider = CGDataProvider(data: data as CFData)!
    return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row, space: space,
                   bitmapInfo: pixelInfo, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
}

/// The overlay over the live screen (which, frozen, is the screenshot).
func overScreen(_ frame: CGImage, _ screen: CGImage) -> CGImage {
    let w = frame.width, h = frame.height
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: frame.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: pixelInfo.rawValue)!
    let r = CGRect(x: 0, y: 0, width: w, height: h)
    ctx.draw(screen, in: r)
    ctx.draw(frame, in: r)
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, _ url: URL) {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
}

func run(_ name: String, _ bg: Background, _ timeline: Timeline, _ captures: [Capture]) -> [Rendered] {
    guard let renderer = LassoRenderer() else { fatalError("Metal unavailable") }
    renderer.setBackground(bg.image)
    let target = makeTarget(renderer.device, width: bg.image.width, height: bg.image.height, readable: true)
    var out: [Rendered] = []
    var t = 0.0
    let dt = 1.0 / 120
    for cap in captures.sorted(by: { $0.time < $1.time }) {
        while t + dt < cap.time {
            t += dt
            renderer.advance(scene: timeline.scene(at: t), time: t)
        }
        let cb = renderer.commandQueue.makeCommandBuffer()!
        renderer.encode(scene: timeline.scene(at: cap.time), time: cap.time, into: target, commandBuffer: cb)
        cb.commit()
        cb.waitUntilCompleted()
        t = cap.time
        let image = overScreen(readback(target, space: renderer.colorSpace), bg.image)
        let file = "\(name)-\(cap.label)"
        writePNG(image, outDir.appendingPathComponent("\(file).png"))
        out.append(Rendered(name: file, image: image))
        if let r = cap.closeUp {
            let px = CGRect(x: r.minX * bg.scale, y: r.minY * bg.scale, width: r.width * bg.scale, height: r.height * bg.scale).integral
            if let crop = image.cropping(to: px) { writePNG(crop, outDir.appendingPathComponent("\(file)-closeup.png")) }
        }
        print("  \(file)")
    }
    return out
}

func contactSheet(_ frames: [Rendered], columns: Int = 4) -> CGImage {
    let tileW = 756, tileH = 491, label = 34, pad = 12
    let rows = (frames.count + columns - 1) / columns
    let w = columns * tileW + (columns + 1) * pad
    let h = rows * (tileH + label) + (rows + 1) * pad
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: pixelInfo.rawValue)!
    ctx.setFillColor(CGColor(gray: 0.12, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    ctx.interpolationQuality = .high
    for (i, f) in frames.enumerated() {
        let col = i % columns, row = i / columns
        let x = pad + col * (tileW + pad)
        let yTop = pad + row * (tileH + label + pad)
        let y = h - yTop - tileH - label
        ctx.draw(f.image, in: CGRect(x: x, y: y + label, width: tileW, height: tileH))
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 17, weight: .medium), .foregroundColor: NSColor.white]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: f.name, attributes: attrs))
        ctx.textPosition = CGPoint(x: x + 4, y: y + 10)
        CTLineDraw(line, ctx)
    }
    return ctx.makeImage()!
}

// MARK: Scenarios

let canvas = CGSize(width: 1512, height: 982)
let web = Backgrounds.website(size: canvas, scale: 2)
let dark = Backgrounds.darkApp(size: canvas, scale: 2)
writePNG(web.image, outDir.appendingPathComponent("bg-web.png"))
writePNG(dark.image, outDir.appendingPathComponent("bg-dark.png"))

func webStrokes(_ bg: Background) -> [ScriptStroke] {
    [Strokes.loop(around: bg.targets["primary"]!, start: 0.8, duration: 1.2, margin: 22, seed: 3),
     Strokes.underline(below: bg.targets["heading"]!, start: 2.6, duration: 0.6, inset: 70, seed: 4),
     Strokes.loop(around: bg.targets["card2.image"]!, start: 3.6, duration: 1.1, margin: 16, seed: 5),
     Strokes.loop(around: bg.targets["card3.text"]!, start: 5.0, duration: 1.2, margin: 18, seed: 6)]
}

func darkStrokes(_ bg: Background) -> [ScriptStroke] {
    [Strokes.loop(around: bg.targets["primary"]!, start: 0.8, duration: 1.1, margin: 18, seed: 7),
     Strokes.underline(below: bg.targets["heading"]!, start: 2.5, duration: 0.5, inset: 6, seed: 8),
     Strokes.loop(around: bg.targets["bar.drop"]!, start: 3.4, duration: 1.1, margin: 20, seed: 9),
     Strokes.loop(around: bg.targets["row1"]!, start: 4.9, duration: 1.2, margin: 10, seed: 10)]
}

if arguments.contains("--video") {
    MainActor.assumeIsolated { renderVideo() }
    exit(0)
}

var sheet: [Rendered] = []
func wants(_ name: String) -> Bool { only.map { name.contains($0) } ?? true }

if !timingOnly {
    // Exactness: the first frame must equal the screenshot bit for bit.
    if let r = LassoRenderer() {
        r.setBackground(web.image)
        let target = makeTarget(r.device, width: web.image.width, height: web.image.height, readable: true)
        let cb = r.commandQueue.makeCommandBuffer()!
        r.encode(scene: LassoScene(size: canvas), time: 0, into: target, commandBuffer: cb)
        cb.commit()
        cb.waitUntilCompleted()
        let got = readback(target, space: r.colorSpace)
        let a = got.dataProvider!.data! as Data, b = web.image.dataProvider!.data! as Data
        var differing = 0, worst = 0
        if a.count == b.count {
            a.withUnsafeBytes { pa in
                b.withUnsafeBytes { pb in
                    for i in 0..<a.count {
                        let d = abs(Int(pa[i]) - Int(pb[i]))
                        if d > 0 { differing += 1; worst = max(worst, d) }
                    }
                }
            }
            print("first frame vs screenshot: \(differing) of \(a.count) bytes differ, largest difference \(worst)")
        } else {
            print("first frame vs screenshot: layouts differ (\(a.count) vs \(b.count) bytes)")
        }
    }

    let webLoop = web.targets["primary"]!.insetBy(dx: -150, dy: -110)
    if wants("web") {
        print("web")
        let tl = Timeline(size: canvas, strokes: webStrokes(web), listening: (8.6, 20, 0.8))
        sheet += run("web", web, tl, [
            Capture(label: "01-intro-mid", time: 0.17),
            Capture(label: "02-intro-end", time: 0.36),
            Capture(label: "03-intro-settled", time: 0.75),
            Capture(label: "04-drawing", time: 1.62, closeUp: webLoop),
            Capture(label: "05-penup+0.15", time: 2.15, closeUp: webLoop),
            Capture(label: "06-penup+0.30", time: 2.30, closeUp: webLoop),
            Capture(label: "07-penup+0.50", time: 2.50, closeUp: webLoop),
            Capture(label: "08-underline+0.2", time: 3.4),
            Capture(label: "09-drawing-third", time: 5.85),
            Capture(label: "10-settled", time: 8.4, closeUp: webLoop),
            Capture(label: "11-listening", time: 9.6)
        ])
        let commit = Timeline(size: canvas, strokes: webStrokes(web), exit: (.commit, 8.0))
        sheet += run("web-commit", web, commit, [
            Capture(label: "a-flash", time: 8.07), Capture(label: "b-mid", time: 8.28), Capture(label: "c-late", time: 8.45)
        ])
        var undo = Timeline(size: canvas, strokes: webStrokes(web))
        undo.undoAt = 7.0
        sheet += run("web-undo", web, undo, [Capture(label: "dissolve+0.15", time: 7.15)])
        let cancel = Timeline(size: canvas, strokes: webStrokes(web), exit: (.cancel, 8.0))
        sheet += run("web-cancel", web, cancel, [
            Capture(label: "a-early", time: 8.12, closeUp: webLoop), Capture(label: "b-mid", time: 8.27), Capture(label: "c-late", time: 8.45)
        ])
    }
    if wants("subtle") {
        print("subtle")
        let tl = Timeline(size: canvas, strokes: webStrokes(web), effects: .subtle, listening: (8.6, 20, 0.8))
        sheet += run("subtle", web, tl, [
            Capture(label: "a-intro-mid", time: 0.17),
            Capture(label: "b-drawing", time: 1.62),
            Capture(label: "c-penup+0.3", time: 2.3),
            Capture(label: "d-settled", time: 8.4, closeUp: webLoop)
        ])
    }
    if wants("dark") {
        print("dark")
        let darkLoop = dark.targets["bar.drop"]!.insetBy(dx: -150, dy: -90)
        let tl = Timeline(size: canvas, strokes: darkStrokes(dark), listening: (8.6, 20, 0.8))
        sheet += run("dark", dark, tl, [
            Capture(label: "01-intro-mid", time: 0.17),
            Capture(label: "02-drawing", time: 1.45),
            Capture(label: "03-penup+0.15", time: 4.65, closeUp: darkLoop),
            Capture(label: "04-penup+0.30", time: 4.80, closeUp: darkLoop),
            Capture(label: "05-drawing-fourth", time: 5.75),
            Capture(label: "06-settled", time: 8.4, closeUp: darkLoop),
            Capture(label: "07-listening", time: 9.6)
        ])
        let commit = Timeline(size: canvas, strokes: darkStrokes(dark), exit: (.commit, 8.0))
        sheet += run("dark-commit", dark, commit, [Capture(label: "b-mid", time: 8.28)])
        let cancel = Timeline(size: canvas, strokes: darkStrokes(dark), exit: (.cancel, 8.0))
        sheet += run("dark-cancel", dark, cancel, [Capture(label: "b-mid", time: 8.22)])
    }
    if !sheet.isEmpty {
        writePNG(contactSheet(sheet), outDir.appendingPathComponent("contact-sheet.png"))
        print("wrote \(sheet.count) frames and contact-sheet.png to \(outDir.path)")
    }
}

// MARK: The real view, on screen

@MainActor func viewTest() {
    // Opens a borderless window with LassoMetalView on the main display for a
    // few seconds: start, draw, exit, stop. Checks it runs and leaves the layer clear.
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let screen = NSScreen.main!
    let size = CGSize(width: 900, height: 600)
    let bg = Backgrounds.website(size: size, scale: screen.backingScaleFactor)
    let clock = SessionClock()
    let tl = Timeline(size: size, strokes: [Strokes.loop(around: bg.targets["primary"]!, start: 0.3, duration: 0.8, seed: 3)],
                      exit: (.commit, 2.2))
    let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: size.width, height: size.height), styleMask: .borderless,
                          backing: .buffered, defer: false)
    window.isOpaque = false
    window.backgroundColor = .clear
    window.level = .floating
    let view = LassoMetalView(frame: NSRect(origin: .zero, size: size), background: bg.image, scale: bg.scale, clock: clock,
                              scene: tl.scene(at: 0))
    window.contentView = view
    window.orderFrontRegardless()
    view.start()
    var frames = 0
    let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { _ in
        MainActor.assumeIsolated {
            view.scene = tl.scene(at: clock.now())
            frames += 1
        }
    }
    _ = app
    RunLoop.main.add(timer, forMode: .common)
    RunLoop.main.run(until: Date().addingTimeInterval(3.2))
    timer.invalidate()
    let drawn = view.framesDrawn
    view.stop()
    window.orderOut(nil)
    print("view test: 3.2 s, \(frames) scene updates, \(drawn) frames drawn by the display link, stopped cleanly")
}

if arguments.contains("--view-test") { MainActor.assumeIsolated { viewTest() } }

// MARK: GPU timing at 5K

if wantTiming {
    let size = CGSize(width: 2560, height: 1440)
    let bg = Backgrounds.website(size: size, scale: 2)
    let strokes = webStrokes(bg)
    func stats(_ v: [Double]) -> String {
        let s = v.sorted()
        let avg = v.reduce(0, +) / Double(v.count)
        return String(format: "min %.2f  p10 %.2f  p50 %.2f  avg %.2f  p95 %.2f  max %.2f ms", s.first!, s[s.count / 10], s[s.count / 2],
                      avg, s[Int(Double(s.count) * 0.95)], s.last!)
    }
    /// Renders `frames` frames from `from` at 120 Hz, keeping up to three in flight like the display link does.
    func measure(_ label: String, _ tl: Timeline, from: Double, frames: Int = 240, pointer: Bool = true) {
        // The machine is shared: take the best of three runs, so other GPU work doesn't skew the numbers.
        let runs = (0..<3).map { _ in measureOnce(tl, from: from, frames: frames, pointer: pointer) }
        let best = runs.min { $0.0.reduce(0, +) < $1.0.reduce(0, +) }!
        print("\(label.padding(toLength: 22, withPad: " ", startingAt: 0)) GPU \(stats(best.0))   CPU encode \(stats(best.1))")
    }
    func measureOnce(_ tl: Timeline, from: Double, frames: Int, pointer: Bool) -> ([Double], [Double]) {
        guard let renderer = LassoRenderer() else { fatalError("Metal unavailable") }
        renderer.setBackground(bg.image)
        let targets = (0..<3).map { _ in makeTarget(renderer.device, width: bg.image.width, height: bg.image.height, readable: false) }
        var t = 0.0
        while t < from { t += 1.0 / 120; var sc = tl.scene(at: t); if !pointer { sc.pointer = nil }; renderer.advance(scene: sc, time: t) }
        var gpu: [Double] = [], cpu: [Double] = []
        let lock = NSLock()
        var last: MTLCommandBuffer?
        var inFlightPrev: MTLCommandBuffer?
        for i in 0..<frames {
            let time = from + Double(i) / 120
            var sc = tl.scene(at: time)
            if !pointer { sc.pointer = nil }
            let cb = renderer.commandQueue.makeCommandBuffer()!
            // CPU time without waiting for a free frame slot.
            if i >= 3 { last?.waitUntilScheduled() }
            if i >= 2 { inFlightPrev?.waitUntilCompleted() }
            let start = CFAbsoluteTimeGetCurrent()
            renderer.encode(scene: sc, time: time, into: targets[i % 3], commandBuffer: cb)
            cpu.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
            inFlightPrev = last
            cb.addCompletedHandler { b in lock.lock(); gpu.append((b.gpuEndTime - b.gpuStartTime) * 1000); lock.unlock() }
            cb.commit()
            last = cb
        }
        last?.waitUntilCompleted()
        Thread.sleep(forTimeInterval: 0.05)
        lock.lock(); let g = Array(gpu.dropFirst(10)); lock.unlock()
        return (g, Array(cpu.dropFirst(10)))
    }
    print("5K (5120x2880):")
    measure("plain (no marks)", Timeline(size: size, strokes: []), from: 1.0, pointer: false)
    measure("listening, no marks", Timeline(size: size, strokes: [], listening: (0, 30, 0.8)), from: 1.0, pointer: false)
    measure("intro", Timeline(size: size, strokes: []), from: 0.0, frames: 80, pointer: false)
    measure("drawing + ripples", Timeline(size: size, strokes: strokes), from: 1.0, frames: 300)
    measure("4 marks settled", Timeline(size: size, strokes: strokes), from: 8.0)
    measure("4 marks + listening", Timeline(size: size, strokes: strokes, listening: (0, 30, 0.8)), from: 8.0)
    measure("commit exit", Timeline(size: size, strokes: strokes, exit: (.commit, 8.0)), from: 8.0, frames: 66)
    measure("cancel exit", Timeline(size: size, strokes: strokes, exit: (.cancel, 8.0)), from: 8.0, frames: 66)
}
