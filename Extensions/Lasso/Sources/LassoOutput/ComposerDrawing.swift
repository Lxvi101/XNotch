import CoreGraphics
import CoreText
import Foundation
import LassoCore

/// Draws a `ComposerLayout` with Core Graphics. Everything here works in a
/// y-down context whose units are output pixels.
enum ComposerDrawing {
    static func draw(_ layout: ComposerLayout, image: CGImage) -> CGImage? {
        let width = Int(layout.canvas.width), height = Int(layout.canvas.height)
        let space = outputSpace(for: image)
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let canvasHeight = CGFloat(height)

        ctx.setFillColor(ExportStyle.stripFill)
        ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: canvasHeight))

        // The screenshot, drawn before flipping (CGImage draws upright in y-up space).
        ctx.interpolationQuality = .high
        let shot = layout.shotRect
        let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let source = layout.cropPixels == full ? image : (image.cropping(to: layout.cropPixels) ?? image)
        ctx.draw(source, in: CGRect(x: shot.minX, y: canvasHeight - shot.maxY, width: shot.width, height: shot.height))

        ctx.translateBy(x: 0, y: canvasHeight)
        ctx.scaleBy(x: 1, y: -1)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        let u = layout.unit

        ctx.saveGState()
        ctx.clip(to: shot)
        for mark in layout.marks where mark.isClosed { drawFill(mark, in: ctx) }
        for mark in layout.marks { drawStroke(mark, in: ctx, unit: u) }
        for mark in layout.marks {
            if let leader = mark.callout?.leader { drawLeader(leader, in: ctx, unit: u) }
        }
        for mark in layout.marks {
            drawBadge(number: mark.number, at: mark.badgeCenter, radius: layout.badgeRadius, in: ctx, unit: u, shadow: true)
        }
        for mark in layout.marks {
            if let callout = mark.callout { drawCallout(callout, number: mark.number, in: ctx, unit: u) }
        }
        ctx.restoreGState()

        if let header = layout.header { drawHeader(header, height: layout.headerHeight, width: layout.canvas.width, in: ctx, unit: u) }
        if let legendRect = layout.legendRect { drawLegend(layout.legend, rect: legendRect, in: ctx, unit: u) }
        return ctx.makeImage()
    }

    /// The screenshot's own RGB space (sRGB from `ScreenCapture`), so pixels are
    /// copied without conversion; sRGB for anything else.
    private static func outputSpace(for image: CGImage) -> CGColorSpace {
        if let space = image.colorSpace, space.model == .rgb, space.supportsOutput { return space }
        return CGColorSpace(name: CGColorSpace.sRGB)!
    }

    // MARK: Strokes

    private static func path(for mark: ComposerLayout.Mark) -> CGPath {
        let path = CGMutablePath()
        guard let first = mark.path.first else { return path }
        path.move(to: first)
        if mark.path.count == 1 {
            // A tap without movement: a dot.
            path.addLine(to: CGPoint(x: first.x + 0.01, y: first.y))
        } else {
            path.addLines(between: mark.path)
            if mark.isClosed { path.closeSubpath() }
        }
        return path
    }

    private static func gradient() -> CGGradient {
        CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                   colors: [ExportStyle.violet, ExportStyle.purple, ExportStyle.pink] as CFArray,
                   locations: [0, 0.5, 1])!
    }

    /// A diagonal violet→pink sweep across `rect`, inside the current clip.
    private static func fillGradient(_ rect: CGRect, in ctx: CGContext) {
        let r = rect.insetBy(dx: -2, dy: -2)
        ctx.drawLinearGradient(gradient(), start: CGPoint(x: r.minX, y: r.minY), end: CGPoint(x: r.maxX, y: r.maxY),
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    private static func drawFill(_ mark: ComposerLayout.Mark, in ctx: CGContext) {
        guard mark.path.count > 2 else { return }
        ctx.saveGState()
        ctx.addPath(path(for: mark))
        ctx.clip()
        ctx.setAlpha(0.09)
        fillGradient(mark.box, in: ctx)
        ctx.restoreGState()
    }

    /// Glow, a soft dark shadow (for white pages), the gradient band, a white core.
    private static func drawStroke(_ mark: ComposerLayout.Mark, in ctx: CGContext, unit u: CGFloat) {
        let stroke = path(for: mark)
        let band = ExportStyle.bandWidth * u

        // Soft outer glow, two passes: wide haze and a tighter bloom.
        ctx.saveGState()
        ctx.setStrokeColor(ExportStyle.purple)
        ctx.setLineWidth(band)
        ctx.setShadow(offset: .zero, blur: 16 * u, color: ExportStyle.purple.copy(alpha: 0.75))
        ctx.addPath(stroke)
        ctx.strokePath()
        ctx.setShadow(offset: .zero, blur: 5 * u, color: ExportStyle.violet.copy(alpha: 0.6))
        ctx.addPath(stroke)
        ctx.strokePath()
        ctx.restoreGState()

        // Faint dark shadow: separates the band from light backgrounds.
        ctx.saveGState()
        ctx.setStrokeColor(ExportStyle.violet)
        ctx.setLineWidth(band)
        ctx.setShadow(offset: CGSize(width: 0, height: -0.8 * u), blur: 2.5 * u, color: CGColor(gray: 0, alpha: 0.45))
        ctx.addPath(stroke)
        ctx.strokePath()
        ctx.restoreGState()

        // The gradient band.
        ctx.saveGState()
        ctx.addPath(stroke)
        ctx.setLineWidth(band)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        fillGradient(mark.box, in: ctx)
        ctx.restoreGState()

        // White core.
        ctx.saveGState()
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.92))
        ctx.setLineWidth(ExportStyle.coreWidth * u)
        ctx.addPath(stroke)
        ctx.strokePath()
        ctx.restoreGState()
    }

    // MARK: Badges, leaders, callouts

    static func drawBadge(number: Int, at center: CGPoint, radius r: CGFloat, in ctx: CGContext, unit u: CGFloat, shadow: Bool) {
        let ring = ExportStyle.badgeRing * u * (r / (ExportStyle.badgeRadius * u))
        let outer = CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)
        ctx.saveGState()
        if shadow { ctx.setShadow(offset: CGSize(width: 0, height: -1.5 * u), blur: 5 * u, color: CGColor(gray: 0, alpha: 0.45)) }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fillEllipse(in: outer)
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addEllipse(in: outer.insetBy(dx: ring, dy: ring))
        ctx.clip()
        fillGradient(outer, in: ctx)
        ctx.restoreGState()

        let text = "\(number)"
        let size = (text.count > 1 ? 0.92 : 1.05) * r
        drawCentered(text, font: ExportStyle.numberFont(size: size), color: CGColor(gray: 1, alpha: 1), at: center, in: ctx)
    }

    /// A single line centred on `center` (cap height centred vertically).
    private static func drawCentered(_ text: String, font: CTFont, color: CGColor, at center: CGPoint, in ctx: CGContext) {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        ctx.saveGState()
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: center.x - bounds.midX, y: center.y + bounds.midY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private static func drawLeader(_ leader: CalloutPlacer.Leader, in ctx: CGContext, unit u: CGFloat) {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -0.5 * u), blur: 2 * u, color: CGColor(gray: 0, alpha: 0.55))
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.95))
        ctx.setLineWidth(1.6 * u)
        ctx.move(to: leader.from)
        ctx.addLine(to: leader.to)
        ctx.strokePath()
        if leader.onStroke {
            let r = 2.8 * u
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: leader.from.x - r, y: leader.from.y - r, width: 2 * r, height: 2 * r))
        }
        ctx.restoreGState()
    }

    private static func drawCallout(_ callout: ComposerLayout.Callout, number: Int, in ctx: CGContext, unit u: CGFloat) {
        let rect = callout.rect
        let corner = ExportStyle.calloutCorner * u
        let card = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -3 * u), blur: 12 * u, color: CGColor(gray: 0, alpha: 0.4))
        ctx.setFillColor(ExportStyle.cardFill)
        ctx.addPath(card)
        ctx.fillPath()
        ctx.restoreGState()

        // Hairline edge so the card stands off dark UIs.
        ctx.saveGState()
        let inset = rect.insetBy(dx: 0.5 * u, dy: 0.5 * u)
        ctx.addPath(CGPath(roundedRect: inset, cornerWidth: corner - 0.5 * u, cornerHeight: corner - 0.5 * u, transform: nil))
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.16))
        ctx.setLineWidth(1 * u)
        ctx.strokePath()
        ctx.restoreGState()

        let padH = ExportStyle.calloutPadH * u, padV = ExportStyle.calloutPadV * u
        let miniR = ExportStyle.miniBadgeRadius * u
        let lineCenter = rect.minY + padV + max(callout.text.lineHeight, 2 * miniR) / 2
        let textTop = rect.minY + padV + ComposerLayout.textOffset(callout.text, badgeRadius: miniR)
        drawBadge(number: number, at: CGPoint(x: rect.minX + padH + miniR, y: lineCenter), radius: miniR, in: ctx, unit: u, shadow: false)
        callout.text.draw(in: ctx, at: CGPoint(x: rect.minX + padH + 2 * miniR + ExportStyle.miniBadgeGap * u, y: textTop))
    }

    // MARK: Strips

    private static func drawHeader(_ text: TextBlock, height: CGFloat, width: CGFloat, in ctx: CGContext, unit u: CGFloat) {
        let padH = ExportStyle.stripPadH * u, padV = ExportStyle.stripPadV * u
        ctx.saveGState()
        let bar = CGRect(x: padH, y: padV + 1 * u, width: 3 * u, height: max(text.size.height - 2 * u, 3 * u))
        ctx.addPath(CGPath(roundedRect: bar, cornerWidth: 1.5 * u, cornerHeight: 1.5 * u, transform: nil))
        ctx.clip()
        ctx.drawLinearGradient(gradient(), start: CGPoint(x: bar.midX, y: bar.minY), end: CGPoint(x: bar.midX, y: bar.maxY), options: [])
        ctx.restoreGState()
        text.draw(in: ctx, at: CGPoint(x: padH + 3 * u + 11 * u, y: padV))

        ctx.saveGState()
        ctx.setFillColor(CGColor(gray: 1, alpha: 0.08))
        ctx.fill(CGRect(x: 0, y: height - 1 * u, width: width, height: 1 * u))
        ctx.restoreGState()
    }

    private static func drawLegend(_ rows: [ComposerLayout.LegendRow], rect: CGRect, in ctx: CGContext, unit u: CGFloat) {
        ctx.saveGState()
        ctx.setFillColor(CGColor(gray: 1, alpha: 0.08))
        ctx.fill(CGRect(x: 0, y: rect.minY, width: rect.width, height: 1 * u))
        ctx.restoreGState()
        let miniR = ExportStyle.miniBadgeRadius * u * 1.1
        let padH = ExportStyle.stripPadH * u
        for row in rows {
            let center = CGPoint(x: padH + miniR, y: row.origin.y + max(row.text.lineHeight, 2 * miniR) / 2)
            drawBadge(number: row.number, at: center, radius: miniR, in: ctx, unit: u, shadow: false)
            let top = row.origin.y + ComposerLayout.textOffset(row.text, badgeRadius: miniR)
            row.text.draw(in: ctx, at: CGPoint(x: row.origin.x, y: top))
        }
    }
}
