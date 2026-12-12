import CoreGraphics
import Metal
import XCTest
@testable import MCPHub

final class OverlayTests: XCTestCase {
    func testEntryTimingOnCommonDisplays() {
        let sizes = [CGSize(width: 1512, height: 982), CGSize(width: 1680, height: 1050),
                     CGSize(width: 3440, height: 1440), CGSize(width: 1080, height: 1920)]
        for size in sizes {
            let burst = Entry.burst(size)
            let edge = min(size.width / 2, size.height) / hypot(size.width / 2, size.height)
            XCTAssertEqual(Entry.front(burst), edge, accuracy: 0.001, "glow arrives with the wave on \(size)")
            XCTAssertLessThan(burst, Entry.wave)
            XCTAssertGreaterThan(Entry.fade(size), Entry.wave)
            XCTAssert((2.5...4).contains(Entry.end(size)), "\(Entry.end(size)) s on \(size)")
        }
    }

    func testWaveShaderCompiles() throws {
        guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        XCTAssertNotNil(WaveRenderer(device: gpu, image: nil, dark: 0.5, pixelFormat: .bgra8Unorm))
    }

    func testPaletteGainsChromaOverDarkDesktops() {
        XCTAssertEqual(Rim.darkness(0.1), 1)
        XCTAssertEqual(Rim.darkness(0.9), 0)
        let chroma = { (c: SIMD3<Float>) in c.max() - c.min() }
        XCTAssertGreaterThan(chroma(Rim.palette(dark: 1).anchors[1]), chroma(Rim.palette(dark: 0).anchors[1]))
        XCTAssertGreaterThan(chroma(Rim.palette(dark: 0).anchors[1]), chroma(Rim.sky))
    }
}
