import AppKit
import os

/// What XNotch offers an extension. Handed to `activate(host:)`; keep it for
/// as long as the extension is active.
@MainActor
public protocol ExtensionHost: AnyObject {
    var extensionID: ExtensionID { get }
    var storage: ExtensionStorage { get }
    var notch: NotchControl { get }
    /// The shelf (API 1.3.0).
    var shelf: ShelfAccess { get }
    var workspace: ExtensionWorkspace { get }
    var feedback: ExtensionFeedback { get }
    var log: Logger { get }
}

/// Drives the notch on the extension's behalf.
@MainActor
public protocol NotchControl: AnyObject {
    var isOpen: Bool { get }
    /// Opens the notch on one of this extension's pages.
    func open(page: String)
    func close()
    /// Re-reads `NotchPageProviding.pages`, for a changed title or badge.
    func pagesDidChange()
    /// Opens Settings on this extension's pane (API 1.3.0).
    func openSettings()
    /// Shows an alert in the closed notch's wings for a few seconds, as
    /// XNotch does when headphones connect (API 1.4.0). An alert that arrives
    /// while the notch is open waits until it closes; a newer one replaces it.
    func showAlert(_ alert: NotchAlert)
}

/// A moment in the closed notch: a symbol and a word or two beside the camera
/// on the left, a short value (and optionally a ring) on the right. Each side
/// has room for about ten characters.
public struct NotchAlert: Sendable, Hashable {
    public var symbol: String
    /// Hex colour of the symbol and ring, e.g. "#FF6359"; white when nil.
    public var tint: String?
    /// Beside the symbol: "Disk".
    public var title: String
    /// On the right: "24 GB".
    public var value: String
    /// Fills a ring beside the value, 0…1; nil hides the ring.
    public var progress: Double?
    /// The page a click on the notch opens while the alert shows; nil opens
    /// the notch as usual.
    public var page: String?

    public init(symbol: String, tint: String? = nil, title: String, value: String, progress: Double? = nil,
                page: String? = nil) {
        self.symbol = symbol
        self.tint = tint
        self.title = title
        self.value = value
        self.progress = progress
        self.page = page
    }
}

/// Hears a click on one of the extension's alerts or messages (API 1.11.0).
/// The notch is already opening on its `page`; show what it's about there,
/// say the conversation a message arrived in.
@MainActor
public protocol NotchAlertResponding: AnyObject {
    func didOpen(_ alert: NotchAlert)
    func didOpen(_ message: NotchMessage)
}

public extension NotchAlertResponding {
    func didOpen(_ alert: NotchAlert) {}
    func didOpen(_ message: NotchMessage) {}
}

/// Someone wrote to you, shown the way a phone shows a new message: the notch
/// grows into a banner with their picture, their name and the start of what
/// they said (API 1.11.0).
public struct NotchMessage: Sendable, Hashable {
    /// "Mira".
    public var sender: String
    /// The message, or what it is: "Voice note · 0:04". Two lines show.
    public var text: String
    /// Their picture, PNG or JPEG; nil shows their initials on `tint`.
    public var image: Data?
    /// Hex colour for the initials' background and the symbol, e.g. "#5C8CFF".
    public var tint: String?
    /// A small symbol before the text, such as "waveform" for a voice note.
    public var symbol: String?
    /// The page a click on the banner opens; nil opens the notch as usual.
    public var page: String?

    public init(sender: String, text: String, image: Data? = nil, tint: String? = nil, symbol: String? = nil,
                page: String? = nil) {
        self.sender = sender
        self.text = text
        self.image = image
        self.tint = tint
        self.symbol = symbol
        self.page = page
    }
}

/// Shows a `NotchMessage` (API 1.11.0). XNotch's `NotchControl` adopts it:
/// `host.notch as? NotchMessageAlerting`. Like iPhone notifications, messages
/// stay silent while a Focus is on.
@MainActor
public protocol NotchMessageAlerting: AnyObject {
    func showMessage(_ message: NotchMessage)
}

/// Whether the user has a Focus on, such as Do Not Disturb (API 1.11.0).
/// Hold back sounds, alerts and anything that plays by itself while it is.
/// XNotch's host adopts it: `host as? FocusReading`. A Focus turned on by
/// hand (here or on a device sharing Focus) is seen; one started by its own
/// schedule may not be.
@MainActor
public protocol FocusReading: AnyObject {
    var isFocusOn: Bool { get }
}

/// How serious an alert is, for showing it with the notch's eyes (API 1.5.0).
public enum NotchAlertSeverity: Sendable, Hashable {
    /// Worth a look: the eyes glance nervously side to side.
    case caution
    /// Needs attention now: the eyes grow wide and round, their pupils darting.
    case critical
}

