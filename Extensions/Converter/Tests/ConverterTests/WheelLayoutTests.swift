import XCTest
@testable import Converter

final class WheelLayoutTests: XCTestCase {
    func testDefaultLayoutIsTheCatalog() {
        let offer = Catalog.offer(for: .image, sourceExtensions: [])
        XCTAssertEqual(offer.formats, Catalog.formats(for: .image))
        XCTAssertEqual(offer.tools, Catalog.tools(for: .image).map(Action.tool))
    }

    func testOrderAndHiddenSlices() {
        var layout = WheelLayout()
        layout.formats.order = ["png", "jpg"]
        layout.formats.hidden = ["tiff", "gif"]
        layout.tools.order = ["copyText"]
        layout.tools.hidden = ["halfSize"]
        let offer = Catalog.offer(for: .image, sourceExtensions: [], layout: layout)
        XCTAssertEqual(offer.formats.map(\.id), ["png", "jpg", "heic", "webp", "pdf", "avif"])
        XCTAssertEqual(offer.tools.map(\.ringID), ["copyText", "removeBackground", "compress", "stripMetadata"])
    }

    func testScriptsJoinTheOuterRingOfTheirKinds() {
        let script = CustomScript(name: "Upload", symbol: "icloud.and.arrow.up", kinds: [.image, .video], source: "true")
        let image = Catalog.offer(for: .image, sourceExtensions: [], scripts: [script])
        XCTAssertEqual(image.tools.last, .script(script))
        XCTAssertFalse(Catalog.offer(for: .audio, sourceExtensions: [], scripts: [script]).tools.contains(.script(script)))
        var layout = WheelLayout()
        layout.tools.order = [script.ringID]
        XCTAssertEqual(Catalog.offer(for: .image, sourceExtensions: [], layout: layout, scripts: [script]).tools.first,
                       .script(script))
    }

    func testRingsAreCapped() {
        let scripts = (0..<20).map { CustomScript(name: "S\($0)", symbol: "terminal", kinds: [.audio], source: "true") }
        XCTAssertEqual(Catalog.offer(for: .audio, sourceExtensions: [], scripts: scripts).tools.count, Catalog.maxTools)
    }

    func testUnknownSymbolFallsBack() {
        XCTAssertEqual(CustomScript(name: "", symbol: "not.a.symbol.xyz", kinds: [.image], source: "").displaySymbol,
                       CustomScript.fallbackSymbol)
    }

    func testOnlyToolsSitWhereTheFormatsWould() {
        let geometry = WheelGeometry(formatCount: 0, toolCount: 3)
        XCTAssertEqual(geometry.toolRing, geometry.formatRing)
        let middle = (geometry.formatRing.lowerBound + geometry.formatRing.upperBound) / 2
        XCTAssertEqual(geometry.hit(CGPoint(x: 0, y: -middle)), .tool(0))
    }

    @MainActor
    func testPreferencesKeepLayoutsAndScripts() {
        let defaults = UserDefaults(suiteName: "converter-layout-\(UUID().uuidString)")!
        let preferences = ConverterPreferences(defaults: defaults)
        var layout = WheelLayout()
        layout.formats.hidden = ["jpg"]
        preferences.setLayout(layout, for: .image)
        preferences.scripts = [CustomScript(name: "Hi", symbol: "star", kinds: [.pdf], source: "echo hi", run: .allFiles, result: .clipboard)]
        let reloaded = ConverterPreferences(defaults: defaults)
        XCTAssertEqual(reloaded.layout(for: .image), layout)
        XCTAssertEqual(reloaded.scripts, preferences.scripts)
        // Back to the default, nothing's stored for the kind.
        reloaded.setLayout(WheelLayout(), for: .image)
        XCTAssertNil(reloaded.layouts[.image])
    }
}
