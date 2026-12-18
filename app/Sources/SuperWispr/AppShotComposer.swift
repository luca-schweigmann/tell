import AppKit
import CoreGraphics
import CoreImage
import Darwin
import Foundation

/// Reiner CoreGraphics-/CoreImage-Compositor für App-Shot Pro: Verpixeln, Detail-Lupe, Mehrbild-Vergleich.
/// Globale CG-Koordinaten haben den Ursprung oben links, CGContext/CIImage unten links.
enum AppShotComposer {
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    private static let vermilion = CGColor(srgbRed: 0.98, green: 0.31, blue: 0.16, alpha: 1)
    private static let footerColor = rgb(0x141518)
    private static let canvasColor = rgb(0x111215)
    private static let barColor = rgb(0x1B1D22)
    private static let hairline = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14)

    private static func rgb(_ hex: Int) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    /// Der Farbraum des Fotos bleibt (Retina-Aufnahmen sind oft Display P3), damit unberührte Pixel identisch bleiben.
    private static func colorSpace(for image: CGImage?) -> CGColorSpace {
        if let space = image?.colorSpace, space.model == .rgb, space.supportsOutput { return space }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    private static func makeContext(width: Int, height: Int, space: CGColorSpace) -> CGContext? {
        guard width > 0, height > 0 else { return nil }
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    /// Pixel pro Punkt, getrennt je Achse; nil bei unbrauchbarem Bezugsrahmen.
    private static func scales(_ image: CGImage, _ bounds: CGRect) -> (x: CGFloat, y: CGFloat)? {
        guard bounds.width > 0, bounds.height > 0, bounds.width.isFinite, bounds.height.isFinite,
              bounds.minX.isFinite, bounds.minY.isFinite else { return nil }
        return (CGFloat(image.width) / bounds.width, CGFloat(image.height) / bounds.height)
    }

    /// Globales CG-Rechteck → Pixel mit Ursprung oben links (wie `CGImage.cropping`).
    private static func pixelRect(_ rect: CGRect, _ bounds: CGRect, _ s: (x: CGFloat, y: CGFloat)) -> CGRect {
        let r = rect.standardized
        return CGRect(x: (r.minX - bounds.minX) * s.x, y: (r.minY - bounds.minY) * s.y,
                      width: r.width * s.x, height: r.height * s.y)
    }

    private static func isUsable(_ r: CGRect) -> Bool {
        !r.isNull && !r.isInfinite && [r.origin.x, r.origin.y, r.size.width, r.size.height].allSatisfy(\.isFinite)
    }

    // MARK: - Verpixeln

    /// Verpixelt jedes Rechteck unumkehrbar. Fail-closed: Lässt sich ein Bereich nicht verpixeln, wird er schwarz;
    /// lässt sich nichts zuordnen, wird das ganze Bild schwarz. Nie bleibt ein zu schwärzender Pixel stehen.
    static func applyPixelBlur(to cgImage: CGImage, blurRects: [CGRect], captureBounds: CGRect) -> CGImage {
        guard !blurRects.isEmpty else { return cgImage }
        let w = cgImage.width, h = cgImage.height
        let space = colorSpace(for: cgImage)
        let full = CGRect(x: 0, y: 0, width: w, height: h)
        guard let ctx = makeContext(width: w, height: h, space: space) else { return blackedOut(cgImage) }
        guard let s = scales(cgImage, captureBounds) else { return blackedOut(cgImage) }
        ctx.interpolationQuality = .none
        ctx.draw(cgImage, in: full)

        let scale = max(1, min(s.x, s.y))
        let block = max(14, (18 * scale).rounded())
        let source = CIImage(cgImage: cgImage)

        for rect in blurRects {
            guard isUsable(rect) else { return blackedOut(cgImage) }
            // Nach außen runden: lieber ein Pixel zu viel verdecken
            let px = pixelRect(rect, captureBounds, s).integral.intersection(full)
            guard !px.isNull, px.width >= 1, px.height >= 1 else { continue }
            let target = CGRect(x: px.minX, y: CGFloat(h) - px.maxY, width: px.width, height: px.height)

            // Nur der Ausschnitt geht in den Filter (an den Rändern fortgesetzt: keine transparenten Säume,
            // keine Farben von außerhalb). Die Posterisierung nimmt den Blockfarben zusätzlich die Feinabstufung.
            let filtered = source.cropped(to: target).clampedToExtent()
                .applyingFilter("CIPixellate", parameters: [
                    kCIInputScaleKey: block,
                    kCIInputCenterKey: CIVector(x: target.minX + block / 2, y: target.minY + block / 2),
                ])
                .applyingFilter("CIColorPosterize", parameters: ["inputLevels": 8])
                .cropped(to: target)

            if let patch = ciContext.createCGImage(filtered, from: target, format: .RGBA8, colorSpace: space) {
                ctx.saveGState()
                ctx.clip(to: target)
                ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
                ctx.fill(target)
                ctx.draw(patch, in: target)
                // Dunkle Milchglas-Tönung + Rahmen vollständig innerhalb des Rechtecks
                ctx.setFillColor(CGColor(srgbRed: 0.07, green: 0.08, blue: 0.10, alpha: 0.30))
                ctx.fill(target)
                let outer = max(2, 1.5 * scale)
                ctx.setStrokeColor(CGColor(srgbRed: 0.07, green: 0.08, blue: 0.10, alpha: 0.92))
                ctx.setLineWidth(outer)
                ctx.stroke(target.insetBy(dx: outer / 2, dy: outer / 2))
                if target.width > outer * 4, target.height > outer * 4 {
                    ctx.setStrokeColor(hairline)
                    ctx.setLineWidth(max(1, scale / 2))
                    ctx.stroke(target.insetBy(dx: outer * 1.4, dy: outer * 1.4))
                }
                ctx.restoreGState()
            } else {
                ctx.setFillColor(CGColor(srgbRed: 0.07, green: 0.08, blue: 0.10, alpha: 1))
                ctx.fill(target)
            }
        }
        return ctx.makeImage() ?? blackedOut(cgImage)
    }

    private static func blackedOut(_ image: CGImage) -> CGImage {
        let space = CGColorSpaceCreateDeviceRGB()
        for (w, h) in [(image.width, image.height), (1, 1)] {
            if let ctx = makeContext(width: w, height: h, space: space) {
                ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                if let out = ctx.makeImage() { return out }
            }
        }
        preconditionFailure("Kein Bitmap-Kontext: ungeschwärztes Bild darf nicht weitergegeben werden")
    }

    // MARK: - Detail-Lupe

    static let zoomMinWidth = 900
    static let zoomMinHeight = 650
    static let zoomMaxAreaShare: CGFloat = 0.45
    private static let zoomFactor: CGFloat = 2
    private static let zoomMinFactor: CGFloat = 1.25

    /// Überlappende oder nahe Rechtecke verschmelzen (stabil in Eingabereihenfolge).
    static func mergeRects(_ rects: [CGRect], gap: CGFloat) -> [CGRect] {
        var out = rects
        var changed = true
        while changed {
            changed = false
            outer: for i in out.indices {
                for j in out.indices where j > i {
                    if out[i].insetBy(dx: -gap / 2, dy: -gap / 2).intersects(out[j].insetBy(dx: -gap / 2, dy: -gap / 2)) {
                        out[i] = out[i].union(out[j])
                        out.remove(at: j)
                        changed = true
                        break outer
                    }
                }
            }
        }
        return out
    }

    /// Ausschnitte (Pixel, oben links) für die Lupe; leer, wenn sich keine lohnt.
    static func zoomRegions(imageWidth: Int, imageHeight: Int, focusRects: [CGRect], captureBounds: CGRect) -> [CGRect] {
        guard imageWidth >= zoomMinWidth || imageHeight >= zoomMinHeight,
              captureBounds.width > 0, captureBounds.height > 0 else { return [] }
        let s = (x: CGFloat(imageWidth) / captureBounds.width, y: CGFloat(imageHeight) / captureBounds.height)
        let scale = max(1, min(s.x, s.y))
        let full = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
        let mapped = focusRects.compactMap { rect -> CGRect? in
            guard isUsable(rect) else { return nil }
            // Gerade Striche haben Höhe oder Breite 0: auf 1 pt anheben
            var r = rect.standardized
            if r.width < 1 { r.size.width = 1 }
            if r.height < 1 { r.size.height = 1 }
            guard r.intersects(captureBounds) else { return nil }
            let px = pixelRect(r.intersection(captureBounds), captureBounds, s)
            return px.isNull ? nil : px
        }
        let merged = mergeRects(mapped, gap: 40 * scale)
        let primary = Array(merged.prefix(2))
        let imageArea = full.width * full.height
        // Ein Gekritzel über das ganze Bild braucht keine Lupe
        guard !primary.isEmpty,
              !merged.contains(where: { $0.width * $0.height >= zoomMaxAreaShare * imageArea }),
              primary.reduce(0, { $0 + $1.width * $1.height }) < zoomMaxAreaShare * imageArea else { return [] }
        // Um einen Punkt herum die ganze Zeile zeigen, nicht nur ein paar Buchstaben
        return primary.map { r in
            let dx = max(28 * scale, (280 * scale - r.width) / 2), dy = max(28 * scale, (100 * scale - r.height) / 2)
            return r.insetBy(dx: -dx, dy: -dy).integral.intersection(full)
        }
            .filter { $0.width >= 8 && $0.height >= 8 }
    }

    /// Die markierten Stellen vergrößert nebeneinander, als eigenes Bild. nil, wenn sich keine Vergrößerung lohnt.
    /// Ausgeschnitten wird ausschließlich aus dem fertigen Bild (Markierungen sichtbar, Verpixelung bleibt erhalten).
    static func detailStrip(from annotatedImage: CGImage, focusRects: [CGRect], captureBounds: CGRect) -> CGImage? {
        let w = annotatedImage.width, h = annotatedImage.height
        let regions = zoomRegions(imageWidth: w, imageHeight: h, focusRects: focusRects, captureBounds: captureBounds)
        guard !regions.isEmpty, let s = scales(annotatedImage, captureBounds) else { return nil }

        // Oberflächen-Maße wachsen mit der Retina-Dichte, bleiben aber im Verhältnis zur Bildbreite
        let u = max(1, min(min(s.x, s.y), CGFloat(w) / 450))
        let pad = (14 * u).rounded(), gutter = (12 * u).rounded(), inset = (8 * u).rounded(), header = (32 * u).rounded()
        let slotWidth = (CGFloat(w) - pad * 2 - gutter * CGFloat(regions.count - 1)) / CGFloat(regions.count)
        let maxImageHeight = max(320 * u, CGFloat(h) * 0.6)

        struct Card { var crop: CGImage; var size: CGSize; var factor: CGFloat; var number: Int }
        var cards: [Card] = []
        for (i, region) in regions.enumerated() {
            guard let crop = annotatedImage.cropping(to: region) else { continue }
            let cw = CGFloat(crop.width), ch = CGFloat(crop.height)
            let factor = min(zoomFactor, (slotWidth - inset * 2) / cw, maxImageHeight / ch)
            guard factor >= zoomMinFactor else { continue }   // ohne spürbare Vergrößerung keine Lupe
            cards.append(Card(crop: crop, size: CGSize(width: (cw * factor).rounded(), height: (ch * factor).rounded()),
                              factor: factor, number: i + 1))
        }
        guard !cards.isEmpty else { return nil }

        let cardHeight = header + (cards.map(\.size.height).max() ?? 0) + inset
        let stripHeight = Int(pad * 2 + cardHeight)
        let space = colorSpace(for: annotatedImage)
        guard let strip = makeContext(width: w, height: stripHeight, space: space) else { return nil }
        strip.setFillColor(footerColor)
        strip.fill(CGRect(x: 0, y: 0, width: w, height: stripHeight))
        strip.setFillColor(hairline)
        let line = max(1, (u / 2).rounded())
        strip.fill(CGRect(x: 0, y: CGFloat(stripHeight) - line, width: CGFloat(w), height: line))

        let cardWidths = cards.map { max($0.size.width + inset * 2, min(slotWidth, 190 * u)) }
        let used = cardWidths.reduce(0, +) + gutter * CGFloat(cards.count - 1)
        var x = ((CGFloat(w) - used) / 2).rounded()
        for (card, cardWidth) in zip(cards, cardWidths) {
            let frame = CGRect(x: x, y: pad, width: cardWidth, height: cardHeight)
            fillRounded(strip, frame, radius: 10 * u, color: barColor)
            strokeRounded(strip, frame.insetBy(dx: line / 2, dy: line / 2), radius: 10 * u, color: hairline, width: line)

            var label = "\(factorLabel(card.factor))× Detail"
            if cards.count > 1 { label += " \(card.number)" }
            let font = NSFont.systemFont(ofSize: 11.5 * u, weight: .semibold)
            let textWidth = measure(label, font: font).width
            let pill = CGRect(x: frame.minX + inset, y: frame.maxY - header + 6 * u,
                              width: min(textWidth + 18 * u, cardWidth - inset * 2), height: header - 12 * u)
            fillRounded(strip, pill, radius: pill.height / 2, color: vermilion)
            drawText(strip, label, in: pill, font: font, color: .white, centered: true)

            let imageRect = CGRect(x: (frame.midX - card.size.width / 2).rounded(), y: frame.maxY - header - card.size.height,
                                   width: card.size.width, height: card.size.height)
            strip.interpolationQuality = .high
            strip.draw(card.crop, in: imageRect)
            strip.setStrokeColor(hairline)
            strip.setLineWidth(line)
            strip.stroke(imageRect.insetBy(dx: -line / 2, dy: -line / 2))
            x += cardWidth + gutter
        }
        return strip.makeImage()
    }

    private static func factorLabel(_ f: CGFloat) -> String {
        let rounded = (f * 10).rounded() / 10
        return rounded == rounded.rounded() ? "\(Int(rounded))" : String(format: "%.1f", Double(rounded)).replacingOccurrences(of: ".", with: ",")
    }

    // MARK: - Mehrbild

    static let multiFrameMaxWidth = 3200
    static let multiFramePadding = 20
    static let multiFrameGutter = 16
    static let multiFrameHeader = 52

    /// 2 Bilder nebeneinander in gleicher Höhe, 3–4 Bilder als 2×2-Raster. Andere Anzahlen: nil.
    static func composeMultiFrame(_ frames: [(number: Int, label: String, image: CGImage)]) -> CGImage? {
        guard (2...4).contains(frames.count), frames.allSatisfy({ $0.image.width > 0 && $0.image.height > 0 }) else { return nil }
        let pad = CGFloat(multiFramePadding), gutter = CGFloat(multiFrameGutter), header = CGFloat(multiFrameHeader)
        let space = colorSpace(for: frames[0].image)

        // Kacheln in Koordinaten mit Ursprung oben links
        var tiles: [(card: CGRect, image: CGRect)] = []
        let width: CGFloat, height: CGFloat
        if frames.count == 2 {
            let aspects = frames.map { CGFloat($0.image.width) / CGFloat($0.image.height) }
            // Nie hochskalieren (bleibt scharf), und die Gesamtbreite bleibt gedeckelt
            let naturalHeight = CGFloat(frames.map(\.image.height).min() ?? 1)
            let room = CGFloat(multiFrameMaxWidth) - pad * 2 - gutter
            let imageHeight = max(1, min(naturalHeight, room / aspects.reduce(0, +)).rounded(.down))
            var x = pad
            for aspect in aspects {
                let iw = max(1, (imageHeight * aspect).rounded(.down))
                let card = CGRect(x: x, y: pad, width: iw, height: header + imageHeight)
                tiles.append((card, CGRect(x: x, y: pad + header, width: iw, height: imageHeight)))
                x += iw + gutter
            }
            width = x - gutter + pad
            height = pad * 2 + header + imageHeight
        } else {
            let maxCell = ((CGFloat(multiFrameMaxWidth) - pad * 2 - gutter) / 2).rounded(.down)
            let cellWidth = min(maxCell, CGFloat(frames.map(\.image.width).max() ?? 1))
            let tallest = frames.map { cellWidth * CGFloat($0.image.height) / CGFloat($0.image.width) }.max() ?? cellWidth
            let cellImageHeight = max(1, min(tallest, cellWidth * 1.25).rounded(.down))
            for (i, frame) in frames.enumerated() {
                let x = pad + CGFloat(i % 2) * (cellWidth + gutter)
                let y = pad + CGFloat(i / 2) * (header + cellImageHeight + gutter)
                let fit = min(cellWidth / CGFloat(frame.image.width), cellImageHeight / CGFloat(frame.image.height))
                let iw = (CGFloat(frame.image.width) * fit).rounded(.down), ih = (CGFloat(frame.image.height) * fit).rounded(.down)
                tiles.append((CGRect(x: x, y: y, width: cellWidth, height: header + cellImageHeight),
                              CGRect(x: x + ((cellWidth - iw) / 2).rounded(.down),
                                     y: y + header + ((cellImageHeight - ih) / 2).rounded(.down), width: iw, height: ih)))
            }
            width = pad * 2 + cellWidth * 2 + gutter
            height = pad * 2 + (header + cellImageHeight) * 2 + gutter
        }

        guard let ctx = makeContext(width: Int(width), height: Int(height), space: space) else { return nil }
        ctx.setFillColor(canvasColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.interpolationQuality = .high
        func flip(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: height - r.maxY, width: r.width, height: r.height) }

        for (frame, tile) in zip(frames, tiles) {
            let card = flip(tile.card)
            ctx.setFillColor(rgb(0x0B0C0E))
            ctx.fill(card)
            let bar = CGRect(x: card.minX, y: card.maxY - header, width: card.width, height: header)
            ctx.setFillColor(barColor)
            ctx.fill(bar)
            ctx.draw(frame.image, in: flip(tile.image))
            ctx.setStrokeColor(hairline)
            ctx.setLineWidth(1)
            ctx.stroke(card.insetBy(dx: -0.5, dy: -0.5))

            let dot = CGRect(x: bar.minX + 14, y: bar.midY - 15, width: 30, height: 30)
            ctx.setFillColor(vermilion)
            ctx.fillEllipse(in: dot)
            drawText(ctx, "\(frame.number)", in: dot, font: .systemFont(ofSize: 17, weight: .bold), color: .white, centered: true)
            let title = frame.label
            if !title.isEmpty {
                drawText(ctx, title, in: CGRect(x: dot.maxX + 12, y: bar.minY, width: max(0, bar.maxX - dot.maxX - 24), height: header),
                         font: .systemFont(ofSize: 21, weight: .semibold), color: NSColor(white: 0.95, alpha: 1), centered: false)
            }
        }
        return ctx.makeImage()
    }

    // MARK: - Nummer und Mausring

    /// Schmaler Streifen „Bild 2“ UNTER dem Bild: Viele Agenten sehen keine Dateinamen. Unten, damit Positionen im Bild
    /// unverändert gelten. Kein Fenstertitel, der könnte geschwärzt sein.
    static func numbered(_ image: CGImage, number: Int, scale: CGFloat, suffix: String? = nil) -> CGImage {
        let u = max(1, scale), bar = (26 * u).rounded()
        guard let ctx = makeContext(width: image.width, height: image.height + Int(bar), space: colorSpace(for: image)) else { return image }
        ctx.setFillColor(barColor)
        ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(image.width), height: bar))
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: bar, width: CGFloat(image.width), height: CGFloat(image.height)))
        drawText(ctx, "Bild \(number)" + (suffix.map { ", \($0)" } ?? ""), in: CGRect(x: 10 * u, y: 0, width: CGFloat(image.width) - 20 * u, height: bar),
                 font: .systemFont(ofSize: 14 * u, weight: .semibold), color: .white, centered: false)
        return ctx.makeImage() ?? image
    }

    /// Dezenter Ring an der Mausposition, wenn nichts markiert ist
    static func cursorRing(on image: CGImage, bounds: CGRect, at mouse: CGPoint) -> CGImage {
        guard bounds.contains(mouse), let s = scales(image, bounds),
              let ctx = makeContext(width: image.width, height: image.height, space: colorSpace(for: image)) else { return image }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let u = max(1, min(s.x, s.y))
        let c = CGPoint(x: (mouse.x - bounds.minX) * s.x, y: CGFloat(image.height) - (mouse.y - bounds.minY) * s.y)
        func circle(_ r: CGFloat) -> CGRect { CGRect(x: c.x - r * u, y: c.y - r * u, width: 2 * r * u, height: 2 * r * u) }
        ctx.setFillColor(vermilion.copy(alpha: 0.18) ?? vermilion)
        ctx.fillEllipse(in: circle(18))
        for (color, width) in [(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.9), 4.0), (vermilion, 2.4)] {
            ctx.setStrokeColor(color)
            ctx.setLineWidth(CGFloat(width) * u)
            ctx.strokeEllipse(in: circle(14))
        }
        ctx.setFillColor(vermilion)
        ctx.fillEllipse(in: circle(3.2))
        return ctx.makeImage() ?? image
    }

    // MARK: - Zeichnen & PNG

    private static func fillRounded(_ ctx: CGContext, _ rect: CGRect, radius: CGFloat, color: CGColor) {
        let r = max(0, min(radius, min(rect.width, rect.height) / 2))
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil))
        ctx.setFillColor(color)
        ctx.fillPath()
    }

    private static func strokeRounded(_ ctx: CGContext, _ rect: CGRect, radius: CGFloat, color: CGColor, width: CGFloat) {
        let r = max(0, min(radius, min(rect.width, rect.height) / 2))
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil))
        ctx.setStrokeColor(color)
        ctx.setLineWidth(width)
        ctx.strokePath()
    }

    private static func measure(_ text: String, font: NSFont) -> CGSize {
        (text as NSString).size(withAttributes: [.font: font])
    }

    private static func drawText(_ ctx: CGContext, _ text: String, in rect: CGRect, font: NSFont, color: NSColor, centered: Bool) {
        guard rect.width > 0 else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = centered ? .center : .left
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: style]
        let lineHeight = ceil(measure(text, font: font).height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        (text as NSString).draw(with: CGRect(x: rect.minX, y: rect.midY - lineHeight / 2, width: rect.width, height: lineHeight),
                                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// PNG-Daten; mit `url` zusätzlich atomar als `0600` geschrieben (die Datei ist nie weiter lesbar).
    /// nil, wenn Kodieren oder Schreiben scheitert.
    static func encodePNG(_ image: CGImage, to url: URL?) -> Data? {
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return nil }
        guard let url else { return data }
        return writePrivately(data, to: url) ? data : nil
    }

    static func writePrivately(_ data: Data, to url: URL) -> Bool {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp").path
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return false }
        _ = fchmod(fd, S_IRUSR | S_IWUSR)
        let written = data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
        let closed = close(fd) == 0
        guard written, closed, rename(tmp, url.path) == 0 else {
            unlink(tmp)
            return false
        }
        return true
    }
}
