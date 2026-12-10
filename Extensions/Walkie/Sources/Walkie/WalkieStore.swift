import AppKit
import CryptoKit
import Combine
import Foundation
import Network
import Observation
import os

/// Walkie's state and everything that talks to the server.
///
/// Observable property by property: a view redraws only for what it reads, so a
/// presence tick redraws the green dots, not every message. Bookkeeping that no
/// view shows is left out of observation.
@MainActor
@Observable
final class WalkieStore {
    enum Status: Equatable {
        case needsServer
        case connecting
        case online
        case offline(String)
    }

    private(set) var contacts: [Contact] = []
    private(set) var chats: [String: [ChatItem]] = [:]
    private(set) var status: Status = .needsServer
    private(set) var online: Set<String> = []
    /// When each contact last listened, from the server's presence.
    private(set) var lastSeen: [String: Date] = [:]
    /// Contacts holding our face right now.
    private(set) var talking: Set<String> = []
    /// The page's badge is the total: the host hears when it changes.
    private(set) var unread: [String: Int] = [:] {
        didSet {
            if unread.values.reduce(0, +) != oldValue.values.reduce(0, +) { onContactsChanged?() }
        }
    }
    private(set) var directory: [WalkieClient.Listed] = []
    var lastError: String?

    // Settings
    var displayName: String { didSet { defaults.set(displayName, forKey: "name"); scheduleRegister() } }
    var avatar: Data? { didSet { defaults.set(avatar, forKey: "avatar"); scheduleRegister() } }
    var server: String { didSet { defaults.set(server, forKey: "server"); scheduleReconnect() } }
    var token: String { didSet { WalkieKeychain.writeOwnToken(token); scheduleReconnect() } }
    var listed: Bool { didSet { defaults.set(listed, forKey: "listed"); scheduleRegister() } }
    var autoPlay: Bool { didSet { defaults.set(autoPlay, forKey: "autoPlay") } }
    var filesToTray: Bool { didSet { defaults.set(filesToTray, forKey: "filesToTray") } }
    var transcribe: Bool { didSet { defaults.set(transcribe, forKey: "transcribe") } }
    var menuBarFaces: Bool { didSet { defaults.set(menuBarFaces, forKey: "menuBarFaces") } }
    /// Held anywhere to talk live to your menu bar; nil turns the keys off.
    var talkShortcut: TalkShortcut? {
        didSet { defaults.set(talkShortcut.flatMap { try? JSONEncoder().encode($0) } ?? Data(), forKey: "talkShortcut") }
    }
    /// Another app holds the talk keys.
    var talkShortcutTaken = false
    /// Who hears you live right now.
    private(set) var liveTo: Set<String> = []

    let player = VoicePlayer()
    let recorder = VoiceRecorder()
    let livePlayer = LivePlayer()
    @ObservationIgnored private var liveCapture: LiveCapture?
    let disk: WalkieDisk

    /// Wired by the extension.
    @ObservationIgnored var onIncoming: ((Contact, ChatItem) -> Void)?
    @ObservationIgnored var onTalking: ((Contact, Bool) -> Void)?
    @ObservationIgnored var onFilesReceived: (([URL]) -> Void)?
    @ObservationIgnored var onReminder: ((Contact?, ChatItem) -> Void)?
    @ObservationIgnored var onContactsChanged: (() -> Void)?
    /// A Focus is on: nothing plays by itself.
    @ObservationIgnored var isQuiet: () -> Bool = { false }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let log: Logger
    @ObservationIgnored private var identity: WalkieCrypto.Identity
    @ObservationIgnored private(set) var mailbox: MailboxKeys
    @ObservationIgnored private var listener: MailboxListener?
    @ObservationIgnored private var presenceTimer: Timer?
    @ObservationIgnored private var registerWork: DispatchWorkItem?
    @ObservationIgnored private var reminderTimers: [String: Timer] = [:]
    @ObservationIgnored private var talkingExpiry: [String: DispatchWorkItem] = [:]
    /// Waiting message ids, oldest first, worked through one at a time so the chat
    /// keeps the order they arrived in.
    @ObservationIgnored private var inbox: [String] = []
    @ObservationIgnored private var draining = false
    @ObservationIgnored private var drainDelay: TimeInterval = 5
    @ObservationIgnored private var drainAgain = false
    @ObservationIgnored private var drainWork: DispatchWorkItem?
    @ObservationIgnored private var saveFailures: [String: Int] = [:]
    @ObservationIgnored private var skipped: Set<String> = []
    /// From someone we don't know and who didn't introduce themselves (removed, say):
    /// message id → their box. Left on the server, where it opens once they're added
    /// again, and not fetched again until then.
    @ObservationIgnored private var kept: [String: String] = [:]
    /// Beyond this many, older kept messages are let go, so they can't fill the mailbox.
    private static let keptLimit = 50
    /// Messages already applied ("box:id", newest last), so one that comes again
    /// (a resend whose answer got lost, a delete that failed) isn't applied twice,
    /// even after the chat has dropped it.
    @ObservationIgnored private var applied: [String] = []
    @ObservationIgnored private var appliedSet: Set<String> = []
    @ObservationIgnored private var maxMessage = 32 * 1024 * 1024

    convenience init(defaults: UserDefaults, directory: URL, log: Logger) throws {
        let (identity, mailbox) = try Self.loadOrCreateKeys()
        self.init(defaults: defaults, directory: directory, log: log, identity: identity, mailbox: mailbox)
    }

    private static func loadOrCreateKeys() throws -> (WalkieCrypto.Identity, MailboxKeys) {
        if let secrets = try WalkieKeychain.read() {
            let seeds = try JSONDecoder().decode(WalkieCrypto.Seeds.self, from: secrets.seeds)
            return (try WalkieCrypto.Identity(seeds: seeds), secrets.mailbox)
        }
        // First run only: `read` throws rather than return nil when the Keychain is unavailable.
        let identity = try WalkieCrypto.Identity.generate()
        let mailbox = MailboxKeys.generate()
        let seeds = try JSONEncoder().encode(identity.seeds)
        guard WalkieKeychain.write(OwnSecrets(seeds: seeds, mailbox: mailbox)) else {
            throw WalkieKeychain.ReadError.unavailable(errSecNotAvailable)
        }
        return (identity, mailbox)
    }

    private init(defaults: UserDefaults, directory: URL, log: Logger, identity: WalkieCrypto.Identity,
                 mailbox: MailboxKeys) {
        self.defaults = defaults
        self.log = log
        disk = WalkieDisk(root: directory)
        self.identity = identity
        self.mailbox = mailbox
        displayName = defaults.string(forKey: "name") ?? NSFullUserName()
        avatar = defaults.data(forKey: "avatar")
        server = defaults.string(forKey: "server") ?? ""
        token = WalkieKeychain.ownToken()
        listed = defaults.object(forKey: "listed") as? Bool ?? true
        autoPlay = defaults.object(forKey: "autoPlay") as? Bool ?? true
        filesToTray = defaults.object(forKey: "filesToTray") as? Bool ?? true
        transcribe = defaults.object(forKey: "transcribe") as? Bool ?? true
        menuBarFaces = defaults.object(forKey: "menuBarFaces") as? Bool ?? true
        if let saved = defaults.data(forKey: "talkShortcut") {
            talkShortcut = saved.isEmpty ? nil : (try? JSONDecoder().decode(TalkShortcut.self, from: saved)) ?? .standard
        } else {
            talkShortcut = .standard
        }
        // The mailbox lock comes before reading anything: another copy of XNotch may
        // own these files, and then we read them again once it's ours.
        lostMailbox = !disk.lockMailbox()
        contacts = disk.loadContacts().sorted { $0.addedAt < $1.addedAt }
        for contact in contacts { chats[contact.box] = disk.loadChat(contact.box) }
        unread = defaults.dictionary(forKey: "unread") as? [String: Int] ?? [:]
        applied = disk.loadApplied()
        appliedSet = Set(applied)
        kept = disk.loadKept()
        player.onFinish = { [weak self] id in self?.markHeard(id) }
        livePlayer.onEnd = { [weak self] box in self?.setTalking(box, false) }
        scheduleReminders()
    }

    // MARK: Connection

    /// The server, falling back to Cloud Links' settings.
    var effectiveServer: String {
        if !server.isEmpty { return server }
        return UserDefaults(suiteName: "dev.levi.XNotch.ext.cloud")?.string(forKey: "server") ?? ""
    }

    var effectiveToken: String { token.isEmpty ? (WalkieKeychain.cloudToken() ?? "") : token }

    var usesCloudServer: Bool { server.isEmpty && !effectiveServer.isEmpty }

    private var client: WalkieClient? { WalkieClient(server: effectiveServer) }

    /// Sample people instead of a server: for trying the faces and the panel
    /// without contacts. In memory only; nothing is sent, saved or read.
    @ObservationIgnored private(set) var samples = false

