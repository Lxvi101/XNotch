import AppKit
import XNotchKit

/// Installs Notchcast.app, which ships inside this extension, keeps it in step
/// with the copy a newer XNotch brings, and opens or removes it.
@MainActor
final class NotchcastInstaller: ObservableObject {
    nonisolated static let bundleID = "dev.levi.XNotch.Notchcast"
    /// Stamped into the shipped app's Info.plist by scripts/build_notchcast.sh.
    nonisolated static let commitKey = "NotchcastSourceCommit"

    /// Outside XNotch, so the launcher keeps its own permissions and login item across updates.
    let destination: URL
    /// The copy bundled with the extension; nil in a build made without it.
    let bundled: URL?

    @Published private(set) var isInstalled = false
    @Published private(set) var isRunning = false
    @Published private(set) var installedVersion: String?
    @Published private(set) var isWorking = false
    @Published var error: String?

    private var observers: [NSObjectProtocol] = []

    init(bundled: URL?, directory: URL? = nil) {
        self.bundled = bundled
        let directory = directory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
        destination = directory.appendingPathComponent("Notchcast.app", isDirectory: true)
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard app?.bundleIdentifier == Self.bundleID else { return }
                MainActor.assumeIsolated { self?.refreshRunning() }
            })
        }
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        for observer in observers { center.removeObserver(observer) }
    }

    var bundledVersion: String? { bundled.flatMap(Self.version(of:)) }

    /// Installed but older than the copy this XNotch carries.
    var needsUpdate: Bool {
        guard isInstalled, let bundled else { return false }
        return Self.stamp(of: bundled) != Self.stamp(of: destination)
    }

    func refresh() {
        isInstalled = FileManager.default.fileExists(atPath: destination.appendingPathComponent("Contents/Info.plist").path)
        installedVersion = isInstalled ? Self.version(of: destination) : nil
        refreshRunning()
    }

    private func refreshRunning() {
        isRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).isEmpty
    }

    /// Brings an installed Notchcast up to date with the bundled one, reopening it if it was open.
    func updateIfNeeded() async {
        refresh()
        guard needsUpdate else { return }
        await install(open: false)
    }

    /// Copies Notchcast into place (quitting a running copy first), then opens it.
    func install(open: Bool = true) async {
        guard let bundled else {
            error = "This build of XNotch doesn't include Notchcast."
            return
        }
        isWorking = true
        defer { isWorking = false }
        error = nil
        let wasRunning = await quit()
        do {
            try Self.copy(bundled, to: destination)
        } catch {
            self.error = "Couldn't install Notchcast: \(error.localizedDescription)"
            refresh()
            return
        }
        refresh()
        if open || wasRunning { await launch() }
    }

    /// Opening a running Notchcast brings up its launcher, as its own Dock-less reopen does.
    func launch() async {
        guard isInstalled else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            _ = try await NSWorkspace.shared.openApplication(at: destination, configuration: configuration)
        } catch {
            self.error = "Couldn't open Notchcast: \(error.localizedDescription)"
        }
        refresh()
    }

    func openSettings() {
        guard isInstalled, let url = URL(string: "notchcast://command/settings") else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: destination, configuration: configuration)
    }

    /// Quits Notchcast, then moves it to the Trash; its settings stay, as with any app.
    func uninstall() async {
        isWorking = true
        defer { isWorking = false }
        error = nil
        _ = await quit()
        do {
            try FileManager.default.trashItem(at: destination, resultingItemURL: nil)
        } catch {
            self.error = "Couldn't remove Notchcast: \(error.localizedDescription)"
        }
        refresh()
    }

    /// Asks every running copy to quit and waits briefly; true when one was running.
    private func quit() async -> Bool {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID)
        guard !running.isEmpty else { return false }
        running.forEach { $0.terminate() }
        for _ in 0..<30 where running.contains(where: { !$0.isTerminated }) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        running.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
        refreshRunning()
        return true
    }

    // MARK: Files

    /// Swap in place through a staging copy, so a failed copy never leaves half an app behind.
    nonisolated static func copy(_ source: URL, to destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".Notchcast.new.app")
        try? fm.removeItem(at: staging)
        try fm.copyItem(at: source, to: staging)
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: staging)
        } else {
            try fm.moveItem(at: staging, to: destination)
        }
    }

    /// What identifies a build: its version, build number and the source commit it came from.
    nonisolated static func stamp(of app: URL) -> String? {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) else { return nil }
        let parts = ["CFBundleShortVersionString", "CFBundleVersion", commitKey].map { info[$0] as? String ?? "" }
        return parts.allSatisfy(\.isEmpty) ? nil : parts.joined(separator: "/")
    }

    nonisolated static func version(of app: URL) -> String? {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) else { return nil }
        guard let version = info["CFBundleShortVersionString"] as? String else { return nil }
        guard let commit = info[commitKey] as? String, !commit.isEmpty else { return version }
        return "\(version) (\(commit.prefix(7)))"
    }
}
