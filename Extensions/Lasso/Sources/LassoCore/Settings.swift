import Foundation
import Observation

/// The keys held to lasso: a key code plus ⌘⌥⌃⇧ (`NSEvent.ModifierFlags` raw
/// values), registered as a Carbon hot key. Plain values so this target needs
/// no AppKit; the extension target turns it into a hot key and a recorder.
public struct LassoShortcut: Codable, Hashable, Sendable {
    public var keyCode: UInt32
    /// `NSEvent.ModifierFlags` raw value, limited to ⌘⌥⌃⇧.
    public var modifiers: UInt

    public init(keyCode: UInt32, modifiers: UInt) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// ⌃⌥A: both modifiers and the key sit under the left hand, so the right
    /// hand stays free on the trackpad or mouse while holding it.
    /// (kVK_ANSI_A = 0x00; control = 1 << 18, option = 1 << 19.)
    public static let standard = LassoShortcut(keyCode: 0x00, modifiers: (1 << 18) | (1 << 19))
}

/// Where speech goes to be written down.
public enum TranscriptionSource: String, Codable, CaseIterable, Sendable {
    /// ChatGPT through Codex's login when there is one, else an OpenAI key, else this Mac.
    case automatic
    /// Your ChatGPT account, via Codex's login (`~/.codex`), directly or through
    /// the CLIProxyAPI hub Codex is pointed at.
    case chatGPT
    /// An OpenAI API key you paste in Settings (kept in the Keychain).
    case openAIKey
    /// Speech recognition on this Mac only; nothing leaves it.
    case onDevice
}

/// A single key held on its own instead of a key combination. Fn sits under the
/// left hand on a MacBook, leaving the right hand free to draw.
public enum HoldKey: String, Codable, CaseIterable, Sendable {
    case fn
    case rightOption
    case rightCommand
}

/// Apps that get the brief with image paths only, since they can't take a pasted
/// picture: terminals, where Claude Code and Codex read the image from its path.
public enum PasteTargets {
    public static let pathOnlyBundleIDs: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
        "dev.warp.Warp", "org.alacritty", "net.kovidgoyal.kitty", "com.github.wez.wezterm", "co.zeit.hyper",
        "dev.commandline.waveterm", "com.raphaelamorim.rio", "app.tabby"
    ]
}

public enum EffectLevel: String, Codable, CaseIterable, Sendable {
    /// Every shader effect: ripples, sparkles, edge glow.
    case full
    /// Glowing strokes only, no ripples or particles. Used automatically when
    /// Reduce Motion is on.
    case subtle
}

/// Lasso's preferences, saved in the extension's own defaults suite.
@MainActor
@Observable
public final class LassoSettings {
    @ObservationIgnored private let defaults: UserDefaults

    /// nil turns the key off.
    public var shortcut: LassoShortcut? { didSet { save(shortcut, "shortcut") } }
    /// When set, holding this key alone starts Lasso (in addition to `shortcut`).
    /// Watching a lone modifier needs an event tap, so it asks for permission.
    public var holdKey: HoldKey? { didSet { save(holdKey, "holdKey") } }
    /// Name the buttons, links and text a mark points at, and the page's address
    /// (needs Accessibility).
    public var identifyElements: Bool { didSet { defaults.set(identifyElements, forKey: "identifyElements") } }
    /// Turn the microphone on while the key is held. Off: marks only, never the mic.
    public var listenWhileHolding: Bool { didSet { defaults.set(listenWhileHolding, forKey: "listenWhileHolding") } }
    /// Show on-device words under the pen while speaking (needs Speech Recognition).
    public var liveCaptions: Bool { didSet { defaults.set(liveCaptions, forKey: "liveCaptions") } }
    public var transcription: TranscriptionSource { didSet { save(transcription, "transcription") } }
    /// BCP-47 code like "en" or "de"; nil detects it.
    public var language: String? { didSet { defaults.set(language, forKey: "language") } }
    /// Put each capture in XNotch's tray as well as on the clipboard.
    public var addToTray: Bool { didSet { defaults.set(addToTray, forKey: "addToTray") } }
    /// Paste the brief (then the pictures) into the app you were in once the capture
    /// is ready, without pressing Return (needs Accessibility; otherwise it's only
    /// on the clipboard).
    public var autoPaste: Bool { didSet { defaults.set(autoPaste, forKey: "autoPaste") } }
    /// Mention the app and window title in the brief.
    public var includeAppContext: Bool { didSet { defaults.set(includeAppContext, forKey: "includeAppContext") } }
    public var effects: EffectLevel { didSet { save(effects, "effects") } }
    /// Where annotated screenshots are saved; nil means `defaultSaveFolder`.
    public var saveFolderPath: String? { didSet { defaults.set(saveFolderPath, forKey: "saveFolderPath") } }

    /// ~/Pictures/Lasso: no spaces in the path, so agents read it from pasted text.
    public static var defaultSaveFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/Lasso", isDirectory: true)
    }

    public var saveFolder: URL {
        saveFolderPath.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
            ?? Self.defaultSaveFolder
    }

    public init(defaults: UserDefaults) {
        self.defaults = defaults
        shortcut = Self.load(LassoShortcut.self, "shortcut", defaults) ?? (defaults.object(forKey: "shortcutCleared") == nil ? .standard : nil)
        holdKey = Self.load(HoldKey.self, "holdKey", defaults)
        identifyElements = defaults.object(forKey: "identifyElements") as? Bool ?? true
        listenWhileHolding = defaults.object(forKey: "listenWhileHolding") as? Bool ?? true
        liveCaptions = defaults.object(forKey: "liveCaptions") as? Bool ?? true
        transcription = Self.load(TranscriptionSource.self, "transcription", defaults) ?? .automatic
        language = defaults.string(forKey: "language")
        addToTray = defaults.object(forKey: "addToTray") as? Bool ?? false
        autoPaste = defaults.object(forKey: "autoPaste") as? Bool ?? true
        includeAppContext = defaults.object(forKey: "includeAppContext") as? Bool ?? true
        effects = Self.load(EffectLevel.self, "effects", defaults) ?? .full
        saveFolderPath = defaults.string(forKey: "saveFolderPath")
    }

    private func save<T: Encodable>(_ value: T?, _ key: String) {
        if key == "shortcut" { defaults.set(value == nil ? true : nil, forKey: "shortcutCleared") }
        guard let value, let data = try? JSONEncoder().encode(value) else {
            defaults.removeObject(forKey: key)
            return
        }
        defaults.set(data, forKey: key)
    }

    private static func load<T: Decodable>(_ type: T.Type, _ key: String, _ defaults: UserDefaults) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
