import CoreGraphics
import Foundation
import LassoCore

/// A point in time an inspection must finish by.
struct Deadline: Sendable {
    let end: UInt64

    init(seconds: TimeInterval) {
        end = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, seconds) * 1_000_000_000)
    }

    var passed: Bool { DispatchTime.now().uptimeNanoseconds >= end }

    var remaining: TimeInterval {
        let now = DispatchTime.now().uptimeNanoseconds
        return now >= end ? 0 : TimeInterval(end - now) / 1_000_000_000
    }
}

/// Walks an app's accessibility tree under a mark: hit-tests the sample
/// points, climbs from each hit to its window, and keeps every element on the
/// way that is worth naming. Reads each element once (one round trip for all
/// its attributes) and stops when the deadline passes, keeping what it has.
final class InspectEngine<Tree: AccessibilityTree> {
    typealias Node = Tree.Node

    struct Candidate {
        let node: Node
        let attributes: NodeAttributes<Node>
        let kind: RoleKind
        /// Inside a web page (DOM id and classes apply) rather than native UI.
        let isWeb: Bool
        /// Display-local points.
        let frame: CGRect
        /// Roles from the window down to this element.
        let path: [String]
    }

    struct Gathered {
        /// In the order found: for one hit, deepest first.
        var candidates: [Candidate] = []
        var window: NodeAttributes<Node>?
        var webArea: NodeAttributes<Node>?
        /// A web page with nothing in its tree: Chromium hasn't built it yet.
        var webAreaEmpty = false
        var hits = 0
        var failures = 0
        var timedOut = false
    }

    let tree: Tree
    let origin: CGPoint
    let deadline: Deadline
    private var cache: [Node: NodeAttributes<Node>] = [:]
    private var unreadable: Set<Node> = []

    init(tree: Tree, origin: CGPoint, deadline: Deadline) {
        self.tree = tree
        self.origin = origin
        self.deadline = deadline
    }

    func forget() {
        cache.removeAll()
        unreadable.removeAll()
    }

    func attributes(of node: Node) -> NodeAttributes<Node>? {
        if let cached = cache[node] { return cached }
        if unreadable.contains(node) { return nil }
        guard let read = tree.read(node) else {
            unreadable.insert(node)
            return nil
        }
        cache[node] = read
        return read
    }

    /// The hit and its ancestors up to and including the window.
    func chain(from hit: Node) -> [(node: Node, attributes: NodeAttributes<Node>)] {
        var out: [(node: Node, attributes: NodeAttributes<Node>)] = []
        var current: Node? = hit
        var visited: Set<Node> = []
        while let node = current, out.count < 64, !visited.contains(node) {
            visited.insert(node)
            guard let attributes = attributes(of: node) else { break }
            if attributes.role == "AXApplication" { break }
            out.append((node, attributes))
            if attributes.role == "AXWindow" { break }
            if deadline.passed { break }
            current = attributes.parent
        }
        return out
    }

    /// Hit-tests display-local `samples` in order and collects the elements found.
    func gather(_ samples: [CGPoint]) -> Gathered {
        var result = Gathered()
        var seen: Set<Node> = []
        var retriedFirstFailure = false
        var index = 0
        while index < samples.count, !deadline.passed {
            let point = InspectSpace.global(samples[index], origin: origin)
            switch tree.hitTest(point) {
            case .timedOut:
                // One unanswered hit already spends most of the budget.
                result.timedOut = true
                return result
            case .failed:
                result.failures += 1
                // WebKit builds its tree on the first request and fails that one: ask again once.
                if result.hits == 0, !retriedFirstFailure, deadline.remaining > 0.08 {
                    retriedFirstFailure = true
                    Thread.sleep(forTimeInterval: 0.04)
                    continue
                }
            case .node(let hit):
                result.hits += 1
                collect(chain(from: hit), into: &result, seen: &seen)
            }
            index += 1
        }
        return result
    }