/// Shows an alert as a warning sign and its title on the left, with the
/// notch's eyes reacting on the right instead of the value (API 1.5.0).
/// XNotch's `NotchControl` adopts it: `host.notch as? NotchEyesAlerting`.
@MainActor
public protocol NotchEyesAlerting: AnyObject {
    func showAlert(_ alert: NotchAlert, eyes severity: NotchAlertSeverity)
}

/// How the notch's eyes feel while they watch (API 1.7.0).
public enum NotchEyesMood: Sendable, Hashable {
    /// Wide awake and following along.
    case attentive
    /// Head tilted, reading something.
    case curious
    /// Squinting with joy: a job done.
    case happy
    case excited
    /// Lids drooping: nothing came of it.
    case sleepy
    /// Glancing nervously side to side.
    case worried
}

/// Opens the notch's eyes under the closed notch and points them at something
/// on screen, as the welcome tour does while a permission guide is up
/// (API 1.7.0). XNotch's `NotchControl` adopts it:
/// `host.notch as? NotchEyesWatching`. The eyes stay until you stop watching,
/// or the extension is switched off.
@MainActor
public protocol NotchEyesWatching: AnyObject {
    /// Shows the eyes if they aren't up, and looks at `point`, in screen
    /// coordinates (AppKit's, origin at the bottom left of the main display);
    /// nil follows the pointer. Call it again as the point moves: the eyes
    /// glide to it.
    func watch(_ point: CGPoint?, mood: NotchEyesMood)
    /// Ends the watch. `farewell` shows for a moment before the eyes close,
    /// `.happy` for a job done; nil closes them straight away.
    func stopWatching(farewell: NotchEyesMood?)
}

/// Keeps the open notch from folding away by itself while the extension waits
/// on something the user asked for, or asks them something (API 1.12.0).
/// XNotch's `NotchControl` adopts it: `host.notch as? NotchHolding`. A click
/// outside still closes it; the hold ends when released or when the extension
/// is switched off.
@MainActor
public protocol NotchHolding: AnyObject {
    /// While true, moving the pointer away doesn't close the open notch.
    func holdOpen(_ held: Bool)
}

/// Shows work the user started, such as an upload, in the closed notch's
/// wings for as long as it lasts (API 1.13.0). XNotch's `NotchControl` adopts
/// it: `host.notch as? NotchActivityShowing`. It looks like a `NotchAlert`,
/// but stays until ended. Call `showActivity(_:)` again as the work moves on;
/// the wings update in place, so call it when something visible changes (a
/// whole percent), not for every byte. It steps aside while the notch is
/// open or an alert shows, and comes back after. A click on it reaches
/// `NotchAlertResponding.didOpen(_:)` like an alert's.
@MainActor
public protocol NotchActivityShowing: AnyObject {
    func showActivity(_ activity: NotchAlert)
    /// Folds the wings away. Switching the extension off ends it too.
    func endActivity()
}

/// The shelf, for extensions that bring files to it.
@MainActor
public protocol ShelfAccess: AnyObject {
    /// The files on the shelf, in order.
    var files: [URL] { get }
    /// Puts files on the shelf and opens the notch on it, as a drop does.
    /// Files already on the shelf are skipped.
    func add(_ urls: [URL])
}

/// Per-extension persistence: a defaults suite and a private directory.
public struct ExtensionStorage: Sendable {
    public let suiteName: String
    /// `~/Library/Application Support/XNotch/ExtensionData/<id>`, created on demand.
    public let directory: URL

    public init(id: ExtensionID, root: URL) {
        suiteName = "dev.levi.XNotch.ext.\(id)"
        directory = root.appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public var defaults: UserDefaults { UserDefaults(suiteName: suiteName) ?? .standard }
}

@MainActor
public struct ExtensionWorkspace {
    public init() {}

    @discardableResult
    public func open(_ url: URL) -> Bool { NSWorkspace.shared.open(url) }

    public func reveal(_ urls: [URL]) { NSWorkspace.shared.activateFileViewerSelecting(urls) }

    /// Presents a folder picker in front of everything and returns the choice.
    public func chooseFolders(prompt: String = "Add", allowsMultiple: Bool = true) -> [URL] {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = allowsMultiple
        panel.prompt = prompt
        // Above the notch window, which floats over normal windows and would catch clicks
        // meant for the picker while its modal loop runs.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 4)
        NSApp.activate(ignoringOtherApps: true)
        return panel.runModal() == .OK ? panel.urls : []
    }
}

@MainActor
public struct ExtensionFeedback {
    private let isEnabled: () -> Bool

    public init(isEnabled: @escaping () -> Bool) {
        self.isEnabled = isEnabled
    }

    /// The trackpad tick XNotch uses for selection and arrival.
    public func tick() {
        guard isEnabled() else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
}
