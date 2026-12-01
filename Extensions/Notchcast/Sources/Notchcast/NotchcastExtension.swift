import AppKit
import SwiftUI
import XNotchKit

@objc(NotchcastPrincipal)
public final class NotchcastPrincipal: NSObject, XNotchExtensionPrincipal {
    public override init() { super.init() }

    @MainActor public func makeExtension() -> AnyObject { NotchcastExtension() }
}

/// Ships Notchcast, XNotch's own launcher. It runs as its own app, so its
/// hotkeys, permissions and memory stay apart from XNotch; this extension
/// installs it, keeps it up to date with XNotch, and opens it.
@MainActor
final class NotchcastExtension: XNotchExtension, SettingsPaneProviding {
    static let id: ExtensionID = "notchcast"

    private var host: ExtensionHost?
    private let installer = NotchcastInstaller(bundled: Bundle(for: NotchcastExtension.self)
        .url(forResource: "Notchcast", withExtension: "app"))

    func activate(host: ExtensionHost) throws {
        self.host = host
        // A newer XNotch brings a newer Notchcast: swap it in where it's installed.
        Task { await installer.updateIfNeeded() }
    }

    func deactivate() {
        host = nil
    }

    func makeSettingsPane() -> AnyView {
        AnyView(NotchcastSettingsPane(installer: installer))
    }
}
