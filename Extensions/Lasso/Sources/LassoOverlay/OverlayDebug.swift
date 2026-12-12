#if DEBUG
import AppKit
import LassoCore
import LassoOutput
import LassoRender
import SwiftUI

// Debug-only ways in, for working on the overlay without Screen Recording or
// a screen: start a session from made-up screenshots, render the chrome's
// states to PNGs, and walk the session state machine through its paths.

extension LassoController {
    /// Panels are built but never ordered on screen (offscreen checks).
    static var debugHeadless = false
    /// Don't read the real modifier keys or mouse buttons to notice a missed key-up or mouse-up.
    static var debugIgnoreModifiers = false
    /// Leave the user's clipboard alone and never press ⌘V.
    static var debugSkipPasteboard = false

    /// Starts a session from these shots instead of ScreenCaptureKit, as if the
    /// key had just gone down (`holding`) or been tapped.
    public func beginDemo(shots: [DisplayShot], holding: Bool = false) {
        cancel()
        hotKeyPressedForDemo(shots: shots, holding: holding)
    }
}

public enum LassoOverlayDebug {
    // MARK: Fake screen

    /// A plausible web page (a pricing page), so the chrome is judged in context.
    public static func mockScreenshot(size: CGSize, scale: CGFloat = 2) -> CGImage {
        let width = Int(size.width * scale), height = Int(size.height * scale)
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.scaleBy(x: scale, y: scale)
        // Top-left origin, like the display.
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        let graphics = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics

        func fill(_ rect: CGRect, _ color: NSColor, radius: CGFloat = 0) {
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }
        func text(_ string: String, _ point: CGPoint, size: CGFloat, weight: NSFont.Weight = .regular,
                  color: NSColor = NSColor(white: 0.12, alpha: 1)) {
            (string as NSString).draw(at: point, withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight),
                                                                  .foregroundColor: color])
        }

        fill(CGRect(origin: .zero, size: size), NSColor(red: 0.975, green: 0.975, blue: 0.985, alpha: 1))
        // Menu bar and browser chrome.
        fill(CGRect(x: 0, y: 0, width: size.width, height: 32), NSColor(white: 0.93, alpha: 1))
        text("  Safari    File    Edit    View    History    Bookmarks", CGPoint(x: 10, y: 8), size: 13, weight: .medium)
        fill(CGRect(x: 0, y: 32, width: size.width, height: 46), NSColor(white: 0.965, alpha: 1))
        fill(CGRect(x: size.width / 2 - 220, y: 42, width: 440, height: 26), NSColor(white: 0.9, alpha: 1), radius: 8)
        text("acme.dev/pricing", CGPoint(x: size.width / 2 - 52, y: 47), size: 13, color: NSColor(white: 0.35, alpha: 1))
        // Site header.
        text("◆ Acme", CGPoint(x: 60, y: 104), size: 20, weight: .bold)
        for (i, item) in ["Product", "Docs", "Pricing", "Blog"].enumerated() {
            text(item, CGPoint(x: size.width - 460 + CGFloat(i) * 90, y: 108), size: 14, weight: .medium,
                 color: NSColor(white: 0.3, alpha: 1))
        }
        fill(CGRect(x: size.width - 140, y: 98, width: 90, height: 34), NSColor(red: 0.13, green: 0.45, blue: 0.95, alpha: 1), radius: 8)
        text("Sign up", CGPoint(x: size.width - 122, y: 106), size: 14, weight: .semibold, color: .white)
        // Hero.
        text("Simple pricing for every team", CGPoint(x: size.width / 2 - 270, y: 190), size: 38, weight: .bold)
        text("Start free. Upgrade when you need more seats, storage or support.",
             CGPoint(x: size.width / 2 - 255, y: 246), size: 17, color: NSColor(white: 0.4, alpha: 1))
        // Cards.
        let cardWidth: CGFloat = 300, gap: CGFloat = 30
        let left = size.width / 2 - (cardWidth * 3 + gap * 2) / 2
        for (i, (name, price)) in [("Hobby", "$0"), ("Pro", "$12"), ("Team", "$49")].enumerated() {
            let x = left + CGFloat(i) * (cardWidth + gap)
            let card = CGRect(x: x, y: 320, width: cardWidth, height: 360)
            fill(card.offsetBy(dx: 0, dy: 3), NSColor(white: 0, alpha: 0.05), radius: 16)
            fill(card, .white, radius: 16)
            text(name, CGPoint(x: x + 28, y: 346), size: 18, weight: .semibold)
            text(price, CGPoint(x: x + 28, y: 380), size: 44, weight: .bold)
            text("per user / month", CGPoint(x: x + 28 + CGFloat(price.count) * 26, y: 404), size: 13,
                 color: NSColor(white: 0.45, alpha: 1))
            for line in 0..<4 {
                text("✓  Feature number \(line + 1) included", CGPoint(x: x + 28, y: 466 + CGFloat(line) * 30), size: 14,
                     color: NSColor(white: 0.3, alpha: 1))
            }
            let button = NSColor(red: i == 1 ? 0.13 : 0.92, green: i == 1 ? 0.45 : 0.93, blue: i == 1 ? 0.95 : 0.95, alpha: 1)
            fill(CGRect(x: x + 28, y: 610, width: cardWidth - 56, height: 42), button, radius: 10)
            text("Choose \(name)", CGPoint(x: x + cardWidth / 2 - 48, y: 621), size: 14, weight: .semibold,
                 color: i == 1 ? .white : NSColor(white: 0.2, alpha: 1))
        }
        text("Questions? Talk to us at hello@acme.dev", CGPoint(x: size.width / 2 - 140, y: 720), size: 14,
             color: NSColor(white: 0.45, alpha: 1))
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()!
    }

    /// A hand-drawn-looking loop around `rect`: a wobbly ellipse that overshoots its start.
    public static func loop(around rect: CGRect, seed: Double = 1) -> [CGPoint] {
        var points: [CGPoint] = []
        let steps = 90
        for i in 0...steps + 8 {
            let t = Double(i) / Double(steps) * 2 * .pi - .pi * 0.75
            let wobble = 1 + 0.035 * sin(t * 3 + seed) + 0.02 * sin(t * 7 + seed * 2)
            let grow = 1 + 0.05 * Double(i) / Double(steps)
            points.append(CGPoint(x: rect.midX + rect.width / 2 * 1.1 * cos(t) * wobble * grow,
                                  y: rect.midY + rect.height / 2 * 1.18 * sin(t) * wobble * grow))
        }
        return points
    }

    // MARK: Snapshots

    /// Renders the chrome's states over the mock page to PNGs in `folder`.
    /// The strokes are drawn plainly here; the real ones come from the Metal view.
    @MainActor
    public static func renderChromeSnapshots(to folder: URL) throws -> [URL] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let size = CGSize(width: 1440, height: 810)
        let background = mockScreenshot(size: size)
        var urls: [URL] = []
        for scenario in Scenario.allCases {
            let state = scenario.build(size: size)
            let image = render(state: state, background: background, size: size)
            let url = folder.appendingPathComponent("chrome-\(scenario.rawValue).png")
            try write(image, to: url)
            urls.append(url)
        }
        return urls
    }

    enum Scenario: String, CaseIterable {
        case holdingListening = "1-holding-listening"
        case holdingMicOff = "2-holding-mic-off"
        case sticky = "3-sticky"
        case stickyEditing = "4-sticky-editing"
        case stickyTalking = "5-sticky-talking"
        case transcribing = "6-transcribing"
        case finalNotes = "7-final-copied"
        case crowded = "8-crowded-edges"
        case elements = "9-elements-hover"

        @MainActor
        func build(size: CGSize) -> SnapshotState {
            let model = OverlayModel(micAvailable: self != .holdingMicOff, shortcutText: "⌃⌥A")
            let meter = LevelMeter()
            meter.level = 0.6
            let proCard = CGRect(x: 570, y: 330, width: 300, height: 340)
            let signUp = CGRect(x: 1300, y: 98, width: 90, height: 34)
            let heading = CGRect(x: 450, y: 186, width: 540, height: 48)

            func add(_ rect: CGRect, seed: Double, note: (NoteItem) -> Void = { _ in }) -> MarkItem {
                let points = loop(around: rect, seed: seed)
                var stroke = LassoStroke(displayID: 1, points: points, startedAt: 0, endedAt: 1)
                stroke.isClosed = LassoGeometry.isClosedLoop(points)
                let smooth = LassoGeometry.smooth(points, closed: stroke.isClosed)
                let others = LassoController.obstacles(among: model.marks, on: 1, excluding: nil)
                let mark = MarkItem(number: model.marks.count + 1, stroke: stroke,
                                    bubble: LassoController.placeBubble(around: smooth, in: size, avoiding: others))
                mark.badge = LassoGeometry.badgeAnchor(for: smooth, in: size)
                mark.isDrawing = false
                note(mark.note)
                model.marks.append(mark)
                return mark
            }

            switch self {
            case .holdingListening:
                model.phase = .holding
                model.isListening = true
                model.general.setSpoken("On the pricing page:", failed: false, keepLive: false)
                _ = add(heading, seed: 1) { $0.setSpoken("Make the headline shorter, maybe just Pricing.", failed: false, keepLive: false) }
                let pro = add(proCard, seed: 2) { note in
                    note.live = "make this card stand out more and use our purple for the button"
                    note.state = .listening
                }
                model.targetID = pro.id
            case .holdingMicOff:
                model.phase = .holding
                _ = add(heading, seed: 1)
            case .sticky:
                model.phase = .sticky
                _ = add(heading, seed: 1) { $0.setSpoken("Make the headline shorter.", failed: false, keepLive: false) }
                _ = add(signUp, seed: 3) { $0.typed = "Rename to Get started" }
            case .stickyEditing:
                model.phase = .sticky
                _ = add(heading, seed: 1) { $0.setSpoken("Make the headline shorter.", failed: false, keepLive: false) }
                let pro = add(proCard, seed: 2)
                model.editingID = pro.id
                model.targetID = pro.id
            case .stickyTalking:
                model.phase = .sticky
                model.isListening = true
                let pro = add(proCard, seed: 2)
                model.targetID = pro.id
            case .transcribing:
                model.phase = .finishing
                _ = add(heading, seed: 1) { $0.setSpoken("Make the headline shorter, maybe just Pricing.", failed: false, keepLive: false) }
                _ = add(proCard, seed: 2) { note in
                    note.live = "make this card stand out more and use our purple"
                    note.state = .transcribing
                }
            case .finalNotes:
                model.phase = .finishing
                model.copied = true
                model.pasteTarget = "Ghostty"
                model.general.setSpoken("On the pricing page:", failed: false, keepLive: false)
                _ = add(heading, seed: 1) { $0.setSpoken("Make the headline shorter, maybe just “Pricing”.", failed: false, keepLive: false) }
                let pro = add(proCard, seed: 2) { note in
                    note.setSpoken("Make this card stand out more and use our brand purple for the button.", failed: false, keepLive: false)
                    note.typed = "Also add a “Most popular” label."
                }
                pro.target = MarkTarget(elements: [UIElementInfo(role: "AXGroup", domClasses: ["pricing-card", "pro"], frame: proCard)])
                let sign = add(signUp, seed: 3) { $0.setSpoken("Call it Get started.", failed: true, keepLive: false) }
                sign.target = MarkTarget(elements: [UIElementInfo(role: "AXLink", label: "Sign up", frame: signUp)])
            case .elements:
                model.phase = .sticky
                let button = CGRect(x: 268, y: 610, width: 244, height: 42)
                let points = LassoController.roundedRectPoints(button.insetBy(dx: -6, dy: -6), radius: 9, spacing: 4)
                let stroke = LassoStroke(displayID: 1, points: points, startedAt: 0, endedAt: 0, isClosed: true)
                let mark = MarkItem(number: 1, stroke: stroke,
                                    bubble: LassoController.placeBubble(around: points, in: size, avoiding: []))
                mark.badge = LassoGeometry.badgeAnchor(for: points, in: size)
                mark.isDrawing = false
                mark.target = MarkTarget(elements: [UIElementInfo(role: "AXButton", label: "Choose Hobby", frame: button)])
                model.marks.append(mark)
                _ = add(heading, seed: 1) { $0.setSpoken("Shorter headline.", failed: false, keepLive: false) }
                model.marks.last?.target = MarkTarget(elements: [UIElementInfo(role: "AXHeading", label: "Simple pricing for every team", frame: heading)])
                model.hover = HoverHighlight(displayID: 1, frame: CGRect(x: 1228, y: 610, width: 244, height: 42).offsetBy(dx: -330, dy: 0))
            case .crowded:
                model.phase = .sticky
                _ = add(CGRect(x: 1180, y: 330, width: 230, height: 120), seed: 4) {
                    $0.setSpoken("Right edge: the note should move to the left side.", failed: false, keepLive: false)
                }
                _ = add(CGRect(x: 1180, y: 470, width: 230, height: 90), seed: 5) {
                    $0.setSpoken("A second note close by shouldn't overlap the first one.", failed: false, keepLive: false)
                }
                _ = add(CGRect(x: 30, y: 690, width: 1380, height: 70), seed: 6) {
                    $0.setSpoken("A wide mark along the bottom.", failed: false, keepLive: false)
                }
            }
            return SnapshotState(model: model, meter: meter)
        }
    }

    struct SnapshotState {
        let model: OverlayModel
        let meter: LevelMeter
    }

    @MainActor
    private static func render(state: SnapshotState, background: CGImage, size: CGSize) -> CGImage {
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        let container = FlippedView(frame: CGRect(origin: .zero, size: size))
        let backdrop = StrokesBackdrop(frame: container.bounds, image: background,
                                       strokes: state.model.marks.map { ($0.stroke.points, $0.stroke.isClosed) })
        container.addSubview(backdrop)
        let display = ChromeDisplay(id: 1, size: size, notchPoint: CGPoint(x: size.width / 2, y: 0), isHome: true)
        let hit = HitRegion()
        let host = NSHostingView(rootView: ChromeView(model: state.model, meter: state.meter, display: display, hit: hit)
            .environment(\.chromeSnapshot, true))
        host.frame = container.bounds
        host.sizingOptions = []
        container.addSubview(host)
        window.contentView = container
        // Let SwiftUI lay out (and focus the field) before drawing.
        for _ in 0..<6 {
            container.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        let rep = container.bitmapImageRepForCachingDisplay(in: container.bounds)!
        container.cacheDisplay(in: container.bounds, to: rep)
        return rep.cgImage!
    }

    private static func write(_ image: CGImage, to url: URL) throws {
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try data.write(to: url)
    }

    // MARK: Self-check

    /// Walks the session through tap, hold, release-while-drawing, clicks,
    /// undo, cancel and empty paths with synthetic input, headless. Returns one
    /// line per check, "ok" or "FAIL". `deviceChecks` adds the ones that need an
    /// element inspector that answers and a microphone that opens (stand-ins in
    /// the overlay harness); leave it off against the real ones, which would
    /// ask macOS for permission.
    @MainActor
    public static func runSelfCheck(deviceChecks: Bool = true) async -> [String] {
        LassoController.debugHeadless = true
        LassoController.debugIgnoreModifiers = true
        LassoController.debugSkipPasteboard = true
        let suite = "lasso-overlay-selfcheck-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = LassoSettings(defaults: defaults)
        settings.listenWhileHolding = false
        settings.saveFolderPath = FileManager.default.temporaryDirectory.appendingPathComponent("lasso-selfcheck").path
        let history = LassoHistory(directory: FileManager.default.temporaryDirectory.appendingPathComponent("lasso-selfcheck-history"))

        var finished: [LassoExport] = []
        var problems: [String] = []
        let controller = LassoController(settings: settings, history: history, hooks: LassoHooks(
            didFinish: { export, _ in finished.append(export) },
            problem: { message, _ in problems.append(message) },
            tick: {}))
        let size = CGSize(width: 1440, height: 900)
        let shot = DisplayShot(displayID: 1, frame: CGRect(origin: .zero, size: size), scale: 1,
                               image: mockScreenshot(size: size, scale: 1))
        var lines: [String] = []
        func check(_ ok: Bool, _ name: String) { lines.append("\(ok ? "ok  " : "FAIL") \(name)") }
        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
        /// Async lookups land when they land: poll for up to a second.
        func eventually(_ condition: () -> Bool) async {
            for _ in 0..<40 where !condition() { await sleep(0.025) }
        }
        func draw(_ rect: CGRect, display: DisplayID = 1, button: Int = 0, lift: Bool = true) {
            let points = loop(around: rect)
            controller.penDown(on: display, at: points[0], button: button)
            for p in points.dropFirst() { controller.penMoved(on: display, to: p, button: button) }
            if lift { controller.penUp(on: display, at: points.last!, button: button) }
        }
        let wait = LassoTiming.exitDuration + 2.0

        // 1. Tap: let go quickly without drawing → sticky, overlay stays.
        controller.beginDemo(shots: [shot], holding: true)
        await sleep(0.1)
        let stageBefore = controller.debugStage
        controller.hotKeyReleased()
        check(controller.debugStage == .sticky, "tap enters sticky mode (was \(String(describing: stageBefore)), now \(String(describing: controller.debugStage)))")
        check(controller.isActive, "tap keeps the overlay")
        // A mark in sticky mode with the mic off opens its note for typing.
        draw(CGRect(x: 300, y: 300, width: 200, height: 120))
        check(controller.debugMarkCount == 1, "a loop becomes mark 1")
        check(controller.debugEditing, "a new mark in sticky mode opens its note")
        controller.debugType("Make this bigger")
        // Right-click strokes count too (⌃ held turns clicks into right-clicks).
        draw(CGRect(x: 800, y: 300, width: 200, height: 120), button: 1)
        check(controller.debugMarkCount == 2, "a right-button stroke becomes mark 2")
        check(controller.debugNote(1) == "Make this bigger", "drawing again keeps the typed note")
        // A click is not a mark.
        controller.penDown(on: 1, at: CGPoint(x: 100, y: 100), button: 0)
        controller.penUp(on: 1, at: CGPoint(x: 101, y: 100), button: 0)
        check(controller.debugMarkCount == 2, "a click is discarded")
        // ⌘Z takes back mark 2.
        controller.debugUndo()
        check(controller.debugMarkCount == 1, "⌘Z removes the last mark")
        // Return finishes.
        controller.debugCommitEdit()
        controller.debugFinish()
        check(controller.debugStage == .finishing, "Return starts finishing")
        await sleep(wait)
        check(finished.count == 1 && finished.last?.markCount == 1, "finishing exports one mark")
        check(!controller.isActive, "session over after finishing")

        // 2. Hold and draw, let go while the pen is down → finishes on pen-up.
        controller.beginDemo(shots: [shot], holding: true)
        draw(CGRect(x: 300, y: 300, width: 200, height: 120), lift: false)
        await sleep(0.4)
        controller.hotKeyReleased()
        check(controller.debugStage == .holding, "letting go mid-stroke waits for the pen")
        controller.penUp(on: 1, at: CGPoint(x: 310, y: 300), button: 0)
        check(controller.debugStage == .finishing, "pen-up after letting go finishes")
        await sleep(wait)
        check(finished.count == 2, "hold-and-draw exports")

        // 3. Hold quickly but draw → not a tap: finishes.
        controller.beginDemo(shots: [shot], holding: true)
        draw(CGRect(x: 300, y: 300, width: 200, height: 120))
        controller.hotKeyReleased()
        check(controller.debugStage == .finishing, "a quick hold with a stroke finishes, not sticky")
        await sleep(wait)
        check(finished.count == 3, "quick hold with a stroke exports")

        // 4. Nothing marked, nothing said → cancelled, nothing exported.
        controller.beginDemo(shots: [shot], holding: true)
        await sleep(0.45)
        controller.hotKeyReleased()
        await sleep(wait)
        check(finished.count == 3 && !controller.isActive, "an empty session is cancelled")

        // 5. Escape cancels, in sticky mode and while typing.
        controller.beginDemo(shots: [shot], holding: true)
        controller.hotKeyReleased()
        draw(CGRect(x: 300, y: 300, width: 200, height: 120))
        controller.debugKey(UInt16(53))
        check(!controller.isActive, "Escape cancels while typing a note")
        await sleep(wait)
        check(finished.count == 3, "a cancelled session exports nothing")

        // 6. The extension's cancel() tears down instantly.
        controller.beginDemo(shots: [shot], holding: true)
        draw(CGRect(x: 300, y: 300, width: 200, height: 120), lift: false)
        controller.cancel()
        check(!controller.isActive && controller.debugLeavingCount == 0, "cancel() closes everything at once")

        // 7. A missed key-up: pressing again acts on the release first.
        controller.beginDemo(shots: [shot], holding: true)
        await sleep(0.1)
        controller.hotKeyPressed()
        check(controller.debugStage == .sticky, "a second press after a missed release goes sticky")
        controller.debugKey(UInt16(53))

        // 8. Two displays share one numbering.
        let second = DisplayShot(displayID: 2, frame: CGRect(x: 1440, y: 0, width: 1280, height: 800), scale: 1,
                                 image: mockScreenshot(size: CGSize(width: 1280, height: 800), scale: 1))
        controller.beginDemo(shots: [shot, second], holding: true)
        draw(CGRect(x: 300, y: 300, width: 200, height: 120), display: 1)
        draw(CGRect(x: 300, y: 300, width: 200, height: 120), display: 2)
        check(controller.debugMarkNumbers == [1, 2], "marks are numbered across displays")
        controller.hotKeyReleased()
        await sleep(wait)
        check(finished.count == 4 && finished.last?.markCount == 2, "two-display capture exports both marks")

        // 9. Elements: a click marks the control under it; strokes get named.
        if deviceChecks {
            controller.beginDemo(shots: [shot], holding: false)
            controller.penDown(on: 1, at: CGPoint(x: 300, y: 600), button: 0)
            controller.penUp(on: 1, at: CGPoint(x: 300, y: 600), button: 0)
            await eventually { controller.debugMarkCount == 1 }
            let clicked = controller.debugMark(1)
            check(clicked?.elementName == "button “Start free trial”", "a click marks the element under it (\(clicked?.elementName ?? "none"))")
            check(clicked?.stroke.isClosed == true && (clicked?.stroke.points.count ?? 0) > 40,
                  "the click mark is a closed outline (\(clicked?.stroke.points.count ?? 0) points)")
            check(controller.debugEditing, "a click mark in tap mode opens its note")
            controller.debugCommitEdit()
            controller.penDown(on: 1, at: CGPoint(x: 900, y: 650), button: 0)
            controller.penUp(on: 1, at: CGPoint(x: 900, y: 650), button: 0)
            await sleep(0.15)
            check(controller.debugMarkCount == 1, "a click with no element under it does nothing")
            controller.debugBeginEdit(1)
            controller.penDown(on: 1, at: CGPoint(x: 300, y: 650), button: 0)
            controller.penUp(on: 1, at: CGPoint(x: 300, y: 650), button: 0)
            await sleep(0.15)
            check(controller.debugMarkCount == 1, "a click that only ends typing doesn't mark")
            draw(CGRect(x: 300, y: 150, width: 200, height: 90))
            await eventually { controller.debugMark(2)?.elementName != nil }
            check(controller.debugMark(2)?.elementName == "button “Choose Pro”", "a drawn mark gets its element's name")
            controller.debugCommitEdit()
            controller.debugFinish()
            await sleep(wait)
            check(finished.count == 5 && finished.last?.markCount == 2, "element marks export")
        }
        let base = finished.count

        // 10. Return mid-stroke ends the stroke and finishes with it.
        controller.beginDemo(shots: [shot], holding: false)
        draw(CGRect(x: 300, y: 300, width: 200, height: 120), lift: false)
        controller.debugKey(UInt16(36), characters: "\r")
        check(controller.debugStage == .finishing, "Return mid-stroke finishes")
        await sleep(wait)
        check(finished.count == base + 1 && finished.last?.markCount == 1, "the unfinished stroke is kept as a mark")

        // 11. Talking while typing a note sends the words to that note.
        if deviceChecks {
            settings.listenWhileHolding = true
            controller.beginDemo(shots: [shot], holding: false)
            draw(CGRect(x: 300, y: 300, width: 200, height: 120))
            controller.debugCommitEdit()
            draw(CGRect(x: 800, y: 300, width: 200, height: 120))
            controller.debugCommitEdit()
            controller.debugBeginEdit(1)
            controller.hotKeyPressed()
            check(controller.debugTargetNumber == 1, "holding the key while typing note 1 talks to note 1")
            check(!controller.debugEditing, "talking closes the field")
            controller.hotKeyReleased()
            check(controller.debugStage == .sticky, "letting go of the key in tap mode keeps the overlay")
            controller.debugKey(UInt16(53))
            settings.listenWhileHolding = false
        }

        // 12. The other key's press and release don't touch a hold the shortcut began.
        controller.beginDemo(shots: [shot], holding: true)
        await sleep(0.1)
        controller.hotKeyPressed(viaHoldKey: true, at: nil)
        check(controller.debugStage == .holding, "the hold key pressed during a shortcut hold is ignored")
        controller.hotKeyReleased(viaHoldKey: true, at: nil)
        check(controller.debugStage == .holding, "the hold key's release doesn't end a shortcut hold")
        controller.hotKeyReleased(viaHoldKey: false, at: nil)
        check(controller.debugStage == .sticky, "the shortcut's own release does")
        controller.debugKey(UInt16(53))

        // 13. A tap is judged by the events' own times, not by when they were handled.
        controller.beginDemo(shots: [shot], holding: true)
        let pressed = ProcessInfo.processInfo.systemUptime
        controller.debugSetKeyDownUptime(pressed)
        await sleep(0.6)
        controller.hotKeyReleased(viaHoldKey: false, at: pressed + 0.12)
        check(controller.debugStage == .sticky, "a tap handled late is still a tap (\(String(describing: controller.debugStage)))")
        controller.debugKey(UInt16(53))

        // 14. A new mark whose badge lands on an earlier note moves that note.
        do {
            let first = loop(around: CGRect(x: 300, y: 300, width: 200, height: 120))
            var a = LassoStroke(displayID: 1, points: first, startedAt: 0, endedAt: 1)
            a.isClosed = true
            let markA = MarkItem(number: 1, stroke: a,
                                 bubble: LassoController.placeBubble(around: first, in: size, avoiding: []))
            markA.badge = LassoGeometry.badgeAnchor(for: first, in: size)
            markA.isDrawing = false
            markA.note.setSpoken("Make this bigger and bolder please", failed: false, keepLive: false)
            let bubbleA = LassoController.bubbleRect(markA.bubble, text: markA.note.shownText)
            // A second loop whose badge (top-left of its box) sits inside note 1.
            let target = CGRect(x: bubbleA.midX + 4, y: bubbleA.midY + 8, width: 180, height: 110)
            let second = loop(around: target)
            var b = LassoStroke(displayID: 1, points: second, startedAt: 1, endedAt: 2)
            b.isClosed = true
            let markB = MarkItem(number: 2, stroke: b,
                                 bubble: LassoController.placeBubble(around: second, in: size, avoiding: []))
            markB.badge = LassoGeometry.badgeAnchor(for: second, in: size)
            markB.isDrawing = false
            let badgeB = CGRect(x: markB.badge.x - 15, y: markB.badge.y - 15, width: 30, height: 30)
            let coveredBefore = bubbleA.intersects(badgeB) || bubbleA.intersects(markB.stroke.bounds)
            LassoController.reflowBubbles([markA, markB], on: 1, in: size)
            let after = LassoController.bubbleRect(markA.bubble, text: markA.note.shownText)
            check(coveredBefore && !after.intersects(badgeB) && !after.intersects(markB.stroke.bounds.insetBy(dx: -6, dy: -6)),
                  "an earlier note moves off a newer mark (covered before: \(coveredBefore))")
        }

        check(problems.isEmpty, "no problems reported (\(problems.joined(separator: "; ")))")
        controller.cancel()
        return lines
    }
}

