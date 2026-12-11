import CoreGraphics
import Foundation
import ImageIO
import LassoCore
import UniformTypeIdentifiers

/// A finished capture, written out.
public struct LassoExport: @unchecked Sendable {
    /// One annotated PNG per display with marks, in the save folder.
    public var imageURLs: [URL]
    /// The annotated images themselves, same order.
    public var images: [CGImage]
    /// The written brief for an agent: what was marked and said, and the image paths.
    public var prompt: String
    public var markCount: Int

    public init(imageURLs: [URL], images: [CGImage], prompt: String, markCount: Int) {
        self.imageURLs = imageURLs
        self.images = images
        self.prompt = prompt
        self.markCount = markCount
    }
}

public enum LassoExportError: Error, Sendable {
    /// The capture has no screenshot to draw on.
    case noScreenshot
    /// Drawing or writing the PNG failed.
    case couldNotWrite(URL)
}

/// Draws the annotated screenshot and writes the brief.
///
/// Rendering and PNG encoding take tens to a few hundred milliseconds for a
/// large display: call these off the main thread. All of it is thread-safe.
public enum LassoComposer {
    /// The display's screenshot with every mark on it drawn cleanly: stroke,
    /// number badge and note, legible for both people and models.
    ///
    /// Notes sit in cards beside their marks; ones that can't be placed without
    /// covering a marked area go in a strip under the screenshot, and the
    /// general note in a strip above it. The longest side is capped near 2880 px.
    public static func render(_ capture: LassoCapture, shot: DisplayShot) -> CGImage {
        let layout = ComposerLayout(capture: capture, shot: shot)
        return ComposerDrawing.draw(layout, image: shot.image) ?? shot.image
    }

    /// The brief: numbered notes matching the image's badges, the general note,
    /// the app/window when wanted, and the image paths.
    ///
    /// `imagePaths` are in `capture.shotsWithMarks` order (as `export` writes them).
    /// Pixel boxes are in the exported image's coordinates.
    public static func prompt(for capture: LassoCapture, imagePaths: [String], includeAppContext: Bool) -> String {
        let shots = capture.shotsWithMarks
        let layouts = shots.map { ComposerLayout(capture: capture, shot: $0) }
        return Brief.text(capture: capture, shots: shots, layouts: layouts, imagePaths: imagePaths,
                          includeAppContext: includeAppContext)
    }

    /// Renders every marked display, writes PNGs to `folder` and builds the brief.
    ///
    /// Files are named `lasso-YYYY-MM-DD-HHmmss.png` after the capture's date,
    /// with `-2`, `-3`… when that name is taken or for further displays.
    public static func export(_ capture: LassoCapture, to folder: URL, includeAppContext: Bool) throws -> LassoExport {
        let shots = capture.shotsWithMarks
        guard !shots.isEmpty else { throw LassoExportError.noScreenshot }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let layouts = shots.map { ComposerLayout(capture: capture, shot: $0) }
        let images = zip(layouts, shots).map { layout, shot in ComposerDrawing.draw(layout, image: shot.image) ?? shot.image }
        let urls = fileURLs(count: shots.count, in: folder, date: capture.date)
        let prompt = Brief.text(capture: capture, shots: shots, layouts: layouts, imagePaths: urls.map(\.path),
                                includeAppContext: includeAppContext)
        for (image, url) in zip(images, urls) {
            try writePNG(image, to: url, description: prompt)
        }
        return LassoExport(imageURLs: urls, images: images, prompt: prompt, markCount: capture.marks.count)
    }

    // MARK: Files

