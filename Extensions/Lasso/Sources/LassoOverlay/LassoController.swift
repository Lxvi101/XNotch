import AppKit
import Carbon.HIToolbox
import Foundation
import LassoCore
import LassoInspect
import LassoOutput
import LassoRender
import LassoVoice
import SwiftUI

/// What the overlay tells the extension, which owns the notch.
public struct LassoHooks {
    /// The capture is on the clipboard (and saved); show it in the notch.
    public var didFinish: @MainActor (LassoExport, LassoHistory.Entry) -> Void
    /// Something stopped a session from starting or finishing, in one sentence
    /// (e.g. Screen Recording missing). `needsScreenRecording` asks the extension
    /// to open its permission guide.
    public var problem: @MainActor (_ message: String, _ needsScreenRecording: Bool) -> Void
    /// Trackpad tick, respecting the user's haptics setting.
    public var tick: @MainActor () -> Void
    /// Right before `didFinish`: whether the capture was pasted into the app the
    /// session began over (`appName`), or is only on the clipboard.
    public var delivered: @MainActor (_ pasted: Bool, _ appName: String?) -> Void

    public init(didFinish: @escaping @MainActor (LassoExport, LassoHistory.Entry) -> Void,
                problem: @escaping @MainActor (String, Bool) -> Void,
                tick: @escaping @MainActor () -> Void,
                delivered: @escaping @MainActor (Bool, String?) -> Void = { _, _ in }) {
        self.didFinish = didFinish
        self.problem = problem
        self.tick = tick
        self.delivered = delivered
    }
}

/// Runs lasso sessions: freezes the screen when the key goes down, takes the
/// marks and the voice, and turns them into an export when it ends.
///
/// Hold the key: listen and draw; letting go finishes. Tap it (let go within
/// ~0.35 s without drawing): the overlay stays, silent; hold the key or Space
/// to talk, Return finishes, Escape cancels, ⌘Z takes back the last mark.
///
/// The overlay covers every display of a machine that may be reached only
/// remotely, so every path out is guarded: Escape always cancels (also when
/// another window has the keys, given Accessibility), a missed key-up is
/// noticed from the modifier keys, ten idle minutes cancel, and a session that
/// can't finish is torn down rather than left on screen.
@MainActor
public final class LassoController {
    public private(set) var isActive = false

    /// Let go sooner than this without drawing and it was a tap.
    static let tapLimit: Double = 0.35
    /// No input for this long cancels the session.
    static let idleLimit: Double = 600
    /// Strokes shorter than this (points of travel) were clicks, not marks.
    static let minStrokeLength: CGFloat = 14
    /// How long the screenshot may take before the session gives up.
    static let captureTimeout: Double = 8
    /// How long finishing may take (transcripts, writing files) before the
    /// overlay is taken down regardless.
    static let finishTimeout: Double = 25

    private let settings: LassoSettings
    private let history: LassoHistory
    private let hooks: LassoHooks
    private var session: Session?
    /// Counts sessions and cancellations, so work that outlives its session
    /// (a paste after the exit animation) can tell it's stale.
    private var generation = 0
    /// Overlays playing their exit animation.
    private var leaving: [DisplayOverlay] = []
    private var observers: [NSObjectProtocol] = []

    public init(settings: LassoSettings, history: LassoHistory, hooks: LassoHooks) {
        self.settings = settings
        self.history = history
        self.hooks = hooks
        observeSystem()
    }

    // MARK: Hot key

    /// The Lasso key went down (from the Carbon hot key).
    public func hotKeyPressed() { hotKeyPressed(viaHoldKey: false, at: nil) }

    /// The Lasso key went down: the shortcut, or (`viaHoldKey`) the lone hold
    /// key (fn, right ⌥, right ⌘). `uptime` is the key event's own timestamp
    /// (system uptime, like `NSEvent.timestamp`), so telling a tap from a hold
    /// doesn't depend on how long the press waited in the queue.
    public func hotKeyPressed(viaHoldKey: Bool, at uptime: TimeInterval? = nil) {
        guard let s = session else { return start(viaHoldKey: viaHoldKey, at: uptime) }
        s.lastInputAt = s.clock.now()
        if s.keyHeld {
            // The other key while one is held (⌃⌥A during an fn hold): it doesn't
            // start or end anything; only the key that began the hold can.
            guard viaHoldKey == s.heldViaHoldKey else { return }
            // The same key again while we think it's down: its release went missing.
            hotKeyReleased(viaHoldKey: viaHoldKey, at: uptime)
            guard session === s else { return }
        }
        switch s.stage {
        case .sticky:
            s.keyHeld = true
            s.heldViaHoldKey = viaHoldKey
            s.modifierMisses = 0
            s.keyDownAt = s.clock.now()
            s.keyDownUptime = uptime
            startListening(s)
        case .capturing, .holding, .finishing, .done:
            break
        }
    }

    /// The Lasso key came up.
    public func hotKeyReleased() { hotKeyReleased(viaHoldKey: nil, at: nil) }

    /// The Lasso key came up. `viaHoldKey` says which key (nil: whichever is
    /// held); a release of the other key is ignored. `uptime` is the event's
    /// timestamp, as for the press.
    public func hotKeyReleased(viaHoldKey: Bool?, at uptime: TimeInterval? = nil) {
        guard let s = session, s.keyHeld else { return }
        if let viaHoldKey, viaHoldKey != s.heldViaHoldKey { return }
        s.keyHeld = false
        s.modifierMisses = 0
        // From the events' own times when both are known: a release that waited
        // behind building the overlay still counts as the tap it was.
        let held: Double
        if let down = s.keyDownUptime, let up = uptime, up >= down {
            held = up - down
        } else {
            held = s.clock.now() - s.keyDownAt
        }
        switch s.stage {
        case .capturing:
            // Let go before the overlay was even up: nothing was seen or drawn, so
            // it opens in tap mode. A real tap's sound is thrown away; a longer
            // hold keeps what was said, shown as the general note.
            s.releasedWhileCapturing = true
            if held < Self.tapLimit { resetVoice(s) } else { stopListening(s) }
        case .holding:
            // A key-up queued behind building the overlay arrives late. If the
            // keys were already up when the overlay appeared, nothing could have
            // been drawn: it was a tap (keeping any words if it was a long one).
            let shownFor = s.clock.now() - s.shownAt
            let upBeforeShown = s.keyDownAtShow == false || (s.keyDownAtShow == nil && shownFor < 0.25 && held < 1)
            if !s.drewThisHold, held < Self.tapLimit || upBeforeShown {
                enterSticky(s, discardSpeech: held < Self.tapLimit)
            } else if s.drawing != nil {
                // The stroke may finish, but the microphone stops with the key.
                s.finishOnPenUp = true
                stopListening(s)
            } else {
                finish(s)
            }
        case .sticky:
            if !s.spaceHeld { stopListening(s) }
        case .finishing, .done:
            break
        }
    }

    /// Ends any session without keeping it (extension switched off, etc.),
    /// right away: windows close now, nothing is left behind.
    public func cancel() {
        generation &+= 1
        if let s = session {
            s.voice?.cancel()
            s.stage = .done
            s.stopWatching()
            s.overlays.forEach { $0.close() }
            session = nil
        }
        leaving.forEach { $0.close() }
        leaving = []
        isActive = false
        NSCursor.arrow.set()
    }

    // MARK: Starting

