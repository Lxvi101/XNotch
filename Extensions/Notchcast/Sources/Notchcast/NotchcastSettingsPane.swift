import SwiftUI
import XNotchKit

struct NotchcastSettingsPane: View {
    @ObservedObject var installer: NotchcastInstaller

    var body: some View {
        Form {
            app
            if installer.isInstalled { using }
        }
        .formStyle(.grouped)
        .task { installer.refresh() }
    }

    private var app: some View {
        Section {
            LabeledContent {
                if installer.isWorking {
                    ProgressView().controlSize(.small)
                } else if !installer.isInstalled {
                    Button("Install") { Task { await installer.install() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(installer.bundled == nil)
                } else if installer.needsUpdate {
                    Button("Update") { Task { await installer.install(open: false) } }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("Open") { Task { await installer.launch() } }
                }
            } label: {
                Text("Notchcast")
                Text(status)
            }
            if let error = installer.error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
        } footer: {
            Text("Install puts Notchcast in your Applications folder and opens it. It runs as its own app, with its own shortcut and permissions, and XNotch updates it whenever XNotch updates.")
                .foregroundStyle(.secondary)
        }
    }

    private var status: String {
        guard installer.isInstalled else {
            return installer.bundled == nil
                ? "This build of XNotch doesn't include it."
                : "A fast launcher for apps, commands, clipboard history and more."
        }
        let version = installer.installedVersion.map { "Version \($0)" } ?? "Installed"
        if installer.needsUpdate {
            return "\(version). \(installer.bundledVersion.map { "Version \($0)" } ?? "A newer version") is ready."
        }
        return installer.isRunning ? "\(version), running." : "\(version), not running."
    }

    private var using: some View {
        Section {
            LabeledContent("Launcher") {
                Button("Open Notchcast") { Task { await installer.launch() } }
            }
            LabeledContent("Shortcut, hotkeys and permissions") {
                Button("Notchcast Settings…") { installer.openSettings() }
            }
            LabeledContent("Remove") {
                Button("Move to Trash", role: .destructive) { Task { await installer.uninstall() } }
            }
        } footer: {
            Text("Notchcast's own settings choose its shortcut and whether it opens at login. Move to Trash removes the app to the Trash and keeps its settings.")
                .foregroundStyle(.secondary)
        }
    }
}
