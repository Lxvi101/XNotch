import Foundation
import Network

/// Adds a subscription login to the user's CLIProxyAPI hub from this Mac, without a terminal on the hub.
///
/// The hub starts the provider's sign-in and hands out its page. The user signs in in their own browser,
/// which the provider sends back to `localhost` on this Mac, not the hub. XNotch catches that one request on
/// the port the sign-in names and passes it on to the hub, which trades it for tokens and keeps the login.
/// Nothing but the one-time code passes through this Mac.
@MainActor
final class HubAccountLogin: ObservableObject {
    enum Phase: Equatable {
        case starting
        /// Waiting for the user to finish in the browser. `canCatch` is false when the port was taken, so the
        /// user pastes the address the browser ended up on instead.
        case inBrowser(canCatch: Bool)
        case finishing
        case done(email: String?)
        case failed(String)
    }

    /// How long the hub keeps a sign-in open.
    static let timeout: TimeInterval = 5 * 60

    let provider: AIProviderID
    @Published private(set) var phase: Phase = .starting
    private(set) var signInURL: URL?

    private let hub: CLIProxyHub
    private let transport: HTTPTransport
    private let openURL: (URL) -> Void
    private let onFinish: () -> Void
    private var state: String?
    private var listener: CallbackListener?
    private var task: Task<Void, Never>?

    init(provider: AIProviderID, hub: CLIProxyHub, transport: HTTPTransport,
         openURL: @escaping (URL) -> Void, onFinish: @escaping () -> Void) {
        self.provider = provider
        self.hub = hub
        self.transport = transport
        self.openURL = openURL
        self.onFinish = onFinish
    }

    /// The management route that starts each provider's sign-in.
    static func startPath(for provider: AIProviderID) -> String? {
        switch provider {
        case .antigravity: "antigravity-auth-url"
        case .claude: "anthropic-auth-url"
        case .codex: "codex-auth-url"
        case .cursor: nil
        }
    }

    func start() {
        guard task == nil, let path = Self.startPath(for: provider) else { return }
        phase = .starting
        task = Task { [weak self] in await self?.run(path) }
    }

    /// Starts over after a failure, with a new sign-in.
    func restart() {
        cancel()
        state = nil
        signInURL = nil
        start()
    }

    /// Opens the sign-in page again, for a tab the user closed.
    func reopen() {
        if let signInURL { openURL(signInURL) }
    }