    private func start(viaHoldKey: Bool, at uptime: TimeInterval?) {
        let s = Session(model: OverlayModel(micAvailable: settings.listenWhileHolding,
                                            shortcutText: ShortcutText.holdText(shortcut: settings.shortcut, holdKey: settings.holdKey,
                                                                                startedWithHoldKey: viaHoldKey)))
        session = s
        isActive = true
        s.keyHeld = true
        s.heldViaHoldKey = viaHoldKey
        s.keyDownAt = s.clock.now()
        s.keyDownUptime = uptime
        s.lastInputAt = s.keyDownAt
        s.frontmostApp = Self.userApp()
        generation &+= 1
        s.generation = generation
        readFocus(s)
        wireActions(s)

        // The screenshot starts first and off the main thread; the microphone
        // opens meanwhile, so the first words aren't lost.
        let capture = Task.detached(priority: .userInitiated) { try await ScreenCapture.captureDisplays() }
        if settings.listenWhileHolding {
            makeVoice(s)
            startListening(s)
        }
        startWatching(s)

        Task { [weak self] in
            let result = await capture.result
            guard let self, self.session === s, s.stage == .capturing else { return }
            switch result {
            case .success(let shots): self.present(s, shots: shots)
            case .failure(let error): self.abort(s, error)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.captureTimeout) { [weak self, weak s] in
            guard let self, let s, self.session === s, s.stage == .capturing else { return }
            self.abort(s, ScreenCaptureError.failed("The screenshot took too long."))
        }
    }

    /// Shows one overlay per display.
    private func present(_ s: Session, shots: [DisplayShot]) {
        guard !shots.isEmpty else { return abort(s, ScreenCaptureError.failed("No display to capture.")) }
        s.shots = shots
        let notch = Self.notchPoint()
        let mouse = NSEvent.mouseLocation
        let mouseShot = shots.first { $0.frame.contains(mouse) }
        let home = mouseShot?.displayID ?? Self.notchDisplayID(in: shots) ?? shots[0].displayID
        let effects: EffectLevel = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .subtle : settings.effects
        let now = s.clock.now()

        for shot in shots {
            let local = notch.map { CGPoint(x: $0.x - shot.frame.minX, y: shot.frame.maxY - $0.y) }
                ?? CGPoint(x: shot.size.width / 2, y: 0)
            let pointer = shot.displayID == mouseShot?.displayID
                ? CGPoint(x: mouse.x - shot.frame.minX, y: shot.frame.maxY - mouse.y) : nil
            let scene = LassoScene(size: shot.size, pointer: pointer, isListening: s.model.isListening,
                                   appearedAt: now, notchPoint: local, effects: effects)
            let display = ChromeDisplay(id: shot.displayID, size: shot.size, notchPoint: local, isHome: shot.displayID == home)
            let overlay = DisplayOverlay(shot: shot, clock: s.clock, scene: scene, display: display,
                                         model: s.model, meter: s.meter)
            overlay.input.delegate = self
            overlay.panel.keyHandler = { [weak self] event in self?.handleKey(event) ?? false }
            s.overlays.append(overlay)
        }
        s.model.pointerDisplay = mouseShot?.displayID
        s.shownAt = s.clock.now()
        s.stage = .holding
        s.model.phase = .holding
        for overlay in s.overlays { overlay.show(makeKey: overlay.shot.displayID == home) }
        watchKeyFocus(s)
        hooks.tick()

        s.keyDownAtShow = s.keyHeld ? holdKeysDown(s) : nil
        if s.releasedWhileCapturing { enterSticky(s, discardSpeech: false) }
    }

    /// The screenshot failed: nothing was shown, so nothing to animate.
    private func abort(_ s: Session, _ error: Error) {
        s.voice?.cancel()
        s.stage = .done
        s.stopWatching()
        s.overlays.forEach { $0.close() }
        if session === s { session = nil }
        isActive = session != nil
        NSCursor.arrow.set()
        let needsPermission: Bool
        let message: String
        switch error as? ScreenCaptureError {
        case .notAuthorized?:
            needsPermission = true
            message = "Lasso needs Screen Recording to freeze the screen."
        case .failed(let reason)?:
            needsPermission = !ScreenCapture.isAuthorized
            message = needsPermission ? "Lasso needs Screen Recording to freeze the screen."
                : "Lasso couldn't take a screenshot. \(reason)"
        case nil:
            needsPermission = !ScreenCapture.isAuthorized
            message = needsPermission ? "Lasso needs Screen Recording to freeze the screen."
                : "Lasso couldn't take a screenshot. \(error.localizedDescription)"
        }
        hooks.problem(message, needsPermission)
    }

    private func wireActions(_ s: Session) {
        s.model.actions = OverlayModel.Actions(
            done: { [weak self, weak s] in if let self, let s, self.session === s { self.finish(s) } },
            cancel: { [weak self, weak s] in if let self, let s, self.session === s { self.cancelSession(s) } },
            beginEdit: { [weak self, weak s] id in if let self, let s, self.session === s { self.beginEdit(s, id) } },
            commitEdit: { [weak self, weak s] in if let self, let s, self.session === s { self.commitEdit(s) } }
        )
    }

    // MARK: Modes

    /// The key was tapped: the overlay stays, the microphone goes off. A real
    /// tap's fraction of a second of sound is thrown away.
    private func enterSticky(_ s: Session, discardSpeech: Bool) {
        s.stage = .sticky
        s.keyHeld = false
        if discardSpeech { resetVoice(s) } else { stopListening(s) }
        withAnimation(.spring(response: 0.4, dampingFraction: 0.82)) { s.model.phase = .sticky }
        syncListening(s)
    }

    // MARK: Voice

    private func makeVoice(_ s: Session) {
        let config = TranscriptionConfig(source: settings.transcription, language: settings.language,
                                         liveCaptions: settings.liveCaptions)
        let voice = VoiceCapture(config: config)
        voice.onUpdate = { [weak self, weak s, weak voice] update in
            guard let self, let s, let voice, self.session === s, s.voice === voice else { return }
            self.apply(update, s)
        }
        s.voice = voice
        observeLevel(s, voice)
    }

    /// The fraction of a second heard during a tap is thrown away with a fresh
    /// microphone, so a silent session never sends a blip of noise off.
    private func resetVoice(_ s: Session) {
        guard let old = s.voice else { return }
        old.onUpdate = nil
        old.cancel()
        s.voice = nil
        makeVoice(s)
        syncListening(s)
    }

    private func startListening(_ s: Session) {
        guard let voice = s.voice, s.model.micAvailable else { return }
        // Decided before the note being typed closes, so the words go to it.
        let target = currentTarget(s)
        if s.model.editingID != nil { commitEdit(s) }
        setTarget(s, target)
        do {
            try voice.setListening(true)
            s.model.micProblem = nil
        } catch VoiceCaptureError.speechRecognitionNotAllowed {
            s.model.micProblem = "Speech Recognition isn't allowed"
            s.model.micAvailable = false
        } catch VoiceCaptureError.speechRecognitionUnavailable {
            s.model.micProblem = "This Mac can't transcribe this language"
            s.model.micAvailable = false
        } catch {
            s.model.micProblem = "Couldn't open the microphone"
            s.model.micAvailable = false
        }
        syncListening(s)
    }

    private func stopListening(_ s: Session) {
        try? s.voice?.setListening(false)
        syncListening(s)
    }

    /// Speech goes to the note being typed, else the mark last drawn or opened,
    /// else the newest mark, else the general note.
    private func currentTarget(_ s: Session) -> UUID? {
        if let id = s.model.editingID { return id }
        if let id = s.model.targetID, s.model.mark(id) != nil { return id }
        return s.model.marks.last?.id
    }

    private func setTarget(_ s: Session, _ id: UUID?) {
        s.model.targetID = id
        s.voice?.setTarget(id)
    }

    /// Mirrors whether the microphone is really on into the chrome and scenes.
    private func syncListening(_ s: Session) {
        let on = s.voice?.isListening ?? false
        if s.model.isListening != on {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { s.model.isListening = on }
        }
        for overlay in s.overlays where overlay.scene.isListening != on { overlay.scene.isListening = on }
        if !on { pushLevel(s, 0) }
    }

    /// Follows the voice level (~30 times a second) into the bars and the
    /// scenes, without any SwiftUI view above the bars reading it.
    private func observeLevel(_ s: Session, _ voice: VoiceCapture) {
        withObservationTracking {
            _ = voice.level
            _ = voice.isListening
        } onChange: { [weak self, weak s, weak voice] in
            DispatchQueue.main.async {
                guard let self, let s, let voice, self.session === s, s.voice === voice else { return }
                self.pushLevel(s, voice.isListening ? voice.level : 0)
                if s.model.isListening != voice.isListening { self.syncListening(s) }
                self.observeLevel(s, voice)
            }
        }
    }

    private func pushLevel(_ s: Session, _ level: Float) {
        if s.meter.level != level { s.meter.level = level }
        for overlay in s.overlays where overlay.scene.voiceLevel != level { overlay.scene.voiceLevel = level }
    }

    private func apply(_ update: NoteUpdate, _ s: Session) {
        if let id = update.target, s.removed.contains(id) { return }
        // Words meant for a stroke that turned out to be a click are merged at the end.
        if let id = update.target, s.reroutes[id] != nil { return }
        let note: NoteItem
        if let id = update.target {
            guard let mark = s.model.mark(id) else { return }
            note = mark.note
        } else {
            note = s.model.general
        }
        switch update.phase {
        case .live:
            note.live = update.text
            note.state = .listening
        case .transcribing:
            note.state = .transcribing
            if !update.text.trimmed.isEmpty { note.live = update.text }
        case .final:
            note.setSpoken(update.text, failed: false, keepLive: note.state == .listening && s.model.targetID == update.target)
        case .failed:
            note.setSpoken(update.text, failed: true, keepLive: false)
        }
    }

    // MARK: Pen

    fileprivate func penDownImpl(_ s: Session, display: DisplayID, point: CGPoint, button: Int) {
        guard s.stage == .holding || s.stage == .sticky, s.drawing == nil, let overlay = s.overlay(display) else { return }
        s.lastInputAt = s.clock.now()
        // A click that only ends typing a note shouldn't also mark what's under it.
        s.wasEditingAtPenDown = s.model.editingID != nil
        if s.model.editingID != nil { commitEdit(s) }
        if s.model.hover != nil { s.model.hover = nil }
        let stroke = LassoStroke(displayID: display, points: [point], startedAt: s.clock.now())
        let mark = MarkItem(number: s.model.marks.count + 1, stroke: stroke,
                            bubble: Self.penBubble(at: point, in: overlay.shot.size))
        s.model.marks.append(mark)
        s.drawing = Drawing(id: mark.id, button: button, previousTarget: s.model.targetID)
        if s.stage == .holding { s.drewThisHold = true }
        setTarget(s, mark.id)
        if s.model.pointerDisplay != display { s.model.pointerDisplay = display }
        overlay.scene.isPenDown = true
        overlay.scene.pointer = point
        refreshStrokes(s, display: display)
        updatePill(s, display: display, point: point)
    }

    fileprivate func penMovedImpl(_ s: Session, display: DisplayID, point: CGPoint, button: Int) {
        guard let drawing = s.drawing, drawing.button == button, let mark = s.model.mark(drawing.id),
              let overlay = s.overlay(mark.displayID) else { return }
        s.lastInputAt = s.clock.now()
        if let last = mark.stroke.points.last, LassoGeometry.distance(last, point) < 0.75 { return }
        mark.stroke.points.append(point)
        overlay.scene.pointer = point
        refreshStrokes(s, display: mark.displayID)
        updatePill(s, display: mark.displayID, point: point)
    }

    fileprivate func penUpImpl(_ s: Session, display: DisplayID, point: CGPoint, button: Int) {
        guard let drawing = s.drawing, drawing.button == button else { return }
        s.drawing = nil
        s.lastInputAt = s.clock.now()
        if let mark = s.model.mark(drawing.id), let overlay = s.overlay(mark.displayID) {
            if let last = mark.stroke.points.last, LassoGeometry.distance(last, point) >= 0.75 {
                mark.stroke.points.append(point)
            }
            mark.stroke.endedAt = s.clock.now()
            let points = mark.stroke.points
            let box = LassoGeometry.bounds(of: points)
            if LassoGeometry.length(of: points) < Self.minStrokeLength || max(box.width, box.height) < 8 {
                // A click, not a stroke: its words go back where they were going,
                // and the element under it may become a mark.
                s.model.marks.removeAll { $0.id == mark.id }
                s.reroutes[mark.id] = drawing.previousTarget
                setTarget(s, drawing.previousTarget)
                if !s.wasEditingAtPenDown { markElement(s, display: mark.displayID, at: point) }
            } else {
                mark.stroke.isClosed = LassoGeometry.isClosedLoop(points)
                let smooth = LassoGeometry.smooth(points, closed: mark.stroke.isClosed)
                let others = Self.obstacles(among: s.model.marks, on: mark.displayID, excluding: mark.id)
                withAnimation(.spring(response: 0.42, dampingFraction: 0.84)) {
                    mark.badge = LassoGeometry.badgeAnchor(for: smooth, in: overlay.shot.size)
                    mark.bubble = Self.placeBubble(around: smooth, in: overlay.shot.size, avoiding: others)
                    mark.isDrawing = false
                    Self.reflowBubbles(s.model.marks, on: mark.displayID, in: overlay.shot.size)
                }
                hooks.tick()
                inspect(s, mark)
                if s.stage == .sticky, !s.model.isListening { beginEdit(s, mark.id) }
            }
            overlay.scene.isPenDown = false
            refreshStrokes(s, display: mark.displayID)
        }
        if s.finishOnPenUp {
            s.finishOnPenUp = false
            finish(s)
        }
    }

    fileprivate func pointerMovedImpl(_ s: Session, display: DisplayID, point: CGPoint?) {
        guard s.stage != .done, s.stage != .capturing else { return }
        s.lastInputAt = s.clock.now()
        if s.drawing != nil { return }
        for overlay in s.overlays {
            let p = overlay.shot.displayID == display ? point : (point == nil ? overlay.scene.pointer : nil)
            if overlay.scene.pointer != p { overlay.scene.pointer = p }
        }
        updateHover(s, display: display, point: point)
        guard let point else { return }
        if s.model.pointerDisplay != display { s.model.pointerDisplay = display }
        updatePill(s, display: display, point: point)
    }

    private func refreshStrokes(_ s: Session, display: DisplayID) {
        guard let overlay = s.overlay(display) else { return }
        overlay.scene.strokes = s.model.marks.filter { $0.displayID == display }.map(\.renderStroke)
    }

    /// The pill steps aside while the pen works near it (it sits bottom centre).
    private func updatePill(_ s: Session, display: DisplayID, point: CGPoint) {
        guard let overlay = s.overlay(display) else { return }
        let size = overlay.shot.size
        let zone = CGRect(x: size.width / 2 - 280, y: size.height - 150, width: 560, height: 150)
        let dim = zone.contains(point) && (s.stage == .holding || s.drawing != nil)
        if s.model.pillDimmed != dim { s.model.pillDimmed = dim }
    }

    // MARK: Notes

    private func beginEdit(_ s: Session, _ id: UUID) {
        guard s.stage == .sticky, let mark = s.model.mark(id), !mark.isDrawing, s.model.editingID != id else { return }
        if s.model.editingID != nil { commitEdit(s) }
        s.editBaseline = mark.note.spokenRaw
        s.model.draft = mark.note.finalText
        s.model.editingID = id
        setTarget(s, id)
        s.overlay(mark.displayID)?.panel.makeKey()
    }

    private func commitEdit(_ s: Session) {
        guard let id = s.model.editingID else { return }
        let text = s.model.draft
        for overlay in s.overlays where overlay.panel.isEditingText {
            overlay.panel.makeFirstResponder(overlay.input)
        }
        s.model.editingID = nil
        s.model.draft = ""
        s.model.mark(id)?.note.replaceWithTyped(text, baseline: s.editBaseline)
    }

    private func undoLastMark(_ s: Session) {
        guard s.drawing == nil, s.stage == .holding || s.stage == .sticky, let last = s.model.marks.last else { return }
        if s.model.editingID == last.id {
            for overlay in s.overlays where overlay.panel.isEditingText { overlay.panel.makeFirstResponder(overlay.input) }
            s.model.editingID = nil
            s.model.draft = ""
        }
        withAnimation(.easeOut(duration: 0.18)) { _ = s.model.marks.popLast() }
        s.removed.insert(last.id)
        if s.model.targetID == last.id { setTarget(s, s.model.marks.last?.id) }
        refreshStrokes(s, display: last.displayID)
        hooks.tick()
    }

    // MARK: Elements

    /// Names what a finished mark points at, without holding up the pen.
    private func inspect(_ s: Session, _ mark: MarkItem, clicked: UIElementInfo? = nil) {
        guard settings.identifyElements, let overlay = s.overlay(mark.displayID) else { return }
        let shot = overlay.shot
        let points = mark.stroke.points
        let closed = mark.stroke.isClosed
        let id = mark.id
        s.pendingLookups += 1
        Task { [weak self, weak s] in
            let found = await ElementInspector.inspect(points: points, closed: closed, in: shot)
            guard let self, let s else { return }
            s.pendingLookups -= 1
            guard self.session === s, s.stage != .done, let item = s.model.mark(id), var target = found else { return }
            if let clicked { target.elements = [clicked] + target.elements.filter { $0 != clicked } }
            withAnimation(.easeOut(duration: 0.2)) { item.target = target }
        }
    }

    /// A click marks the control under it, when Accessibility can say what it is.
    private func markElement(_ s: Session, display: DisplayID, at point: CGPoint) {
        guard settings.identifyElements, ElementInspector.isAuthorized, let overlay = s.overlay(display) else { return }
        // A click on (or near) a note is about the note, not the page under it.
        let onNote = s.model.marks.contains {
            $0.displayID == display && Self.bubbleRect($0.bubble, text: $0.note.shownText).insetBy(dx: -6, dy: -6).contains(point)
        }
        guard !onNote else { return }
        let shot = overlay.shot
        s.pendingLookups += 1
        Task { [weak self, weak s] in
            let element = await ElementInspector.element(at: point, in: shot)
            guard let self, let s else { return }
            s.pendingLookups -= 1
            guard self.session === s, s.stage == .holding || s.stage == .sticky || s.stage == .finishing,
                  let element, s.drawing == nil else { return }
            self.addElementMark(s, element, display: display)
        }
    }

    /// A closed mark drawn as a rounded rectangle around the element, so the
    /// renderer and the export treat it like any loop.
    private func addElementMark(_ s: Session, _ element: UIElementInfo, display: DisplayID) {
        guard let overlay = s.overlay(display), let frame = Self.usableFrame(element.frame, in: overlay.shot.size) else { return }
        let size = overlay.shot.size
        let outline = frame.insetBy(dx: -6, dy: -6).intersection(CGRect(origin: .zero, size: size).insetBy(dx: 2, dy: 2))
        let points = Self.roundedRectPoints(outline, radius: 9, spacing: 4)
        let now = s.clock.now()
        let stroke = LassoStroke(displayID: display, points: points, startedAt: now, endedAt: now, isClosed: true)
        let others = Self.obstacles(among: s.model.marks, on: display, excluding: nil)
        let mark = MarkItem(number: s.model.marks.count + 1, stroke: stroke,
                            bubble: Self.placeBubble(around: points, in: size, avoiding: others))
        mark.badge = LassoGeometry.badgeAnchor(for: points, in: size)
        mark.isDrawing = false
        let window = overlay.shot.window(at: CGPoint(x: frame.midX, y: frame.midY))
        mark.target = MarkTarget(appName: window?.appName, bundleID: window?.bundleID, windowTitle: window?.title,
                                 elements: [element])
        withAnimation(.spring(response: 0.42, dampingFraction: 0.84)) {
            s.model.marks.append(mark)
            Self.reflowBubbles(s.model.marks, on: display, in: size)
        }
        refreshStrokes(s, display: display)
        hooks.tick()
        guard s.stage != .finishing else { return }
        setTarget(s, mark.id)
        inspect(s, mark, clicked: element)
        if s.stage == .sticky, !s.model.isListening { beginEdit(s, mark.id) }
    }

    /// Outlines the element a click would mark, while the key is held and in
    /// tap mode, at most ten lookups a second and one at a time.
    private func updateHover(_ s: Session, display: DisplayID, point: CGPoint?) {
        guard s.stage == .holding || s.stage == .sticky, s.drawing == nil, s.model.editingID == nil, settings.identifyElements,
              ElementInspector.isAuthorized, let point, let overlay = s.overlay(display) else {
            s.hoverPoint = nil
            if s.model.hover != nil { s.model.hover = nil }
            return
        }
        s.hoverPoint = (display, point)
        let now = s.clock.now()
        guard !s.hoverInFlight else { return }
        let wait = 0.1 - (now - s.lastHoverAt)
        if wait > 0 {
            s.hoverInFlight = true
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self, weak s] in
                guard let self, let s, self.session === s else { return }
                s.hoverInFlight = false
                if let latest = s.hoverPoint { self.updateHover(s, display: latest.display, point: latest.point) }
            }
            return
        }
        s.hoverInFlight = true
        s.lastHoverAt = now
        let shot = overlay.shot
        Task { [weak self, weak s] in
            let element = await ElementInspector.element(at: point, in: shot)
            guard let self, let s, self.session === s else { return }
            s.hoverInFlight = false
            guard s.stage == .holding || s.stage == .sticky, s.drawing == nil, s.model.editingID == nil,
                  let latest = s.hoverPoint, latest.display == display else {
                if s.model.hover != nil { s.model.hover = nil }
                return
            }
            let hover = element.flatMap { Self.usableFrame($0.frame, in: shot.size) }.map { HoverHighlight(displayID: display, frame: $0) }
            if s.model.hover != hover { s.model.hover = hover }
            if latest.point != point { self.updateHover(s, display: latest.display, point: latest.point) }
        }
    }

    /// An element frame worth outlining: on screen, not a speck, not the whole page.
    private static func usableFrame(_ frame: CGRect, in size: CGSize) -> CGRect? {
        let visible = frame.intersection(CGRect(origin: .zero, size: size))
        guard !visible.isNull, visible.width >= 4, visible.height >= 4,
              visible.width * visible.height < size.width * size.height * 0.6 else { return nil }
        return visible
    }

    /// A rounded rectangle as evenly spaced points, clockwise from the top edge, closed.
    static func roundedRectPoints(_ rect: CGRect, radius: CGFloat, spacing: CGFloat) -> [CGPoint] {
        let r = max(0, min(radius, rect.width / 2, rect.height / 2))
        var points: [CGPoint] = []
        func line(_ a: CGPoint, _ b: CGPoint) {
            let steps = max(1, Int(LassoGeometry.distance(a, b) / spacing))
            for i in 0..<steps {
                let t = CGFloat(i) / CGFloat(steps)
                points.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
            }
        }
        func arc(_ center: CGPoint, from start: CGFloat, to end: CGFloat) {
            let steps = max(2, Int(r * abs(end - start) / spacing))
            for i in 0..<steps {
                let angle = start + (end - start) * CGFloat(i) / CGFloat(steps)
                points.append(CGPoint(x: center.x + r * cos(angle), y: center.y + r * sin(angle)))
            }
        }
        // y grows downward, so -π/2 points up.
        line(CGPoint(x: rect.minX + r, y: rect.minY), CGPoint(x: rect.maxX - r, y: rect.minY))
        arc(CGPoint(x: rect.maxX - r, y: rect.minY + r), from: -.pi / 2, to: 0)
        line(CGPoint(x: rect.maxX, y: rect.minY + r), CGPoint(x: rect.maxX, y: rect.maxY - r))
        arc(CGPoint(x: rect.maxX - r, y: rect.maxY - r), from: 0, to: .pi / 2)
        line(CGPoint(x: rect.maxX - r, y: rect.maxY), CGPoint(x: rect.minX + r, y: rect.maxY))
        arc(CGPoint(x: rect.minX + r, y: rect.maxY - r), from: .pi / 2, to: .pi)
        line(CGPoint(x: rect.minX, y: rect.maxY - r), CGPoint(x: rect.minX, y: rect.minY + r))
        arc(CGPoint(x: rect.minX + r, y: rect.minY + r), from: .pi, to: .pi * 1.5)
        if let first = points.first { points.append(first) }
        return points
    }

    // MARK: Keys

    /// Keys reaching an overlay. Escape cancels, always; Return finishes (or
    /// ends typing a note); Space talks in tap mode; ⌘Z takes back a mark.
    private func handleKey(_ event: NSEvent) -> Bool {
        guard let s = session, s.stage != .done, s.stage != .capturing else { return false }
        s.lastInputAt = s.clock.now()
        let editing = s.overlays.contains { $0.panel.isEditingText }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let code = Int(event.keyCode)

        if event.type == .keyUp {
            if code == kVK_Space, s.spaceHeld {
                s.spaceHeld = false
                if s.stage == .sticky, !s.keyHeld { stopListening(s) }
                return true
            }
            return !editing
        }

        if code == kVK_Escape {
            escapePressed(s)
            return true
        }
        if s.stage == .finishing { return true }

        switch code {
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if editing, !flags.contains(.command) {
                commitEdit(s)
            } else {
                finish(s)
            }
            return true
        case kVK_Space where !editing && flags.isEmpty:
            if !event.isARepeat, s.stage == .sticky, !s.spaceHeld {
                s.spaceHeld = true
                startListening(s)
            }
            return true
        default:
            if !editing, flags == .command, event.charactersIgnoringModifiers?.lowercased() == "z" {
                undoLastMark(s)
                return true
            }
            if editing, flags.contains(.command), let action = Self.editAction(event, flags: flags) {
                // XNotch has no Edit menu to turn these into actions, so the field gets them here.
                return NSApp.sendAction(action, to: nil, from: nil)
            }
            // Stray keys do nothing (and don't beep); a note field gets its typing.
            return !editing
        }
    }

    /// Escape cancels, except once the capture is on the clipboard: then it's
    /// kept, and the overlay is leaving anyway.
    private func escapePressed(_ s: Session) {
        if s.stage == .finishing, s.model.copied { return }
        cancelSession(s)
    }

    /// Ends the stroke being drawn where it is, for when its mouse-up never came
    /// or Return was pressed mid-stroke.
    private func forcePenUp(_ s: Session) {
        guard let drawing = s.drawing, let mark = s.model.mark(drawing.id) else {
            s.drawing = nil
            return
        }
        penUpImpl(s, display: mark.displayID, point: mark.stroke.points.last ?? .zero, button: drawing.button)
    }

    /// ⌘X, ⌘C, ⌘V, ⌘A, ⌘Z and ⇧⌘Z for a note field.
    private static func editAction(_ event: NSEvent, flags: NSEvent.ModifierFlags) -> Selector? {
        switch (event.charactersIgnoringModifiers?.lowercased(), flags.contains(.shift)) {
        case ("x", false): #selector(NSText.cut(_:))
        case ("c", false): #selector(NSText.copy(_:))
        case ("v", false): #selector(NSText.paste(_:))
        case ("a", false): #selector(NSText.selectAll(_:))
        case ("z", false): Selector(("undo:"))
        case ("z", true): Selector(("redo:"))
        default: nil
        }
    }

    // MARK: Finishing

    /// Return, Done, or the key let go. Letting go mid-stroke waits for the pen
    /// (`finishOnPenUp`); everything else finishes now.
    private func finish(_ s: Session) {
        guard s.stage == .holding || s.stage == .sticky else { return }
        if s.drawing != nil {
            s.finishOnPenUp = false
            forcePenUp(s)
            guard s.stage == .holding || s.stage == .sticky else { return }
        }
        commitEdit(s)
        s.stage = .finishing
        s.keyHeld = false
        s.spaceHeld = false
        s.finishStartedAt = s.clock.now()
        for note in [s.model.general] + s.model.marks.map(\.note) where note.state == .listening {
            note.state = .transcribing
        }
        withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
            s.model.phase = .finishing
            s.model.isListening = false
            s.model.pillDimmed = false
            s.model.hover = nil
        }
        for overlay in s.overlays {
            overlay.scene.isListening = false
            overlay.scene.isPenDown = false
        }
        pushLevel(s, 0)

        let voice = s.voice
        Task { [weak self] in
            let spoken = await voice?.finish(timeout: 6) ?? SpokenNotes()
            // Element names still being read get until half a second after letting go.
            while s.pendingLookups > 0, s.clock.now() < s.finishStartedAt + 0.5 {
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
            guard let self, self.session === s, s.stage == .finishing else { return }
            self.complete(s, spoken: spoken)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.finishTimeout) { [weak self, weak s] in
            guard let self, let s, self.session === s, s.stage == .finishing else { return }
            s.voice?.cancel()
            self.leave(s, .cancel)
            self.hooks.problem("Lasso took too long to finish this capture, so it was dropped.", false)
        }
    }

    /// Folds what was said into the marks and writes the capture out.
    private func complete(_ s: Session, spoken: SpokenNotes) {
        merge(spoken, into: s)
        let marks = s.model.marks.filter { !$0.isDrawing }.map { item -> LassoMark in
            let text = item.note.finalText
            let state: NoteState = item.note.state == .failed ? .failed : (text.isEmpty ? .empty : .done)
            return LassoMark(number: item.number, stroke: item.stroke, note: text, liveCaption: item.note.live,
                             noteState: state, target: item.target)
        }
        let general = s.model.general.finalText
        guard !marks.isEmpty || !general.isEmpty else { return cancelSession(s) }

        let capture = LassoCapture(shots: s.shots, marks: marks, generalNote: general)
        let notesShownAt = s.clock.now()
        let hasNotes = !general.isEmpty || marks.contains { !$0.note.isEmpty }
        let folder = settings.saveFolder
        let includeContext = settings.includeAppContext

        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                try LassoComposer.export(capture, to: folder, includeAppContext: includeContext)
            }.result
            guard let self, self.session === s, s.stage == .finishing else {
                // Cancelled while the files were being written: nothing of it stays on disk.
                if case .success(let export) = result { LassoComposer.discard(export) }
                return
            }
            switch result {
            case .failure(let error):
                self.cancelSession(s)
                self.hooks.problem("Lasso couldn't save the capture. \(error.localizedDescription)", false)
            case .success(let export):
                self.copy(export)
                let entry = self.history.add(export)
                let app = s.frontmostApp
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    s.model.pasteTarget = self.settings.autoPaste && AXIsProcessTrusted() ? app?.localizedName : nil
                    s.model.copied = true
                }
                // A beat to read the final notes (and "Copied") before it all flies off.
                let beat = hasNotes ? 0.95 : 0.4
                let wait = max(0.35, beat - (s.clock.now() - notesShownAt))
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                // Ended from outside meanwhile (the extension switched off): saved and
                // copied, but nothing is pasted anywhere.
                let committed = self.session === s && s.stage == .finishing
                if committed { self.leave(s, .commit) }
                try? await Task.sleep(nanoseconds: UInt64((LassoTiming.exitDuration + 0.08) * 1_000_000_000))
                // Into the app the session began over, and only while the user is
                // still exactly there: no new session or cancel since, the same app
                // in front, the same window and field focused. Otherwise it stays
                // on the clipboard only.
                var pasted = false
                let generation = s.generation
                let stillThere: @MainActor () -> Bool = { [weak self] in
                    guard let self, self.generation == generation, self.session == nil, let app,
                          NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return false }
                    return Self.sameFocus(s.focusAtStart, Self.focus(of: app))
                }
                if committed, self.settings.autoPaste, let app, stillThere() {
                    pasted = await self.deliver(export, to: app, while: stillThere)
                }
                self.hooks.delivered(pasted, app?.localizedName)
                self.hooks.didFinish(export, entry)
            }
        }
    }

    private func merge(_ spoken: SpokenNotes, into s: Session) {
        func settle(_ note: NoteItem, _ text: String?) {
            let pending = note.state == .listening || note.state == .transcribing
            if let text, !text.trimmed.isEmpty || note.spokenRaw.trimmed.isEmpty {
                note.setSpoken(text, failed: note.state == .failed && text.trimmed.isEmpty, keepLive: false)
            } else if pending {
                // Nothing came back: keep the on-device words rather than lose them.
                note.setSpoken(note.spokenRaw.trimmed.isEmpty ? note.live : note.spokenRaw, failed: false, keepLive: false)
            }
            if note.state == .done, note.finalText.isEmpty { note.state = .empty }
        }
        for mark in s.model.marks { settle(mark.note, spoken.marks[mark.id]) }
        settle(s.model.general, spoken.general.trimmed.isEmpty ? nil : spoken.general)
        // Words said during a click go to what was being talked about before it.
        for (id, text) in spoken.marks where s.reroutes[id] != nil && !s.removed.contains(id) {
            let target = resolve(id, in: s)
            if let target { s.model.mark(target)?.note.appendSpoken(text) } else { s.model.general.appendSpoken(text) }
        }
    }

    private func resolve(_ id: UUID, in s: Session) -> UUID? {
        var current: UUID? = id
        for _ in 0..<8 {
            guard let c = current, let next = s.reroutes[c] else { break }
            current = next
        }
        return current
    }

    private func copy(_ export: LassoExport) {
        #if DEBUG
        if Self.debugSkipPasteboard { return }
        #endif
        LassoPasteboard.copy(export)
    }

    private func deliver(_ export: LassoExport, to app: NSRunningApplication,
                         while stillWanted: @escaping @MainActor () -> Bool) async -> Bool {
        #if DEBUG
        if Self.debugSkipPasteboard { return false }
        #endif
        return await LassoPasteboard.deliver(export, to: app, while: stillWanted)
    }

    // MARK: Focus

    /// Reads where the keyboard focus is in the user's app, off the main thread.
    private func readFocus(_ s: Session) {
        guard let app = s.frontmostApp, AXIsProcessTrusted() else { return }
        Task { [weak s] in
            let snapshot = await Task.detached(priority: .userInitiated) { Self.focus(of: app) }.value
            s?.focusAtStart = snapshot
        }
    }

    /// The focused window and element of `app`, through Accessibility; nil
    /// without it.
    nonisolated static func focus(of app: NSRunningApplication) -> FocusSnapshot? {
        guard AXIsProcessTrusted() else { return nil }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.25)
        func read(_ name: String) -> AXUIElement? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success, let value,
                  CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
        return FocusSnapshot(window: read(kAXFocusedWindowAttribute), element: read(kAXFocusedUIElementAttribute))
    }

    /// Whether the focus is where it was. Anything seen at the start must
    /// still be the same; what couldn't be read then isn't held against it.
    nonisolated static func sameFocus(_ before: FocusSnapshot?, _ now: FocusSnapshot?) -> Bool {
        guard let before else { return true }
        guard let now else { return before.window == nil && before.element == nil }
        func same(_ a: AXUIElement?, _ b: AXUIElement?) -> Bool {
            guard let a else { return true }
            guard let b else { return false }
            return CFEqual(a, b)
        }
        return same(before.window, now.window) && same(before.element, now.element)
    }

    /// The app the user is in; nil when it's XNotch itself.
    private static func userApp() -> NSRunningApplication? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        return app
    }

    // MARK: Leaving

    private func cancelSession(_ s: Session) {
        switch s.stage {
        case .done:
            return
        case .capturing:
            s.voice?.cancel()
            s.stage = .done
            s.stopWatching()
            if session === s { session = nil }
            isActive = session != nil
        case .holding, .sticky, .finishing:
            s.voice?.cancel()
            leave(s, .cancel)
        }
    }

    /// Starts the exit animation; the windows stop taking input right away and
    /// close when it ends. A new session may start meanwhile.
    private func leave(_ s: Session, _ exit: OverlayExit) {
        guard s.stage != .done else { return }
        s.stage = .done
        s.stopWatching()
        commitEditSilently(s)
        let now = s.clock.now()
        s.model.exit = exit
        for overlay in s.overlays {
            overlay.stopTakingInput()
            overlay.scene.exit = exit
            overlay.scene.exitAt = now
            overlay.scene.isPenDown = false
        }
        NSCursor.arrow.set()
        let overlays = s.overlays
        leaving.append(contentsOf: overlays)
        if session === s { session = nil }
        isActive = session != nil
        DispatchQueue.main.asyncAfter(deadline: .now() + LassoTiming.exitDuration) { [weak self] in
            overlays.forEach { $0.close() }
            self?.leaving.removeAll { overlay in overlays.contains { $0 === overlay } }
            if self?.session == nil { NSCursor.arrow.set() }
        }
    }

    private func commitEditSilently(_ s: Session) {
        guard s.model.editingID != nil else { return }
        for overlay in s.overlays where overlay.panel.isEditingText { overlay.panel.makeFirstResponder(overlay.input) }
        s.model.editingID = nil
    }

    // MARK: Watching

    /// Twice a second-ish: ten idle minutes cancel, and a key-up that never
    /// arrived is noticed from the modifiers being let go.
    private func startWatching(_ s: Session) {
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self, weak s] timer in
            MainActor.assumeIsolated {
                guard let self, let s, self.session === s else { return timer.invalidate() }
                self.watch(s)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        s.timer = timer

        // Escape when another window has the keys (needs Accessibility; harmless without).
        s.globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self, weak s] event in
            guard event.keyCode == UInt16(kVK_Escape) else { return }
            MainActor.assumeIsolated {
                guard let self, let s, self.session === s else { return }
                self.escapePressed(s)
            }
        }
    }

    private func watch(_ s: Session) {
        let now = s.clock.now()
        if now - s.lastInputAt > Self.idleLimit { return cancelSession(s) }
        #if DEBUG
        if Self.debugIgnoreModifiers { return }
        #endif
        // A stroke whose mouse-up never arrived (the button is up, nothing moved).
        if s.drawing != nil, NSEvent.pressedMouseButtons == 0, now - s.lastInputAt > 0.5 {
            forcePenUp(s)
            guard session === s else { return }
        }
        // A key-up that never arrived is noticed by whoever owns the key
        // (LassoHotKey, HoldKeyMonitor), which then sends the release, so its
        // own idea of "held" and this session's never disagree.
    }

    /// Whether the keys that started this hold are physically down right now
    /// (modifier state is live, not queued); nil when that can't be seen, as
    /// for a shortcut without modifiers.
    private func holdKeysDown(_ s: Session) -> Bool? {
        #if DEBUG
        if Self.debugIgnoreModifiers { return nil }
        #endif
        if s.heldViaHoldKey {
            let device = CGEventSource.flagsState(.combinedSessionState).rawValue
            switch settings.holdKey {
            case .fn?: return NSEvent.modifierFlags.contains(.function)
            case .rightOption?: return device & 0x40 != 0      // NX_DEVICERALTKEYMASK
            case .rightCommand?: return device & 0x10 != 0     // NX_DEVICERCMDKEYMASK
            case nil: return nil
            }
        }
        guard let shortcut = settings.shortcut else { return nil }
        let required = NSEvent.ModifierFlags(rawValue: shortcut.modifiers).intersection([.command, .option, .control, .shift])
        guard !required.isEmpty else { return nil }
        return NSEvent.modifierFlags.isSuperset(of: required)
    }

    /// Space held while the panel loses the keys never sends its key-up.
    private func watchKeyFocus(_ s: Session) {
        for overlay in s.overlays {
            let token = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                                                               object: overlay.panel, queue: .main) { [weak self, weak s] _ in
                MainActor.assumeIsolated {
                    guard let self, let s, self.session === s, s.spaceHeld else { return }
                    s.spaceHeld = false
                    if s.stage == .sticky, !s.keyHeld { self.stopListening(s) }
                }
            }
            s.notificationTokens.append(token)
        }
    }

    /// Sleep, a user switch or a display coming or going ends the session:
    /// the overlay would no longer match the screens.
    private func observeSystem() {
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.screensDidSleepNotification] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancelForSystemChange() }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        })
    }

    private func cancelForSystemChange() {
        guard let s = session else { return }
        cancelSession(s)
    }

    private func screensChanged() {
        guard let s = session, !s.shots.isEmpty else { return }
        let frames = Set(NSScreen.screens.map { "\($0.frame)" })
        if s.shots.contains(where: { !frames.contains("\($0.frame)") }) || frames.count != s.shots.count {
            cancelSession(s)
        }
    }

    // MARK: Geometry

    /// The notch's top centre in AppKit global coordinates: the display with a
    /// notch, else the main display.
    private static func notchPoint() -> CGPoint? {
        guard let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.screens.first else { return nil }
        return CGPoint(x: screen.frame.midX, y: screen.frame.maxY)
    }

    private static func notchDisplayID(in shots: [DisplayShot]) -> DisplayID? {
        guard let notch = notchPoint() else { return nil }
        return shots.first { $0.frame.minX <= notch.x && notch.x <= $0.frame.maxX && abs($0.frame.maxY - notch.y) < 1 }?.displayID
    }

    /// While drawing, the bubble waits just below and right of where the pen went down.
    static func penBubble(at point: CGPoint, in size: CGSize) -> BubblePlacement {
        let y = min(point.y + 20, size.height - 60)
        if point.x + 24 + ChromeStyle.bubbleWidth < size.width - 8 {
            return BubblePlacement(anchor: CGPoint(x: point.x + 24, y: y), side: .leading)
        }
        return BubblePlacement(anchor: CGPoint(x: point.x - 24, y: y), side: .trailing)
    }

    /// Beside the mark, outside what it circles, clear of other marks and notes:
    /// small marks (a button, a nav item) get it below, like a tooltip; big ones
    /// in the margin to their right, else their left, below or above.
    static func placeBubble(around points: [CGPoint], in size: CGSize, avoiding obstacles: [CGRect],
                            height: CGFloat = 40) -> BubblePlacement {
        let box = LassoGeometry.bounds(of: points).insetBy(dx: -4, dy: -4)
        let width = ChromeStyle.bubbleWidth
        let gap: CGFloat = 14
        let badge = LassoGeometry.badgeAnchor(for: points, in: size)
        let avoid = obstacles + [CGRect(x: badge.x - 15, y: badge.y - 15, width: 30, height: 30)]
        let topLimit: CGFloat = 10
        let bottomLimit = size.height - height - 16
        let sideY = min(max(box.minY, topLimit), bottomLimit)
        let stackX = min(max(box.minX, 10), size.width - width - 10)

        let right = BubblePlacement(anchor: CGPoint(x: box.maxX + gap, y: sideY), side: .leading)
        let left = BubblePlacement(anchor: CGPoint(x: box.minX - gap, y: sideY), side: .trailing)
        let below = BubblePlacement(anchor: CGPoint(x: stackX, y: box.maxY + gap), side: .leading)
        let above = BubblePlacement(anchor: CGPoint(x: stackX, y: box.minY - gap - height), side: .leading)
        let fits: [(BubblePlacement, Bool)] = [
            (right, box.maxX + gap + width <= size.width - 10),
            (left, box.minX - gap - width >= 10),
            (below, box.maxY + gap <= bottomLimit),
            (above, box.minY - gap - height >= topLimit)
        ]
        let small = box.height <= 110 && box.width <= 520
        let order = small ? [fits[2], fits[0], fits[1], fits[3]] : fits
        let fitting = order.filter(\.1).map(\.0)
        func clear(_ p: BubblePlacement) -> Bool {
            let rect = bubbleRect(p, text: "", height: height)
            return !avoid.contains { $0.intersects(rect) }
        }
        var placement = fitting.first(where: clear) ?? fitting.first
            ?? BubblePlacement(anchor: CGPoint(x: stackX, y: min(box.maxY + gap, bottomLimit)), side: .leading)
        placement.anchor.y = min(max(placement.anchor.y, topLimit), bottomLimit)
        // Still on top of another note: slide down past it.
        for _ in 0..<8 {
            let rect = bubbleRect(placement, text: "", height: height)
            guard let hit = obstacles.first(where: { $0.intersects(rect) }), hit.maxY + 8 < bottomLimit else { break }
            placement.anchor.y = hit.maxY + 8
        }
        return placement
    }

    /// Moves notes that a newer mark now covers. Each mark's badge and stroke
    /// are fixed; notes are then checked oldest first against them and the notes
    /// already settled, and only one that collides is placed again, so notes
    /// don't jump around when nothing is in their way.
    static func reflowBubbles(_ all: [MarkItem], on display: DisplayID, in size: CGSize) {
        let marks = all.filter { $0.displayID == display && !$0.isDrawing }
        guard marks.count > 1 else { return }
        func fixed(_ mark: MarkItem) -> [CGRect] {
            [mark.stroke.bounds.insetBy(dx: -6, dy: -6),
             CGRect(x: mark.badge.x - 15, y: mark.badge.y - 15, width: 30, height: 30)]
        }
        var settled: [CGRect] = []
        for mark in marks {
            let others = marks.filter { $0 !== mark }.flatMap(fixed) + settled
            let rect = bubbleRect(mark.bubble, text: mark.note.shownText)
            if others.contains(where: { $0.intersects(rect) }) {
                let smooth = LassoGeometry.smooth(mark.stroke.points, closed: mark.stroke.isClosed)
                let placed = placeBubble(around: smooth, in: size, avoiding: others)
                if placed != mark.bubble { mark.bubble = placed }
            }
            settled.append(bubbleRect(mark.bubble, text: mark.note.shownText))
        }
    }

    /// What a new bubble on `display` should stay clear of: the other marks'
    /// strokes, badges and notes.
    static func obstacles(among marks: [MarkItem], on display: DisplayID, excluding id: UUID?) -> [CGRect] {
        marks.filter { $0.displayID == display && $0.id != id && !$0.isDrawing }.flatMap { mark -> [CGRect] in
            [bubbleRect(mark.bubble, text: mark.note.shownText),
             mark.stroke.bounds.insetBy(dx: -6, dy: -6),
             CGRect(x: mark.badge.x - 15, y: mark.badge.y - 15, width: 30, height: 30)]
        }
    }

    /// Roughly where a bubble lies, for keeping notes apart.
    static func bubbleRect(_ placement: BubblePlacement, text: String, height fixed: CGFloat? = nil) -> CGRect {
        let lines = max(1, min(3, Int(ceil(CGFloat(text.count) * 7 / 270))))
        let height = fixed ?? 18 + CGFloat(lines) * 17
        let x = placement.side == .leading ? placement.anchor.x : placement.anchor.x - ChromeStyle.bubbleWidth
        return CGRect(x: x, y: placement.anchor.y, width: ChromeStyle.bubbleWidth, height: height)
    }
}

