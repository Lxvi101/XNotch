import AppKit
import SwiftUI
import XNotchKit

// MARK: The rings

/// The wheel for one kind of file, laid out by hand: a live preview, then
/// each ring's slices, shown or hidden and dragged into order.
struct WheelLayoutSections: View {
    @ObservedObject var preferences: ConverterPreferences
    @Binding var kind: FileKind
    let edit: (CustomScript) -> Void

    private var layout: WheelLayout { preferences.layout(for: kind) }
    private var scripts: [CustomScript] { preferences.scripts.filter(\.isRunnable) }

    var body: some View {
        let offer = Catalog.offer(for: kind, sourceExtensions: [], layout: layout, scripts: scripts)
        Section {
            Picker("Files", selection: $kind) {
                ForEach(FileKind.allCases) { Text($0.settingsTitle).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            VStack(spacing: 6) {
                if offer.isEmpty {
                    Text("Nothing's left on the wheel, so it won't open for \(kind.noun(2).lowercased()).")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 120)
                } else {
                    WheelPreview(kind: kind, offer: offer)
                        .id(offer)
                }
                HStack {
                    Spacer()
                    Button("Reset \(kind.settingsTitle)") {
                        withAnimation(KitMotion.content) { preferences.setLayout(WheelLayout(), for: kind) }
                    }
                    .controlSize(.small)
                    .disabled(layout.isDefault)
                }
            }
            .frame(maxWidth: .infinity)
        } header: {
            Text("The Wheel")
        } footer: {
            Text("Each kind of file has its own wheel. Hover a slice in the preview to see what it does.")
                .foregroundStyle(.secondary)
        }

        Section {
            let formats = layout.formats.arranged(Catalog.formats(for: kind), id: \.id)
            ReorderableRows(formats, onMove: { format, index in
                move(format.id, to: index, in: formats.map(\.id), ring: \.formats)
            }) { format in
                FormatRow(format: format, kind: kind,
                          isOn: binding(format.id, ring: \.formats, limit: Catalog.maxFormats))
            }
        } header: {
            Text("Inner Ring: Formats")
        } footer: {
            Text("Clockwise from the top. Up to \(Catalog.maxFormats) fit. When the wheel opens, the format the files are already in is left out.")
                .foregroundStyle(.secondary)
        }

        Section {
            let items = layout.tools.arranged(Catalog.outerItems(for: kind, scripts: scripts), id: \.ringID)
            if items.isEmpty {
                Text("\(kind.settingsTitle) have no tools. Scripts you write for them show up here.")
                    .foregroundStyle(.secondary)
            } else {
                ReorderableRows(items.map(OuterItem.init), onMove: { item, index in
                    move(item.id, to: index, in: items.map(\.ringID), ring: \.tools)
                }) { item in
                    OuterRow(action: item.action,
                             isOn: binding(item.id, ring: \.tools, limit: Catalog.maxTools),
                             edit: edit)
                }
            }
        } header: {
            Text("Outer Ring: Tools and Scripts")
        } footer: {
            Text("Clockwise from the top. Up to \(Catalog.maxTools) fit.")
                .foregroundStyle(.secondary)
        }
    }

    private func move(_ id: String, to index: Int, in ids: [String], ring: WritableKeyPath<WheelLayout, RingSetup>) {
        var order = ids
        order.removeAll { $0 == id }
        order.insert(id, at: min(index, order.count))
        var layout = layout
        layout[keyPath: ring].order = order
        preferences.setLayout(layout, for: kind)
    }

    /// On while the slice is on the wheel. Turning one on is refused once the ring is full.
    private func binding(_ id: String, ring: WritableKeyPath<WheelLayout, RingSetup>, limit: Int) -> RingToggle {
        let layout = layout
        let setup = layout[keyPath: ring]
        let all: [String] = ring == \WheelLayout.formats
            ? Catalog.formats(for: kind).map(\.id)
            : Catalog.outerItems(for: kind, scripts: scripts).map(\.ringID)
        let shownCount = all.filter { !setup.hidden.contains($0) }.count
        let isOn = !setup.hidden.contains(id)
        return RingToggle(isOn: Binding {
            isOn
        } set: { on in
            var layout = layout
            if on { layout[keyPath: ring].hidden.remove(id) } else { layout[keyPath: ring].hidden.insert(id) }
            withAnimation(KitMotion.content) { preferences.setLayout(layout, for: kind) }
        }, isBlocked: !isOn && shownCount >= limit, limit: limit)
    }
}

private struct RingToggle {
    var isOn: Binding<Bool>
    var isBlocked: Bool
    var limit: Int
}

private struct OuterItem: Identifiable {
    let action: Action
    var id: String { action.ringID }
}

private struct FormatRow: View {
    let format: Format
    let kind: FileKind
    let isOn: RingToggle

