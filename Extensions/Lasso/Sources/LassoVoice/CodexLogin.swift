import Foundation
import LocalAuthentication
import Security

// How Lasso finds the user's ChatGPT: Codex's own login, or the CLIProxyAPI
// hub Codex sends its requests to. Parsing follows XNotch's AI Usage extension
// (a separate plug-in, so it is repeated here rather than imported).

/// A ChatGPT login read from Codex's `auth.json`.
struct ChatGPTLogin: Equatable, Sendable {
    var accessToken: String
    var accountID: String?
    var email: String?
    var expiresAt: Date?

    func isExpired(now: Date = Date()) -> Bool {
        expiresAt.map { $0 <= now } ?? false
    }
}

/// What Codex's `auth.json` holds.
enum CodexAuth: Equatable, Sendable {
    case chatGPT(ChatGPTLogin)
    /// `auth_mode: apikey`: an OpenAI API key, or the key of the proxy Codex goes through.
    case apiKey
    case missing
    case unreadable

    static func parse(_ data: Data) -> CodexAuth {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .unreadable }
        // Codex nests the tokens; other tools that keep a ChatGPT login (CLIProxyAPI's
        // auth files) put them at the top level.
        let tokens = root["tokens"] as? [String: Any] ?? root
        if let access = ((tokens["access_token"] ?? tokens["accessToken"]) as? String).nonEmpty {
            let idClaims = ((tokens["id_token"] ?? tokens["idToken"]) as? String).nonEmpty.flatMap(JWT.claims) ?? [:]
            let accessClaims = JWT.claims(access) ?? [:]
            let auth = (idClaims["https://api.openai.com/auth"] ?? accessClaims["https://api.openai.com/auth"]) as? [String: Any]
            let profile = (idClaims["https://api.openai.com/profile"] ?? accessClaims["https://api.openai.com/profile"]) as? [String: Any]
            let accountID = ((tokens["account_id"] ?? tokens["accountId"]) as? String).nonEmpty
                ?? (idClaims["chatgpt_account_id"] as? String).nonEmpty
                ?? (auth?["chatgpt_account_id"] as? String).nonEmpty
            let email = (idClaims["email"] as? String).nonEmpty
                ?? (profile?["email"] as? String).nonEmpty
                ?? (accessClaims["email"] as? String).nonEmpty
                ?? (root["email"] as? String).nonEmpty
            return .chatGPT(ChatGPTLogin(accessToken: access, accountID: accountID, email: email,
                                         expiresAt: JWT.expiry(access)))
        }
        if (root["OPENAI_API_KEY"] as? String).nonEmpty != nil || (root["auth_mode"] as? String) == "apikey" {
            return .apiKey
        }
        return .missing
    }
}

/// Codex's folder: `$CODEX_HOME`, else `~/.codex`. Read-only: Codex owns these
/// files and rotates its own tokens; Lasso never writes or refreshes them.
struct CodexHome: Sendable {
    var environment: [String: String] = ProcessInfo.processInfo.environment
    var home: URL = FileManager.default.homeDirectoryForCurrentUser

    var root: URL {
        if let custom = environment["CODEX_HOME"].nonEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        }
        return home.appendingPathComponent(".codex", isDirectory: true)
    }

    func auth() -> CodexAuth {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("auth.json")) else { return .missing }
        return CodexAuth.parse(data)
    }

    func config() -> MiniTOML {
        MiniTOML((try? String(contentsOf: root.appendingPathComponent("config.toml"), encoding: .utf8)) ?? "")
    }
}

/// Where Codex sends its model requests, from config.toml.
struct CodexRoute: Equatable, Sendable {
    /// `openai_base_url`, or the selected `model_provider`'s `base_url`.
    var baseURL: String
    /// The provider's `env_key`: the environment variable holding its client key.
    var envKey: String?

    /// Nil when Codex talks to OpenAI itself.
    static func from(_ config: MiniTOML) -> CodexRoute? {
        if let url = config.string("openai_base_url") { return CodexRoute(baseURL: url, envKey: nil) }
        guard let provider = config.string("model_provider"), provider != "openai",
              let url = config.string("base_url", in: "model_providers.\(provider)") else { return nil }
        return CodexRoute(baseURL: url, envKey: config.string("env_key", in: "model_providers.\(provider)"))
    }

    /// `scheme://host:port`, or nil when this is OpenAI or ChatGPT itself.
    var proxyOrigin: URL? {
        guard let origin = HubConnection.origin(baseURL), let host = origin.host?.lowercased(),
              !["api.openai.com", "chatgpt.com", "chat.openai.com"].contains(host) else { return nil }
        return origin
    }
}

/// Just enough TOML for Codex's config: `key = "value"` lines, top-level or under
/// `[section]` headers. Inline tables, arrays and multi-line strings are skipped.
struct MiniTOML: Sendable {
    private var values: [String: String] = [:]

