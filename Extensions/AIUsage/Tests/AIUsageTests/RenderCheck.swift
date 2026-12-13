import XNotchKit
import SwiftUI
import XCTest
@testable import AIUsage

final class RenderCheck: XCTestCase {
    @MainActor func testRender() async throws {
        _ = NSApplication.shared
        let now = Date()
        let ext = AIUsageExtension()
        let store = ext.store
        store.settings.showsTodayPace = true
        let hub = CLIProxyHub(baseURL: URL(string: "https://example.test")!, managementKey: "test")
        var a = makeSnapshot(.claude, account: "a", percent: 31, at: now)
        var b = makeSnapshot(.claude, account: "b", percent: 53, at: now)
        a.windows[0].resetsAt = now.addingTimeInterval(2.5 * 86400)
        b.windows[0].resetsAt = now.addingTimeInterval(3500)
        var c = makeSnapshot(.codex, percent: 11, at: now)
        c.windows[0].resetsAt = now.addingTimeInterval(6.5 * 86400)
        c.credits = CreditSummary(savedResets: 1, savedResetsNextExpiry: now.addingTimeInterval(864000))
        store.apply(try hub.merge([.success(a), .success(b)], provider: .claude, now: now))
        store.apply(c)
        for i in 0...2 {
            if i == 1 { store.due = [store.events(now: now)[0]] }
            store.showingResets = i == 2
            let size = CGSize(width: 400, height: AIUsagePage.height(for: store))
            let page = AIUsagePage(store: store, extension: ext, size: size, isActive: true)
            let view = NSHostingView(rootView: page.environmentObject(NotchPointer()).background(Color.black).environment(\.colorScheme, .dark))
            view.frame = CGRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            XCTAssertGreaterThanOrEqual(image.pixelsWide, 400)
            if let folder = ProcessInfo.processInfo.environment["XNOTCH_RENDER_DIRECTORY"] {
                let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("xn-view\(i).png"))
            }
        }
    }
}
