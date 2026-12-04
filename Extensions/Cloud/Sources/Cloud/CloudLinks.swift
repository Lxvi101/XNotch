import AppKit
import Foundation
import Security
import os

/// Settings, uploads and the links made so far.
@MainActor
final class CloudLinks: ObservableObject {
    struct SharedLink: Codable, Identifiable, Hashable {
        let id: String
        let url: URL
        let title: String
        let fileCount: Int
        let createdAt: Date
        let expiresAt: Date
        /// `nil` for links saved before passwords existed.
        let isProtected: Bool?
        /// `nil` for links saved before encryption existed. The key is in `url`'s fragment.
        var isEncrypted: Bool? = nil

        var isExpired: Bool { expiresAt <= Date() }
    }

    enum Transfer: Equatable {
        case idle
        case uploading(DropUploader.Status)
        case copied
        case failed(String)
    }

    enum Check: Equatable {
        case none, checking, ok(String), failed(String)
    }

    static let expiryChoices: [(title: String, seconds: TimeInterval)] = [
        ("1 Hour", 3600), ("1 Day", 86_400), ("7 Days", 7 * 86_400), ("30 Days", 30 * 86_400)
    ]

    @Published var server: String {
        didSet { defaults.set(server, forKey: Keys.server); check = .none }
    }
    /// Saved a moment after the last keystroke, not on every one.
    @Published var token: String {
        didSet {
            check = .none
            tokenSave?.cancel()
            let token = token
            let work = DispatchWorkItem { Keychain.write(token) }
            tokenSave = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
        }
    }
    @Published var defaultExpiry: TimeInterval {
        didSet { defaults.set(defaultExpiry, forKey: Keys.expiry) }
    }
    /// End-to-end encrypt new links. On unless turned off: with it on, an
    /// upload fails rather than go to a server that would store plaintext.
    @Published var encryptLinks: Bool {
        didSet { defaults.set(encryptLinks, forKey: Keys.encrypt) }
    }
    @Published private(set) var links: [SharedLink] = []
    @Published private(set) var transfer: Transfer = .idle
    @Published private(set) var check: Check = .none
    /// Why the last revoke didn't go through; the link still works then.
    @Published private(set) var revokeFailure: String?
    /// The server's limits, once known.
    @Published private(set) var info: CloudClient.Info?
    private var tokenSave: DispatchWorkItem?

    var onCopied: (() -> Void)?
    /// Hears every change to `transfer`, to show it in the notch.
    var onTransferChange: ((Transfer) -> Void)?

    private let defaults: UserDefaults
    private let log: Logger
    private var transferReset: DispatchWorkItem?
    private var upload: Task<Void, Never>?
    /// Bumped by each upload and each cancel, so a stale upload's updates are dropped.
    private var generation = 0

    private enum Keys {
        static let server = "server", expiry = "defaultExpiry", links = "links", encrypt = "encryptLinks"
    }

    init(defaults: UserDefaults, log: Logger) {
        self.defaults = defaults
        self.log = log
        server = defaults.string(forKey: Keys.server) ?? ""
        token = Keychain.read() ?? ""
        let expiry = defaults.double(forKey: Keys.expiry)
        defaultExpiry = expiry > 0 ? expiry : 86_400
        encryptLinks = defaults.object(forKey: Keys.encrypt) as? Bool ?? true
        if let data = defaults.data(forKey: Keys.links),
           let saved = try? JSONDecoder().decode([SharedLink].self, from: data) {
            links = saved.filter { !$0.isExpired }
        }
    }

    var client: CloudClient? { CloudClient(server: server, token: token) }
    var isConfigured: Bool { client != nil }
    var isUploading: Bool {
        if case .uploading = transfer { return true }
        return false
    }

    static func title(for seconds: TimeInterval) -> String {
        expiryChoices.first { $0.seconds == seconds }?.title ?? "\(Int(seconds / 3600)) Hours"
    }

    // MARK: Sharing

    /// Uploads the files into one drop and copies its link. With a
    /// `password`, the link asks for it before showing anything.
    func share(_ urls: [URL], expiresIn: TimeInterval, password: String? = nil) {
        guard !urls.isEmpty, !isUploading else { return }
        guard let client else { return setTransfer(.failed(CloudClient.Failure.notConfigured.localizedDescription)) }
        generation += 1
        let current = generation
        setTransfer(.uploading(DropUploader.Status(stage: .uploading, fraction: 0)))
        let encrypt = encryptLinks
        let throttle = StatusThrottle()
        upload = Task {
            defer { if generation == current { upload = nil } }
            do {
                let title = urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) files"
                // Known limits first: a file the server would refuse fails here, clearly.
                let info = try await client.info()
                self.info = info
                let uploader = DropUploader(client: client, info: info, encrypt: encrypt)
                let result = try await uploader.upload(urls, title: title, expiresIn: expiresIn, password: password) { status in
                    guard throttle.admits(status) else { return }
                    Task { @MainActor in
                        guard self.generation == current, self.isUploading else { return }
                        self.setTransfer(.uploading(status))
                    }
                }
                // Cancelled just as it finished: nobody wants this link, so it mustn't keep working.
                guard !Task.isCancelled, generation == current else {
                    await uploader.discard(result.drop.id)
                    return
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(result.link.absoluteString, forType: .string)
                remember(SharedLink(id: result.drop.id, url: result.link, title: title, fileCount: urls.count,
                                    createdAt: Date(), expiresAt: result.drop.expiresAt,
                                    isProtected: password.map { !$0.isEmpty } ?? false, isEncrypted: encrypt))
                setTransfer(.copied)
                onCopied?()
            } catch {
                // Cancelled: `cancelUpload()` already put things back.
                guard generation == current, !DropUploader.isCancellation(error) else { return }
                log.error("Upload failed: \(error.localizedDescription, privacy: .public)")
                setTransfer(.failed(error.localizedDescription))
            }
        }
    }