    init(_ text: String) {
        var section = ""
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = Self.stripComment(String(raw)).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("[") {
                section = line.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
                    .replacingOccurrences(of: "\"", with: "")
                continue
            }
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\"", with: "")
            var value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            guard let first = value.first, first == "\"" || first == "'", value.count >= 2, value.last == first else { continue }
            value = String(value.dropFirst().dropLast())
            if first == "\"" { value = value.replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\") }
            values[section.isEmpty ? key : "\(section).\(key)"] = value
        }
    }

    func string(_ key: String, in section: String? = nil) -> String? {
        values[section.map { "\($0).\(key)" } ?? key]?.nonEmpty
    }

    /// Drops a `#` comment that isn't inside a quoted string.
    private static func stripComment(_ line: String) -> String {
        var quote: Character?
        for index in line.indices {
            let character = line[index]
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "#" {
                return String(line[..<index])
            }
        }
        return line
    }
}

/// A CLIProxyAPI hub XNotch holds the management key for. The hub keeps the
/// ChatGPT logins (and refreshes their tokens); requests go through its
/// management relay, which puts a login's token in, so no token reaches this Mac.
struct HubConnection: Equatable, Sendable {
    var origin: URL
    var managementKey: String

    var host: String { origin.host?.lowercased() ?? "" }

    /// AI Usage's Keychain item, where Settings → AI Usage keeps a hub the user connected.
    static let aiUsageService = "dev.levi.XNotch.ai-usage"
    static let aiUsageAccount = "cliproxy.hub"

    /// The hub from AI Usage's Keychain item, else `~/.config/cliproxyapi/hub-keys.json`
    /// (`{"url": …, "management_key": …}`, or `$CLIPROXY_HUB_KEYS`).
    static func saved(environment: [String: String] = ProcessInfo.processInfo.environment,
                      home: URL = FileManager.default.homeDirectoryForCurrentUser,
                      keychain: Bool = true) -> HubConnection? {
        if keychain, let data = Keychain.read(service: aiUsageService, account: aiUsageAccount), let hub = decode(data) {
            return hub
        }
        let file = environment["CLIPROXY_HUB_KEYS"].nonEmpty.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? home.appendingPathComponent(".config/cliproxyapi/hub-keys.json")
        return (try? Data(contentsOf: file)).flatMap(decode)
    }

    static func decode(_ data: Data) -> HubConnection? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let url = (root["url"] as? String).nonEmpty.flatMap(origin),
              let key = (root["management_key"] as? String).nonEmpty else { return nil }
        return HubConnection(origin: url, managementKey: key)
    }

    /// `scheme://host:port`. HTTPS, or plain HTTP to this Mac only, so the key
    /// never crosses a network unencrypted. A bare host means HTTPS.
    static func origin(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty,
              scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(host.lowercased())) else {
            return nil
        }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = url.port
        return components.url
    }

    static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        func port(_ url: URL) -> Int { url.port ?? (url.scheme == "http" ? 80 : 443) }
        return a.scheme == b.scheme && a.host?.lowercased() == b.host?.lowercased() && port(a) == port(b)
    }
}

enum JWT {
    /// The payload claims, without checking the signature: only used to read who
    /// a token belongs to and when it expires, never to trust it.
    static func claims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, !parts[1].isEmpty else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func expiry(_ token: String) -> Date? {
        guard let seconds = (claims(token)?["exp"] as? NSNumber)?.doubleValue, seconds.isFinite, seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
}

/// Generic-password Keychain items, never with a prompt: a dialog on a headless
/// Mac (or mid-lasso) would hang whoever asked.
enum Keychain {
    static func read(service: String, account: String) -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ]
        disallowUI(&query)
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    @discardableResult
    static func write(service: String, account: String, label: String, value: Data) -> Bool {
        delete(service: service, account: account)
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrLabel as String: label,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: value,
        ]
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func delete(service: String, account: String) {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        disallowUI(&query)
        SecItemDelete(query as CFDictionary)
    }

    /// `interactionNotAllowed` alone can still surface a legacy Allow/Deny alert, so the
    /// deprecated UI-fail policy is set too, looked up at runtime (as AI Usage does).
    private static func disallowUI(_ query: inout [String: Any]) {
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        query["u_AuthUI"] = uiFailPolicy
    }

    private static let uiFailPolicy: String = {
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW) else { return "u_AuthUIF" }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "kSecUseAuthenticationUIFail") else { return "u_AuthUIF" }
        return (symbol.assumingMemoryBound(to: CFString?.self).pointee as String?) ?? "u_AuthUIF"
    }()
}

extension Optional where Wrapped == String {
    var nonEmpty: String? {
        guard let trimmed = self?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

extension String {
    var nonEmpty: String? { Optional(self).nonEmpty }
}
