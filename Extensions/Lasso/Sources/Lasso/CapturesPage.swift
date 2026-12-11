import AppKit
import LassoCore
import LassoOutput
import SwiftUI
import XNotchKit

enum LassoStyle {
    static let tint = Color(red: 0.635, green: 0.357, blue: 1) // #A25BFF
    static let tintHex = "#A25BFF"
    static let symbol = "lasso.badge.sparkles"
}

/// The notch page: recent captures in a row, newest first. A click copies
/// one again, a drag takes its picture into a chat or a terminal.
struct CapturesPage: View {
    /// Room for the thumbnail and its time, with the notch's usual breathing space.
    static let contentHeight: CGFloat = 108
    static let thumbnailSize = CGSize(width: 112, height: 70)

    let model: LassoModel
    let isActive: Bool
    let size: CGSize

    var body: some View {
        let entries = model.history.entries
        Group {
            if entries.isEmpty && model.problem == nil {
                EmptyCaptures(model: model)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 8) {
                        if let problem = model.problem {
                            ProblemTile(problem: problem, fix: model.fixScreenRecording) {
                                withAnimation(KitMotion.content) { model.problem = nil }
                            }
                        }
                        ForEach(entries) { entry in
                            CaptureTile(entry: entry, image: model.thumbnails[entry.id],
                                        copied: model.copiedID == entry.id, model: model)
                                .transition(.scale(scale: 0.6).combined(with: .opacity))
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 8)
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .onAppear { if isActive { model.loadThumbnails() } }
        .onChange(of: isActive) { _, active in
            if active { model.loadThumbnails() }
        }
        .onChange(of: entries.map(\.id)) { _, _ in model.loadThumbnails() }
    }
}

// MARK: Tiles

private struct CaptureTile: View {
    let entry: LassoHistory.Entry
    let image: CGImage?
    let copied: Bool
    let model: LassoModel
    @State private var pressed = false

    private var size: CGSize { CapturesPage.thumbnailSize }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 9, style: .continuous) }

    var body: some View {
        NotchHoverReader { hovered in
            VStack(alignment: .leading, spacing: 6) {
                picture(hovered: hovered)
                    .scaleEffect(pressed ? 0.95 : (hovered ? 1.03 : 1))
                Text(caption)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(hovered ? KitStyle.secondaryText : KitStyle.tertiaryText)
                    .lineLimit(1)
                    .padding(.leading, 2)
                    .frame(width: size.width, alignment: .leading)
            }
            .contentShape(Rectangle())
            .overlay {
                CaptureInteraction(urls: entry.imageURLs, dragImage: image.map { NSImage(cgImage: $0, size: size) },
                                   onPress: { pressed = $0 }, onClick: { model.copy(entry) })
            }
            .notchContextMenu {
                [.action("Copy", symbol: "doc.on.doc") { model.copy(entry) },
                 .action("Copy Brief Only", symbol: "text.alignleft") { model.copyBrief(entry) },
                 .action("Show in Finder", symbol: "folder") { model.showInFinder(entry) },
                 .separator,
                 .action("Remove", symbol: "minus.circle", isDestructive: true) {
                     withAnimation(KitMotion.content) { model.remove(entry) }
                 }]
            }
            .animation(KitMotion.content, value: hovered)
            .animation(KitMotion.press, value: pressed)
            .animation(.smooth(duration: 0.25), value: copied)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Capture with \(markText), \(caption)")
        .accessibilityAddTraits(.isButton)
    }

    private func picture(hovered: Bool) -> some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 2)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size.width, height: size.height)
            } else {
                shape.fill(KitStyle.fill)
                Image(systemName: "photo")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(KitStyle.tertiaryText)
            }
            if copied {
                Color.black.opacity(0.55)
                VStack(spacing: 3) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(KitStyle.green)
                    Text("Copied")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(KitStyle.primaryText)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.85)))
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay(alignment: .topLeading) {
            if entry.markCount > 0 { MarkBadge(count: entry.markCount).padding(5) }
        }
        .overlay(alignment: .topTrailing) {
            if entry.imagePaths.count > 1 { ScreensBadge(count: entry.imagePaths.count).padding(5) }
        }
        .overlay(alignment: .bottomTrailing) {
            if hovered && !copied {
                Image(systemName: "doc.on.doc.fill")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(.black.opacity(0.55)))
                    .padding(5)
                    .transition(.opacity)
            }
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(hovered ? 0.28 : 0.1), lineWidth: 1))
        .shadow(color: .black.opacity(0.35), radius: 4, y: 2)
    }

    private var markText: String { entry.markCount == 1 ? "1 mark" : "\(entry.markCount) marks" }

    /// "2 min. ago", "Yesterday".
    private var caption: String {
        let when = entry.date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
        return when.prefix(1).uppercased() + when.dropFirst()
    }
}

