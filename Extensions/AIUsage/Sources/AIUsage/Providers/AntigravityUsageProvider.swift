import Foundation

// Endpoints, request headers and the quota summary's shape follow the CLIProxyAPI Management Center
// (MIT, router-for-me/Cli-Proxy-API-Management-Center), src/features/quota/providers/antigravity.

/// Antigravity's model quotas, read from the Google logins on the user's CLIProxyAPI hub. Antigravity has no
/// login on this Mac that XNotch could read, so the hub is the only source, and its tokens never leave it.
final class AntigravityUsageProvider: UsageProvider, @unchecked Sendable {
    let id = AIProviderID.antigravity

    /// Tried in order. The daily hosts can answer with a partial summary, so the rest fill in what's missing.
    static let quotaURLs = [
        "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
        "https://daily-cloudcode-pa.sandbox.googleapis.com/v1internal:retrieveUserQuotaSummary",
        "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
    ].compactMap(URL.init(string:))
    static let codeAssistURL = URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist")!
    /// Cloud Code turns away clients older than the hub's own Antigravity version.
    static let userAgent = "antigravity/hub/2.23.0 darwin/arm64"

    private let transport: HTTPTransport
    private let hubs: CLIProxyHubLocator

    init(transport: HTTPTransport, hubs: CLIProxyHubLocator) {
        self.transport = transport
        self.hubs = hubs
    }

    func fetch(_ context: FetchContext) async throws -> ProviderUsageSnapshot {
        guard let hub = hubs.connectedHub() else {
            throw ProviderFailure(.notConnected, "Antigravity is read from a CLIProxyAPI hub. Connect yours, then add your "
                + "Google account to it.")
        }
        let accounts = try await hub.accounts(provider: .antigravity, transport: transport)
        guard !accounts.isEmpty else {
            throw ProviderFailure(.notConnected, "Your CLIProxyAPI hub at \(hub.host) has no Antigravity login yet. "
                + "Choose Add Account to sign in with Google.")
        }
        let readings = await withTaskGroup(of: (Int, Result<ProviderUsageSnapshot, Error>).self) { group in
            for (offset, account) in accounts.enumerated() {
                group.addTask {
                    do { return (offset, .success(try await self.fetchAccount(account, hub: hub, now: context.now))) }
                    catch { return (offset, .failure(error)) }
                }
            }
            var results: [(Int, Result<ProviderUsageSnapshot, Error>)] = []
            for await result in group { results.append(result) }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
        try Task.checkCancellation()
        return try hub.merge(readings, provider: .antigravity, now: context.now)
    }

    private func fetchAccount(_ account: CLIProxyHub.Account, hub: CLIProxyHub, now: Date) async throws -> ProviderUsageSnapshot {
        let relay = hub.relay(for: account, transport: transport)
        let accountKey = Hashing.key("antigravity", hub.host, account.id)
        do {
            // The plan only labels the reading: its failure never hides the quotas.
            async let assist = try? loadCodeAssist(relay)
            var project = account.projectID
            if project == nil { project = (await assist)?.project }
            guard let project else {
                throw ProviderFailure(.invalidResponse, "This Antigravity login on your hub has no Google Cloud project yet. "
                    + "Sign it in again with Add Account.")
            }
            let groups = try await quota(project: project, relay: relay, now: now)
            let tier = (await assist)?.tierName
            return Self.snapshot(groups: groups, accountKey: accountKey, fingerprint: hub.fingerprint(for: .antigravity),
                                 planLabel: tier, accountLabel: account.email, now: now)
        } catch {
            throw ProviderFailure.from(error, provider: .antigravity).identified(accountKey: accountKey, fingerprint: nil)
        }
    }

    private func quota(project: String, relay: HTTPTransport, now: Date) async throws -> [QuotaGroup] {
        let body = try JSONSerialization.data(withJSONObject: ["project": project])
        var collected: [QuotaGroup] = []
        var lastFailure: Error?
        for url in Self.quotaURLs {
            do {
                let response = try await relay.send(request(url, body: body))
                try ProviderFailure.check(response, provider: .antigravity,
                                          signInHint: "Sign it in again with Add Account.", now: now)
                let groups = Self.parseGroups(response.data)
                guard !groups.isEmpty else { continue }
                for group in groups {
                    if let index = collected.firstIndex(where: { $0.id == group.id }) {
                        let known = Set(collected[index].buckets.map(\.id))
                        collected[index].buckets += group.buckets.filter { !known.contains($0.id) }
                    } else {
                        collected.append(group)
                    }
                }
                if collected.contains(where: { $0.buckets.contains { $0.id.lowercased().hasPrefix("gemini-") } }) { break }
            } catch let failure as ProviderFailure where failure.kind != .unauthorized {
                // One host turning the request away says little: the next may answer.
                lastFailure = failure
            }
        }
        if collected.isEmpty {
            throw lastFailure ?? ProviderFailure(.invalidResponse, "Antigravity reported no quotas for this login.")
        }
        return collected
    }

    private func loadCodeAssist(_ relay: HTTPTransport) async throws -> (project: String?, tierName: String?) {
        let body = try JSONSerialization.data(withJSONObject: ["metadata": ["ideType": "ANTIGRAVITY"]])
        let response = try await relay.send(request(Self.codeAssistURL, body: body))
        guard (200...299).contains(response.statusCode),
              let root = (try? JSONSerialization.jsonObject(with: response.data)) as? [String: Any] else { return (nil, nil) }
        return (Self.project(in: root), Self.tierName(in: root))
    }

    private func request(_ url: URL, body: Data) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        return request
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
              let groups = root["groups"] as? [[String: Any]] else { return [] }
        return groups.enumerated().compactMap { offset, group in
            let label = (group["displayName"] as? String).nonEmpty ?? (group["display_name"] as? String).nonEmpty
                ?? "Group \(offset + 1)"
            let groupID = label.slug.isEmpty ? "group-\(offset + 1)" : label.slug
            let buckets = (group["buckets"] as? [[String: Any]] ?? []).enumerated().compactMap { index, bucket -> Bucket? in
                guard let fraction = fraction(bucket["remainingFraction"] ?? bucket["remaining_fraction"]) else { return nil }
                let window = (bucket["window"] as? String).nonEmpty
                let id = (bucket["bucketId"] as? String).nonEmpty ?? (bucket["bucket_id"] as? String).nonEmpty
                    ?? "\(groupID)-\(window ?? "bucket")-\(index + 1)"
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
                                     refreshedAt: now, source: .cliProxyHub)
    }

    /// "Gemini" out of "Gemini 3 Pro models", for the narrow tiles.
    static func shortName(_ label: String) -> String {
        let first = label.split(separator: " ").first.map(String.init) ?? label
        return first.count <= 10 ? first : String(first.prefix(10))
    }

    static func project(in root: [String: Any]) -> String? {
        if let text = (root["cloudaicompanionProject"] as? String).nonEmpty { return text }
        if let object = root["cloudaicompanionProject"] as? [String: Any] { return (object["id"] as? String).nonEmpty }
        return nil
    }

    static func tierName(in root: [String: Any]) -> String? {
        func name(_ key: String) -> String? {
            guard let tier = root[key] as? [String: Any] else { return nil }
            switch (tier["id"] as? String)?.lowercased() {
            case "g1-pro-tier": return "Pro"
            case "g1-ultra-tier": return "Ultra"
            case "g1-ultra-lite-tier": return "Ultra Lite"
            case "free-tier": return "Free"
            default: return (tier["name"] as? String).nonEmpty
            }
        }
        return name("paidTier") ?? name("currentTier")
    }
}
