import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import LassoCore

/// Names what a mark points at by reading the Accessibility tree of the app
/// under it (role, label, text, DOM id/classes, the page's address), so an agent
/// can find the exact control in its source. Works on the live app beneath the
/// frozen overlay: hit-testing goes to that app's own tree, so Lasso's overlay
/// window never gets in the way.
public enum ElementInspector {
    /// Accessibility is granted (no prompt).
    public static var isAuthorized: Bool { AXIsProcessTrusted() }

    /// How long one mark may take before the caller gets what was found so far.
    /// Every Accessibility call is a message to another app, and a busy app
    /// answers slowly or not at all.
    static var budget: TimeInterval = 0.4

    /// What a finished stroke encloses or touches. `points` are display-local;
    /// `shot` supplies the display's origin and its windows. Never blocks the
    /// caller's thread on Accessibility; returns window-level info alone without
    /// permission, nil when there's no window under the mark.
    public static func inspect(points: [CGPoint], closed: Bool, in shot: DisplayShot) async -> MarkTarget? {
        guard !points.isEmpty else { return nil }
        let windows = shot.windows.isEmpty ? LiveWindows.windows(on: shot) : shot.windows
        guard let window = InspectSpace.window(for: points, closed: closed, in: windows) else { return nil }
        let base = baseTarget(for: window)
        guard isAuthorized, window.pid > 0, !InspectorState.shared.isUnresponsive(window.pid) else { return base }
        let origin = InspectSpace.displayOrigin(for: shot)
        let shape = MarkShape(points: points, closed: closed)
        return await Bounded.run(budget: budget, fallback: base) { deadline, progress in
            let tree = LiveAccessibilityTree(pid: window.pid)
            switch Inspection.target(tree: tree, shape: shape, window: window, origin: origin, base: base,
                                     deadline: deadline, webHelp: webHelp(for: window.pid), progress: progress) {
            case .target(let target):
                return target
            case .unresponsive:
                InspectorState.shared.markUnresponsive(window.pid)
                return base
            }
        }
    }

    /// The most specific meaningful element under one point (a click), with its
    /// frame in display-local points, for marking a control with a single click.
    public static func element(at point: CGPoint, in shot: DisplayShot) async -> UIElementInfo? {
        let windows = shot.windows.isEmpty ? LiveWindows.windows(on: shot) : shot.windows
        guard isAuthorized, let window = windows.first(where: { $0.frame.contains(point) }), window.pid > 0,
              !InspectorState.shared.isUnresponsive(window.pid) else { return nil }
        let origin = InspectSpace.displayOrigin(for: shot)
        return await Bounded.run(budget: budget, fallback: nil) { deadline, _ in
            let tree = LiveAccessibilityTree(pid: window.pid)
            return Inspection.element(tree: tree, at: point, origin: origin, deadline: deadline,
                                      webHelp: webHelp(for: window.pid))
        }
    }

    /// Asks Chromium and Electron apps with windows in the shot to build their
    /// web accessibility tree now, so it's ready by the time the first stroke
    /// ends (they only build it on request, which takes a moment). Returns at
    /// once; does nothing without Accessibility or for other apps.
    public static func prepare(for shot: DisplayShot) {
        var pids: [pid_t] = []
        for window in shot.windows.prefix(8) where window.pid > 0 && !pids.contains(window.pid) { pids.append(window.pid) }
        guard !pids.isEmpty else { return }
        // Even the bundle check touches the disk: keep it off the caller's thread.
        Bounded.queue.async {
            guard isAuthorized else { return }
            for pid in pids {
                let help = webHelp(for: pid)
                guard help.isChromium, !help.alreadyAsked else { continue }
                help.markAsked()
                _ = LiveAccessibilityTree(pid: pid).requestWebAccessibility()
            }
        }
    }

    // MARK: Helpers

    /// What the window list alone says: the app and window title.
    static func baseTarget(for window: ShotWindow) -> MarkTarget {
        let app = NSRunningApplication(processIdentifier: window.pid)
        return MarkTarget(appName: TargetText.clean(window.appName ?? app?.localizedName, limit: 80),
                          bundleID: TargetText.clean(window.bundleID ?? app?.bundleIdentifier, limit: 160),
                          windowTitle: TargetText.clean(window.title, limit: 160))
    }

    static func webHelp(for pid: pid_t) -> Inspection.WebHelp {
        let key = InspectorState.appKey(pid)
        return Inspection.WebHelp(alreadyAsked: InspectorState.shared.wasAskedForWeb(key),
                                  isChromium: InspectorState.shared.isChromium(pid),
                                  markAsked: { InspectorState.shared.markAskedForWeb(key) })
    }
}

