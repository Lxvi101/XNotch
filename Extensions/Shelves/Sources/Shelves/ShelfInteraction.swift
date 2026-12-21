import AppKit
import SwiftUI

/// The shelf's empty space: drags move the shelf, a double-click expands or
/// collapses it, a right-click opens the menu for every file.
struct BackgroundArea: NSViewRepresentable {
    let controller: ShelfController

    func makeNSView(context: Context) -> BackgroundAreaView {
        let view = BackgroundAreaView()
        view.controller = controller
        return view
    }

    func updateNSView(_ view: BackgroundAreaView, context: Context) {
        view.controller = controller
    }
}

final class BackgroundAreaView: NSView {
    weak var controller: ShelfController?
    /// The pointer and the window where the move began, in screen coordinates.
    /// Moved by hand rather than with `performDrag`, so the shelf can see
    /// another one under it on the way.
    private var moveStart: (mouse: CGPoint, origin: CGPoint)?
    private var hasMoved = false

    /// AppKit asks before delivering the click that makes an inactive window key.
    private var firstMouseEvent: Int?
    private var clickedToFocus = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        firstMouseEvent = event?.eventNumber
        return true
    }

    override func mouseDown(with event: NSEvent) {
        MainActor.assumeIsolated {
            guard let controller, let window else { return }
            if event.clickCount == 2, !controller.shelf.isEmpty {
                return controller.setExpanded(!controller.shelf.isExpanded)
            }
            clickedToFocus = event.eventNumber == firstMouseEvent
            firstMouseEvent = nil
            moveStart = (NSEvent.mouseLocation, window.frame.origin)
            hasMoved = false
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = moveStart else { return }
        let mouse = NSEvent.mouseLocation
        let delta = CGPoint(x: mouse.x - start.mouse.x, y: mouse.y - start.mouse.y)
        MainActor.assumeIsolated {
            guard let controller else { return }
            if !hasMoved {
                guard hypot(delta.x, delta.y) > 2 else { return }
                hasMoved = true
                controller.beginMove()
            }
            controller.move(to: CGPoint(x: start.origin.x + delta.x, y: start.origin.y + delta.y))
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer { moveStart = nil }
        guard moveStart != nil else { return }
        MainActor.assumeIsolated {
            guard let controller else { return }
            if hasMoved {
                controller.endMove()
            } else if !clickedToFocus, !controller.shelf.selection.isEmpty {
                withAnimation(ShelfMotion.hover) { controller.shelf.selection.removeAll() }
            }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        MainActor.assumeIsolated {
            guard let controller else { return }
            NSMenu.popUpContextMenu(controller.menu(for: controller.shelf.files), with: event, for: self)
        }
    }
}

/// Over a file (or, with `file` nil, the compact shelf's stack of all of
/// them): selection, double-click, the right-click menu and dragging out.
struct FileItemArea: NSViewRepresentable {
    let controller: ShelfController
    let file: ShelfFile?

    func makeNSView(context: Context) -> FileItemView {
        let view = FileItemView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: FileItemView, context: Context) {
        view.controller = controller
        view.file = file
    }
}

final class FileItemView: NSView {
    weak var controller: ShelfController?
    var file: ShelfFile?
    private var mouseDownEvent: NSEvent?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    @MainActor private var targets: [ShelfFile] {
        guard let shelf = controller?.shelf else { return [] }
        guard let file else { return shelf.files }
        return shelf.targets(for: file)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
        guard event.clickCount == 2 else { return }
        mouseDownEvent = nil
        MainActor.assumeIsolated { controller?.doubleClick(targets) }
    }

    override func mouseUp(with event: NSEvent) {
        defer { mouseDownEvent = nil }
        guard let down = mouseDownEvent, down.clickCount == 1, let file else { return }
        let extending = !down.modifierFlags.intersection([.command, .shift]).isEmpty
        MainActor.assumeIsolated { controller?.select(file, extending: extending) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let down = mouseDownEvent else { return }
        guard hypot(event.locationInWindow.x - down.locationInWindow.x,
                    event.locationInWindow.y - down.locationInWindow.y) > 3 else { return }
        mouseDownEvent = nil
        MainActor.assumeIsolated {
            let image = file.flatMap { Thumbnails.cachedThumbnail(for: $0.path) }
                ?? targets.last.flatMap { Thumbnails.cachedThumbnail(for: $0.path) }
            controller?.beginDrag(targets, event: event, from: self, image: image)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        MainActor.assumeIsolated {
            guard let controller else { return }
            if let file, !controller.shelf.selection.contains(file.id) {
                controller.shelf.selection = [file.id]
            }
            NSMenu.popUpContextMenu(controller.menu(for: targets), with: event, for: self)
        }
    }
}

/// Opens the shelf's menu under the chevron on any click.
struct MenuAnchor: NSViewRepresentable {
    let controller: ShelfController

    func makeNSView(context: Context) -> MenuAnchorView {
        let view = MenuAnchorView()
        view.controller = controller
        return view
    }

    func updateNSView(_ view: MenuAnchorView, context: Context) {
        view.controller = controller
    }
}

final class MenuAnchorView: NSView {
    weak var controller: ShelfController?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        MainActor.assumeIsolated {
            guard let controller else { return }
            let menu = controller.menu(for: controller.shelf.targets)
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: isFlipped ? bounds.maxY + 4 : -4), in: self)
        }
    }
}
