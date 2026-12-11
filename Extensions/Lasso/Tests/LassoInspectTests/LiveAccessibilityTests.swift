import AppKit
import ApplicationServices
import XCTest
import LassoCore
@testable import LassoInspect

/// Inspects real accessibility trees: an AppKit window in this test process,
/// and a WebKit page hosted by a separate `osascript` process (WebKit only
/// answers Accessibility from another process). Skipped without the
/// Accessibility grant or a display.
final class LiveAccessibilityTests: XCTestCase {
    private var savedBudget: TimeInterval = 0.4

    override func setUpWithError() throws {
        try XCTSkipUnless(AXIsProcessTrusted(), "Accessibility isn't granted to this process")
        try XCTSkipIf(NSScreen.screens.isEmpty, "no display")
        savedBudget = ElementInspector.budget
        // The first request to a fresh tree is slow; real marks get 0.4 s.
        ElementInspector.budget = 2
    }

    override func tearDown() {
        ElementInspector.budget = savedBudget
    }

    private var mainHeight: CGFloat { NSScreen.screens[0].frame.height }

    /// AppKit screen rect → display-local points on the main display.
    private func local(_ r: NSRect) -> CGRect {
        CGRect(x: r.minX, y: mainHeight - r.maxY, width: r.width, height: r.height)
    }

    private func shot(windows: [ShotWindow]) -> DisplayShot {
        let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return DisplayShot(displayID: CGMainDisplayID(), frame: NSScreen.screens[0].frame, scale: 1,
                           image: context.makeImage()!, windows: windows)
    }

    /// Runs async inspector work while the main run loop keeps spinning, so
    /// this process can answer Accessibility requests about its own windows.
    private func waitFor<T>(_ work: @escaping () async -> T) -> T {
        let box = ResultBox<T>()
        let done = expectation(description: "inspected")
        Task.detached {
            box.value = await work()
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        return box.value!
    }

    func testNativeWindowInThisProcess() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        // AppKit only answers Accessibility once the app has finished launching.
        app.finishLaunching()
        let window = NSWindow(contentRect: NSRect(x: 220, y: 240, width: 440, height: 220), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.title = "Lasso Inspect Test"
        window.isReleasedWhenClosed = false
        let save = NSButton(title: "Save Plan", target: nil, action: nil)
        save.frame = NSRect(x: 20, y: 20, width: 140, height: 32)
        save.identifier = NSUserInterfaceItemIdentifier("save-plan")
        let label = NSTextField(labelWithString: "Monthly billing")
        label.frame = NSRect(x: 20, y: 150, width: 200, height: 22)
        let check = NSButton(checkboxWithTitle: "Remember me", target: nil, action: nil)
        check.frame = NSRect(x: 240, y: 24, width: 160, height: 22)
        for view in [save, label, check] { window.contentView!.addSubview(view) }
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        // Hit-testing needs the window to be on screen, a run loop pass away.
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))

        func frame(of view: NSView) -> CGRect { local(window.convertToScreen(view.convert(view.bounds, to: nil))) }
        let shot = shot(windows: [ShotWindow(windowID: UInt32(window.windowNumber), pid: getpid(), appName: "xctest",
                                             title: window.title, frame: local(window.frame))])

        let saveFrame = frame(of: save)
        let points = loop(center: CGPoint(x: saveFrame.midX, y: saveFrame.midY), rx: saveFrame.width * 0.7, ry: saveFrame.height)
        let target = try XCTUnwrap(waitFor { await ElementInspector.inspect(points: points, closed: true, in: shot) })
        let best = try XCTUnwrap(target.elements.first, "nothing found: \(target)")
        XCTAssertEqual(best.role, "AXButton")
        XCTAssertEqual(best.roleDescription, "button")
        XCTAssertEqual(best.label, "Save Plan")
        XCTAssertEqual(best.domID, "save-plan")
        XCTAssertEqual(best.path.first, "AXWindow")
        XCTAssertEqual(best.frame.midX, saveFrame.midX, accuracy: 4)
        XCTAssertEqual(best.frame.midY, saveFrame.midY, accuracy: 4)
        XCTAssertEqual(target.windowTitle, "Lasso Inspect Test")
        XCTAssertEqual(TargetText.lines(for: target).first, "button \"Save Plan\" (#save-plan) in xctest › Lasso Inspect Test")

