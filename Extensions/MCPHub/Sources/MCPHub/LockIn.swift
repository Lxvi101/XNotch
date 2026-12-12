import AppKit
import SwiftUI

@MainActor
final class LockIn: ObservableObject {
    @Published private(set) var active = false
    @Published private(set) var changes: [String] = []
    @Published private(set) var memory = ""
    @Published var aurora = false { didSet { defaults?.set(aurora, forKey: "aurora") } }
    @Published var still = false { didSet { defaults?.set(still, forKey: "still") } }
    @Published var drive = false { didSet { defaults?.set(drive, forKey: "drive") } }
    @Published var simulators = true { didSet { defaults?.set(simulators, forKey: "simulators") } }
    @Published var bundles = "" { didSet { defaults?.set(bundles, forKey: "bundles") } }
    @Published var freeze = "" { didSet { defaults?.set(freeze, forKey: "freeze") } }
    var setHubLock: ((Bool) -> Void)?
    private var defaults: UserDefaults?
    private var caffeine: Process?
    private var observer: NSObjectProtocol?
    private let overlay = Overlay()
    private var pending: [(NSRunningApplication, URL)] = []
    private var check: Task<Void, Never>?
    private var escalation: Task<Void, Never>?
    private var recovery: SimulatorRecovery?
    private let journal = "restoreApplications"
    private let suspended = "lockInFrozen"
    private var generation = UUID()
    private var baseline: Int64?

