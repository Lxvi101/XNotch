import AppKit
import Darwin

/// A PID alone can belong to a different process by the time Lock-in ends.
struct AppProcess: Codable, Equatable {
    let pid: pid_t
    let started: UInt64
    let executable: String

    static func identify(_ pid: pid_t, allowStopped: Bool = false) -> Self? {
        guard pid > 1, pid != getpid(), getuid() != 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == getuid(), info.pbi_ruid == getuid(),
              allowStopped || info.pbi_status != SSTOP else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let path = String(cString: buffer)
        guard path.hasPrefix("/Applications/") || path.hasPrefix(NSHomeDirectory() + "/Applications/"),
              path.contains(".app/Contents/") else { return nil }
        return Self(pid: pid, started: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec,
                    executable: path)
    }

    func signal(_ value: Int32) -> Bool {
        guard Self.identify(pid, allowStopped: value == SIGCONT) == self else { return false }
        return Darwin.kill(pid, value) == 0
    }

    static func driveProcesses(in app: URL) -> [Self] {
        let path = app.resolvingSymlinksInPath().path + "/Contents/"
        guard Bundle(url: app)?.bundleIdentifier == "com.google.drivefs" else { return [] }
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 128)
        let bytes = Int32(pids.count * MemoryLayout<pid_t>.stride)
        let found = proc_listallpids(&pids, bytes)
        guard found > 0 else { return [] }
        return pids.prefix(Int(found)).compactMap { identify($0) }.filter { $0.executable.hasPrefix(path) }
    }
}

enum MemorySample {
    static func used() -> Int64? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return nil }
        let app = Int64(stats.internal_page_count) - Int64(stats.purgeable_count)
        return (max(0, app) + Int64(stats.wire_count) + Int64(stats.compressor_page_count)) * Int64(vm_kernel_page_size)
    }
}

/// Serialize simctl operations. Exit queues recovery behind any shutdown already in flight.
final class SimulatorRecovery: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.levi.XNotch.MCP.simulators", qos: .utility)
    private let defaults: UserDefaults
    private let key = "lockInSimulators"
    private let lock = NSLock()
    private var generation = UUID()
    typealias Command = @Sendable ([String]) -> Data?
    private let run: Command

    init(defaults: UserDefaults, command: @escaping Command = { SimulatorRecovery.execute($0) }) {
        self.defaults = defaults
        run = command
    }

    private static func execute(_ args: [String]) -> Data? {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: args[0])
        process.arguments = Array(args.dropFirst())
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }

    private func devices() -> [(String, String)]? {
        guard let data = run(["/usr/bin/xcrun", "simctl", "list", "devices", "booted", "--json"]),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let groups = root["devices"] as? [String: [[String: Any]]] else { return nil }
        return groups.filter { $0.key.contains(".SimRuntime.iOS-") }.flatMap(\.value).compactMap {
            guard $0["state"] as? String == "Booted", let id = $0["udid"] as? String,
                  UUID(uuidString: id) != nil else { return nil }
            return (id, $0["name"] as? String ?? id)
        }
    }

    func enter(_ report: @escaping @MainActor @Sendable (String) -> Void) {
        let token = lock.withLock { generation }
        queue.async { [self] in
            guard let booted = devices() else {
                Task { @MainActor in report("Simulator inventory unavailable") }
                return
            }
            for (id, name) in booted {
                guard lock.withLock({ generation == token }) else { return }
                guard let data = run(["/bin/ps", "-axww", "-o", "command="]),
                      let commands = String(data: data, encoding: .utf8), !commands.isEmpty else { continue }
                // launchd_sim and CoreSimulator bridges are present even on an unused device.
                let busy = commands.split(separator: "\n").contains { line in
                    guard line.localizedCaseInsensitiveContains(id) else { return false }
                    return !line.hasPrefix("/Library/Developer/CoreSimulator/") &&
                           !line.hasPrefix("/Applications/Xcode.app/Contents/Developer/Library/PrivateFrameworks/CoreSimulator") &&
                           !line.hasPrefix("launchd_sim ")
                }
                guard !busy, devices()?.contains(where: { $0.0 == id }) == true,
                      lock.withLock({ generation == token }),
                      run(["/usr/bin/xcrun", "simctl", "shutdown", id]) != nil else { continue }
                var journal = defaults.stringArray(forKey: key) ?? []
                if !journal.contains(id) { journal.append(id) }
                defaults.set(journal, forKey: key)
                Task { @MainActor in report("Shut down \(name)") }
            }
        }
    }

    func restore() {
        lock.withLock { generation = UUID() }
        queue.async { [self] in
            var remaining = defaults.stringArray(forKey: key) ?? []
            guard !remaining.isEmpty else { return }
            for id in remaining where UUID(uuidString: id) != nil {
                if devices()?.contains(where: { $0.0 == id }) == true ||
                    run(["/usr/bin/xcrun", "simctl", "boot", id]) != nil {
                    remaining.removeAll { $0 == id }
                    defaults.set(remaining, forKey: key)
                }
            }
        }
    }
}
