import AppKit
import SwiftUI

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let model: NotchViewModel
    private let lockScreen: LockScreenController
    private let updater: SoftwareUpdater
    private let navigation = SettingsNavigation()
    private let onReplayOnboarding: () -> Void
    private let onReviewPermissions: () -> Void

    private static let defaultSize = NSSize(width: 720, height: 540)
    private static let minimumSize = NSSize(width: 680, height: 460)

    init(model: NotchViewModel, lockScreen: LockScreenController, updater: SoftwareUpdater,
         onReplayOnboarding: @escaping () -> Void, onReviewPermissions: @escaping () -> Void) {
        self.model = model
        self.lockScreen = lockScreen
        self.updater = updater
        self.onReplayOnboarding = onReplayOnboarding
        self.onReviewPermissions = onReviewPermissions
    }

    func show(pane: SettingsPane? = nil) {
        if let pane { navigation.go(to: pane) }
        let window = self.window ?? makeWindow()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let tabs = SettingsTabsController()
        tabs.tabStyle = .toolbar
        // Tabs keep the window's size: the panes scroll instead.
        tabs.transitionOptions = []
        for tab in SettingsTab.allCases {
            let hosting = NSHostingController(rootView: view(for: tab))
            // No preferred size, so switching tabs doesn't resize the window.
            hosting.sizingOptions = []
            hosting.title = tab.title
            let item = NSTabViewItem(viewController: hosting)
            item.label = tab.title
            item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title)
            tabs.addTabViewItem(item)
        }
        tabs.selectedTabViewItemIndex = navigation.tab.rawValue
        tabs.onSelect = { [weak self] index in
            guard let tab = SettingsTab(rawValue: index), self?.navigation.tab != tab else { return }
            self?.navigation.tab = tab
        }
        navigation.onTabChange = { [weak tabs] tab in
            guard let tabs, tabs.selectedTabViewItemIndex != tab.rawValue else { return }
            tabs.selectedTabViewItemIndex = tab.rawValue
        }

        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.defaultSize),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.contentViewController = tabs
        window.toolbarStyle = .preference
        window.title = navigation.tab.title
        window.isReleasedWhenClosed = false
        window.contentMinSize = Self.minimumSize
        window.setContentSize(Self.defaultSize)
        window.center()
        window.setFrameAutosaveName("XNotchSettingsTabs")
        window.delegate = self
        return window
    }

    private func view(for tab: SettingsTab) -> SettingsView {
        SettingsView(tab: tab, navigation: navigation, preferences: .shared, extensions: model.extensions,
                     updater: updater, shelf: model.shelf, media: model.media,
                     onPreviewLockScreen: { [weak self] in self?.lockScreen.preview() },
                     onReplayOnboarding: { [weak self] in
                         self?.window?.orderOut(nil)
                         self?.onReplayOnboarding()
                     },
                     onReviewPermissions: { [weak self] in self?.onReviewPermissions() })
    }

    /// Let go once closed: a closed window would keep its panes alive,
    /// observing media, extensions and preferences.
    func windowWillClose(_ notification: Notification) {
        navigation.onTabChange = nil
        window = nil
    }
}

/// Reports clicks on the toolbar tabs, so links and the notch can switch tabs too.
private final class SettingsTabsController: NSTabViewController {
    var onSelect: ((Int) -> Void)?

    /// The toolbar only exists once the tabs are on screen.
    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.toolbar?.allowsUserCustomization = false
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        // Like other settings windows, the title names the tab.
        view.window?.title = tabViewItem?.label ?? ""
        onSelect?(selectedTabViewItemIndex)
    }
}
