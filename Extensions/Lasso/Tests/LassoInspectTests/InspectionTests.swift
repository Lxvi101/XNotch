import CoreGraphics
import XCTest
import LassoCore
@testable import LassoInspect

/// An element in a fake accessibility tree. Frames are global.
final class FakeNode: Hashable {
    var attributes: NodeAttributes<FakeNode>
    weak var parent: FakeNode?
    var children: [FakeNode] = []

    init(_ role: String, _ frame: CGRect, title: String? = nil, value: String? = nil, subrole: String? = nil,
         description: String? = nil, domID: String? = nil, classes: [String] = [], url: String? = nil,
         identifier: String? = nil, children: [FakeNode] = []) {
        attributes = NodeAttributes(role: role, subrole: subrole, title: title, elementDescription: description,
                                    value: value, domID: domID, domClasses: classes, identifier: identifier,
                                    url: url, frame: frame)
        self.children = children
        for child in children { child.parent = self }
    }

    static func == (a: FakeNode, b: FakeNode) -> Bool { a === b }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

final class FakeTree: AccessibilityTree {
    let root: FakeNode
    /// Children of this node stay hidden until web accessibility is requested (Chromium).
    var hiddenUntilRequested: FakeNode?
    var failuresLeft = 0
    var timesOut = false
    var delayPerCall: TimeInterval = 0
    private(set) var requests = 0
    private(set) var hitTests = 0

    init(root: FakeNode) { self.root = root }

    private func visibleChildren(_ node: FakeNode) -> [FakeNode] {
        node === hiddenUntilRequested && requests == 0 ? [] : node.children
    }

    func hitTest(_ point: CGPoint) -> HitResult<FakeNode> {
        hitTests += 1
        if delayPerCall > 0 { Thread.sleep(forTimeInterval: delayPerCall) }
        if timesOut { return .timedOut }
        if failuresLeft > 0 { failuresLeft -= 1; return .failed }
        guard root.attributes.frame!.contains(point) else { return .failed }
        var node = root
        // Later children are drawn on top.
        while let child = visibleChildren(node).last(where: { $0.attributes.frame!.contains(point) }) { node = child }
        return .node(node)
    }

    func read(_ node: FakeNode) -> NodeAttributes<FakeNode>? {
        if delayPerCall > 0 { Thread.sleep(forTimeInterval: delayPerCall) }
        var attributes = node.attributes
        attributes.parent = node.parent
        return attributes
    }

    func children(of node: FakeNode) -> [FakeNode] { visibleChildren(node) }
    func childCount(of node: FakeNode) -> Int { visibleChildren(node).count }

    func requestWebAccessibility() -> Bool {
        requests += 1
        return true
    }
}

/// A pricing page in a browser window, offset by `o` (the display's global origin).
func pricingPage(offset o: CGPoint = .zero) -> (tree: FakeTree, webArea: FakeNode) {
    func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: x + o.x, y: y + o.y, width: w, height: h) }
    let webArea = FakeNode("AXWebArea", r(100, 130, 800, 570), url: "https://acme.com/pricing?session=abc123&tab=pro", children: [
        FakeNode("AXGroup", r(100, 130, 800, 40), subrole: "AXLandmarkNavigation", domID: "topnav", children: [
            FakeNode("AXLink", r(120, 140, 60, 20), title: "Pricing", domID: "nav-pricing", classes: ["nav-link", "active"],
                     url: "https://acme.com/pricing", children: [
                FakeNode("AXStaticText", r(120, 140, 60, 20), value: "Pricing")
            ])
        ]),
        FakeNode("AXHeading", r(120, 200, 300, 40), title: "Plans for teams", value: "1", children: [
            FakeNode("AXStaticText", r(120, 200, 300, 40), value: "Plans for teams")
        ]),
        FakeNode("AXButton", r(120, 280, 160, 40), title: "Start free trial", domID: "cta-trial",
                 classes: ["btn", "btn-primary", "px-4", "css-1q2w3e"], children: [
            FakeNode("AXStaticText", r(130, 290, 140, 20), value: "Start free trial")
        ]),
        FakeNode("AXGroup", r(400, 280, 240, 160), classes: ["card", "pricing-card"], children: [
            FakeNode("AXStaticText", r(420, 300, 100, 20), value: "Pro plan"),
            FakeNode("AXStaticText", r(420, 330, 150, 20), value: "$20 per month"),
            FakeNode("AXImage", r(580, 300, 40, 40), description: "Pro badge")
        ]),
        FakeNode("AXStaticText", r(120, 480, 400, 20), value: "Cancel\nanytime\u{202E} now")
    ])
    let scroll = FakeNode("AXScrollArea", r(100, 130, 800, 570), children: [webArea])
    let window = FakeNode("AXWindow", r(100, 100, 800, 600), title: "Acme — Pricing", subrole: "AXStandardWindow", children: [scroll])
    return (FakeTree(root: window), webArea)
}

