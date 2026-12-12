import XCTest
@testable import XNotch

final class NotchGeometryTests: XCTestCase {
    func testCanvasContainsEverySurface() {
        for notch in [CGSize(width: 200, height: 24), CGSize(width: 226, height: 38),
                      CGSize(width: 360, height: 44)] {
            let resting = [NotchMetrics.closed(notch), NotchMetrics.wings(notch),
                           NotchMetrics.headphonesWings(notch), NotchMetrics.alertWings(notch),
                           NotchMetrics.mediaWings(notch), NotchMetrics.eyes(notch),
                           NotchMetrics.message(notch, text: "Hi"),
                           NotchMetrics.message(notch, text: String(repeating: "Long message ", count: 15))]
            let size = NotchMetrics.canvasSize(notch: notch, tallestPage: 0)
            for surface in resting {
                assertFits(surface, in: size)
                for count in [1, 4, 12, 18, 30] {
                    for icons in [true, false] {
                        let grid = DestinationGrid(count: count, resting: surface, iconOnly: icons)
                        assertFits(grid.geometry, in: size)
                        if count == 12 { XCTAssertEqual(grid.frames.count, 12) }
                        for frame in grid.frames {
                            XCTAssertLessThanOrEqual(frame.maxY, grid.geometry.height)
                            XCTAssertLessThanOrEqual(max(abs(frame.minX), abs(frame.maxX)), grid.geometry.width / 2)
                        }
                    }
                }
            }
            assertFits(NotchMetrics.shelf, in: size)
            assertFits(NotchMetrics.media(notch), in: size)
            for faces in 0...DropZoneLayout.maxFaces {
                assertFits(DropZoneLayout.geometry(faces: faces), in: size)
            }

            for available in [CGFloat(320), 768, 2160] {
                let cap = NotchMetrics.pageLimit(notch: notch, availableHeight: available)
                XCTAssertGreaterThan(cap, 0)
                if available >= 768 { XCTAssertGreaterThanOrEqual(cap, 300) }
                for height in stride(from: CGFloat(0), through: cap, by: 1) {
                    let page = NotchMetrics.extensionPage(contentHeight: height, notch: notch)
                    XCTAssertLessThan(page.height, available)
                    assertFits(page, in: NotchMetrics.canvasSize(notch: notch, tallestPage: height))
                }
            }
        }
    }

    private func assertFits(_ shell: NotchShellGeometry, in size: CGSize,
                            file: StaticString = #filePath, line: UInt = #line) {
        let rect = CGRect(x: (size.width - shell.outerWidth) / 2, y: 0,
                          width: shell.outerWidth, height: shell.height)
        XCTAssertTrue(CGRect(origin: .zero, size: size).contains(rect), file: file, line: line)
    }
}
