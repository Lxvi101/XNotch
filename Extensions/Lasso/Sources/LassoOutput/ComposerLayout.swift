import AppKit
import CoreGraphics
import CoreText
import Foundation
import LassoCore

// MARK: - Style

/// The export's look in design points; `ComposerLayout.unit` turns them into
/// output pixels so a mark looks the same size relative to the UI it sits on.
enum ExportStyle {
    /// Longest side of the exported image.
    static let maxSide: CGFloat = 2880
    /// Images up to this size are kept 1:1: resampling a few percent softens text
    /// more than the extra pixels cost.
    static let keepNativeUpTo: CGFloat = 3072
    /// Annotations never get smaller than this many points across the output's
    /// longest side, so they stay readable when a model shrinks the image.
    static let minUnitDivisor: CGFloat = 1600

    static let bandWidth: CGFloat = 4.6
    static let coreWidth: CGFloat = 1.5
    static let badgeRadius: CGFloat = 13
    static let badgeRing: CGFloat = 2

    static let calloutMaxWidth: CGFloat = 340
    static let calloutMaxHeight: CGFloat = 150
    static let calloutPadH: CGFloat = 10
    static let calloutPadV: CGFloat = 8
    static let calloutCorner: CGFloat = 9
    static let miniBadgeRadius: CGFloat = 9.5
    static let miniBadgeGap: CGFloat = 8
    static let noteFontSize: CGFloat = 13.5

    static let stripPadH: CGFloat = 16
    static let stripPadV: CGFloat = 12
    static let headerFontSize: CGFloat = 14.5
    static let legendRowGap: CGFloat = 9

    static let violet = CGColor(srgbRed: 0.49, green: 0.32, blue: 1.00, alpha: 1)
    static let purple = CGColor(srgbRed: 0.74, green: 0.32, blue: 0.98, alpha: 1)
    static let pink = CGColor(srgbRed: 1.00, green: 0.32, blue: 0.64, alpha: 1)
    static let cardFill = CGColor(srgbRed: 0.085, green: 0.08, blue: 0.11, alpha: 0.95)
    static let stripFill = CGColor(srgbRed: 0.075, green: 0.07, blue: 0.095, alpha: 1)
    static let textColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96)

    static func noteFont(_ unit: CGFloat) -> CTFont {
        NSFont.systemFont(ofSize: noteFontSize * unit, weight: .medium) as CTFont
    }

    static func headerFont(_ unit: CGFloat) -> CTFont {
        NSFont.systemFont(ofSize: headerFontSize * unit, weight: .medium) as CTFont
    }

    /// Rounded bold digits for badges.
    static func numberFont(size: CGFloat) -> CTFont {
        let base = NSFont.systemFont(ofSize: size, weight: .bold)
        guard let rounded = base.fontDescriptor.withDesign(.rounded) else { return base as CTFont }
        return (NSFont(descriptor: rounded, size: size) ?? base) as CTFont
    }
}

// MARK: - Text

/// A wrapped paragraph, measured once and drawn later.
struct TextBlock {
    let string: NSAttributedString
    /// The width the text was wrapped to; drawing uses the same width so lines
    /// break exactly as measured.
    let wrapWidth: CGFloat
    let size: CGSize
    /// Height of one line, for centring a badge on the first line.
    let lineHeight: CGFloat

    init(_ text: String, font: CTFont, color: CGColor, maxWidth: CGFloat) {
        var lineHeightMultiple: CGFloat = 1.08
        let style = withUnsafeBytes(of: &lineHeightMultiple) { raw -> CTParagraphStyle in
            var settings = [CTParagraphStyleSetting(spec: .lineHeightMultiple, valueSize: raw.count, value: raw.baseAddress!)]
            return CTParagraphStyleCreate(&settings, settings.count)
        }
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): style
        ]
        string = NSAttributedString(string: text, attributes: attributes)
        wrapWidth = max(1, maxWidth)
        let setter = CTFramesetterCreateWithAttributedString(string)
        let fit = CTFramesetterSuggestFrameSizeWithConstraints(
            setter, CFRange(location: 0, length: 0), nil,
            CGSize(width: wrapWidth, height: .greatestFiniteMagnitude), nil)
        size = CGSize(width: min(ceil(fit.width), wrapWidth), height: ceil(fit.height))
        lineHeight = ceil((CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)) * lineHeightMultiple)
    }

    /// Draws with the top-left at `origin` in a y-down context.
    func draw(in ctx: CGContext, at origin: CGPoint) {
        let height = size.height + 2
        ctx.saveGState()
        ctx.translateBy(x: origin.x, y: origin.y + height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity
        let setter = CTFramesetterCreateWithAttributedString(string)
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: wrapWidth + 1, height: height), transform: nil)
        CTFrameDraw(CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil), ctx)
        ctx.restoreGState()
    }
}

