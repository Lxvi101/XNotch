import AppKit
import DiskArbitration

struct DrivesSettings: Equatable {
    var alertsOnConnect = true
    var alertsOnEject = true
    var includesDiskImages = false

    private enum Key {
        static let connect = "alertsOnConnect"
        static let eject = "alertsOnEject"
        static let diskImages = "includesDiskImages"
    }

    static func load(from defaults: UserDefaults) -> DrivesSettings {
        var settings = DrivesSettings()
        if defaults.object(forKey: Key.connect) != nil { settings.alertsOnConnect = defaults.bool(forKey: Key.connect) }
        if defaults.object(forKey: Key.eject) != nil { settings.alertsOnEject = defaults.bool(forKey: Key.eject) }
        settings.includesDiskImages = defaults.bool(forKey: Key.diskImages)
        return settings
    }

    func save(to defaults: UserDefaults) {
        defaults.set(alertsOnConnect, forKey: Key.connect)
        defaults.set(alertsOnEject, forKey: Key.eject)
        defaults.set(includesDiskImages, forKey: Key.diskImages)
    }
}

/// The drives that are mounted, kept current from NSWorkspace's mount and
/// unmount notifications; nothing polls. Volumes are inspected off the main
/// thread, since a failing disk can take its time to answer.
@MainActor
final class DriveMonitor: ObservableObject {
    @Published private(set) var drives: [Drive] = []
    /// Drives with an eject under way.
    @Published private(set) var ejecting: Set<String> = [] {
        didSet { if ejecting != oldValue { onBusyChange?() } }
    }
    /// Drives that wouldn't eject because something is using them, and what is.
    @Published private(set) var blocked: [String: DriveBlockage] = [:] {
        didSet {
            let roomChanged = Self.needsRoom(blocked) != Self.needsRoom(oldValue)
            guard blocked.keys != oldValue.keys || roomChanged else { return }
            blocked.isEmpty ? stopWatchingUsers() : startWatchingUsers()
            onBusyChange?()
        }
    }
    /// Why an eject failed, shown on the drive for a few seconds.
    @Published private(set) var failures: [String: String] = [:]
    @Published var settings = DrivesSettings() {
        didSet {
            guard settings != oldValue else { return }
            defaults.map(settings.save)
            if settings.includesDiskImages != oldValue.includesDiskImages, isRunning { reload() }
        }
    }

    var onConnect: ((Drive) -> Void)?
    var onEjected: ((Drive) -> Void)?
    /// Drives came or went.
    var onChange: (() -> Void)?
    /// An eject started or ended, or a busy drive started or stopped asking what to do.
    var onBusyChange: (() -> Void)?

    /// Whether anyone can see a busy drive's panel; when not, it stops being watched.
    var isShown: () -> Bool = { true }

    /// A busy drive has apps to list, which takes a taller page.
    var blockageNeedsRoom: Bool { Self.needsRoom(blocked) }

    private static func needsRoom(_ blocked: [String: DriveBlockage]) -> Bool {
        blocked.values.contains { !$0.users.isEmpty }
    }

    /// Waiting on an eject, or on the user to decide about a busy drive.
    var isBusy: Bool { !ejecting.isEmpty || !blocked.isEmpty }

    private var defaults: UserDefaults?
    private var observers: [NSObjectProtocol] = []
    /// Mounts until then are drives that were already there (at launch, after
    /// waking), not ones just plugged in.
    private var quietUntil = Date.distantPast
    /// Bumped by every reload, so an older one finishing late is dropped.
    private var generation = 0
    private let queue = DispatchQueue(label: "dev.levi.XNotch.drives", qos: .userInitiated)
    /// Its own queue: a forced eject can wait on a slow disk without holding up reloads.
    private let forceQueue = DispatchQueue(label: "dev.levi.XNotch.drives.force", qos: .userInitiated)
    /// Re-reads who's using a busy drive while it's shown, so quitting an app takes it off at once.
    private var usersTimer: Timer?
    private var terminateObserver: NSObjectProtocol?

    var isRunning: Bool { !observers.isEmpty }

    func load(defaults: UserDefaults) {
        self.defaults = defaults
        settings = DrivesSettings.load(from: defaults)
    }

