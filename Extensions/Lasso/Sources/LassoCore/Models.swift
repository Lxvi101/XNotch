import CoreGraphics
import Foundation
import QuartzCore

// MARK: Coordinates
//
// Everything Lasso draws lives on one display. Points on a display are in
// *display-local points*: origin at the display's top-left corner, y going
// down, in points (not pixels). That matches CGImage and Metal texture space,
// so a screenshot pixel is `point * scale`. Only window placement uses AppKit's
// global coordinates (`DisplayShot.frame`).

public typealias DisplayID = UInt32

/// Seconds since the session started. Strokes, ripples and the renderer all
/// read the same clock, so animations line up with input.
public struct SessionClock: Sendable, Hashable {
    public let origin: CFTimeInterval

    public init(origin: CFTimeInterval = CACurrentMediaTime()) {
        self.origin = origin
    }

    public func now() -> Double { CACurrentMediaTime() - origin }
}

// MARK: Strokes and marks

/// One freehand stroke on one display.
public struct LassoStroke: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var displayID: DisplayID
    /// Raw input, display-local points, in drawing order.
    public var points: [CGPoint]
    /// Session time the pen went down.
    public var startedAt: Double
    /// Session time the pen came up; nil while drawing.
    public var endedAt: Double?
    /// Whether the stroke ends near where it began (a loop around something)
    /// rather than an open line (an underline, a strike-through, an arrow).
    public var isClosed: Bool

    public init(id: UUID = UUID(), displayID: DisplayID, points: [CGPoint] = [], startedAt: Double,
                endedAt: Double? = nil, isClosed: Bool = false) {
        self.id = id
        self.displayID = displayID
        self.points = points
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.isClosed = isClosed
    }

    public var isDrawing: Bool { endedAt == nil }
    public var bounds: CGRect { LassoGeometry.bounds(of: points) }
}

/// Where a mark's note stands.
public enum NoteState: String, Codable, Hashable, Sendable {
    /// Nothing said or typed yet.
    case empty
    /// The microphone is on and this mark is the one being talked about.
    case listening
    /// Audio was sent off; `note` may hold the on-device guess meanwhile.
    case transcribing
    /// `note` is final (transcribed or typed).
    case done
    /// Transcription failed; `note` holds whatever on-device text there was.
    case failed
}

// MARK: What a mark points at

/// One user-interface element under a mark, read through Accessibility, so the
/// agent knows exactly which control is meant ("the button "Start free trial",
/// #cta-trial"), the way Loupe names elements.
public struct UIElementInfo: Codable, Hashable, Sendable {
    /// Accessibility role, e.g. "AXButton", "AXLink", "AXImage", "AXStaticText".
    public var role: String
    /// macOS's plain word for the role: "button", "link", "heading".
    public var roleDescription: String?
    /// Title, label or description: the words a person would use for it.
    public var label: String?
    /// Its text or value, trimmed to a sentence or so.
    public var value: String?
    /// Web content: the DOM id and class list. Native apps: the developer's
    /// accessibility identifier goes in `domID` (AppKit's automatic `_NS:` ids
    /// are left out), since either way it's the name to search the source for.
    public var domID: String?
    public var domClasses: [String]
    /// A link's destination.
    public var url: String?
    /// Display-local points.
    public var frame: CGRect
    /// Roles from the window down to this element, e.g. ["AXWindow", "AXWebArea", "AXGroup", "AXButton"].
    public var path: [String]

    public init(role: String, roleDescription: String? = nil, label: String? = nil, value: String? = nil,
                domID: String? = nil, domClasses: [String] = [], url: String? = nil, frame: CGRect,
                path: [String] = []) {
        self.role = role
        self.roleDescription = roleDescription
        self.label = label
        self.value = value
        self.domID = domID
        self.domClasses = domClasses
        self.url = url
        self.frame = frame
        self.path = path
    }
}

/// Where a mark sits: which app and window, which web page, which elements.
public struct MarkTarget: Codable, Hashable, Sendable {
    public var appName: String?
    public var bundleID: String?
    public var windowTitle: String?
    /// The web page's address when the mark is on a page in a browser.
    public var pageURL: String?
    /// Best match first, at most a few. Empty without Accessibility.
    public var elements: [UIElementInfo]

