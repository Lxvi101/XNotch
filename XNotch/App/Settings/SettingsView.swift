import AppKit
import XNotchKit
import SwiftUI

/// A place Settings can be opened at, from a link, the notch or a menu.
enum SettingsPane: Hashable {
    case general, music, lockScreen, shelf, extensions, changelog, about
    case extensionPane(ExtensionID)
}

/// The toolbar tabs, like Safari's or Finder's settings. Extensions share one
/// tab however many are installed, so the window never grows a long sidebar.
enum SettingsTab: Int, CaseIterable {
    case general, notch, tray, extensions, about

    var title: String {
        switch self {
        case .general: "General"
        case .notch: "Notch"
        case .tray: "Tray"
        case .extensions: "Extensions"
        case .about: "About"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .notch: "rectangle.topthird.inset.filled"
        case .tray: "tray.full"
        case .extensions: "puzzlepiece.extension"
        case .about: "info.circle"
        }
    }
}

/// What a tab shows inside: the Extensions list or one extension, About or What's New.
enum ExtensionRoute: Hashable {
    /// Its settings, or its store page when it has none.
    case settings(ExtensionID)
    case details(ExtensionID)

    var id: ExtensionID {
        switch self {
        case .settings(let id), .details(let id): id
        }
    }
}

@MainActor
final class SettingsNavigation: ObservableObject {
    @Published var tab: SettingsTab = .general {
        didSet { if tab != oldValue { onTabChange?(tab) } }
    }
    @Published var extensionRoute: ExtensionRoute?
    @Published var showsChangelog = false
    /// The window's tab bar follows `tab` through this.
    var onTabChange: ((SettingsTab) -> Void)?

    func go(to pane: SettingsPane) {
        switch pane {
        case .general: tab = .general
        case .music, .lockScreen: tab = .notch
        case .shelf: tab = .tray
        case .extensions:
            extensionRoute = nil
            tab = .extensions
        case .extensionPane(let id):
            extensionRoute = .settings(id)
            tab = .extensions
        case .changelog:
            showsChangelog = true
            tab = .about
        case .about:
            showsChangelog = false
            tab = .about
        }
    }
}

/// One tab's content. Each tab is its own hosting view in the window's tab controller.
struct SettingsView: View {
    let tab: SettingsTab
    @ObservedObject var navigation: SettingsNavigation
    @ObservedObject var preferences: Preferences
    @ObservedObject var extensions: ExtensionManager
    @ObservedObject var updater: SoftwareUpdater
    let shelf: ShelfStore
    let media: NowPlayingService
    let onPreviewLockScreen: () -> Void
    let onReplayOnboarding: () -> Void
    let onReviewPermissions: () -> Void

    var body: some View {
        content
            .frame(minWidth: 680, maxWidth: .infinity, minHeight: 460, maxHeight: .infinity)
    }

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .general:
            GeneralPane(preferences: preferences, permissions: .shared, extensions: extensions,
                        onReplayOnboarding: onReplayOnboarding, onReviewPermissions: onReviewPermissions)
        case .notch:
            NotchPane(preferences: preferences, extensions: extensions, media: media, onPreviewLockScreen: onPreviewLockScreen)
        case .tray:
            ShelfPane(shelf: shelf)
        case .extensions:
            ExtensionsPane(extensions: extensions, preferences: preferences, navigation: navigation)
        case .about:
            if navigation.showsChangelog {
                DrillIn(back: "About", title: "What's New", onBack: { navigation.showsChangelog = false }) {
                    ChangelogPane()
                }
            } else {
                AboutPane(updater: updater, onShowChangelog: { navigation.showsChangelog = true })
            }
        }
    }
}

/// A page opened from a list in a tab, with a way back. There's no sidebar to
/// go back with, and the toolbar belongs to the tabs.
struct DrillIn<Content: View>: View {
    let back: String
    let title: String
    let onBack: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(action: onBack) {
                    Label(back, systemImage: "chevron.left")
                }
                .buttonStyle(.borderless)
                .keyboardShortcut("[", modifiers: .command)
                Spacer()
            }
            .overlay {
                Text(title).font(.headline).lineLimit(1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// System Settings' coloured rounded-square icon.
struct SettingsIcon: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 20

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            .fill(color.gradient)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.55, weight: .semibold))
                    .foregroundStyle(.white)
            }
    }
}

// MARK: Panes

