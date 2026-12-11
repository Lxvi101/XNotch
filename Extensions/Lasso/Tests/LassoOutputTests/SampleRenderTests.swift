import CoreGraphics
import Foundation
import LassoCore
import XCTest
@testable import LassoOutput

/// Writes sample exports to /tmp/lasso-export for looking at by eye.
/// Runs only with LASSO_EXPORT_SAMPLES=1, so normal test runs stay quick.
final class SampleRenderTests: XCTestCase {
    private let folder = URL(fileURLWithPath: "/tmp/lasso-export", isDirectory: true)

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LASSO_EXPORT_SAMPLES"] == "1", "set LASSO_EXPORT_SAMPLES=1")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func write(_ name: String, _ capture: LassoCapture, appContext: Bool = true) throws {
        let sub = folder.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.removeItem(at: sub)
        let start = CFAbsoluteTimeGetCurrent()
        let export = try LassoComposer.export(capture, to: sub, includeAppContext: appContext)
        let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        try export.prompt.write(to: sub.appendingPathComponent("brief.txt"), atomically: true, encoding: .utf8)
        print("SAMPLE \(name): \(export.imageURLs.map(\.path)) \(export.images.map { "\($0.width)x\($0.height)" }) \(ms) ms\n\(export.prompt)\n")
    }

    /// White website, three marks, general note.
    func testWebsite() throws {
        let image = Fixtures.website()
        let shot = Fixtures.shot(image, scale: 2)
        let marks = [
            Fixtures.mark(1, Fixtures.loop(around: CGRect(x: 600, y: 716, width: 300, height: 60), seed: 3),
                          note: "Make this button bigger and use our brand blue."),
            Fixtures.mark(2, Fixtures.line(from: CGPoint(x: 430, y: 266), to: CGPoint(x: 1080, y: 268)),
                          note: "The headline is too generic. Try “Pricing that grows with you” and make it a bit smaller so it fits on one line on phones."),
            Fixtures.mark(3, Fixtures.loop(around: CGRect(x: 1286, y: 104, width: 200, height: 52), seed: 5),
                          note: "Sign in and Sign up look too similar.")
        ]
        var targeted = marks
        let page = "https://acme.com/pricing"
        targeted[0].target = MarkTarget(appName: "Safari", bundleID: "com.apple.Safari", windowTitle: "Pricing · Acme", pageURL: page,
                                        elements: [UIElementInfo(role: "AXButton", roleDescription: "button", label: "Get started",
                                                                 domID: "cta-team", domClasses: ["btn", "btn-primary", "btn-lg"],
                                                                 frame: CGRect(x: 608, y: 724, width: 276, height: 44))])
        targeted[1].target = MarkTarget(appName: "Safari", windowTitle: "Pricing · Acme", pageURL: page,
                                        elements: [UIElementInfo(role: "AXHeading", roleDescription: "heading",
                                                                 label: "Simple pricing for every team", domClasses: ["hero-title"],
                                                                 frame: CGRect(x: 424, y: 210, width: 664, height: 56))])
        targeted[2].target = MarkTarget(appName: "Safari", windowTitle: "Pricing · Acme", pageURL: page,
                                        elements: [UIElementInfo(role: "AXLink", roleDescription: "link", label: "Sign in",
                                                                 url: "https://acme.com/login", frame: .zero),
                                                   UIElementInfo(role: "AXButton", roleDescription: "button", label: "Sign up", frame: .zero)])
        try write("website", LassoCapture(shots: [shot], marks: targeted, generalNote: "On the pricing page, before the launch."))
    }

    /// Dark app, four marks: one without a note, one at the bottom-left edge.
    func testDarkApp() throws {
        let image = Fixtures.darkApp()
        let shot = Fixtures.shot(image, scale: 2, app: "Xcode", title: "LassoController.swift")
        let marks = [
            Fixtures.mark(1, Fixtures.loop(around: CGRect(x: 300, y: 252, width: 300, height: 40), seed: 8),
                          note: "Rename this to beginSession()."),
            Fixtures.mark(2, Fixtures.loop(around: CGRect(x: 300, y: 494, width: 520, height: 70), seed: 9), note: ""),
            Fixtures.mark(3, Fixtures.loop(around: CGRect(x: 4, y: 862, width: 280, height: 34), seed: 10),
                          note: "Show the branch name in bold here, and hide the Swift version unless there's an error."),
            Fixtures.mark(4, Fixtures.line(from: CGPoint(x: 280, y: 700), to: CGPoint(x: 600, y: 702), seed: 11),
                          note: "Build output should be grouped by target, with timings.")
        ]
        try write("dark-app", LassoCapture(shots: [shot], marks: marks, generalNote: ""))
    }

    /// One mark with a note too long for a card: it goes to the legend.
    func testLongNoteLegend() throws {
        let image = Fixtures.website()
        let shot = Fixtures.shot(image, scale: 2)
        let long = "This whole section needs work. The three cards should line up with the headline above, the prices should "
            + "use tabular numbers so they align, the feature lists need real features instead of placeholders, and the "
            + "Enterprise card should say Contact us rather than Custom. Also make the highlighted card stand out more, "
            + "maybe with a soft shadow and a Most popular tag on top. Keep the buttons the same height across all three cards."
        let marks = [
            Fixtures.mark(1, Fixtures.loop(around: CGRect(x: 200, y: 345, width: 1110, height: 470), seed: 12), note: long),
            Fixtures.mark(2, Fixtures.loop(around: CGRect(x: 1370, y: 58, width: 110, height: 30), seed: 13), note: "Remove the cookie banner.")
        ]
        try write("long-note", LassoCapture(shots: [shot], marks: marks, generalNote: "Feedback from the design review."))
    }

    /// Crowded marks close together on a 1× display.
    func testCrowded() throws {
        let image = Fixtures.darkApp(scale: 1)
        let shot = Fixtures.shot(image, scale: 1, app: "Xcode", title: nil)
        let marks = [
            Fixtures.mark(1, Fixtures.loop(around: CGRect(x: 10, y: 50, width: 200, height: 34), seed: 20), note: "Too much padding."),
            Fixtures.mark(2, Fixtures.loop(around: CGRect(x: 10, y: 100, width: 200, height: 34), seed: 21), note: "Wrong icon."),
            Fixtures.mark(3, Fixtures.loop(around: CGRect(x: 10, y: 150, width: 200, height: 34), seed: 22), note: "Should be collapsed by default."),
            Fixtures.mark(4, Fixtures.loop(around: CGRect(x: 1250, y: 4, width: 180, height: 30), seed: 23), note: "Missing window controls on this side.")
        ]
        try write("crowded", LassoCapture(shots: [shot], marks: marks, generalNote: "Sidebar polish."))
    }

    /// A 5K display: downscaled to 2880 wide.
    func testFiveK() throws {
        let image = Fixtures.website(scale: 2 * 5120 / 3024)
        let shot = Fixtures.shot(image, scale: CGFloat(image.width) / 1512)
        let marks = [
            Fixtures.mark(1, Fixtures.loop(around: CGRect(x: 216, y: 360, width: 340, height: 440), seed: 30), note: "Drop this plan."),
        ]
        try write("five-k", LassoCapture(shots: [shot], marks: marks, generalNote: ""))
    }

    /// Marks inside the front browser window: the export is that window plus a margin.
    func testDesktopWindowCrop() throws {
        let shot = Fixtures.shot(Fixtures.desktop(), scale: 2, app: "Safari", title: "Pricing · Acme",
                                 windows: [Fixtures.browserWindow, Fixtures.editorWindow])
        let marks = [
            Fixtures.mark(1, Fixtures.loop(around: CGRect(x: 470, y: 548, width: 220, height: 50), seed: 40),
                          note: "Make the highlighted plan's button stand out more."),
            Fixtures.mark(2, Fixtures.line(from: CGPoint(x: 360, y: 252), to: CGPoint(x: 820, y: 253), seed: 41),
                          note: "Shorter headline.")
        ]
        try write("desktop-window", LassoCapture(shots: [shot], marks: marks, generalNote: ""))
    }

    /// Marks on two windows: the export spans both.
    func testDesktopTwoWindows() throws {
        let shot = Fixtures.shot(Fixtures.desktop(), scale: 2, app: "Safari", title: "Pricing · Acme",
                                 windows: [Fixtures.browserWindow, Fixtures.editorWindow])
        let marks = [
            Fixtures.mark(1, Fixtures.loop(around: CGRect(x: 200, y: 300, width: 200, height: 60), seed: 42), note: "This plan is gone now."),
            Fixtures.mark(2, Fixtures.loop(around: CGRect(x: 1180, y: 500, width: 250, height: 60), seed: 43),
                          note: "Remove it from the code too.")
        ]
        try write("desktop-two-windows", LassoCapture(shots: [shot], marks: marks, generalNote: "Dropping the Starter plan."))
    }

    /// A mark on the bare desktop: a box of at least 720×450 pt around it.
    func testDesktopBox() throws {
        let shot = Fixtures.shot(Fixtures.desktop(), scale: 2, app: "Finder", title: nil,
                                 windows: [Fixtures.browserWindow, Fixtures.editorWindow])
        let marks = [
            Fixtures.mark(1, Fixtures.loop(around: CGRect(x: 1200, y: 120, width: 180, height: 120), seed: 44),
                          note: "Put a widget here.")
        ]
        try write("desktop-box", LassoCapture(shots: [shot], marks: marks, generalNote: ""))
    }
}
