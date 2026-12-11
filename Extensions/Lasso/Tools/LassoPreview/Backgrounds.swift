import AppKit
import CoreGraphics
import CoreText

/// Synthetic screens to draw on: a bright marketing website (what most marks
/// will land on) and a dark app. Drawn at the display's scale, y down.
struct Background {
    var image: CGImage
    var size: CGSize
    var scale: CGFloat
    /// Things worth circling, display-local points.
    var targets: [String: CGRect]
}

/// A y-down drawing surface in points.
final class Canvas {
    let ctx: CGContext
    let size: CGSize
    let scale: CGFloat
    let space: CGColorSpace

    init(size: CGSize, scale: CGFloat, space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!) {
        self.size = size
        self.scale = scale
        self.space = space
        let w = Int(size.width * scale), h = Int(size.height * scale)
        ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: scale, y: -scale)
        ctx.setShouldSmoothFonts(false)
    }

    func image() -> CGImage { ctx.makeImage()! }

    func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    func fill(_ rect: CGRect, _ hex: UInt32, radius: CGFloat = 0, alpha: CGFloat = 1) {
        ctx.setFillColor(color(hex, alpha))
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.fillPath()
    }

    func stroke(_ rect: CGRect, _ hex: UInt32, width: CGFloat = 1, radius: CGFloat = 0) {
        ctx.setStrokeColor(color(hex))
        ctx.setLineWidth(width)
        ctx.addPath(CGPath(roundedRect: rect.insetBy(dx: width / 2, dy: width / 2), cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.strokePath()
    }

    func shadow(_ rect: CGRect, radius: CGFloat, blur: CGFloat, alpha: CGFloat, offset: CGFloat = 4) {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -offset * scale), blur: blur * scale, color: color(0x000000, alpha))
        fill(rect, 0xFFFFFF, radius: radius)
        ctx.restoreGState()
    }

    func gradient(_ rect: CGRect, _ a: UInt32, _ b: UInt32, radius: CGFloat = 0, diagonal: Bool = true) {
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.clip()
        let g = CGGradient(colorsSpace: space, colors: [color(a), color(b)] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(g, start: rect.origin, end: diagonal ? CGPoint(x: rect.maxX, y: rect.maxY) : CGPoint(x: rect.minX, y: rect.maxY), options: [])
        ctx.restoreGState()
    }

    func circle(_ center: CGPoint, _ r: CGFloat, _ hex: UInt32, alpha: CGFloat = 1) {
        ctx.setFillColor(color(hex, alpha))
        ctx.fillEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r))
    }

    func line(_ a: CGPoint, _ b: CGPoint, _ hex: UInt32, width: CGFloat = 1) {
        ctx.setStrokeColor(color(hex))
        ctx.setLineWidth(width)
        ctx.move(to: a)
        ctx.addLine(to: b)
        ctx.strokePath()
    }

    private func line(_ s: String, size: CGFloat, weight: NSFont.Weight, hex: UInt32, kern: CGFloat) -> CTLine {
        let font = NSFont.systemFont(ofSize: size, weight: weight)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(cgColor: color(hex))!, .kern: kern]
        return CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
    }

    func measure(_ s: String, size: CGFloat, weight: NSFont.Weight = .regular, kern: CGFloat = 0) -> CGSize {
        let l = line(s, size: size, weight: weight, hex: 0, kern: kern)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let w = CTLineGetTypographicBounds(l, &ascent, &descent, &leading)
        return CGSize(width: w, height: ascent + descent)
    }

    /// Draws text with its top-left at `origin`; returns its bounds.
    @discardableResult
    func text(_ s: String, at origin: CGPoint, size: CGFloat, weight: NSFont.Weight = .regular, hex: UInt32 = 0x111111,
              kern: CGFloat = 0) -> CGRect {
        let l = line(s, size: size, weight: weight, hex: hex, kern: kern)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let w = CTLineGetTypographicBounds(l, &ascent, &descent, &leading)
        ctx.saveGState()
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: origin.x, y: origin.y + ascent)
        CTLineDraw(l, ctx)
        ctx.restoreGState()
        return CGRect(x: origin.x, y: origin.y, width: w, height: ascent + descent)
    }

    @discardableResult
    func textCentered(_ s: String, centerX: CGFloat, top: CGFloat, size: CGFloat, weight: NSFont.Weight = .regular,
                      hex: UInt32 = 0x111111, kern: CGFloat = 0) -> CGRect {
        let m = measure(s, size: size, weight: weight, kern: kern)
        return text(s, at: CGPoint(x: centerX - m.width / 2, y: top), size: size, weight: weight, hex: hex, kern: kern)
    }
}