    func start() {
        if defaults.bool(forKey: "samplePeople") {
            loadSamples()
            return
        }
        running = true
        // What's waiting to be written goes to disk before XNotch quits.
        if terminateObserver == nil {
            let disk = disk
            terminateObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in disk.flush() }
        }
        // Even with no server yet: our files are only written while we hold it.
        _ = takeMailbox()
        watchNetwork()
        startTimer()
        reconnect()
    }

    /// Between start and stop. Work still on its way after a stop finds this false
    /// and leaves everything (and the server) alone.
    @ObservationIgnored private var running = false
    @ObservationIgnored private var terminateObserver: NSObjectProtocol?

    func stop() {
        running = false
        connection += 1
        retryWork?.cancel()
        retryWork = nil
        reconnectWork?.cancel()
        reconnectWork = nil
        registerWork?.cancel()
        registerWork = nil
        inbox.removeAll()
        pathMonitor?.cancel()
        pathMonitor = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        if let terminateObserver { NotificationCenter.default.removeObserver(terminateObserver) }
        terminateObserver = nil
        listener?.stop()
        listener = nil
        disk.unlockMailbox()
        presenceTimer?.invalidate()
        presenceTimer = nil
        reminderTimers.values.forEach { $0.invalidate() }
        reminderTimers.removeAll()
        player.stop()
        recorder.cancel()
        endLive()
        livePlayer.stopAll()
    }

    func reconnect() {
        guard running, !samples else { return }
        connection += 1
        let attempt = connection
        retryWork?.cancel()
        retryWork = nil
        listener?.stop()
        listener = nil
        // No socket now: nobody to show online until we're back.
        if !online.isEmpty { online.removeAll() }
        endLiveUnlessBack()
        guard let client, !effectiveToken.isEmpty else {
            status = .needsServer
            return
        }
        // Two copies of XNotch (a development build beside the installed one) would
        // each take some of the messages and save over each other's chats.
        guard takeMailbox() else {
            status = .offline("Walkie is already running in another copy of XNotch. Quit that one.")
            scheduleRetry(connection)
            return
        }
        status = .connecting
        // One server, token and card for the whole attempt, whatever the settings do meanwhile.
        let token = effectiveToken
        Task {
            do {
                let info = try await client.info(apiToken: token)
                guard attempt == connection else { return }
                guard info.walkie == true else {
                    status = .offline("This server has no Walkie yet. Update it from the Server folder.")
                    scheduleRetry(attempt)
                    return
                }
                maxMessage = info.walkieMaxMessage ?? maxMessage
                try await register(client, token: token)
                // Settings changed, or another reconnect started, while this one was on its way.
                guard attempt == connection else { return }
                movedServer(to: client.baseURL.absoluteString)
                listen(client)
                // Don't wait for the socket: if it can't open, the mailbox still can be read.
                fetchAll()
                refreshDirectory()
                tellMenuBar()
            } catch {
                guard attempt == connection else { return }
                status = .offline(error.localizedDescription)
                scheduleRetry(attempt)
            }
        }
    }

    /// Bumped by every reconnect, so a slow attempt that was overtaken stays out of the way.
    @ObservationIgnored private var connection = 0
    @ObservationIgnored private var retryWork: DispatchWorkItem?
    @ObservationIgnored private var retryDelay: TimeInterval = 2
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var lastPath: (satisfied: Bool, interfaces: [String])?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var lastCatchUp = Date.distantPast

    @ObservationIgnored private var lostMailbox = false

    /// Our mailbox is on a new server: contacts still post to the old one. Each gets our
    /// card again (it rides along until they write back) and our menu bar news, which
    /// goes at once, so they learn where we are now.
    private func movedServer(to server: String) {
        defer { defaults.set(server, forKey: "registeredServer") }
        guard let before = defaults.string(forKey: "registeredServer"), before != server else { return }
        // Contacts who haven't heard yet still post to our old mailbox: keep reading it a while.
        defaults.set(before, forKey: "previousServer")
        defaults.set(Date().addingTimeInterval(8 * 86_400), forKey: "previousServerUntil")
        // Ids from the old server mean nothing on the new one.
        inbox.removeAll()
        // Everyone, requests included: whoever we write to next must learn the new address.
        for contact in contacts {
            update(contact.box) {
                $0.knowsUs = false
                $0.toldMenuBar = nil
            }
        }
        // `tellMenuBar` runs right after, from `reconnect`.
    }

    /// Takes the mailbox lock. Taken over from another copy that quit, the files may
    /// have moved on since we read them: read them again before writing anything.
    private func takeMailbox() -> Bool {
        if disk.ownsMailbox { return true }
        guard disk.lockMailbox() else {
            lostMailbox = true
            return false
        }
        if lostMailbox {
            lostMailbox = false
            reloadFromDisk()
        }
        return true
    }

    private func reloadFromDisk() {
        contacts = disk.loadContacts().sorted { $0.addedAt < $1.addedAt }
        chats = [:]
        for contact in contacts { chats[contact.box] = disk.loadChat(contact.box) }
        unread = defaults.dictionary(forKey: "unread") as? [String: Int] ?? [:]
        applied = disk.loadApplied()
        appliedSet = Set(applied)
        kept = disk.loadKept()
        reminderTimers.values.forEach { $0.invalidate() }
        reminderTimers.removeAll()
        scheduleReminders()
        onContactsChanged?()
    }

    /// Presence every 30 s, and a look at the mailbox every couple of minutes. Owned
    /// by the store, not a listener, so it keeps going while sockets come and go.
    private func startTimer() {
        guard presenceTimer == nil else { return }
        presenceTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.running else { return }
                // Set up since (Cloud Links' server and token, say): connect now.
                if self.status == .needsServer, self.client != nil, !self.effectiveToken.isEmpty {
                    self.reconnect()
                    return
                }
                guard self.listener != nil else { return }
                // The old mailbox after a move: every tick, it has no socket to say when.
                self.drainPrevious()
                // Following Cloud Links' server, which changed there: connect to the new one.
                if let now = self.client?.baseURL.absoluteString, now != self.listeningOn {
                    self.reconnect()
                    return
                }
                self.refreshPresence()
                // The socket says when something arrives; a look now and then catches
                // anything it missed while it was quietly dead.
                if Date().timeIntervalSince(self.lastCatchUp) >= 110 {
                    self.fetchAll()
                    self.retryFailed()
                    self.tellMenuBar()
                }
            }
        }
    }

    /// No server at launch, a flaky network, a server restarting: try again by
    /// itself, a little later each time, instead of waiting for the Reconnect button.
    private func scheduleRetry(_ attempt: Int) {
        retryWork?.cancel()
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 60)
        let work = DispatchWorkItem { [weak self] in
            guard let self, attempt == self.connection else { return }
            self.reconnect()
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Reconnects as soon as the network comes back or changes, and after the Mac wakes.
    private func watchNetwork() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let now = (satisfied: path.status == .satisfied, interfaces: path.availableInterfaces.map(\.name))
            Task { @MainActor in self?.pathChanged(now) }
        }
        monitor.start(queue: .main)
        pathMonitor = monitor
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.networkChanged() }
        }
    }

    private func pathChanged(_ now: (satisfied: Bool, interfaces: [String])) {
        defer { lastPath = now }
        // The first report is just how things are.
        guard let before = lastPath, now.satisfied else { return }
        if !before.satisfied || before.interfaces != now.interfaces { networkChanged() }
    }

    private func networkChanged() {
        guard running, !samples, client != nil, !effectiveToken.isEmpty else { return }
        retryDelay = 2
        if let listener { listener.kick() } else { reconnect() }
    }

    @ObservationIgnored private var reconnectWork: DispatchWorkItem?

    /// Settings fields change on every keystroke; connect once typing settles.
    private func scheduleReconnect() {
        // Whatever is on its way belongs to the old settings.
        connection += 1
        reconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reconnect() }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func register(_ client: WalkieClient, token: String) async throws {
        try await client.register(mailbox, card: try ownCard(server: client.baseURL.absoluteString).base64, listed: listed,
                                  apiToken: token)
    }

    private func scheduleRegister() {
        registerWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running, let client = self.client, !self.effectiveToken.isEmpty else { return }
            let token = self.effectiveToken
            Task {
                try? await self.register(client, token: token)
                self.refreshDirectory()
            }
        }
        registerWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    /// The server the current listener is on.
    @ObservationIgnored private var listeningOn: String?

    private func listen(_ client: WalkieClient) {
        listeningOn = client.baseURL.absoluteString
        // Weak: the listener holds this closure.
        weak var created: MailboxListener?
        let listener = MailboxListener(client: client, mailbox: mailbox) { [weak self] event in
            // A listener that was replaced may still say something on its way out.
            guard let self, let created, self.listener === created else { return }
            switch event {
            case .connected(let up):
                self.setStatus(up ? .online : (self.status == .online ? .connecting : self.status))
                if !up {
                    // Cut off, we can't tell who's around; the next presence answer says again.
                    if !self.online.isEmpty { self.online.removeAll() }
                    self.endLiveUnlessBack()
                }
                if up {
                    self.onlineSince = Date()
                    self.liveGrace?.cancel()
                    self.liveGrace = nil
                    self.refreshPresence()
                    self.retryDelay = 2
                    // What wouldn't save gets another go.
                    self.skipped.removeAll()
                    // Failures while we were offline say nothing about the messages: they
                    // all go again now, in order, holding the line as usual.
                    self.failedTries.removeAll()
                    self.nextTry.removeAll()
                    // Menu bar news that didn't go out last time goes now.
                    self.tellMenuBar()
                    self.retryFailed()
                }
            case .failed(_, let missing):
                if self.status == .online { self.setStatus(.connecting) }
                // The mailbox is gone from the server (a new server, a wiped one):
                // registering again brings it back, after the usual wait so a proxy that
                // answers 404 to every socket can't make us register over and over.
                // Anything else, the listener retries by itself.
                if missing, self.retryWork == nil { self.scheduleRetry(self.connection) }
            case .message(let id):
                self.fetch(id)
            case .resync:
                self.fetchAll()
                self.drainPrevious()
            case .signal(let data):
                self.handleSignal(data)
            }
        }
        created = listener
        self.listener = listener
        listener.start()
        refreshPresence()
    }

    func refreshPresence() {
        guard !samples else { return }
        let byServer = Dictionary(grouping: contacts.filter(\.accepted), by: \.server)
        for (server, group) in byServer {
            guard let client = WalkieClient(server: server) else { continue }
            Task {
                let answers = try? await client.presence(of: group.map { ($0.box, $0.postToken) })
                // Worked out on copies and set once, only if something changed: every
                // view showing who's around redraws for each change.
                var online = self.online, lastSeen = self.lastSeen
                if let answers {
                    // Left out of the answer: the server doesn't know them (any more).
                    let answered = Set(answers.map(\.box))
                    for contact in group where !answered.contains(contact.box) && self.contact(contact.box)?.server == server {
                        online.remove(contact.box)
                    }
                    // Only about whom we asked this server, and who still lives there.
                    let asked = Set(group.map(\.box))
                    for answer in answers where asked.contains(answer.box) && contact(answer.box)?.server == server {
                        if answer.online { online.insert(answer.box) } else { online.remove(answer.box) }
                        if let text = answer.lastSeen, let date = Self.isoDate.date(from: text) { lastSeen[answer.box] = date }
                    }
                } else {
                    // Can't tell: better not shown online (and talked to live) when they may not be.
                    for contact in group where self.contact(contact.box)?.server == server { online.remove(contact.box) }
                }
                if online != self.online { self.online = online }
                if lastSeen != self.lastSeen { self.lastSeen = lastSeen }
            }
        }
    }

    private static let isoDate = ISO8601DateFormatter()

    private func setStatus(_ new: Status) {
        if status != new { status = new }
    }

    func refreshDirectory() {
        guard !samples, let client, !effectiveToken.isEmpty else { return }
        Task {
            let listed = (try? await client.directory(apiToken: effectiveToken)) ?? []
            directory = listed.filter { $0.box != mailbox.box && !contacts.map(\.box).contains($0.box) }
            // People we know, listed here: their card says where they are now (they may
            // have moved to this server). Same keys only; that's what pins them.
            for entry in listed {
                guard let known = contact(entry.box), let signed = WalkieCrypto.SignedCard(base64: entry.card),
                      let card = try? signed.open(expecting: known.keys.fingerprint), card.box == known.box,
                      card.server != known.server else { continue }
                // The token next to it isn't signed: keep the one we have (it doesn't change when they move).
                upsert(card: card, postToken: known.postToken, verified: false, accepted: false, knowsUs: known.knowsUs,
                       fromServer: true)
            }
        }
    }

    // MARK: Samples

    private func loadSamples() {
        samples = true
        status = .online
        let keys = WalkieCrypto.PublicKeys(kem: Data(), mldsa: Data(), ed: Data())
        func person(_ name: String, _ seed: String) -> Contact {
            let box = Data(SHA256.hash(data: Data("sample \(seed)".utf8))).hex
            return Contact(box: box, server: "https://sample.invalid", postToken: Data(count: 32), name: name, avatar: nil,
                           keys: keys, verified: true, accepted: true, knowsUs: true, addedAt: Date(), lastActivity: Date())
        }
        let mira = person("Mira Lindqvist", "mira"), jonas = person("Jonas Weber", "jonas")
        let aiko = person("Aiko Tanaka", "aiko"), sam = person("Sam Okafor", "sam")
        contacts = [mira, jonas, aiko, sam]
        online = [mira.box, aiko.box]
        lastSeen = [jonas.box: Date().addingTimeInterval(-2 * 3600), sam.box: Date().addingTimeInterval(-86_400)]
        let now = Date()
        func levels(_ seconds: Double) -> [UInt8] {
            (0..<Int(seconds * 24)).map { i in
                let t = Double(i) / 24
                return UInt8(max(10, min(255, 140 + 110 * sin(t * 5.3) * sin(t * 1.7 + 0.4))))
            }
        }
        chats[aiko.box] = [
            ChatItem(id: "s1", fromMe: false, at: now.addingTimeInterval(-7200), kind: .text, text: "Landed! Coffee tomorrow?"),
            ChatItem(id: "s2", fromMe: true, at: now.addingTimeInterval(-7100), kind: .voice,
                     text: "Yes! The usual place, around nine.", duration: 3.4, levels: levels(3.4), audio: "sample", delivery: .sent),
            ChatItem(id: "s3", fromMe: false, at: now.addingTimeInterval(-60), kind: .text,
                     text: "can you send me the deck before lunch?")
        ]
        chats[mira.box] = [
            ChatItem(id: "s4", fromMe: false, at: now.addingTimeInterval(-3600), kind: .todo,
                     text: "Book the big room for Friday", remindAt: now.addingTimeInterval(16 * 3600), done: false)
        ]
        chats[jonas.box] = []
        chats[sam.box] = []
        unread = [aiko.box: 1]
        onContactsChanged?()
    }

    // MARK: Strip

    /// The faces in the menu bar: you first (dropping on yourself keeps the
    /// files in your tray), then the people you work with right now.
    var stripPeople: [Contact] { [selfContact] + menuBarPeople }

    var menuBarPeople: [Contact] { contacts.filter(\.isInMenuBar) }

    // MARK: Menu bar

    /// Puts someone in your menu bar or takes them out, before `before` when
    /// given, and tells them: two people who have each other there can talk live.
    func setInMenuBar(_ box: String, _ inMenuBar: Bool, before: String? = nil) {
        guard let index = contacts.firstIndex(where: { $0.box == box }), contacts[index].accepted else { return }
        var contact = contacts.remove(at: index)
        contact.inMenuBar = inMenuBar
        let target = before.flatMap { b in contacts.firstIndex { $0.box == b } } ?? contacts.endIndex
        contacts.insert(contact, at: target)
        saveContacts()
        tellMenuBar()
    }

    /// Lets everyone whose place in our menu bar changed since we last said so know.
    private func tellMenuBar() {
        guard !samples, status == .online || status == .connecting else { return }
        for contact in contacts where contact.accepted && contact.toldMenuBar != contact.isInMenuBar {
            let inMenuBar = contact.isInMenuBar
            guard telling[contact.box] != inMenuBar else { continue }
            telling[contact.box] = inMenuBar
            var message = WireMessage(kind: .menuBar)
            message.active = inMenuBar
            deliver(message, to: contact, item: nil) { [weak self] sent in
                guard let self else { return }
                if self.telling[contact.box] == inMenuBar { self.telling[contact.box] = nil }
                if sent { self.update(contact.box) { $0.toldMenuBar = inMenuBar } }
                // Changed again while that was on its way.
                if self.contact(contact.box).map({ $0.isInMenuBar != inMenuBar }) == true { self.tellMenuBar() }
            }
        }
    }

    /// Menu bar news on its way, so a quick change doesn't send it twice.
    @ObservationIgnored private var telling: [String: Bool] = [:]

    // MARK: Live

    /// Starts talking live to everyone in the menu bar who has you in theirs
    /// (or just `only`). False when nobody can hear you live.
    @discardableResult
    func beginLive(only: Contact? = nil) -> Bool {
        // Offline ourselves, nobody would hear it: a voice note waits for them instead.
        guard liveCapture == nil, !samples, status == .online else { return false }
        // Nobody listening means nobody hears it: those get a voice note instead.
        let people = (only.map { [$0] } ?? menuBarPeople).filter {
            $0.isLive && online.contains($0.box) && deaf[$0.box].map { Date().timeIntervalSince($0) > 120 } ?? true
        }
        guard !people.isEmpty, recorder.micAuthorized else { return false }
        let identity = identity, box = mailbox.box
        let listeners: [LiveTargets.Listener] = people.compactMap { contact in
            guard let client = WalkieClient(server: contact.server) else { return nil }
            return .init(contact: contact, client: client, session: Data((0..<LiveFrame.sessionBytes).map { _ in UInt8.random(in: 0...255) }),
                         key: SymmetricKey(size: .bits256))
        }
        // Who gets the talk: shared with the microphone's queue, and smaller when
        // someone turns out not to hear it, so they stop getting it too.
        let targets = LiveTargets(listeners)
        // Said again every 1.5 s while talking: if the first one was lost, or a dropout
        // made their Mac end the talk, it picks up again instead of staying silent.
        let announce = {
            for listener in targets.current {
                var message = WireMessage(kind: .live)
                message.ref = listener.session.hex
                message.key = listener.key.withUnsafeBytes { Data($0) }
                message.active = true
                Task.detached(priority: .userInitiated) {
                    guard let body = try? WireCodec.encode(message),
                          let sealed = try? WalkieCrypto.seal(body, from: identity, senderBox: box, to: listener.contact.keys,
                                                              recipientBox: listener.contact.box) else { return }
                    try? await listener.client.signal(sealed, to: listener.contact.box, postToken: listener.contact.postToken)
                }
            }
        }
        let capture: LiveCapture
        do {
            capture = try LiveCapture { packets, seq, last in
                for listener in targets.current {
                    guard let frame = try? LiveFrame.seal(packets, session: listener.session, seq: seq, last: last,
                                                          key: listener.key) else { continue }
                    Task { try? await listener.client.signal(frame, to: listener.contact.box, postToken: listener.contact.postToken) }
                }
            }
            capture.onLost = { [weak self] in
                Task { @MainActor in
                    self?.endLive()
                    self?.lastError = "The microphone went away, so the live talk stopped."
                }
            }
            try capture.start()
        } catch {
            lastError = error.localizedDescription
            return false
        }
        // Only once the microphone runs: otherwise they'd see a talk that never comes.
        announce()
        liveCapture = capture
        player.stop()
        liveTo = Set(listeners.map(\.contact.box))
        liveSessions = Dictionary(uniqueKeysWithValues: listeners.map { ($0.contact.box, $0.session) })
        liveHeard = [:]
        liveTargets = targets
        let started = Date()
        liveAnnounce = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                // Drop who doesn't hear first, so they don't get one more start.
                self?.dropDeafListeners(since: started)
                guard self?.liveCapture != nil else { return }
                announce()
            }
        }
        return true
    }

    @ObservationIgnored private var liveTargets: LiveTargets?

    @ObservationIgnored private var liveAnnounce: Timer?
    /// The session each listener of the current talk has.
    @ObservationIgnored private var liveSessions: [String: Data] = [:]
    /// When each listener last said they're hearing it.
    @ObservationIgnored private var liveHeard: [String: Date] = [:]
    /// Whose Mac says when it hears a live talk (newer ones do); only those can be
    /// told apart from a listener who's gone.
    private var answersLive: Set<String> {
        get { Set(defaults.stringArray(forKey: "answersLive") ?? []) }
        set { defaults.set(Array(newValue), forKey: "answersLive") }
    }

    /// Listeners whose Mac answers but hasn't for a few seconds don't hear us (gone,
    /// asleep, offline). With nobody left, the talk stops and says so.
    private func dropDeafListeners(since started: Date) {
        // Their answers come through our socket: while it's down we can't tell (and
        // the grace in `endLiveUnlessBack` decides), and once it's back they need a moment.
        guard liveCapture != nil, status == .online else { return }
        let now = Date(), answering = answersLive, since = max(started, onlineSince)
        let silent = liveTo.filter { answering.contains($0) && now.timeIntervalSince(max(liveHeard[$0] ?? since, since)) > 4.5 }
        guard !silent.isEmpty else { return }
        // Everyone who answers gone quiet at once: more likely our own socket died
        // quietly (their answers come through it) than all of them. Reconnect first; the
        // fresh socket gives them 4.5 s again, and only who's still quiet then is dropped.
        let answeringListeners = liveTo.filter { answering.contains($0) }
        // Once per talk: if they're still quiet on the new socket, they really are.
        if silent == answeringListeners, kickedForLive < started {
            kickedForLive = now
            listener?.kick()
            return
        }
        for box in silent {
            liveTo.remove(box)
            liveSessions[box] = nil
            liveTargets?.remove(box)
            // Not hearing, whatever presence says (it can lag a minute): for a while,
            // holding their face records a voice note instead of another talk.
            deaf[box] = now
            online.remove(box)
        }
        if liveTo.isEmpty {
            endLive()
            lastError = "Nobody can hear you live right now. Hold their face for a voice note instead."
        }
    }

    /// Tells a live speaker we're hearing their talk.
    private func answerLive(_ session: Data, to contact: Contact) {
        guard let client = WalkieClient(server: contact.server) else { return }
        var message = WireMessage(kind: .live)
        message.ref = session.hex
        message.active = true
        let identity = identity, box = mailbox.box
        Task.detached {
            guard let body = try? WireCodec.encode(message),
                  let sealed = try? WalkieCrypto.seal(body, from: identity, senderBox: box, to: contact.keys,
                                                      recipientBox: contact.box) else { return }
            try? await client.signal(sealed, to: contact.box, postToken: contact.postToken)
        }
    }
    @ObservationIgnored private var liveGrace: DispatchWorkItem?
    @ObservationIgnored private var kickedForLive = Date.distantPast
    /// Listeners who stopped hearing a live talk lately; not talked to live for two minutes,
    /// or until they answer again.
    @ObservationIgnored private var deaf: [String: Date] = [:]
    @ObservationIgnored private var onlineSince = Date.distantPast

    /// Our own socket dropped. A live talk's frames don't go through it (they're posts
    /// to their server), and a dropout is often over in a second or two: give it a few
    /// seconds to come back before stopping the talk.
    private func endLiveUnlessBack() {
        guard liveCapture != nil, liveGrace == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.liveGrace = nil
            if self.status != .online { self.endLive() }
        }
        liveGrace = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    func endLive() {
        liveGrace?.cancel()
        liveGrace = nil
        liveAnnounce?.invalidate()
        liveAnnounce = nil
        liveCapture?.stop()
        liveCapture = nil
        liveTo = []
        liveSessions = [:]
        liveHeard = [:]
        liveTargets = nil
    }

    var isTalkingLive: Bool { liveCapture != nil }

    static let selfBox = "walkie.me"

    var selfContact: Contact {
        Contact(box: Self.selfBox, server: "", postToken: Data(), name: displayName.isEmpty ? "Me" : displayName,
                avatar: avatar, keys: WalkieCrypto.PublicKeys(kem: Data(), mldsa: Data(), ed: Data()), verified: true,
                accepted: true, knowsUs: true, addedAt: .distantPast, lastActivity: .distantPast)
    }

    /// A contact, or you.
    func stripContact(_ box: String) -> Contact? { box == Self.selfBox ? selfContact : contact(box) }

    // MARK: Identity

    var fingerprint: Data { identity.publicKeys.fingerprint }

    func ownCard(server: String? = nil) throws -> WalkieCrypto.SignedCard {
        let card = WalkieCrypto.Card(name: displayName.isEmpty ? "XNotch" : displayName, avatar: avatar,
                                     server: server ?? client?.baseURL.absoluteString ?? effectiveServer, box: mailbox.box,
                                     keys: identity.publicKeys, created: Date())
        return try .make(card, identity: identity)
    }

    var invite: WalkieInvite? {
        guard let client else { return nil }
        return WalkieInvite(server: client.baseURL.absoluteString, box: mailbox.box, postToken: mailbox.postToken,
                            fingerprint: fingerprint)
    }

    func safetyNumber(with contact: Contact) -> String {
        WalkieCrypto.safetyNumber(fingerprint, contact.keys.fingerprint)
    }

    // MARK: Contacts

    func add(invite: WalkieInvite) async throws {
        guard invite.box != mailbox.box else { throw StoreError.ownInvite }
        guard let client = WalkieClient(server: invite.server) else { throw WalkieClient.Failure.badURL }
        let encoded = try await client.card(box: invite.box, postToken: invite.postToken)
        guard let signed = WalkieCrypto.SignedCard(base64: encoded) else { throw StoreError.badCard }
        // The invite's fingerprint pins the keys: a server can't swap them.
        let card = try signed.open(expecting: invite.fingerprint)
        guard card.box == invite.box else { throw StoreError.badCard }
        if let existing = contact(card.box), existing.keys != card.keys {
            // Someone who wrote first claimed this mailbox with other keys. The invite's
            // fingerprint proves these are the real ones; an unverified claim gives way.
            guard !existing.verified else { throw StoreError.keysChanged }
            remove(existing)
        }
        upsert(card: card, postToken: invite.postToken, verified: true, accepted: true, knowsUs: false,
               fallbackServer: client.baseURL.absoluteString)
    }

    func add(listed: WalkieClient.Listed) throws {
        guard let signed = WalkieCrypto.SignedCard(base64: listed.card), let token = Data(hex: listed.postToken),
              token.count == 32 else { throw StoreError.badCard }
        let card = try signed.open()
        guard card.box == listed.box else { throw StoreError.badCard }
        if let existing = contact(card.box), existing.keys != card.keys { throw StoreError.keysChanged }
        upsert(card: card, postToken: token, verified: false, accepted: true, knowsUs: false,
               fallbackServer: client?.baseURL.absoluteString)
        directory.removeAll { $0.box == listed.box }
    }

    /// `fallbackServer`: where to reach someone new whose card names a server we can't use.
    /// `fromServer`: a card a server handed us (the directory, a relocate), which may be
    /// one they left there long ago, rather than one they sent us themselves.
    private func upsert(card: WalkieCrypto.Card, postToken: Data, verified: Bool, accepted: Bool, knowsUs: Bool,
                        fallbackServer: String? = nil, fromServer: Bool = false) {
        if let index = contacts.firstIndex(where: { $0.box == card.box }) {
            // Keys are pinned on first sight; a card with new keys is someone else.
            guard contacts[index].keys == card.keys else { return }
            // An older card than the one we have says where they were, not where they are:
            // it can still verify or accept them, not change their address or profile.
            // One from a server must be provably newer: without a date to compare (contacts
            // from before there was one), only a card they sent themselves moves them.
            let newer = fromServer ? contacts[index].cardCreated.map { card.created > $0 } ?? false
                                   : contacts[index].cardCreated.map { card.created >= $0 } ?? true
            if newer {
                contacts[index].cardCreated = card.created
                contacts[index].name = card.name
                contacts[index].avatar = card.avatar
                // A server address we couldn't post to would cut them off.
                if WalkieClient(server: card.server) != nil { contacts[index].server = card.server }
                contacts[index].postToken = postToken
            }
            contacts[index].verified = contacts[index].verified || verified
            contacts[index].accepted = contacts[index].accepted || accepted
        } else {
            guard let server = WalkieClient(server: card.server) != nil ? card.server : fallbackServer else { return }
            contacts.append(Contact(box: card.box, server: server, postToken: postToken, name: card.name,
                                    avatar: card.avatar, keys: card.keys, verified: verified, accepted: accepted,
                                    knowsUs: knowsUs, addedAt: Date(), lastActivity: Date(), cardCreated: card.created))
            // A chat file of theirs may still be on disk (contacts lost, say): keep it.
            chats[card.box] = chats[card.box] ?? disk.loadChat(card.box)
            // Messages they sent while we didn't know them are waiting on the server.
            if kept.values.contains(card.box) { fetchAll() }
        }
        saveContacts()
        refreshPresence()
        tellMenuBar()
    }

    func accept(_ contact: Contact) {
        update(contact.box) { $0.accepted = true }
        for item in chats[contact.box] ?? [] where item.kind == .todo && !(item.done ?? false) && !item.fromMe {
            scheduleReminder(item, box: contact.box)
        }
        tellMenuBar()
    }

    func markVerified(_ contact: Contact) {
        update(contact.box) { $0.verified = true }
    }

    func remove(_ contact: Contact) {
        contacts.removeAll { $0.box == contact.box }
        chats[contact.box] = nil
        unread[contact.box] = nil
        disk.removeChat(contact.box)
        saveContacts()
        saveUnread()
    }

    func move(_ contact: Contact, to index: Int) {
        guard let from = contacts.firstIndex(of: contact) else { return }
        let item = contacts.remove(at: from)
        contacts.insert(item, at: min(max(0, index), contacts.count))
        saveContacts()
    }

    func contact(_ box: String) -> Contact? { contacts.first { $0.box == box } }

    private func update(_ box: String, _ change: (inout Contact) -> Void) {
        guard let index = contacts.firstIndex(where: { $0.box == box }) else { return }
        var contact = contacts[index]
        change(&contact)
        // Unchanged: no save, and nothing showing them redraws.
        guard contact != contacts[index] else { return }
        contacts[index] = contact
        saveContacts()
    }

    private func saveContacts() {
        if !samples { disk.save(contacts) }
        // The notch's page and drop targets show who's there, their names and faces:
        // only a change to those has it ask again.
        let faces = contacts.map { PageFace(box: $0.box, name: $0.name, avatar: $0.avatar, accepted: $0.accepted) }
        guard faces != pageFaces else { return }
        pageFaces = faces
        onContactsChanged?()
    }

    private struct PageFace: Equatable {
        let box: String
        let name: String
        let avatar: Data?
        let accepted: Bool
    }

    @ObservationIgnored private var pageFaces: [PageFace] = []

    func markRead(_ box: String) {
        guard unread[box] != nil else { return }
        unread[box] = nil
        saveUnread()
    }

    private func saveUnread() {
        guard !samples else { return }
        defaults.set(unread, forKey: "unread")
    }

    // MARK: Sending

    /// One take for several people: each gets their own sealed copy.
    func sendVoice(_ take: VoiceRecorder.Take, to people: [Contact]) {
        guard let audio = try? Data(contentsOf: take.url) else { return }
        for (index, contact) in people.enumerated() {
            if index == people.count - 1 {
                sendVoice(take, to: contact)
            } else {
                let copy = take.url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".m4a")
                guard (try? audio.write(to: copy)) != nil else { continue }
                sendVoice(VoiceRecorder.Take(url: copy, duration: take.duration, levels: take.levels, transcript: take.transcript),
                          to: contact)
            }
        }
    }

    func sendVoice(_ take: VoiceRecorder.Take, to contact: Contact) {
        var message = WireMessage(kind: .voice)
        message.duration = take.duration
        message.levels = take.levels
        message.text = take.transcript.isEmpty ? nil : take.transcript
        guard let audio = try? Data(contentsOf: take.url),
              let stored = try? disk.store(audio, box: contact.box, folder: message.id, name: "voice.m4a") else {
            lastError = disk.ownsMailbox ? "That voice note couldn't be saved." : "Walkie is running in another copy of XNotch. Send from that one."
            return
        }
        try? FileManager.default.removeItem(at: take.url)
        let item = ChatItem(id: message.id, fromMe: true, at: message.at, kind: .voice, text: message.text,
                            duration: take.duration, levels: take.levels, audio: stored, delivery: .sending)
        append(item, to: contact.box)
        deliver(message, attachments: [audio], to: contact, item: item.id)
    }

    /// False when nothing went (too many, too big, couldn't be saved); `lastError` says why.
    @discardableResult
    func sendFiles(_ urls: [URL], to contact: Contact) -> Bool {
        guard urls.count <= WireCodec.maxFiles else {
            lastError = "That's more than \(WireCodec.maxFiles) files. Zip them first, or use a Cloud link."
            return false
        }
        var message = WireMessage(kind: .files)
        var attachments: [Data] = []
        var stored: [ChatItem.StoredFile] = []
        var files: [WireMessage.File] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue,
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
            let name = Self.uniqueName(url.lastPathComponent, among: files.map(\.name))
            files.append(.init(name: name, size: data.count))
            attachments.append(data)
        }
        guard !files.isEmpty else {
            lastError = "Folders can't go by Walkie yet. Zip it first, or use a Cloud link."
            return false
        }
        let total = attachments.reduce(0) { $0 + $1.count }
        guard total < maxMessage - 64 * 1024 else {
            lastError = "That's more than your server takes in one message (\(ByteCountFormatter.string(fromByteCount: Int64(maxMessage), countStyle: .file))). Use a Cloud link instead."
            return false
        }
        // Our copies, all or none: a message whose files didn't all save would go again short.
        for (file, data) in zip(files, attachments) {
            guard let path = try? disk.store(data, box: contact.box, folder: message.id, name: file.name) else {
                try? FileManager.default.removeItem(at: disk.url(forMedia: "\(WalkieDisk.safeName(contact.box))/\(WalkieDisk.safeName(message.id))"))
                lastError = disk.ownsMailbox ? "Those files couldn't be saved here." : "Walkie is running in another copy of XNotch. Send from that one."
                return false
            }
            stored.append(.init(name: file.name, size: data.count, path: path))
        }
        message.files = files
        let item = ChatItem(id: message.id, fromMe: true, at: message.at, kind: .files, files: stored, delivery: .sending)
        append(item, to: contact.box)
        deliver(message, attachments: attachments, to: contact, item: item.id)
        return true
    }

    func sendText(_ text: String, to contact: Contact) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var message = WireMessage(kind: .text)
        message.text = String(trimmed.prefix(4_000))
        let item = ChatItem(id: message.id, fromMe: true, at: message.at, kind: .text, text: message.text, delivery: .sending)
        append(item, to: contact.box)
        deliver(message, to: contact, item: item.id)
    }

    func sendTodo(_ text: String, remindAt: Date?, to contact: Contact) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var message = WireMessage(kind: .todo)
        message.text = String(trimmed.prefix(500))
        message.remindAt = remindAt
        let item = ChatItem(id: message.id, fromMe: true, at: message.at, kind: .todo, text: message.text,
                            remindAt: remindAt, done: false, delivery: .sending)
        append(item, to: contact.box)
        deliver(message, to: contact, item: item.id)
    }

    /// Ticks a to-do they handed us, and tells them.
    func toggleTodo(_ item: ChatItem, of contact: Contact) {
        let done = !(item.done ?? false)
        mutate(item.id, in: contact.box) { $0.done = done }
        if done { reminderTimers[item.id]?.invalidate() }
        var message = WireMessage(kind: .todoDone)
        message.ref = item.id
        message.done = done
        deliver(message, to: contact, item: nil)
    }

    /// Lets them see we're talking to them, before the note arrives.
    func signalTalking(_ active: Bool, to contact: Contact) {
        guard let client = WalkieClient(server: contact.server) else { return }
        var message = WireMessage(kind: .talking)
        message.active = active
        let identity = identity, box = mailbox.box
        Task.detached {
            guard let body = try? WireCodec.encode(message),
                  let sealed = try? WalkieCrypto.seal(body, from: identity, senderBox: box, to: contact.keys,
                                                      recipientBox: contact.box) else { return }
            try? await client.signal(sealed, to: contact.box, postToken: contact.postToken)
        }
    }

    func retry(_ item: ChatItem, to contact: Contact, quiet: Bool = false) {
        // Only what's failed right now: a second tap, or the automatic retry, doesn't send it twice.
        guard let item = chats[contact.box]?.first(where: { $0.id == item.id && $0.fromMe }), item.delivery == .failed else {
            return
        }
        if !quiet {
            gaveUp.remove(item.id)
            failedTries[item.id] = nil
            nextTry[item.id] = nil
        }
        mutate(item.id, in: contact.box) { $0.delivery = .sending }
        var message = WireMessage(kind: WireMessage.Kind(rawValue: item.kind.rawValue) ?? .text, id: item.id, at: item.at)
        message.text = item.text
        message.duration = item.duration
        message.levels = item.levels
        message.remindAt = item.remindAt
        // Its files are read when its turn comes, not now: a backlog of big ones
        // doesn't all sit in memory while they wait in line.
        let disk = disk
        let audio = item.audio, files = item.files, kind = item.kind
        let load: () -> Loaded? = {
            if kind == .voice {
                guard let audio, let data = try? Data(contentsOf: disk.url(forMedia: audio)) else { return nil }
                return Loaded(files: nil, data: [data])
            }
            if kind == .files {
                // All of them, or it doesn't go: never send it short.
                let data = (files ?? []).compactMap { try? Data(contentsOf: disk.url(forMedia: $0.path)) }
                guard let files, !files.isEmpty, data.count == files.count else { return nil }
                return Loaded(files: zip(files, data).map { .init(name: $0.0.name, size: $0.1.count) }, data: data)
            }
            return Loaded(files: nil, data: [])
        }
        deliver(message, load: load, to: contact, item: item.id, quiet: quiet)
    }

    /// A resend's files, read from disk when it's about to go.
    private struct Loaded {
        var files: [WireMessage.File]?
        var data: [Data]
    }

    /// Sends the server refused for good (too big, not allowed): only the retry button sends these again.
    @ObservationIgnored private var gaveUp: Set<String> = []
    /// Failed posts in a row, per message, and when one that keeps failing may go again.
    @ObservationIgnored private var failedTries: [String: Int] = [:]
    @ObservationIgnored private var nextTry: [String: Date] = [:]

    /// Sends again what didn't go out, on each connect and catch-up. The same id goes again,
    /// so a copy that did arrive after all is recognised on their side.
    private func retryFailed() {
        guard !samples else { return }
        for contact in contacts where contact.accepted { retryFailed(to: contact) }
    }

    /// In order, so they arrive in the order they were written. `before`: only those
    /// written before that one (which is about to go itself).
    private func retryFailed(to contact: Contact, before: String? = nil) {
        // Only recent ones go by themselves: a message from days ago would land as news.
        let now = Date(), recent = now.addingTimeInterval(-24 * 3600)
        for item in chats[contact.box] ?? [] {
            if item.id == before { break }
            guard item.fromMe, item.delivery == .failed, !gaveUp.contains(item.id), item.at > recent else { continue }
            // One that keeps failing (a big upload a proxy cuts off) no longer holds the
            // line: it goes again on its own schedule, less often each time, rather than
            // in front of every new message.
            if failedTries[item.id, default: 0] >= 2, before != nil || (nextTry[item.id] ?? .distantPast) > now { continue }
            retry(item, to: contact, quiet: true)
        }
    }

    /// Posts to each contact go one after another, so they arrive in the order they
    /// were sent. Each says whether it went.
    @ObservationIgnored private var outbox: [String: Task<Bool, Never>] = [:]

    private func deliver(_ message: WireMessage, attachments: [Data] = [], load: (() -> Loaded?)? = nil,
                         to contact: Contact, item: String?, quiet: Bool = false, onSent: ((Bool) -> Void)? = nil) {
        if samples {
            // Nobody on the other end: just mark it sent, a beat later.
            if let item {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    self?.mutate(item, in: contact.box) { $0.delivery = .sent }
                }
            }
            return
        }
        guard let client = WalkieClient(server: contact.server), disk.ownsMailbox else {
            onSent?(false)
            if let item { mutate(item, in: contact.box) { $0.delivery = .failed } }
            if !disk.ownsMailbox, !quiet { lastError = "Walkie is running in another copy of XNotch. Send from that one." }
            return
        }
        // From you (a new message, a Retry tap): what didn't go out before it goes first,
        // so it isn't overtaken.
        if let item, !quiet { retryFailed(to: contact, before: item) }
        var message = message
        if !contact.knowsUs { message.intro = try? WireMessage.Introduction(card: ownCard().base64, postToken: mailbox.postToken.hex) }
        let identity = identity, box = mailbox.box
        let before = outbox[contact.box]
        let sending = Task { () -> Bool in
            guard await before?.value ?? true else {
                // The one before didn't go: going now would overtake it. This goes again
                // after it, in order, with the next retry.
                if let item { mutate(item, in: contact.box) { $0.delivery = .failed } }
                onSent?(false)
                return false
            }
            var attachments = attachments
            if let load {
                guard let loaded = load() else {
                    // Its files are gone from this Mac: it can't go again. That's no reason
                    // to hold back what comes after it.
                    if let item {
                        mutate(item, in: contact.box) { $0.delivery = .failed }
                        gaveUp.insert(item)
                    }
                    return true
                }
                if let files = loaded.files { message.files = files }
                attachments = loaded.data
            }
            let ready = message
            do {
                let sealed = try await Task.detached(priority: .userInitiated) { () throws -> Data in
                    let body = try WireCodec.encode(ready, attachments: attachments)
                    return try WalkieCrypto.seal(body, from: identity, senderBox: box, to: contact.keys, recipientBox: contact.box)
                }.value
                try await client.post(sealed, to: contact.box, postToken: contact.postToken)
                if let item {
                    mutate(item, in: contact.box) { if $0.delivery == .sending { $0.delivery = .sent } }
                    failedTries[item] = nil
                    nextTry[item] = nil
                }
                if let onSent {
                    onSent(true)
                } else {
                    update(contact.box) { $0.lastActivity = Date() }
                }
                return true
            } catch {
                log.error("walkie send failed: \(error.localizedDescription, privacy: .public)")
                // Their server is gone, or doesn't know them: maybe they moved.
                if Self.suggestsMove(error) { relocate(contact) }
                if let item {
                    mutate(item, in: contact.box) { $0.delivery = .failed }
                    // Too big: sending it again won't change that, so it waits for the button.
                    // Everything else may pass (a server restarting, a proxy with no backend
                    // for a minute, a body cut off on the way): it goes again by itself.
                    if case WalkieClient.Failure.server(413, _) = error {
                        gaveUp.insert(item)
                        // Given up on, it no longer holds back what's queued behind it.
                        if let onSent { onSent(false) } else if !quiet { lastError = error.localizedDescription }
                        return true
                    }
                }
                if let onSent {
                    // Quiet: it goes again on the next connect.
                    onSent(false)
                } else if !quiet {
                    lastError = error.localizedDescription
                }
                // The first failure holds back what's behind it, to keep the order. One
                // that fails again and again (an upload too big for a proxy to wait for,
                // say) keeps being retried but stops holding the line.
                guard let item else { return false }
                failedTries[item, default: 0] += 1
                let tries = failedTries[item, default: 0]
                // 2 min, 4, 8 … up to an hour between tries once it keeps failing.
                nextTry[item] = Date().addingTimeInterval(min(60 * pow(2, Double(tries)), 3600))
                return tries >= 2
            }
        }
        outbox[contact.box] = sending
        Task {
            await sending.value
            if outbox[contact.box] == sending { outbox[contact.box] = nil }
        }
    }

    // MARK: Receiving

    private func fetchAll() {
        guard running, let client else { return }
        let attempt = connection
        Task {
            guard let waiting = try? await client.waiting(mailbox), attempt == connection, running else { return }
            lastCatchUp = Date()
            // Kept ones the server has since let go (after its retention) are gone for good.
            let onServer = Set(waiting.map(\.id))
            // While the old server is still read after a move, some kept ones live there.
            if defaults.string(forKey: "previousServer") == nil, kept.keys.contains(where: { !onServer.contains($0) }) {
                kept = kept.filter { onServer.contains($0.key) }
                disk.saveKept(kept)
            }
            enqueue(waiting.map(\.id))
        }
    }

    private func fetch(_ id: String) {
        enqueue([id])
    }

    @ObservationIgnored private var drainingPrevious = false

    /// After a move to a new server, the old mailbox is read for a week: contacts who
    /// haven't heard about the move post there meanwhile.
    private func drainPrevious() {
        guard running, disk.ownsMailbox, !drainingPrevious, let old = defaults.string(forKey: "previousServer") else { return }
        let until = defaults.object(forKey: "previousServerUntil") as? Date ?? .distantPast
        guard until > Date(), let oldClient = WalkieClient(server: old), oldClient.baseURL != client?.baseURL else {
            defaults.removeObject(forKey: "previousServer")
            defaults.removeObject(forKey: "previousServerUntil")
            return
        }
        drainingPrevious = true
        let identity = identity, mailbox = mailbox, attempt = connection
        Task {
            defer { drainingPrevious = false }
            guard let waiting = try? await oldClient.waiting(mailbox) else { return }
            for id in waiting.map(\.id).sorted() {
                guard attempt == connection, running else { return }
                guard !skipped.contains(id), kept[id].map({ contact($0) != nil }) ?? true else { continue }
                switch await process(id, client: oldClient, identity: identity, mailbox: mailbox, attempt: attempt,
                                     fromOldServer: true) {
                case .done: break
                case .skip: skipped.insert(id)
                case .keep(let sender):
                    kept[id] = sender
                    if !samples { disk.saveKept(kept) }
                case .later: return
                }
            }
        }
    }

    @ObservationIgnored private var relocating: [String: Date] = [:]

    /// Unreachable, or their server doesn't know the mailbox.
    private static func suggestsMove(_ error: Error) -> Bool {
        if error is URLError { return true }
        if case WalkieClient.Failure.server(let code, _) = error { return code == 404 || code == 401 }
        return false
    }

    /// Posting to them failed: they may have moved to our server without our hearing
    /// of it. Our server hands their card to us (we have their send token); same keys
    /// only, then the next resend goes there.
    private func relocate(_ contact: Contact) {
        guard let ours = client, ours.baseURL.absoluteString != contact.server,
              relocating[contact.box].map({ Date().timeIntervalSince($0) > 600 }) ?? true else { return }
        relocating[contact.box] = Date()
        Task {
            guard let encoded = try? await ours.card(box: contact.box, postToken: contact.postToken),
                  let signed = WalkieCrypto.SignedCard(base64: encoded),
                  let card = try? signed.open(expecting: contact.keys.fingerprint), card.box == contact.box,
                  let current = self.contact(contact.box) else { return }
            upsert(card: card, postToken: current.postToken, verified: false, accepted: false, knowsUs: current.knowsUs,
                   fromServer: true)
        }
    }

    private func enqueue(_ ids: [String]) {
        var added = false
        for id in ids where !inbox.contains(id) && !skipped.contains(id) && kept[id].map({ contact($0) != nil }) ?? true {
            inbox.append(id)
            added = true
        }
        // Server ids start with the arrival time, so this is arrival order.
        if added { inbox.sort() }
        drain()
    }

    /// Fetch, open, save, and only then delete from the server, one message at a
    /// time. A message that can't be fetched or saved right now stays first in line
    /// (and on the server) until the next nudge: a new message, a reconnect, or the
    /// regular catch-up.
    private func drain() {
        guard running, disk.ownsMailbox, !inbox.isEmpty, let client else { return }
        drainWork?.cancel()
        drainWork = nil
        guard !draining else {
            // Picked up when the one running now finishes.
            drainAgain = true
            return
        }
        draining = true
        drainAgain = false
        let identity = identity, mailbox = mailbox, attempt = connection
        Task {
            defer {
                draining = false
                if drainAgain { drain() }
            }
            while let id = inbox.first {
                // Stopped, or reconnected since this started: a reconnected one carries on fresh.
                guard attempt == connection, running else {
                    if running { drainAgain = true }
                    return
                }
                switch await process(id, client: client, identity: identity, mailbox: mailbox, attempt: attempt) {
                case .done: drainDelay = 5
                case .skip:
                    skipped.insert(id)
                case .keep(let sender):
                    kept[id] = sender
                    if !samples { disk.saveKept(kept) }
                case .later:
                    // Reconnected or stopped meanwhile: not a failure, and the new
                    // connection's own drain request stands.
                    guard attempt == connection, running else {
                        if running { drainAgain = true }
                        return
                    }
                    drainAgain = false
                    // Throttled or offline: try again by itself, a little later each time.
                    let delay = drainDelay
                    drainDelay = min(drainDelay * 2, 60)
                    // One waiting retry at a time, however many nudges come meanwhile.
                    drainWork?.cancel()
                    let work = DispatchWorkItem { [weak self] in
                        guard let self, attempt == self.connection else { return }
                        self.drain()
                    }
                    drainWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
                    return
                }
                inbox.removeAll { $0 == id }
            }
        }
    }

    private enum Outcome: Equatable {
        /// Saved, already had, or unreadable: delete it from the server.
        case done
        /// Leave it on the server and move on: from this box, whom we don't know.
        case keep(sender: String)
        /// Couldn't fetch or save it right now: try again on the next nudge.
        case later
        /// Won't save for now: leave it on the server, move on, try again next connect.
        case skip
    }

    private func process(_ id: String, client: WalkieClient, identity: WalkieCrypto.Identity,
                         mailbox: MailboxKeys, attempt: Int, fromOldServer: Bool = false) async -> Outcome {
        let sealed: Data
        do {
            sealed = try await client.fetch(id, from: mailbox)
        } catch WalkieClient.Failure.server(404, _) {
            if kept.removeValue(forKey: id) != nil, !samples { disk.saveKept(kept) }
            return .done
        } catch {
            log.error("walkie: couldn't fetch a message: \(error.localizedDescription, privacy: .public)")
            return .later
        }
        let opened = await Task.detached { try? WalkieCrypto.open(sealed, as: identity, recipientBox: mailbox.box) }.value
        // Stopped while it downloaded: leave it on the server for whoever runs next.
        guard attempt == connection, running else { return .later }
        if let opened {
            let outcome = receive(opened, serverID: id, fromOldServer: fromOldServer)
            if outcome == .later {
                // Couldn't be saved here. After a few tries step past it, leaving it on
                // the server for the next connect: one message that won't save mustn't
                // hold up all the rest.
                saveFailures[id, default: 0] += 1
                guard saveFailures[id, default: 0] >= 3 else { return .later }
                log.error("walkie: skipping a message that couldn't be saved, for now")
                saveFailures[id] = nil
                return .skip
            }
            guard outcome == .done else { return outcome }
        } else {
            // Anything that failed to open never will.
            log.error("walkie: dropped a message that didn't open")
        }
        // If this fails it comes again, and is recognised as already applied.
        try? await client.delete(id, from: mailbox)
        if kept.removeValue(forKey: id) != nil, !samples { disk.saveKept(kept) }
        return .done
    }

    /// Checks who sent it and applies it. Unknown senders need a valid introduction.
    private func receive(_ opened: WalkieCrypto.Opened, serverID: String, fromOldServer: Bool = false) -> Outcome {
        // Nobody else writes as us.
        guard opened.senderBox != mailbox.box else { return .done }
        // Someone we know: check it's really them before reading anything they sent.
        if let known = contact(opened.senderBox), !opened.verify(with: known.keys) {
            log.error("walkie: dropped a message with a bad signature")
            return .done
        }
        guard let (message, attachments) = try? WireCodec.decode(opened.body) else { return .done }
        // Had it already (its delete failed): nothing to redo, not even its introduction,
        // which could bring back someone just declined.
        if appliedSet.contains("\(opened.senderBox):\(message.id)") { return .done }
        var sender = contact(opened.senderBox)
        let introduced = sender == nil
        if sender == nil {
            // They think we know them (we removed them, or lost our contacts): keep it
            // for when they're back rather than throw it away.
            guard let intro = message.intro else {
                // Plenty kept already: let this one go rather than fill their mailbox.
                return kept.count < Self.keptLimit ? .keep(sender: opened.senderBox) : .done
            }
            guard let signed = WalkieCrypto.SignedCard(base64: intro.card),
                  let card = try? signed.open(), card.box == opened.senderBox, opened.verify(with: card.keys),
                  let token = Data(hex: intro.postToken), token.count == 32 else { return .done }
            upsert(card: card, postToken: token, verified: false, accepted: false, knowsUs: true)
            sender = contact(opened.senderBox)
        }
        guard let contact = sender, opened.verify(with: contact.keys) else {
            log.error("walkie: dropped a message with a bad signature")
            return .done
        }
        if fromOldServer {
            // They wrote to where we were: they don't know where we are now. Our card
            // goes along with what we send next, and our menu bar news goes now.
            if contact.knowsUs || contact.toldMenuBar != nil {
                update(contact.box) {
                    $0.knowsUs = false
                    $0.toldMenuBar = nil
                }
                tellMenuBar()
            }
        } else if !contact.knowsUs {
            update(contact.box) { $0.knowsUs = true }
        }
        // A fresh intro refreshes their name, picture and server.
        if !introduced, let intro = message.intro, let signed = WalkieCrypto.SignedCard(base64: intro.card),
           let card = try? signed.open(expecting: contact.keys.fingerprint), card.box == contact.box,
           let token = Data(hex: intro.postToken), token.count == 32 {
            upsert(card: card, postToken: token, verified: false, accepted: false, knowsUs: true)
            // They introduce themselves again, so they lost us (removed and re-added,
            // say) and with it what we told them about our menu bar: tell them again.
            if contact.toldMenuBar != nil {
                update(contact.box) { $0.toldMenuBar = nil }
                tellMenuBar()
            }
        }
        return apply(message, attachments: attachments, from: contact, serverID: serverID) ? .done : .later
    }

    private func apply(_ message: WireMessage, attachments: [Data], from contact: Contact, serverID: String) -> Bool {
        let box = contact.box
        // Their files go in a folder named by the server's id for the message, not the
        // id they chose: theirs could be made to match (case, dots) one of ours.
        let folder = "in-" + serverID
        let key = "\(box):\(message.id)"
        // Ours too: a message reusing one of our ids would get mixed up with it (and its files).
        if appliedSet.contains(key) || chats[box]?.contains(where: { $0.id == message.id }) == true {
            return true
        }
        var item: ChatItem
        switch message.kind {
        case .talking, .live:
            return true
        case .menuBar:
            // Older news that arrived late doesn't undo newer.
            if contact.menuBarNewsAt.map({ message.at >= $0 }) ?? true {
                update(box) {
                    $0.hasUsInMenuBar = message.active ?? false
                    $0.menuBarNewsAt = message.at
                }
            }
            remember(key)
            return true
        case .todoDone:
            guard let ref = message.ref else { return true }
            mutate(ref, in: box) { if $0.fromMe { $0.done = message.done ?? true } }
            remember(key)
            return true
        case .voice:
            guard let audio = attachments.first else { return true }
            guard let path = try? disk.store(audio, box: box, folder: folder, name: "voice.m4a") else { return false }
            // Whatever number they sent, a sane length: the views turn it into an Int.
            let duration = message.duration.map { $0.isFinite ? min(max($0, 0), 24 * 3600) : 0 }
            item = ChatItem(id: message.id, fromMe: false, at: message.at, kind: .voice, text: message.text,
                            duration: duration, levels: message.levels.map { Array($0.prefix(10_000)) }, audio: path,
                            heard: false)
        case .files:
            var stored: [ChatItem.StoredFile] = []
            for (file, data) in zip(message.files ?? [], attachments) {
                // Two files of the same name both arrive, rather than one over the other.
                let name = Self.uniqueName(WalkieDisk.safeName(file.name), among: stored.map(\.name))
                // All or nothing: a half-saved message is tried again whole.
                guard let path = try? disk.store(data, box: box, folder: folder, name: name) else { return false }
                stored.append(.init(name: name, size: data.count, path: path))
            }
            item = ChatItem(id: message.id, fromMe: false, at: message.at, kind: .files, files: stored)
        case .text:
            item = ChatItem(id: message.id, fromMe: false, at: message.at, kind: .text, text: message.text)
        case .todo:
            item = ChatItem(id: message.id, fromMe: false, at: message.at, kind: .todo, text: message.text,
                            remindAt: message.remindAt, done: false)
        }
        // Nothing to show (an empty text, a files message without files): nothing to count.
        guard item.hasContent else {
            remember(key)
            return true
        }
        // At the bottom, in the order it arrived, where it's seen: placed by its time it
        // could land above what's on screen and look like it never came. (Both sides
        // send and receive one at a time, so arrival order is sending order.) A clock
        // ahead of ours can't put it in the future.
        item.at = min(item.at, Date())
        let before = chats[box]
        guard append(item, to: box, durable: true) else {
            // Not on disk: leave it on the server and try again, rather than have it
            // vanish at the next launch.
            chats[box] = before
            return false
        }
        if item.kind == .files, filesToTray, contact.accepted {
            onFilesReceived?((item.files ?? []).map { disk.url(forMedia: $0.path) })
        }
        // A note ends their "talking"; a live talk goes on until it ends.
        if !talkingLive.contains(box) { setTalking(box, false) }
        unread[box, default: 0] += 1
        saveUnread()
        update(box) { $0.lastActivity = Date() }
        if item.kind == .todo, contact.accepted { scheduleReminder(item, box: box) }
        if item.kind == .voice, autoPlay, contact.accepted, !isQuiet(), let audio = item.audio {
            player.enqueue(item.id, url: disk.url(forMedia: audio), box: box)
        }
        if contact.accepted { onIncoming?(self.contact(box) ?? contact, item) }
        remember(key)
        return true
    }

    private func remember(_ key: String) {
        guard appliedSet.insert(key).inserted else { return }
        applied.append(key)
        if applied.count > 4_000 {
            for old in applied.prefix(applied.count - 4_000) { appliedSet.remove(old) }
            applied.removeFirst(applied.count - 4_000)
        }
        if !samples { disk.saveApplied(applied) }
    }

    private func handleSignal(_ data: Data) {
        if LiveFrame.isFrame(data) {
            livePlayer.receive(data)
            return
        }
        let identity = identity, box = mailbox.box
        guard let opened = try? WalkieCrypto.open(data, as: identity, recipientBox: box),
              let contact = contact(opened.senderBox), contact.accepted, opened.verify(with: contact.keys),
              let (message, _) = try? WireCodec.decode(opened.body),
              abs(message.at.timeIntervalSinceNow) < 120 else { return }
        if !online.contains(contact.box) { online.insert(contact.box) }
        switch message.kind {
        case .talking:
            setTalking(contact.box, message.active ?? false)
        case .live:
            guard let ref = message.ref, let session = Data(hex: ref), session.count == LiveFrame.sessionBytes else { return }
            // No key: not a talk, but their answer to ours. They hear us.
            guard let key = message.key else {
                if liveSessions[contact.box] == session {
                    liveHeard[contact.box] = Date()
                    deaf[contact.box] = nil
                    if !answersLive.contains(contact.box) { answersLive.insert(contact.box) }
                }
                return
            }
            // Only someone in your menu bar plays out loud; anyone else stays quiet.
            guard contact.isInMenuBar, key.count == 32 else { return }
            if contact.hasUsInMenuBar != true { update(contact.box) { $0.hasUsInMenuBar = true } }
            // Shown live only while it plays: not for a late repeat of a talk that ended.
            if livePlayer.begin(session: session, key: key, box: contact.box) {
                setTalking(contact.box, true, live: true)
                answerLive(session, to: contact)
            }
        default:
            break
        }
    }

    /// Their face ripples while they talk to you; a live talk also says so in the notch.
    @ObservationIgnored private(set) var talkingLive: Set<String> = []

    private func setTalking(_ box: String, _ active: Bool, live: Bool = false) {
        talkingExpiry[box]?.cancel()
        talkingExpiry[box] = nil
        if active, live { talkingLive.insert(box) } else if !active { talkingLive.remove(box) }
        if active {
            // A lost "stopped" signal doesn't leave them talking forever. Armed again on
            // every signal (a live talk repeats its own), so it runs from the last one.
            let work = DispatchWorkItem { [weak self] in self?.setTalking(box, false) }
            talkingExpiry[box] = work
            DispatchQueue.main.asyncAfter(deadline: .now() + VoiceRecorder.maxDuration + 10, execute: work)
        }
        guard active != talking.contains(box) else { return }
        if active { talking.insert(box) } else { talking.remove(box) }
        if let contact = contact(box) { onTalking?(contact, active) }
    }

    func markHeard(_ id: String) {
        for (box, items) in chats {
            guard let index = items.firstIndex(where: { $0.id == id && !$0.fromMe }) else { continue }
            if items[index].heard != true {
                chats[box]?[index].heard = true
                if !samples { disk.saveLater(chats[box] ?? [], for: box) }
            }
            return
        }
    }

    // MARK: Chats

    /// False when it couldn't be saved; it's in memory either way. `durable`: saved
    /// before this returns, for a message whose server copy goes once it's on disk.
    /// Otherwise it's written in the background.
    @discardableResult
    private func append(_ item: ChatItem, to box: String, durable: Bool = false) -> Bool {
        var chat = chats[box] ?? []
        chat.append(item)
        // Plenty for a notch; older lines go, their files stay on disk until the contact is removed.
        if chat.count > Self.chatLimit { chat.removeFirst(chat.count - Self.chatLimit) }
        chats[box] = chat
        if samples { return true }
        guard durable else {
            disk.saveLater(chat, for: box)
            return disk.ownsMailbox
        }
        return disk.save(chat, for: box)
    }

    static let chatLimit = 400

    private func mutate(_ id: String, in box: String, _ change: (inout ChatItem) -> Void) {
        guard let index = chats[box]?.firstIndex(where: { $0.id == id }), var item = chats[box]?[index] else { return }
        change(&item)
        guard item != chats[box]?[index] else { return }
        chats[box]?[index] = item
        if !samples { disk.saveLater(chats[box] ?? [], for: box) }
    }

    func mediaURL(_ path: String) -> URL { disk.url(forMedia: path) }

    /// "a.txt", then "a 2.txt", "a 3.txt"…: names are case-insensitive on disk.
    /// Always a safe name (`WalkieDisk.safeName`), so storing it doesn't change it again.
    static func uniqueName(_ name: String, among taken: [String]) -> String {
        let name = WalkieDisk.safeName(name)
        let used = Set(taken.map { $0.lowercased() })
        guard used.contains(name.lowercased()) else { return name }
        // Split the way `safeName` does: a long "extension" is part of the name.
        var ext = (name as NSString).pathExtension, stem = (name as NSString).deletingPathExtension
        if ext.utf8.count > 16 { (ext, stem) = ("", name) }
        for n in 2... {
            let candidate = WalkieDisk.safeName(stem, suffix: " \(n)" + (ext.isEmpty ? "" : ".\(ext)"))
            if !used.contains(candidate.lowercased()) { return candidate }
        }
        return name
    }

    // MARK: Reminders

    private func scheduleReminders() {
        // Only from people you said yes to, as when they arrived.
        for (box, items) in chats where contact(box)?.accepted == true {
            for item in items where item.kind == .todo && !(item.done ?? false) && !item.fromMe {
                scheduleReminder(item, box: box)
            }
        }
    }

    private func scheduleReminder(_ item: ChatItem, box: String) {
        guard let at = item.remindAt, at > Date().addingTimeInterval(-60) else { return }
        reminderTimers[item.id]?.invalidate()
        let timer = Timer(fire: max(at, Date().addingTimeInterval(1)), interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, let current = self.chats[box]?.first(where: { $0.id == item.id }),
                      !(current.done ?? false) else { return }
                self.onReminder?(self.contact(box), current)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        reminderTimers[item.id] = timer
    }

    enum StoreError: LocalizedError {
        case ownInvite, badCard, keysChanged

        var errorDescription: String? {
            switch self {
            case .ownInvite: "That's your own invite. Send it to someone else."
            case .badCard: "That invite's card didn't check out. Ask for a new invite."
            case .keysChanged: "You already have this person with different keys. Remove them first, then add them again."
            }
        }
    }
}

