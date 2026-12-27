import UsageCommand
import CryptoKit
import Foundation

enum AntigravitySource: String, Codable, Sendable {
    case cli, t3
}

/// Both modes leave authentication and quota retrieval to Google's official CLI.
final class AntigravityUsageProvider: UsageProvider {
    init(source: @escaping @Sendable () -> AntigravitySource) { self.source = source }
    let id = AIProviderID.antigravity
    let source: @Sendable () -> AntigravitySource

    /// The folders of the T3 Code profiles that are enabled, allow usage and are signed in.
    static func profiles(root: URL) throws -> [URL] {
        let data = try Data(contentsOf: root.appendingPathComponent("settings.json"))
        let settings = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let instances = settings?["providerInstances"] as? [String: [String: Any]] ?? [:]
        return instances.keys.sorted().compactMap { key in
            guard let profile = instances[key], profile["driver"] as? String == "antigravity",
                  profile["enabled"] as? Bool == true, profile["usageAccess"] as? String == "allowed" else { return nil }
            let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
            let folder = root.appendingPathComponent("providers/antigravity/\(hash)")
            return tokenFiles(profile: folder) == nil ? nil : folder
        }
    }

    /// The sign-in T3 Code keeps for a profile. A session marker means the newer unified login is in use.
    private static func tokenFiles(profile: URL) -> (token: URL, session: URL?)? {
        let folder = profile.appendingPathComponent("antigravity-acp")
        let session = folder.appendingPathComponent("antigravity-oauth-token-unified-session")
        let unified = FileManager.default.fileExists(atPath: session.path)
        let token = folder.appendingPathComponent(unified ? "antigravity-oauth-token-unified" : "antigravity-oauth-token")
        guard FileManager.default.fileExists(atPath: token.path) else { return nil }
        return (token, unified ? session : nil)
    }