// MARK: - Layout

/// Where everything goes in one exported image, in output pixels, origin
/// top-left, y down. Shared by `render` and `prompt`, so the brief's pixel
/// boxes match the picture exactly.
struct ComposerLayout {
    struct Mark {
        var number: Int
        /// Smoothed stroke in canvas pixels.
        var path: [CGPoint]
        var isClosed: Bool
        /// The stroke's bounds in canvas pixels.
        var box: CGRect
        var badgeCenter: CGPoint
        var note: String
        var callout: Callout?
        var inLegend: Bool
    }

    struct Callout {
        var rect: CGRect
        var text: TextBlock
        var leader: CalloutPlacer.Leader?
    }

    struct LegendRow {
        var number: Int
        var text: TextBlock
        var origin: CGPoint
    }

    var canvas: CGSize
    /// Where the screenshot sits: below the header strip, above the legend.
    var shotRect: CGRect
    /// The part of the display's image that is exported, in its pixels.
    var cropPixels: CGRect
    /// Output pixels per design point.
    var unit: CGFloat
    var header: TextBlock?
    var headerHeight: CGFloat
    var marks: [Mark]
    var legend: [LegendRow]
    var legendRect: CGRect?

    var badgeRadius: CGFloat { ExportStyle.badgeRadius * unit }

    init(capture: LassoCapture, shot: DisplayShot) {
        let imageW = CGFloat(shot.image.width), imageH = CGFloat(shot.image.height)
        let pointsWide = shot.size.width > 0 ? shot.size.width : imageW / max(shot.scale, 1)
        let imageScale = imageW / pointsWide
        let onDisplay = capture.marks.filter { $0.stroke.displayID == shot.displayID }
        let crop = CropPlanner.crop(for: onDisplay, in: shot)
        let cropPixels = CGRect(x: (crop.minX * imageScale).rounded(.down), y: (crop.minY * imageScale).rounded(.down),
                                width: (crop.width * imageScale).rounded(), height: (crop.height * imageScale).rounded())
            .intersection(CGRect(x: 0, y: 0, width: imageW, height: imageH))
        let source = cropPixels.isNull || cropPixels.width < 1 || cropPixels.height < 1
            ? CGRect(x: 0, y: 0, width: imageW, height: imageH) : cropPixels

        let longest = max(source.width, source.height)
        var factor: CGFloat = longest > ExportStyle.keepNativeUpTo ? ExportStyle.maxSide / longest : 1
        self = ComposerLayout(capture: capture, shot: shot, crop: source, imageScale: imageScale, factor: factor)
        // Strips add height; shrink once more if they push the image well past the cap.
        let total = max(canvas.width, canvas.height)
        if factor < 1 || total > ExportStyle.keepNativeUpTo, total > ExportStyle.maxSide * 1.04 {
            factor *= ExportStyle.maxSide / total
            self = ComposerLayout(capture: capture, shot: shot, crop: source, imageScale: imageScale, factor: factor)
        }
    }

