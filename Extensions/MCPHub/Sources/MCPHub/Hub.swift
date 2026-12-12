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
        let name, state: String
        let enabled: Bool
        let cpu, until: Double
        let rss, calls: Int
        let tools: [Tool]
    }
    struct Ask: Decodable, Equatable {
        let id, server, tool, client: String
    }
    let servers: [Server]
    let asks: [Ask]
    let activity: Int
    var trimmed: [String]? = nil
    var running: Int { servers.filter { $0.state == "running" }.count }
}

private actor Control {
    private let session = URLSession(configuration: .ephemeral)

    func request(_ body: Data) async throws -> Snapshot {
        let file = URL.applicationSupportDirectory.appending(path: "XNotch/mcp/admin.token")
        let token = try String(contentsOf: file, encoding: .utf8)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:48721/control")!, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (data, _) = try await session.data(for: request)
        return try JSONDecoder().decode(Snapshot.self, from: data)
    }
}

@MainActor
final class HubExtension: ObservableObject, XNotchExtension, NotchPageProviding, SettingsPaneProviding {
    static let id: ExtensionID = "mcp-hub"
    @Published var snapshot: Snapshot?
    @Published var pulse = false
    private var host: ExtensionHost?
    private var polling: Task<Void, Never>?
    private let control = Control()
    let lock = LockIn()
    private var sequence = 0

    func activate(host: ExtensionHost) throws {
        self.host = host
        lock.configure(host.storage.defaults)
        lock.setHubLock = { [weak self] active in
            self?.send(["lock": active, "trim": active])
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
        lock.deactivate()
        polling?.cancel()
        polling = nil
        host = nil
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
        } else if let next, let previous, previous.activity != next.activity {
            pulse.toggle()
            if host?.notch.isOpen == false {
                host?.notch.showAlert(NotchAlert(symbol: "waveform", tint: "#72DBBA",
                                                title: "MCP", value: "\(next.running) live", page: "hub"))
            }
        }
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