    func start() {
        guard !isRunning else { return }
        let center = NSWorkspace.shared.notificationCenter
        func observe(_ name: Notification.Name, _ handler: @escaping @MainActor (Notification) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                MainActor.assumeIsolated { handler(note) }
            })
        }
        observe(NSWorkspace.didMountNotification) { [weak self] note in
            guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            self?.mounted(url)
        }
        observe(NSWorkspace.didUnmountNotification) { [weak self] note in
            guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            self?.unmounted(url)
        }
        observe(NSWorkspace.didRenameVolumeNotification) { [weak self] _ in self?.reload() }
        observe(NSWorkspace.didWakeNotification) { [weak self] _ in
            self?.quietUntil = Date().addingTimeInterval(10)
            self?.reload()
        }
        quietUntil = Date().addingTimeInterval(3)
        reload()
    }

    func stop() {
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers.removeAll()
        generation += 1
        drives = []
        ejecting = []
        blocked = [:]
        failures = [:]
    }

    /// Reads every mounted volume again, for fresh free space or changed settings.
    func reload() {
        generation += 1
        let generation = generation
        let includeDiskImages = settings.includesDiskImages
        queue.async { [weak self] in
            let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil,
                                                             options: [.skipHiddenVolumes]) ?? []
            let found = urls.compactMap { DriveClassifier.drive(at: $0, includeDiskImages: includeDiskImages) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.isRunning, self.generation == generation else { return }
                    // Keep the order drives arrived in; new ones go last.
                    let known = self.drives.compactMap { drive in found.first { $0.id == drive.id } }
                    self.setDrives(known + found.filter { drive in !known.contains { $0.id == drive.id } })
                }
            }
        }
    }

    func eject(_ drive: Drive) {
        guard !ejecting.contains(drive.id) else { return }
        blocked[drive.id]?.isRetrying = true
        ejecting.insert(drive.id)
        failures[drive.id] = nil
        // Also ejects the drive's other volumes, and the disk itself, as Finder does.
        FileManager.default.unmountVolume(at: drive.url, options: [.allPartitionsAndEjectDisk, .withoutUI]) { error in
            let failure = error.map { $0 as NSError }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in self?.ejectFinished(drive, error: failure) }
            }
        }
    }

    /// Unmounts every volume on the disk even with files open, then ejects it, as Disk Utility does.
    func forceEject(_ drive: Drive) {
        guard !ejecting.contains(drive.id) else { return }
        ejecting.insert(drive.id)
        blocked[drive.id]?.isRetrying = true
        failures[drive.id] = nil
        let url = drive.url
        forceQueue.async {
            let failure = ForcedEject.run(volume: url)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in self?.forceEjectFinished(drive, failure: failure) }
            }
        }
    }

    /// Asks an app holding the drive to quit, as its own Quit command would.
    func quit(_ user: DiskUser, of drive: Drive) {
        guard user.isQuittable, let app = NSRunningApplication(processIdentifier: user.pid) else { return }
        app.terminate()
        blocked[drive.id]?.quitting.insert(user.pid)
    }

    /// Stops asking about a busy drive and leaves it mounted.
    func dismissBlockage(_ drive: Drive) {
        blocked[drive.id] = nil
    }

    func dismissAllBlockages() {
        blocked = [:]
    }

    // MARK: Who's using a busy drive

    private func scanUsers(of drive: Drive) {
        guard let blockage = blocked[drive.id] else { return }
        let dissenter = blockage.dissenter, url = drive.url
        queue.async { [weak self] in
            let users = DiskUsers.scan(volume: url, dissenter: dissenter)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.usersFound(users, for: drive) }
            }
        }
    }

    private func usersFound(_ users: [DiskUser], for drive: Drive) {
        guard var blockage = blocked[drive.id], drives.contains(where: { $0.id == drive.id }) else { return }
        let hadUsers = !blockage.users.isEmpty
        blockage.users = users
        blockage.isScanning = false
        blockage.quitting.formIntersection(users.map(\.pid))
        blocked[drive.id] = blockage
        // Everything holding it has quit: finish the eject the user asked for.
        if hadUsers, users.isEmpty, !ejecting.contains(drive.id) { eject(drive) }
    }

    private func startWatchingUsers() {
        guard usersTimer == nil else { return }
        let timer = Timer(timeInterval: 1.5, repeats: true) { _ in
            MainActor.assumeIsolated { [weak self] in self?.rescanBlocked() }
        }
        RunLoop.main.add(timer, forMode: .common)
        usersTimer = timer
        terminateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { [weak self] in self?.rescanBlocked() }
        }
    }

    private func stopWatchingUsers() {
        usersTimer?.invalidate()
        usersTimer = nil
        if let terminateObserver { NSWorkspace.shared.notificationCenter.removeObserver(terminateObserver) }
        terminateObserver = nil
    }

    private func rescanBlocked() {
        guard isShown() else { return dismissAllBlockages() }
        for drive in drives where blocked[drive.id] != nil && !ejecting.contains(drive.id) { scanUsers(of: drive) }
    }

    // MARK: Events

    private func mounted(_ url: URL) {
        let includeDiskImages = settings.includesDiskImages
        let announce = Date() >= quietUntil
        queue.async { [weak self] in
            guard let drive = DriveClassifier.drive(at: url, includeDiskImages: includeDiskImages) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.isRunning, !self.drives.contains(where: { $0.id == drive.id }) else { return }
                    self.setDrives(self.drives + [drive])
                    if announce { self.onConnect?(drive) }
                }
            }
        }
    }

    private func unmounted(_ url: URL) {
        guard let drive = drives.first(where: { $0.id == url.path }) else { return }
        let wasEjecting = ejecting.remove(drive.id) != nil
        failures[drive.id] = nil
        blocked[drive.id] = nil
        setDrives(drives.filter { $0.id != drive.id })
        if wasEjecting { onEjected?(drive) }
    }

    private func ejectFinished(_ drive: Drive, error: NSError?) {
        guard let error else {
            // The unmount notification has usually reported it already.
            if drives.contains(where: { $0.id == drive.id }) { unmounted(drive.url) }
            return
        }
        ejecting.remove(drive.id)
        guard drives.contains(where: { $0.id == drive.id }) else { return }
        guard error.domain == NSCocoaErrorDomain, error.code == NSFileManagerUnmountBusyError else {
            blocked[drive.id] = nil
            showFailure("Couldn't eject", for: drive)
            return
        }
        // Show what's holding it, which is what the user needs to quit, or offer to force it.
        let pid = (error.userInfo[NSFileManagerUnmountDissentingProcessIdentifierErrorKey] as? NSNumber)?.int32Value
        var blockage = blocked[drive.id] ?? DriveBlockage()
        blockage.dissenter = pid
        blockage.isRetrying = false
        blocked[drive.id] = blockage
        scanUsers(of: drive)
    }

    private func forceEjectFinished(_ drive: Drive, failure: String?) {
        guard let failure else {
            if drives.contains(where: { $0.id == drive.id }) { unmounted(drive.url) }
            return
        }
        ejecting.remove(drive.id)
        blocked[drive.id] = nil
        guard drives.contains(where: { $0.id == drive.id }) else { return }
        showFailure(failure, for: drive)
    }

    private func showFailure(_ message: String, for drive: Drive) {
        failures[drive.id] = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.failures[drive.id] == message else { return }
                self.failures[drive.id] = nil
            }
        }
    }

    private func setDrives(_ new: [Drive]) {
        guard new != drives else { return }
        drives = new
        onChange?()
    }

}

