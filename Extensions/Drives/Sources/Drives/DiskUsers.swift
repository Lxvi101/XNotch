import AppKit
import Darwin

/// A process holding files open on a volume, which is what stops it ejecting.
struct DiskUser: Identifiable, Equatable, Sendable {
    let pid: pid_t
    let name: String
    /// The app it is, or belongs to (a helper inside an app's bundle), for its icon.
    let appURL: URL?
    /// A regular app the user can quit from here.
    let isQuittable: Bool
    /// What it holds there: "photo.jpg", "2 files" or the folder a shell sits in.
    let detail: String?

    var id: pid_t { pid }
}

/// Finds who's using a volume, the way `lsof` and Finder's "in use" check do:
/// libproc's volume search, then each process's own open files and working
/// folder for what it holds. Processes of other users (Spotlight, backupd)
/// can't be inspected without root, so the unmount error's dissenter is added
/// by name when the search can't see it.
enum DiskUsers {
    /// Blocks on the kernel; call it off the main thread.
    static func scan(volume: URL, dissenter: pid_t?) -> [DiskUser] {
        let path = canonical(volume.path)
        var pids = Set(pidsUsing(volume: path))
        if let dissenter, dissenter > 0 { pids.insert(dissenter) }
        pids.remove(getpid())
        return pids.compactMap { user(pid: $0, volume: path) }
            .sorted { ($0.isQuittable ? 0 : 1, $0.name.lowercased()) < ($1.isQuittable ? 0 : 1, $1.name.lowercased()) }
    }

    private static func pidsUsing(volume: String) -> [pid_t] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var buffer = [pid_t](repeating: 0, count: Int(count) + 64)
        // EXCLUDE_EVTONLY: Finder's and FSEvents' watch-only opens never block an unmount.
        let flags = UInt32(PROC_LISTPIDSPATH_PATH_IS_VOLUME | PROC_LISTPIDSPATH_EXCLUDE_EVTONLY)
        let bytes = buffer.withUnsafeMutableBytes { raw in
            proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, volume, flags, raw.baseAddress, Int32(raw.count))
        }
        guard bytes > 0 else { return [] }
        return Array(buffer.prefix(Int(bytes) / MemoryLayout<pid_t>.size)).filter { $0 > 0 }
    }

    private static func user(pid: pid_t, volume: String) -> DiskUser? {
        let executable = executablePath(pid)
        let app = NSRunningApplication(processIdentifier: pid)
        let name = app?.localizedName ?? processName(pid) ?? executable.map { ($0 as NSString).lastPathComponent }
        guard let name else { return nil }
        let appURL = app?.bundleURL ?? executable.flatMap(enclosingApp)
        let files = openFiles(pid: pid, volume: volume)
        let detail: String? = switch files.count {
        case 0: workingFolder(pid: pid, volume: volume).map { ($0 as NSString).lastPathComponent }
        case 1: (files[0] as NSString).lastPathComponent
        default: "\(files.count) files"
        }
        return DiskUser(pid: pid, name: name, appURL: appURL,
                        isQuittable: app?.activationPolicy == .regular, detail: detail)
    }

    /// The vnode paths of the process's open files that live on the volume.
    static func openFiles(pid: pid_t, volume: String) -> [String] {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
        let filled = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard filled > 0 else { return [] }
        var paths: [String] = []
        for fd in fds.prefix(Int(filled) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let got = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info,
                                     Int32(MemoryLayout<vnode_fdinfowithpath>.size))
            guard got == Int32(MemoryLayout<vnode_fdinfowithpath>.size) else { continue }
            let path = withUnsafeBytes(of: info.pvip.vip_path) { raw in
                String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
            }
            if isInside(path, volume: volume), !paths.contains(path) { paths.append(path) }
        }
        return paths
    }

    /// A shell `cd`'d into the drive holds it without opening a single file.
    private static func workingFolder(pid: pid_t, volume: String) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
        return isInside(path, volume: volume) ? path : nil
    }

    /// The kernel reports real paths (`/private/var/…`), which Foundation's resolving shortens again.
    static func canonical(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }

    static func isInside(_ path: String, volume: String) -> Bool {
        path == volume || path.hasPrefix(volume.hasSuffix("/") ? volume : volume + "/")
    }

    /// `/Applications/Foo.app/Contents/Helpers/bar` → `/Applications/Foo.app`.
    static func enclosingApp(_ executable: String) -> URL? {
        guard let range = executable.range(of: ".app/") else { return nil }
        return URL(fileURLWithPath: String(executable[..<range.lowerBound]) + ".app")
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    static func processName(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let name = String(cString: buffer)
        return name.isEmpty ? nil : name
    }
}
