import SwiftUI

struct Dashboard: View {
    @ObservedObject var model: HubExtension

    var body: some View {
        // The notch is always black, so draw for a dark background whatever the system appearance.
        content
            .environment(\.colorScheme, .dark)
            .foregroundStyle(.white)
    }

    /// Running and failing servers first, then the rest that are on, then the ones switched off.
    private func ordered(_ servers: [Snapshot.Server]) -> [Snapshot.Server] {
        func rank(_ s: Snapshot.Server) -> Int {
            switch (s.state, s.enabled) {
            case ("running", _): 0
            case ("error", _): 1
            case (_, true): 2
            default: 3
            }
        }
        return servers.sorted { (rank($0), $0.name) < (rank($1), $1.name) }
    }

    @ViewBuilder private var content: some View {
        if let snapshot = model.snapshot {
            VStack(spacing: 10) {
                HStack(spacing: 7) {
                    Image(systemName: "waveform").foregroundStyle(.mint)
                        .symbolEffect(.pulse, value: model.pulse)
                    Text("\(snapshot.agentCount) \(snapshot.agentCount == 1 ? "agent" : "agents")").bold()
                    Text("·  \(snapshot.running) servers running  ·  \(snapshot.servers.reduce(0) { $0 + $1.calls }) calls today")
                        .foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    LockButton(lock: model.lock)
                }
                LockSummary(lock: model.lock)
                if let ask = snapshot.asks.first {
                    HStack {
                        VStack(alignment: .leading) {
                            Text("\(ask.server)  /  \(ask.tool)").bold()
                            Text(ask.client).foregroundStyle(.secondary)
                        }.lineLimit(1)
                        Spacer()
                        Button("Deny") { model.send(["decision": ask.id, "allow": false]) }
                        Button("Allow once") { model.send(["decision": ask.id, "allow": true]) }
                            .buttonStyle(.borderedProminent).tint(.mint)
                    }.padding(9).background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
                }
                if snapshot.servers.isEmpty {
                    ContentUnavailableView("No servers imported", systemImage: "tray")
                } else {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(ordered(snapshot.servers), id: \.name) { server in
                                row(server)
                            }
                        }
                        .padding(.top, 6)
                        // Lets the last row scroll fully out of the bottom fade.
                        .padding(.bottom, 30)
                    }
                    .scrollIndicators(.never)
                    // The host clips the page to a hard rectangle. Rows dissolve at both
                    // edges instead of being cut, as in Walkie's conversation list.
                    .mask(VStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 8)
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 36)
                    })
                }
            }.font(.system(size: 12)).padding(.horizontal, 4)
        } else {
            VStack {
                LockButton(lock: model.lock)
                LockSummary(lock: model.lock)
                ContentUnavailableView("Hub offline", systemImage: "bolt.slash",
                                   description: Text("Find the LaunchAgent installer in MCP Hub settings."))
            }
        }
    }

    private func row(_ server: Snapshot.Server) -> some View {
        HStack(spacing: 9) {
            Circle().fill(server.state == "running" ? Color.mint : server.state == "error" ? .red : .gray)
                .frame(width: 6, height: 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(server.name).fontWeight(.medium).lineLimit(1)
                if server.until > Date.now.timeIntervalSince1970 {
                    Text("Off until \(Date(timeIntervalSince1970: server.until), style: .time)")
                } else if model.loginFailed == server.name {
                    Text("Sign-in failed · Try again").foregroundStyle(.orange)
                } else if server.auth?.state == "required" {
                    Text("Needs sign-in").foregroundStyle(.orange)
                } else if server.auth != nil && server.state == "error" {
                    Text("Unavailable").foregroundStyle(.secondary)
                } else if server.auth?.state == "signedIn" {
                    if let expiry = server.auth?.expires {
                        Text("Signed in · Expires \(Date(timeIntervalSince1970: expiry), style: .time)")
                            .foregroundStyle(.secondary).lineLimit(1)
                    } else {
                        Text("Signed in").foregroundStyle(.secondary)
                    }
                } else {
                    Text(server.state.capitalized).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if server.auth?.state == "required" {
                Button(model.signingIn.contains(server.name) ? "Opening…" : "Sign in") {
                    model.signIn(server.name)
                }
                .buttonStyle(.borderedProminent).tint(.mint).controlSize(.small)
                .disabled(!server.enabled || model.signingIn.contains(server.name))
            } else if server.auth == nil {
                Text("\(server.rss / 1048576) MB").help(String(format: "%.1f%% CPU", server.cpu))
            }
            Text("\(server.calls) calls").frame(width: 66, alignment: .trailing)
            Menu {
                if server.auth?.hasGrant == true {
                    Button("Sign out") { model.send(["server": server.name, "action": "logout"]) }
                } else if server.auth?.state == "unknown" {
                    Button("Sign in") { model.signIn(server.name) }.disabled(!server.enabled)
                }
                Button("Off for 1 hour") { model.send(["server": server.name, "action": "hour"]) }
                Divider()
                ForEach(server.tools, id: \.name) { tool in
                    Menu("\(tool.name) · \(tool.enabled ? (tool.ask ? "Ask" : "On") : "Off")") {
                        ForEach(["on", "ask", "hour", "off"], id: \.self) { action in
                            Button(action == "hour" ? "Off for 1 hour" : action.capitalized) {
                                model.send(["server": server.name, "tool": tool.name, "action": action])
                            }
                        }
                    }
                }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            Toggle(server.name, isOn: Binding(get: { server.enabled }, set: {
                model.send(["server": server.name, "action": $0 ? "on" : "off"])
            })).labelsHidden().toggleStyle(.switch).controlSize(.mini).tint(.mint)
        }.monospacedDigit().padding(.horizontal, 10).frame(height: 42)
            .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 11))
    }
}
