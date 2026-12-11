import CoreGraphics
import XCTest
import LassoCore
@testable import LassoInspect

/// Points on an ellipse, like a hand-drawn loop.
func loop(center: CGPoint, rx: CGFloat, ry: CGFloat, count: Int = 48) -> [CGPoint] {
    (0...count).map { i in
        let t = CGFloat(i) / CGFloat(count) * 2 * .pi
        return CGPoint(x: center.x + rx * cos(t), y: center.y + ry * sin(t))
    }
}

func line(from a: CGPoint, to b: CGPoint, count: Int = 30) -> [CGPoint] {
    (0...count).map { i in
        let t = CGFloat(i) / CGFloat(count)
        return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
    }
}

final class MarkShapeTests: XCTestCase {
    func testGestures() {
        XCTAssertEqual(MarkShape(points: loop(center: CGPoint(x: 100, y: 100), rx: 60, ry: 30), closed: true).gesture, .loop)
        XCTAssertEqual(MarkShape(points: [CGPoint(x: 5, y: 5)], closed: false).gesture, .dot)
        XCTAssertEqual(MarkShape(points: line(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 6, y: 4)), closed: false).gesture, .dot)
        XCTAssertEqual(MarkShape(points: line(from: CGPoint(x: 10, y: 100), to: CGPoint(x: 300, y: 104)), closed: false).gesture, .line)
        XCTAssertEqual(MarkShape(points: line(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 200, y: 180)), closed: false).gesture, .arrow)
        // Most of the way round, but the ends don't meet: still a loop.
        let curl = Array(loop(center: CGPoint(x: 200, y: 200), rx: 80, ry: 50).prefix(44))
        XCTAssertEqual(MarkShape(points: curl, closed: false).gesture, .loop)
    }

    func testLoopSamplesStayInsideTheLoopAndTheWindow() {
        let points = loop(center: CGPoint(x: 200, y: 150), rx: 100, ry: 40)
        let shape = MarkShape(points: points, closed: true)
        let samples = shape.samples()
        XCTAssertGreaterThanOrEqual(samples.count, 8)
        XCTAssertLessThanOrEqual(samples.count, 18)
        for p in samples { XCTAssertTrue(LassoGeometry.contains(points, p), "\(p) outside the loop") }
        let clip = CGRect(x: 0, y: 0, width: 200, height: 400)
        XCTAssertTrue(shape.samples(clippedTo: clip).allSatisfy { clip.contains($0) })
    }

    func testLineSamplesProbeAboveTheLine() {
        let shape = MarkShape(points: line(from: CGPoint(x: 100, y: 200), to: CGPoint(x: 300, y: 200)), closed: false)
        let samples = shape.samples()
        XCTAssertTrue(samples.contains { $0.y < 200 })
        XCTAssertTrue(samples.allSatisfy { $0.y <= 200 && $0.x >= 100 && $0.x <= 300 })
    }

    func testArrowSamplesStartAtTheTip() {
        let shape = MarkShape(points: line(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 100, y: 100)), closed: false)
        let first = shape.samples().first!
        XCTAssertEqual(first.x, 100, accuracy: 0.01)
        XCTAssertEqual(first.y, 100, accuracy: 0.01)
    }

    func testLoopFavoursTheElementItSurrounds() {
        // A loop drawn around a 160×40 button.
        let shape = MarkShape(points: loop(center: CGPoint(x: 200, y: 300), rx: 100, ry: 35), closed: true)
        let button = shape.score(frame: CGRect(x: 120, y: 280, width: 160, height: 40), kind: .control)
        let label = shape.score(frame: CGRect(x: 150, y: 290, width: 100, height: 20), kind: .text)
        let toolbar = shape.score(frame: CGRect(x: 0, y: 260, width: 900, height: 80), kind: .container)
        let page = shape.score(frame: CGRect(x: 0, y: 0, width: 1200, height: 800), kind: .container)
        let elsewhere = shape.score(frame: CGRect(x: 600, y: 600, width: 100, height: 40), kind: .control)
        XCTAssertGreaterThan(button, label)
        XCTAssertGreaterThan(button, toolbar)
        XCTAssertGreaterThan(toolbar, page)
        XCTAssertEqual(elsewhere, 0)
        XCTAssertEqual(shape.score(frame: CGRect(x: 120, y: 280, width: 160, height: 40), kind: .none), 0)
    }

    func testUnderlineFavoursTheTextAboveIt() {
        let shape = MarkShape(points: line(from: CGPoint(x: 120, y: 246), to: CGPoint(x: 420, y: 247)), closed: false)
        let heading = shape.fit(CGRect(x: 120, y: 200, width: 300, height: 40))
        let below = shape.fit(CGRect(x: 120, y: 260, width: 300, height: 40))
        let farAbove = shape.fit(CGRect(x: 120, y: 100, width: 300, height: 40))
        let column = shape.fit(CGRect(x: 100, y: 0, width: 400, height: 800))
        let narrow = shape.fit(CGRect(x: 120, y: 200, width: 30, height: 40))
        XCTAssertGreaterThan(heading, below)
        XCTAssertGreaterThan(heading, farAbove)
        XCTAssertGreaterThan(heading, column)
        XCTAssertGreaterThan(heading, narrow)
    }

    func testArrowFavoursTheSmallElementAtTheTip() {
        let shape = MarkShape(points: line(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 100, y: 100)), closed: false)
        let atTip = shape.fit(CGRect(x: 95, y: 95, width: 60, height: 24))
        let bigAtTip = shape.fit(CGRect(x: 50, y: 50, width: 800, height: 600))
        let away = shape.fit(CGRect(x: 400, y: 400, width: 60, height: 24))
        XCTAssertGreaterThan(atTip, bigAtTip)
        XCTAssertGreaterThan(atTip, away)
    }

    // MARK: Windows and coordinates

    func testWindowUnderMarkUsesTheVisibleWindow() {
        let front = ShotWindow(windowID: 1, pid: 10, frame: CGRect(x: 100, y: 100, width: 300, height: 300))
        let back = ShotWindow(windowID: 2, pid: 20, frame: CGRect(x: 0, y: 0, width: 1000, height: 800))
        // A loop inside the front window.
        let inFront = loop(center: CGPoint(x: 250, y: 250), rx: 60, ry: 40)
        XCTAssertEqual(InspectSpace.window(for: inFront, closed: true, in: [front, back])?.windowID, 1)
        // A loop in the back window, beside the front one.
        let inBack = loop(center: CGPoint(x: 700, y: 500), rx: 60, ry: 40)
        XCTAssertEqual(InspectSpace.window(for: inBack, closed: true, in: [front, back])?.windowID, 2)
        // Mostly over the back window, just touching the front one.
        let straddle = loop(center: CGPoint(x: 600, y: 250), rx: 230, ry: 40)
        XCTAssertEqual(InspectSpace.window(for: straddle, closed: true, in: [front, back])?.windowID, 2)
        XCTAssertNil(InspectSpace.window(for: loop(center: CGPoint(x: 2000, y: 2000), rx: 10, ry: 10), closed: true, in: [front, back]))
        XCTAssertNil(InspectSpace.window(for: inFront, closed: true, in: []))
    }

    func testCoordinateConversion() {
        // A display above the main one (AppKit y grows up).
        XCTAssertEqual(InspectSpace.origin(appKitFrame: CGRect(x: 0, y: 1050, width: 1920, height: 1080), mainDisplayHeight: 1050),
                       CGPoint(x: 0, y: -1080))
        // A display to the right, bottoms aligned.
        XCTAssertEqual(InspectSpace.origin(appKitFrame: CGRect(x: 1680, y: 0, width: 1920, height: 1200), mainDisplayHeight: 1050),
                       CGPoint(x: 1680, y: -150))
        let origin = CGPoint(x: 1680, y: -150)
        XCTAssertEqual(InspectSpace.global(CGPoint(x: 10, y: 20), origin: origin), CGPoint(x: 1690, y: -130))
        XCTAssertEqual(InspectSpace.local(CGRect(x: 1690, y: -130, width: 5, height: 5), origin: origin),
                       CGRect(x: 10, y: 20, width: 5, height: 5))
    }

    // MARK: Ranking

    func testRankingDropsTheTextInsideAControlAndKeepsItsWords() {
        let shape = MarkShape(points: loop(center: CGPoint(x: 200, y: 300), rx: 100, ry: 35), closed: true)
        let unlabeledButton = RankItem(info: UIElementInfo(role: "AXButton", frame: CGRect(x: 120, y: 280, width: 160, height: 40)),
                                       kind: .control, key: 0)
        let text = RankItem(info: UIElementInfo(role: "AXStaticText", value: "Start free trial",
                                                frame: CGRect(x: 121, y: 281, width: 158, height: 38)), kind: .text, key: 1)
        let ranked = Ranking.rank([text, unlabeledButton], shape: shape)
        XCTAssertEqual(ranked.map(\.key), [0])
        XCTAssertEqual(ranked.first?.info.label, "Start free trial")
    }

    func testMostSpecificPrefersTheLinkAroundItsText() {
        let text = RankItem(info: UIElementInfo(role: "AXStaticText", value: "Pricing", frame: CGRect(x: 10, y: 10, width: 50, height: 20)), kind: .text, key: 0)
        let link = RankItem(info: UIElementInfo(role: "AXLink", label: "Pricing", frame: CGRect(x: 10, y: 10, width: 50, height: 20)), kind: .control, key: 1)
        let nav = RankItem(info: UIElementInfo(role: "AXGroup", domID: "nav", frame: CGRect(x: 0, y: 0, width: 800, height: 40)), kind: .container, key: 2)
        XCTAssertEqual(Ranking.mostSpecific([text, link, nav])?.key, 1)
        XCTAssertEqual(Ranking.mostSpecific([nav])?.key, 2)
        XCTAssertNil(Ranking.mostSpecific([]))
    }
}