    private func collect(_ chain: [(node: Node, attributes: NodeAttributes<Node>)], into result: inout Gathered,
                         seen: inout Set<Node>) {
        guard !chain.isEmpty else { return }
        let windowIndex = chain.lastIndex { $0.attributes.role == "AXWindow" }
        if let windowIndex, result.window == nil { result.window = chain[windowIndex].attributes }
        let webIndex = chain.firstIndex { $0.attributes.role == "AXWebArea" }
        if let webIndex, result.webArea == nil {
            result.webArea = chain[webIndex].attributes
            if webIndex == 0, tree.childCount(of: chain[webIndex].node) == 0 { result.webAreaEmpty = true }
        }
        let top = windowIndex ?? chain.count
        for i in 0..<top {
            let (node, attributes) = chain[i]
            guard !seen.contains(node) else { continue }
            seen.insert(node)
            let isWeb = webIndex.map { i < $0 } ?? false
            let identity = isWeb ? attributes.domID : Self.nativeIdentifier(attributes.identifier)
            let hasText = !(attributes.label ?? "").isEmpty || !(Self.meaningfulValue(attributes) ?? "").isEmpty
            let kind = ElementRoles.kind(role: attributes.role, subrole: attributes.subrole, hasText: hasText,
                                         hasIdentity: !(identity ?? "").isEmpty,
                                         hasClasses: isWeb && !attributes.domClasses.isEmpty)
            guard kind != .none, let frame = attributes.frame, frame.width > 0, frame.height > 0 else { continue }
            let path = Self.compactPath(chain[i..<(windowIndex.map { $0 + 1 } ?? chain.count)].reversed().map { $0.attributes.role })
            result.candidates.append(Candidate(node: node, attributes: attributes, kind: kind, isWeb: isWeb,
                                               frame: InspectSpace.local(frame, origin: origin), path: path))
        }
    }

    /// Text from the first few static texts inside an element that has no
    /// label of its own (a card, a Chromium button), so it still has a name.
    func innerText(of node: Node, limit: Int = 80) -> String? {
        var words: [String] = []
        var queue: [(Node, Int)] = [(node, 0)]
        var visited = 0
        while !queue.isEmpty, visited < 24, !deadline.passed {
            let (current, depth) = queue.removeFirst()
            visited += 1
            if current != node, let attributes = attributes(of: current) {
                let text = attributes.role == "AXStaticText" ? (attributes.value ?? attributes.title) : nil
                if let text = TargetText.clean(text, limit: limit) {
                    words.append(text)
                    if words.joined(separator: " ").count >= limit { break }
                    continue
                }
            }
            if depth < 4 { queue.append(contentsOf: tree.children(of: current).prefix(8).map { ($0, depth + 1) }) }
        }
        return TargetText.clean(words.joined(separator: " "), limit: limit)
    }

    /// The finished description of one candidate, cleaned for quoting.
    func info(for candidate: Candidate, innerText: String? = nil) -> UIElementInfo {
        let a = candidate.attributes
        let label = TargetText.clean(a.label, limit: 120) ?? innerText
        var value = TargetText.clean(Self.meaningfulValue(a), limit: 120)
        if value == label { value = nil }
        let identity = candidate.isWeb ? a.domID : Self.nativeIdentifier(a.identifier)
        let classes = candidate.isWeb ? Array(a.domClasses.compactMap { TargetText.clean($0, limit: 64) }.prefix(12)) : []
        let url = a.role == "AXLink" ? a.url.flatMap { TargetText.safeURL($0) } : nil
        return UIElementInfo(role: a.role,
                             roleDescription: ElementRoles.word(role: a.role, subrole: a.subrole, systemDescription: a.roleDescription),
                             label: label, value: value, domID: TargetText.clean(identity, limit: 80),
                             domClasses: classes, url: url, frame: candidate.frame, path: candidate.path)
    }

    // MARK: Pure helpers

