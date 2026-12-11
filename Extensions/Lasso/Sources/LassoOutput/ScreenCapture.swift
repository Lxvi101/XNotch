import AppKit
import CoreGraphics
import Foundation
import LassoCore
import ScreenCaptureKit

public enum ScreenCaptureError: Error, Sendable {
    case notAuthorized
    case failed(String)
}

/// Freezes the screen: one full-resolution image per display.
///
/// Images come back as 8-bit BGRA tagged **sRGB** (requested explicitly), so the
/// renderer can show them 1:1 by treating the texture as sRGB, and the exported
/// PNG looks the same in every browser and model. UI is authored in sRGB, so
/// nothing visible is lost on wide-gamut displays.
public enum ScreenCapture {
    /// Screen Recording is granted (no prompt).
    public static var isAuthorized: Bool { CGPreflightScreenCaptureAccess() }

    /// Shows macOS's prompt once; true if granted.
    @discardableResult
    public static func requestAccess() -> Bool { CGRequestScreenCaptureAccess() }

    /// Fetches the display list ahead of time, so the next capture skips that
    /// step (it costs 30–100 ms, and much more the first time). Cheap to call
    /// often: it does nothing while a recent list is cached.
    public static func prewarm() {
        guard isAuthorized else { return }
        Task.detached(priority: .userInitiated) {
            _ = try? await ContentCache.shared.content(maxAge: 5)
        }
    }

    /// Every display at its native pixel size, leaving out this app's own
    /// windows (the notch, any Lasso overlay). Also notes the frontmost app and
    /// its focused window title.
    ///
    /// Shots are ordered like `NSScreen.screens`, so the display with the menu
    /// bar comes first.
    public static func captureDisplays() async throws -> [DisplayShot] {
        guard isAuthorized else { throw ScreenCaptureError.notAuthorized }
        let screens = await MainActor.run { ScreenInfo.current() }
        let front = await MainActor.run { FrontApp.current() }
        do {
            return try await capture(screens: screens, front: front, maxAge: 60)
        } catch {
            // A cached display that went away fails the capture; try once with a fresh list.
            await ContentCache.shared.invalidate()
            do {
                return try await capture(screens: screens, front: front, maxAge: 0)
            } catch let error as ScreenCaptureError {
                throw error
            } catch {
                if let scError = error as? SCStreamError, scError.code == .userDeclined {
                    throw ScreenCaptureError.notAuthorized
                }
                throw ScreenCaptureError.failed(error.localizedDescription)
            }
        }
    }

    private static func capture(screens: [ScreenInfo], front: FrontApp?, maxAge: CFTimeInterval) async throws -> [DisplayShot] {
        let content = try await ContentCache.shared.content(maxAge: maxAge)
        let ownPID = getpid()
        let ownApps = content.applications.filter { $0.processID == ownPID }
        // Ordinary windows of this app (Settings) stay in the picture: the user
        // sees them and may want to mark them. Only the notch and overlays go.
        let keptWindows = content.windows.filter {
            $0.owningApplication?.processID == ownPID && $0.windowLayer == 0 && $0.isOnScreen
        }

        // Fresh from the window server while the screenshots are taken: the cached
        // shareable content may be up to a minute old, and windows move.
        async let windowList = Task.detached(priority: .userInitiated) { WindowList.snapshot(excluding: ownPID) }.value

        let shots = try await withThrowingTaskGroup(of: (Int, DisplayShot).self) { group in
            for display in content.displays {
                let screen = screens.first { $0.displayID == display.displayID } ?? ScreenInfo.fallback(for: display)
                let order = screens.firstIndex { $0.displayID == display.displayID } ?? Int.max
                let filter = ownApps.isEmpty
                    ? SCContentFilter(display: display, excludingWindows: [])
                    : SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: keptWindows)
                let config = SCStreamConfiguration()
                config.width = max(1, Int((screen.frame.width * screen.scale).rounded()))
                config.height = max(1, Int((screen.frame.height * screen.scale).rounded()))
                config.showsCursor = false
                config.captureResolution = .best
                config.pixelFormat = kCVPixelFormatType_32BGRA
                config.colorSpaceName = CGColorSpace.sRGB
                group.addTask {
                    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                    return (order, DisplayShot(displayID: display.displayID, frame: screen.frame,
                                               scale: CGFloat(image.width) / max(screen.frame.width, 1), image: image))
                }
            }
            var out: [(Int, DisplayShot)] = []
            for try await shot in group { out.append(shot) }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }

        let windows = await windowList
        let windowTitle = front.flatMap { WindowList.frontmostTitle(of: $0.pid, in: windows) }
        return shots.map { shot in
            var shot = shot
            shot.appName = front?.name
            shot.windowTitle = windowTitle
            shot.windows = WindowList.windows(on: shot.displayID, from: windows)
            return shot
        }
    }
}

// MARK: - Shareable content cache

/// Keeps the last `SCShareableContent`. A display filter captures every window
/// except the excluded app's, so a slightly old list only risks a display that
/// was unplugged meanwhile (retried fresh) or a new Settings window being left
/// out. Display changes drop the cache.
private final class ContentCache: @unchecked Sendable {
    static let shared = ContentCache()