enum Backgrounds {
    /// A bright SaaS landing page: nav, hero, buttons, cards.
    static func website(size: CGSize, scale: CGFloat) -> Background {
        let c = Canvas(size: size, scale: scale)
        var targets: [String: CGRect] = [:]
        let W = size.width
        let k = min(max(size.height / 982, 1), 1.45)
        c.fill(CGRect(origin: .zero, size: size), 0xFFFFFF)
        let cw = min(W - 120, 1240 * k)
        let left = (W - cw) / 2
        let cx = W / 2

        // Nav bar
        c.fill(CGRect(x: 0, y: 0, width: W, height: 68 * k), 0xFFFFFF)
        c.line(CGPoint(x: 0, y: 68 * k), CGPoint(x: W, y: 68 * k), 0xECECEF)
        c.gradient(CGRect(x: left, y: 20 * k, width: 28 * k, height: 28 * k), 0x6366F1, 0x22D3EE, radius: 8 * k)
        c.text("Northwind", at: CGPoint(x: left + 38 * k, y: 21 * k), size: 20 * k, weight: .bold, hex: 0x0B0B0F)
        var x = left + 210 * k
        for item in ["Product", "Solutions", "Pricing", "Customers", "Docs"] {
            let r = c.text(item, at: CGPoint(x: x, y: 24 * k), size: 15 * k, weight: .medium, hex: 0x4B5563)
            x = r.maxX + 30 * k
        }
        let getStarted = CGRect(x: left + cw - 128 * k, y: 15 * k, width: 128 * k, height: 38 * k)
        c.fill(getStarted, 0x0B0B0F, radius: 19 * k)
        c.textCentered("Get started", centerX: getStarted.midX, top: getStarted.minY + 9.5 * k, size: 15 * k, weight: .semibold, hex: 0xFFFFFF)
        c.text("Sign in", at: CGPoint(x: getStarted.minX - 78 * k, y: 24 * k), size: 15 * k, weight: .medium, hex: 0x111827)
        targets["nav"] = getStarted

        // Announcement pill
        let pillText = "New  ·  Northwind 3.0 is here: real-time sync"
        let pm = c.measure(pillText, size: 14 * k, weight: .medium)
        let pill = CGRect(x: cx - pm.width / 2 - 16 * k, y: 108 * k, width: pm.width + 32 * k, height: 32 * k)
        c.fill(pill, 0xF3F0FF, radius: 16 * k)
        c.stroke(pill, 0xE0D9FF, width: 1, radius: 16 * k)
        c.textCentered(pillText, centerX: cx, top: pill.minY + 7 * k, size: 14 * k, weight: .medium, hex: 0x5B21B6)

        // Hero
        let heading = c.textCentered("Ship your best work, faster.", centerX: cx, top: 162 * k, size: 66 * k, weight: .bold,
                                     hex: 0x0B0B0F, kern: -1.6 * k)
        targets["heading"] = heading
        c.textCentered("Plan, build and launch in one place. Northwind keeps your team in sync,",
                       centerX: cx, top: 262 * k, size: 21 * k, hex: 0x6B7280)
        c.textCentered("from the first sketch to the final release.", centerX: cx, top: 292 * k, size: 21 * k, hex: 0x6B7280)

        let primary = CGRect(x: cx - 216 * k, y: 352 * k, width: 208 * k, height: 54 * k)
        c.ctx.saveGState()
        c.ctx.setShadow(offset: CGSize(width: 0, height: -6 * scale), blur: 16 * scale, color: c.color(0x2563EB, 0.35))
        c.fill(primary, 0x2563EB, radius: 27 * k)
        c.ctx.restoreGState()
        c.textCentered("Start free trial", centerX: primary.midX, top: primary.minY + 15 * k, size: 18 * k, weight: .semibold, hex: 0xFFFFFF)
        targets["primary"] = primary
        let secondary = CGRect(x: cx + 8 * k, y: 352 * k, width: 208 * k, height: 54 * k)
        c.fill(secondary, 0xFFFFFF, radius: 27 * k)
        c.stroke(secondary, 0xD1D5DB, width: 1.5, radius: 27 * k)
        c.textCentered("Book a demo", centerX: secondary.midX, top: secondary.minY + 15 * k, size: 18 * k, weight: .semibold, hex: 0x111827)
        targets["secondary"] = secondary

        // Cards
        let gap = 24 * k
        let cardW = (cw - 2 * gap) / 3
        let cardTop = 470 * k
        let cardH = min(size.height - cardTop - 40 * k, 400 * k)
        let cards: [(String, String, [String], UInt32, UInt32)] = [
            ("Roadmaps", "Plan the quarter", ["Drag work into lanes and see the", "whole quarter at a glance."], 0xFDE68A, 0xFB7185),
            ("Insights", "Know what moves", ["Live dashboards for every team,", "no spreadsheets required."], 0x99F6E4, 0x6366F1),
            ("Automations", "Let it run itself", ["Hand off busywork to rules that", "trigger on any change."], 0xC4B5FD, 0x38BDF8)
        ]
        for (i, card) in cards.enumerated() {
            let r = CGRect(x: left + CGFloat(i) * (cardW + gap), y: cardTop, width: cardW, height: cardH)
            c.shadow(r, radius: 18 * k, blur: 24, alpha: 0.08, offset: 6)
            c.fill(r, 0xFFFFFF, radius: 18 * k)
            c.stroke(r, 0xECECEF, width: 1, radius: 18 * k)
            let img = CGRect(x: r.minX + 14 * k, y: r.minY + 14 * k, width: r.width - 28 * k, height: cardH * 0.48)
            c.gradient(img, card.3, card.4, radius: 12 * k)
            // A few shapes in the "screenshot" so refraction has something to bend.
            for j in 0..<4 {
                let bar = CGRect(x: img.minX + 22 * k, y: img.minY + 24 * k + CGFloat(j) * 26 * k,
                                 width: (img.width - 44 * k) * [0.8, 0.55, 0.7, 0.4][j], height: 12 * k)
                c.fill(bar, 0xFFFFFF, radius: 6 * k, alpha: 0.55)
            }
            c.circle(CGPoint(x: img.maxX - 46 * k, y: img.maxY - 46 * k), 24 * k, 0xFFFFFF, alpha: 0.5)
            let tag = c.text(card.0.uppercased(), at: CGPoint(x: r.minX + 22 * k, y: img.maxY + 20 * k), size: 12 * k,
                             weight: .bold, hex: 0x6366F1, kern: 1.2)
            let title = c.text(card.1, at: CGPoint(x: r.minX + 22 * k, y: tag.maxY + 10 * k), size: 23 * k, weight: .bold, hex: 0x0B0B0F)
            var y = title.maxY + 10 * k
            var last = title
            for l in card.2 {
                last = c.text(l, at: CGPoint(x: r.minX + 22 * k, y: y), size: 16 * k, hex: 0x6B7280)
                y = last.maxY + 6 * k
            }
            let link = c.text("Learn more  →", at: CGPoint(x: r.minX + 22 * k, y: y + 10 * k), size: 15 * k, weight: .semibold, hex: 0x2563EB)
            targets["card\(i + 1)"] = r
            targets["card\(i + 1).image"] = img
            targets["card\(i + 1).text"] = CGRect(x: title.minX, y: title.minY, width: max(title.width, last.width), height: last.maxY - title.minY)
            targets["card\(i + 1).link"] = link
        }
        return Background(image: c.image(), size: size, scale: scale, targets: targets)
    }

