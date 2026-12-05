import Foundation

/// Uploads files into one new drop, end-to-end encrypted unless told otherwise.
///
/// Encryption fails closed: if the server doesn't advertise and then confirm
/// the encrypted format, or browsers couldn't decrypt the link, nothing is
/// uploaded and the half-made drop is deleted. Plaintext is never the fallback.
struct DropUploader: Sendable {
    struct Result: Sendable {
        let drop: CloudClient.Drop
        /// The link to hand out: for an encrypted drop it carries the key after `#`.
        let link: URL
    }

    let client: CloudClient
    let info: CloudClient.Info
    let encrypt: Bool

    /// Checks the server can take this upload before anything is sent.
    func preflight(sizes: [(name: String, size: UInt64)], password: String?) throws {
        if encrypt {
            guard info.supportsEncryption else { throw EncryptionUnsupported() }
            guard client.canServeEncryptedLinks else { throw EncryptionNeedsHTTPS() }
        }
        if let tooBig = sizes.first(where: { uploadSize($0.size) > info.maxFileSize }) {
            throw TooLarge(name: tooBig.name, limit: info.maxFileSize)
        }
        if password.map({ !$0.isEmpty }) == true, info.passwords != true { throw PasswordsUnsupported() }
    }

    func uploadSize(_ plaintextSize: UInt64) -> UInt64 {
        encrypt ? DropCrypto.ciphertextSize(plaintextSize: plaintextSize) : plaintextSize
    }

    /// What the upload is doing, for the notch.
    struct Status: Equatable, Sendable {
        enum Stage: Sendable {
            /// A folder becoming a zip; its size is only known after.
            case zipping
            case encrypting
            case uploading
        }

        var stage: Stage
        /// Of all the work, 0…1.
        var fraction: Double
    }

    /// Encrypting runs far faster than any upload: it gets this share of a file's work.
    static let encryptingShare = 0.1

    /// `progress` hears what is happening and how much of the whole is done.
    /// Cancelling the task stops the upload where it is, and the drop made
    /// for it is deleted: a cancelled upload leaves no link behind.
    func upload(_ urls: [URL], title: String, expiresIn: TimeInterval, password: String?,
                progress: @escaping @Sendable (Status) -> Void) async throws -> Result {
        // A file moved or deleted since it was picked fails before anything is sent.
        if let gone = urls.first(where: { !FileManager.default.fileExists(atPath: $0.path) }) {
            throw FileGone(name: gone.lastPathComponent)
        }
        let sizes = urls.map(Self.size(of:))
        // A folder's limit is checked once it's zipped, since it shrinks.
        try preflight(sizes: zip(urls, sizes).map { ($0.lastPathComponent, Self.isDirectory($0) ? 0 : UInt64($1)) },
                      password: password)
        let protect = password.map { !$0.isEmpty } ?? false
        let share = encrypt ? Self.encryptingShare : 0
        let total = Double(max(1, sizes.reduce(0, +))) * (1 + share)

        // Not cancelled midway, so a drop the server made is always known and can be deleted.
        let client = client
        let drop = try await Task {
            try await client.createDrop(expiresIn: expiresIn, title: title, password: password, encrypted: encrypt)
        }.value
        do {
            try Task.checkCancellation()
            // Never hand out an open link that was meant to be locked, or a
            // server-readable one that was meant to be encrypted.
            if protect, drop.protected != true { throw PasswordsUnsupported() }
            if encrypt, drop.e2ee != Int(DropCrypto.version) { throw EncryptionUnsupported() }
            // The API's origin doesn't guarantee the public link is safe.
            // Check before preparing files, uploading bytes, or attaching a key.
            if encrypt, !CloudClient.canServeEncryptedLinks(at: drop.url) { throw EncryptionNeedsHTTPS() }
            let key = DropCrypto.Key.random()
            let link = encrypt ? Self.link(drop.url, key: key) : drop.url
            if encrypt, link.fragment != key.fragment { throw CloudClient.Failure.unreadable }
            var entries: [DropCrypto.Manifest.File] = []
            var done: Double = 0
            for (url, size) in zip(urls, sizes) {
                let work = Double(size) * (1 + share)
                // A file's work: encrypting it (when on), then sending it.
                let report: @Sendable (Status.Stage, Double) -> Void = { [done] stage, fraction in
                    let finished = switch stage {
                    case .zipping: 0.0
                    case .encrypting: Double(size) * share * fraction
                    case .uploading: Double(size) * (share + fraction)
                    }
                    progress(Status(stage: stage, fraction: min(1, (done + finished) / total)))
                }
                if Self.isDirectory(url) { report(.zipping, 0) }
                let prepared = try await Self.gone(url) { try await PreparedFile.make(for: url) }
                defer { prepared.cleanUp() }
                try Task.checkCancellation()
                if encrypt {
                    report(.encrypting, 0)
                    entries.append(try await Self.gone(url) {
                        try await uploadEncrypted(prepared, key: key, drop: drop.id,
                                                  encrypting: { report(.encrypting, $0) },
                                                  progress: { report(.uploading, $0) })
                    })
                } else {
                    report(.uploading, 0)
                    try await Self.gone(url) {
                        try await uploadPlain(prepared, drop: drop.id, progress: { report(.uploading, $0) })
                    }
                }
                // Small files finish before URLSession reports any bytes sent.
                report(.uploading, 1)
                done += work
            }
            try Task.checkCancellation()
            guard encrypt else { return Result(drop: drop, link: link) }
            let manifest = DropCrypto.Manifest(title: title, files: entries)
            try await client.uploadManifest(try DropCrypto.sealManifest(manifest, key: key, dropID: drop.id), to: drop.id)
            return Result(drop: drop, link: link)
        } catch {
            // Don't leave a half-filled link behind that nobody can see or revoke.
            await discard(drop.id)
            throw Self.isCancellation(error) ? CancellationError() : error
        }
    }