    /// Stops the upload under way. Nothing is copied, and the drop made for
    /// it is deleted from the server, so no half-made link is left behind.
    func cancelUpload() {
        guard isUploading else { return }
        generation += 1
        upload?.cancel()
        upload = nil
        setTransfer(.idle)
    }

    /// Asks for a password and lifetime first.
    func shareWithPassword(_ urls: [URL]) {
        guard !urls.isEmpty, !isUploading,
              let choice = PasswordPrompt.run(expiries: availableExpiries, defaultExpiry: defaultExpiry) else { return }
        share(urls, expiresIn: choice.expiresIn, password: choice.password)
    }

    func copy(_ link: SharedLink) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link.url.absoluteString, forType: .string)
    }

    /// Deletes the drop on the server, so the link stops working now. The
    /// row stays until the server confirms: a link that still works must
    /// not look deleted.
    func revoke(_ link: SharedLink) {
        revokeFailure = nil
        guard let client else {
            revokeFailure = "Add your server to delete links."
            return
        }
        Task {
            do {
                try await client.delete(drop: link.id)
                links.removeAll { $0.id == link.id }
                save()
            } catch {
                log.error("Couldn't delete a link: \(error.localizedDescription, privacy: .public)")
                revokeFailure = "“\(link.title)” still works: \(error.localizedDescription)"
            }
        }
    }

    /// The lifetimes the server accepts.
    var availableExpiries: [(title: String, seconds: TimeInterval)] {
        guard let max = info?.maxExpirySeconds else { return Self.expiryChoices }
        let allowed = Self.expiryChoices.filter { $0.seconds <= TimeInterval(max) }
        return allowed.isEmpty ? [Self.expiryChoices[0]] : allowed
    }

    func testConnection() {
        guard let client else {
            check = .failed("Enter an http or https URL and an access token.")
            return
        }
        check = .checking
        Task {
            do {
                let info = try await client.info()
                self.info = info
                check = .ok("Connected to \(info.name) \(info.version)")
            } catch {
                check = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: Internals

    private func remember(_ link: SharedLink) {
        links = ([link] + links.filter { !$0.isExpired }).prefix(30).map { $0 }
        save()
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(links), forKey: Keys.links)
    }

    private func setTransfer(_ value: Transfer) {
        guard value != transfer else { return }
        transferReset?.cancel()
        transfer = value
        onTransferChange?(value)
        if case .uploading = value { return }
        guard value != .idle else { return }
        let work = DispatchWorkItem { [weak self] in self?.setTransfer(.idle) }
        transferReset = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (value == .copied ? 2.5 : 4), execute: work)
    }
}

/// The access token, in the login Keychain.
private enum Keychain {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "dev.levi.XNotch.cloud",
        kSecAttrAccount as String: "api-token"
    ]

    static func read() -> String? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ token: String) {
        SecItemDelete(query as CFDictionary)
        guard !token.isEmpty else { return }
        var item = query
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrLabel as String] = "XNotch Cloud Links token"
        SecItemAdd(item as CFDictionary, nil)
    }
}

/// Lets a status through when its step changes or it has moved on by a
/// noticeable amount: uploads report every few kilobytes.
private final class StatusThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var last: DropUploader.Status?

    func admits(_ status: DropUploader.Status) -> Bool {
        lock.withLock {
            if let last, last.stage == status.stage, status.fraction < 1, abs(status.fraction - last.fraction) < 0.002 {
                return false
            }
            last = status
            return true
        }
    }
}

/// A file ready to upload: folders are zipped first.
struct PreparedFile {
    let url: URL
    let name: String
    private let temporary: URL?

    static func make(for url: URL) async throws -> PreparedFile {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw CocoaError(.fileNoSuchFile)
        }
        guard isDirectory.boolValue else { return PreparedFile(url: url, name: url.lastPathComponent, temporary: nil) }
        let zip = try await Task.detached { try zipped(url) }.value
        return PreparedFile(url: zip, name: url.lastPathComponent + ".zip", temporary: zip.deletingLastPathComponent())
    }

    /// The coordinator's `.forUploading` read hands back a zip of a folder.
    private static func zipped(_ folder: URL) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var coordinationError: NSError?
        var result: Result<URL, Error> = .failure(CocoaError(.fileReadUnknown))
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordinationError) { zip in
            let target = directory.appendingPathComponent(folder.lastPathComponent + ".zip")
            result = Result { try FileManager.default.copyItem(at: zip, to: target); return target }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }

    func cleanUp() {
        if let temporary { try? FileManager.default.removeItem(at: temporary) }
    }
}

struct PasswordsUnsupported: LocalizedError {
    var errorDescription: String? {
        "Your server doesn't support passwords yet. Update it from the Server folder."
    }
}

struct TooLarge: LocalizedError {
    let name: String
    let limit: UInt64

    var errorDescription: String? {
        "\(name) is larger than the server allows (\(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)))."
    }
}