    static func baseName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return "lasso-" + formatter.string(from: date)
    }

    /// Free names for `count` images: the base name first, then `-2`, `-3`…
    static func fileURLs(count: Int, in folder: URL, date: Date) -> [URL] {
        let base = baseName(for: date)
        var urls: [URL] = []
        var n = 1
        while urls.count < count {
            let name = n == 1 ? base : "\(base)-\(n)"
            let url = folder.appendingPathComponent(name).appendingPathExtension("png")
            if !FileManager.default.fileExists(atPath: url.path) { urls.append(url) }
            n += 1
        }
        return urls
    }

    /// Writes beside the target first and moves it into place, so nothing ever
    /// reads a half-written PNG. The brief rides along as the PNG's description.
    static func writePNG(_ image: CGImage, to url: URL, description: String) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).png.tmp")
        guard let destination = CGImageDestinationCreateWithURL(temp as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw LassoExportError.couldNotWrite(url)
        }
        let properties: [CFString: Any] = [
            kCGImagePropertyPNGDictionary: [
                kCGImagePropertyPNGDescription: description,
                kCGImagePropertyPNGSoftware: "XNotch Lasso"
            ] as [CFString: Any]
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: temp)
            throw LassoExportError.couldNotWrite(url)
        }
        do {
            try FileManager.default.moveItem(at: temp, to: url)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw LassoExportError.couldNotWrite(url)
        }
    }
}

// MARK: - Brief

/// The text an agent reads. Short, literal, and every number in it can be
/// checked against the picture.
///
///     Screenshot of Safari, "Pricing · Acme", with 2 marked areas. The numbers in the image match this list.
///     Page: https://acme.com/pricing
///
///     Context: On the pricing page.
///
///     1. Make this button bigger. (bottom center, x 1192–1809, y 1516–1639 in the image)
///        On: button "Start free trial" (#cta-trial, .btn .btn-primary)
///     2. (marked, no note; top right, x 2569–2975, y 290–398 in the image)
///
///     [Image 1] /Users/me/Pictures/Lasso/lasso-2026-12-10-140322.png
enum Brief {
    /// What one mark is on: from Accessibility when inspected, else the window under its ink.
    struct Context {
        var appName: String?
        var windowTitle: String?
        var pageURL: String?
        var elements: [UIElementInfo]
    }

    static func text(capture: LassoCapture, shots: [DisplayShot], layouts: [ComposerLayout],
                     imagePaths: [String], includeAppContext: Bool) -> String {
        let marks = capture.marks.sorted { $0.number < $1.number }
        let multiple = shots.count > 1
        let contexts = marks.map { context(for: $0, shots: shots) }
        var paragraphs: [String] = []

        // What the picture is, and the app and page when the marks share them.
        let apps = unique(contexts.compactMap(\.appName))
        var app: String?, window: String?
        if includeAppContext {
            if apps.count == 1 {
                app = apps[0]
                let titles = unique(contexts.filter { $0.appName == app }.compactMap(\.windowTitle))
                window = titles.count == 1 ? titles[0] : nil
            } else if apps.isEmpty {
                app = shots.first?.appName.map(ComposerLayout.clean).flatMap(nonEmpty)
                window = shots.first?.windowTitle.map(ComposerLayout.clean).flatMap(nonEmpty)
            }
        }
        var subject = multiple ? "Screenshots of \(shots.count) displays" : "Screenshot"
        if includeAppContext && apps.count > 1 {
            subject += " of " + listed(apps)
        } else {
            switch (app, window) {
            case let (app?, window?) where window != app: subject += " of \(app), \"\(window)\","
            case let (app?, _): subject += " of \(app)"
            case let (nil, window?): subject += " of \"\(window)\","
            case (nil, nil): break
            }
        }
        if subject.hasSuffix(",") && marks.isEmpty { subject.removeLast() }
        switch marks.count {
        case 0: subject += "."
        case 1: subject += " with 1 marked area. Its number in the image matches the note below."
        default:
            subject += " with \(marks.count) marked areas. The numbers in the \(multiple ? "images" : "image") match this list."
        }
        let pages = unique(contexts.compactMap(\.pageURL))
        let sharedPage = pages.count == 1 ? pages[0] : nil
        if let sharedPage { subject += "\nPage: \(sharedPage)" }
        paragraphs.append(subject)

        let general = ComposerLayout.clean(capture.generalNote)
        if !general.isEmpty {
            paragraphs.append(marks.isEmpty ? general : "Context: \(general)")
        }

        // One entry per mark: the note, where it is, and what it points at.
        if !marks.isEmpty {
            let lines = zip(marks, contexts).map { mark, context -> String in
                let note = ComposerLayout.clean(mark.displayText)
                let place = location(of: mark, shots: shots, layouts: layouts, multiple: multiple)
                var line: String
                switch (note.isEmpty, place) {
                case (false, let place?): line = "\(mark.number). \(note) (\(place))"
                case (false, nil): line = "\(mark.number). \(note)"
                case (true, let place?): line = "\(mark.number). (marked, no note; \(place))"
                case (true, nil): line = "\(mark.number). (marked, no note)"
                }
                let on = target(context, showApp: includeAppContext && apps.count > 1,
                                showPage: sharedPage == nil)
                if !on.isEmpty {
                    line += "\n" + String(repeating: " ", count: "\(mark.number). ".count) + "On: " + on
                }
                return line
            }
            paragraphs.append(lines.joined(separator: "\n"))
        }

        // The files.
        if !imagePaths.isEmpty {
            paragraphs.append(imagePaths.enumerated().map { "[Image \($0.offset + 1)] \($0.element)" }.joined(separator: "\n"))
        }
        return paragraphs.joined(separator: "\n\n")
    }

