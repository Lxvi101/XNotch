import AppKit
import SwiftUI
import XNotchKit

@objc(MCPHubPrincipal)
public final class MCPHubPrincipal: NSObject, XNotchExtensionPrincipal {
    public override init() { super.init() }
    @MainActor public func makeExtension() -> AnyObject { HubExtension() }
}

struct Snapshot: Decodable, Equatable {
    struct Server: Decodable, Equatable {
        struct Tool: Decodable, Equatable {
            let name: String
            let enabled, ask: Bool
        }
        struct Auth: Decodable, Equatable {
            let state: String
            let expires: Double?
            let hasGrant: Bool?
            let alert: Int
        }
        var auth: Auth? = nil
        let name, state: String
        let enabled: Bool
        let cpu, until: Double
        let rss, calls: Int
        let tools: [Tool]
    }
    struct Ask: Decodable, Equatable {
        let id, server, tool, client: String
    }
    /// A connected agent session (Claude Code, Codex, ...). `idle` is seconds since its last tool call.
    struct Agent: Decodable, Equatable {
        let name: String
        let idle: Int
    }
    let servers: [Server]
    let asks: [Ask]
    let activity: Int
    /// Missing from hubs older than the agent count.
    var agents: [Agent]? = nil
    var trimmed: [String]? = nil
    var running: Int { servers.filter { $0.state == "running" }.count }
    var agentCount: Int { agents?.count ?? 0 }
    /// Agents that called a tool in the last 30 seconds.
    var busyAgents: Int { agents?.filter { $0.idle < 30 }.count ?? 0 }
}

private actor Control {
    private let session = URLSession(configuration: .ephemeral)

    private func post(_ body: Data) async throws -> Data {
        let file = URL.applicationSupportDirectory.appending(path: "XNotch/mcp/admin.token")
        let token = try String(contentsOf: file, encoding: .utf8)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:48721/control")!, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (data, _) = try await session.data(for: request)
        return data
    }

    func request(_ body: Data) async throws -> Snapshot {
        try await JSONDecoder().decode(Snapshot.self, from: post(body))
    }

    func login(_ name: String) async throws -> URL {
        struct Login: Decodable { let url: URL }
        let body = try JSONSerialization.data(withJSONObject: ["server": name, "action": "login"])
        return try await JSONDecoder().decode(Login.self, from: post(body)).url
    }
}

@MainActor
final class HubExtension: ObservableObject, XNotchExtension, NotchPageProviding, NotchAlertResponding, SettingsPaneProviding {
    static let id: ExtensionID = "mcp-hub"
    @Published var snapshot: Snapshot?
    @Published var pulse = false
    private var host: ExtensionHost?
    private var polling: Task<Void, Never>?
    private let control = Control()
    let lock = LockIn()
    private var sequence = 0
    /// The live activity currently in the closed notch's wings, to update only on visible changes.
    private var shownActivity: NotchAlert?
    @Published var showsAgents = true {
        didSet { host?.storage.defaults.set(showsAgents, forKey: "agentsActivity"); updateAgentsActivity() }
    }