    /// The address the browser landed on, for when XNotch couldn't catch it itself.
    func submit(pasted text: String) {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), Self.isCallback(url) else {
            phase = .failed("That isn't the address from after you signed in. It starts with http://localhost.")
            return
        }
        Task { await deliver(url) }
    }

    func cancel() {
        task?.cancel()
        task = nil
        listener?.stop()
        listener = nil
        if let state, !isFinished {
            var request = managementRequest("oauth-session", query: ["state": state])
            request.httpMethod = "DELETE"
            let hub = hub, transport = transport
            Task { _ = try? await hub.send(request, transport) }
        }
    }

    private var isFinished: Bool {
        if case .done = phase { return true }
        return false
    }

    private func run(_ path: String) async {
        let started: (url: URL, state: String)
        do {
            let response = try await hub.send(managementRequest(path), transport)
            guard let root = (try? JSONSerialization.jsonObject(with: response.data)) as? [String: Any],
                  let url = (root["url"] as? String).flatMap(URL.init(string:)),
                  let state = (root["state"] as? String).nonEmpty else {
                throw ProviderFailure(.invalidResponse, "Your hub didn't start a \(provider.displayName) sign-in.")
            }
            started = (url, state)
        } catch {
            fail(error)
            return
        }
        state = started.state
        signInURL = started.url

        // Catch the browser's return on the port the sign-in sends it to.
        let port = Self.callbackPort(in: started.url)
        if let port {
            let listener = CallbackListener(port: port) { [weak self] url in
                Task { @MainActor in await self?.deliver(url) }
            }
            if listener.start() { self.listener = listener }
        }
        phase = .inBrowser(canCatch: listener != nil)
        openURL(started.url)

        let deadline = Date().addingTimeInterval(Self.timeout)
        while !Task.isCancelled, Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            guard let status = try? await pollStatus() else { continue }
            switch status {
            case .ok:
                finish()
                return
            case let .error(message):
                fail(ProviderFailure(.unauthorized, Self.readable(message)))
                return
            case .wait:
                continue
            }
        }
        if !Task.isCancelled { fail(ProviderFailure(.unavailable, "The sign-in took too long. Try again.")) }
    }

    private func deliver(_ callback: URL) async {
        guard let state, phase != .finishing, !isFinished else { return }
        phase = .finishing
        listener?.stop()
        listener = nil
        var request = managementRequest("oauth-callback")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["redirect_url": callback.absoluteString, "state": state])
        do {
            _ = try await hub.send(request, transport)
        } catch {
            fail(error)
        }
        // The polling loop sees the hub finish the login.
    }

    private enum Status { case wait, ok, error(String) }

    private func pollStatus() async throws -> Status {
        guard let state else { return .wait }
        let response = try await hub.send(managementRequest("get-auth-status", query: ["state": state]), transport)
        let root = (try? JSONSerialization.jsonObject(with: response.data)) as? [String: Any] ?? [:]
        switch (root["status"] as? String)?.lowercased() {
        case "ok": return .ok
        case "error": return .error((root["error"] as? String) ?? "The sign-in failed.")
        default: return .wait
        }
    }

    private func finish() {
        task = nil
        listener?.stop()
        listener = nil
        phase = .done(email: nil)
        onFinish()
    }

    private func fail(_ error: Error) {
        task?.cancel()
        task = nil
        listener?.stop()
        listener = nil
        phase = .failed(ProviderFailure.from(error, provider: provider).message)
    }

    private func managementRequest(_ path: String, query: [String: String] = [:]) -> URLRequest {
        var components = URLComponents(url: hub.baseURL.appendingPathComponent("v0/management/\(path)"),
                                       resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var request = URLRequest(url: components.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("Bearer \(hub.managementKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    // MARK: Helpers

    /// The local port in the sign-in's `redirect_uri`, e.g. 51121 for `http://localhost:51121/oauth-callback`.
    nonisolated static func callbackPort(in signIn: URL) -> UInt16? {
        let items = URLComponents(url: signIn, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let raw = items.first(where: { $0.name == "redirect_uri" })?.value, let redirect = URL(string: raw),
              let host = redirect.host, CLIProxyHubLocator.isLoopback(host), let port = redirect.port,
              let value = UInt16(exactly: port) else { return nil }
        return value
    }

    /// A browser return from a sign-in: on this Mac, carrying a code or an error.
    nonisolated static func isCallback(_ url: URL) -> Bool {
        guard url.scheme == "http", let host = url.host, CLIProxyHubLocator.isLoopback(host) else { return false }
        let names = Set((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map(\.name))
        return names.contains("state") && (names.contains("code") || names.contains("error"))
    }

    private static func readable(_ message: String) -> String {
        switch message.lowercased() {
        case let text where text.contains("timed out"): "The sign-in took too long. Try again."
        case let text where text.contains("state"): "The sign-in expired. Try again."
        default: "The hub couldn't finish the sign-in: \(message)."
        }
    }
}

/// Answers one browser request on `localhost:<port>`, then stops. Only connections from this Mac get in.
final class CallbackListener: @unchecked Sendable {
    private let port: UInt16
    private let onCallback: @Sendable (URL) -> Void
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "xnotch.ai-usage.hub-login")

    init(port: UInt16, onCallback: @escaping @Sendable (URL) -> Void) {
        self.port = port
        self.onCallback = onCallback
    }

    /// False when the port is taken, for one.
    func start() -> Bool {
        let parameters = NWParameters.tcp
        parameters.acceptLocalOnly = true
        parameters.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port), let listener = try? NWListener(using: parameters, on: nwPort) else {
            return false
        }
        let ready = DispatchSemaphore(value: 0)
        var started = false
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: started = true; ready.signal()
            case .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.handle(connection) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 2)
        guard started else {
            listener.cancel()
            return false
        }
        self.listener = listener
        return true
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self, port] data, _, _, _ in
            guard let self else { connection.cancel(); return }
            let head = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let target = head.split(separator: "\r\n").first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let url = URL(string: "http://localhost:\(port)\(target)")
            let isCallback = url.map(HubAccountLogin.isCallback) ?? false
            let page = isCallback ? Self.page : "Not found"
            let response = "HTTP/1.1 \(isCallback ? "200 OK" : "404 Not Found")\r\nContent-Type: text/html; charset=utf-8\r\n"
                + "Content-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n\(page)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            if isCallback, let url { self.onCallback(url) }
        }
    }

    private static let page = """
    <!doctype html><html><head><meta charset="utf-8"><title>Signed in</title><style>
    body{font:15px -apple-system,system-ui;background:#111;color:#eee;display:grid;place-items:center;height:100vh;margin:0}
    div{text-align:center}h1{font-size:20px;font-weight:600;margin:0 0 6px}p{color:#999;margin:0}
    </style></head><body><div><h1>You're signed in</h1><p>Your hub is adding the account. You can close this tab.</p></div></body></html>
    """
}