    /// `crop` is in image pixels; `imageScale` is image pixels per display point.
    private init(capture: LassoCapture, shot: DisplayShot, crop: CGRect, imageScale: CGFloat, factor: CGFloat) {
        cropPixels = crop
        let outW = max(1, (crop.width * factor).rounded()), outH = max(1, (crop.height * factor).rounded())
        let pixelsPerPoint = imageScale * outW / crop.width
        let cropOrigin = CGPoint(x: crop.minX / imageScale, y: crop.minY / imageScale)
        let u = max(pixelsPerPoint, max(outW, outH) / ExportStyle.minUnitDivisor)
        unit = u

        // Header: the general note.
        let general = Self.clean(capture.generalNote)
        let padH = ExportStyle.stripPadH * u, padV = ExportStyle.stripPadV * u
        let accent = 3 * u + 11 * u
        if general.isEmpty {
            header = nil
            headerHeight = 0
        } else {
            let block = TextBlock(general, font: ExportStyle.headerFont(u), color: ExportStyle.textColor,
                                  maxWidth: min(outW - 2 * padH - accent, 1100 * u))
            header = block
            headerHeight = (block.size.height + 2 * padV).rounded(.up)
        }
        shotRect = CGRect(x: 0, y: headerHeight, width: outW, height: outH)

        // Marks on this display, in number order.
        let shotSizePx = CGSize(width: outW, height: outH)
        let r = ExportStyle.badgeRadius * u
        let origin = shotRect.origin
        marks = capture.marks
            .filter { $0.stroke.displayID == shot.displayID }
            .sorted { $0.number < $1.number }
            .map { mark in
                let raw = mark.stroke.isClosed ? Self.trimmingOvershoot(mark.stroke.points) : mark.stroke.points
                let smoothed = LassoGeometry.smooth(raw, closed: mark.stroke.isClosed)
                let local = (smoothed.isEmpty ? mark.stroke.points : smoothed).map {
                    CGPoint(x: ($0.x - cropOrigin.x) * pixelsPerPoint, y: ($0.y - cropOrigin.y) * pixelsPerPoint)
                }
                let anchor = LassoGeometry.badgeAnchor(for: local, in: shotSizePx, radius: r)
                let path = local.map { CGPoint(x: $0.x + origin.x, y: $0.y + origin.y) }
                let box = LassoGeometry.bounds(of: path)
                return Mark(number: mark.number, path: path, isClosed: mark.stroke.isClosed,
                            box: box.isNull ? CGRect(origin: origin, size: .zero) : box,
                            badgeCenter: CGPoint(x: anchor.x + origin.x, y: anchor.y + origin.y),
                            note: Self.clean(mark.displayText), callout: nil, inLegend: false)
            }

        // Callouts beside their marks; the rest go to the legend.
        let textMax = ExportStyle.calloutMaxWidth * u - 2 * ExportStyle.calloutPadH * u
            - 2 * ExportStyle.miniBadgeRadius * u - ExportStyle.miniBadgeGap * u
        let blocks: [TextBlock?] = marks.map { mark in
            mark.note.isEmpty ? nil : TextBlock(mark.note, font: ExportStyle.noteFont(u), color: ExportStyle.textColor, maxWidth: textMax)
        }
        let inputs: [CalloutPlacer.Input] = zip(marks, blocks).map { mark, block in
            var size: CGSize?
            if let block {
                let card = Self.cardSize(for: block, unit: u)
                if card.height <= ExportStyle.calloutMaxHeight * u { size = card }
            }
            return CalloutPlacer.Input(box: mark.box, badge: mark.badgeCenter, badgeRadius: r, path: mark.path, cardSize: size)
        }
        let area = shotRect.insetBy(dx: 8 * u, dy: 8 * u)
        let needsCards = inputs.contains { $0.cardSize != nil }
        let detail = needsCards ? DetailMap(image: shot.image.cropping(to: crop) ?? shot.image, covering: shotRect, cell: 6 * u) : nil
        let placed = CalloutPlacer.place(inputs, in: area, unit: u, detail: detail)
        for i in marks.indices {
            guard let block = blocks[i] else { continue }
            if let placement = placed[i] {
                marks[i].callout = Callout(rect: placement.rect, text: block, leader: placement.leader)
            } else {
                marks[i].inLegend = true
            }
        }

        // Legend strip under the screenshot.
        let legendMarks = marks.filter(\.inLegend)
        if legendMarks.isEmpty {
            legend = []
            legendRect = nil
            canvas = CGSize(width: outW, height: shotRect.maxY)
        } else {
            let miniR = ExportStyle.miniBadgeRadius * u * 1.1
            let indent = padH + 2 * miniR + ExportStyle.miniBadgeGap * u * 1.3
            let width = min(outW - indent - padH, 1200 * u)
            var y = shotRect.maxY + padV
            var rows: [LegendRow] = []
            for mark in legendMarks {
                let block = TextBlock(mark.note, font: ExportStyle.noteFont(u), color: ExportStyle.textColor, maxWidth: width)
                rows.append(LegendRow(number: mark.number, text: block, origin: CGPoint(x: indent, y: y)))
                y += Self.rowHeight(block, badgeRadius: miniR) + ExportStyle.legendRowGap * u
            }
            y += padV - ExportStyle.legendRowGap * u
            legend = rows
            let rect = CGRect(x: 0, y: shotRect.maxY, width: outW, height: (y - shotRect.maxY).rounded(.up))
            legendRect = rect
            canvas = CGSize(width: outW, height: rect.maxY)
        }
    }

