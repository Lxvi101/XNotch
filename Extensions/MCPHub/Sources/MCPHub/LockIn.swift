import AppKit
import SwiftUI

@MainActor
final class LockIn: ObservableObject {
    @Published private(set) var active = false
    @Published private(set) var changes: [String] = []
    @Published var still = false { didSet { defaults?.set(still, forKey: "still") } }
    @Published var drive = false { didSet { defaults?.set(drive, forKey: "drive") } }
    @Published var bundles = "" { didSet { defaults?.set(bundles, forKey: "bundles") } }
    private var defaults: UserDefaults?
    private var caffeine: Process?
    private var observer: NSObjectProtocol?
    private let overlay = Overlay()
    private var pending: [NSRunningApplication] = []
    private var check: Task<Void, Never>?
    private let journal = "restoreApplications"

    func configure(_ defaults: UserDefaults) {
        self.defaults = defaults
        still = defaults.bool(forKey: "still")
        drive = defaults.bool(forKey: "drive")
        bundles = defaults.string(forKey: "bundles") ?? ""
        restore()
        observer = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                           object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
    }

    func deactivate() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        stop()
    }

    func start() {
        guard !active else { return }
        active = true
        changes = []
        overlay.start(still: still)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        process.arguments = ["-i", "-w", String(getpid())]
        do {
            try process.run()
            caffeine = process
            changes.append("Idle sleep prevented")
        } catch { changes.append("Could not prevent idle sleep") }

        var ids = Set(bundles.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        let driveID = "com.google.drivefs"
        if drive { ids.insert(driveID) }
        for app in NSWorkspace.shared.runningApplications {
            guard let id = app.bundleIdentifier, ids.contains(id), app != .current,
                  !id.hasPrefix("com.apple."), app.activationPolicy == .regular || id == driveID,
                  let url = app.bundleURL, url.pathExtension == "app",
                  !url.path.hasPrefix("/System/"), !app.isTerminated else { continue }
            // Ask the app to quit normally so documents can veto termination.
            if app.terminate() { pending.append(app) }
            else { changes.append("Still running: \(app.localizedName ?? id)") }
        }
        check = Task { [weak self] in
            while !Task.isCancelled, self?.pending.isEmpty == false {
                self?.recordTerminations()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func recordTerminations() {
        guard let defaults else { return }
        for app in pending where app.isTerminated {
            guard let url = app.bundleURL else { continue }
            var paths = defaults.stringArray(forKey: journal) ?? []
            if !paths.contains(url.path) { paths.append(url.path) }
            defaults.set(paths, forKey: journal)
            changes.append("Quit \(url.deletingPathExtension().lastPathComponent)")
        }
        pending.removeAll { $0.isTerminated }
    }

    func report(_ trimmed: [String]) {
        guard active else { return }
        changes.append(trimmed.isEmpty ? "No idle shared servers" : "Stopped " + trimmed.joined(separator: ", "))
    }

    func stop() {
        guard active else { return }
        active = false
        overlay.stop()
        check?.cancel()
        if let caffeine, caffeine.isRunning { caffeine.terminate() }
        caffeine = nil
        recordTerminations()
        pending.removeAll()
        restore()
    }

    private func restore() {
        guard let defaults else { return }
        for path in defaults.stringArray(forKey: journal) ?? [] {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: config) { app, _ in
                guard app != nil else { return }
                DispatchQueue.main.async {
                    guard let store = self.defaults else { return }
                    store.set(store.stringArray(forKey: self.journal)?.filter { $0 != path }, forKey: self.journal)
                }
            }
        }
    }
}

struct LockButton: View {
    @ObservedObject var lock: LockIn
    var trim: () -> Void
    var body: some View {
        Button {
            if lock.active { lock.stop() }
            else { lock.start(); trim() }
        } label: {
            Label(lock.active ? "End Lock-in" : "Lock in", systemImage: "flame.fill")
                .foregroundStyle(lock.active ? .orange : .primary)
        }
        .buttonStyle(.bordered).controlSize(.small)
        .help(lock.active ? lock.changes.joined(separator: " · ") : "Free idle RAM and prevent idle sleep")
    }
}

struct LockSettings: View {
    @ObservedObject var lock: LockIn
    var body: some View {
        Section("Lock-in") {
            Text("Free RAM by closing idle shared servers and selected apps. Apps reopen on exit. Save work before starting.")
            Toggle("Static border without shockwave", isOn: $lock.still)
            Toggle("Quit Google Drive while locked in", isOn: $lock.drive)
            TextField("Apps to quit (comma-separated bundle IDs)", text: $lock.bundles)
            if lock.active {
                ForEach(lock.changes.indices, id: \.self) { i in Text(lock.changes[i]) }
                Button("End Lock-in") { lock.stop() }
            }
        }
    }
}