final class InspectionTests: XCTestCase {
    let window = ShotWindow(windowID: 7, pid: 4242, appName: "Safari", bundleID: "com.apple.Safari",
                            title: "Acme — Pricing", frame: CGRect(x: 100, y: 100, width: 800, height: 600))
    var base: MarkTarget { MarkTarget(appName: "Safari", bundleID: "com.apple.Safari", windowTitle: "Acme — Pricing") }

    private func run(_ tree: FakeTree, _ points: [CGPoint], closed: Bool, origin: CGPoint = .zero,
                     webHelp: Inspection.WebHelp = .never, budget: TimeInterval = 5) -> MarkTarget? {
        let outcome = Inspection.target(tree: tree, shape: MarkShape(points: points, closed: closed), window: window,
                                        origin: origin, base: base, deadline: Deadline(seconds: budget), webHelp: webHelp)
        guard case .target(let target) = outcome else { return nil }
        return target
    }

    func testLoopAroundAButtonNamesTheButton() throws {
        let (tree, _) = pricingPage()
        let target = try XCTUnwrap(run(tree, loop(center: CGPoint(x: 200, y: 300), rx: 100, ry: 35), closed: true))
        let best = try XCTUnwrap(target.elements.first)
        XCTAssertEqual(best.role, "AXButton")
        XCTAssertEqual(best.roleDescription, "button")
        XCTAssertEqual(best.label, "Start free trial")
        XCTAssertEqual(best.domID, "cta-trial")
        XCTAssertEqual(best.domClasses, ["btn", "btn-primary", "px-4", "css-1q2w3e"])
        XCTAssertEqual(best.frame, CGRect(x: 120, y: 280, width: 160, height: 40))
        XCTAssertEqual(best.path, ["AXWindow", "AXScrollArea", "AXWebArea", "AXButton"])
        XCTAssertFalse(target.elements.contains { $0.role == "AXStaticText" && $0.value == "Start free trial" },
                       "the button's own text is the same thing")
        XCTAssertLessThanOrEqual(target.elements.count, 3)
        XCTAssertEqual(target.pageURL, "https://acme.com/pricing?session=%E2%80%A6&tab=pro")
        XCTAssertEqual(target.windowTitle, "Acme — Pricing")
        XCTAssertEqual(target.appName, "Safari")
        XCTAssertEqual(TargetText.lines(for: target).first,
                       "button \"Start free trial\" (#cta-trial, .btn .btn-primary) on https://acme.com/pricing?session=%E2%80%A6&tab=pro")
    }

    func testLoopAroundACardNamesTheCardByItsWords() throws {
        let (tree, _) = pricingPage()
        let target = try XCTUnwrap(run(tree, loop(center: CGPoint(x: 520, y: 360), rx: 140, ry: 95), closed: true))
        let best = try XCTUnwrap(target.elements.first)
        XCTAssertEqual(best.role, "AXGroup")
        XCTAssertEqual(best.domClasses, ["card", "pricing-card"])
        XCTAssertEqual(best.label, "Pro plan $20 per month")
    }

