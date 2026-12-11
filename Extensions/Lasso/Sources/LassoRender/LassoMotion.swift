import CoreGraphics
import Foundation
import LassoCore

/// Where the frozen frame is while it flies into the notch on commit. The
/// renderer moves the screenshot and marks this way; the overlay can apply the
/// same to its SwiftUI chrome (badges, notes) so everything leaves together:
/// scale by `scale` about `anchor` (display-local points), then fade to `opacity`.
public struct LassoExitPresentation: Sendable, Hashable {
    public var scale: CGFloat
    public var anchor: CGPoint
    public var opacity: Double
    /// The card's corner radius on screen, in points.
    public var cornerRadius: CGFloat

    public init(scale: CGFloat, anchor: CGPoint, opacity: Double, cornerRadius: CGFloat) {
        self.scale = scale
        self.anchor = anchor
        self.opacity = opacity
        self.cornerRadius = cornerRadius
    }

    public static let identity = LassoExitPresentation(scale: 1, anchor: .zero, opacity: 1, cornerRadius: 0)

    /// The transform to apply to display-local content.
    public var transform: CGAffineTransform {
        CGAffineTransform(translationX: anchor.x, y: anchor.y).scaledBy(x: scale, y: scale).translatedBy(x: -anchor.x, y: -anchor.y)
    }
}

public enum LassoMotion {
    /// The exit at `time`: shrinking toward the notch for a full-effects commit,
    /// fading in place otherwise; `.identity` before any exit.
    public static func exitPresentation(for scene: LassoScene, at time: Double) -> LassoExitPresentation {
        guard let exit = scene.exit, let exitAt = scene.exitAt else { return .identity }
        let anchor = scene.notchPoint ?? CGPoint(x: scene.size.width / 2, y: 0)
        let e = clamp01((time - exitAt) / LassoTiming.exitDuration)
        switch (exit, scene.effects) {
        case (.commit, .full):
            // A beat for the flash, then an accelerating dive into the notch.
            // It stays solid while it shrinks and only fades as it reaches the
            // notch, so it reads as one object rather than a ghost of the screen.
            let k = easeInCubic((e - 0.14) / 0.86)
            let scale = 1 - 0.95 * k
            let corner = min(22, scene.size.height * scale * 0.2) * smoothstep(0, 0.1, k)
            return LassoExitPresentation(scale: scale, anchor: anchor, opacity: 1 - smoothstep(0.8, 1, e),
                                         cornerRadius: corner)
        case (.cancel, .full):
            return LassoExitPresentation(scale: 1, anchor: anchor, opacity: 1 - smoothstep(0.6, 1, e), cornerRadius: 0)
        default:
            return LassoExitPresentation(scale: 1, anchor: anchor, opacity: 1 - smoothstep(0, 1, e), cornerRadius: 0)
        }
    }

    /// Whether the exit animation has run its course (the view is fully transparent).
    public static func exitFinished(_ scene: LassoScene, at time: Double) -> Bool {
        guard scene.exit != nil, let exitAt = scene.exitAt else { return false }
        return time >= exitAt + LassoTiming.exitDuration
    }
}