/// What the inspector remembers between marks: apps already asked for their
/// web tree (once per launch), apps that didn't answer (skipped for a while so
/// every mark doesn't wait on them), and which apps are Chromium-based.
final class InspectorState: @unchecked Sendable {
    static let shared = InspectorState()

    private let lock = NSLock()
    private var askedForWeb: Set<String> = []
    private var unresponsiveUntil: [pid_t: Date] = [:]
    private var chromiumByBundle: [String: Bool] = [:]

    /// A pid with its launch time, so a reused pid counts as a new app.
    static func appKey(_ pid: pid_t) -> String {
        let launched = NSRunningApplication(processIdentifier: pid)?.launchDate?.timeIntervalSince1970 ?? 0
        return "\(pid)@\(Int(launched))"
    }

    func wasAskedForWeb(_ key: String) -> Bool { lock.withLock { askedForWeb.contains(key) } }
    func markAskedForWeb(_ key: String) { _ = lock.withLock { askedForWeb.insert(key) } }

    func isUnresponsive(_ pid: pid_t) -> Bool {
        lock.withLock {
            guard let until = unresponsiveUntil[pid] else { return false }
            if until > Date() { return true }
            unresponsiveUntil[pid] = nil
            return false
        }
    }

    func markUnresponsive(_ pid: pid_t, for seconds: TimeInterval = 30) {
        lock.withLock { unresponsiveUntil[pid] = Date().addingTimeInterval(seconds) }
    }

    func isChromium(_ pid: pid_t) -> Bool {
        guard let bundle = NSRunningApplication(processIdentifier: pid)?.bundleURL else { return false }
        if let known = lock.withLock({ chromiumByBundle[bundle.path] }) { return known }
        let found = Self.bundleIsChromium(bundle)
        lock.withLock { chromiumByBundle[bundle.path] = found }
        return found
    }

    /// Chrome, Edge, Brave, Arc and every Electron app ship a framework with
    /// Chromium's resource packs in it, whatever the framework is called.
    static func bundleIsChromium(_ bundle: URL) -> Bool {
        let frameworks = bundle.appendingPathComponent("Contents/Frameworks")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: frameworks.path) else { return false }
        for name in names where name.hasSuffix(".framework") {
            let resources = frameworks.appendingPathComponent(name).appendingPathComponent("Resources")
            for marker in ["chrome_100_percent.pak", "icudtl.dat", "resources.pak"]
            where FileManager.default.fileExists(atPath: resources.appendingPathComponent(marker).path) {
                return true
            }
        }
        return false
    }
}

/// Runs Accessibility work on one background queue and hands back a result
/// within the budget, even if an app hangs mid-call: the caller then gets the
/// latest partial result (or the fallback).
enum Bounded {
    static let queue = DispatchQueue(label: "XNotch.Lasso.inspect", qos: .userInitiated)

    /// Resumes its continuation exactly once: with the worker's result or, at
    /// the hard deadline, with the latest progress.
    private final class Once<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Never>?
        private var latest: T

        init(_ continuation: CheckedContinuation<T, Never>, initial: T) {
            self.continuation = continuation
            latest = initial
        }

        func update(_ value: T) { lock.withLock { latest = value } }

        func finish(_ value: T?) {
            let resume: (CheckedContinuation<T, Never>, T)? = lock.withLock {
                guard let continuation else { return nil }
                self.continuation = nil
                return (continuation, value ?? latest)
            }
            if let (continuation, result) = resume { continuation.resume(returning: result) }
        }
    }

    static func run<T>(budget: TimeInterval, fallback: T,
                       _ work: @escaping (Deadline, @escaping (T) -> Void) -> T) async -> T {
        await withCheckedContinuation { continuation in
            let once = Once(continuation, initial: fallback)
            // Counted from the request, so work queued behind a hung call bails out quickly.
            let deadline = Deadline(seconds: budget)
            queue.async { once.finish(work(deadline, once.update)) }
            // One Accessibility call can overrun the deadline by its own timeout.
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + budget + 0.15) { once.finish(nil) }
        }
    }
}

/// The on-screen windows under a display, read live, for shots that came
/// without a window list. Layer-0 windows only, frontmost first, not this app's.
enum LiveWindows {
    static func windows(on shot: DisplayShot) -> [ShotWindow] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        let origin = InspectSpace.displayOrigin(for: shot)
        let me = getpid()
        return list.compactMap { info -> ShotWindow? in
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? Int32, pid != me,
                  let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo as CFDictionary),
                  let number = info[kCGWindowNumber as String] as? UInt32 else { return nil }
            return ShotWindow(windowID: number, pid: pid, appName: info[kCGWindowOwnerName as String] as? String,
                              title: info[kCGWindowName as String] as? String,
                              frame: InspectSpace.local(bounds, origin: origin))
        }
    }
}