    var body: some View {
        HStack(spacing: 10) {
            Text(format.title)
                .font(.system(size: 10, weight: .heavy, design: .rounded))
                .tracking(0.3)
                .foregroundStyle(.white)
                .frame(width: 42, height: 26)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.converterTint.gradient))
                .opacity(isOn.isOn.wrappedValue ? 1 : 0.45)
            VStack(alignment: .leading, spacing: 2) {
                Text(format.summary(for: kind))
                if Catalog.needsFFmpeg(.convert(format), kind: kind) {
                    Text("Uses ffmpeg")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            RingSwitch(title: format.title, toggle: isOn)
        }
    }
}

private struct OuterRow: View {
    let action: Action
    let isOn: RingToggle
    let edit: (CustomScript) -> Void

    var body: some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(script == nil ? Color.converterTint.gradient : Color.gray.gradient)
                .frame(width: 26, height: 26)
                .overlay {
                    Image(systemName: action.symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .opacity(isOn.isOn.wrappedValue ? 1 : 0.45)
            VStack(alignment: .leading, spacing: 2) {
                Text(action.title)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if let script {
                Button("Edit") { edit(script) }
                    .controlSize(.small)
            }
            RingSwitch(title: action.title, toggle: isOn)
        }
    }

    private var script: CustomScript? {
        if case .script(let script) = action { script } else { nil }
    }

    private var detail: String {
        switch action {
        case .tool(let tool): tool.verb
        case .script(let script): "Script, run \(script.run == .eachFile ? "for each file" : "once for all files")"
        case .convert: ""
        }
    }
}

private struct RingSwitch: View {
    let title: String
    let toggle: RingToggle

    var body: some View {
        Toggle(title, isOn: toggle.isOn)
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(toggle.isBlocked)
            .help(toggle.isBlocked ? "Turn another off first: \(toggle.limit) fit on this ring." : "")
    }
}

// MARK: Scripts

/// Your scripts, whichever kinds of file they're for.
struct ScriptsSection: View {
    @ObservedObject var preferences: ConverterPreferences
    let kind: FileKind
    let edit: (CustomScript) -> Void

    var body: some View {
        Section {
            ForEach(preferences.scripts) { script in
                HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.gray.gradient)
                        .frame(width: 26, height: 26)
                        .overlay {
                            Image(systemName: script.displaySymbol)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(script.title)
                        Text(summary(of: script))
                            .font(.caption)
                            .foregroundStyle(script.isRunnable ? Color.secondary : Color.orange)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button("Edit") { edit(script) }
                        .controlSize(.small)
                }
                .contextMenu {
                    Button("Edit\u{2026}") { edit(script) }
                    Button("Duplicate") { duplicate(script) }
                    Divider()
                    Button("Delete", role: .destructive) { preferences.scripts.removeAll { $0.id == script.id } }
                }
            }
            HStack {
                Spacer()
                Button("New Script\u{2026}") { edit(.new(for: kind)) }
            }
        } header: {
            Text("Scripts")
        } footer: {
            Text("A script runs in zsh, like in Terminal, with the files as arguments, and goes on the outer ring for the kinds of file it works on. Files it saves to $XNOTCH_OUTPUT_DIR, or prints the paths of, are the result, revealed or added to the shelf like converted files.")
                .foregroundStyle(.secondary)
        }
    }

    private func summary(of script: CustomScript) -> String {
        if script.kinds.isEmpty { return "Works on nothing yet" }
        if !script.isRunnable { return "Empty, so it's not on the wheel" }
        let kinds = FileKind.allCases.filter(script.kinds.contains)
        return kinds.count == FileKind.allCases.count ? "All files" : kinds.map(\.settingsTitle).joined(separator: ", ")
    }

