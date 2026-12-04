import AppKit
import SwiftUI
import XNotchKit

@objc(CloudPrincipal)
public final class CloudPrincipal: NSObject, XNotchExtensionPrincipal {
    public override init() { super.init() }

    @MainActor public func makeExtension() -> AnyObject { CloudExtension() }
}

@MainActor
final class CloudExtension: XNotchExtension, SettingsPaneProviding, ShelfAccessoryProviding {
    static let id: ExtensionID = "cloud"

    private var links: CloudLinks?
    private var host: ExtensionHost?
    /// What the notch shows now, so it hears only changes it can show.
    private var shownActivity: NotchAlert?

    func activate(host: ExtensionHost) throws {
        self.host = host
        let links = CloudLinks(defaults: host.storage.defaults, log: host.log)
        links.onCopied = { [weak host] in host?.feedback.tick() }
        links.onTransferChange = { [weak self] transfer in self?.show(transfer) }
        self.links = links
    }

    func deactivate() {
        // An upload doesn't outlive the extension, and leaves no drop behind.
        links?.onTransferChange = nil
        links?.cancelUpload()
        links = nil
        endActivity()
        host = nil
    }

    // MARK: The notch

    /// An upload shows in the closed notch for as long as it runs; how it
    /// ended shows for a moment after, unless the tray is open and shows it.
    private func show(_ transfer: CloudLinks.Transfer) {
        guard let host else { return }
        switch transfer {
        case .uploading(let status):
            let activity = Self.activity(for: status)
            guard activity != shownActivity else { return }
            shownActivity = activity
            (host.notch as? NotchActivityShowing)?.showActivity(activity)
        case .copied:
            endActivity()
            guard !host.notch.isOpen else { return }
            host.notch.showAlert(NotchAlert(symbol: "link", tint: "#5CE68F", title: "Link", value: "Copied"))
        case .failed:
            endActivity()
            guard !host.notch.isOpen else { return }
            host.notch.showAlert(NotchAlert(symbol: "exclamationmark.icloud", tint: "#FF453A", title: "Upload", value: "Failed"))
        case .idle:
            endActivity()
        }
    }

    private func endActivity() {
        guard shownActivity != nil else { return }
        shownActivity = nil
        (host?.notch as? NotchActivityShowing)?.endActivity()
    }

    static func activity(for status: DropUploader.Status) -> NotchAlert {
        let title = switch status.stage {
        case .zipping: "Zipping"
        case .encrypting: "Encrypting"
        case .uploading: "Uploading"
        }
        // Whole percents, so the wings change only when the number does.
        let percent = Int((status.fraction * 100).rounded(.down))
        return NotchAlert(symbol: "icloud.and.arrow.up", tint: "#0A84FF", title: title, value: "\(percent)%",
                          progress: Double(percent) / 100)
    }

    func makeSettingsPane() -> AnyView {
        guard let links else { return AnyView(EmptyView()) }
        return AnyView(CloudSettingsPane(links: links))
    }

    func makeShelfAccessory(context: ShelfContext) -> AnyView? {
        guard let links else { return nil }
        return AnyView(CloudButton(links: links, context: context, openSettings: { [weak host] in host?.notch.openSettings() }))
    }

    func shelfMenuItems(for files: [URL]) -> [NotchMenuItem] {
        guard let links, links.isConfigured else { return [] }
        guard !links.isUploading else {
            return [.action("Cancel Cloud Upload", symbol: "xmark.icloud", isDestructive: true) { links.cancelUpload() }]
        }
        return [
            .action("Copy Cloud Link (\(CloudLinks.title(for: links.defaultExpiry)))", symbol: "link") {
                links.share(files, expiresIn: links.defaultExpiry)
            },
            .action("Copy Cloud Link with Password…", symbol: "lock") { links.shareWithPassword(files) }
        ]
    }
}

/// The shelf header's cloud: a click offers how long the link lives.
struct CloudButton: View {
    @ObservedObject var links: CloudLinks
    let context: ShelfContext
    let openSettings: () -> Void

    var body: some View {
        ShelfHeaderButton(action: {}) {
            CloudGlyph(transfer: links.transfer)
        }
        .notchMenu { menu }
        .help(help)
    }

    private var menu: [NotchMenuItem] {
        guard links.isConfigured else {
            return [.action("Set Up Cloud Links…", symbol: "gearshape", handler: openSettings)]
        }
        guard !links.isUploading else {
            return [.action("Cancel Upload", symbol: "xmark.icloud", isDestructive: true) { links.cancelUpload() }]
        }
        var items: [NotchMenuItem] = links.availableExpiries.map { choice in
            .action("Link for \(choice.title)", symbol: choice.seconds == links.defaultExpiry ? "link" : nil) {
                links.share(context.targets, expiresIn: choice.seconds)
            }
        }
        items.append(.action("Link with Password…", symbol: "lock") { links.shareWithPassword(context.targets) })
        items.append(.separator)
        items.append(.action("Cloud Links Settings…", symbol: "gearshape", handler: openSettings))
        return items
    }

    private var help: String {
        switch links.transfer {
        case .failed(let reason): reason
        case .copied: "Link copied"
        case .uploading(let status): "\(CloudExtension.activity(for: status).title) \(Int(status.fraction * 100))%. Click to cancel."
        case .idle: links.isConfigured ? "Share as a link" : "Set up Cloud Links"
        }
    }
}

struct CloudGlyph: View {
    let transfer: CloudLinks.Transfer

    var body: some View {
        ZStack {
            switch transfer {
            case .idle:
                Image(systemName: "icloud.and.arrow.up")
            case .uploading(let status):
                Circle().stroke(.white.opacity(0.18), lineWidth: 2)
                Circle()
                    .trim(from: 0, to: max(0.04, status.fraction))
                    .stroke(.white.opacity(0.9), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 0.2), value: status.fraction)
            case .copied:
                Image(systemName: "link").foregroundStyle(KitStyle.green)
            case .failed:
                Image(systemName: "exclamationmark.icloud").foregroundStyle(.red)
            }
        }
        .frame(width: 14, height: 14)
        .animation(KitMotion.content, value: transfer)
    }
}
