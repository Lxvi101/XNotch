import CoreGraphics
import ImageIO
import LassoCore
import XCTest
@testable import LassoOutput

final class ComposerTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("lasso-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func pixelSize(of url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return CGSize(width: w, height: h)
    }

    // MARK: Brief

    func testBriefFormat() {
        let shot = Fixtures.shot(Fixtures.solid(width: 1600, height: 1000), scale: 2)
        var first = Fixtures.mark(1, Fixtures.loop(around: CGRect(x: 600, y: 60, width: 150, height: 40)), note: "Make this\nbigger.")
        first.target = MarkTarget(appName: "Safari", windowTitle: "Pricing · Acme", pageURL: "https://acme.com/pricing",
                                  elements: [UIElementInfo(role: "AXButton", roleDescription: "button", label: "Start free trial",
                                                           domID: "cta-trial", domClasses: ["btn", "btn-primary"], frame: .zero)])
        var second = Fixtures.mark(2, Fixtures.line(from: CGPoint(x: 40, y: 400), to: CGPoint(x: 300, y: 402)), note: "")
        second.target = MarkTarget(appName: "Safari", pageURL: "https://acme.com/pricing")
        let capture = LassoCapture(shots: [shot], marks: [first, second], generalNote: "  On the pricing page. ")
        let brief = LassoComposer.prompt(for: capture, imagePaths: ["/tmp/a.png"], includeAppContext: true)

        let layout = ComposerLayout(capture: capture, shot: shot)
        func box(_ n: Int) -> String {
            let b = layout.marks[n - 1].box
            return "x \(Int(b.minX.rounded(.down)))–\(Int(b.maxX.rounded(.up))), y \(Int(b.minY.rounded(.down)))–\(Int(b.maxY.rounded(.up)))"
        }
        let expected = """
        Screenshot of Safari, "Pricing · Acme", with 2 marked areas. The numbers in the image match this list.
        Page: https://acme.com/pricing

        Context: On the pricing page.

        1. Make this bigger. (top right, \(box(1)) in the image)
           On: button "Start free trial" (#cta-trial, .btn .btn-primary)
        2. (marked, no note; bottom left, \(box(2)) in the image)

        [Image 1] /tmp/a.png
        """
        XCTAssertEqual(brief, expected)
    }

    func testBriefWithoutAppContextOrMarks() {
        let shot = Fixtures.shot(Fixtures.solid(width: 800, height: 500), scale: 1, app: "Safari", title: "Docs")
        let capture = LassoCapture(shots: [shot], marks: [], generalNote: "Make the whole page darker.")
        XCTAssertEqual(LassoComposer.prompt(for: capture, imagePaths: ["/p.png"], includeAppContext: true),
                       "Screenshot of Safari, \"Docs\".\n\nMake the whole page darker.\n\n[Image 1] /p.png")
        XCTAssertEqual(LassoComposer.prompt(for: capture, imagePaths: [], includeAppContext: false),
                       "Screenshot.\n\nMake the whole page darker.")
    }

    func testBriefNamesAppsPerMarkWhenTheyDiffer() {
        let shot = Fixtures.shot(Fixtures.desktop(scale: 1), scale: 1, windows: [Fixtures.browserWindow, Fixtures.editorWindow])
        let marks = [
            Fixtures.mark(1, Fixtures.loop(around: CGRect(x: 200, y: 300, width: 200, height: 60)), note: "Gone."),
            Fixtures.mark(2, Fixtures.loop(around: CGRect(x: 1180, y: 700, width: 200, height: 60)), note: "Here too.")
        ]
        let brief = LassoComposer.prompt(for: LassoCapture(shots: [shot], marks: marks, generalNote: ""), imagePaths: [], includeAppContext: true)
        XCTAssertTrue(brief.hasPrefix("Screenshot of Safari and Xcode with 2 marked areas."), brief)
        XCTAssertTrue(brief.contains("   On: Safari, \"Pricing · Acme\""), brief)
        XCTAssertTrue(brief.contains("   On: Xcode, \"LassoController.swift\""), brief)
        let hidden = LassoComposer.prompt(for: LassoCapture(shots: [shot], marks: marks, generalNote: ""), imagePaths: [], includeAppContext: false)
        XCTAssertFalse(hidden.contains("Safari"), hidden)
    }

    func testElementDescriptions() {
        let link = UIElementInfo(role: "AXLink", label: "Docs", url: "https://acme.com/docs", frame: .zero)
        XCTAssertEqual(Brief.describe(link, detailed: true), "link \"Docs\" → https://acme.com/docs")
        let field = UIElementInfo(role: "AXTextField", value: "hello@acme.com", domClasses: ["a", "b", "c", "d", "e"], frame: .zero)
        XCTAssertEqual(Brief.describe(field, detailed: true), "text field \"hello@acme.com\" (.a .b .c .d)")
        XCTAssertEqual(Brief.roleWord("AXDisclosureTriangle"), "disclosure triangle")
    }

    func testRegionWords() {
        let area = CGRect(x: 0, y: 100, width: 900, height: 600)
        XCTAssertEqual(Brief.region(of: CGRect(x: 10, y: 110, width: 50, height: 20), in: area), "top left")
        XCTAssertEqual(Brief.region(of: CGRect(x: 420, y: 380, width: 60, height: 40), in: area), "center")
        XCTAssertEqual(Brief.region(of: CGRect(x: 800, y: 600, width: 50, height: 50), in: area), "bottom right")
        XCTAssertEqual(Brief.region(of: CGRect(x: 0, y: 120, width: 880, height: 40), in: area), "top, full width")
        XCTAssertEqual(Brief.region(of: CGRect(x: 0, y: 100, width: 900, height: 600), in: area), "most of the image")
    }

    // MARK: Placement

    func testCalloutsNeverCoverMarksBadgesOrEachOther() {
        var rng = SeededRandom(seed: 99)
        for round in 0..<40 {
            let area = CGRect(x: 0, y: 0, width: 1600, height: 1000).insetBy(dx: 8, dy: 8)
            let u: CGFloat = 1 + rng.next()
            let count = 1 + Int(rng.next() * 6)
            let inputs: [CalloutPlacer.Input] = (0..<count).map { _ in
                let box = CGRect(x: rng.next() * 1400, y: rng.next() * 850, width: 30 + rng.next() * 300, height: 20 + rng.next() * 200)
                let badge = CGPoint(x: max(15, box.minX - 5), y: max(15, box.minY - 5))
                let size = rng.next() < 0.15 ? nil : CGSize(width: 120 + rng.next() * 300, height: 40 + rng.next() * 80)
                let path = [box.origin, CGPoint(x: box.maxX, y: box.minY), CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.minX, y: box.maxY)]
                return CalloutPlacer.Input(box: box, badge: badge, badgeRadius: 13 * u, path: path, cardSize: size)
            }
            let placed = CalloutPlacer.place(inputs, in: area, unit: u)
            let (marks, badges) = CalloutPlacer.obstacles(for: inputs, unit: u)
            let rects = placed.compactMap { $0?.rect }
            for (i, placement) in placed.enumerated() {
                guard let rect = placement?.rect else { continue }
                XCTAssertNotNil(inputs[i].cardSize)
                XCTAssertTrue(CalloutPlacer.contains(area, rect), "round \(round): outside")
                for m in marks { XCTAssertFalse(m.intersects(rect), "round \(round): covers a mark") }
                for b in badges { XCTAssertFalse(b.intersects(rect), "round \(round): covers a badge") }
                for other in rects where other != rect { XCTAssertFalse(other.intersects(rect), "round \(round): cards overlap") }
            }
        }
    }

    func testCrowdedNotesFallBackToLegend() {
        let shot = Fixtures.shot(Fixtures.solid(width: 600, height: 300), scale: 1)
        let marks = (1...4).map { n in
            Fixtures.mark(n, Fixtures.loop(around: CGRect(x: CGFloat(n - 1) * 150 + 5, y: 20, width: 140, height: 260), seed: UInt64(n)),
                          note: "Note number \(n) is here and is fairly long so it needs room.")
        }
        let layout = ComposerLayout(capture: LassoCapture(shots: [shot], marks: marks, generalNote: ""), shot: shot)
        XCTAssertFalse(layout.legend.isEmpty)
        XCTAssertEqual(layout.legend.count, layout.marks.filter(\.inLegend).count)
        XCTAssertGreaterThan(layout.canvas.height, 300)
        for mark in layout.marks { XCTAssertTrue(mark.callout != nil || mark.inLegend) }
    }

    func testOvershootIsTrimmed() {
        let loop = Fixtures.loop(around: CGRect(x: 0, y: 0, width: 200, height: 100), overshoot: 0.25)
        let trimmed = ComposerLayout.trimmingOvershoot(loop)
        XCTAssertLessThan(trimmed.count, loop.count)
        XCTAssertLessThan(LassoGeometry.distance(trimmed.last!, trimmed.first!), LassoGeometry.distance(loop.last!, loop.first!))
    }

    // MARK: Crop

    func testCropsToTheWindowUnderTheMarks() {
        let shot = Fixtures.shot(Fixtures.solid(width: 1512, height: 982), scale: 1, windows: [Fixtures.browserWindow, Fixtures.editorWindow])
        let mark = Fixtures.mark(1, Fixtures.loop(around: CGRect(x: 300, y: 300, width: 200, height: 80)), note: "")
        let crop = CropPlanner.crop(for: [mark], in: shot)
        XCTAssertEqual(crop, Fixtures.browserWindow.frame.insetBy(dx: -CropPlanner.margin, dy: -CropPlanner.margin))
    }

    func testCropSpansEveryWindowWithInk() {
        let shot = Fixtures.shot(Fixtures.solid(width: 1512, height: 982), scale: 1, windows: [Fixtures.browserWindow, Fixtures.editorWindow])
        let marks = [Fixtures.mark(1, Fixtures.loop(around: CGRect(x: 300, y: 300, width: 200, height: 80)), note: ""),
                     Fixtures.mark(2, Fixtures.loop(around: CGRect(x: 1200, y: 760, width: 200, height: 80)), note: "")]
        let crop = CropPlanner.crop(for: marks, in: shot)
        XCTAssertTrue(crop.contains(Fixtures.browserWindow.frame))
        XCTAssertTrue(crop.contains(Fixtures.editorWindow.frame.intersection(CGRect(x: 0, y: 0, width: 1512, height: 982))))
    }

    func testDesktopMarkGetsAMinimumBoxInsideTheDisplay() {
        let shot = Fixtures.shot(Fixtures.solid(width: 1512, height: 982), scale: 1, windows: [Fixtures.browserWindow])
        let mark = Fixtures.mark(1, Fixtures.loop(around: CGRect(x: 1380, y: 860, width: 100, height: 80)), note: "")
        let crop = CropPlanner.crop(for: [mark], in: shot)
        XCTAssertGreaterThanOrEqual(crop.width, CropPlanner.minimumBox.width)
        XCTAssertGreaterThanOrEqual(crop.height, CropPlanner.minimumBox.height)
        XCTAssertTrue(CGRect(x: 0, y: 0, width: 1512, height: 982).contains(crop))
        XCTAssertTrue(crop.contains(mark.stroke.bounds))
    }

    func testMarksAcrossTheScreenUseTheWholeDisplay() {
        let shot = Fixtures.shot(Fixtures.solid(width: 1512, height: 982), scale: 1, windows: [])
        let marks = [Fixtures.mark(1, Fixtures.loop(around: CGRect(x: 20, y: 20, width: 100, height: 80)), note: ""),
                     Fixtures.mark(2, Fixtures.loop(around: CGRect(x: 1380, y: 860, width: 100, height: 80)), note: "")]
        XCTAssertEqual(CropPlanner.crop(for: marks, in: shot), CGRect(x: 0, y: 0, width: 1512, height: 982))
    }

    // MARK: Export

    func testExportWritesPNGsWithExpectedSizes() throws {
        let shot = Fixtures.shot(Fixtures.solid(width: 1600, height: 1000), scale: 2)
        let mark = Fixtures.mark(1, Fixtures.loop(around: CGRect(x: 100, y: 100, width: 200, height: 100)), note: "Short note.")
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let capture = LassoCapture(shots: [shot], marks: [mark], generalNote: "", date: date)

        let export = try LassoComposer.export(capture, to: folder, includeAppContext: true)
        XCTAssertEqual(export.imageURLs.count, 1)
        XCTAssertEqual(export.imageURLs[0].lastPathComponent, LassoComposer.baseName(for: date) + ".png")
        XCTAssertEqual(pixelSize(of: export.imageURLs[0]), CGSize(width: 1600, height: 1000))
        XCTAssertTrue(export.prompt.contains("[Image 1] \(export.imageURLs[0].path)"))

        // Same second again: a new name, the first file untouched.
        let again = try LassoComposer.export(capture, to: folder, includeAppContext: true)
        XCTAssertEqual(again.imageURLs[0].lastPathComponent, LassoComposer.baseName(for: date) + "-2.png")
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(files.filter { $0.hasSuffix(".png") }.count, 2)
        XCTAssertTrue(files.allSatisfy { !$0.hasSuffix(".tmp") })
    }

    func testExportCapsTheLongSide() throws {
        let shot = Fixtures.shot(Fixtures.solid(width: 5120, height: 2880), scale: 2)
        let mark = Fixtures.mark(1, Fixtures.loop(around: CGRect(x: 100, y: 100, width: 2300, height: 1200)), note: "")
        let export = try LassoComposer.export(LassoCapture(shots: [shot], marks: [mark], generalNote: ""), to: folder, includeAppContext: true)
        XCTAssertEqual(pixelSize(of: export.imageURLs[0]), CGSize(width: 2880, height: 1620))
    }

    func testExportCropsAndBriefUsesCroppedPixels() throws {
        let shot = Fixtures.shot(Fixtures.solid(width: 3024, height: 1964), scale: 2, windows: [Fixtures.browserWindow])
        let mark = Fixtures.mark(1, Fixtures.loop(around: CGRect(x: 300, y: 300, width: 200, height: 80)), note: "")
        let export = try LassoComposer.export(LassoCapture(shots: [shot], marks: [mark], generalNote: ""), to: folder, includeAppContext: true)
        let frame = Fixtures.browserWindow.frame.insetBy(dx: -CropPlanner.margin, dy: -CropPlanner.margin)
        let size = try XCTUnwrap(pixelSize(of: export.imageURLs[0]))
        XCTAssertEqual(size.width, (frame.width * 2).rounded(), accuracy: 2)
        XCTAssertEqual(size.height, (frame.height * 2).rounded(), accuracy: 2)
        // The loop starts at x 300 pt on the display: (300 - 44) × 2 ≈ 512 px in the cropped image.
        let match = export.prompt.range(of: #"x (\d+)–"#, options: .regularExpression)
        let x0 = Int(export.prompt[try XCTUnwrap(match)].dropFirst(2).dropLast()) ?? 0
        XCTAssertEqual(Double(x0), Double((300 - frame.minX) * 2), accuracy: 12)
    }

    func testExportOnePerMarkedDisplay() throws {
        let a = Fixtures.shot(Fixtures.solid(width: 800, height: 500), scale: 1, display: 1)
        let b = Fixtures.shot(Fixtures.solid(width: 640, height: 400, gray: 0.3), scale: 1, display: 2)
        let marks = [Fixtures.mark(1, Fixtures.loop(around: CGRect(x: 50, y: 50, width: 100, height: 60)), note: "One.", display: 1),
                     Fixtures.mark(2, Fixtures.loop(around: CGRect(x: 50, y: 50, width: 100, height: 60)), note: "Two.", display: 2)]
        let export = try LassoComposer.export(LassoCapture(shots: [a, b], marks: marks, generalNote: ""), to: folder, includeAppContext: false)
        XCTAssertEqual(export.imageURLs.count, 2)
        XCTAssertTrue(export.imageURLs[1].lastPathComponent.hasSuffix("-2.png"))
        XCTAssertTrue(export.prompt.contains("(marked") == false)
        XCTAssertTrue(export.prompt.contains("[Image 2] top left"), export.prompt)
        XCTAssertTrue(export.prompt.contains("[Image 2] \(export.imageURLs[1].path)"))
    }

    func testRenderPerformance() {
        let shot = Fixtures.shot(Fixtures.website(), scale: 2)
        let marks = [Fixtures.mark(1, Fixtures.loop(around: CGRect(x: 600, y: 716, width: 300, height: 60)), note: "Bigger."),
                     Fixtures.mark(2, Fixtures.loop(around: CGRect(x: 1286, y: 104, width: 200, height: 52)), note: "Too similar.")]
        let capture = LassoCapture(shots: [shot], marks: marks, generalNote: "Pricing page.")
        measure { _ = LassoComposer.render(capture, shot: shot) }
    }
}
