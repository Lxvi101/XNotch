import Foundation
import LassoCore

/// Turns what a mark points at into plain text for the brief, plus words an
/// agent can search its source for. Everything here came off someone else's
/// screen, so it is cleaned (no control characters, no line breaks, no
/// direction overrides) and cut short before it is written anywhere.
public enum TargetText {
    /// One or two plain lines naming what a mark points at, e.g.
    /// `link "Pricing" (#nav-pricing, .nav-link) on https://acme.com/` and
    /// `also: heading "Plans for teams"`, or `button "Save Plan" in Xcode › Settings`.
    /// Just the place (`Xcode › Settings`, `Safari · https://acme.com/`) when no
    /// element could be read. Empty when there is nothing to say.
    public static func lines(for target: MarkTarget) -> [String] {
        let place = location(of: target)
        guard let best = target.elements.first else {
            if let page = target.pageURL.flatMap({ displayURL($0) }) {
                if let app = clean(target.appName, limit: 40) { return ["\(app) · \(page)"] }
                return [page]
            }
            return place.map { [$0] } ?? []
        }
        var first = describe(best)
        if let page = target.pageURL.flatMap({ displayURL($0) }) {
            first += " on \(page)"
        } else if let place {
            first += " in \(place)"
        }
        var lines = [first]
        let others = target.elements.dropFirst().prefix(2).map(describe)
        if !others.isEmpty { lines.append("also: " + others.joined(separator: ", ")) }
        return lines
    }