    static func cardSize(for block: TextBlock, unit u: CGFloat) -> CGSize {
        let miniD = 2 * ExportStyle.miniBadgeRadius * u
        let w = ExportStyle.calloutPadH * u * 2 + miniD + ExportStyle.miniBadgeGap * u + block.size.width
        let h = ExportStyle.calloutPadV * u * 2 + rowHeight(block, badgeRadius: miniD / 2)
        return CGSize(width: ceil(w), height: ceil(h))
    }

    /// How far text sits below the top of its row so a taller badge centres on the first line.
    static func textOffset(_ block: TextBlock, badgeRadius r: CGFloat) -> CGFloat {
        max(0, (2 * r - block.lineHeight) / 2)
    }

    /// A badge beside wrapped text: whichever is taller.
    static func rowHeight(_ block: TextBlock, badgeRadius r: CGFloat) -> CGFloat {
        max(textOffset(block, badgeRadius: r) + block.size.height, 2 * r)
    }

    /// A loop drawn by hand usually runs past its start. Closing it as drawn
    /// doubles back into a spike, so it is cut where the pen passes closest to
    /// where it began.
    static func trimmingOvershoot(_ points: [CGPoint]) -> [CGPoint] {
        guard points.count > 12, let start = points.first else { return points }
        var cut = points.count - 1
        var nearest = LassoGeometry.distance(points[cut], start)
        for j in (points.count * 2 / 3)..<points.count {
            let d = LassoGeometry.distance(points[j], start)
            if d < nearest {
                nearest = d
                cut = j
            }
        }
        return Array(points[...cut])
    }

    /// One line, single spaces: transcripts arrive with stray newlines.
    static func clean(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }
}

// MARK: - Callout placement

/// Puts each note card beside its mark: the roomiest side first, over calm
/// parts of the screenshot, close to the mark. Hard rules: inside the
/// screenshot, never on a marked region, a badge or another card. Cards that
/// can't follow them go to the legend (nil).
enum CalloutPlacer {
    struct Input {
        var box: CGRect
        var badge: CGPoint
        var badgeRadius: CGFloat
        /// The smoothed stroke, for routing the leader to its nearest point.
        var path: [CGPoint]
        /// nil: no card for this mark.
        var cardSize: CGSize?
    }

    struct Placement {
        var rect: CGRect
        /// From the mark (badge rim or stroke) to the card's edge; nil when they touch.
        var leader: Leader?
    }

    struct Leader {
        var from: CGPoint
        var to: CGPoint
        /// Starts on the stroke rather than at the badge (drawn with a dot).
        var onStroke: Bool
    }

    enum Side: CaseIterable { case right, left, below, above }

    /// Padding around a mark's bounds that cards keep clear of (stroke width and glow).
    static func markPadding(_ u: CGFloat) -> CGFloat { 7 * u }
    static func badgePadding(_ u: CGFloat) -> CGFloat { 4 * u }
    static func cardGap(_ u: CGFloat) -> CGFloat { 8 * u }

    static func obstacles(for inputs: [Input], unit u: CGFloat) -> (marks: [CGRect], badges: [CGRect]) {
        let marks = inputs.map { $0.box.insetBy(dx: -markPadding(u), dy: -markPadding(u)) }
        let badges = inputs.map { input -> CGRect in
            let r = input.badgeRadius + badgePadding(u)
            return CGRect(x: input.badge.x - r, y: input.badge.y - r, width: 2 * r, height: 2 * r)
        }
        return (marks, badges)
    }

