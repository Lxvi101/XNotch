import SwiftUI

struct Dashboard: View {
    @ObservedObject var model: HubExtension

    var body: some View {
        if let snapshot = model.snapshot {
            VStack(spacing: 10) {
                HStack(spacing: 7) {
                    Image(systemName: "waveform").foregroundStyle(.mint)
                        .symbolEffect(.pulse, value: model.pulse)
                    Text("\(snapshot.running) running").bold()
                    Text("·  \(snapshot.servers.reduce(0) { $0 + $1.calls }) calls today").foregroundStyle(.secondary)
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
                            ForEach(snapshot.servers, id: \.name) { server in
                                row(server)
                            }
                        }
                    }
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
                } else {
                    Text(server.state.capitalized).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text("\(server.rss / 1048576) MB").help(String(format: "%.1f%% CPU", server.cpu))
            Text("\(server.calls) calls").frame(width: 66, alignment: .trailing)
            Menu {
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
