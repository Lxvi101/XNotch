import Foundation

/// Cleans text read from the screen before it goes into the brief.
///
/// Window titles, page addresses, element labels and DOM names are chosen by
/// whoever made the page, and the brief is pasted straight into an agent. So
/// each value is written as data: on one line, without control or invisible
/// formatting characters, capped in length, and in double quotes with embedded
/// quotes and backslashes escaped. Page addresses keep only scheme, host and
/// path; query strings and fragments (tokens, session ids) are dropped.
enum ScreenText {
    static let appNameLimit = 40
    static let titleLimit = 100
    static let labelLimit = 80
    static let idLimit = 60
    static let classesLimit = 100
    static let urlLimit = 120

    /// One line, single spaces, no control or format characters (bidi overrides,
    /// zero-width marks), at most `limit` characters ending in "…" when cut.
    static func clean(_ text: String, limit: Int) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator, .surrogate:
                scalars.append(" ")
            case .format where scalar.value != 0x200D:   // keep the emoji joiner
                continue
            default:
                scalars.append(scalar)
            }
        }
        let single = String(scalars).split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        guard single.count > limit else { return single }
        return String(single.prefix(max(1, limit - 1))).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// `"Pricing · Acme"`, with `"` and `\` escaped; nil when nothing is left.
    static func quoted(_ text: String?, limit: Int) -> String? {
        guard let text else { return nil }
        let cleaned = clean(text, limit: limit)
        guard !cleaned.isEmpty else { return nil }
        var out = "\""
        for ch in cleaned {
            if ch == "\\" || ch == "\"" { out.append("\\") }
            out.append(ch)
        }
        return out + "\""
    }

    /// An app's name for the first line, unquoted: the system supplies it, but
    /// it is cleaned and capped anyway, and kept to name-like characters.
    static func appName(_ text: String) -> String? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " .-_&+'()·"))
        let single = clean(text, limit: 200)
        let kept = String(String.UnicodeScalarView(single.unicodeScalars.filter { allowed.contains($0) }))
        let cleaned = clean(kept, limit: appNameLimit)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Scheme, host, port and path of a page or link address, quoted; query,
    /// fragment and credentials dropped. nil when it doesn't parse.
    static func url(_ text: String) -> String? {
        let raw = clean(text, limit: 4096)
        guard let parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(), !scheme.isEmpty else {
            return nil
        }
        var kept: String
        if let host = parts.percentEncodedHost, !host.isEmpty {
            kept = "\(scheme)://\(host)"
            if let port = parts.port { kept += ":\(port)" }
            kept += parts.percentEncodedPath
        } else if scheme == "file" || scheme == "about" {
            kept = "\(scheme):" + (scheme == "file" ? "//" : "") + parts.percentEncodedPath
        } else {
            kept = "\(scheme):"
        }
        return quoted(kept, limit: urlLimit)
    }
}
