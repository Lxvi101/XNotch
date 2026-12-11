import ApplicationServices
import CoreGraphics
import Foundation

/// What one element says about itself, read in a single round trip.
struct NodeAttributes<Node> {
    var role: String
    var subrole: String?
    var roleDescription: String?
    var title: String?
    var elementDescription: String?
    var help: String?
    var placeholder: String?
    var value: String?
    var domID: String?
    var domClasses: [String] = []
    /// AXIdentifier: a native app's developer-set name (SwiftUI's
    /// `accessibilityIdentifier`, an NSView identifier), searchable like a DOM id.
    var identifier: String?
    var url: String?
    var document: String?
    /// Global coordinates, top-left origin.
    var frame: CGRect?
    var parent: Node?

    init(role: String, subrole: String? = nil, roleDescription: String? = nil, title: String? = nil,
         elementDescription: String? = nil, help: String? = nil, placeholder: String? = nil, value: String? = nil,
         domID: String? = nil, domClasses: [String] = [], identifier: String? = nil, url: String? = nil,
         document: String? = nil, frame: CGRect? = nil, parent: Node? = nil) {
        self.role = role
        self.subrole = subrole
        self.roleDescription = roleDescription
        self.title = title
        self.elementDescription = elementDescription
        self.help = help
        self.placeholder = placeholder
        self.value = value
        self.domID = domID
        self.domClasses = domClasses
        self.identifier = identifier
        self.url = url
        self.document = document
        self.frame = frame
        self.parent = parent
    }

    /// The words a person would use for it: title, then description, then a
    /// field's placeholder, then its tooltip.
    var label: String? {
        for candidate in [title, elementDescription, placeholder, help] {
            if let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
        }
        return nil
    }
}

enum HitResult<Node> {
    case node(Node)
    /// Nothing there, or the app said it can't answer (yet).
    case failed
    /// The app didn't answer in time.
    case timedOut
}

/// What the inspector needs from an app's accessibility tree. The live tree
/// wraps AXUIElement; tests use a fake tree with the same shape.
protocol AccessibilityTree: AnyObject {
    associatedtype Node: Hashable

    /// The deepest element at a global (top-left origin) point.
    func hitTest(_ point: CGPoint) -> HitResult<Node>
    /// Nil when the element is gone or the app didn't answer.
    func read(_ node: Node) -> NodeAttributes<Node>?
    func children(of node: Node) -> [Node]
    func childCount(of node: Node) -> Int
    /// Asks a Chromium or Electron app to build its web accessibility tree.
    /// Returns whether the app accepted.
    func requestWebAccessibility() -> Bool
}

/// An app's live accessibility tree. Every call is a synchronous message to
/// the app, so this only ever runs on the inspector's background queue, with
/// a short messaging timeout so a busy app can't hold it up.
final class LiveAccessibilityTree: AccessibilityTree {
    typealias Node = AXUIElement

    let app: AXUIElement
    let timeout: Float

    init(pid: pid_t, timeout: Float = 0.25) {
        app = AXUIElementCreateApplication(pid)
        self.timeout = timeout
        AXUIElementSetMessagingTimeout(app, timeout)
    }

    /// Elements handed back by the app start with the system's 6 s timeout.
    private func adopt(_ element: AXUIElement) -> AXUIElement {
        AXUIElementSetMessagingTimeout(element, timeout)
        return element
    }

    func hitTest(_ point: CGPoint) -> HitResult<AXUIElement> {
        var element: AXUIElement?
        // Asking the app (not the system-wide element) hit-tests that app's own
        // windows, so Lasso's overlay above them doesn't get in the way.
        let error = AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element)
        switch error {
        case .success:
            guard let element else { return .failed }
            return .node(adopt(element))
        case .cannotComplete:
            return .timedOut
        default:
            return .failed
        }
    }

    private static let names: [String] = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXRoleDescriptionAttribute, kAXTitleAttribute,
        kAXDescriptionAttribute, kAXHelpAttribute, kAXPlaceholderValueAttribute, kAXValueAttribute,
        "AXDOMIdentifier", "AXDOMClassList", kAXIdentifierAttribute, kAXURLAttribute, kAXDocumentAttribute,
        kAXPositionAttribute, kAXSizeAttribute, kAXParentAttribute
    ]

    func read(_ node: AXUIElement) -> NodeAttributes<AXUIElement>? {
        var raw: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(node, Self.names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
        guard error == .success, let values = raw as? [AnyObject], values.count == Self.names.count else { return nil }
        func value(_ i: Int) -> AnyObject? {
            let v = values[i]
            if CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .axError { return nil }
            if v is NSNull { return nil }
            return v
        }
        guard let role = Self.string(value(0)), !role.isEmpty else { return nil }
        var attributes = NodeAttributes<AXUIElement>(role: role)
        attributes.subrole = Self.string(value(1))
        attributes.roleDescription = Self.string(value(2))
        attributes.title = Self.string(value(3))
        attributes.elementDescription = Self.string(value(4))
        attributes.help = Self.string(value(5))
        attributes.placeholder = Self.string(value(6))
        attributes.value = Self.valueText(value(7), role: role)
        attributes.domID = Self.string(value(8))
        attributes.domClasses = (value(9) as? [Any])?.compactMap { $0 as? String } ?? []
        attributes.identifier = Self.string(value(10))
        attributes.url = Self.urlString(value(11))
        attributes.document = Self.urlString(value(12))
        if let origin = Self.point(value(13)), let size = Self.size(value(14)) {
            attributes.frame = CGRect(origin: origin, size: size)
        }
        if let parent = value(15), CFGetTypeID(parent) == AXUIElementGetTypeID() {
            attributes.parent = adopt(parent as! AXUIElement)
        }
        return attributes
    }

    func children(of node: AXUIElement) -> [AXUIElement] {
        var raw: CFArray?
        guard AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0, 50, &raw) == .success,
              let list = raw as? [AXUIElement] else { return [] }
        return list.map(adopt)
    }

    func childCount(of node: AXUIElement) -> Int {
        var count: CFIndex = 0
        guard AXUIElementGetAttributeValueCount(node, kAXChildrenAttribute as CFString, &count) == .success else { return -1 }
        return count
    }

    func requestWebAccessibility() -> Bool {
        // AXManualAccessibility, not AXEnhancedUserInterface: the latter also
        // switches off window animations and makes some apps lay out slowly.
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success
    }

    // MARK: Value conversion

    static func string(_ value: AnyObject?) -> String? {
        guard let value else { return nil }
        if let s = value as? String { return s.isEmpty ? nil : s }
        if let a = value as? NSAttributedString { return a.string.isEmpty ? nil : a.string }
        return nil
    }

    /// Text values, and numbers only where the number is the point (a slider's position).
    static func valueText(_ value: AnyObject?, role: String) -> String? {
        if let s = string(value) { return s }
        if let n = value as? NSNumber,
           ["AXSlider", "AXProgressIndicator", "AXLevelIndicator", "AXIncrementor", "AXValueIndicator"].contains(role) {
            return n.stringValue
        }
        return nil
    }

    static func urlString(_ value: AnyObject?) -> String? {
        guard let value else { return nil }
        if let url = value as? URL { return url.absoluteString }
        return string(value)
    }

    static func point(_ value: AnyObject?) -> CGPoint? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(value as! AXValue, .cgPoint, &p) ? p : nil
    }

    static func size(_ value: AnyObject?) -> CGSize? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &s) ? s : nil
    }
}
