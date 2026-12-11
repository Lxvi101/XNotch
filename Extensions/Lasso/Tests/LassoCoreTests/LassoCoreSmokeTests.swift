import CoreGraphics
import XCTest
@testable import LassoCore

final class GeometryTests: XCTestCase {
    func testCircleIsClosedLoop() {
        let circle = (0...64).map { i -> CGPoint in
            let a = Double(i) / 64 * 2 * .pi
            return CGPoint(x: 200 + cos(a) * 80, y: 200 + sin(a) * 60)
        }
        XCTAssertTrue(LassoGeometry.isClosedLoop(circle))
        let smooth = LassoGeometry.smooth(circle, closed: true)
        XCTAssertGreaterThan(smooth.count, circle.count)
        XCTAssertTrue(LassoGeometry.contains(smooth, CGPoint(x: 200, y: 200)))
        let c = LassoGeometry.centroid(of: smooth)
        XCTAssertEqual(c.x, 200, accuracy: 2)
        XCTAssertEqual(c.y, 200, accuracy: 2)
    }

    func testLineIsOpen() {
        let line = (0...40).map { CGPoint(x: Double($0) * 10, y: 100) }
        XCTAssertFalse(LassoGeometry.isClosedLoop(line))
    }
}

final class OvershootTests: XCTestCase {
    /// A loop that runs a quarter turn past its start must not close with a spike
    /// back to the first point.
    func testOvershootIsTrimmed() {
        let loop = (0...80).map { i -> CGPoint in
            let a = Double(i) / 64 * 2 * .pi
            return CGPoint(x: 200 + cos(a) * 80, y: 200 + sin(a) * 80)
        }
        let trimmed = LassoGeometry.trimmingOvershoot(loop)
        XCTAssertLessThanOrEqual(trimmed.count, 66)
        XCTAssertLessThan(LassoGeometry.distance(trimmed.last!, loop[0]), 10)
    }
}
