import CoreGraphics
import Foundation
import LassoCore
import LassoRender
import Observation

// What the SwiftUI chrome draws, split so each view reads only what it shows:
// the mark list changes when a mark is added or removed, a mark's note when
// words arrive, and the voice level (30 times a second) lives in `LevelMeter`,
// read only by the tiny bars that draw it. Stroke points are never observed;
// the Metal view gets them through its scene.

/// Where a session stands, as the chrome shows it.
enum OverlayPhase: Equatable {
    /// The key is down: talk and draw, letting go finishes.
    case holding
    /// The key was tapped: the overlay stays, silent, until Return or Escape.
    case sticky
    /// Waiting for the transcripts and writing the capture out.
    case finishing
}

/// What one mark (or the general note) says: the transcript, anything typed,
/// and the on-device words while the user is still talking.
@MainActor
@Observable
final class NoteItem {
    /// The full final transcript for this target, as LassoVoice last sent it.
    private(set) var spokenRaw = ""
    var typed = ""
    /// On-device words while talking. May hold the whole target's words or only
    /// the current chunk's; `shownText` copes with both.
    var live = ""
    var state: NoteState = .empty
    /// The transcript the user had already folded into `typed` by editing the
    /// note; later transcripts of the same target repeat it, so it is cut off.
    private(set) var spokenBaseline = ""

    /// The transcript minus what the user already edited into `typed`.
    var spoken: String {
        let raw = spokenRaw.trimmed
        let base = spokenBaseline.trimmed
        if !base.isEmpty, raw.hasPrefix(base) { return String(raw.dropFirst(base.count)).trimmed }
        return raw
    }

    /// Words still being spoken that aren't in the transcript yet.
    var liveExtra: String {
        let words = live.trimmed
        let raw = spokenRaw.trimmed
        if !raw.isEmpty, words.hasPrefix(raw) { return String(words.dropFirst(raw.count)).trimmed }
        return words
    }

    /// What the bubble shows: the transcript and typed text, then any words
    /// still being spoken.
    var shownText: String { NoteItem.join([spoken, typed, liveExtra]) }

    /// What goes into the export: typed and spoken text, both kept.
    var finalText: String { NoteItem.join([spoken, typed]) }

    var isEmpty: Bool { shownText.isEmpty }

    /// A finished transcript (all of this target's chunks). `keepLive` when a
    /// newer chunk is still being spoken to the same target.
    func setSpoken(_ text: String, failed: Bool, keepLive: Bool) {
        spokenRaw = text
        if keepLive { return }
        live = ""
        state = failed ? .failed : .done
    }

    /// Adds words that were meant for a stroke that turned out to be a click.
    func appendSpoken(_ text: String) {
        let extra = text.trimmed
        guard !extra.isEmpty else { return }
        spokenRaw = NoteItem.join([spokenRaw, extra])
        if state == .empty { state = .done }
    }

    /// The user edited the note: the edited text becomes the typed text, and
    /// the transcript as it was when editing began counts as included in it.
    func replaceWithTyped(_ text: String, baseline: String) {
        guard text.trimmed != finalText else { return }
        spokenBaseline = baseline
        typed = text.trimmed
        if state == .empty || state == .listening { state = typed.isEmpty && spoken.isEmpty ? .empty : .done }
    }

