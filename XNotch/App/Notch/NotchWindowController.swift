import AppKit
import Combine
import SwiftUI
import XNotchKit

/// Positions the canvas over the notch, decides where the pointer counts as
/// "inside", and translates pointer, press and file-drag input into model
/// transitions.
@MainActor
final class NotchWindowController {
    private let window: NotchWindow
    private let container: NotchContainerView
    let model: NotchViewModel
    private let dragDetector: DragDetector
    private(set) var screen: NSScreen
    private var monitors: [Any] = []
    private var spaceObserver: NSObjectProtocol?
    private var occlusionObserver: NSObjectProtocol?
    private var cancellables: Set<AnyCancellable> = []
    private var pointerWasFar = false
    /// Outside this, moves can't reach a closed, relaxed notch, so they're
    /// dropped before the model is read. Cleared on every model change.
    private var quietZone: NSRect?
    /// The window stays off fullscreen spaces; the global monitors still fire
    /// there, so input is ignored until a regular space is active again.
    private var isOnFullscreenSpace = false

    /// Proximity radius over which the closed shell starts reaching for the pointer.
    private let pointerRadius: CGFloat = 80
    private let fileDragRadius: CGFloat = 260

    init(screen: NSScreen, services: NotchServices) {
        self.screen = screen
        dragDetector = services.dragDetector
        model = NotchViewModel(notchSize: Self.notchSize(on: screen),
                               availableHeight: screen.frame.maxY - screen.visibleFrame.minY, services: services)
        window = NotchWindow(contentRect: Self.canvasFrame(on: screen, size: model.canvasSize))

        container = NotchContainerView(frame: NSRect(origin: .zero, size: model.canvasSize))
        let host = NotchHostingView(rootView: NotchShellView(model: model))
        host.sizingOptions = []
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        window.contentView = container
        window.orderFrontRegardless()

        container.onDragUpdated = { [weak self] point in self?.updateDropTarget(at: point) }
        container.onDrop = { [weak self] urls, point in self?.drop(urls, at: point) ?? false }
        container.onPromisedFileReceived = { [weak self] url in self?.model.receive([url]) }
        container.onDragSessionEnded = { [weak self] in self?.model.fileDragEnded() }
        model.onPointerSyncNeeded = { [weak self] in self?.syncPointer(NSEvent.mouseLocation) }
        model.eyes.anchor = Self.eyesAnchor(on: screen, notch: model.notchSize)

        installMonitors()
        installDragDetector()

        model.objectWillChange
            .sink { [weak self] _ in self?.quietZone = nil }
            .store(in: &cancellables)
        model.$canvasSize.removeDuplicates().dropFirst()
            .sink { [weak self] size in
                guard let self else { return }
                window.setFrame(Self.canvasFrame(on: self.screen, size: size), display: true)
            }
            .store(in: &cancellables)
        model.$geometry.removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, !dragDetector.isContentDragging else { return }
                updateMouseAcceptance(NSEvent.mouseLocation)
            }
            .store(in: &cancellables)
        model.$surface
            .filter { $0 != .open }
            .sink { [weak self] _ in self?.window.releaseKeyboard() }
            .store(in: &cancellables)

        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.activeSpaceChanged() }
        }
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let visible = self.window.occlusionState.contains(.visible)
                if self.model.isOnScreen != visible { self.model.isOnScreen = visible }
            }
        }
    }

    private static func notchSize(on screen: NSScreen) -> CGSize {
        NotchMetrics.notchSize(on: screen, drawnHeight: Preferences.shared.drawnNotchHeight)
    }

    private static func canvasFrame(on screen: NSScreen, size: CGSize) -> NSRect {
        return NSRect(x: screen.frame.midX - size.width / 2, y: screen.frame.maxY - size.height,
                      width: size.width, height: size.height)
    }

    /// Follows its display through resolution and arrangement changes, or onto another one.
    func move(to next: NSScreen) {
        let availableHeight = next.frame.maxY - next.visibleFrame.minY
        let size = Self.notchSize(on: next)
        screen = next
        quietZone = nil
        let limit = NotchMetrics.pageLimit(notch: size, availableHeight: availableHeight)
        if size != model.notchSize || limit != model.pageLimit {
            model.updateNotchSize(size, availableHeight: availableHeight)
        }
        let frame = Self.canvasFrame(on: next, size: model.canvasSize)
        if frame != window.frame { window.setFrame(frame, display: true) }
        updateMouseAcceptance(NSEvent.mouseLocation)
        model.eyes.anchor = Self.eyesAnchor(on: next, notch: model.notchSize)
    }

    /// For a display that's gone, or no longer gets a notch.
    func tearDown() {
        model.close()
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        dragDetector.remove(self)
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        spaceObserver = nil
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
        occlusionObserver = nil
        window.releaseKeyboard()
        window.orderOut(nil)
    }

    private func activeSpaceChanged() {
        isOnFullscreenSpace = !window.isOnActiveSpace
        guard isOnFullscreenSpace else {
            syncPointer(NSEvent.mouseLocation)
            return
        }
        model.exitDropZone()
        model.close()
        model.pointerExited()
        window.ignoresMouseEvents = true
    }

    private static func eyesAnchor(on screen: NSScreen, notch: CGSize) -> CGPoint {
        CGPoint(x: screen.frame.midX, y: screen.frame.maxY - notch.height - NotchMetrics.eyesStrip / 2)
    }

    // MARK: Geometry

    /// Screen-space (AppKit, bottom-left origin) rect of a shell geometry.
    private func rect(for geometry: NotchShellGeometry) -> NSRect {
        let width = geometry.outerWidth
        return NSRect(x: screen.frame.midX - width / 2, y: screen.frame.maxY - geometry.height,
                      width: width, height: geometry.height)
    }

    private var interactionRect: NSRect {
        switch model.surface {
        case .closed:
            // Generous below the notch so the hover can be reached without precision.
            let resting = rect(for: model.restingGeometry)
            let body = NSRect(x: resting.minX - 6, y: resting.minY - 8, width: resting.width + 12, height: resting.height + 8)
            guard model.pillsActive else { return body }
            return body.union(rect(for: model.targetGeometry).insetBy(dx: -4, dy: -4))
        case .dropZone:
            return rect(for: model.targetGeometry).insetBy(dx: -28, dy: -28)
        case .open:
            return rect(for: model.targetGeometry)
        }
    }

    private func gridPoint(_ point: NSPoint) -> CGPoint {
        CGPoint(x: point.x - screen.frame.midX, y: screen.frame.maxY - point.y)
    }

    private func pill(at point: NSPoint) -> OpenPage? {
        guard model.pillsActive else { return nil }
        let grid = model.destinationGrid
        let local = gridPoint(point)
        guard grid.moreFrame?.contains(local) != true,
              let index = grid.frames.firstIndex(where: { $0.contains(local) }) else { return nil }
        return model.destinations[index]
    }

    /// The closed media wings' right wing, where the play/pause glyph sits.
    private func isOnMediaGlyph(_ point: NSPoint) -> Bool {
        guard model.showsMediaWings else { return false }
        let wings = rect(for: model.restingGeometry)
        let glyph = NSRect(x: screen.frame.midX + model.notchSize.width / 2, y: wings.minY - 8,
                           width: wings.maxX - screen.frame.midX - model.notchSize.width / 2, height: wings.height + 8)
        return glyph.contains(point)
    }

    private func distance(from point: NSPoint, to rect: NSRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return hypot(dx, dy)
    }

    private func attract(toward point: NSPoint, radius: CGFloat, isFileDrag: Bool) {
        let resting = rect(for: model.restingGeometry)
        let pull = (1 - distance(from: point, to: resting) / radius).smoothstep
        let lean = ((point.x - resting.midX) / (resting.width / 2 + radius)).clamped(-1, 1)
        model.updatePointer(pull: pull, inside: !isFileDrag && interactionRect.contains(point),
                            lean: lean, isFileDrag: isFileDrag)
    }

    // MARK: Pointer

    private func installMonitors() {
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseDown, .leftMouseUp]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event, isLocal: false) }
        }) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event, isLocal: true) }
            return event
        }) {
            monitors.append(local)
        }
        if let keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            let handled = MainActor.assumeIsolated {
                guard let self, self.window.isKeyWindow else { return false }
                return self.model.handleKey(event)
            }
            return handled ? nil : event
        }) {
            monitors.append(keys)
        }
        if let menus = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handleSecondaryClick(event) ?? true } ? event : nil
        }) {
            monitors.append(menus)
        }
    }

    /// The notch's own menu, unless the click is on something with its own
    /// (a shelf tile, an extension's `notchContextMenu`). Returns whether the
    /// event should continue to the window.
    private func handleSecondaryClick(_ event: NSEvent) -> Bool {
        guard event.window === window, model.surface != .dropZone,
              acceptsMouse(at: NSEvent.mouseLocation), let content = window.contentView else { return true }
        var view = content.hitTest(event.locationInWindow)
        while let current = view {
            if current is NotchContextMenuView || current is ShelfItemInteractionView { return true }
            view = current.superview
        }
        let menu = NotchContextMenuView.menu([
            .action("Settings…", symbol: "gearshape") { [weak model] in model?.openSettings() },
            .separator,
            .action("Quit XNotch", symbol: "power") { NSApp.terminate(nil) },
        ])
        NSMenu.popUpContextMenu(menu, with: event, for: content)
        return false
    }

    private func handle(_ event: NSEvent, isLocal: Bool) {
        // File drags are driven by the drag detector and the drop target.
        guard !dragDetector.isContentDragging, !isOnFullscreenSpace else { return }
        let point = NSEvent.mouseLocation
        let isMove = event.type == .mouseMoved || event.type == .leftMouseDragged
        if isMove, pointerWasFar, let quietZone, !quietZone.contains(point) { return }
        if model.showsEyes || model.isPresentingOnboarding { model.eyes.pointer = point }
        guard !model.isPresentingOnboarding else {
            window.ignoresMouseEvents = true
            return
        }
        // Global moves arrive for the whole screen. Far from a closed notch
        // they change nothing once the shell has relaxed, so skip them.
        if isMove, model.surface == .closed, !model.pillsActive {
            let resting = rect(for: model.restingGeometry)
            let reach = pointerRadius + 40
            let far = distance(from: point, to: resting) > reach
            defer { pointerWasFar = far }
            quietZone = model.showsEyes ? nil : resting.insetBy(dx: -reach, dy: -reach)
            if far && pointerWasFar { return }
        } else {
            pointerWasFar = false
        }

        switch event.type {
        case .leftMouseDown:
            if acceptsMouse(at: point) {
                model.pointerEntered()
                if model.pillsActive, model.destinationGrid.moreFrame?.contains(gridPoint(point)) == true,
                   let content = window.contentView {
                    let entries = model.destinationInfos.suffix(model.destinationGrid.overflow)
                    let menu = NotchContextMenuView.menu(entries.map { info in
                        .action(info.menuTitle, symbol: info.symbol) { [weak self] in
                            self?.model.open(page: info.page)
                            self?.window.takeKeyboard()
                        }
                    })
                    NSMenu.popUpContextMenu(menu, with: event, for: content)
                    syncPointer(NSEvent.mouseLocation)
                    return
                }
                model.pressBegan(onPill: pill(at: point) != nil)
                if model.surface == .open && isLocal { window.takeKeyboard() }
            } else if model.surface == .open && !isLocal {
                model.close()
            }
        case .leftMouseUp:
            let wasOpen = model.surface == .open
            model.pressEnded(onMediaGlyph: isOnMediaGlyph(point), pill: pill(at: point))
            if !wasOpen && model.surface == .open && isLocal { window.takeKeyboard() }
        default:
            break
        }

        syncPointer(point)
    }

    private func syncPointer(_ point: NSPoint) {
        guard !model.isPresentingOnboarding, !isOnFullscreenSpace else {
            window.ignoresMouseEvents = true
            return
        }
        if model.surface == .closed {
            attract(toward: point, radius: pointerRadius, isFileDrag: false)
        }
        let inside = interactionRect.contains(point)
        if inside {
            model.pointerEntered()
        } else {
            model.pointerExited()
        }
        model.updateShelfHover(at: inside ? canvasPoint(point) : nil)
        if model.surface == .closed {
            let resting = rect(for: model.restingGeometry)
            let onBody = NSRect(x: resting.minX - 6, y: resting.minY - 8, width: resting.width + 12,
                                height: resting.height + 8).contains(point)
            model.updatePillHighlight(pill: pill(at: point), onBody: onBody, onMediaGlyph: isOnMediaGlyph(point))
        }
        updateMouseAcceptance(point)
    }

    private func acceptsMouse(at point: NSPoint) -> Bool {
        guard interactionRect.contains(point) else { return false }
        // Keep the closed hover and drop targets forgiving. On open pages,
        // clicks in the transparent margins and rounded corners pass through.
        guard model.surface == .open else { return true }
        let shell = model.targetGeometry
        let shape = NotchShape(topCornerRadius: shell.topCornerRadius, bottomRadius: shell.bottomRadius)
        let bounds = CGRect(x: -shell.outerWidth / 2, y: 0, width: shell.outerWidth, height: shell.height)
        return shape.path(in: bounds).contains(gridPoint(point))
    }

    private func updateMouseAcceptance(_ point: NSPoint) {
        let ignores = isOnFullscreenSpace || model.isPresentingOnboarding || !acceptsMouse(at: point)
        if window.ignoresMouseEvents != ignores { window.ignoresMouseEvents = ignores }
    }

    private func canvasPoint(_ point: NSPoint) -> CGPoint {
        CGPoint(x: point.x - window.frame.minX, y: window.frame.maxY - point.y)
    }

    // MARK: File drag

    private func installDragDetector() {
        dragDetector.add(self, DragDetector.Observer(
            began: { [weak self] in
                guard let self, !self.isOnFullscreenSpace else { return }
                self.model.fileDragBegan()
            },
            moved: { [weak self] point in self?.fileDragMoved(to: point) },
            ended: { [weak self] in
                guard let self else { return }
                // Over the notch, the drop itself can arrive a second or more after
                // the mouse is let go; the drag session's end closes the zone instead.
                if !self.container.isDragDestination { self.model.fileDragEnded() }
                self.syncPointer(NSEvent.mouseLocation)
            }
        ))
    }

    private func fileDragMoved(to point: NSPoint) {
        guard !isOnFullscreenSpace else { return }
        if model.showsEyes || model.isPresentingOnboarding { model.eyes.pointer = point }
        guard !model.isPresentingOnboarding else { return }
        switch model.surface {
        case .closed:
            attract(toward: point, radius: fileDragRadius, isFileDrag: true)
            let resting = rect(for: model.restingGeometry)
            let entry = NSRect(x: resting.minX - 24, y: resting.minY - 30,
                               width: resting.width + 48, height: resting.height + 30)
            if entry.contains(point) {
                model.enterDropZone()
                window.ignoresMouseEvents = false
            }
        case .dropZone:
            if interactionRect.contains(point) {
                updateDropTarget(at: point)
            } else {
                model.exitDropZone()
                window.ignoresMouseEvents = true
            }
        case .open:
            let inside = interactionRect.contains(point)
            if inside { model.selectPage(.shelf) }
            window.ignoresMouseEvents = !inside
        }
    }

    private func dropTarget(at point: NSPoint) -> DropTarget {
        let zone = rect(for: model.targetGeometry)
        let local = CGPoint(x: point.x - zone.minX, y: zone.maxY - point.y)
        if let index = DropZoneLayout.face(at: local, faces: model.dropFaces.count,
                                           zoneHeight: zone.height, zoneWidth: zone.width) {
            return .face(model.dropFaces[index])
        }
        return point.x < screen.frame.midX ? .shelf : .airDrop
    }

    private func updateDropTarget(at point: NSPoint) {
        guard model.surface == .dropZone else { return }
        let zone = rect(for: model.targetGeometry)
        model.setHoveredDropTarget(zone.insetBy(dx: -28, dy: -28).contains(point) ? dropTarget(at: point) : nil)
    }

    private func drop(_ urls: [URL], at point: NSPoint) -> Bool {
        switch model.surface {
        case .dropZone:
            model.performDrop(urls, on: model.hoveredDropTarget ?? dropTarget(at: point))
            return true
        case .open:
            model.selectPage(.shelf)
            model.receive(urls)
            return true
        case .closed:
            return false
        }
    }
}