// MARK: Input

extension LassoController: OverlayInputDelegate {
    func penDown(on display: DisplayID, at point: CGPoint, button: Int) {
        guard let s = session else { return }
        penDownImpl(s, display: display, point: point, button: button)
    }

    func penMoved(on display: DisplayID, to point: CGPoint, button: Int) {
        guard let s = session else { return }
        penMovedImpl(s, display: display, point: point, button: button)
    }

    func penUp(on display: DisplayID, at point: CGPoint, button: Int) {
        guard let s = session else { return }
        penUpImpl(s, display: display, point: point, button: button)
    }

    func pointerMoved(on display: DisplayID, to point: CGPoint?) {
        guard let s = session else { return }
        pointerMovedImpl(s, display: display, point: point)
    }
}

// MARK: Session state

/// Everything one session holds; dropped as a whole when it ends, so nothing
/// carries over into the next.
@MainActor
final class Session {
    enum Stage { case capturing, holding, sticky, finishing, done }

    let clock = SessionClock()
    let model: OverlayModel
    let meter = LevelMeter()
    var voice: VoiceCapture?
    var shots: [DisplayShot] = []
    var overlays: [DisplayOverlay] = []
    var stage: Stage = .capturing

    /// The Lasso key is down, and since when.
    var keyHeld = false
    /// This hold came from the lone hold key, not the shortcut.
    var heldViaHoldKey = false
    var keyDownAt: Double = 0
    /// The key-down event's own timestamp (system uptime), when known.
    var keyDownUptime: TimeInterval?
    /// The controller's session counter when this one started.
    var generation = 0
    /// Where the keyboard focus was in `frontmostApp` when the session began;
    /// the capture is pasted only if it's still there.
    var focusAtStart: FocusSnapshot?
    /// A stroke began during this hold (so letting go soon after isn't a tap).
    var drewThisHold = false
    /// The key came up before the screenshot arrived.
    var releasedWhileCapturing = false
    var drawing: Drawing?
    var finishOnPenUp = false
    var spaceHeld = false
    var lastInputAt: Double = 0
    var finishStartedAt: Double = 0
    /// The app the user was in; the capture is pasted there.
    var frontmostApp: NSRunningApplication?
    /// Element lookups (names, click marks) still running.
    var pendingLookups = 0
    var wasEditingAtPenDown = false
    /// The pointer's latest spot for the hover outline, and the lookup throttle.
    var hoverPoint: (display: DisplayID, point: CGPoint)?
    var hoverInFlight = false
    var lastHoverAt: Double = 0
    /// When the overlays went up, and whether the keys were still down then.
    var shownAt: Double = 0
    var keyDownAtShow: Bool?
    /// Strokes that turned out to be clicks → where their words go instead.
    var reroutes: [UUID: UUID?] = [:]
    /// Marks taken back with ⌘Z; their words are dropped.
    var removed: Set<UUID> = []
    /// The transcript already shown in a note when typing in it began.
    var editBaseline = ""
    var modifierMisses = 0
    var timer: Timer?
    var globalKeyMonitor: Any?
    var notificationTokens: [NSObjectProtocol] = []