    nonisolated static func join(_ parts: [String]) -> String {
        parts.map(\.trimmed).filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// Which way a note bubble grows from its anchor.
enum BubbleSide: Equatable {
    /// The bubble's left edge is at the anchor (it sits right of the mark).
    case leading
    /// The bubble's right edge is at the anchor (it sits left of the mark).
    case trailing
}

/// Where a note bubble sits: its top corner on the `side` edge at `anchor`.
struct BubblePlacement: Equatable {
    var anchor: CGPoint
    var side: BubbleSide
}

/// One numbered mark as the chrome shows it.
@MainActor
@Observable
final class MarkItem: Identifiable {
    let id: UUID
    let number: Int
    let displayID: DisplayID
    let note = NoteItem()
    /// The pen is still down: no badge yet, and the bubble waits by the pen.
    var isDrawing = true
    var badge: CGPoint = .zero
    var bubble: BubblePlacement
    /// What the mark points at, once Accessibility has been read.
    var target: MarkTarget?
    /// The stroke itself, for the renderer and the export. Never read by views.
    @ObservationIgnored var stroke: LassoStroke

    init(number: Int, stroke: LassoStroke, bubble: BubblePlacement) {
        id = stroke.id
        self.number = number
        displayID = stroke.displayID
        self.stroke = stroke
        self.bubble = bubble
    }

    var renderStroke: RenderStroke { RenderStroke(stroke, number: number) }

    /// The element's name for the bubble's small second line, like `button “Start free trial”`.
    var elementName: String? { target?.elements.first.map(ElementName.describe) }
}

/// Plain names for what a mark points at.
enum ElementName {
    private static let roles: [String: String] = [
        "AXButton": "button", "AXLink": "link", "AXImage": "image", "AXStaticText": "text",
        "AXTextField": "text field", "AXTextArea": "text area", "AXSearchField": "search field",
        "AXHeading": "heading", "AXCheckBox": "checkbox", "AXRadioButton": "radio button",
        "AXPopUpButton": "pop-up menu", "AXMenuButton": "menu button", "AXComboBox": "combo box",
        "AXSlider": "slider", "AXTabGroup": "tabs", "AXTab": "tab", "AXList": "list", "AXTable": "table",
        "AXRow": "row", "AXCell": "cell", "AXGroup": "group", "AXToolbar": "toolbar", "AXWebArea": "page",
        "AXMenuItem": "menu item", "AXMenuBarItem": "menu", "AXSwitch": "switch", "AXDisclosureTriangle": "disclosure",
        "AXScrollArea": "scroll area", "AXSplitGroup": "split view", "AXOutline": "outline", "AXWindow": "window"
    ]

    /// English on purpose: macOS's role descriptions follow the system language.
    static func describe(_ element: UIElementInfo) -> String {
        let kind = roles[element.role] ?? element.roleDescription?.lowercased() ?? plain(element.role)
        let words = [element.label, element.value].compactMap { $0?.trimmed }.first { !$0.isEmpty }
        if let words {
            let short = words.count > 42 ? String(words.prefix(40)).trimmed + "…" : words
            return "\(kind) “\(short)”"
        }
        if let id = element.domID?.trimmed, !id.isEmpty { return "\(kind) #\(id)" }
        if let first = element.domClasses.first { return "\(kind) .\(first)" }
        return kind
    }

    /// "AXDateTimeArea" → "date time area".
    private static func plain(_ role: String) -> String {
        let name = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
        var out = ""
        for character in name {
            if character.isUppercase, !out.isEmpty { out += " " }
            out += character.lowercased()
        }
        return out.isEmpty ? "element" : out
    }
}

/// The element under the pointer in tap mode: a click would mark it.
struct HoverHighlight: Equatable {
    var displayID: DisplayID
    var frame: CGRect
}

/// The voice level, apart from everything else so only the bars read it.
@MainActor
@Observable
final class LevelMeter {
    var level: Float = 0
}

/// The session as the chrome sees it.
@MainActor
@Observable
final class OverlayModel {
    var phase: OverlayPhase = .holding
    var marks: [MarkItem] = []
    let general = NoteItem()
    /// The mark speech goes to; nil is the general note.
    var targetID: UUID?
    var isListening = false
    /// The microphone may be used this session (the setting is on and it opened).
    var micAvailable: Bool
    /// One short line when the microphone couldn't be opened.
    var micProblem: String?
    /// The mark whose note is being typed, and the text in its field.
    var editingID: UUID?
    var draft = ""
    /// The display the pointer is on: it shows the hint pill.
    var pointerDisplay: DisplayID?
    /// The pill steps aside while the pen is near it.
    var pillDimmed = false
    /// Set when the overlay starts leaving.
    var exit: OverlayExit?
    /// The capture is on the clipboard.
    var copied = false
    /// The app the capture will be pasted into, when it will be.
    var pasteTarget: String?
    /// The element a click would mark, outlined faintly.
    var hover: HoverHighlight?
    /// The key to hold, as people read it ("⌃⌥A", "fn"); nil when there is none.
    let shortcutText: String?

    /// What the chrome's buttons and fields ask for.
    struct Actions {
        var done: @MainActor () -> Void = {}
        var cancel: @MainActor () -> Void = {}
        var beginEdit: @MainActor (UUID) -> Void = { _ in }
        var commitEdit: @MainActor () -> Void = {}
    }

    @ObservationIgnored var actions = Actions()

    init(micAvailable: Bool, shortcutText: String?) {
        self.micAvailable = micAvailable
        self.shortcutText = shortcutText
    }

    func mark(_ id: UUID?) -> MarkItem? {
        guard let id else { return nil }
        return marks.first { $0.id == id }
    }

    /// Notes still waiting for words, so the finish shows "writing it down".
    var hasPendingSpeech: Bool {
        let pending: (NoteItem) -> Bool = { $0.state == .listening || $0.state == .transcribing }
        return pending(general) || marks.contains { pending($0.note) }
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