    private func duplicate(_ script: CustomScript) {
        var copy = script
        copy.id = UUID()
        copy.name = script.title + " Copy"
        if let index = preferences.scripts.firstIndex(where: { $0.id == script.id }) {
            preferences.scripts.insert(copy, at: index + 1)
        } else {
            preferences.scripts.append(copy)
        }
    }
}

/// Writing a script: its name and icon, what it works on, and the code.
struct ScriptEditor: View {
    @State private var draft: CustomScript
    let isNew: Bool
    let onSave: (CustomScript) -> Void
    let onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var choosingSymbol = false
    @State private var confirmingDelete = false

    init(script: CustomScript, isNew: Bool, onSave: @escaping (CustomScript) -> Void, onDelete: @escaping () -> Void) {
        _draft = State(initialValue: script)
        self.isNew = isNew
        self.onSave = onSave
        self.onDelete = onDelete
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $draft.name, prompt: Text("Resize for Web"))
                    LabeledContent("Icon") {
                        Button { choosingSymbol = true } label: {
                            HStack(spacing: 8) {
                                Image(systemName: draft.displaySymbol)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 26, height: 26)
                                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.gray.gradient))
                                Text("Choose\u{2026}")
                            }
                        }
                        .buttonStyle(.borderless)
                        .popover(isPresented: $choosingSymbol, arrowEdge: .trailing) {
                            SymbolPicker(selection: $draft.symbol)
                        }
                    }
                    LabeledContent("Works on") {
                        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                            GridRow { kindToggle(.image); kindToggle(.gif); kindToggle(.pdf) }
                            GridRow { kindToggle(.document); kindToggle(.video); kindToggle(.audio) }
                        }
                    }
                }

                Section {
                    CodeEditor(text: $draft.source, placeholder: Self.example)
                        .frame(minHeight: 170)
                } header: {
                    Text("Script")
                } footer: {
                    Text("""
                    The files are "$@"; run for each file, that's just "$1". \
                    $XNOTCH_OUTPUT_DIR is where Converter saves, set in Converted Files, and the script runs in it. \
                    $XNOTCH_FILE_KIND is image, gif, pdf, document, video or audio. \
                    It runs as a login shell, so Homebrew's tools are on the PATH. Stopping with an error shows its last line.
                    """)
                    .foregroundStyle(.secondary)
                }

                Section {
                    Picker("Run", selection: $draft.run) {
                        ForEach(CustomScript.Run.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("Result", selection: $draft.result) {
                        ForEach(CustomScript.Result.allCases) { Text($0.title).tag($0) }
                    }
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                if !isNew {
                    Button("Delete Script", role: .destructive) { confirmingDelete = true }
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Add Script" : "Save") {
                    onSave(draft)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!draft.isRunnable)
            }
            .padding(16)
        }
        .frame(width: 560, height: 660)
        .confirmationDialog("Delete \u{201C}\(draft.title)\u{201D}?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) {
                onDelete()
                dismiss()
            }
        } message: {
            Text("It comes off every wheel it's on.")
        }
    }

    private func kindToggle(_ kind: FileKind) -> some View {
        Toggle(kind.settingsTitle, isOn: Binding {
            draft.kinds.contains(kind)
        } set: { on in
            if on { draft.kinds.insert(kind) } else { draft.kinds.remove(kind) }
        })
        .toggleStyle(.checkbox)
    }

    private static let example = """
    # Make a 1200-pixel-wide JPEG of each image, next to the others.
    sips -s format jpeg --resampleWidth 1200 "$1" \\
      --out "$XNOTCH_OUTPUT_DIR/${1:t:r} (Web).jpg"
    """
}