        let labelFrame = frame(of: label)
        let text = try XCTUnwrap(waitFor { await ElementInspector.element(at: CGPoint(x: labelFrame.minX + 30, y: labelFrame.midY), in: shot) })
        XCTAssertEqual(text.role, "AXStaticText")
        XCTAssertEqual(text.value ?? text.label, "Monthly billing")

        let checkFrame = frame(of: check)
        let box = try XCTUnwrap(waitFor { await ElementInspector.element(at: CGPoint(x: checkFrame.minX + 8, y: checkFrame.midY), in: shot) })
        XCTAssertEqual(box.role, "AXCheckBox")
        XCTAssertEqual(box.roleDescription, "checkbox")
        XCTAssertEqual(box.label, "Remember me")
        XCTAssertNil(box.value, "a checkbox's 0/1 is not text")
    }

    func testWebPageInAnotherProcess() throws {
        let html = """
        <html><body style="margin:0;font:16px -apple-system">
        <nav id="topnav"><a id="nav-pricing" class="nav-link active" href="https://acme.com/pricing" style="position:absolute;left:20px;top:20px">Pricing</a></nav>
        <h1 style="position:absolute;left:20px;top:60px;margin:0;font-size:32px;line-height:40px;width:260px">Plans for teams</h1>
        <button id="cta-trial" class="btn btn-primary px-4" style="position:absolute;left:20px;top:140px;width:160px;height:40px">Start free trial</button>
        </body></html>
        """
        let host = try WebHost(html: html, baseURL: "https://acme.com/pricing?token=abc")
        addTeardownBlock { host.stop() }
        let web = host.webFrame
        let shot = shot(windows: [ShotWindow(windowID: 1, pid: host.pid, appName: "osascript", frame: local(host.windowFrame))])
        let page = local(web)
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: page.minX + x, y: page.minY + y) }

        // Wait for the page to load and WebKit to build its tree.
        var link: UIElementInfo?
        let start = Date()
        while Date().timeIntervalSince(start) < 8 {
            link = waitFor { await ElementInspector.element(at: at(32, 28), in: shot) }
            if link?.role == "AXLink" { break }
            Thread.sleep(forTimeInterval: 0.2)
        }
        let found = try XCTUnwrap(link, "the page never answered")
        XCTAssertEqual(found.role, "AXLink")
        XCTAssertEqual(found.label, "Pricing")
        XCTAssertEqual(found.domID, "nav-pricing")
        XCTAssertEqual(found.domClasses, ["nav-link", "active"])
        XCTAssertEqual(found.url, "https://acme.com/pricing")

        let around = loop(center: at(100, 160), rx: 110, ry: 34)
        let target = try XCTUnwrap(waitFor { await ElementInspector.inspect(points: around, closed: true, in: shot) })
        let button = try XCTUnwrap(target.elements.first, "nothing found: \(target)")
        XCTAssertEqual(button.role, "AXButton")
        XCTAssertEqual(button.label, "Start free trial")
        XCTAssertEqual(button.domID, "cta-trial")
        XCTAssertEqual(button.domClasses, ["btn", "btn-primary", "px-4"])
        XCTAssertEqual(button.frame.minX, page.minX + 20, accuracy: 2)
        XCTAssertEqual(button.frame.minY, page.minY + 140, accuracy: 2)
        XCTAssertTrue(button.path.contains("AXWebArea"))
        XCTAssertEqual(target.pageURL, "https://acme.com/pricing?token=%E2%80%A6")
        XCTAssertEqual(TargetText.lines(for: target).first,
                       "button \"Start free trial\" (#cta-trial, .btn .btn-primary) on https://acme.com/pricing?token=%E2%80%A6")
        XCTAssertEqual(Array(TargetText.searchHints(for: target).prefix(4)), ["\"Start free trial\"", "cta-trial", "btn", "btn-primary"])

        // Warm, with the real budget: well inside it.
        ElementInspector.budget = savedBudget
        let started = Date()
        let quick = waitFor { await ElementInspector.inspect(points: around, closed: true, in: shot) }
        XCTAssertLessThan(Date().timeIntervalSince(started), savedBudget + 0.2)
        XCTAssertEqual(quick?.elements.first?.label, "Start free trial")

        let underline = line(from: at(24, 104), to: at(270, 105))
        let headingTarget = try XCTUnwrap(waitFor { await ElementInspector.inspect(points: underline, closed: false, in: shot) })
        XCTAssertEqual(headingTarget.elements.first?.role, "AXHeading")
        XCTAssertEqual(headingTarget.elements.first?.label, "Plans for teams")
    }
}

