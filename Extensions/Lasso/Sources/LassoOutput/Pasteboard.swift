import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import ImageIO
import LassoCore
import UniformTypeIdentifiers

public enum LassoPasteboard {
    /// Puts the annotated image(s) and the brief on the clipboard together, so
    /// a chat box takes the picture and a terminal takes the text (with the path).
    ///
    /// The first item carries PNG, TIFF (made only if an app asks for it) and the
    /// brief as plain text; further images follow as items of their own.
    ///
    /// No file URLs on purpose: with one present, terminals paste the file's path
    /// instead of the brief, Finder-aware apps attach the file a second time next
    /// to the pasted picture, and the brief already names the file for agents.
    public static func copy(_ export: LassoExport) {
        write(export, to: .general)
    }

    /// Copies just the brief.
    public static func copyText(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Presses ⌘V in the frontmost app. False without Accessibility.
    ///
    /// Call it once the app you were in has focus again (after the overlay has gone).
    @discardableResult
    public static func pasteIntoFrontmostApp() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        pressPaste()
        return true
    }

    /// Pastes the capture into the app the user was in, like Aqua Pen and Sesh,
    /// and never presses Return: the user reads it over and sends it.
    ///
    /// Terminals (`PasteTargets.pathOnlyBundleIDs`) get only the brief, whose
    /// image paths Claude Code and Codex open themselves. Everything else gets the
    /// brief first, then each picture, every piece its own clipboard write and ⌘V.
    /// Afterwards the whole export (pictures and brief) stays on the clipboard.
    ///
    /// False without Accessibility or when that app can't be brought forward
    /// (nothing pasted: fall back to `copy`), and when the user switches apps
    /// midway (pasting stops; the whole export is on the clipboard).
    @MainActor
    ///
    /// `stillWanted` is asked right before the first paste; when it says no (the
    /// user moved on, the session was cancelled), it all goes to the clipboard
    /// only. Later pieces only check the app is still in front: a pasted
    /// picture may move the app's own focus (an attachment preview).
    public static func deliver(_ export: LassoExport, to app: NSRunningApplication?,
                               while stillWanted: @MainActor () -> Bool = { true }) async -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let own = ProcessInfo.processInfo.processIdentifier
        guard let target = app ?? NSWorkspace.shared.frontmostApplication,
              target.processIdentifier != own, !target.isTerminated else { return false }
        guard await bringForward(target) else { return false }

        let pathOnly = target.bundleIdentifier.map { PasteTargets.pathOnlyBundleIDs.contains($0) } ?? false
        let pasteboard = NSPasteboard.general
        var pieces: [() -> Void] = [{
            pasteboard.clearContents()
            pasteboard.setString(export.prompt, forType: .string)
        }]
        if !pathOnly {
            for index in export.imageURLs.indices {
                pieces.append {
                    write(imageAt: index, of: export, to: pasteboard)
                }
            }
        }
        for (index, piece) in pieces.enumerated() {
            // Stop if the user switched apps meanwhile rather than paste into the wrong one.
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier,
                  index > 0 || stillWanted() else {
                write(export, to: pasteboard)
                return false
            }
            piece()
            pressPaste()
            // Apps read the clipboard after the key event; give them a moment before it changes.
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        try? await Task.sleep(nanoseconds: 150_000_000)
        write(export, to: pasteboard)
        return true
    }

    // MARK: Internals

    /// Activates `app` (handing over activation, which macOS 14 requires) and waits
    /// until it is frontmost, for at most about a second.
    @MainActor
    private static func bringForward(_ app: NSRunningApplication) async -> Bool {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier { return true }
        NSApplication.shared.yieldActivation(to: app)
        app.activate()
        for _ in 0..<20 {
            try? await Task.sleep(nanoseconds: 50_000_000)
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
                // Let its window take focus before typing into it.
                try? await Task.sleep(nanoseconds: 80_000_000)
                return true
            }
        }
        return false
    }

    /// ⌘V as key events, with only ⌘ set.
    private static func pressPaste() {
        let source = CGEventSource(stateID: .hidSystemState)
        let key = CGKeyCode(keyCodeForV())
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return }
        // Only ⌘: the Lasso key's ⌃⌥ may still be held and would turn ⌘V into something else.
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    /// One picture alone on the clipboard: PNG, and TIFF when asked.
    static func write(imageAt index: Int, of export: LassoExport, to pasteboard: NSPasteboard) {
        let item = NSPasteboardItem()
        let url = index < export.imageURLs.count ? export.imageURLs[index] : nil
        let image = index < export.images.count ? export.images[index] : nil
        if let data = url.flatMap({ try? Data(contentsOf: $0) }) ?? image.flatMap(pngData) {
            item.setData(data, forType: .png)
        }
        var providers: [TIFFProvider] = []
        if let image {
            let provider = TIFFProvider(image: image)
            item.setDataProvider(provider, forTypes: [.tiff])
            providers.append(provider)
        }
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
        TIFFProvider.keep(providers)
    }


    static func write(_ export: LassoExport, to pasteboard: NSPasteboard) {
        var items: [NSPasteboardItem] = []
        var providers: [TIFFProvider] = []
        let count = max(export.images.count, export.imageURLs.count)
        for index in 0..<count {
            let item = NSPasteboardItem()
            let url = index < export.imageURLs.count ? export.imageURLs[index] : nil
            let image = index < export.images.count ? export.images[index] : nil
            // The PNG on disk is the exact file the brief names, and reading it is
            // far cheaper than encoding again.
            if let data = url.flatMap({ try? Data(contentsOf: $0) }) ?? image.flatMap(pngData) {
                item.setData(data, forType: .png)
            }
            if let image {
                let provider = TIFFProvider(image: image)
                item.setDataProvider(provider, forTypes: [.tiff])
                providers.append(provider)
            }
            if index == 0 { item.setString(export.prompt, forType: .string) }
            items.append(item)
        }
        if items.isEmpty {
            let item = NSPasteboardItem()
            item.setString(export.prompt, forType: .string)
            items.append(item)
        }
        pasteboard.clearContents()
        pasteboard.writeObjects(items)
        TIFFProvider.keep(providers)
    }

    static func pngData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// The key that types "v" in the current layout (Dvorak and friends move it);
    /// the ANSI position when the layout can't be read.
    private static func keyCodeForV() -> Int {
        let fallback = kVK_ANSI_V
        guard Thread.isMainThread,
              let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return fallback }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes { buffer -> Int in
            guard let layout = buffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return fallback }
            for code in 0..<128 {
                var deadKeys: UInt32 = 0
                var length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                            OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, chars.count, &length, &chars)
                if status == noErr, length == 1, chars[0] == UniChar(("v" as Unicode.Scalar).value) { return code }
            }
            return fallback
        }
    }
}

/// Makes TIFF only when an app asks for it: most read PNG, and an uncompressed
/// TIFF of a large screenshot is tens of megabytes.
private final class TIFFProvider: NSObject, NSPasteboardItemDataProvider {
    private let image: CGImage
    /// Held until the clipboard changes; pasteboard items don't keep their providers alive.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var live: [TIFFProvider] = []

    init(image: CGImage) {
        self.image = image
    }

    static func keep(_ providers: [TIFFProvider]) {
        lock.withLock { live = providers }
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard type == .tiff else { return }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.tiff.identifier as CFString, 1, nil) else { return }
        let options: [CFString: Any] = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5]] // LZW
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        if CGImageDestinationFinalize(destination) {
            item.setData(data as Data, forType: .tiff)
        }
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
        Self.lock.withLock { Self.live.removeAll { $0 === self } }
    }
}