    private let lock = NSLock()
    private var content: SCShareableContent?
    private var fetchedAt: CFTimeInterval = 0
    private var inFlight: Task<SCShareableContent, Error>?
    private var observer: NSObjectProtocol?

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.drop()
        }
    }

    func content(maxAge: CFTimeInterval) async throws -> SCShareableContent {
        let task: Task<SCShareableContent, Error> = lock.withLock {
            if let content, CACurrentMediaTime() - fetchedAt <= maxAge {
                return Task { content }
            }
            if let inFlight { return inFlight }
            let task = Task<SCShareableContent, Error> {
                try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            }
            inFlight = task
            return task
        }
        do {
            let fresh = try await task.value
            lock.withLock {
                if inFlight == task {
                    content = fresh
                    fetchedAt = CACurrentMediaTime()
                    inFlight = nil
                }
            }
            return fresh
        } catch {
            lock.withLock { if inFlight == task { inFlight = nil } }
            throw error
        }
    }

    func invalidate() async { drop() }

    private func drop() {
        lock.withLock {
            content = nil
            fetchedAt = 0
        }
    }
}

// MARK: - Displays and the frontmost app

/// One `NSScreen`, read on the main thread.
private struct ScreenInfo: Sendable {
    var displayID: CGDirectDisplayID
    var frame: CGRect
    var scale: CGFloat

    @MainActor
    static func current() -> [ScreenInfo] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return ScreenInfo(displayID: number.uint32Value, frame: screen.frame, scale: screen.backingScaleFactor)
        }
    }

    /// A display ScreenCaptureKit knows but AppKit doesn't list yet (plugged in a
    /// moment ago): its frame from Quartz, flipped to AppKit's bottom-left origin.
    static func fallback(for display: SCDisplay) -> ScreenInfo {
        let bounds = CGDisplayBounds(display.displayID)
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let frame = CGRect(x: bounds.minX, y: mainHeight - bounds.maxY, width: bounds.width, height: bounds.height)
        var scale: CGFloat = 1
        if let mode = CGDisplayCopyDisplayMode(display.displayID), mode.width > 0 {
            scale = CGFloat(mode.pixelWidth) / CGFloat(mode.width)
        }
        return ScreenInfo(displayID: display.displayID, frame: frame, scale: scale)
    }
}

private struct FrontApp: Sendable {
    var pid: pid_t
    var name: String?

    /// The app the user is working in. XNotch itself is skipped (it is frontmost
    /// only when its own panel has focus), falling back to the app owning the
    /// topmost ordinary window.
    @MainActor
    static func current() -> FrontApp? {
        let own = getpid()
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != own {
            return FrontApp(pid: app.processIdentifier, name: app.localizedName)
        }
        guard let pid = WindowList.snapshot(excluding: own).first?.pid else { return nil }
        return FrontApp(pid: pid, name: NSRunningApplication(processIdentifier: pid)?.localizedName)
    }
}

/// The window server's list of ordinary windows. It is ordered front to back
/// (ScreenCaptureKit's list isn't documented to be) and always current, unlike
/// the cached shareable content; reading it costs a few milliseconds.
private enum WindowList {
    struct Window: Sendable {
        var id: UInt32
        var pid: pid_t
        var ownerName: String?
        var title: String?
        /// Quartz global coordinates: points, origin top-left of the main display.
        var bounds: CGRect
    }

    /// Visible, reasonably sized layer-0 windows of other apps, frontmost first.
    /// Skips helper, tooltip and fully transparent windows.
    static func snapshot(excluding ownPID: pid_t) -> [Window] {
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        return list.compactMap { info in
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let pid = (info[kCGWindowOwnerPID as String] as? Int).map(pid_t.init), pid != ownPID,
                  let number = info[kCGWindowNumber as String] as? Int,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 60, bounds.height >= 40 else { return nil }
            let title = (info[kCGWindowName as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return Window(id: UInt32(truncatingIfNeeded: number), pid: pid, ownerName: info[kCGWindowOwnerName as String] as? String,
                          title: title?.isEmpty == false ? title : nil, bounds: bounds)
        }
    }

    /// Title of the app's frontmost window; nil when that window has none
    /// (a background window's title would mislead).
    static func frontmostTitle(of pid: pid_t, in windows: [Window]) -> String? {
        windows.first { $0.pid == pid && $0.bounds.width >= 100 && $0.bounds.height >= 60 }?.title
    }

    /// The windows overlapping a display, in its display-local points.
    static func windows(on displayID: CGDirectDisplayID, from windows: [Window]) -> [ShotWindow] {
        let display = CGDisplayBounds(displayID)
        var bundleIDs: [pid_t: String?] = [:]
        var names: [pid_t: String?] = [:]
        return windows.compactMap { window in
            guard window.bounds.intersects(display) else { return nil }
            if bundleIDs[window.pid] == nil {
                let app = NSRunningApplication(processIdentifier: window.pid)
                bundleIDs[window.pid] = .some(app?.bundleIdentifier)
                names[window.pid] = .some(app?.localizedName)
            }
            let frame = window.bounds.offsetBy(dx: -display.minX, dy: -display.minY)
            return ShotWindow(windowID: window.id, pid: window.pid, appName: (names[window.pid] ?? nil) ?? window.ownerName,
                              bundleID: bundleIDs[window.pid] ?? nil, title: window.title, frame: frame)
        }
    }
}