/// Window content view that accepts file drops (URLs and file promises) and
/// reports continuous drag positions in screen coordinates.
final class NotchContainerView: NSView {
    var onDragUpdated: ((NSPoint) -> Void)?
    var onDrop: (([URL], NSPoint) -> Bool)?
    var onPromisedFileReceived: ((URL) -> Void)?
    var onDragSessionEnded: (() -> Void)?
    /// From the drag entering until its session ends, dropped or not.
    private(set) var isDragDestination = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes(DragDetector.droppableTypes)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        isDragDestination = true
        return draggingUpdated(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isDragDestination = false
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        guard isDragDestination else { return }
        isDragDestination = false
        onDragSessionEnded?()
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        onDragUpdated?(screenPoint(of: sender))
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        let point = screenPoint(of: sender)
        let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                          options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty { return onDrop?(urls, point) ?? false }

        guard let receivers = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver],
              !receivers.isEmpty,
              onDrop?([], point) == true else { return false }
        let destination = ShelfStore.receivedFilesDirectory
        try? FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        for receiver in receivers {
            receiver.receivePromisedFiles(atDestination: destination, options: [:], operationQueue: .main) { [weak self] url, error in
                guard error == nil else { return }
                MainActor.assumeIsolated { self?.onPromisedFileReceived?(url) }
            }
        }
        return true
    }

    private func screenPoint(of info: NSDraggingInfo) -> NSPoint {
        window?.convertPoint(toScreen: info.draggingLocation) ?? NSEvent.mouseLocation
    }
}