    func activate(host: ExtensionHost) throws {
        self.host = host
        showsAgents = host.storage.defaults.object(forKey: "agentsActivity") as? Bool ?? true
        lock.configure(host.storage.defaults)
        lock.setHubLock = { [weak self] active in
            self?.send(["lock": active, "trim": active])
            self?.updateAgentsActivity()
        }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                let payload = self?.lock.active == true ? #"{"lock":true}"# : "{}"
                await self?.refresh(Data(payload.utf8))
                try? await Task.sleep(for: .seconds(self?.snapshot == nil ? 8 : 2))
            }
        }
    }

    func deactivate() {
        (host?.notch as? NotchActivityShowing)?.endActivity()
        shownActivity = nil
        lock.deactivate()
        polling?.cancel()
        polling = nil
        host = nil
    }

    @Published private(set) var signingIn = Set<String>()
    @Published private(set) var loginFailed: String?

    func signIn(_ name: String) {
        guard signingIn.insert(name).inserted else { return }
        loginFailed = nil
        Task {
            defer { signingIn.remove(name) }
            guard let url = try? await control.login(name),
                  NSWorkspace.shared.open(url) else {
                loginFailed = name
                return
            }
        }
    }

    func didOpen(_ alert: NotchAlert) {
        guard alert.value == "Sign in",
              snapshot?.servers.contains(where: {
                  $0.name == alert.title && $0.enabled && $0.auth?.state == "required"
              }) == true else { return }
        signIn(alert.title)
    }

    func send(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        Task { await refresh(data) }
    }

    private func refresh(_ data: Data) async {
        sequence += 1
        let current = sequence
        let next = try? await control.request(data)
        if let trimmed = next?.trimmed { lock.report(trimmed) }
        guard sequence == current, !Task.isCancelled, next != snapshot else { return }
        let previous = snapshot
        snapshot = next
        if previous?.running != next?.running { host?.notch.pagesDidChange() }
        if let ask = next?.asks.first, ask.id != previous?.asks.first?.id {
            host?.notch.showAlert(NotchAlert(symbol: "hand.raised.fill", tint: "#FFBD62",
                                            title: ask.server, value: "Review", page: "hub"))
        } else if let server = next?.servers.first(where: { server in
            guard server.enabled, server.auth?.state == "required" else { return false }
            let old = previous?.servers.first { $0.name == server.name }
            return old?.auth?.state != "required" || old?.auth?.alert != server.auth?.alert
        }) {
            host?.notch.showAlert(NotchAlert(symbol: "person.crop.circle.badge.key.fill", tint: "#FFBD62",
                                            title: server.name, value: "Sign in", page: "hub"))
        } else if let next, let previous, previous.activity != next.activity {
            // Tool calls only pulse the dashboard; the agents activity already shows the
            // notch is busy, and an alert per call flickered the wings constantly.
            pulse.toggle()
        }
        updateAgentsActivity()
    }

    /// While Lock-in is on, keeps "Agents · N" in the closed notch's wings. The entry
    /// animation leaves nothing on screen, so this is also what shows Lock-in is active.
    private func updateAgentsActivity() {
        guard let notch = host?.notch as? NotchActivityShowing else { return }
        guard showsAgents, lock.active else {
            if shownActivity != nil { notch.endActivity(); shownActivity = nil }
            return
        }
        let count = snapshot?.agentCount ?? 0, busy = snapshot?.busyAgents ?? 0
        let activity = NotchAlert(symbol: "bolt.fill", tint: "#72DBBA",
                                  title: "Agents", value: busy > 0 ? "\(count) · \(busy) busy" : "\(count)",
                                  page: "hub")
        guard activity != shownActivity else { return }
        notch.showActivity(activity)
        shownActivity = activity
    }

    var pages: [NotchPageDescriptor] {
        [NotchPageDescriptor(id: "hub", title: "MCP", symbol: "point.3.connected.trianglepath.dotted",
                             contentHeight: 300, badge: snapshot?.running)]
    }

    func makePageView(for page: NotchPageDescriptor, context: NotchPageContext) -> AnyView {
        AnyView(Dashboard(model: self).frame(width: context.size.width, height: context.size.height))
    }

    func makeSettingsPane() -> AnyView {
        AnyView(Form {
            Section("Notch") {
                Toggle("Show running agents in the notch during Lock-in", isOn: Binding(
                    get: { self.showsAgents }, set: { self.showsAgents = $0 }))
            }
            LockSettings(lock: lock)
            Section("Local MCP Hub") {
                Text("Install the LaunchAgent once, then import your client settings. The hub keeps running when XNotch quits.")
                Button("Reveal installer") {
                    if let file = Bundle(for: MCPHubPrincipal.self).resourceURL?.appending(path: "Hub/install.sh") {
                        NSWorkspace.shared.activateFileViewerSelecting([file])
                    }
                }
            }
        }.formStyle(.grouped))
    }
}
