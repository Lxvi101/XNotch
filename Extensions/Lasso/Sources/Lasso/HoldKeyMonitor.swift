import AppKit
import LassoCore

extension HoldKey {
    /// "fn", "right ⌥", "right ⌘": short enough for the notch and a picker.
    var display: String {
        switch self {
        case .fn: "fn"
        case .rightOption: "right ⌥"
        case .rightCommand: "right ⌘"
        }
    }

    /// The key codes its own flagsChanged events carry. Newer keyboards' globe key may send 179.
    fileprivate var keyCodes: Set<UInt16> {
        switch self {
        case .fn: [63, 179]
        case .rightOption: [61]
        case .rightCommand: [54]
        }
    }

    /// Whether the key is down in `raw` (modifier flags with their
    /// device-dependent bits, which tell right from left).
    fileprivate func isDown(_ raw: UInt) -> Bool {
        switch self {
        case .fn: raw & NSEvent.ModifierFlags.function.rawValue != 0
        case .rightOption: raw & HoldKeyMonitor.rightOptionBit != 0
        case .rightCommand: raw & HoldKeyMonitor.rightCommandBit != 0
        }
    }

    /// Every other modifier held in `raw`, including the same modifier's left key.
    fileprivate func others(_ raw: UInt) -> NSEvent.ModifierFlags {
        var others = NSEvent.ModifierFlags(rawValue: raw).intersection([.command, .option, .control, .shift, .function])
        switch self {
        case .fn:
            others.remove(.function)
        case .rightOption:
            if raw & HoldKeyMonitor.leftOptionBit == 0 { others.remove(.option) }
        case .rightCommand:
            if raw & HoldKeyMonitor.leftCommandBit == 0 { others.remove(.command) }
        }
        return others
    }
}

/// One modifier held on its own, fn, right ⌥ or right ⌘, as the Lasso key.
///
/// Needs no permission: macOS hands modifier changes to global monitors
/// without Accessibility or Input Monitoring (key presses it keeps back), and
/// `CGEventSource` says when a key or click last happened, which is all it
/// takes to leave shortcuts alone. Tested with an unsigned app holding
/// neither grant.
///
/// - Held alone for `holdDelay`: a hold (press now, release when it comes up).
/// - Pressed and let go sooner, alone: a tap (press and release together;
///   the controller turns that into its quiet, sticky mode).
/// - Anything else pressed or clicked meanwhile (⌘C with right ⌘, ⌥L for @):
///   not for Lasso, ignored.
@MainActor
final class HoldKeyMonitor {
    // NX_DEVICE…KEYMASK bits of the modifier flags.
    nonisolated static let leftCommandBit: UInt = 0x08
    nonisolated static let rightCommandBit: UInt = 0x10
    nonisolated static let leftOptionBit: UInt = 0x20
    nonisolated static let rightOptionBit: UInt = 0x40

    /// Long enough that a quick shortcut is over before Lasso starts, short
    /// enough that holding feels immediate.
    static let holdDelay: TimeInterval = 0.22

    /// Each gets the time (system uptime) the key really went down or came up.
    private let onPress: (TimeInterval) -> Void
    private let onRelease: (TimeInterval) -> Void
    private(set) var key: HoldKey?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    /// System uptime when the key went down alone; nil while it's up.
    private var downAt: TimeInterval?
    private var lone = false
    private(set) var isHolding = false
    private var startTimer: Timer?
    private var watchdog: Timer?
    private var watchdogMisses = 0

    /// The live modifier state; tests replace it.
    var currentFlags: () -> UInt = { UInt(CGEventSource.flagsState(.combinedSessionState).rawValue) }
    /// Whether no key was pressed and nothing clicked since `uptime`; tests replace it.
    var quiet: (_ since: TimeInterval) -> Bool = HoldKeyMonitor.nothingPressed(since:)