    static func place(_ inputs: [Input], in area: CGRect, unit u: CGFloat, detail: DetailMap? = nil) -> [Placement?] {
        let (markRects, badgeRects) = obstacles(for: inputs, unit: u)
        var result = [Placement?](repeating: nil, count: inputs.count)
        var placed: [CGRect] = []
        var leaders: [(CGPoint, CGPoint)] = []
        let gap = cardGap(u)
        let maxLeader = max(area.width, area.height) * 0.45
        // A sparser copy of each stroke is plenty for scoring thousands of candidates.
        let coarse = inputs.map { LassoGeometry.resample($0.path, spacing: 6 * u) }

        for (i, input) in inputs.enumerated() {
            guard let size = input.cardSize, size.width <= area.width, size.height <= area.height else { continue }
            var best: (score: CGFloat, rect: CGRect)?

            func consider(_ rect: CGRect, base: CGFloat) {
                guard contains(area, rect) else { return }
                if markRects.contains(where: { $0.intersects(rect) }) { return }
                if badgeRects.contains(where: { $0.intersects(rect) }) { return }
                if placed.contains(where: { $0.insetBy(dx: -gap, dy: -gap).intersects(rect) }) { return }
                let link = route(to: rect, badge: input.badge, radius: input.badgeRadius, path: coarse[i])
                var score = base + link.length * 0.5
                if let detail { score += detail.busyness(of: rect) * 400 * u }
                for (j, other) in markRects.enumerated() where j != i && segment(link.from, link.to, crosses: other) {
                    score += 400 * u
                }
                for card in placed where segment(link.from, link.to, crosses: card) { score += 400 * u }
                for line in leaders {
                    if segmentsIntersect(line.0, line.1, link.from, link.to) { score += 150 * u }
                    if segment(line.0, line.1, crosses: rect) { score += 300 * u }
                }
                if score < (best?.score ?? .infinity) { best = (score, rect) }
            }

            // Side candidates: sides the card fits on first, roomiest first.
            let pad = markRects[i]
            let rooms: [(side: Side, room: CGFloat, fits: Bool)] = [
                (.right, area.maxX - pad.maxX, area.maxX - pad.maxX >= size.width + gap),
                (.left, pad.minX - area.minX, pad.minX - area.minX >= size.width + gap),
                (.below, area.maxY - pad.maxY, area.maxY - pad.maxY >= size.height + gap),
                (.above, pad.minY - area.minY, pad.minY - area.minY >= size.height + gap)
            ]
            let ranked = rooms.sorted { a, b in a.fits != b.fits ? a.fits : a.room > b.room }.map(\.side)
            let step = 10 * u
            for (rank, side) in ranked.enumerated() {
                for extra in [0, 14, 36, 70, 120, 190].map({ CGFloat($0) * u }) {
                    let base = CGFloat(rank) * 20 * u + extra * 0.6
                    switch side {
                    case .right, .left:
                        let x = side == .right ? pad.maxX + gap + extra : pad.minX - gap - extra - size.width
                        var y = pad.minY - size.height + 12 * u
                        while y <= pad.maxY - 12 * u {
                            let clamped = min(max(y, area.minY), area.maxY - size.height)
                            consider(CGRect(x: x, y: clamped, width: size.width, height: size.height),
                                     base: base + abs(clamped - pad.minY) * 0.1)
                            y += step
                        }
                    case .below, .above:
                        let y = side == .below ? pad.maxY + gap + extra : pad.minY - gap - extra - size.height
                        var x = pad.minX - size.width + 12 * u
                        while x <= pad.maxX - 12 * u {
                            let clamped = min(max(x, area.minX), area.maxX - size.width)
                            consider(CGRect(x: clamped, y: y, width: size.width, height: size.height),
                                     base: base + abs(clamped - pad.minX) * 0.1)
                            x += step
                        }
                    }
                }
            }

            // Nothing beside the mark: anywhere free, within reach of it.
            if best == nil {
                let gridStep = 16 * u
                var y = area.minY
                while y + size.height <= area.maxY {
                    var x = area.minX
                    while x + size.width <= area.maxX {
                        let rect = CGRect(x: x, y: y, width: size.width, height: size.height)
                        if route(to: rect, badge: input.badge, radius: input.badgeRadius, path: coarse[i]).length <= maxLeader {
                            consider(rect, base: 200 * u)
                        }
                        x += gridStep
                    }
                    y += gridStep
                }
            }

            if let best {
                let link = route(to: best.rect, badge: input.badge, radius: input.badgeRadius, path: input.path)
                let leader = link.length > 5 * u ? Leader(from: link.from, to: link.to, onStroke: link.onStroke) : nil
                result[i] = Placement(rect: best.rect, leader: leader)
                placed.append(best.rect)
                leaders.append((link.from, link.to))
            }
        }
        return result
    }

    /// The shortest way from the mark to the card: from the badge's rim or from
    /// the nearest point of the stroke, whichever is closer. So a card on the far
    /// side of a loop connects to the loop, not across it to the badge.
    static func route(to rect: CGRect, badge: CGPoint, radius: CGFloat, path: [CGPoint])
        -> (from: CGPoint, to: CGPoint, length: CGFloat, onStroke: Bool) {
        let badgeTarget = nearestPoint(on: rect, to: badge)
        let badgeDistance = LassoGeometry.distance(badge, badgeTarget)
        var best = (from: badge, to: badgeTarget, length: max(0, badgeDistance - radius), onStroke: false)
        if badgeDistance > 0 {
            best.from = CGPoint(x: badge.x + (badgeTarget.x - badge.x) / badgeDistance * radius,
                                y: badge.y + (badgeTarget.y - badge.y) / badgeDistance * radius)
        }
        for p in path {
            let q = nearestPoint(on: rect, to: p)
            let d = LassoGeometry.distance(p, q)
            if d < best.length { best = (p, q, d, true) }
        }
        return best
    }

