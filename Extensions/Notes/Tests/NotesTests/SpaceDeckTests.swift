import AppKit
import XCTest
@testable import Notes

@MainActor
final class SpaceDeckTests: XCTestCase {
    // AppKit can run deferred panel work after the test has returned.
    private static var keepAlive: [NoteLibrary] = []

    private func fixture() throws -> (NoteLibrary, Note, Note) {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let library = NoteLibrary(root: root, preferences: NotesPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        Self.keepAlive.append(library)
        library.load()
        let personal = try XCTUnwrap(library.activeSpace)
        let ideas = library.addSpace(named: "Ideas", in: personal)
        let prompts = library.addSpace(named: "Prompts")
        func make(_ space: NoteSpace, _ text: String) -> Note {
            let frame = CGRect(x: -3000, y: 120, width: 330, height: 360)
            let note = Note(record: NoteRecord(id: UUID(), spaceID: space.id, created: Date(), modified: Date(),
                                               isPinned: false, isOpen: false, frame: frame), text: text)
            library.notes.append(note)
            return note
        }
        let draft = make(ideas, "# Summer plans\n" + String(repeating: "Take the train to Porto.\n", count: 70))
        let prompt = make(prompts, "# Writing\nWrite three opening lines.")
        return (library, draft, prompt)
    }

    func testListFiltersArePerRootAndMovesRequireLocalDrag() throws {
        let (library, draft, prompt) = try fixture()
        let deck = SpaceDeck(library: library)
        let list = SwitcherModel(library: library)
        list.prepare(current: draft)
        list.query = "Porto"
        deck.begin(note: draft, list: list)
        XCTAssertEqual(deck.pages, [.all, .space(library.homeSpaceID), .space(prompt.spaceID)])
        XCTAssertEqual(deck.selection, .space(library.homeSpaceID))
        deck.step(1)
        XCTAssertEqual(list.query, "Porto")
        deck.apply(try XCTUnwrap(deck.selection), to: list)
        XCTAssertEqual(list.flat.map(\.id), [prompt.id])
        list.query = "Writing"
        deck.begin(note: draft, list: list)
        deck.step(-1)
        deck.apply(try XCTUnwrap(deck.selection), to: list)
        XCTAssertEqual(list.scope, .space(draft.spaceID))
        XCTAssertEqual(list.query, "Porto")
        XCTAssertFalse(deck.move(prompt.id.uuidString, to: .space(draft.spaceID)))
        XCTAssertTrue(deck.move(deck.dragPrefix + prompt.id.uuidString, to: .space(draft.spaceID)))
        XCTAssertEqual(prompt.spaceID, draft.spaceID)
    }

    func testTrackpadStepsOncePerSwipeWithZeroDeltaBoundaries() throws {
        let (library, draft, prompt) = try fixture()
        let deck = SpaceDeck(library: library)
        deck.begin(note: draft, list: nil)
        deck.scroll(x: 0, phase: .began, time: 1, precise: true)
        deck.scroll(x: -48, phase: .changed, time: 1.01, precise: true)
        deck.scroll(x: -90, phase: .changed, time: 1.02, precise: true)
        deck.scroll(x: 0, phase: .ended, time: 1.03, precise: true)
        XCTAssertEqual(deck.selection, .space(prompt.spaceID))
        deck.scroll(x: 0, phase: .began, time: 1.05, precise: true)
        deck.scroll(x: 50, phase: .changed, time: 1.06, precise: true)
        XCTAssertEqual(deck.selection, .space(library.homeSpaceID))
    }

    func testEditorAndOverviewRoundTrips() throws {
        let (library, draft, prompt) = try fixture()
        library.open(draft, from: nil, focus: false)
        let controller = try XCTUnwrap(library.controller(for: draft))
        defer { controller.dismiss() }
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.45)) }
        func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: controller.panel.windowNumber, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
            controller.panel.sendEvent(event)
        }
        settle()
        let editor = controller.editor
        editor.focus(atEnd: true)
        editor.textView.insertText("Remember tickets", replacementRange: editor.textView.selectedRange())
        XCTAssertTrue(draft.text.hasSuffix("Remember tickets"))
        let selection = NSRange(location: 300, length: 5)
        editor.textView.setSelectedRange(selection)
        let clip = editor.scrollView.contentView
        clip.scroll(to: CGPoint(x: 0, y: 150))
        editor.scrollView.reflectScrolledClipView(clip)
        settle()
        let before = clip.bounds.origin.y
        XCTAssertGreaterThan(before, 0)
        try key(1, .control)
        settle()
        try key(124)
        XCTAssertEqual(controller.deck.selection, .space(prompt.spaceID))
        try key(53)
        settle()
        XCTAssertTrue(controller.note === draft)
        XCTAssertTrue(editor.textView.string.hasSuffix("Remember tickets"))
        XCTAssertEqual(editor.textView.selectedRange(), selection)
        XCTAssertEqual(clip.bounds.origin.y, before, accuracy: 1)
        try key(1, .control)
        try key(124)
        try key(36)
        settle()
        XCTAssertTrue(controller.note === prompt)
        try key(1, .control)
        try key(123)
        try key(36)
        settle()
        XCTAssertTrue(controller.note === draft)
        XCTAssertTrue(editor.textView.string.hasSuffix("Remember tickets"))
        XCTAssertEqual(editor.textView.selectedRange(), selection)
        XCTAssertEqual(clip.bounds.origin.y, before, accuracy: 1)
        controller.toggleSwitcher()
        settle()
        controller.switcher.query = "train"
        try key(1, .control)
        try key(124)
        try key(36)
        settle()
        XCTAssertTrue(controller.state.showsSwitcher)
        XCTAssertTrue(controller.note === draft)
        XCTAssertEqual(controller.switcher.scope, .space(prompt.spaceID))
        XCTAssertEqual(controller.switcher.query, "")
        controller.newNoteFromSwitcher(query: "Fresh capture")
        settle()
        XCTAssertEqual(controller.note.spaceID, library.homeSpaceID)
        XCTAssertTrue(controller.note.text.contains("Fresh capture"))
    }
}