final class ResultBox<T>: @unchecked Sendable {
    var value: T?
}

/// A WebKit page in its own process: `osascript` running a few lines of
/// JavaScript for Automation that open a window with a WKWebView.
final class WebHost {
    let process = Process()
    let pid: pid_t
    /// AppKit screen coordinates.
    let windowFrame: NSRect
    let webFrame: NSRect
    private let scriptURL: URL

    init(html: String, baseURL: String) throws {
        let literal = { (s: String) -> String in
            let data = try! JSONSerialization.data(withJSONObject: [s])
            return String(String(data: data, encoding: .utf8)!.dropFirst().dropLast())
        }
        let script = """
        ObjC.import('Cocoa'); ObjC.import('WebKit');
        var app = $.NSApplication.sharedApplication;
        app.setActivationPolicy($.NSApplicationActivationPolicyAccessory);
        var win = $.NSWindow.alloc.initWithContentRectStyleMaskBackingDefer($.NSMakeRect(160, 180, 600, 400), $.NSWindowStyleMaskTitled, $.NSBackingStoreBuffered, false);
        win.title = 'Lasso Inspect Web Test';
        var web = $.WKWebView.alloc.initWithFrameConfiguration(win.contentView.bounds, $.WKWebViewConfiguration.alloc.init);
        win.contentView.addSubview(web);
        web.loadHTMLStringBaseURL(\(literal(html)), $.NSURL.URLWithString(\(literal(baseURL))));
        win.orderFrontRegardless;
        var f = win.frame; var w = win.convertRectToScreen(web.frame);
        console.log('READY ' + [f.origin.x, f.origin.y, f.size.width, f.size.height, w.origin.x, w.origin.y, w.size.width, w.size.height].join(' '));
        app.run;
        """
        scriptURL = FileManager.default.temporaryDirectory.appendingPathComponent("lasso-inspect-\(UUID().uuidString).js")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-l", "JavaScript", scriptURL.path]
        let pipe = Pipe()
        process.standardError = pipe   // JXA's console.log writes to stderr
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        pid = process.processIdentifier

        var buffer = Data()
        let deadline = Date().addingTimeInterval(10)
        var numbers: [CGFloat] = []
        while Date() < deadline {
            let chunk = pipe.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            if let text = String(data: buffer, encoding: .utf8), let line = text.split(separator: "\n").first(where: { $0.hasPrefix("READY") }) {
                numbers = line.split(separator: " ").dropFirst().compactMap { Double($0) }.map { CGFloat($0) }
                break
            }
        }
        guard numbers.count == 8 else {
            process.terminate()
            throw XCTSkip("couldn't host a web page: \(String(data: buffer, encoding: .utf8) ?? "")")
        }
        windowFrame = NSRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
        webFrame = NSRect(x: numbers[4], y: numbers[5], width: numbers[6], height: numbers[7])
    }

    func stop() {
        if process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: scriptURL)
    }
}
