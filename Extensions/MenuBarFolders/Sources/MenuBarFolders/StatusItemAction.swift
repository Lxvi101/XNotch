import ApplicationServices
import Foundation

@_silgen_name("_AXUIElementGetWindow")
private func AXWindowID(_ element: AXUIElement, _ window: inout CGWindowID) -> AXError

/// A status item's owner can expose its primary action even when the window
/// sits behind the divider. AX frames and window bounds both use Quartz coordinates.
enum StatusItemAction {
    enum Result {
        case performed, uncertain, unavailable
    }

    static func press(pid: pid_t, bounds: CGRect, window: CGWindowID? = nil) async -> Result {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        guard let value = attribute(kAXExtrasMenuBarAttribute, of: app),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return .unavailable }
        let extras = value as! AXUIElement
        AXUIElementSetMessagingTimeout(extras, 0.3)
        guard let children = attribute(kAXChildrenAttribute, of: extras) as? [AXUIElement] else { return .unavailable }

        let matches = children.filter { element in
            AXUIElementSetMessagingTimeout(element, 0.3)
            // Where AppKit supplies a window ID it also identifies an item
            // whose accessibility frame hasn't followed it offscreen.
            if let window {
                var id: CGWindowID = 0
                if AXWindowID(element, &id) == .success, id != 0 { return id == window }
            }
            guard let frame = frame(of: element) else { return false }
            return matchesStatusWindow(frame, bounds)
        }
        guard matches.count == 1, let element = matches.first else { return .unavailable }
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success, let actions = names as? [String],
              let action = [kAXPressAction, kAXShowMenuAction].first(where: actions.contains),
              !Task.isCancelled else { return .unavailable }
        switch AXUIElementPerformAction(element, action as CFString) {
        case .success: return .performed
        // Some owners track the open menu inside the action and time out
        // after opening it. Sending a second click would dismiss that menu.
        case .cannotComplete: return .uncertain
        default: return .unavailable
        }
    }

    static func matchesStatusWindow(_ frame: CGRect, _ bounds: CGRect) -> Bool {
        guard frame.width > 0, frame.height > 0, bounds.width > 0, bounds.height > 0 else { return false }
        // AppKit may inset the button within its window. Require its centre
        // on both axes to avoid pressing a sibling item from the same app.
        return abs(frame.midX - bounds.midX) <= 2 && abs(frame.midY - bounds.midY) <= 3
            && frame.width <= bounds.width + 4 && frame.height <= bounds.height + 4
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let position = attribute(kAXPositionAttribute, of: element), CFGetTypeID(position) == AXValueGetTypeID(),
              let dimensions = attribute(kAXSizeAttribute, of: element), CFGetTypeID(dimensions) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(dimensions as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