    init(model: OverlayModel) {
        self.model = model
    }

    func overlay(_ display: DisplayID) -> DisplayOverlay? {
        overlays.first { $0.shot.displayID == display }
    }

    func stopWatching() {
        timer?.invalidate()
        timer = nil
        if let globalKeyMonitor { NSEvent.removeMonitor(globalKeyMonitor) }
        globalKeyMonitor = nil
        notificationTokens.forEach { NotificationCenter.default.removeObserver($0) }
        notificationTokens = []
    }
}

/// Where the keyboard focus was in an app: its focused window and element.
struct FocusSnapshot: @unchecked Sendable {
    var window: AXUIElement?
    var element: AXUIElement?
}

/// The stroke the pen is drawing.
struct Drawing {
    var id: UUID
    var button: Int
    var previousTarget: UUID?
}

#if DEBUG
// Debug ways in that need the session; see OverlayDebug.swift.
extension LassoController {
    func hotKeyPressedForDemo(shots: [DisplayShot], holding: Bool) {
        let s = Session(model: OverlayModel(micAvailable: settings.listenWhileHolding,
                                            shortcutText: ShortcutText.holdText(shortcut: settings.shortcut, holdKey: settings.holdKey)))
        session = s
        isActive = true
        s.keyHeld = holding
        s.keyDownAt = s.clock.now()
        s.lastInputAt = s.keyDownAt
        wireActions(s)
        if settings.listenWhileHolding {
            makeVoice(s)
            if holding { startListening(s) }
        }
        startWatching(s)
        present(s, shots: shots)
        // The demo's key goes down as the overlay appears.
        s.keyDownAt = s.clock.now()
        if !holding { enterSticky(s, discardSpeech: false) }
    }