    static func nearestPoint(on rect: CGRect, to p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(p.x, rect.minX), rect.maxX), y: min(max(p.y, rect.minY), rect.maxY))
    }

    /// `outer` contains `inner`, forgiving float rounding.
    static func contains(_ outer: CGRect, _ inner: CGRect) -> Bool {
        inner.minX >= outer.minX - 0.01 && inner.minY >= outer.minY - 0.01
            && inner.maxX <= outer.maxX + 0.01 && inner.maxY <= outer.maxY + 0.01
    }

    static func segment(_ a: CGPoint, _ b: CGPoint, crosses rect: CGRect) -> Bool {
        let r = rect.insetBy(dx: 1, dy: 1)
        guard r.width > 0, r.height > 0 else { return false }
        if r.contains(a) || r.contains(b) { return true }
        let corners = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                       CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
        for k in 0..<4 where segmentsIntersect(a, b, corners[k], corners[(k + 1) % 4]) { return true }
        return false
    }

    static func segmentsIntersect(_ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, _ p4: CGPoint) -> Bool {
        func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }
        let d1 = cross(p3, p4, p1), d2 = cross(p3, p4, p2)
        let d3 = cross(p1, p2, p3), d4 = cross(p1, p2, p4)
        return ((d1 > 0 && d2 < 0) || (d1 < 0 && d2 > 0)) && ((d3 > 0 && d4 < 0) || (d3 < 0 && d4 > 0))
    }
}

// MARK: - Detail map

/// How much is going on in each small cell of the screenshot (edges per area,
/// 0 calm … 1 busy), so cards land on empty margins rather than over text and
/// controls the agent needs to see.
struct DetailMap {
    let rect: CGRect
    let cell: CGFloat
    let cols: Int
    let rows: Int
    /// Summed-area table of cell detail, (cols + 1) × (rows + 1).
    private let table: [Float]

    init?(image: CGImage, covering rect: CGRect, cell: CGFloat) {
        guard rect.width > 0, rect.height > 0, cell > 0 else { return nil }
        let cols = max(1, Int(ceil(rect.width / cell))), rows = max(1, Int(ceil(rect.height / cell)))
        let sub = 3
        let width = cols * sub, height = rows * sub
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = ctx.data else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height)

        var detail = [Float](repeating: 0, count: cols * rows)
        for y in 0..<height {
            let row = pixels + y * width
            let below = y + 1 < height ? pixels + (y + 1) * width : row
            let cy = y / sub
            for x in 0..<width {
                let v = Int(row[x])
                let dx = x + 1 < width ? abs(Int(row[x + 1]) - v) : 0
                let dy = abs(Int(below[x]) - v)
                detail[cy * cols + x / sub] += Float(dx + dy)
            }
        }
        // Mean edge strength per sample; text and icons sit well above 20.
        let samples = Float(sub * sub)
        var table = [Float](repeating: 0, count: (cols + 1) * (rows + 1))
        for r in 0..<rows {
            var rowSum: Float = 0
            for c in 0..<cols {
                rowSum += min(1, detail[r * cols + c] / samples / 20)
                table[(r + 1) * (cols + 1) + c + 1] = table[r * (cols + 1) + c + 1] + rowSum
            }
        }
        self.rect = rect
        self.cell = cell
        self.cols = cols
        self.rows = rows
        self.table = table
    }

    /// Mean detail under `r`, 0…1.
    func busyness(of r: CGRect) -> CGFloat {
        let c0 = max(0, min(cols, Int(floor((r.minX - rect.minX) / cell))))
        let c1 = max(0, min(cols, Int(ceil((r.maxX - rect.minX) / cell))))
        let r0 = max(0, min(rows, Int(floor((r.minY - rect.minY) / cell))))
        let r1 = max(0, min(rows, Int(ceil((r.maxY - rect.minY) / cell))))
        guard c1 > c0, r1 > r0 else { return 0 }
        let w = cols + 1
        let sum = table[r1 * w + c1] - table[r0 * w + c1] - table[r1 * w + c0] + table[r0 * w + c0]
        return CGFloat(sum) / CGFloat((c1 - c0) * (r1 - r0))
    }
}
