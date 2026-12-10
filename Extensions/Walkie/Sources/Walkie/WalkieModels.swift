import Foundation
import Security

/// Someone in the notch.
struct Contact: Codable, Identifiable, Equatable, Sendable {
    /// Their mailbox.
    var box: String
    var server: String
    var postToken: Data
    var name: String
    var avatar: Data?
    var keys: WalkieCrypto.PublicKeys
    /// Their keys came with a fingerprint we trust (an invite), or the two of
    /// you compared safety numbers.
    var verified: Bool
    /// False while they wrote first and you haven't said yes.
    var accepted: Bool
    /// They have our card and send token, so we stop sending them along.
    var knowsUs: Bool
    var addedAt: Date
    var lastActivity: Date
    /// In your menu bar: the people you work with right now. Nil, from
    /// before there was a choice, means yes.
    var inMenuBar: Bool?
    /// They have you in their menu bar too, as they last told you.
    var hasUsInMenuBar: Bool?
    /// What we last told them about our menu bar; nil when we never did.
    var toldMenuBar: Bool?
    /// When they sent the menu bar news we went by, so older news arriving late can't undo it.
    var menuBarNewsAt: Date?
    /// When the card we went by was made, so an older one (still on a server they left)
    /// can't put back their old address.
    var cardCreated: Date?

    var id: String { box }
    var isInMenuBar: Bool { accepted && (inMenuBar ?? true) }
    /// Both of you have the other in the menu bar: you can talk live.
    var isLive: Bool { isInMenuBar && hasUsInMenuBar == true }
    var firstName: String { name.split(separator: " ").first.map(String.init) ?? name }
}

/// A line in a conversation.
struct ChatItem: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case voice, files, text, todo }
    enum Delivery: String, Codable, Sendable { case sending, sent, heard, failed }

    struct StoredFile: Codable, Equatable, Sendable, Identifiable {
        var name: String
        var size: Int
        /// Relative to the extension's media directory.
        var path: String
        var id: String { path }
    }

    var id: String
    var fromMe: Bool
    var at: Date
    var kind: Kind
    var text: String?
    var duration: Double?
    var levels: [UInt8]?
    /// Voice: the audio, relative to the media directory.
    var audio: String?
    var files: [StoredFile]?
    var remindAt: Date?
    var done: Bool?
    var delivery: Delivery?
    /// Incoming voice notes: played at least once.
    var heard: Bool?
}

/// The Mac's own Walkie secrets, in the login Keychain as one item.
struct OwnSecrets: Codable, Sendable {
    var seeds: Data
    var mailbox: MailboxKeys
}