#if DEBUG
// MARK: Demo

/// Scripted state for recordings and previews: no Keychain, no server.
extension WalkieStore {
    static func demo(directory: URL) throws -> WalkieStore {
        let defaults = UserDefaults(suiteName: "dev.levi.XNotch.walkie.demo") ?? .standard
        defaults.removePersistentDomain(forName: "dev.levi.XNotch.walkie.demo")
        let store = WalkieStore(defaults: defaults, directory: directory, log: Logger(subsystem: "walkie", category: "demo"),
                                identity: try .generate(), mailbox: .generate())
        store.status = .online
        return store
    }

    func demoSet(contacts: [Contact]) { self.contacts = contacts }
    func demoSet(online: Set<String>) { self.online = online }
    func demoSet(status: Status) { self.status = status }
    func demoSet(talking: Set<String>) { self.talking = talking }
    func demoSet(liveTo: Set<String>) { self.liveTo = liveTo }
    func demoSet(lastSeen: [String: Date]) { self.lastSeen = lastSeen }
    func demoSet(unread: [String: Int]) { self.unread = unread }
    func demoSet(chat: [ChatItem], for box: String) { chats[box] = chat }
    func demoAppend(_ item: ChatItem, to box: String) { chats[box, default: []].append(item) }
    func demoUpdate(_ id: String, in box: String, _ change: (inout ChatItem) -> Void) {
        guard let index = chats[box]?.firstIndex(where: { $0.id == id }) else { return }
        change(&chats[box]![index])
    }
}
#endif

/// The listeners of a live talk, read on the microphone's queue for every frame and
/// trimmed on the main thread when one stops hearing it.
final class LiveTargets: @unchecked Sendable {
    struct Listener: Sendable {
        let contact: Contact
        let client: WalkieClient
        let session: Data
        let key: SymmetricKey
    }

    private let lock = NSLock()
    private var listeners: [Listener]

    init(_ listeners: [Listener]) {
        self.listeners = listeners
    }

    var current: [Listener] {
        lock.lock()
        defer { lock.unlock() }
        return listeners
    }

    func remove(_ box: String) {
        lock.lock()
        defer { lock.unlock() }
        listeners.removeAll { $0.contact.box == box }
    }
}