    /// Deletes a drop even when the upload was cancelled: a cancelled task's
    /// requests fail at once, so this one runs outside it.
    func discard(_ drop: String) async {
        let client = client
        await Task { try? await client.delete(drop: drop) }.value
    }

    /// Whether `error` is the upload being cancelled, however it surfaced.
    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let error = error as? URLError, error.code == .cancelled { return true }
        return (error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorCancelled
    }

    /// Says which file went missing when one is moved or deleted mid-upload.
    private static func gone<T>(_ url: URL, _ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch {
            guard !isCancellation(error), !FileManager.default.fileExists(atPath: url.path) else { throw error }
            throw FileGone(name: url.lastPathComponent)
        }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    static func link(_ url: URL, key: DropCrypto.Key) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.percentEncodedFragment = key.fragment // base64url needs no escaping
        return components.url ?? url
    }

    private func uploadPlain(_ prepared: PreparedFile, drop: String,
                             progress: @escaping @Sendable (Double) -> Void) async throws {
        // A folder's size is only known once zipped.
        if Self.fileSize(prepared.url) > info.maxFileSize { throw TooLarge(name: prepared.name, limit: info.maxFileSize) }
        try await client.upload(prepared.url, name: prepared.name, to: drop, progress: progress)
    }

    /// Encrypts to a temporary file (ciphertext only), uploads it under a random
    /// object name and returns its manifest entry. `encrypting` hears how much
    /// is encrypted, `progress` how much is sent.
    private func uploadEncrypted(_ prepared: PreparedFile, key: DropCrypto.Key, drop: String,
                                 encrypting: @escaping @Sendable (Double) -> Void,
                                 progress: @escaping @Sendable (Double) -> Void) async throws -> DropCrypto.Manifest.File {
        let objectID = DropCrypto.objectID()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("XNotchCloud-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sealed = directory.appendingPathComponent(objectID)
        let source = prepared.url
        let plaintext = Double(max(1, Self.fileSize(source)))
        // Detached so gigabytes don't hold up other work; cancelling it stops at the next segment.
        let work = Task.detached(priority: .userInitiated) {
            try DropCrypto.encryptFile(source, to: sealed, key: key, dropID: drop, objectID: objectID) { done in
                try Task.checkCancellation()
                encrypting(min(1, Double(done) / plaintext))
            }
        }
        let size = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        if uploadSize(size) > info.maxFileSize { throw TooLarge(name: prepared.name, limit: info.maxFileSize) }
        progress(0)
        try await client.upload(sealed, name: objectID, to: drop, progress: progress)
        return DropCrypto.Manifest.File(id: objectID, name: prepared.name.precomposedStringWithCanonicalMapping, size: size)
    }

    /// A folder counts as the files in it, to weigh progress before it's zipped.
    static func size(of url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
        guard values?.isDirectory == true else { return Int64(values?.fileSize ?? 1) }
        let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])
        var total: Int64 = 0
        while let file = files?.nextObject() as? URL {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return max(1, total)
    }

    private static func fileSize(_ url: URL) -> UInt64 {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(UInt64.init) ?? 0
    }
}

struct FileGone: LocalizedError {
    let name: String

    var errorDescription: String? {
        "“\(name)” was moved or deleted before it finished uploading."
    }
}

struct EncryptionUnsupported: LocalizedError {
    var errorDescription: String? {
        "Your server can't store encrypted links yet. Update it from the Server folder, or turn off encryption in Settings → Extensions → Cloud Links."
    }
}

struct EncryptionNeedsHTTPS: LocalizedError {
    var errorDescription: String? {
        "Browsers only decrypt encrypted links over https. Use an https server, or turn off encryption in Settings → Extensions → Cloud Links."
    }
}
