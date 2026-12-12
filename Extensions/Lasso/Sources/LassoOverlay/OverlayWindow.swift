import AppKit
import LassoCore
import LassoRender
import SwiftUI

// One overlay per display: a borderless panel above the menu bar and the Dock
// holding, bottom to top, the Metal view (frozen screen and effects), the input
// view (pen and cursor) and the SwiftUI chrome, which only takes clicks on its
// bubbles and buttons.

/// A full-screen panel that takes keys without activating XNotch, so the app
/// the user was in stays frontmost and receives the paste afterwards.
final class OverlayPanel: NSPanel {
    /// Sees every key before the window does; true consumes it.
    var keyHandler: ((NSEvent) -> Bool)?

    init(frame: CGRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        isMovable = false
        acceptsMouseMovedEvents = true
        becomesKeyOnlyIfNeeded = false
        appearance = NSAppearance(named: .darkAqua)
        setFrame(frame, display: false)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Covers the menu bar too: never pushed below it.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown || event.type == .keyUp, keyHandler?(event) == true { return }
        super.sendEvent(event)
    }

    /// Whether a text field is being typed in (its field editor has the keys).
    var isEditingText: Bool { firstResponder is NSTextView }
}

/// What the input view reports, in display-local points (top-left origin).
@MainActor
protocol OverlayInputDelegate: AnyObject {
    func penDown(on display: DisplayID, at point: CGPoint, button: Int)
    func penMoved(on display: DisplayID, to point: CGPoint, button: Int)
    func penUp(on display: DisplayID, at point: CGPoint, button: Int)
    func pointerMoved(on display: DisplayID, to point: CGPoint?)
}

/// Takes the pen: every mouse button draws, since with ⌃ held (it is in the
/// default ⌃⌥A) a click may arrive as a right-click.
final class OverlayInputView: NSView {
    let displayID: DisplayID
    weak var delegate: OverlayInputDelegate?
    private var tracking: NSTrackingArea?

    init(frame: CGRect, displayID: DisplayID) {
        self.displayID = displayID
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// No context menu for ⌃-clicks: they draw.
    override func menu(for event: NSEvent) -> NSMenu? { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate,
                                                         .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: OverlayCursor.pen) }
    override func cursorUpdate(with event: NSEvent) { OverlayCursor.pen.set() }

    private func point(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: min(max(p.x, 0), bounds.width), y: min(max(p.y, 0), bounds.height))
    }

    override func mouseDown(with event: NSEvent) { down(event) }
    override func rightMouseDown(with event: NSEvent) { down(event) }
    override func otherMouseDown(with event: NSEvent) { down(event) }
    override func mouseDragged(with event: NSEvent) { dragged(event) }
    override func rightMouseDragged(with event: NSEvent) { dragged(event) }
    override func otherMouseDragged(with event: NSEvent) { dragged(event) }
    override func mouseUp(with event: NSEvent) { up(event) }
    override func rightMouseUp(with event: NSEvent) { up(event) }
    override func otherMouseUp(with event: NSEvent) { up(event) }

    override func mouseMoved(with event: NSEvent) {
        OverlayCursor.pen.set()
        delegate?.pointerMoved(on: displayID, to: point(event))
    }

    override func mouseEntered(with event: NSEvent) {
        OverlayCursor.pen.set()
        delegate?.pointerMoved(on: displayID, to: point(event))
    }

    override func mouseExited(with event: NSEvent) { delegate?.pointerMoved(on: displayID, to: nil) }
    /// Scrolling would reach nothing useful under a frozen screen.
    override func scrollWheel(with event: NSEvent) {}
    override func keyDown(with event: NSEvent) {}

    private func down(_ event: NSEvent) {
        window?.makeFirstResponder(self)
        OverlayCursor.pen.set()
        delegate?.penDown(on: displayID, at: point(event), button: event.buttonNumber)
    }

    private func dragged(_ event: NSEvent) {
        delegate?.penMoved(on: displayID, to: point(event), button: event.buttonNumber)
    }

    private func up(_ event: NSEvent) {
        delegate?.penUp(on: displayID, at: point(event), button: event.buttonNumber)
    }
}

