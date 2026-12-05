import AppKit
import XNotchKit
import SwiftUI

/// Settings → Extensions: every extension XNotch can run, in one list. The
/// switch turns one on or off; clicking it opens its settings, or, while it's
/// off, its store page.
struct ExtensionsPane: View {
    @ObservedObject var extensions: ExtensionManager
    /// Turning one on or off changes Preferences, which the list reads.
    @ObservedObject var preferences: Preferences
    @ObservedObject var navigation: SettingsNavigation

    var body: some View {
        if let route = navigation.extensionRoute, let entry = extensions.entries.first(where: { $0.id == route.id }) {
            DrillIn(back: "Extensions", title: entry.manifest.name, onBack: { navigation.extensionRoute = nil }) {
                destination(route, entry)
            }
            .id(route)
        } else {
            list
        }
    }

    @ViewBuilder
    private func destination(_ route: ExtensionRoute, _ entry: ExtensionManager.Entry) -> some View {
        // An extension without settings, or one that can't run, shows its store page.
        if case .settings(let id) = route, let pane = extensions.settingsPane(for: id) {
            pane
        } else {
            ExtensionDetailView(entry: entry, extensions: extensions, navigation: navigation)
        }
    }

    private var on: [ExtensionManager.Entry] { extensions.entries.filter { extensions.isEnabled($0.id) } }
    private var off: [ExtensionManager.Entry] { extensions.entries.filter { !extensions.isEnabled($0.id) } }

    private var list: some View {
        Form {
            if extensions.entries.isEmpty {
                ContentUnavailableView("No Extensions", systemImage: "puzzlepiece.extension",
                                       description: Text("Put a .xnext bundle in the extensions folder and restart XNotch."))
            }
            section("On", on)
            section("Off", off)
            Section {
                HStack {
                    Text("Extensions are .xnext bundles built with XNotchKit. Put one in the extensions folder and restart XNotch.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 12)
                    Button("Show in Finder") { NSWorkspace.shared.open(ExtensionManager.userDirectory) }
                    Button("SDK Guide") {
                        if let guide = Bundle.main.url(forResource: "XNotchKit", withExtension: "md") {
                            NSWorkspace.shared.open(guide)
                        }
                    }
                }
                .controlSize(.small)
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func section(_ title: LocalizedStringKey, _ entries: [ExtensionManager.Entry]) -> some View {
        if !entries.isEmpty {
            Section(title) {
                ForEach(entries) { entry in
                    ExtensionRow(entry: entry, isOn: extensions.isEnabled(entry.id),
                                 onToggle: { on in withAnimation(.snappy) { extensions.setEnabled(on, for: entry.id) } },
                                 onOpen: {
                                     navigation.extensionRoute = extensions.isEnabled(entry.id)
                                         ? .settings(entry.id) : .details(entry.id)
                                 })
                }
            }
        }
    }
}

private struct ExtensionRow: View {
    let entry: ExtensionManager.Entry
    let isOn: Bool
    let onToggle: (Bool) -> Void
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    SettingsIcon(symbol: entry.manifest.symbol,
                                 color: entry.manifest.tint.flatMap(Color.init(hex:)) ?? .blue, size: 28)
                        .saturation(isOn ? 1 : 0)
                        .opacity(isOn ? 1 : 0.55)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.manifest.name)
                        Text(entry.failure ?? entry.manifest.summary)
                            .font(.callout)
                            .foregroundStyle(entry.failure == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 12)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Toggle("Turn on \(entry.manifest.name)", isOn: Binding(get: { isOn }, set: onToggle))
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
                // One that can't run can still be turned off, but not on.
                .disabled(entry.failure != nil && !isOn)
            Button(action: onOpen) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 12, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isOn ? "\(entry.manifest.name) Settings" : "About \(entry.manifest.name)")
        }
        .padding(.vertical, 2)
    }
}

// MARK: Detail

struct ExtensionDetailView: View {
    let entry: ExtensionManager.Entry
    @ObservedObject var extensions: ExtensionManager
    @ObservedObject var navigation: SettingsNavigation