/// A plain-text editor for code: monospaced, and no smart quotes or dashes,
/// which would break the script.
private struct CodeEditor: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }
        textView.delegate = context.coordinator
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.textContainerInset = NSSize(width: 2, height: 6)
        textView.string = text
        let placeholderView = NSTextField(wrappingLabelWithString: placeholder)
        placeholderView.font = textView.font
        placeholderView.textColor = .placeholderTextColor
        placeholderView.translatesAutoresizingMaskIntoConstraints = false
        placeholderView.isHidden = !text.isEmpty
        textView.addSubview(placeholderView)
        NSLayoutConstraint.activate([
            placeholderView.leadingAnchor.constraint(equalTo: textView.leadingAnchor, constant: 7),
            placeholderView.trailingAnchor.constraint(lessThanOrEqualTo: textView.trailingAnchor, constant: -7),
            placeholderView.topAnchor.constraint(equalTo: textView.topAnchor, constant: 6),
        ])
        context.coordinator.placeholder = placeholderView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView, textView.string != text else { return }
        textView.string = text
        context.coordinator.placeholder?.isHidden = !text.isEmpty
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        weak var placeholder: NSTextField?

        init(text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            text.wrappedValue = textView.string
            placeholder?.isHidden = !textView.string.isEmpty
        }
    }
}

/// SF Symbols to pick from, searchable, plus any other one by its name.
private struct SymbolPicker: View {
    @Binding var selection: String
    @State private var query = ""
    private static let columns = 8
    private static let cell: CGFloat = 34

    var body: some View {
        let results = self.results
        VStack(alignment: .leading, spacing: 10) {
            TextField("Search, or type a symbol\u{2019}s name", text: $query)
                .textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.cell), spacing: 6), count: Self.columns), spacing: 6) {
                    ForEach(results, id: \.self) { name in
                        let selected = name == selection
                        Button { selection = name } label: {
                            Image(systemName: name)
                                .font(.system(size: 15))
                                .frame(width: Self.cell, height: Self.cell)
                                .foregroundStyle(selected ? Color.white : Color.primary)
                                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(selected ? Color.accentColor : Color.primary.opacity(0.06)))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(name)
                    }
                }
            }
            .frame(height: 236)
            .overlay {
                if results.isEmpty {
                    Text("No symbol by that name")
                        .foregroundStyle(.secondary)
                }
            }
            Text("Any SF Symbol works. Type its name, like \u{201C}camera.filters\u{201D}.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(width: CGFloat(Self.columns) * Self.cell + CGFloat(Self.columns - 1) * 6 + 24)
    }

    private var results: [String] {
        let query = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return Self.symbols.map(\.name) }
        var found = Self.symbols.filter { $0.name.contains(query) || $0.keywords.contains(query) }.map(\.name)
        if !found.contains(query), NSImage(systemSymbolName: query, accessibilityDescription: nil) != nil {
            found.insert(query, at: 0)
        }
        return found
    }

    private static let symbols: [(name: String, keywords: String)] = [
        ("terminal", "script shell code command"),
        ("wand.and.stars", "magic enhance auto"),
        ("sparkles", "ai magic new clean"),
        ("scissors", "cut trim"),
        ("crop", "crop trim"),
        ("crop.rotate", "rotate straighten"),
        ("rotate.right", "rotate turn"),
        ("arrow.left.and.right.righttriangle.left.righttriangle.right", "flip mirror"),
        ("aspectratio", "resize ratio"),
        ("square.resize", "resize scale"),
        ("arrow.up.left.and.arrow.down.right", "enlarge upscale"),
        ("arrow.down.right.and.arrow.up.left", "shrink compress"),
        ("photo", "image picture"),
        ("photo.stack", "images batch"),
        ("photo.badge.plus", "image add"),
        ("camera", "photo"),
        ("camera.filters", "filter effect"),
        ("camera.aperture", "lens"),
        ("paintbrush", "paint brush draw"),
        ("paintpalette", "color palette"),
        ("eyedropper", "color pick"),
        ("circle.lefthalf.filled", "contrast grayscale black white"),
        ("drop", "watermark water"),
        ("signature", "sign watermark"),
        ("film", "video movie"),
        ("video", "camera movie record"),
        ("play.rectangle", "video play"),
        ("music.note", "audio song"),
        ("waveform", "audio sound"),
        ("mic", "voice record transcribe"),
        ("speaker.wave.2", "sound volume normalize"),
        ("captions.bubble", "subtitles transcribe"),
        ("doc", "file document"),
        ("doc.text", "text document"),
        ("doc.on.doc", "copy duplicate"),
        ("doc.richtext", "document"),
        ("text.magnifyingglass", "ocr search"),
        ("textformat", "text font"),
        ("character.book.closed", "translate dictionary"),
        ("globe", "web translate language"),
        ("folder", "folder move"),
        ("folder.badge.plus", "folder new"),
        ("archivebox", "archive zip"),
        ("doc.zipper", "zip compress archive"),
        ("tray.and.arrow.up", "upload"),
        ("tray.and.arrow.down", "download"),
        ("square.and.arrow.up", "share export upload"),
        ("icloud.and.arrow.up", "upload cloud"),
        ("externaldrive", "drive disk backup"),
        ("server.rack", "server upload"),
        ("network", "server upload"),
        ("link", "url share"),
        ("paperplane", "send"),
        ("envelope", "mail email send"),
        ("message", "chat send"),
        ("printer", "print"),
        ("lock", "encrypt protect password"),
        ("lock.open", "decrypt unlock"),
        ("key", "password secret"),
        ("eye.slash", "hide private redact"),
        ("location.slash", "metadata gps strip"),
        ("tag", "label rename"),
        ("pencil", "rename edit"),
        ("character.cursor.ibeam", "rename text"),
        ("number", "number count"),
        ("calendar", "date"),
        ("clock", "time"),
        ("qrcode", "qr code"),
        ("barcode", "barcode"),
        ("chart.bar", "stats chart"),
        ("slider.horizontal.3", "adjust settings"),
        ("gearshape", "settings"),
        ("hammer", "build tool"),
        ("wrench.and.screwdriver", "tools fix"),
        ("curlybraces", "code json"),
        ("chevron.left.forwardslash.chevron.right", "code html"),
        ("cpu", "process compute"),
        ("bolt", "fast quick"),
        ("flame", "hot"),
        ("leaf", "light small"),
        ("star", "favorite"),
        ("heart", "favorite like"),
        ("bookmark", "save"),
        ("flag", "mark"),
        ("pin", "pin keep"),
        ("trash", "delete remove"),
        ("shippingbox", "package"),
        ("cube", "3d model"),
        ("square.stack.3d.up", "layers stack"),
        ("rectangle.on.rectangle", "duplicate"),
        ("ant", "debug"),
    ].filter { NSImage(systemSymbolName: $0.name, accessibilityDescription: nil) != nil }
}