    func testUnderlineNamesTheHeadingAboveIt() throws {
        let (tree, _) = pricingPage()
        let target = try XCTUnwrap(run(tree, line(from: CGPoint(x: 125, y: 246), to: CGPoint(x: 415, y: 247)), closed: false))
        let best = try XCTUnwrap(target.elements.first)
        XCTAssertEqual(best.role, "AXHeading")
        XCTAssertEqual(best.label, "Plans for teams")
        XCTAssertNil(best.value, "a heading's level is not its text")
    }

    func testScreenTextIsCleaned() throws {
        let (tree, _) = pricingPage()
        let target = try XCTUnwrap(run(tree, loop(center: CGPoint(x: 320, y: 490), rx: 220, ry: 22), closed: true))
        XCTAssertEqual(target.elements.first?.value, "Cancel anytime now")
    }

    func testDisplayOffsetGivesDisplayLocalFrames() throws {
        let origin = CGPoint(x: 1680, y: -150)
        let (tree, _) = pricingPage(offset: origin)
        let target = try XCTUnwrap(run(tree, loop(center: CGPoint(x: 200, y: 300), rx: 100, ry: 35), closed: true, origin: origin))
        XCTAssertEqual(target.elements.first?.frame, CGRect(x: 120, y: 280, width: 160, height: 40))
    }

    func testClickOnLinkTextNamesTheLink() throws {
        let (tree, _) = pricingPage()
        let element = try XCTUnwrap(Inspection.element(tree: tree, at: CGPoint(x: 150, y: 150), origin: .zero,
                                                       deadline: Deadline(seconds: 5), webHelp: .never))
        XCTAssertEqual(element.role, "AXLink")
        XCTAssertEqual(element.label, "Pricing")
        XCTAssertEqual(element.url, "https://acme.com/pricing")
        XCTAssertEqual(element.domClasses, ["nav-link", "active"])
    }

    func testFirstFailedHitIsRetriedOnce() throws {
        let (tree, _) = pricingPage()
        tree.failuresLeft = 1
        let element = Inspection.element(tree: tree, at: CGPoint(x: 150, y: 150), origin: .zero,
                                         deadline: Deadline(seconds: 5), webHelp: .never)
        XCTAssertEqual(element?.role, "AXLink")
        XCTAssertEqual(tree.hitTests, 2)
    }

    func testEmptyChromiumPageIsAskedForItsTreeOnce() throws {
        let (tree, webArea) = pricingPage()
        tree.hiddenUntilRequested = webArea
        var asked = 0
        let help = Inspection.WebHelp(alreadyAsked: false, isChromium: true, markAsked: { asked += 1 })
        let target = try XCTUnwrap(run(tree, loop(center: CGPoint(x: 200, y: 300), rx: 100, ry: 35), closed: true, webHelp: help))
        XCTAssertEqual(tree.requests, 1)
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(target.elements.first?.label, "Start free trial")

        // Already asked this launch: don't ask again.
        let (again, area) = pricingPage()
        again.hiddenUntilRequested = area
        let askedBefore = Inspection.WebHelp(alreadyAsked: true, isChromium: true, markAsked: { asked += 1 })
        let empty = try XCTUnwrap(run(again, loop(center: CGPoint(x: 200, y: 300), rx: 100, ry: 35), closed: true, webHelp: askedBefore))
        XCTAssertEqual(again.requests, 0)
        XCTAssertEqual(asked, 1)
        XCTAssertTrue(empty.elements.isEmpty)
        XCTAssertEqual(empty.pageURL, "https://acme.com/pricing?session=%E2%80%A6&tab=pro")
    }

    func testAppThatDoesntAnswerIsReportedUnresponsive() {
        let (tree, _) = pricingPage()
        tree.timesOut = true
        let outcome = Inspection.target(tree: tree, shape: MarkShape(points: loop(center: CGPoint(x: 200, y: 300), rx: 100, ry: 35), closed: true),
                                        window: window, origin: .zero, base: base, deadline: Deadline(seconds: 5), webHelp: .never)
        guard case .unresponsive = outcome else { return XCTFail("expected unresponsive, got \(outcome)") }
        XCTAssertEqual(tree.hitTests, 1, "stops at the first unanswered call")
    }