    /// Words to search the source for, most telling first: quoted visible
    /// text (`"Start free trial"`), DOM ids and identifiers (`cta-trial`),
    /// class names that aren't layout utilities (`btn-primary`), and the
    /// page's path (`/pricing`). At most `limit`, no duplicates.
    public static func searchHints(for target: MarkTarget, limit: Int = 8) -> [String] {
        var hints: [String] = []
        func add(_ hint: String?) {
            guard let hint, !hint.isEmpty, !hints.contains(hint) else { return }
            hints.append(hint)
        }
        for element in target.elements {
            if let label = clean(element.label, limit: 60), label.count >= 2 { add(quoted(label)) }
            if let value = clean(element.value, limit: 60), value.count >= 2,
               value != clean(element.label, limit: 60), isTextual(element.role) {
                add(quoted(value))
            }
            add(clean(element.domID, limit: 60))
            for name in meaningfulClasses(element.domClasses).prefix(3) { add(name) }
        }
        if let page = target.pageURL, let url = URL(string: page), let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            let path = url.path
            if path.count > 1, let route = clean(path, limit: 80) { add(route) }
        }
        return Array(hints.prefix(limit))
    }

    /// One element: `button "Start free trial" (#cta-trial, .btn .btn-primary)`,
    /// `text field "Email" = "jane@acme.com"`, `link "Docs" → https://acme.com/docs`.
    public static func describe(_ element: UIElementInfo) -> String {
        let word = clean(element.roleDescription, limit: 32)
            ?? ElementRoles.word(role: element.role, subrole: nil, systemDescription: nil)
        var text = word
        let label = clean(element.label, limit: 80)
        let value = clean(element.value, limit: 80)
        if let label {
            text += " " + quoted(label)
            if let value, value != label, !isTextual(element.role) || element.role == "AXTextField"
                || element.role == "AXTextArea" || element.role == "AXComboBox" {
                text += " = " + quoted(value)
            }
        } else if let value {
            text += " " + quoted(value)
        }
        var dom: [String] = []
        if let id = clean(element.domID, limit: 60) { dom.append("#" + id) }
        let classes = meaningfulClasses(element.domClasses).prefix(4)
        if !classes.isEmpty { dom.append(classes.map { "." + $0 }.joined(separator: " ")) }
        if !dom.isEmpty { text += " (" + dom.joined(separator: ", ") + ")" }
        if element.role == "AXLink", let url = element.url.flatMap({ displayURL($0, limit: 100) }) {
            text += " → " + url
        }
        return text
    }

    /// Where the mark is: the page address in a browser, else `App › Window`.
    public static func location(of target: MarkTarget) -> String? {
        if let page = target.pageURL.flatMap({ displayURL($0) }) { return page }
        let app = clean(target.appName, limit: 40)
        let window = clean(target.windowTitle, limit: 80)
        switch (app, window) {
        case let (app?, window?) where window != app: return "\(app) › \(window)"
        case let (app?, _): return app
        case let (nil, window?): return window
        default: return nil
        }
    }

    /// Screen text made safe to quote: control characters, line breaks and
    /// invisible direction/zero-width characters become spaces or go, runs of
    /// whitespace collapse, and long text is cut at `limit` characters with "…".
    /// Nil when nothing is left.
    public static func clean(_ text: String?, limit: Int = 120) -> String? {
        guard let text, !text.isEmpty else { return nil }
        var scalars = String.UnicodeScalarView()
        var lastWasSpace = true
        for scalar in text.unicodeScalars {
            let v = scalar.value
            let isBreak = v == 0x0A || v == 0x0D || v == 0x09 || v == 0x0B || v == 0x0C || v == 0x85
                || v == 0x2028 || v == 0x2029 || v == 0xA0 || scalar.properties.isWhitespace
            if isBreak {
                if !lastWasSpace { scalars.append(" "); lastWasSpace = true }
                continue
            }
            let isControl = v < 0x20 || (v >= 0x7F && v <= 0x9F)
            let isInvisible = v == 0x200B || v == 0x200E || v == 0x200F || (v >= 0x202A && v <= 0x202E)
                || (v >= 0x2060 && v <= 0x2069) || v == 0xFEFF || v == 0x00AD || (v >= 0xFFF9 && v <= 0xFFFB)
            if isControl || isInvisible { continue }
            scalars.append(scalar)
            lastWasSpace = false
        }
        var out = String(scalars).trimmingCharacters(in: .whitespaces)
        guard !out.isEmpty else { return nil }
        if out.count > limit {
            out = String(out.prefix(max(1, limit - 1))).trimmingCharacters(in: .whitespaces) + "…"
        }
        return out
    }

    /// A web address as shown in the brief: `safeURL`, with file URLs as
    /// `~/…` paths, cut at `limit` characters.
    public static func displayURL(_ raw: String, limit: Int = 160) -> String? {
        guard let safe = safeURL(raw, limit: 2048) else { return nil }
        if let parts = URLComponents(string: safe), parts.scheme?.lowercased() == "file", !parts.path.isEmpty {
            return clean((parts.path as NSString).abbreviatingWithTildeInPath, limit: limit)
        }
        return clean(safe, limit: limit)
    }

    /// An address read off the screen, made safe to keep and paste: no user
    /// name or password, the values of token-like query parameters (`token`,
    /// `code`, `session`…) replaced with "…", `data:`/`javascript:` cut short.
    public static func safeURL(_ raw: String, limit: Int = 300) -> String? {
        guard let cleaned = clean(raw, limit: 4096) else { return nil }
        guard var parts = URLComponents(string: cleaned), let scheme = parts.scheme?.lowercased() else {
            return clean(cleaned, limit: limit)
        }
        switch scheme {
        case "data", "blob", "javascript":
            return clean(cleaned, limit: min(limit, 40))
        default:
            break
        }
        parts.user = nil
        parts.password = nil
        if let query = parts.percentEncodedQuery {
            parts.percentEncodedQuery = redactPairs(query)
        }
        if let fragment = parts.percentEncodedFragment, fragment.contains("=") {
            parts.percentEncodedFragment = redactPairs(fragment)
        }
        return clean(parts.string ?? cleaned, limit: limit)
    }

    // MARK: Helpers

    static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\"", with: "'") + "\""
    }

    /// Roles whose value is the words on screen (so the value is worth searching for).
    static func isTextual(_ role: String) -> Bool {
        role == "AXStaticText" || role == "AXHeading" || role == "AXTextField" || role == "AXTextArea"
            || role == "AXCell" || role == "AXComboBox"
    }

    static let sensitiveExact: Set<String> = [
        "key", "code", "sig", "sid", "otp", "pwd", "pass", "nonce", "ticket"
    ]
    static let sensitiveParts = [
        "token", "secret", "password", "passwd", "signature", "session", "auth", "credential", "jwt",
        "apikey", "api_key", "api-key", "access_key", "private"
    ]

    static func isSensitive(_ name: String) -> Bool {
        let lower = name.lowercased()
        if sensitiveExact.contains(lower) { return true }
        return sensitiveParts.contains { lower.contains($0) }
    }

    /// `a=1&token=xyz` → `a=1&token=…` (percent-encoded "…").
    static func redactPairs(_ pairs: String) -> String {
        pairs.split(separator: "&", omittingEmptySubsequences: false).map { pair -> String in
            guard let eq = pair.firstIndex(of: "=") else { return String(pair) }
            let name = String(pair[..<eq])
            let decoded = name.removingPercentEncoding ?? name
            return isSensitive(decoded) ? name + "=%E2%80%A6" : String(pair)
        }.joined(separator: "&")
    }

    /// Class names worth showing and searching for: drops layout utilities
    /// (Tailwind-style `flex`, `px-4`, `md:hidden`) and generated hashes
    /// (`css-1x2y3z`, `sc-bdVaJa`, `jsx-123`), which say nothing about which
    /// component this is.
    static func meaningfulClasses(_ classes: [String]) -> [String] {
        var out: [String] = []
        for raw in classes {
            guard let name = clean(raw, limit: 64), name.count >= 2, name.count <= 48, !out.contains(name) else { continue }
            if name.contains(where: { ":[]/()!@#%,.'\"=<> ".contains($0) }) { continue }
            if let first = name.first, first.isNumber { continue }
            if isGenerated(name) || isUtility(name) { continue }
            out.append(name)
        }
        return out
    }

    static func isGenerated(_ name: String) -> Bool {
        let patterns = [
            "^css-[a-z0-9]{4,}$", "^sc-[A-Za-z0-9]{4,}$", "^jsx-[0-9]+$", "^svelte-[a-z0-9]{4,}$",
            "^_[A-Za-z0-9_-]{5,}$", "^[a-z]{1,3}[0-9][a-z0-9]{3,}$", "^astro-[A-Za-z0-9]{6,}$",
            "^ng-(star-inserted|tns-.*|untouched|pristine|valid|invalid|dirty|touched)$", "^data-v-[a-f0-9]+$"
        ]
        return patterns.contains { name.range(of: $0, options: .regularExpression) != nil }
    }

    static let utilityExact: Set<String> = [
        "flex", "grid", "block", "inline", "inline-block", "inline-flex", "hidden", "relative", "absolute",
        "fixed", "sticky", "static", "contents", "container", "truncate", "italic", "underline", "uppercase",
        "lowercase", "capitalize", "visible", "invisible", "grow", "shrink", "shadow", "rounded", "border",
        "ring", "outline", "transition", "transform", "antialiased", "sr-only", "not-sr-only", "group", "peer",
        "isolate", "clearfix", "row", "col", "show", "fade", "in", "d-flex", "d-none", "d-block", "w-full",
        "h-full", "mx-auto", "flex-1", "flex-col", "flex-row", "flex-wrap", "items-center", "justify-center",
        "justify-between", "text-center", "text-left", "text-right", "font-bold", "font-medium", "font-semibold"
    ]
    static let utilityPrefixes = [
        "p-", "px-", "py-", "pt-", "pb-", "pl-", "pr-", "ps-", "pe-", "m-", "mx-", "my-", "mt-", "mb-", "ml-",
        "mr-", "ms-", "me-", "-m", "w-", "h-", "min-w-", "min-h-", "max-w-", "max-h-", "size-", "text-", "bg-",
        "border-", "rounded-", "shadow-", "font-", "leading-", "tracking-", "gap-", "space-", "items-",
        "justify-", "self-", "place-", "content-", "order-", "z-", "top-", "left-", "right-", "bottom-",
        "inset-", "opacity-", "overflow-", "transition-", "duration-", "ease-", "delay-", "scale-", "rotate-",
        "translate-", "cursor-", "select-", "ring-", "outline-", "fill-", "stroke-", "col-", "row-",
        "grid-cols-", "grid-rows-", "flex-", "basis-", "grow-", "shrink-", "aspect-", "object-", "line-clamp-",
        "decoration-", "underline-", "from-", "via-", "to-", "backdrop-", "blur-", "brightness-", "drop-shadow",
        "pointer-events-", "whitespace-", "break-", "align-", "list-", "divide-", "animate-", "will-change-",
        "d-", "mt-md-", "col-md-", "col-sm-", "col-lg-", "float-", "clear-", "display-", "fs-", "fw-", "lh-"
    ]

    static func isUtility(_ name: String) -> Bool {
        if utilityExact.contains(name) { return true }
        return utilityPrefixes.contains { name.hasPrefix($0) }
    }
}
