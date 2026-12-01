import AppKit
import SwiftUI

/// One version's notes from `releases/<version>.md`, bundled in
/// Contents/Resources/Releases. The same file is the GitHub release notes and
/// the update dialog's text (scripts/release_notes.py renders both).
///
/// Format: a summary paragraph, then any number of sections. A section starts
/// with `## Title`, may have a hero image `![alt](<version>/name.jpg)` (relative
/// to `releases/`), then paragraphs and `- ` bullets. Blank lines between blocks.
/// Notes without headings are one untitled section.
struct ReleaseNote: Identifiable {
    enum Block: Equatable {
        case paragraph(String)
        case bullets([String])
    }

    struct Section: Identifiable {
        let id: Int
        var title: String?
        /// Relative to the Releases folder.
        var hero: String?
        var heroAlt: String = ""
        var blocks: [Block] = []
    }

    let version: String
    /// The first paragraph, before any section.
    let summary: String?
    let sections: [Section]

    var id: String { version }

    init(version: String, markdown: String) {
        self.version = version
        var summary: String?
        var sections: [Section] = []
        var current = Section(id: 0)
        func flush() {
            if current.title != nil || current.hero != nil || !current.blocks.isEmpty { sections.append(current) }
            current = Section(id: sections.count)
        }
        for chunk in markdown.components(separatedBy: "\n\n") {
            let lines = chunk.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard !lines.isEmpty else { continue }
            var rest = lines[...]
            // A heading or an image may sit on the first lines of a chunk.
            while let line = rest.first {
                if line.hasPrefix("## ") {
                    flush()
                    current.title = String(line.dropFirst(3))
                } else if let image = Self.image(line) {
                    current.hero = image.path
                    current.heroAlt = image.alt
                } else {
                    break
                }
                rest = rest.dropFirst()
            }
            guard !rest.isEmpty else { continue }
            if rest.allSatisfy({ $0.hasPrefix("- ") }) {
                current.blocks.append(.bullets(rest.map { String($0.dropFirst(2)) }))
            } else {
                let text = rest.joined(separator: " ")
                if summary == nil, sections.isEmpty, current.title == nil, current.hero == nil, current.blocks.isEmpty {
                    summary = text
                } else {
                    current.blocks.append(.paragraph(text))
                }
            }
        }
        flush()
        self.summary = summary
        self.sections = sections
    }

    /// `![alt](path)` on a line of its own.
    private static func image(_ line: String) -> (alt: String, path: String)? {
        guard line.hasPrefix("!["), line.hasSuffix(")"), let close = line.range(of: "](") else { return nil }
        let alt = String(line[line.index(line.startIndex, offsetBy: 2)..<close.lowerBound])
        let path = String(line[close.upperBound..<line.index(before: line.endIndex)])
        // Only files next to the notes: never a path out of the Releases folder.
        guard !path.isEmpty, !path.contains(".."), !path.hasPrefix("/"), !path.contains("://") else { return nil }
        return (alt, path)
    }

    static var directory: URL? { Bundle.main.resourceURL?.appendingPathComponent("Releases", isDirectory: true) }

    /// Newest first.
    static func bundled() -> [ReleaseNote] {
        guard let directory, let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return [] }
        return files.filter { $0.pathExtension == "md" }
            .compactMap { url in
                (try? String(contentsOf: url, encoding: .utf8)).map {
                    ReleaseNote(version: url.deletingPathExtension().lastPathComponent, markdown: $0)
                }
            }
            .sorted { $0.version.compare($1.version, options: .numeric) == .orderedDescending }
    }
}

struct ChangelogPane: View {
    @State private var notes = ReleaseNote.bundled()

    private var installed: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 36) {
                if notes.isEmpty {
                    Text("No release notes in this build.").foregroundStyle(.secondary)
                }
                ForEach(notes) { note in
                    release(note)
                }
            }
            .padding(24)
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func release(_ note: ReleaseNote) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("Version \(note.version)")
                        .font(.title2.weight(.semibold))
                    if note.version == installed {
                        Text("Installed")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(.quaternary))
                    }
                }
                if let summary = note.summary {
                    Text(markdown(summary))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            ForEach(note.sections) { section in
                self.section(section)
            }
        }
    }

    private func section(_ section: ReleaseNote.Section) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let hero = section.hero, let image = Self.image(hero) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.08)))
                    .accessibilityLabel(section.heroAlt)
            }
            if let title = section.title {
                Text(title).font(.title3.weight(.semibold))
            }
            ForEach(Array(section.blocks.enumerated()), id: \.offset) { _, block in
                view(for: block)
            }
        }
        .padding(section.hero == nil && section.title == nil ? 0 : 16)
        .background {
            if section.hero != nil || section.title != nil {
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.quinary)
            }
        }
    }

    @ViewBuilder
    private func view(for block: ReleaseNote.Block) -> some View {
        switch block {
        case .paragraph(let text):
            Text(markdown(text))
                .fixedSize(horizontal: false, vertical: true)
        case .bullets(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•").foregroundStyle(.secondary)
                        Text(markdown(item))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private static func image(_ path: String) -> NSImage? {
        guard let url = ReleaseNote.directory?.appendingPathComponent(path) else { return nil }
        return NSImage(contentsOf: url)
    }

    private func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text)) ?? AttributedString(text)
    }
}