/// The number of marks, in Lasso's purple, like the badges on the marks themselves.
private struct MarkBadge: View {
    let count: Int

    var body: some View {
        HStack(spacing: 2.5) {
            Image(systemName: "lasso")
                .font(.system(size: 7.5, weight: .bold))
            Text("\(count)")
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .monospacedDigit()
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 5.5)
        .frame(height: 16)
        .background(Capsule().fill(LassoStyle.tint))
        .overlay(Capsule().strokeBorder(.white.opacity(0.35), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
    }
}

/// More than one display had marks: one picture each.
private struct ScreensBadge: View {
    let count: Int

    var body: some View {
        HStack(spacing: 2.5) {
            Image(systemName: "rectangle.on.rectangle")
                .font(.system(size: 7.5, weight: .bold))
            Text("\(count)")
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .monospacedDigit()
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 5.5)
        .frame(height: 16)
        .background(Capsule().fill(.black.opacity(0.6)))
        .overlay(Capsule().strokeBorder(.white.opacity(0.25), lineWidth: 0.75))
        .help("\(count) screens")
    }
}

/// Why the last lasso didn't work, at the start of the row until dismissed.
private struct ProblemTile: View {
    let problem: LassoProblem
    let fix: () -> Void
    let dismiss: () -> Void

    var body: some View {
        NotchHoverReader { hovered in
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text("Lasso didn't start")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(KitStyle.primaryText)
                    Spacer(minLength: 0)
                    Button(action: dismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(KitStyle.secondaryText)
                            .frame(width: 16, height: 16)
                            .background(Circle().fill(KitStyle.fill))
                    }
                    .buttonStyle(PressScaleStyle())
                }
                Text(problem.message)
                    .font(.system(size: 10))
                    .foregroundStyle(KitStyle.secondaryText)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if problem.needsScreenRecording {
                    Button(action: fix) {
                        Text("Allow Screen Recording…")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .frame(height: 20)
                            .background(Capsule().fill(LassoStyle.tint.opacity(hovered ? 1 : 0.85)))
                    }
                    .buttonStyle(PressScaleStyle(scale: 0.94))
                }
            }
            .padding(9)
            .frame(width: 176, height: CapturesPage.thumbnailSize.height + 20, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.orange.opacity(0.12)))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.orange.opacity(0.3), lineWidth: 1))
            .animation(KitMotion.content, value: hovered)
        }
    }
}

// MARK: Empty

/// Teaches the gesture in one line, with the real keys.
private struct EmptyCaptures: View {
    let model: LassoModel

    /// No way to start, or only keys another app holds: the fix is in Settings.
    private var needsSettings: Bool {
        model.settings.holdKey == nil && (model.settings.shortcut == nil || model.shortcutTaken)
    }

    var body: some View {
        if needsSettings {
            NotchHoverReader { hovered in
                Button(action: model.openSettings) {
                    content.opacity(hovered ? 1 : 0.88).contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle(scale: 0.97))
                .animation(KitMotion.content, value: hovered)
            }
        } else {
            content
        }
    }