// MARK: Names

extension FileKind {
    /// "Images", "Videos": the picker and lists in Settings.
    var settingsTitle: String {
        switch self {
        case .image: "Images"
        case .gif: "GIFs"
        case .pdf: "PDFs"
        case .document: "Documents"
        case .video: "Videos"
        case .audio: "Audio"
        }
    }
}

extension Format {
    /// What a file becomes in this format, in a few words.
    func summary(for kind: FileKind) -> String {
        switch id {
        case "jpg": kind == .pdf ? "A JPEG of each page" : "JPEG image"
        case "png": kind == .pdf ? "A PNG of each page" : "Lossless, keeps transparency"
        case "heic": kind == .pdf ? "A HEIC of each page" : "Apple's compact photo format"
        case "webp": kind == .gif ? "Animated WebP" : "WebP, for the web"
        case "avif": "AVIF, the smallest for the web"
        case "tiff": "Uncompressed, for print"
        case "gif": kind == .video ? "Animated GIF" : "GIF image"
        case "pdf": kind == .image ? "PDF, one page per image" : "PDF document"
        case "txt": "Plain text"
        case "docx": "Word document"
        case "rtf": "Rich text"
        case "html": "Web page"
        case "odt": "OpenDocument text"
        case "mp4": "Video that plays anywhere"
        case "mov": "QuickTime movie"
        case "webm": "WebM, for the web"
        case "mp3": kind == .video ? "Just the sound, as MP3" : "Audio that plays anywhere"
        case "m4a": kind == .video ? "Just the sound, as AAC" : "AAC audio"
        case "wav": "Uncompressed audio"
        case "flac": "Lossless audio"
        case "aiff": "Uncompressed audio, Apple's"
        case "ogg": "Ogg Vorbis audio"
        case "opus": "Opus, small and good for voice"
        default: title
        }
    }
}

extension Color {
    /// Converter's orange.
    static let converterTint = Color(red: 1, green: 0.478, blue: 0.184)
}
