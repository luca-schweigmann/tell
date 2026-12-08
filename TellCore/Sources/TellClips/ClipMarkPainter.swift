import CoreGraphics
import CoreText
import Foundation

/// Zeigestift im Video: dieselben Schichten wie das App-Shot-Einbrennen (weicher Vermilion-Schein, weißer Rand, Vermilion-Kern),
/// AppKit-frei für TellCore. Ziel-Koordinaten: Ursprung unten links (CGContext), Markierungen normiert oben links.
public enum ClipMarkPainter {
    static let vermilion = CGColor(srgbRed: 0.98, green: 0.31, blue: 0.16, alpha: 0.98)
    static let whiteHalo = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.92)
    static let softGlow = CGColor(srgbRed: 0.98, green: 0.31, blue: 0.16, alpha: 0.22)

    /// Zeichnet alle Markierungen in einen Kontext der Größe `size` (Pixel). `pointScale` = Pixel pro Bildschirmpunkt,
    /// damit Strichstärken im Video so wirken wie live auf dem Bildschirm.
    public static func paint(_ marks: [ClipMark], in ctx: CGContext, size: CGSize, pointScale: CGFloat) {
        guard !marks.isEmpty else { return }
        let s = max(1, pointScale)
        func map(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * size.width, y: size.height - p.y * size.height) }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        for mark in marks {
            switch mark {
            case .stroke(let pts):
                guard pts.count >= 2 else { continue }
                let mapped = pts.map(map)
                let path = CGMutablePath()
                path.move(to: mapped[0])
                for i in 1..<mapped.count {
                    let prev = mapped[i - 1], cur = mapped[i]
                    path.addQuadCurve(to: CGPoint(x: (prev.x + cur.x) / 2, y: (prev.y + cur.y) / 2), control: prev)
                }
                if let last = mapped.last { path.addLine(to: last) }
                layers(path, ctx, s)
            case .rect(let r):
                let a = map(CGPoint(x: r.minX, y: r.minY)), b = map(CGPoint(x: r.maxX, y: r.maxY))
                let box = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
                let radius = max(0, min(6 * s, min(box.width, box.height) / 2))
                layers(CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil), ctx, s)
            case .arrow(let start, let end):
                arrow(map(start), map(end), ctx, s)
            case .pin(let number, let p):
                pin(number, map(p), ctx, s)
            }
        }
    }

    private static func layers(_ path: CGPath, _ ctx: CGContext, _ s: CGFloat) {
        for (color, width) in [(softGlow, 11.0), (whiteHalo, 6.2), (vermilion, 4.0)] {
            ctx.addPath(path)
            ctx.setStrokeColor(color)
            ctx.setLineWidth(CGFloat(width) * s)
            ctx.strokePath()
        }
    }

    private static func arrow(_ start: CGPoint, _ end: CGPoint, _ ctx: CGContext, _ s: CGFloat) {
        let length = hypot(end.x - start.x, end.y - start.y)
        guard length > 0.5 else { return }
        let ux = (end.x - start.x) / length, uy = (end.y - start.y) / length
        let headLength = min(20 * s, length * 0.7)
        let half = 9 * s * headLength / (20 * s)
        let base = CGPoint(x: end.x - ux * headLength, y: end.y - uy * headLength)
        let head = CGMutablePath()
        head.move(to: end)
        head.addLine(to: CGPoint(x: base.x - uy * half, y: base.y + ux * half))
        head.addLine(to: CGPoint(x: base.x + uy * half, y: base.y - ux * half))
        head.closeSubpath()
        let shaft = CGMutablePath()
        shaft.move(to: start)
        shaft.addLine(to: CGPoint(x: base.x + ux * headLength * 0.25, y: base.y + uy * headLength * 0.25))
        for (color, shaftWidth, rim) in [(softGlow, 11.0, 7.0), (whiteHalo, 6.2, 2.6)] {
            ctx.setStrokeColor(color)
            ctx.addPath(shaft); ctx.setLineWidth(CGFloat(shaftWidth) * s); ctx.strokePath()
            ctx.addPath(head); ctx.setLineWidth(CGFloat(rim) * s); ctx.strokePath()
        }
        ctx.setStrokeColor(vermilion)
        ctx.addPath(shaft); ctx.setLineWidth(4 * s); ctx.strokePath()
        ctx.addPath(head); ctx.setFillColor(vermilion); ctx.fillPath()
    }

    private static func pin(_ number: Int, _ c: CGPoint, _ ctx: CGContext, _ s: CGFloat) {
        let r = 13.5 * s, halo = 19 * s
        ctx.setFillColor(softGlow)
        ctx.fillEllipse(in: CGRect(x: c.x - halo, y: c.y - halo, width: halo * 2, height: halo * 2))
        ctx.setFillColor(vermilion)
        ctx.fillEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
        ctx.setStrokeColor(whiteHalo)
        ctx.setLineWidth(2.4 * s)
        ctx.strokeEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, 13.5 * s, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, 13.5 * s, nil)
        let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)]
        guard let text = CFAttributedStringCreate(nil, "\(number)" as CFString, attrs as CFDictionary) else { return }
        let line = CTLineCreateWithAttributedString(text)
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        ctx.textPosition = CGPoint(x: c.x - bounds.width / 2 - bounds.minX, y: c.y - bounds.height / 2 - bounds.minY)
        CTLineDraw(line, ctx)
    }
}