enum WalkieKeychain {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "dev.levi.XNotch.walkie",
        kSecAttrAccount as String: "identity"
    ]

    enum ReadError: LocalizedError {
        case unavailable(OSStatus)

        var errorDescription: String? {
            "Walkie couldn't read its keys from the Keychain (\(Self.code(self))). Unlock the Keychain and switch Walkie off and on."
        }

        private static func code(_ error: ReadError) -> OSStatus {
            switch error { case .unavailable(let status): status }
        }
    }

    /// `nil` only when there are no keys yet. Any other failure throws, so a
    /// locked or busy Keychain never leads to new keys replacing the old ones.
    static func read() throws -> OwnSecrets? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let secrets = try? JSONDecoder().decode(OwnSecrets.self, from: data) else {
            throw ReadError.unavailable(status)
        }
        return secrets
    }

    /// Walkie's own access token, when it doesn't share Cloud Links'.
    static func ownToken() -> String {
        var lookup = tokenQuery
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func writeOwnToken(_ token: String) {
        SecItemDelete(tokenQuery as CFDictionary)
        guard !token.isEmpty else { return }
        var item = tokenQuery
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrLabel as String] = "XNotch Walkie server token"
        SecItemAdd(item as CFDictionary, nil)
    }

    private static let tokenQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "dev.levi.XNotch.walkie",
        kSecAttrAccount as String: "api-token"
    ]

    @discardableResult
    static func write(_ secrets: OwnSecrets) -> Bool {
        guard let data = try? JSONEncoder().encode(secrets) else { return false }
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrLabel as String] = "XNotch Walkie keys"
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func delete() {
        SecItemDelete(query as CFDictionary)
    }

    /// Cloud Links' token, so Walkie works with the same server out of the box.
    static func cloudToken() -> String? {
        let lookup: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "dev.levi.XNotch.cloud",
            kSecAttrAccount as String: "api-token",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// An exclusive `flock` on a file; the kernel lets go if the process dies.
final class MailboxLock: @unchecked Sendable {
    private var fd: Int32 = -1

    var held: Bool { fd >= 0 }

    func acquire(_ path: String) -> Bool {
        if fd >= 0 { return true }
        let opened = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard opened >= 0 else { return false }
        guard flock(opened, LOCK_EX | LOCK_NB) == 0 else {
            close(opened)
            return false
        }
        fd = opened
        return true
    }

    func release() {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }

    deinit { release() }
}

/// Decodes to nil instead of failing the array around it.
private struct Lenient<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

/// Plain JSON files in the extension's directory.
struct WalkieDisk {
    let root: URL
    private let lock = MailboxLock()
    /// Saves that can wait (a delivery tick, a heard note, the contacts) are
    /// encoded and written here, off the main thread, newest snapshot wins.
    private let writer = DiskWriter()

    var media: URL { root.appendingPathComponent("Media", isDirectory: true) }
    private var contactsURL: URL { root.appendingPathComponent("contacts.json") }
    private func chatURL(_ box: String) -> URL {
        root.appendingPathComponent("Chats", isDirectory: true).appendingPathComponent("\(box).json")
    }

    func loadContacts() -> [Contact] {
        load([Contact].self, from: contactsURL)
    }

    /// In the background: nothing waits on the contacts file.
    func save(_ contacts: [Contact]) {
        later(contactsURL) { try? WalkieJSON.encoder.encode(contacts) }
    }

    /// A message still "sending" in the file never got its answer (a quit, a crash,
    /// another copy that stopped): it reads as failed, so it can go again.
    func loadChat(_ box: String) -> [ChatItem] {
        load([ChatItem].self, from: chatURL(box)).map { item in
            var item = item
            if item.delivery == .sending { item.delivery = .failed }
            return item
        }
    }

    /// One entry that doesn't read (written by a newer XNotch, say) is skipped, not
    /// the whole file. A file that doesn't read at all is set aside rather than
    /// overwritten by the next save, so nothing in it is lost.
    private func load<Item: Decodable>(_ type: [Item].Type, from url: URL) -> [Item] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        // Couldn't read it right now: leave it be. (The next save would replace it, but
        // nothing is written without the mailbox lock, and a file we can't read we
        // likely can't write either.)
        guard let data = try? Data(contentsOf: url) else { return [] }
        if let entries = try? WalkieJSON.decoder.decode([Lenient<Item>].self, from: data) {
            let items = entries.compactMap(\.value)
            if items.count == entries.count { return items }
            // Some entries (or all) didn't read: keep a copy of the file as it was
            // before the next save leaves them out.
            setAside(url, copy: !items.isEmpty)
            return items
        }
        setAside(url, copy: false)
        return []
    }

    private func setAside(_ url: URL, copy: Bool) {
        // Only the copy that owns the files moves them; another copy just reads what it can.
        guard lock.held else { return }
        let aside = url.deletingPathExtension().appendingPathExtension("unreadable-\(UUID().uuidString.prefix(8)).json")
        if copy {
            try? FileManager.default.copyItem(at: url, to: aside)
        } else {
            try? FileManager.default.moveItem(at: url, to: aside)
        }
    }

    /// Now, and whether it's on disk: for a message whose server copy is deleted only once it's saved.
    @discardableResult
    func save(_ chat: [ChatItem], for box: String) -> Bool {
        let url = chatURL(box)
        return writer.now(url) { write(try? WalkieJSON.encoder.encode(chat), to: url) }
    }

    /// In the background, for changes nothing waits on: a delivery tick, a heard
    /// note, a message of ours (whose files are already saved).
    func saveLater(_ chat: [ChatItem], for box: String) {
        later(chatURL(box)) { try? WalkieJSON.encoder.encode(chat) }
    }

    /// Everything still waiting goes to disk now.
    func flush() {
        writer.flush()
    }

    private func later(_ url: URL, _ encode: @escaping @Sendable () -> Data?) {
        let lock = lock
        writer.later(url) {
            guard lock.held else { return }
            Self.write(encode(), to: url)
        }
    }

    private var appliedURL: URL { root.appendingPathComponent("applied.json") }

    func loadApplied() -> [String] {
        guard let data = try? Data(contentsOf: appliedURL) else { return [] }
        return (try? JSONDecoder().decode([String].self, from: data)) ?? []
    }

    func saveApplied(_ keys: [String]) {
        later(appliedURL) { try? JSONEncoder().encode(keys) }
    }

    private var keptURL: URL { root.appendingPathComponent("kept.json") }

    /// Message id → sender box, for messages left on the server for someone not in our contacts.
    func loadKept() -> [String: String] {
        guard let data = try? Data(contentsOf: keptURL) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    func saveKept(_ kept: [String: String]) {
        later(keptURL) { try? JSONEncoder().encode(kept) }
    }

    /// Held while this process uses the mailbox. True if it's ours (or already was).
    /// Without it, nothing here is written: another copy of XNotch owns these files.
    func lockMailbox() -> Bool {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return lock.acquire(root.appendingPathComponent("mailbox.lock").path)
    }

    var ownsMailbox: Bool { lock.held }

    /// What's waiting is written first: it was saved while we held the mailbox.
    func unlockMailbox() {
        writer.flush()
        lock.release()
    }

    func removeChat(_ box: String) {
        // Another copy owns these files.
        guard lock.held else { return }
        let url = chatURL(box)
        // A save on its way must not bring the chat back.
        writer.now(url) { try? FileManager.default.removeItem(at: url) }
        try? FileManager.default.removeItem(at: media.appendingPathComponent(box, isDirectory: true))
    }

    func url(forMedia path: String) -> URL {
        media.appendingPathComponent(path)
    }

    /// Writes `data` under the contact's media folder and returns its relative path.
    func store(_ data: Data, box: String, folder: String, name: String) throws -> String {
        guard lock.held else { throw CocoaError(.fileWriteNoPermission) }
        // The folder is a message id, which the sender chose: it gets the same care as a name.
        let safe = Self.safeName(name)
        let relative = "\(Self.safeName(box))/\(Self.safeName(folder))/\(safe)"
        let url = media.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic])
        return relative
    }

    /// Keeps a name to one path component, whatever a sender put in it.
    /// No separators or control characters (NUL included), no leading or trailing
    /// dots, and short enough in UTF-8 bytes for any file system (they allow 255),
    /// keeping the extension. Applying it twice changes nothing.
    static func safeName(_ name: String) -> String {
        let ext = (name as NSString).pathExtension
        let keepsExt = !clean(ext).isEmpty && ext.utf8.count <= 16
        let stem = keepsExt ? (name as NSString).deletingPathExtension : name
        return safeName(stem, suffix: keepsExt ? "." + clean(ext) : "")
    }

    /// `stem` cleaned and cut so `stem + suffix` fits, `suffix` kept whole.
    static func safeName(_ stem: String, suffix: String) -> String {
        let limit = 200 - suffix.utf8.count
        var cut = ""
        for character in clean(stem) {
            guard cut.utf8.count + String(character).utf8.count <= limit else { break }
            cut.append(character)
        }
        cut = cut.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return (cut.isEmpty ? "file" : cut) + suffix
    }

    private static func clean(_ text: String) -> String {
        let unsafe = CharacterSet(charactersIn: "/:").union(.controlCharacters).union(.illegalCharacters)
        return String(String.UnicodeScalarView(text.unicodeScalars.map { unsafe.contains($0) ? "-" : $0 }))
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
    }

    @discardableResult
    private func write(_ data: Data?, to url: URL) -> Bool {
        guard lock.held else { return false }
        return Self.write(data, to: url)
    }

    @discardableResult
    private static func write(_ data: Data?, to url: URL) -> Bool {
        guard let data else { return false }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            return true
        } catch {
            return false
        }
    }
}