    private var installed: Bool { extensions.isEnabled(entry.id) }
    private var previewCount: Int { max(entry.previewURLs.count, 1) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(0..<previewCount, id: \.self) { index in
                            ExtensionPreview(entry: entry, index: index)
                                .frame(width: 420, height: 262)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.quaternary))
                        }
                    }
                }
                if let failure = entry.failure {
                    Label(failure, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
                Text(entry.manifest.description ?? entry.manifest.summary)
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Divider()
                information
            }
            .padding(24)
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            ExtensionIcon(manifest: entry.manifest, size: 88)
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.manifest.name).font(.title.weight(.bold))
                Text(entry.manifest.summary)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                HStack(spacing: 8) {
                    if installed {
                        Button("Remove", role: .destructive) {
                            withAnimation(.snappy) { extensions.setEnabled(false, for: entry.id) }
                        }
                        if extensions.settingsPane(for: entry.id) != nil {
                            Button("Settings…") { navigation.extensionRoute = .settings(entry.id) }
                        }
                    } else {
                        Button("Get") {
                            withAnimation(.snappy) { extensions.setEnabled(true, for: entry.id) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(entry.failure != nil)
                    }
                }
                .buttonBorderShape(.capsule)
                .padding(.top, 6)
            }
        }
    }

    private var information: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Information").font(.title3.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 6) {
                infoRow("Developer", entry.manifest.creator?.name ?? "Unknown")
                infoRow("Version", entry.manifest.version)
                infoRow("Requires", "XNotchKit \(entry.manifest.kit.minAPI)")
                infoRow("Source", entry.isBuiltIn ? "Built into XNotch" : "Extensions folder")
            }
            if let link = entry.manifest.creator?.url.flatMap(URL.init(string:)) {
                Link("Developer Website", destination: link).font(.callout)
            }
        }
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value)
        }
        .font(.callout)
    }
}

// MARK: Artwork

/// The extension's tile, with a little depth for the store.
private struct ExtensionIcon: View {
    let manifest: ExtensionManifest
    let size: CGFloat

    var body: some View {
        SettingsIcon(symbol: manifest.symbol, color: manifest.tint.flatMap(Color.init(hex:)) ?? .blue, size: size)
            .shadow(color: .black.opacity(0.18), radius: size * 0.06, y: size * 0.03)
    }
}

/// One of the manifest's preview images, or, when it has none, a card drawn
/// from the extension's symbol and tint: its page opening under a notch.
struct ExtensionPreview: View {
    let entry: ExtensionManager.Entry
    let index: Int

    var body: some View {
        let urls = entry.previewURLs
        if urls.indices.contains(index), let image = NSImage(contentsOf: urls[index]) {
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
        } else {
            GeneratedPreview(manifest: entry.manifest)
        }
    }
}

private struct GeneratedPreview: View {
    let manifest: ExtensionManifest

    var body: some View {
        let tint = manifest.tint.flatMap(Color.init(hex:)) ?? .blue
        GeometryReader { proxy in
            let size = proxy.size
            ZStack {
                Rectangle().fill(.black)
                LinearGradient(colors: [tint.opacity(0.95), tint.opacity(0.55)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: manifest.symbol)
                    .font(.system(size: size.height * 0.9, weight: .bold))
                    .foregroundStyle(.white.opacity(0.12))
                    .rotationEffect(.degrees(-12))
                    .offset(x: size.width * 0.32, y: size.height * 0.22)
                // The open notch, showing the extension's page.
                UnevenRoundedRectangle(bottomLeadingRadius: size.height * 0.12,
                                       bottomTrailingRadius: size.height * 0.12, style: .continuous)
                    .fill(.black)
                    .frame(width: size.width * 0.58, height: size.height * 0.5)
                    .overlay {
                        HStack(spacing: size.height * 0.05) {
                            SettingsIcon(symbol: manifest.symbol, color: tint, size: size.height * 0.16)
                            VStack(alignment: .leading, spacing: size.height * 0.025) {
                                Text(manifest.name)
                                    .font(.system(size: max(size.height * 0.065, 8), weight: .semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                ForEach([0.9, 0.65], id: \.self) { width in
                                    Capsule()
                                        .fill(.white.opacity(0.22))
                                        .frame(width: size.width * 0.28 * width, height: max(size.height * 0.022, 2))
                                }
                            }
                        }
                        .padding(.top, size.height * 0.06)
                    }
                    .shadow(color: .black.opacity(0.35), radius: size.height * 0.05, y: size.height * 0.02)
                    .frame(maxHeight: .infinity, alignment: .top)
            }
        }
    }
}