    static func context(for mark: LassoMark, shots: [DisplayShot]) -> Context {
        let shot = shots.first { $0.displayID == mark.stroke.displayID }
        let window = shot.flatMap { CropPlanner.dominantWindow(for: mark.stroke.points, in: $0) }
        let target = mark.target
        return Context(appName: (target?.appName ?? window?.appName).map(ComposerLayout.clean).flatMap(nonEmpty),
                       windowTitle: (target?.windowTitle ?? window?.title).map(ComposerLayout.clean).flatMap(nonEmpty),
                       pageURL: target?.pageURL.map(ComposerLayout.clean).flatMap(nonEmpty),
                       elements: target?.elements ?? [])
    }

    /// `button "Start free trial" (#cta-trial, .btn .btn-primary) · https://acme.com/pricing`
    static func target(_ context: Context, showApp: Bool, showPage: Bool) -> String {
        var parts: [String] = []
        if let first = context.elements.first {
            var text = describe(first, detailed: true)
            let others = context.elements.dropFirst().prefix(2).map { describe($0, detailed: false) }
            if !others.isEmpty { text += "; also " + others.joined(separator: ", ") }
            parts.append(text)
        }
        if showApp, let app = context.appName {
            parts.append(context.windowTitle.map { "\(app), \"\($0)\"" } ?? app)
        }
        if showPage, let page = context.pageURL { parts.append(page) }
        return parts.joined(separator: " · ")
    }

    /// One element the way a developer would name it: role, label, DOM selector, link.
    static func describe(_ element: UIElementInfo, detailed: Bool) -> String {
        var text = ComposerLayout.clean(element.roleDescription ?? "").lowercased()
        if text.isEmpty { text = roleWord(element.role) }
        let name = [element.label, element.value].compactMap { $0.map(ComposerLayout.clean) }.first { !$0.isEmpty }
        if let name { text += " \"\(shortened(name, to: 80))\"" }
        guard detailed else { return text }
        var selectors: [String] = []
        if let id = element.domID.map(ComposerLayout.clean), !id.isEmpty { selectors.append("#" + id) }
        let classes = element.domClasses.map(ComposerLayout.clean).filter { !$0.isEmpty }.prefix(4).map { "." + $0 }
        if !classes.isEmpty { selectors.append(classes.joined(separator: " ")) }
        if !selectors.isEmpty { text += " (\(selectors.joined(separator: ", ")))" }
        if let url = element.url.map(ComposerLayout.clean), !url.isEmpty { text += " → \(url)" }
        return text
    }