    private var content: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(RadialGradient(colors: [LassoStyle.tint.opacity(0.45), LassoStyle.tint.opacity(0.08)],
                                         center: .center, startRadius: 2, endRadius: 26))
                Circle().strokeBorder(LassoStyle.tint.opacity(0.5), lineWidth: 1)
                Image(systemName: LassoStyle.symbol)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 46, height: 46)
            VStack(alignment: .leading, spacing: 5) {
                headline
                Text(subline)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(KitStyle.tertiaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var headline: some View {
        if model.settings.shortcut != nil || model.settings.holdKey != nil {
            // The single key is the easier one to explain.
            let keys = model.settings.holdKey?.display ?? model.shortcutText ?? "the Lasso key"
            if needsSettings {
                line(["Another app uses ", "·", ". Choose other keys"], key: keys)
            } else if model.settings.listenWhileHolding {
                line(["Hold ", "·", ", circle things, say what to change"], key: keys)
            } else {
                line(["Hold ", "·", " and circle what should change"], key: keys)
            }
        } else {
            Text("Choose a Lasso key in Settings to start")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(KitStyle.primaryText)
        }
    }

    private var subline: String {
        if needsSettings { return "Click to open Lasso's settings." }
        let tap = model.settings.holdKey == nil ? "Tap the keys" : "Tap it"
        return "Let go and it's on your clipboard. \(tap) to mark quietly."
    }

    /// Text with the keys drawn as a key cap where "·" stands.
    private func line(_ parts: [String], key: String) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                if part == "·" {
                    KeyCap(text: key)
                } else {
                    Text(part)
                }
            }
        }
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(KitStyle.primaryText)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }
}

private struct KeyCap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .frame(height: 19)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(.white.opacity(0.14)))
            .overlay(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(.white.opacity(0.22), lineWidth: 0.75)
            }
            .padding(.horizontal, 1)
    }
}

// MARK: Click and drag

/// A click copies the capture again; a drag takes its picture anywhere, as a
/// file (a chat attaches it, a terminal types its path). AppKit, because the
/// notch never becomes key, and SwiftUI's taps and drags don't reliably
/// start in a window that isn't. Right-clicks pass on to `notchContextMenu`.
private struct CaptureInteraction: NSViewRepresentable {
    let urls: [URL]
    let dragImage: NSImage?
    let onPress: (Bool) -> Void
    let onClick: () -> Void

    func makeNSView(context: Context) -> CaptureInteractionView {
        let view = CaptureInteractionView()
        update(view)
        return view
    }

    func updateNSView(_ view: CaptureInteractionView, context: Context) { update(view) }

    private func update(_ view: CaptureInteractionView) {
        view.urls = urls
        view.dragImage = dragImage
        view.onPress = onPress
        view.onClick = onClick
    }
}

final class CaptureInteractionView: NSView {
    var urls: [URL] = []
    var dragImage: NSImage?
    var onPress: (Bool) -> Void = { _ in }
    var onClick: () -> Void = {}
    private var down: NSEvent?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Secondary clicks belong to the context menu.
        if let event = NSApp.currentEvent,
           event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) {
            return nil
        }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        down = event
        onPress(true)
    }

    override func mouseUp(with event: NSEvent) {
        defer { down = nil }
        guard down != nil else { return }
        onPress(false)
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        onClick()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let down else { return }
        let moved = hypot(event.locationInWindow.x - down.locationInWindow.x, event.locationInWindow.y - down.locationInWindow.y)
        guard moved > 3 else { return }
        self.down = nil
        onPress(false)
        let files = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !files.isEmpty else { return }
        let point = convert(event.locationInWindow, from: nil)
        let image = dragImage ?? NSWorkspace.shared.icon(forFile: files[0].path)
        let width: CGFloat = 112, height = width * (image.size.height / max(image.size.width, 1))
        let items = files.enumerated().map { index, url -> NSDraggingItem in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            let offset = CGFloat(index) * 6
            item.setDraggingFrame(NSRect(x: point.x - width / 2 + offset, y: point.y - height / 2 - offset,
                                         width: width, height: height), contents: image)
            return item
        }
        // A shared source: the session outlives this view if the notch folds away mid-drag.
        beginDraggingSession(with: items, event: event, source: CaptureDragSource.shared)
    }
}

/// Captures leave as copies; the original stays in the save folder.
final class CaptureDragSource: NSObject, NSDraggingSource {
    static let shared = CaptureDragSource()

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}
