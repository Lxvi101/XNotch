import CoreGraphics
import Foundation
import LassoCore

// CONTRACT (shared with LassoOverlay). The renderer agent owns this file and may
// add fields with default values, but must not rename or remove these.

/// One stroke as the renderer needs it. Points are raw display-local points;
/// the renderer smooths them itself (LassoGeometry.smooth) and caches by id.
public struct RenderStroke: Sendable, Hashable, Identifiable {
    public var id: UUID
    public var points: [CGPoint]
    public var startedAt: Double
    /// nil while the pen is still down.
    public var endedAt: Double?
    public var isClosed: Bool
    public var number: Int

    public init(id: UUID, points: [CGPoint], startedAt: Double, endedAt: Double?, isClosed: Bool, number: Int) {
        self.id = id
        self.points = points
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.isClosed = isClosed
        self.number = number
    }

    public init(_ stroke: LassoStroke, number: Int) {
        self.init(id: stroke.id, points: stroke.points, startedAt: stroke.startedAt, endedAt: stroke.endedAt,
                  isClosed: stroke.isClosed, number: number)
    }
}

/// How the overlay leaves.
public enum OverlayExit: Sendable, Hashable {
    /// Finished: the capture is kept (flies toward the notch).
    case commit
    /// Cancelled: everything dissolves.
    case cancel
}

/// What one display's overlay shows at a moment. The overlay sets it on every
/// input event; the view renders it at the display's refresh rate.
public struct LassoScene: Sendable {
    /// The display's size in points.
    public var size: CGSize
    public var strokes: [RenderStroke]
    /// The pen, display-local; nil when the pointer is on another display.
    public var pointer: CGPoint?
    public var isPenDown: Bool
    /// The microphone is on.
    public var isListening: Bool
    /// 0…1, already smoothed by LassoVoice.
    public var voiceLevel: Float
    /// Session time the overlay appeared (intro animation).
    public var appearedAt: Double
    /// Set when the overlay starts leaving.
    public var exit: OverlayExit?
    public var exitAt: Double?
    /// Where a committed capture flies to, display-local (the notch, top center).
    public var notchPoint: CGPoint?
    public var effects: EffectLevel

    public init(size: CGSize, strokes: [RenderStroke] = [], pointer: CGPoint? = nil, isPenDown: Bool = false,
                isListening: Bool = false, voiceLevel: Float = 0, appearedAt: Double = 0, exit: OverlayExit? = nil,
                exitAt: Double? = nil, notchPoint: CGPoint? = nil, effects: EffectLevel = .full) {
        self.size = size
        self.strokes = strokes
        self.pointer = pointer
        self.isPenDown = isPenDown
        self.isListening = isListening
        self.voiceLevel = voiceLevel
        self.appearedAt = appearedAt
        self.exit = exit
        self.exitAt = exitAt
        self.notchPoint = notchPoint
        self.effects = effects
    }
}

/// How long the exit animation runs; the overlay closes its window after this.
public enum LassoTiming {
    public static let exitDuration: Double = 0.55
    public static let introDuration: Double = 0.35
}