private struct GeneralPane: View {
    @ObservedObject var preferences: Preferences
    @ObservedObject var permissions: PermissionCenter
    @ObservedObject var extensions: ExtensionManager
    let onReplayOnboarding: () -> Void
    let onReviewPermissions: () -> Void
    /// What running extensions still lack. Extensions don't announce grants,
    /// so it's asked again every couple of seconds while the pane shows.
    @State private var extensionPermissions: [ExtensionManager.PendingPermission] = []

    var body: some View {
        Form {
            Section {
                Toggle("Open XNotch at login", isOn: Binding(
                    get: { preferences.launchesAtLogin },
                    set: { preferences.setLaunchesAtLogin($0) }
                ))
                Toggle("Haptic feedback", isOn: $preferences.hapticsEnabled)
            }
            Section {
                ForEach(Permission.requested) { permission in
                    PermissionRow(permission: permission, isGranted: permissions.isGranted(permission),
                                  isRequesting: permissions.activeRequest == permission) {
                        permissions.request(permission)
                    }
                }
                ForEach(extensionPermissions, id: \.key) { pending in
                    ExtensionPermissionRow(pending: pending, onRequest: onReviewPermissions)
                }
            } header: {
                Text("Permissions")
            } footer: {
                Text("XNotch opens the right place in System Settings and shows you what to drag where.")
                    .foregroundStyle(.secondary)
            }
            .task {
                while !Task.isCancelled {
                    let pending = extensions.pendingPermissions
                    if pending.map(\.key) != extensionPermissions.map(\.key) {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { extensionPermissions = pending }
                    }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
            Section {
                LabeledContent("Settings", value: "⌘ ,")
                LabeledContent("Close the notch", value: "esc")
                LabeledContent("Tray: Quick Look, delete", value: "space, ⌫")
            } header: {
                Text("Keyboard")
            } footer: {
                Text("Shortcuts work when you've opened the notch with a click, or clicked into it.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Button("Show Welcome Tour", action: onReplayOnboarding)
                Button("Quit XNotch", role: .destructive) { NSApp.terminate(nil) }
            }
        }
        .formStyle(.grouped)
    }
}

/// Everything the notch itself shows: the pills, the pages, which display, Music and the Lock Screen.
private struct NotchPane: View {
    @ObservedObject var preferences: Preferences
    @ObservedObject var extensions: ExtensionManager
    let media: NowPlayingService
    let onPreviewLockScreen: () -> Void
    @State private var screens = DisplayOption.connected

    /// Every page the notch can show, in the user's order. Music is listed
    /// whenever it's on, even with nothing playing.
    private var pages: [PageInfo] {
        var infos: [PageInfo] = []
        if preferences.showsMediaInNotch {
            infos.append(PageInfo(page: .media, title: "Music", symbol: "music.note", badge: 0))
        }
        infos.append(PageInfo(page: .shelf, title: "Tray", symbol: "tray.full.fill", badge: 0))
        infos += extensions.pageProviders.flatMap { id, provider in
            provider.pages.map { PageInfo(page: .extensionPage(id, $0.id), title: $0.title, symbol: $0.symbol, badge: 0) }
        }
        return PageOrder.sorted(infos, by: preferences.pageOrder)
    }

    /// The pages list: shown pages, then a "Hidden" divider, then hidden ones.
    private enum PageRow: Identifiable {
        case page(PageInfo)
        case hiddenDivider

        var id: String {
            switch self {
            case .page(let info): info.id
            case .hiddenDivider: "hidden-divider"
            }
        }
    }

    private var pageRows: [PageRow] {
        let pages = pages
        let hidden = pages.filter { preferences.hiddenPages.contains($0.id) }
        let shown = pages.filter { !preferences.hiddenPages.contains($0.id) }
        return shown.map(PageRow.page) + [.hiddenDivider] + hidden.map(PageRow.page)
    }

    /// Where a row may be dragged: anywhere, but the shelf and Music stay
    /// above the divider, and the divider stays put.
    private func pageRowRange(_ row: PageRow, in rows: [PageRow]) -> ClosedRange<Int>? {
        guard case .page(let info) = row else { return nil }
        guard [OpenPage.shelf, OpenPage.media].contains(info.page) else { return 0...(rows.count - 1) }
        let divider = rows.firstIndex { $0.id == PageRow.hiddenDivider.id } ?? rows.count
        return 0...max(0, divider - 1)
    }

    /// Dragging a row past the divider hides it, back above shows it.
    private func movePageRow(_ row: PageRow, to index: Int) {
        let rows = pageRows
        guard case .page(let moved) = row else { return }
        var arranged = rows.filter { $0.id != moved.id }
        arranged.insert(row, at: min(index, arranged.count))
        guard let divider = arranged.firstIndex(where: { $0.id == PageRow.hiddenDivider.id }) else { return }
        let listed = rows.compactMap { if case .page(let info) = $0 { info } else { nil } }
        let nowHidden = Set(arranged[(divider + 1)...].map(\.id))
        guard nowHidden.isDisjoint(with: [OpenPage.shelf.id, OpenPage.media.id]) else { return }
        preferences.hiddenPages = preferences.hiddenPages.subtracting(listed.map(\.id)).union(nowHidden)
        preferences.pageOrder = PageOrder.moving(moved.page, to: index > divider ? index - 1 : index, among: listed,
                                                 in: preferences.pageOrder)
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $preferences.showsDestinationPills) {
                    Text("Show destinations on hover")
                    Text("Hover over the notch to see your pages. Click a destination to open it.")
                }
                Picker("Destinations show", selection: Binding(
                    get: { PillLabels.iconOnly(preferences, extensions) },
                    set: { preferences.pillsIconOnlyChoice = $0 }
                )) {
                    Text("Icon and name").tag(false)
                    Text("Icon only").tag(true)
                }
                .disabled(!preferences.showsDestinationPills)
            } header: {
                Text("Notch")
            }
            Section {
                Toggle(isOn: $preferences.showsOnAllDisplays) {
                    Text("Show on all displays")
                    Text("Each display gets its own notch. One without a camera notch gets one drawn at the top.")
                }
                Picker("Display", selection: $preferences.notchDisplay) {
                    Text("Automatic").tag(String?.none)
                    ForEach(screens) { Text($0.name).tag(String?.some($0.id)) }
                    if let picked = preferences.notchDisplay, !screens.contains(where: { $0.id == picked }) {
                        Text("Not connected").tag(String?.some(picked))
                    }
                }
                .disabled(preferences.showsOnAllDisplays)
                Picker("Drawn notch height", selection: $preferences.drawnNotchHeight) {
                    Text("Match the menu bar").tag(DrawnNotchHeight.menuBar)
                    Text("Match a real notch").tag(DrawnNotchHeight.notch)
                }
            } header: {
                Text("Displays")
            } footer: {
                Text("Automatic puts the notch on the built-in display's notch, else on the display with the menu bar. A display that isn't connected hands it back to Automatic.")
                    .foregroundStyle(.secondary)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
                screens = DisplayOption.connected
            }
            Section {
                let rows = pageRows
                ReorderableRows(rows, range: { pageRowRange($0, in: rows) }, onMove: movePageRow) { row in
                    switch row {
                    case .page(let info):
                        HStack(spacing: 10) {
                            Image(systemName: info.symbol)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 20)
                            Text(info.title)
                        }
                    case .hiddenDivider:
                        Text("Hidden")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Pages")
            } footer: {
                Text("Drag to reorder or move a page below Hidden. The tray and Music stay in the list. Music appears only during playback. In the open notch, use the menu on the right for extra pages or press Control-Tab to cycle through them.")
                    .foregroundStyle(.secondary)
            }
            MusicSections(preferences: preferences, media: media)
            LockScreenSections(preferences: preferences, media: media, onPreview: onPreviewLockScreen)
        }
        .formStyle(.grouped)
    }
}

private struct DisplayOption: Identifiable {
    let id: String
    let name: String