    /// Runs `body` with a private home holding a copy of the profile's sign-in, the way T3 Code reads usage itself.
    /// The CLI may refresh the copy; T3 Code's own files are never written. The copy is gone when `body` returns.
    static func withTemporaryHome<T>(profile: URL, _ body: (URL) async throws -> T) async throws -> T {
        guard let files = tokenFiles(profile: profile) else {
            throw ProviderFailure(.notConnected, "Sign in to Antigravity in T3 Code.")
        }
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appendingPathComponent("xnotch-agy-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: home) }
        let folder = home.appendingPathComponent(".gemini/antigravity-cli")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for file in [files.token, files.session].compactMap({ $0 }) {
            let copy = folder.appendingPathComponent(file.lastPathComponent)
            try manager.copyItem(at: file, to: copy)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
        }
        return try await body(home)
    }

    /// Reads the sign-in from the home folder instead of the Keychain, and never opens a browser or updates itself.
    private static let profileEnvironment = [
        "AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "1", "AGY_ACP_FORCE_FILE_STORAGE": "1",
        "AGY_CLI_DISABLE_AUTO_UPDATE": "true", "SSH_CONNECTION": "127.0.0.1 0 127.0.0.1 0"
    ]

    private static func read(_ executable: String, home: URL, mode: AntigravitySource) async throws -> Data {
        let arguments = ["usage", "--json"]
        guard mode == .t3 else { return try await UsageCommand.run(executable, arguments, home: home) }
        return try await withTemporaryHome(profile: home) {
            try await UsageCommand.run(executable, arguments, home: $0, environment: profileEnvironment)
        }
    }

    func fetch(_ context: FetchContext) async throws -> ProviderUsageSnapshot {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let mode = source()
        let profiles = mode == .cli ? [home] : (try? Self.profiles(root: home.appendingPathComponent(".t3/userdata"))) ?? []
        guard !profiles.isEmpty else {
            throw ProviderFailure(.notConnected, "Sign in to Antigravity in T3 Code and allow usage there, or select the default CLI.")
        }
        let paths = [home.path + "/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
        guard let executable = paths.first(where: FileManager.default.isExecutableFile) else {
            throw ProviderFailure(.notConnected, "Install the official Antigravity CLI v1.5.22 or later.")
        }
        var windows = [QuotaWindow]()
        var keys = [String]()
        for (index, profile) in profiles.enumerated() {
            try Task.checkCancellation()
            let key = Hashing.key("agy", mode.rawValue, profile.path)
            keys.append(key)
            let label = "Account \(index + 1)"
            let data = try? await Self.read(executable, home: profile, mode: mode)
            let groups = data.map(Self.parseGroups) ?? []
            let reading = Self.snapshot(groups: groups, accountKey: key, fingerprint: nil, planLabel: nil,
                                        accountLabel: nil, now: context.now)
            if profiles.count == 1, !groups.isEmpty {
                var result = reading
                result.source = mode == .cli ? .agy : .t3Profiles
                return result
            }
            let main = reading.coreWindows.max { ($0.displayUsed ?? 0) < ($1.displayUsed ?? 0) }
            for var window in reading.windows {
                window.isCore = window.id == main?.id
                window.id = key + "." + window.id
                window.ownerKey = key
                window.ownerLabel = label
                window.label += " · " + label
                window.shortLabel = window.isCore ? label : nil
                windows.append(window)
            }
            if groups.isEmpty {
                windows.append(QuotaWindow(id: key, label: label, detail: "No reading", ownerKey: key, ownerLabel: label))
            }
        }
        guard windows.contains(where: { $0.percentUsed != nil }) else {
            throw ProviderFailure(.unavailable, "No quota returned. Check your selected account in Antigravity or T3 Code.")
        }
        return ProviderUsageSnapshot(provider: id, accountKey: Hashing.key(keys.joined()), windows: windows,
                                     refreshedAt: context.now, source: .t3Profiles)
    }

    // MARK: Mapping

    struct QuotaGroup: Equatable {
        var id: String
        var label: String
        var buckets: [Bucket]
    }

    struct Bucket: Equatable {
        var id: String
        var label: String
        var window: String?
        var remainingFraction: Double
        var resetsAt: Date?

        var windowSeconds: TimeInterval? {
            switch window?.lowercased() {
            case "5h", "five-hour", "five_hour": 5 * 3600
            case "weekly", "week": TodayPace.week
            default: nil
            }
        }

        /// "5h" or "Weekly", the way the other providers name their windows.
        var windowName: String {
            switch windowSeconds {
            case 5 * 3600: "5h"
            case TodayPace.week: "Weekly"
            default: label
            }
        }
    }

    static func parseGroups(_ data: Data) -> [QuotaGroup] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              root["status"] == nil || root["status"] as? String == "SUCCESS" else { return [] }
        let command = root["command"] as? [String: Any]
        let payload = command?["data"] as? [String: Any] ?? root
        guard let groups = payload["groups"] as? [[String: Any]] else { return [] }
        return groups.enumerated().compactMap { offset, group in
            let label = (group["displayName"] as? String).nonEmpty ?? (group["display_name"] as? String).nonEmpty
                ?? (group["name"] as? String).nonEmpty ?? "Group \(offset + 1)"
            let groupID = label.slug.isEmpty ? "group-\(offset + 1)" : label.slug
            let buckets = (group["buckets"] as? [[String: Any]] ?? []).enumerated().compactMap { index, bucket -> Bucket? in
                guard let fraction = fraction(bucket["remainingFraction"] ?? bucket["remaining_fraction"]) else { return nil }
                let window = (bucket["window"] as? String).nonEmpty
                let id = (bucket["bucketId"] as? String).nonEmpty ?? (bucket["bucket_id"] as? String).nonEmpty
                    ?? (bucket["id"] as? String).nonEmpty ?? "\(groupID)-\(window ?? "bucket")-\(index + 1)"
                let label = (bucket["displayName"] as? String).nonEmpty ?? (bucket["display_name"] as? String).nonEmpty
                    ?? (bucket["description"] as? String).nonEmpty ?? window ?? id
                let reset = ISO8601.parse((bucket["resetTime"] as? String) ?? (bucket["reset_time"] as? String))
                return Bucket(id: id, label: label, window: window, remainingFraction: fraction, resetsAt: reset)
            }
            .sorted { ($0.windowSeconds ?? .infinity, $0.label) < ($1.windowSeconds ?? .infinity, $1.label) }
            return buckets.isEmpty ? nil : QuotaGroup(id: groupID, label: label, buckets: buckets)
        }
    }

    /// 0…1, from a number, a numeric string or a "42%" string.
    static func fraction(_ value: Any?) -> Double? {
        let parsed: Double?
        switch value {
        case let number as NSNumber: parsed = number.doubleValue
        case let text as String:
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            parsed = trimmed.hasSuffix("%") ? Double(trimmed.dropLast()).map { $0 / 100 } : Double(trimmed)
        default: parsed = nil
        }
        guard let parsed, parsed.isFinite else { return nil }
        return min(1, max(0, parsed))
    }

    /// Each model group's tightest limit is the one shown at a glance; the group's others sit behind the details.
    static func snapshot(groups: [QuotaGroup], accountKey: String, fingerprint: String?, planLabel: String?,
                         accountLabel: String?, now: Date) -> ProviderUsageSnapshot {
        var windows: [QuotaWindow] = []
        for group in groups {
            let tightest = group.buckets.min { a, b in
                a.remainingFraction != b.remainingFraction ? a.remainingFraction < b.remainingFraction
                    : (a.windowSeconds ?? 0) > (b.windowSeconds ?? 0)
            }
            for bucket in group.buckets {
                let isCore = bucket.id == tightest?.id
                windows.append(QuotaWindow(
                    id: "antigravity.\(group.id).\(bucket.id.slug)",
                    label: "\(group.label) · \(bucket.windowName)",
                    percentUsed: (1 - bucket.remainingFraction) * 100,
                    resetsAt: bucket.resetsAt, windowSeconds: bucket.windowSeconds, detail: nil,
                    isCore: isCore, shortLabel: shortName(group.label)))
            }
        }
        // Glance tiles first, in the summary's order.
        windows = windows.filter(\.isCore) + windows.filter { !$0.isCore }
        return ProviderUsageSnapshot(provider: .antigravity, accountKey: accountKey, credentialFingerprint: fingerprint,
                                     planLabel: planLabel, accountLabel: accountLabel, windows: windows,
                                     refreshedAt: now, source: .agy)
    }

    /// "Gemini" out of "Gemini 3 Pro models", for the narrow tiles.
    static func shortName(_ label: String) -> String {
        let first = label.split(separator: " ").first.map(String.init) ?? label
        if label.lowercased().contains("claude and gpt") { return "Claude/GPT" }
        return first.count <= 10 ? first : String(first.prefix(10))
    }

}