/// A flipped container, so subviews lay out top-down like the display.
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// The mock screenshot with plain glowing strokes, standing in for the Metal view.
private final class StrokesBackdrop: NSView {
    let image: CGImage
    let strokes: [([CGPoint], Bool)]

    init(frame: CGRect, image: CGImage, strokes: [([CGPoint], Bool)]) {
        self.image = image
        self.strokes = strokes
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: bounds)
        context.restoreGState()
        for (points, closed) in strokes {
            let smooth = LassoGeometry.smooth(points, closed: closed)
            guard let first = smooth.first else { continue }
            let path = CGMutablePath()
            path.move(to: first)
            smooth.dropFirst().forEach { path.addLine(to: $0) }
            context.saveGState()
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.setShadow(offset: .zero, blur: 10, color: NSColor(red: 0.64, green: 0.36, blue: 1, alpha: 0.9).cgColor)
            context.setStrokeColor(NSColor(red: 0.64, green: 0.36, blue: 1, alpha: 1).cgColor)
            context.setLineWidth(4)
            context.addPath(path)
            context.strokePath()
            context.setShadow(offset: .zero, blur: 0, color: nil)
            context.setStrokeColor(NSColor(white: 1, alpha: 0.85).cgColor)
            context.setLineWidth(1.4)
            context.addPath(path)
            context.strokePath()
            context.restoreGState()
        }
    }
}
#endif