    var debugStage: Session.Stage? { session?.stage }
    var debugMarkCount: Int { session?.model.marks.count ?? 0 }
    var debugMarkNumbers: [Int] { session?.model.marks.map(\.number) ?? [] }
    var debugEditing: Bool { session?.model.editingID != nil }
    func debugMark(_ number: Int) -> MarkItem? { session?.model.marks.first { $0.number == number } }
    var debugTargetNumber: Int? { session.flatMap { s in s.model.mark(s.model.targetID)?.number } }
    var debugLeavingCount: Int { leaving.count }
    func debugNote(_ number: Int) -> String? { session?.model.marks.first { $0.number == number }?.note.finalText }
    func debugType(_ text: String) { session?.model.draft = text }
    func debugCommitEdit() { if let s = session { commitEdit(s) } }
    func debugBeginEdit(_ number: Int) { if let s = session, let mark = debugMark(number) { beginEdit(s, mark.id) } }
    func debugUndo() { if let s = session { undoLastMark(s) } }
    func debugFinish() { if let s = session { finish(s) } }
    func debugSetKeyDownUptime(_ uptime: TimeInterval) { session?.keyDownUptime = uptime }

    func debugKey(_ keyCode: UInt16, characters: String = "\u{1b}", flags: NSEvent.ModifierFlags = []) {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                           windowNumber: 0, context: nil, characters: characters,
                                           charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)
        else { return }
        _ = handleKey(event)
    }
}
#endif