    /// "AXPopUpButton" → "pop-up button", for elements without a role description.
    static func roleWord(_ role: String) -> String {
        let known: [String: String] = [
            "AXButton": "button", "AXLink": "link", "AXStaticText": "text", "AXImage": "image",
            "AXTextField": "text field", "AXTextArea": "text area", "AXCheckBox": "checkbox",
            "AXRadioButton": "radio button", "AXPopUpButton": "pop-up button", "AXMenuItem": "menu item",
            "AXHeading": "heading", "AXGroup": "group", "AXCell": "cell", "AXRow": "row", "AXTable": "table",
            "AXList": "list", "AXTabGroup": "tab group", "AXToolbar": "toolbar", "AXWindow": "window",
            "AXSlider": "slider", "AXWebArea": "web page", "AXComboBox": "combo box", "AXScrollArea": "scroll area"
        ]
        if let word = known[role] { return word }
        let bare = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
        var words = ""
        for ch in bare {
            if ch.isUppercase && !words.isEmpty { words += " " }
            words += ch.lowercased()
        }
        return words.isEmpty ? "element" : words
    }

    private static func shortened(_ text: String, to limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    private static func nonEmpty(_ s: String) -> String? { s.isEmpty ? nil : s }

    private static func unique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }

    /// "Safari", "Safari and Xcode", "Safari, Xcode and Figma".
    private static func listed(_ items: [String]) -> String {
        let shown = Array(items.prefix(3))
        guard shown.count > 1 else { return shown.first ?? "" }
        return shown.dropLast().joined(separator: ", ") + " and " + shown.last!
    }

    /// "top right, x 1210–1390, y 88–140 in the image", or "[Image 2] top right, …".
    static func location(of mark: LassoMark, shots: [DisplayShot], layouts: [ComposerLayout], multiple: Bool) -> String? {
        guard let index = shots.firstIndex(where: { $0.displayID == mark.stroke.displayID }), index < layouts.count,
              let placed = layouts[index].marks.first(where: { $0.number == mark.number }) else { return nil }
        let layout = layouts[index]
        let box = placed.box
        let x0 = clampInt(box.minX.rounded(.down), 0, layout.canvas.width)
        let x1 = clampInt(box.maxX.rounded(.up), 0, layout.canvas.width)
        let y0 = clampInt(box.minY.rounded(.down), 0, layout.canvas.height)
        let y1 = clampInt(box.maxY.rounded(.up), 0, layout.canvas.height)
        let words = region(of: box, in: layout.shotRect)
        let pixels = "x \(x0)–\(x1), y \(y0)–\(y1)"
        return multiple ? "[Image \(index + 1)] \(words), \(pixels)" : "\(words), \(pixels) in the image"
    }

    private static func clampInt(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> Int {
        Int(min(max(v, lo), hi))
    }

    /// Plain words for where a box sits in the screenshot: thirds, or "full width".
    static func region(of box: CGRect, in area: CGRect) -> String {
        guard area.width > 0, area.height > 0 else { return "center" }
        let wide = box.width > area.width * 0.6
        let tall = box.height > area.height * 0.6
        let fx = (box.midX - area.minX) / area.width
        let fy = (box.midY - area.minY) / area.height
        let h = fx < 1.0 / 3 ? "left" : (fx > 2.0 / 3 ? "right" : "center")
        let v = fy < 1.0 / 3 ? "top" : (fy > 2.0 / 3 ? "bottom" : "middle")
        switch (wide, tall) {
        case (true, true): return "most of the image"
        case (true, false): return "\(v), full width"
        case (false, true): return "\(h), full height"
        case (false, false):
            if v == "middle" && h == "center" { return "center" }
            return "\(v) \(h)"
        }
    }
}