    /// A dark mail-style app: sidebar, list, reading pane with a chart.
    static func darkApp(size: CGSize, scale: CGFloat) -> Background {
        let c = Canvas(size: size, scale: scale)
        var targets: [String: CGRect] = [:]
        let W = size.width, H = size.height
        c.fill(CGRect(origin: .zero, size: size), 0x161618)

        // Menu bar
        c.fill(CGRect(x: 0, y: 0, width: W, height: 32), 0x0E0E10)
        c.text("", at: CGPoint(x: 18, y: 7), size: 15, weight: .medium, hex: 0xEDEDED)
        var mx: CGFloat = 46
        for item in ["Mail", "File", "Edit", "View", "Mailbox", "Message", "Window", "Help"] {
            let r = c.text(item, at: CGPoint(x: mx, y: 8), size: 13.5, weight: item == "Mail" ? .bold : .regular, hex: 0xE5E5E7)
            mx = r.maxX + 20
        }
        c.text("Wed 10 Dec  21:46", at: CGPoint(x: W - 150, y: 8), size: 13.5, hex: 0xE5E5E7)

        // Sidebar
        let side = CGRect(x: 0, y: 32, width: 232, height: H - 32)
        c.fill(side, 0x222225)
        for (i, dot) in [0xFF5F57, 0xFEBC2E, 0x28C840].enumerated() {
            c.circle(CGPoint(x: 22 + CGFloat(i) * 20, y: 54), 6, UInt32(dot))
        }
        c.text("Favourites", at: CGPoint(x: 18, y: 86), size: 11.5, weight: .semibold, hex: 0x8E8E93)
        let items = [("Inbox", "128"), ("Today", "9"), ("Flagged", ""), ("Drafts", "3"), ("Sent", ""), ("Archive", "")]
        for (i, item) in items.enumerated() {
            let y = 110 + CGFloat(i) * 32
            if i == 0 { c.fill(CGRect(x: 10, y: y - 6, width: 212, height: 30), 0x3A3A3F, radius: 7) }
            c.circle(CGPoint(x: 30, y: y + 9), 7, i == 0 ? 0x0A84FF : 0x636366)
            c.text(item.0, at: CGPoint(x: 46, y: y), size: 14, weight: .medium, hex: 0xEDEDED)
            if !item.1.isEmpty { c.text(item.1, at: CGPoint(x: 196, y: y + 1), size: 12.5, hex: 0x8E8E93) }
        }
        c.text("Smart Mailboxes", at: CGPoint(x: 18, y: 318), size: 11.5, weight: .semibold, hex: 0x8E8E93)
        for (i, name) in ["Design reviews", "Invoices", "Launch"].enumerated() {
            let y = 342 + CGFloat(i) * 32
            c.circle(CGPoint(x: 30, y: y + 9), 7, [0xBF5AF2, 0x30D158, 0xFF9F0A][i])
            c.text(name, at: CGPoint(x: 46, y: y), size: 14, weight: .medium, hex: 0xEDEDED)
        }

        // Message list
        let list = CGRect(x: 232, y: 32, width: 380, height: H - 32)
        c.fill(list, 0x1C1C1E)
        c.line(CGPoint(x: list.maxX, y: 32), CGPoint(x: list.maxX, y: H), 0x2C2C2E)
        c.fill(CGRect(x: list.minX + 16, y: 48, width: list.width - 32, height: 30), 0x2C2C2E, radius: 8)
        c.text("Search", at: CGPoint(x: list.minX + 40, y: 54), size: 13.5, hex: 0x8E8E93)
        let senders = [("Maya Chen", "Pricing page feedback", "The new tiers read well, but the yearly toggle…", 0x0A84FF),
                       ("Linear", "3 issues assigned to you", "ENG-482 Checkout button misaligned on mobile…", 0x5E5CE6),
                       ("Jonas Weber", "Re: Launch checklist", "I moved the press kit to the shared drive and…", 0x30D158),
                       ("Stripe", "Your weekly summary", "Gross volume up 18% compared with last week…", 0x635BFF),
                       ("Ana Ruiz", "Hero illustration v4", "Attached the last round. Let me know which…", 0xFF9F0A),
                       ("GitHub", "[northwind/web] PR #912", "Fix nav overflow on narrow screens…", 0x8E8E93),
                       ("Sam Patel", "Lunch Thursday?", "There's a new ramen place near the office…", 0xFF375F)]
        for (i, s) in senders.enumerated() {
            let y = 96 + CGFloat(i) * 92
            let row = CGRect(x: list.minX + 8, y: y, width: list.width - 16, height: 84)
            if i == 0 { c.fill(row, 0x0A84FF, radius: 10, alpha: 0.9) }
            let fg: UInt32 = i == 0 ? 0xFFFFFF : 0xEDEDED
            let sub: UInt32 = i == 0 ? 0xDCEBFF : 0x98989D
            c.circle(CGPoint(x: row.minX + 28, y: row.minY + 28), 16, UInt32(s.3))
            c.text(String(s.0.prefix(1)), at: CGPoint(x: row.minX + 23, y: row.minY + 19), size: 15, weight: .bold, hex: 0xFFFFFF)
            c.text(s.0, at: CGPoint(x: row.minX + 56, y: row.minY + 10), size: 14.5, weight: .semibold, hex: fg)
            c.text(["21:30", "20:12", "18:47", "16:03", "14:55", "11:20", "09:02"][i], at: CGPoint(x: row.maxX - 50, y: row.minY + 11), size: 12.5, hex: sub)
            c.text(s.1, at: CGPoint(x: row.minX + 56, y: row.minY + 32), size: 13.5, weight: .medium, hex: fg)
            c.text(s.2, at: CGPoint(x: row.minX + 56, y: row.minY + 53), size: 13, hex: sub)
            targets["row\(i)"] = row
        }

        // Reading pane
        let paneX = list.maxX + 40
        c.text("Pricing page feedback", at: CGPoint(x: paneX, y: 64), size: 28, weight: .bold, hex: 0xF5F5F7)
        let headingR = CGRect(x: paneX, y: 64, width: c.measure("Pricing page feedback", size: 28, weight: .bold).width, height: 34)
        targets["heading"] = headingR
        c.circle(CGPoint(x: paneX + 20, y: 136), 20, 0x0A84FF)
        c.text("M", at: CGPoint(x: paneX + 13, y: 125), size: 18, weight: .bold, hex: 0xFFFFFF)
        c.text("Maya Chen", at: CGPoint(x: paneX + 52, y: 118), size: 15, weight: .semibold, hex: 0xEDEDED)
        c.text("To: Product team  ·  Today at 21:30", at: CGPoint(x: paneX + 52, y: 139), size: 13, hex: 0x98989D)
        let body = ["Hi all,", "",
                    "The new tiers read well, but the yearly toggle is easy to miss and the",
                    "conversion chart below shows people dropping at the plan picker.",
                    "Could we make the Pro card stand out more and move the toggle up?"]
        var y: CGFloat = 186
        for l in body {
            if !l.isEmpty { c.text(l, at: CGPoint(x: paneX, y: y), size: 15.5, hex: 0xD1D1D6) }
            y += 26
        }
        // Chart card
        let chart = CGRect(x: paneX, y: y + 18, width: min(W - paneX - 48, 720), height: 300)
        c.fill(chart, 0x232326, radius: 14)
        c.stroke(chart, 0x323236, width: 1, radius: 14)
        c.text("Checkout funnel, last 30 days", at: CGPoint(x: chart.minX + 22, y: chart.minY + 18), size: 15, weight: .semibold, hex: 0xEDEDED)
        let values: [CGFloat] = [1.0, 0.82, 0.74, 0.38, 0.33, 0.29]
        let labels = ["Visit", "Pricing", "Plans", "Picker", "Pay", "Done"]
        let barArea = CGRect(x: chart.minX + 30, y: chart.minY + 60, width: chart.width - 60, height: chart.height - 100)
        let bw = barArea.width / CGFloat(values.count) * 0.56
        var bars: [CGRect] = []
        for (i, v) in values.enumerated() {
            let bx = barArea.minX + CGFloat(i) * barArea.width / CGFloat(values.count) + (barArea.width / CGFloat(values.count) - bw) / 2
            let bh = barArea.height * v
            let r = CGRect(x: bx, y: barArea.maxY - bh, width: bw, height: bh)
            c.gradient(r, i == 3 ? 0xFF453A : 0x64D2FF, i == 3 ? 0xFF9F0A : 0x5E5CE6, radius: 6, diagonal: false)
            c.textCentered(labels[i], centerX: r.midX, top: barArea.maxY + 10, size: 12.5, hex: 0x98989D)
            bars.append(r)
        }
        targets["chart"] = chart
        targets["bar.drop"] = bars[3].union(bars[4])
        // Buttons
        let reply = CGRect(x: paneX, y: chart.maxY + 26, width: 112, height: 38)
        c.fill(reply, 0x0A84FF, radius: 9)
        c.textCentered("Reply", centerX: reply.midX, top: reply.minY + 9, size: 15, weight: .semibold, hex: 0xFFFFFF)
        let archive = CGRect(x: reply.maxX + 12, y: reply.minY, width: 112, height: 38)
        c.fill(archive, 0x3A3A3C, radius: 9)
        c.textCentered("Archive", centerX: archive.midX, top: archive.minY + 9, size: 15, weight: .semibold, hex: 0xEDEDED)
        targets["primary"] = reply
        targets["secondary"] = archive
        return Background(image: c.image(), size: size, scale: scale, targets: targets)
    }
}