    func testSlowAppStopsAtTheDeadlineWithWhatItHas() {
        let (tree, _) = pricingPage()
        tree.delayPerCall = 0.03
        let start = Date()
        let target = run(tree, loop(center: CGPoint(x: 200, y: 300), rx: 100, ry: 35), closed: true, budget: 0.15)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.6)
        XCTAssertNotNil(target)
        XCTAssertLessThan(tree.hitTests, 13)
    }

    func testMarkOutsideTheWindowGivesTheBaseTarget() throws {
        let (tree, _) = pricingPage()
        let target = try XCTUnwrap(run(tree, loop(center: CGPoint(x: 1500, y: 900), rx: 50, ry: 30), closed: true))
        XCTAssertEqual(target, base)
        XCTAssertEqual(tree.hitTests, 0)
    }

    func testNativeIdentifiersStandInForDOMIds() throws {
        let button = FakeNode("AXButton", CGRect(x: 120, y: 280, width: 160, height: 40), title: "Save Plan", identifier: "save-plan")
        let auto = FakeNode("AXButton", CGRect(x: 400, y: 280, width: 160, height: 40), title: "Cancel", identifier: "_NS:42")
        let root = FakeNode("AXWindow", CGRect(x: 100, y: 100, width: 800, height: 600), title: "Settings", children: [button, auto])
        let tree = FakeTree(root: root)
        let saved = try XCTUnwrap(run(tree, loop(center: CGPoint(x: 200, y: 300), rx: 100, ry: 35), closed: true))
        XCTAssertEqual(saved.elements.first?.domID, "save-plan")
        XCTAssertEqual(saved.elements.first?.path, ["AXWindow", "AXButton"])
        XCTAssertNil(saved.pageURL)
        let cancel = try XCTUnwrap(run(tree, loop(center: CGPoint(x: 480, y: 300), rx: 100, ry: 35), closed: true))
        XCTAssertEqual(cancel.elements.first?.label, "Cancel")
        XCTAssertNil(cancel.elements.first?.domID)
    }

    func testChromiumAppsAreRecognizedByTheirFramework() throws {
        let chromium = ["/Applications/Google Chrome.app", "/Applications/Ardia.app", "/Applications/T3 Code (Beta).app",
                        "/Applications/Visual Studio Code.app", "/Applications/Slack.app"]
            .filter { FileManager.default.fileExists(atPath: $0) }
        let native = ["/System/Library/CoreServices/Finder.app", "/Applications/Safari.app", "/System/Applications/TextEdit.app"]
            .filter { FileManager.default.fileExists(atPath: $0) }
        try XCTSkipIf(chromium.isEmpty && native.isEmpty, "no apps to look at")
        for path in chromium { XCTAssertTrue(InspectorState.bundleIsChromium(URL(fileURLWithPath: path)), path) }
        for path in native { XCTAssertFalse(InspectorState.bundleIsChromium(URL(fileURLWithPath: path)), path) }
    }

    func testUnresponsiveAppsAreSkippedForAWhile() {
        let state = InspectorState()
        XCTAssertFalse(state.isUnresponsive(99_999))
        state.markUnresponsive(99_999, for: 30)
        XCTAssertTrue(state.isUnresponsive(99_999))
        state.markUnresponsive(99_998, for: -1)
        XCTAssertFalse(state.isUnresponsive(99_998))
    }

    // MARK: Bounded

    func testBoundedReturnsTheLatestProgressWhenWorkHangs() async {
        let start = Date()
        let result = await Bounded.run(budget: 0.1, fallback: "fallback") { _, progress in
            progress("partial")
            Thread.sleep(forTimeInterval: 0.8)
            return "late"
        }
        XCTAssertEqual(result, "partial")
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.6)
        // Let the hung worker finish before the next test uses the queue.
        try? await Task.sleep(nanoseconds: 800_000_000)
    }

    func testBoundedReturnsTheWorkersResult() async {
        let result = await Bounded.run(budget: 1, fallback: 0) { deadline, _ in deadline.passed ? -1 : 42 }
        XCTAssertEqual(result, 42)
    }
}
