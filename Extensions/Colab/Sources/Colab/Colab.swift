import SwiftUI
import XNotchKit

@objc(ColabPrincipal)
public final class ColabPrincipal: NSObject, XNotchExtensionPrincipal {
    public override init() { super.init() }
    @MainActor public func makeExtension() -> AnyObject { ColabExtension() }
}

@MainActor
final class ColabExtension: ObservableObject, XNotchExtension, NotchPageProviding, SettingsPaneProviding {
    static let id: ExtensionID = "colab"
    @Published var balances = [Balance]()
    @Published var status = "Connect a Mac in Settings."
    @Published var busy = false
    @Published var alias = ""
    private var host: ExtensionHost?
    private var work: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    func activate(host: ExtensionHost) throws {
        self.host = host
        alias = host.storage.defaults.string(forKey: "sshAlias") ?? ""
        if !alias.isEmpty { refresh() }
    }

    func deactivate() {
        work?.cancel()
        timer?.cancel()
        host = nil
    }

    func connect(_ value: String) {
        work?.cancel()
        timer?.cancel()
        busy = false
        balances = []
        alias = value
        host?.storage.defaults.set(value, forKey: "sshAlias")
        host?.notch.pagesDidChange()
        if value.isEmpty { status = "Connect a Mac in Settings." } else { refresh() }
    }

    func refresh() {
        guard !busy, !alias.isEmpty else { return }
        busy = true
        timer?.cancel()
        work = Task { [weak self, alias] in
            let result = try? await ColabReader.fetch(host: alias)
            guard !Task.isCancelled, let self else { return }
            busy = false
            if let result {
                balances = result
                status = result.allSatisfy { $0.units != nil } ? "Updated " + Date().formatted(date: .omitted, time: .shortened)
                    : "Check Colab sign-in on the remote Mac."
            } else {
                status = balances.isEmpty ? "Check SSH, the Mac login and Colab profiles." : "Offline · last known balances"
            }
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(600)) } catch { return }
                self?.refresh()
            }
        }
    }

    var pages: [NotchPageDescriptor] {
        alias.isEmpty ? [] : [NotchPageDescriptor(id: "balances", title: "Colab", symbol: "infinity", contentHeight: 144)]
    }

    func makePageView(for page: NotchPageDescriptor, context: NotchPageContext) -> AnyView {
        AnyView(ColabPage(model: self))
    }

    func makeSettingsPane() -> AnyView { AnyView(ColabSettings(model: self, draft: alias)) }
}

private struct ColabSettings: View {
    @ObservedObject var model: ColabExtension
    @State var draft: String
    var body: some View {
        Form {
            Section("Remote Mac") {
                TextField("SSH alias", text: $draft, prompt: Text("macmini"))
                Text("Every 10 minutes a temporary job runs each configured Colab profile’s usage command in the Mac’s logged-in session. Only balances, rates, assignment counts and profile names return here.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Connect") { model.connect(draft) }.disabled(!ColabReader.validHost(draft) || model.busy)
                    if !model.alias.isEmpty { Button("Disconnect") { model.connect(""); draft = "" } }
                    Text(model.busy ? "Checking…" : model.status).font(.caption)
                }
            }
        }.formStyle(.grouped)
    }
}

private struct ColabPage: View {
    @ObservedObject var model: ColabExtension
    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Label("Colab", systemImage: "infinity").foregroundStyle(.orange)
                Spacer()
                Text(model.busy ? "Checking…" : model.status).foregroundStyle(KitStyle.secondaryText)
                Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).disabled(model.busy).accessibilityLabel("Refresh Colab")
            }.font(.system(size: 11, weight: .semibold))
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    ForEach(model.balances) { balance in
                        BalanceCard(balance: balance)
                    }
                }
            }
        }.padding(6).foregroundStyle(KitStyle.primaryText)
    }
}

private struct BalanceCard: View {
    let balance: Balance

    var body: some View {
        let amount = balance.units.map { $0.formatted(.number.precision(.fractionLength(2))) + " CU" } ?? "Unavailable"
        let rate = balance.hourly.map { $0.formatted() + " CU/h" } ?? "—"
        let count = balance.assignments.map { "\($0) active" } ?? "—"
        VStack(alignment: .leading, spacing: 5) {
            Text(balance.id).foregroundStyle(KitStyle.secondaryText)
            Text(amount).font(.system(size: 20, weight: .semibold, design: .rounded))
            Text(rate + " · " + count).foregroundStyle(KitStyle.secondaryText)
        }
        .font(.system(size: 11, weight: .medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(KitStyle.fill, in: RoundedRectangle(cornerRadius: KitStyle.tileCornerRadius))
    }
}
