import CoreGraphics
import Foundation
import LassoCore

/// One inspection from samples to a `MarkTarget`, over any accessibility tree,
/// so the whole flow (retries, Chromium's tree, ranking) runs in tests on a
/// fake tree too.
enum Inspection {
    /// Whether to ask an app for its web tree when the first pass finds nothing.
    struct WebHelp {
        /// Already asked this app (once per launch is enough).
        var alreadyAsked: Bool
        /// A Chromium or Electron app, whose web content stays empty until asked.
        var isChromium: Bool
        var markAsked: () -> Void

        static let never = WebHelp(alreadyAsked: true, isChromium: false, markAsked: {})
    }

    enum Outcome {
        case target(MarkTarget)
        /// The app didn't answer; skip it for a while.
        case unresponsive
    }

    /// What a mark encloses or touches, ranked, plus the page and window it's on.
    static func target<Tree: AccessibilityTree>(tree: Tree, shape: MarkShape, window: ShotWindow, origin: CGPoint,
                                                base: MarkTarget, deadline: Deadline, webHelp: WebHelp,
                                                progress: (MarkTarget) -> Void = { _ in }) -> Outcome {
        let engine = InspectEngine(tree: tree, origin: origin, deadline: deadline)
        let samples = shape.samples(clippedTo: window.frame.insetBy(dx: -1, dy: -1))
        guard !samples.isEmpty else { return .target(base) }
        guard let gathered = gatherWithWebHelp(engine: engine, samples: samples, webHelp: webHelp) else { return .unresponsive }

        var target = located(base, gathered)
        progress(target)
        let items = gathered.candidates.enumerated().map { index, candidate in
            RankItem(info: engine.info(for: candidate), kind: candidate.kind, key: index)
        }
        let ranked = Ranking.rank(items, shape: shape)
        target.elements = ranked.map(\.info)
        progress(target)
        // Naming unlabelled elements reads their children: the slowest part, so last.
        target.elements = ranked.map { item in
            named(item, engine: engine, candidate: gathered.candidates[item.key]).info
        }
        return .target(target)
    }

    /// The most specific element under one display-local point.
    static func element<Tree: AccessibilityTree>(tree: Tree, at point: CGPoint, origin: CGPoint, deadline: Deadline,
                                                 webHelp: WebHelp) -> UIElementInfo? {
        let engine = InspectEngine(tree: tree, origin: origin, deadline: deadline)
        guard let gathered = gatherWithWebHelp(engine: engine, samples: [point], webHelp: webHelp) else { return nil }
        let items = gathered.candidates.enumerated().map { index, candidate in
            RankItem(info: engine.info(for: candidate), kind: candidate.kind, key: index)
        }
        guard let pick = Ranking.mostSpecific(items) else { return nil }
        return named(pick, engine: engine, candidate: gathered.candidates[pick.key]).info
    }

    /// Gathers once; when a Chromium app shows an empty page (its web tree is
    /// built only on request), asks for the tree and gathers again. Nil when
    /// the app didn't answer at all.
    private static func gatherWithWebHelp<Tree>(engine: InspectEngine<Tree>, samples: [CGPoint],
                                                webHelp: WebHelp) -> InspectEngine<Tree>.Gathered? {
        var gathered = engine.gather(samples)
        if gathered.timedOut && gathered.hits == 0 { return nil }
        let looksEmpty = gathered.webAreaEmpty || (gathered.candidates.isEmpty && webHelp.isChromium)
        if looksEmpty, !webHelp.alreadyAsked {
            webHelp.markAsked()
            if engine.tree.requestWebAccessibility() || gathered.webAreaEmpty {
                // Chromium builds the tree asynchronously; give it a moment, then look again.
                let wait = min(0.15, engine.deadline.remaining - 0.1)
                if wait > 0.02 {
                    Thread.sleep(forTimeInterval: wait)
                    engine.forget()
                    let second = engine.gather(samples)
                    if !second.candidates.isEmpty || second.window != nil { gathered = second }
                }
            }
        }
        return gathered
    }

    /// The base target with what the tree knows about the window and page.
    private static func located<Tree>(_ base: MarkTarget, _ gathered: InspectEngine<Tree>.Gathered) -> MarkTarget {
        var target = base
        if let title = TargetText.clean(gathered.window?.title, limit: 160) { target.windowTitle = title }
        if let page = gathered.webArea?.url.flatMap({ TargetText.safeURL($0) }) {
            target.pageURL = page
        } else if let document = gathered.window?.document.flatMap({ TargetText.safeURL($0) }) {
            target.pageURL = document
        }
        return target
    }

    /// Gives an unlabelled container or control the words inside it.
    private static func named<Tree>(_ item: RankItem, engine: InspectEngine<Tree>,
                                    candidate: InspectEngine<Tree>.Candidate) -> RankItem {
        guard item.info.label == nil, item.info.value == nil, item.kind != .text else { return item }
        var named = item
        named.info.label = engine.innerText(of: candidate.node)
        return named
    }
}