    init(onPress: @escaping (TimeInterval) -> Void, onRelease: @escaping (TimeInterval) -> Void) {
        self.onPress = onPress
        self.onRelease = onRelease
    }

    /// Watches `key`, replacing any before; nil stops watching.
    func set(_ key: HoldKey?) {
        stop()
        self.key = key
        guard key != nil else { return }
        // Global: while another app is in front. Local: while XNotch is, such as
        // when the overlay or Settings has the keys. Never both for one event.
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
            return event
        }
    }

    /// Stops watching; a hold under way ends as if the key came up.
    func stop() {
        if isHolding { finishHold(at: ProcessInfo.processInfo.systemUptime) }
        reset()
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
        key = nil
    }

    // MARK: Events

    func handle(_ event: NSEvent) {
        handle(keyCode: event.keyCode, flags: UInt(event.modifierFlags.rawValue), at: event.timestamp)
    }

    /// A modifier changed: `flags` is the whole state after it, `uptime` when.
    func handle(keyCode: UInt16, flags: UInt, at uptime: TimeInterval) {
        guard let key else { return }
        let down = key.isDown(flags)
        guard let downAt else {
            // Waiting for the key to go down on its own.
            guard key.keyCodes.contains(keyCode), down, key.others(flags).isEmpty else { return }
            self.downAt = uptime
            lone = true
            let timer = Timer(timeInterval: Self.holdDelay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.holdIfAlone() }
            }
            RunLoop.main.add(timer, forMode: .common)
            startTimer = timer
            return
        }
        if !down {
            keyCameUp(downAt: downAt, at: uptime)
        } else if !isHolding, !key.others(flags).isEmpty {
            // ⌘⇧… or both ⌥ keys: a shortcut, not Lasso.
            lone = false
            startTimer?.invalidate()
            startTimer = nil
        }
    }

    private func holdIfAlone() {
        startTimer = nil
        guard let key, let downAt, lone, !isHolding else { return }
        // A missed key-up: it isn't down any more.
        guard key.isDown(currentFlags()) else { return reset() }
        guard quiet(downAt) else {
            lone = false
            return
        }
        isHolding = true
        startWatchdog()
        onPress(downAt)
    }

    private func keyCameUp(downAt: TimeInterval, at uptime: TimeInterval) {
        startTimer?.invalidate()
        startTimer = nil
        if isHolding {
            finishHold(at: uptime)
        } else if lone, quiet(downAt) {
            // A tap: let go before it counted as a hold, nothing else pressed.
            onPress(downAt)
            onRelease(uptime)
        }
        reset()
    }

    private func finishHold(at uptime: TimeInterval) {
        isHolding = false
        watchdog?.invalidate()
        watchdog = nil
        onRelease(uptime)
    }

    private func reset() {
        startTimer?.invalidate()
        startTimer = nil
        watchdog?.invalidate()
        watchdog = nil
        downAt = nil
        lone = false
        isHolding = false
    }

    /// While held, checks the real key state a few times a second, so a key-up
    /// that never arrived (secure input, a sleeping display) can't leave a
    /// lasso waiting for a release. Runs only during a hold.
    private func startWatchdog() {
        watchdogMisses = 0
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkStillHeld() }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    private func checkStillHeld() {
        guard isHolding, let key, let downAt else { return }
        if key.isDown(currentFlags()) {
            watchdogMisses = 0
        } else {
            watchdogMisses += 1
            if watchdogMisses >= 2 { keyCameUp(downAt: downAt, at: ProcessInfo.processInfo.systemUptime) }
        }
    }

    /// No key pressed and no click since `uptime`. Scrolling doesn't count:
    /// a trackpad keeps sending it for a moment after a flick.
    nonisolated static func nothingPressed(since uptime: TimeInterval) -> Bool {
        let elapsed = ProcessInfo.processInfo.systemUptime - uptime
        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        return types.allSatisfy { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) >= elapsed }
    }
}