/// The chrome's hosting view: clicks outside its bubbles and buttons fall
/// through to the pen.
final class ChromeHostingView: NSHostingView<ChromeView> {
    var hit = HitRegion()

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview else { return nil }
        let local = convert(point, from: superview)
        let topDown = isFlipped ? local : CGPoint(x: local.x, y: bounds.height - local.y)
        guard hit.contains(topDown) else { return nil }
        return super.hitTest(point)
    }
}

@_silgen_name("CGSMainConnectionID")
private func CGSMainConnectionID() -> Int32

@_silgen_name("CGSSetConnectionProperty")
private func CGSSetConnectionProperty(_ cid: Int32, _ target: Int32, _ key: CFString, _ value: CFTypeRef) -> CGError

/// A small ring with a dot: precise to aim with, and quiet, since the
/// renderer draws the glowing pen tip around it.
enum OverlayCursor {
    /// XNotch is never activated for a session (the user's app keeps the keys
    /// for the paste), and macOS only lets the active app set the cursor unless
    /// asked otherwise. Menu Bar Folders asks the same way.
    @MainActor static func allowInBackground() {
        guard !allowed else { return }
        allowed = true
        let connection = CGSMainConnectionID()
        _ = CGSSetConnectionProperty(connection, connection, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    }

    @MainActor private static var allowed = false

    static let pen: NSCursor = {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let ring = NSBezierPath(ovalIn: CGRect(x: center.x - 5, y: center.y - 5, width: 10, height: 10))
            NSColor.black.withAlphaComponent(0.45).setStroke()
            ring.lineWidth = 3.2
            ring.stroke()
            NSColor.white.setStroke()
            ring.lineWidth = 1.6
            ring.stroke()
            let dot = NSBezierPath(ovalIn: CGRect(x: center.x - 1.2, y: center.y - 1.2, width: 2.4, height: 2.4))
            NSColor.white.setFill()
            dot.fill()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 9, y: 9))
    }()
}

/// One display's overlay.
@MainActor
final class DisplayOverlay {
    let shot: DisplayShot
    let panel: OverlayPanel
    let metal: LassoMetalView
    let input: OverlayInputView
    let chrome: ChromeHostingView
    let display: ChromeDisplay
    private(set) var isShown = false

    /// Pushed to the Metal view on every change; it reads it on its next frame.
    var scene: LassoScene {
        didSet { metal.scene = scene }
    }

    init(shot: DisplayShot, clock: SessionClock, scene: LassoScene, display: ChromeDisplay,
         model: OverlayModel, meter: LevelMeter) {
        self.shot = shot
        self.scene = scene
        self.display = display
        panel = OverlayPanel(frame: shot.frame)
        let bounds = CGRect(origin: .zero, size: shot.frame.size)

        let container = NSView(frame: bounds)
        container.wantsLayer = true
        container.autoresizesSubviews = true

        metal = LassoMetalView(frame: bounds, background: shot.image, scale: shot.scale, clock: clock, scene: scene)
        metal.autoresizingMask = [.width, .height]
        input = OverlayInputView(frame: bounds, displayID: shot.displayID)
        input.autoresizingMask = [.width, .height]

        let hit = HitRegion()
        chrome = ChromeHostingView(rootView: ChromeView(model: model, meter: meter, display: display, hit: hit))
        chrome.hit = hit
        chrome.sizingOptions = []
        chrome.safeAreaRegions = []
        chrome.frame = bounds
        chrome.autoresizingMask = [.width, .height]

        container.addSubview(metal)
        container.addSubview(input)
        container.addSubview(chrome)
        panel.contentView = container
        panel.initialFirstResponder = input
    }

    func show(makeKey: Bool) {
        isShown = true
        metal.start()
        #if DEBUG
        if LassoController.debugHeadless { return }
        #endif
        OverlayCursor.allowInBackground()
        panel.orderFrontRegardless()
        panel.makeFirstResponder(input)
        if makeKey { panel.makeKey() }
        panel.invalidateCursorRects(for: input)
    }

    /// From here on no click lands on the overlay, even while it animates out.
    func stopTakingInput() {
        panel.ignoresMouseEvents = true
        panel.keyHandler = nil
        input.delegate = nil
    }

    func close() {
        stopTakingInput()
        // Off screen first: a stalled GPU can then only delay freeing memory,
        // never leave the overlay up.
        panel.orderOut(nil)
        metal.stop()
        panel.close()
        isShown = false
    }
}
