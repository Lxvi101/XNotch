import Foundation

/// How much an element tells an agent, used to decide which elements under a
/// mark are worth naming. Layout plumbing (scroll areas, split views, bare
/// groups) is `.none` and never named.
enum RoleKind: Int, Comparable, Sendable {
    case none
    /// A group, list or table that can be found in source: it has a DOM id,
    /// an identifier, a label or class names.
    case container
    /// Static text with words in it.
    case text
    /// Images, headings, cells, rows: things a person points at.
    case content
    /// Buttons, links, fields, checkboxes, menu items, tabs.
    case control

    static func < (a: RoleKind, b: RoleKind) -> Bool { a.rawValue < b.rawValue }

    /// Small score bonus so a button beats the text inside it when both fit a mark equally well.
    var prior: Double {
        switch self {
        case .none: return 0
        case .container: return 0
        case .text: return 0.04
        case .content: return 0.08
        case .control: return 0.12
        }
    }
}

enum ElementRoles {
    static let controls: Set<String> = [
        "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXCheckBox", "AXRadioButton", "AXMenuItem",
        "AXMenuBarItem", "AXMenuButton", "AXPopUpButton", "AXComboBox", "AXSlider", "AXIncrementor",
        "AXDisclosureTriangle", "AXColorWell", "AXDateField", "AXTimeField", "AXSearchField", "AXDockItem",
        "AXSwitch", "AXToggle", "AXStepper", "AXSegmentedControl"
    ]
    static let content: Set<String> = [
        "AXImage", "AXHeading", "AXCell", "AXRow", "AXProgressIndicator", "AXLevelIndicator",
        "AXValueIndicator", "AXRelevanceIndicator", "AXBusyIndicator", "AXTab"
    ]
    static let containers: Set<String> = [
        "AXGroup", "AXList", "AXTable", "AXOutline", "AXToolbar", "AXRadioGroup", "AXTabGroup",
        "AXBrowser", "AXGrid", "AXSheet", "AXDrawer", "AXPopover", "AXCollection", "AXForm"
    ]
    /// Never named: the page itself, the window, scroll and layout views.
    static let structural: Set<String> = [
        "AXWebArea", "AXWindow", "AXApplication", "AXScrollArea", "AXScrollBar", "AXSplitGroup",
        "AXSplitter", "AXLayoutArea", "AXLayoutItem", "AXUnknown", "AXMatte", "AXGrowArea", "AXRuler",
        "AXRulerMarker", "AXHandle", "AXSystemWide"
    ]

    /// Decides whether an element is worth naming.
    static func kind(role: String, subrole: String?, hasText: Bool, hasIdentity: Bool, hasClasses: Bool) -> RoleKind {
        if structural.contains(role) { return .none }
        if controls.contains(role) { return .control }
        if content.contains(role) {
            // A table row or cell with nothing in it is layout, not content.
            if (role == "AXRow" || role == "AXCell") && !hasText && !hasIdentity { return .none }
            return .content
        }
        if role == "AXStaticText" { return hasText ? .text : .none }
        if containers.contains(role) || role.hasPrefix("AX") {
            if hasIdentity || hasText { return .container }
            // Web landmarks (navigation, banner, main…) mean something even unnamed.
            if let subrole, subrole.hasPrefix("AXLandmark") || subrole == "AXApplicationDialog"
                || subrole == "AXDocumentArticle" || subrole == "AXTabPanel" {
                return .container
            }
            return hasClasses ? .container : .none
        }
        return .none
    }

    /// The plain English word for a role, so the brief reads the same whatever
    /// language macOS runs in (macOS's own role descriptions are localized:
    /// "Taste", "Zelle"). Falls back to macOS's description, then the role name.
    static func word(role: String, subrole: String?, systemDescription: String?) -> String {
        if let subrole, let word = subroleWords[subrole] { return word }
        if let word = roleWords[role] { return word }
        if let description = systemDescription?.trimmingCharacters(in: .whitespaces), !description.isEmpty,
           description.unicodeScalars.allSatisfy({ $0.isASCII }) {
            return description.lowercased()
        }
        return humanized(role)
    }

    /// "AXSplitGroup" → "split group".
    static func humanized(_ role: String) -> String {
        var name = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
        if name.isEmpty { name = role }
        var out = ""
        for ch in name {
            if ch.isUppercase, !out.isEmpty { out.append(" ") }
            out.append(contentsOf: ch.lowercased())
        }
        return out.isEmpty ? "element" : out
    }

    static let roleWords: [String: String] = [
        "AXButton": "button", "AXLink": "link", "AXImage": "image", "AXHeading": "heading",
        "AXStaticText": "text", "AXTextField": "text field", "AXTextArea": "text area",
        "AXCheckBox": "checkbox", "AXRadioButton": "radio button", "AXMenuItem": "menu item",
        "AXMenuBarItem": "menu", "AXMenuButton": "menu button", "AXPopUpButton": "pop-up button",
        "AXComboBox": "combo box", "AXSlider": "slider", "AXIncrementor": "stepper",
        "AXDisclosureTriangle": "disclosure triangle", "AXColorWell": "color well", "AXCell": "cell",
        "AXRow": "row", "AXGroup": "group", "AXList": "list", "AXTable": "table", "AXOutline": "outline",
        "AXToolbar": "toolbar", "AXRadioGroup": "segmented control", "AXTabGroup": "tab group",
        "AXProgressIndicator": "progress bar", "AXLevelIndicator": "level indicator",
        "AXDateField": "date field", "AXTimeField": "time field", "AXWebArea": "web page",
        "AXWindow": "window", "AXSheet": "sheet", "AXPopover": "popover", "AXDockItem": "Dock item",
        "AXSearchField": "search field", "AXSwitch": "switch", "AXToggle": "toggle", "AXTab": "tab",
        "AXForm": "form", "AXBrowser": "column browser", "AXGrid": "grid", "AXScrollArea": "scroll area"
    ]

    static let subroleWords: [String: String] = [
        "AXTabButton": "tab", "AXSwitch": "switch", "AXToggle": "toggle", "AXSearchField": "search field",
        "AXSecureTextField": "password field", "AXCloseButton": "close button",
        "AXMinimizeButton": "minimize button", "AXZoomButton": "zoom button",
        "AXFullScreenButton": "full screen button", "AXSortButton": "sort button",
        "AXOutlineRow": "row", "AXTableRow": "row", "AXLandmarkNavigation": "navigation",
        "AXLandmarkBanner": "header", "AXLandmarkContentInfo": "footer", "AXLandmarkMain": "main content",
        "AXLandmarkSearch": "search", "AXLandmarkRegion": "region", "AXLandmarkComplementary": "sidebar",
        "AXLandmarkForm": "form", "AXApplicationDialog": "dialog", "AXApplicationAlertDialog": "alert",
        "AXApplicationAlert": "alert", "AXDocumentArticle": "article", "AXTabPanel": "tab panel",
        "AXContentList": "list", "AXDescriptionList": "description list"
    ]
}