/// A drive that said it's in use, while the notch shows what's using it.
struct DriveBlockage: Equatable {
    var users: [DiskUser] = []
    /// The first look hasn't come back yet.
    var isScanning = true
    /// The process the unmount named; often one the scan can't see, such as Spotlight.
    var dissenter: pid_t?
    /// Apps asked to quit that haven't yet.
    var quitting: Set<pid_t> = []
    /// Another eject, plain or forced, is under way.
    var isRetrying = false

    /// Force Eject is offered once nothing is left that the user can quit from here.
    var offersForce: Bool { !isScanning && !users.contains(where: \.isQuittable) }
}

/// Disk Arbitration's forced unmount of the whole disk, then its eject.
enum ForcedEject {
    /// Blocks until both finish; nil when the disk is gone. Never on the main thread.
    static func run(volume: URL) -> String? {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, volume as CFURL) else {
            return "Couldn't force eject"
        }
        let queue = DispatchQueue(label: "dev.levi.XNotch.drives.arbitration")
        DASessionSetDispatchQueue(session, queue)
        defer { DASessionSetDispatchQueue(session, nil) }
        let whole = DADiskCopyWholeDisk(disk) ?? disk

        let unmount = Outcome()
        DADiskUnmount(whole, DADiskUnmountOptions(kDADiskUnmountOptionWhole | kDADiskUnmountOptionForce),
                      { _, dissenter, context in Outcome.finish(context, dissenter) },
                      Unmanaged.passRetained(unmount).toOpaque())
        guard unmount.wait() else { return "Couldn't force eject" }
        if let status = unmount.status { return message(status, fallback: "Couldn't force eject") }

        let eject = Outcome()
        DADiskEject(whole, DADiskEjectOptions(kDADiskEjectOptionDefault),
                    { _, dissenter, context in Outcome.finish(context, dissenter) },
                    Unmanaged.passRetained(eject).toOpaque())
        // Unmounted is what matters: some readers can't eject their medium, and it's safe to pull now.
        _ = eject.wait()
        return nil
    }

    private static func message(_ status: DAReturn, fallback: String) -> String {
        status == DAReturn(kDAReturnNotPermitted) || status == DAReturn(kDAReturnNotPrivileged)
            ? "Not allowed to force eject" : fallback
    }

    /// One Disk Arbitration callback, waited for.
    private final class Outcome: @unchecked Sendable {
        private let done = DispatchSemaphore(value: 0)
        private(set) var status: DAReturn?

        static func finish(_ context: UnsafeMutableRawPointer?, _ dissenter: DADissenter?) {
            guard let context else { return }
            let outcome = Unmanaged<Outcome>.fromOpaque(context).takeRetainedValue()
            outcome.status = dissenter.map(DADissenterGetStatus)
            outcome.done.signal()
        }

        func wait() -> Bool { done.wait(timeout: .now() + 30) == .success }
    }
}