    /// A heading's value is its level and a checkbox's is 0 or 1: not words.
    static func meaningfulValue(_ a: NodeAttributes<Node>) -> String? {
        guard let value = a.value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if a.role == "AXHeading" || a.role == "AXCheckBox" || a.role == "AXRadioButton" || a.role == "AXRow" {
            if value.allSatisfy({ $0.isNumber }) { return nil }
        }
        return value
    }

    /// AppKit names views it creates itself `_NS:123`; those mean nothing in source.
    static func nativeIdentifier(_ identifier: String?) -> String? {
        guard let id = identifier?.trimmingCharacters(in: .whitespaces), !id.isEmpty, id.count <= 80,
              !id.hasPrefix("_NS:"), !id.contains("<") else { return nil }
        return id
    }

    /// Very deep web trees: keep the top and the last ten levels.
    static func compactPath(_ roles: [String]) -> [String] {
        guard roles.count > 14 else { return roles }
        return Array(roles.prefix(3)) + ["…"] + Array(roles.suffix(10))
    }
}

// MARK: Ranking

/// One element up for naming, before ranking.
struct RankItem {
    var info: UIElementInfo
    var kind: RoleKind
    /// Lets the caller find its own record again (the engine's candidate index).
    var key: Int
    var score: Double = 0
}

enum Ranking {
    /// The elements that best match a mark, best first, at most `limit`.
    /// Drops weak matches (under a third of the best) and duplicates: the
    /// text inside a link, or two elements with the same frame. A kept
    /// element without a label takes the duplicate's words.
    static func rank(_ items: [RankItem], shape: MarkShape, limit: Int = 3) -> [RankItem] {
        var scored = items.enumerated().map { offset, item -> (Int, RankItem) in
            var item = item
            item.score = shape.score(frame: item.info.frame, kind: item.kind)
            return (offset, item)
        }.filter { $0.1.score > 0 }
        scored.sort { $0.1.score != $1.1.score ? $0.1.score > $1.1.score : $0.0 < $1.0 }
        guard let best = scored.first?.1.score else { return [] }
        let threshold = max(0.1, best * 0.35)
        var kept: [RankItem] = []
        for (_, item) in scored where item.score >= threshold {
            if let k = kept.firstIndex(where: { isSameThing($0.info, item.info) }) {
                if kept[k].info.label == nil { kept[k].info.label = item.info.label ?? item.info.value }
                continue
            }
            kept.append(item)
            if kept.count == limit { break }
        }
        return kept
    }

    static func isSameThing(_ a: UIElementInfo, _ b: UIElementInfo) -> Bool {
        if iou(a.frame, b.frame) > 0.85 { return true }
        let textA = words(a), textB = words(b)
        guard let textA, let textB else { return false }
        let related = textA == textB || textA.contains(textB) || textB.contains(textA)
        return related && (covers(a.frame, b.frame) || covers(b.frame, a.frame))
    }

    static func words(_ e: UIElementInfo) -> String? {
        (e.label ?? e.value).map { $0.lowercased().trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    static func iou(_ a: CGRect, _ b: CGRect) -> Double {
        let i = a.intersection(b)
        guard !i.isNull, i.width > 0, i.height > 0 else { return 0 }
        let inter = Double(i.width * i.height)
        return inter / (Double(a.width * a.height) + Double(b.width * b.height) - inter)
    }

    /// `outer` contains at least 90 % of `inner`.
    static func covers(_ outer: CGRect, _ inner: CGRect) -> Bool {
        let i = outer.intersection(inner)
        guard !i.isNull, inner.width > 0, inner.height > 0 else { return false }
        return Double(i.width * i.height) >= 0.9 * Double(inner.width * inner.height)
    }

    /// For a click: the deepest element, unless it is text inside a control
    /// a level or three up (the words of a link mean the link).
    static func mostSpecific(_ items: [RankItem]) -> RankItem? {
        guard let first = items.first else { return nil }
        guard first.kind == .text || first.kind == .content else { return first }
        for item in items.dropFirst().prefix(3) where item.kind == .control && covers(item.info.frame.insetBy(dx: -2, dy: -2), first.info.frame) {
            return item
        }
        return first
    }
}