/// Writes files on one serial queue, in the order they were asked for. A file
/// asked for again before its turn is written once, with the newest contents,
/// so a burst of changes costs one encode and one write.
final class DiskWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.levi.XNotch.walkie.disk", qos: .utility)
    /// Waiting writes by file. Only touched on `queue`.
    private var waiting: [URL: @Sendable () -> Void] = [:]
    private var order: [URL] = []

    /// Written soon, off the caller's thread.
    func later(_ url: URL, _ write: @escaping @Sendable () -> Void) {
        queue.async {
            if self.waiting.updateValue(write, forKey: url) == nil { self.order.append(url) }
            // A beat for more changes to the same file to fold into this write.
            self.queue.asyncAfter(deadline: .now() + 0.05) { self.writeWaiting() }
        }
    }

    /// Runs `work` on the queue now and waits for it. A waiting write to the same
    /// file is dropped: `work` brings that file up to date itself.
    @discardableResult
    func now<T>(_ url: URL, _ work: () -> T) -> T {
        queue.sync {
            if waiting.removeValue(forKey: url) != nil { order.removeAll { $0 == url } }
            return work()
        }
    }

    /// Writes everything waiting, and returns once it's on disk.
    func flush() {
        queue.sync { writeWaiting() }
    }

    private func writeWaiting() {
        let urls = order
        order.removeAll()
        for url in urls { waiting.removeValue(forKey: url)?() }
    }
}