    public init(appName: String? = nil, bundleID: String? = nil, windowTitle: String? = nil,
                pageURL: String? = nil, elements: [UIElementInfo] = []) {
        self.appName = appName
        self.bundleID = bundleID
        self.windowTitle = windowTitle
        self.pageURL = pageURL
        self.elements = elements
    }
}

/// A numbered stroke and what the user said or typed about it.
public struct LassoMark: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID { stroke.id }
    /// 1-based, in drawing order across all displays.
    public var number: Int
    public var stroke: LassoStroke
    /// The annotation: transcript or typed text. Empty when there is none.
    public var note: String
    /// On-device words while the user is still speaking (shown live, never exported
    /// when `note` is set).
    public var liveCaption: String
    public var noteState: NoteState
    /// What the mark points at (app, window, page, elements); nil until inspected
    /// or when nothing could be read.
    public var target: MarkTarget?

    public init(number: Int, stroke: LassoStroke, note: String = "", liveCaption: String = "",
                noteState: NoteState = .empty, target: MarkTarget? = nil) {
        self.number = number
        self.stroke = stroke
        self.note = note
        self.liveCaption = liveCaption
        self.noteState = noteState
        self.target = target
    }

    /// What to show or export: the final note, else the live caption.
    public var displayText: String {
        let final = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return final.isEmpty ? liveCaption.trimmingCharacters(in: .whitespacesAndNewlines) : final
    }
}

// MARK: Screenshots

/// A window that was on screen when the shot was taken, for cropping the
/// export to the windows a mark touches and for finding the app under a mark.
public struct ShotWindow: Codable, Hashable, Sendable {
    public var windowID: UInt32
    public var pid: Int32
    public var appName: String?
    public var bundleID: String?
    public var title: String?
    /// Display-local points (may reach past the display's edges).
    public var frame: CGRect

    public init(windowID: UInt32, pid: Int32, appName: String? = nil, bundleID: String? = nil,
                title: String? = nil, frame: CGRect) {
        self.windowID = windowID
        self.pid = pid
        self.appName = appName
        self.bundleID = bundleID
        self.title = title
        self.frame = frame
    }
}

/// One display, frozen at the moment the session began.
public struct DisplayShot: @unchecked Sendable, Identifiable {
    public var id: DisplayID { displayID }
    public var displayID: DisplayID
    /// The display's frame in AppKit global coordinates (points, origin bottom-left
    /// of the main display), for placing the overlay window.
    public var frame: CGRect
    /// Pixels per point.
    public var scale: CGFloat
    /// The whole display, `frame.size * scale` pixels.
    public var image: CGImage
    /// The frontmost app and its focused window's title when the shot was taken,
    /// to tell the agent what it is looking at. Either may be nil.
    public var appName: String?
    public var windowTitle: String?
    /// Normal (layer 0) windows on this display, frontmost first, excluding this app's.
    public var windows: [ShotWindow]

    public init(displayID: DisplayID, frame: CGRect, scale: CGFloat, image: CGImage,
                appName: String? = nil, windowTitle: String? = nil, windows: [ShotWindow] = []) {
        self.displayID = displayID
        self.frame = frame
        self.scale = scale
        self.image = image
        self.appName = appName
        self.windowTitle = windowTitle
        self.windows = windows
    }

    /// The frontmost window containing a display-local point.
    public func window(at point: CGPoint) -> ShotWindow? {
        windows.first { $0.frame.contains(point) }
    }

    /// Display-local size in points.
    public var size: CGSize { frame.size }
}

// MARK: Session results

/// Everything a finished session produced, before it is written out.
public struct LassoCapture: Sendable {
    public var shots: [DisplayShot]
    public var marks: [LassoMark]
    /// What was said before the first mark (or with no marks at all): context
    /// for the whole capture, like "on the pricing page…".
    public var generalNote: String
    public var date: Date

    public init(shots: [DisplayShot], marks: [LassoMark], generalNote: String, date: Date = Date()) {
        self.shots = shots
        self.marks = marks
        self.generalNote = generalNote
        self.date = date
    }

    /// Displays that have at least one mark, or the first display when nothing
    /// was marked (a capture with only a spoken note).
    public var shotsWithMarks: [DisplayShot] {
        let marked = shots.filter { shot in marks.contains { $0.stroke.displayID == shot.displayID } }
        if !marked.isEmpty { return marked }
        return shots.first.map { [$0] } ?? []
    }
}