    func configure(_ defaults: UserDefaults) {
        self.defaults = defaults
        aurora = defaults.bool(forKey: "aurora")
        still = defaults.bool(forKey: "still")
        drive = defaults.bool(forKey: "drive")
        simulators = defaults.object(forKey: "simulators") as? Bool ?? true
        bundles = defaults.string(forKey: "bundles") ?? ""
        freeze = defaults.string(forKey: "freeze") ?? ""
        recovery = SimulatorRecovery(defaults: defaults)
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

    private func identifiers(_ value: String) -> Set<String> {
        Set(value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
    }

    func start() {
        guard !active else { return }
        active = true
        generation = UUID()
        let current = generation
        changes = []
        memory = "Measuring RAM…"
        baseline = MemorySample.used()
        overlay.start(still: still, aurora: aurora)
        setHubLock?(true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        process.arguments = ["-i", "-w", String(getpid())]
        do {
            try process.run()
            caffeine = process
            changes.append("Idle sleep prevented")
        } catch { changes.append("Could not prevent idle sleep") }

        if simulators {
            recovery?.enter { [weak self] line in
                guard let self, active, generation == current else { return }
                changes.append(line)
                measure()
            }
        }
        let quit = identifiers(bundles), pause = identifiers(freeze)
        var frozen: [AppProcess] = []
        for app in NSWorkspace.shared.runningApplications {
            guard let id = app.bundleIdentifier, app != .current, !id.hasPrefix("com.apple."),
                  app.activationPolicy == .regular, !app.isTerminated,
                  let url = app.bundleURL?.resolvingSymlinksInPath(), url.pathExtension == "app",
                  let process = AppProcess.identify(app.processIdentifier),
                  process.executable.hasPrefix(url.path + "/Contents/") else { continue }
            if id == "com.google.drivefs", drive { continue }
            if quit.contains(id) {
                if app.terminate() { pending.append((app, url)) }
                else { changes.append("Still running: \(app.localizedName ?? id)") }
            } else if pause.contains(id), process.signal(SIGSTOP) {
                frozen.append(process)
                defaults?.set(try? JSONEncoder().encode(frozen), forKey: suspended)
                changes.append("Paused \(app.localizedName ?? id)")
            }
        }
        if drive { stopDrive() }
        check = Task { [weak self] in
            for second in 1...Int.max {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, active, generation == current else { return }
                recordTerminations()
                if second == 3 || second == 10 || second == 20 { measure() }
                if second >= 20 && pending.isEmpty { return }
            }
        }
    }

    private func stopDrive() {
        let id = "com.google.drivefs"
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: id)
        guard let url = apps.first?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: id),
              !AppProcess.driveProcesses(in: url).isEmpty else { return }
        remember(url)
        for app in apps where AppProcess.identify(app.processIdentifier) != nil { app.terminate() }
        escalation = Task { [weak self] in
            for signal in [SIGTERM, SIGINT, SIGKILL] {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard self?.active == true else { return }
                let targets = AppProcess.driveProcesses(in: url)
                if targets.isEmpty { break }
                for target in targets { _ = target.signal(signal) }
            }
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            self?.changes.append(AppProcess.driveProcesses(in: url).isEmpty ? "Stopped Google Drive" : "Drive still running")
            self?.measure()
        }
    }

    private func measure() {
        guard let baseline, let used = MemorySample.used() else { memory = "RAM sample unavailable"; return }
        let delta = (baseline - used) / 1_048_576
        memory = delta >= 0 ? "≈ \(delta) MiB less RAM in use" : "≈ \(-delta) MiB more RAM in use"
    }

    private func remember(_ url: URL) {
        var paths = defaults?.stringArray(forKey: journal) ?? []
        if !paths.contains(url.path) { paths.append(url.path) }
        defaults?.set(paths, forKey: journal)
    }

    private func recordTerminations() {
        for (app, url) in pending where app.isTerminated {
            remember(url)
            changes.append("Quit \(url.deletingPathExtension().lastPathComponent)")
        }
        pending.removeAll { $0.0.isTerminated }
    }

    func report(_ trimmed: [String]) {
        guard active else { return }
        changes.append(trimmed.isEmpty ? "No idle servers" : "Stopped " + trimmed.joined(separator: ", "))
        changes.append("Idle timeout capped at 20 seconds")
    }

    func stop() {
        guard active else { return }
        active = false
        escalation?.cancel()
        check?.cancel()
        overlay.stop()
        setHubLock?(false)
        if let caffeine, caffeine.isRunning { caffeine.terminate() }
        caffeine = nil
        recordTerminations()
        pending.removeAll()
        restore()
    }

    private func restore() {
        guard let defaults else { return }
        if let data = defaults.data(forKey: suspended),
           let frozen = try? JSONDecoder().decode([AppProcess].self, from: data) {
            for process in frozen { _ = process.signal(SIGCONT) }
            defaults.removeObject(forKey: suspended)
        }
        recovery?.restore()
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
    var body: some View {
        Button {
            if lock.active { lock.stop() } else { lock.start() }
        } label: {
            Label(lock.active ? "End Lock-in" : "Lock in", systemImage: "bolt.fill")
                .foregroundStyle(lock.active ? .mint : .primary)
        }
        .buttonStyle(.bordered).controlSize(.small)
        .help(lock.active ? lock.changes.joined(separator: " · ") : "Free idle RAM and prevent idle sleep")
    }
}

struct LockSummary: View {
    @ObservedObject var lock: LockIn
    var body: some View {
        if lock.active {
            HStack {
                Label(lock.memory, systemImage: "memorychip").foregroundStyle(.mint)
                Spacer()
                Menu("Changes (\(lock.changes.count))") {
                    ForEach(lock.changes.indices, id: \.self) { i in Text(lock.changes[i]) }
                }.fixedSize()
            }.font(.caption)
        }
    }
}

struct LockSettings: View {
    @ObservedObject var lock: LockIn
    var body: some View {
        Section("Lock-in") {
            Text("Save work before starting. Quit apps reopen on exit. Pausing an app suspends its main process and keeps its memory allocated.")
            Toggle("Aurora edge glow", isOn: $lock.aurora)
            Toggle("Static border without shockwave", isOn: $lock.still)
            Toggle("Shut down unused iOS simulators", isOn: $lock.simulators)
            Toggle("Quit Google Drive and force remaining helpers to stop", isOn: $lock.drive)
            TextField("Quit apps (comma-separated bundle IDs)", text: $lock.bundles)
            TextField("Freeze apps (comma-separated bundle IDs)", text: $lock.freeze)
            Text("Only your apps in /Applications and ~/Applications are eligible. Quit takes precedence over freeze.")
            if lock.active {
                Text(lock.memory + " · system-wide change since activation")
                ForEach(lock.changes.indices, id: \.self) { i in Text(lock.changes[i]) }
                Button("End Lock-in") { lock.stop() }
            }
        }
    }
}