    @MainActor static var connected: [DisplayOption] {
        NSScreen.screens.compactMap { screen in screen.displayID.map { DisplayOption(id: $0, name: screen.localizedName) } }
    }
}

/// A permission an extension still needs. Allowing it runs the checkup, which asks for it the way
/// the welcome tour does.
private struct ExtensionPermissionRow: View {
    let pending: ExtensionManager.PendingPermission
    let onRequest: () -> Void

    var body: some View {
        let permission = pending.permission
        HStack(spacing: 12) {
            SettingsIcon(symbol: permission.symbol, color: permission.tint.flatMap(Color.init(hex:)) ?? .gray, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(permission.title)")
                Text("\(pending.extensionName) · \(permission.detail). \(permission.reason)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Button("Allow…", action: onRequest)
        }
        .padding(.vertical, 2)
    }
}

private struct PermissionRow: View {
    let permission: Permission
    let isGranted: Bool
    let isRequesting: Bool
    let onRequest: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            SettingsIcon(symbol: permission.symbol, color: Color(nsColor: permission.tint), size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(permission.title)
                Text(permission.reason)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if isGranted {
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(.green)
            } else if isRequesting {
                ProgressView().controlSize(.small)
            } else {
                Button("Allow…", action: onRequest)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct MusicSections: View {
    @ObservedObject var preferences: Preferences
    @ObservedObject var media: NowPlayingService

    var body: some View {
        Group {
            Section("Music") {
                Toggle(isOn: $preferences.showsMediaInNotch) {
                    Text("Show Now Playing in the notch")
                    Text("Artwork and a visualizer sit beside the camera while something plays. Hover the right side for play and pause.")
                }
                Picker(selection: $preferences.musicWingIndicator) {
                    Text("Visualizer").tag(MusicWingIndicator.visualizer)
                    Text("Play/pause symbol").tag(MusicWingIndicator.playPause)
                } label: {
                    Text("Right of the camera")
                    Text("The symbol stays still, for anyone who finds the moving bars distracting.")
                }
                .disabled(!preferences.showsMediaInNotch)
                Toggle(isOn: $preferences.showsHeadphonesInNotch) {
                    Text("Show headphones when they connect")
                    Text("AirPods, Beats and other Bluetooth headphones and speakers appear beside the camera for a moment, with their battery.")
                }
            }
            Section {
                Toggle(isOn: $preferences.prefersMusicApps) {
                    Text("Prefer your music apps")
                    Text("The notch follows and controls your music, even when a video starts somewhere else. Off shows whatever played last.")
                }
                Toggle(isOn: $preferences.showsOtherMedia) {
                    Text("Show other players when there's no music")
                    Text("Videos, podcasts and anything else that plays.")
                }
                .disabled(!preferences.prefersMusicApps)
            } header: {
                Text("Music apps")
            }
            Section {
                ReorderableRows(preferences.musicProviderOrder, onMove: moveProvider) { provider in
                    MusicProviderRow(provider: provider, problem: media.sourceProblems[provider],
                                     isOn: isEnabled(provider), onRetry: { media.retry(provider) })
                }
                .disabled(!preferences.prefersMusicApps)
            } footer: {
                Text("Drag to set the order. If two apps play at once, the higher one shows. macOS asks once per app before XNotch may control Spotify or Apple Music.")
                    .foregroundStyle(.secondary)
            }
            Section("Now Playing") {
                if let track = media.track {
                    HStack(spacing: 12) {
                        ArtworkView(image: media.artwork, cornerRadius: 6)
                            .frame(width: 44, height: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.title.isEmpty ? "Unknown title" : track.title).fontWeight(.medium)
                            Text(track.artist).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(appName(track.bundleIdentifier)).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                } else {
                    Text("Nothing is playing.").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func moveProvider(_ provider: MusicProvider, to index: Int) {
        var order = preferences.musicProviderOrder.filter { $0 != provider }
        order.insert(provider, at: min(index, order.count))
        preferences.musicProviderOrder = order
    }

    private func isEnabled(_ provider: MusicProvider) -> Binding<Bool> {
        Binding(
            get: { !preferences.disabledMusicProviders.contains(provider) },
            set: { isOn in
                if isOn {
                    preferences.disabledMusicProviders.remove(provider)
                } else {
                    preferences.disabledMusicProviders.insert(provider)
                }
            }
        )
    }

    private func appName(_ bundleIdentifier: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else { return "" }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}

/// A music app in the priority list, with what keeps XNotch from controlling it.
private struct MusicProviderRow: View {
    let provider: MusicProvider
    let problem: MusicSourceStatus?
    @Binding var isOn: Bool
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(provider.name)
                if let detail {
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            if problem != nil {
                Button(problem == .denied && provider != .youTubeMusic ? "Allow…" : "Try Again", action: resolve)
            }
            Toggle(provider.name, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
        }
    }

    private var detail: String? {
        switch (problem, provider) {
        case (.denied, .youTubeMusic): "Pear Desktop turned down XNotch's request."
        case (.denied, _): "XNotch isn't allowed to control \(provider.name)."
        case (.unreachable, _): "Turn on the API Server plugin in Pear Desktop."
        case (_, .youTubeMusic): "Fully controlled in Pear Desktop. In a browser, a video can still take over."
        default: nil
        }
    }

    private func resolve() {
        if problem == .denied, provider != .youTubeMusic,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
        onRetry()
    }
}

private struct LockScreenSections: View {
    @ObservedObject var preferences: Preferences
    let media: NowPlayingService
    let onPreview: () -> Void

    @StateObject private var previewState: LockScreenCardState = {
        let state = LockScreenCardState()
        state.presented = true
        return state
    }()

    var body: some View {
        Group {
            Section("Lock Screen") {
                Toggle(isOn: $preferences.lockScreenMediaEnabled) {
                    Text("Media controls on the Lock Screen")
                    Text("While your Mac is locked and something is playing, a Now Playing card sits below the clock.")
                }
            }
            Section {
                LockScreenMediaCard(media: media, state: previewState, blending: .withinWindow)
                    .scaleEffect(0.82)
                    .frame(height: 170)
                    .frame(maxWidth: .infinity)
                    .background {
                        LinearGradient(colors: [Color(red: 0.16, green: 0.24, blue: 0.48), Color(red: 0.55, green: 0.3, blue: 0.5)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .allowsHitTesting(false)
                    .opacity(preferences.lockScreenMediaEnabled ? 1 : 0.4)
                    .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
                HStack {
                    Spacer()
                    Button("Preview on Desktop", action: onPreview)
                        .disabled(!preferences.lockScreenMediaEnabled)
                }
            } header: {
                Text("Lock Screen Preview")
            } footer: {
                Text("The preview shows the card over your desktop for a few seconds; click anywhere to dismiss it.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct ShelfPane: View {
    @ObservedObject var shelf: ShelfStore

    var body: some View {
        Form {
            Section {
                LabeledContent("Items in the tray", value: "\(shelf.items.count)")
                Button("Clear Tray", role: .destructive) {
                    withAnimation(Motion.content) { shelf.removeAll() }
                }
                .disabled(shelf.items.isEmpty)
            } footer: {
                Text("Drag files onto the notch to keep them in the tray. Dragging one out moves it to where you drop it.")
                    .foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("Received files") {
                    Button("Show in Finder") {
                        let url = ShelfStore.receivedFilesDirectory
                        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(url)
                    }
                }
            } footer: {
                Text("Files that arrive as promises (from Photos or Mail, for example) are saved here.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct AboutPane: View {
    @ObservedObject var updater: SoftwareUpdater
    let onShowChangelog: () -> Void

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 10) {
                    SettingsIcon(symbol: "rectangle.topthird.inset.filled", color: .black, size: 64)
                        .shadow(color: .black.opacity(0.2), radius: 6, y: 3)
                    Text("XNotch").font(.title2.weight(.semibold))
                    Text("Version \(version) · XNotchKit \(XNotchKit.apiVersion)")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            Section {
                Button(action: onShowChangelog) {
                    HStack {
                        Label {
                            Text("What's New")
                        } icon: {
                            SettingsIcon(symbol: "sparkles", color: .orange)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Section("Updates") {
                Toggle("Automatically check for updates", isOn: Binding(
                    get: { updater.automaticallyChecksForUpdates },
                    set: { updater.setAutomaticallyChecksForUpdates($0) }
                ))
                Toggle("Download and install updates automatically", isOn: Binding(
                    get: { updater.automaticallyDownloadsUpdates },
                    set: { updater.setAutomaticallyDownloadsUpdates($0) }
                ))
                .disabled(!updater.automaticallyChecksForUpdates)
                Button("Check for Updates…", action: updater.checkForUpdates)
                    .disabled(!updater.canCheckForUpdates)
            }
            Section("Acknowledgements") {
                credit("Atoll and boring.notch", "Portions adapted under the GNU GPL v3.")
                credit("mediaremote-adapter", "© Jonas van den Berg, BSD 3-Clause.")
                credit("SkyLightWindow", "© Lakr Aream, MIT.")
                credit("Sparkle", "© Sparkle Project, permissive license.")
                credit("PermissionFlow and AskForPermission", "The permission guide follows their design. MIT.")
                credit("bloub", "The eyes follow its measurements of the x.ai avatar. MIT.")
            }
        }
        .formStyle(.grouped)
    }

    private func credit(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail).font(.callout).foregroundStyle(.secondary)
        }
    }
}
