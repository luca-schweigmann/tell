import AppKit
import CoreGraphics

/// Reine Datenstruktur für Live-Stift-Markierungen während eines App-Shots (in globalen CoreGraphics-Koordinaten,
/// Ursprung oben links am Hauptbildschirm). 100 % rein & im Selftest prüfbar.
struct AppShotDrawing: Sendable, Equatable {
    struct Stroke: Sendable, Equatable {
        var points: [CGPoint]
    }
    struct Pin: Sendable, Equatable {
        var number: Int
        var point: CGPoint
    }
    enum Mark: Sendable, Equatable {
        case stroke(Stroke)
        case pin(Pin)
        case arrow(start: CGPoint, end: CGPoint)
        case rect(CGRect)
        /// Schwärzung: wird in Bild und Text unkenntlich gemacht, ist nie ein Zeige-Ziel
        case blur(CGRect)
    }

    /// Werkzeug einer Zieh-Geste: ⌥ bzw. Blur-Modus (B) = Blur, ⇧ = Pfeil, ⌃ = Rechteck, sonst Stift.
    enum Tool: Equatable, Sendable {
        case pen, arrow, rect, blur

        static func from(_ flags: NSEvent.ModifierFlags, blurMode: Bool) -> Tool {
            if blurMode || flags.contains(.option) { return .blur }
            if flags.contains(.shift) { return .arrow }
            if flags.contains(.control) { return .rect }
            return .pen
        }

        /// Eine Taste, die kurz vor der Maus losgelassen wird, ändert die Form nicht mehr. Blur bleibt in jedem Fall
        /// Blur: aus einer Schwärzung darf nie still ein Stiftstrich werden.
        func latched(_ next: Tool) -> Tool {
            if self == .blur || next == .blur { return .blur }
            return next == .pen ? self : next
        }
    }

    var marks: [Mark] = []
    /// Redo-Stapel (⇧⌘Z). Jede neue Markierung leert ihn, wie in jeder Mac-App.
    private(set) var undone: [Mark] = []
    var canUndo: Bool { !marks.isEmpty }
    var canRedo: Bool { !undone.isEmpty }
    /// Gleichheit über das sichtbare Ergebnis, der Redo-Stapel zählt nicht
    static func == (a: AppShotDrawing, b: AppShotDrawing) -> Bool { a.marks == b.marks }

    private mutating func push(_ m: Mark) {
        marks.append(m)
        undone.removeAll()
    }
    var isEmpty: Bool { marks.isEmpty }
    var count: Int { marks.count }

    var blurRects: [CGRect] {
        marks.compactMap { if case .blur(let r) = $0 { return r } else { return nil } }
    }
    /// Es gibt etwas in Vermilion einzubrennen (alles außer Blur).
    var hasVisibleMarks: Bool {
        marks.contains { if case .blur = $0 { return false } else { return true } }
    }

    static let pinFocusRadius: CGFloat = 48
    static let arrowFocusRadius: CGFloat = 55

    /// Bereiche für die Auto-Detail-Lupe. Blur-Rechtecke zählen nie.
    var focusRects: [CGRect] {
        func box(_ c: CGPoint, _ r: CGFloat) -> CGRect { CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2) }
        return marks.compactMap { mark in
            switch mark {
            case .stroke(let s): return Self.boundingBox(s.points)
            case .pin(let p): return box(p.point, Self.pinFocusRadius)
            case .arrow(_, let end): return box(end, Self.arrowFocusRadius)
            case .rect(let r): return r
            case .blur: return nil
            }
        }
    }

    /// Klick ohne Ziehen (≤ 6 pt Bewegung) wird automatisch zum nummerierten Pin ①②③.
    static let clickMaxDistance: CGFloat = 6
    /// Ein fast gerade gezogener Blur-Streifen deckt trotzdem eine Textzeile ab.
    static let blurMinSide: CGFloat = 14

    mutating func addStroke(_ points: [CGPoint]) {
        guard let first = points.first else { return }
        if Self.pathLength(points) <= Self.clickMaxDistance {
            let nextNum = marks.reduce(0) { n, m in
                if case .pin(let p) = m { return max(n, p.number) }
                return n
            } + 1
            push(.pin(Pin(number: nextNum, point: first)))
        } else {
            push(.stroke(Stroke(points: points)))
        }
    }

    /// Pfeil, Rechteck oder Blur vom Start- zum Endpunkt; ein bloßer Klick ergibt keine Form.
    static func shape(_ tool: Tool, from start: CGPoint, to end: CGPoint) -> Mark? {
        guard tool != .pen, hypot(end.x - start.x, end.y - start.y) > clickMaxDistance else { return nil }
        var r = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
        switch tool {
        case .pen: return nil
        case .arrow: return .arrow(start: start, end: end)
        case .rect: return .rect(r)
        case .blur:
            if r.width < blurMinSide { r = r.insetBy(dx: -(blurMinSide - r.width) / 2, dy: 0) }
            if r.height < blurMinSide { r = r.insetBy(dx: 0, dy: -(blurMinSide - r.height) / 2) }
            return .blur(r)
        }
    }

    /// Abgeschlossene Geste übernehmen: Stift (Strich oder Pin) bzw. Form. `end` = Mausposition beim Loslassen.
    mutating func addGesture(_ tool: Tool, points: [CGPoint], end: CGPoint) {
        if tool == .pen { addStroke(points); return }
        guard let start = points.first, let mark = Self.shape(tool, from: start, to: end) else { return }
        push(mark)
    }

    /// ⌘Z / Z / ⌫: letzte Markierung (Strich, Pin, Pfeil, Rahmen, Blur) zurück. false = nichts zu tun.
    @discardableResult
    mutating func undo() -> Bool {
        guard let last = marks.popLast() else { return false }
        undone.append(last)
        return true
    }

    /// ⇧⌘Z: zuletzt zurückgenommene Markierung wieder herstellen
    @discardableResult
    mutating func redo() -> Bool {
        guard let m = undone.popLast() else { return false }
        marks.append(m)
        return true
    }

    mutating func clear() {
        marks.removeAll()
        undone.removeAll()
    }

    /// Schlüsselpunkte für Stroke-aware AX-Kontext: Pin-Zentrum, Strich-Mittelpunkt (und Ende falls weit weg),
    /// Pfeilspitze, Rahmen-Mitte. Blur wird nie abgetastet. Maximal 6 deduplizierte Punkte (AX-Sampling unter 20 ms).
    func sampleTargets(maxCount: Int = 6) -> [(tag: String, point: CGPoint)] {
        var out: [(tag: String, point: CGPoint)] = []
        var strokeIndex = 0, arrowIndex = 0, rectIndex = 0
        func add(_ tag: String, _ p: CGPoint) {
            guard out.count < maxCount else { return }
            if out.contains(where: { hypot($0.point.x - p.x, $0.point.y - p.y) < 24 }) { return }
            out.append((tag, p))
        }
        for mark in marks {
            switch mark {
            case .pin(let pin):
                add("Pin \(pin.number)", pin.point)
            case .stroke(let s):
                strokeIndex += 1
                // Schwerpunkt der Bounding-Box trifft eingekreiste Buttons/Karten in der Mitte
                guard let box = Self.boundingBox(s.points) else { continue }
                let center = CGPoint(x: box.midX, y: box.midY)
                add("Markierung \(strokeIndex)", center)
                if let last = s.points.last, hypot(last.x - center.x, last.y - center.y) > 90 {
                    add("Markierung \(strokeIndex) Ende", last)
                }
            case .arrow(_, let end):
                arrowIndex += 1
                add("Pfeil \(arrowIndex)", end)
            case .rect(let r):
                rectIndex += 1
                add("Rahmen \(rectIndex)", CGPoint(x: r.midX, y: r.midY))
            case .blur:
                continue
            }
        }
        return out
    }

    /// Zeige-Ziele aller Bilder zusammen (höchstens `maxCount`). Bei mehreren Bildern mit Bildnummer.
    /// Was in demselben Bild unter einer Schwärzung liegt, wird nie als Ziel gelesen.
    static func markedSampleTargets(_ drawings: [AppShotDrawing], maxCount: Int = 6) -> [(tag: String, point: CGPoint)] {
        var out: [(tag: String, point: CGPoint)] = []
        for (i, drawing) in drawings.enumerated() {
            let hidden = drawing.blurRects
            for t in drawing.sampleTargets(maxCount: maxCount) where !hidden.contains(where: { $0.contains(t.point) }) {
                guard out.count < maxCount else { return out }
                out.append((drawings.count > 1 ? "Bild \(i + 1) · \(t.tag)" : t.tag, t.point))
            }
        }
        return out
    }

    static func boundingBox(_ pts: [CGPoint]) -> CGRect? {
        let xs = pts.map(\.x), ys = pts.map(\.y)
        guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    static func pathLength(_ pts: [CGPoint]) -> CGFloat {
        guard pts.count > 1 else { return 0 }
        var total: CGFloat = 0
        for i in 1..<pts.count {
            total += hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y)
        }
        return total
    }

    /// Sicherheits-Reihenfolge: ZUERST verpixeln (fail-closed, Rohpixel sind danach weg), DANN die Markierungen obenauf.
    /// Ohne brauchbaren Bezugsrahmen wird ein Bild mit Blur komplett schwarz.
    func renderImage(onto cgImage: CGImage, captureBounds: CGRect?) -> CGImage {
        var base = cgImage
        if !blurRects.isEmpty {
            base = AppShotComposer.applyPixelBlur(to: cgImage, blurRects: blurRects, captureBounds: captureBounds ?? .zero)
        }
        return renderMarks(onto: base, captureBounds: captureBounds)
    }

    /// Brennt Striche, Rahmen, Pfeile und nummerierte Pins Retina-scharf ein. Blur ist hier bewusst nicht dabei.
    /// Schlägt es fehl, kommt das Eingangsbild unverändert zurück.
    func renderMarks(onto cgImage: CGImage, captureBounds: CGRect?) -> CGImage {
        guard hasVisibleMarks, let bounds = captureBounds, bounds.width > 0, bounds.height > 0 else { return cgImage }
        let pw = CGFloat(cgImage.width), ph = CGFloat(cgImage.height)
        let sx = pw / bounds.width, sy = ph / bounds.height
        // Farbraum des Fotos behalten (Retina oft Display P3), damit unberührte Pixel gleich bleiben
        let space = cgImage.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: cgImage.width, height: cgImage.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return cgImage }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: pw, height: ph))
        AppShotMarkPainter.paint(marks, in: ctx, scale: max(1, min(sx, sy))) { p in
            CGPoint(x: (p.x - bounds.minX) * sx, y: ph - (p.y - bounds.minY) * sy)
        }
        return ctx.makeImage() ?? cgImage
    }
}

/// Ein Zeichencode für Live-Overlay und Einbrennen (was du siehst, landet im Bild). Ziel-Koordinaten: Ursprung unten links.
/// Kontrastreicher Vermilion-Stift mit weißem Außenrand und weichem Schein, auf hellen und dunklen Oberflächen sichtbar.
enum AppShotMarkPainter {
    private static let whiteHalo = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.92)
    private static let vermilion = CGColor(srgbRed: 0.98, green: 0.31, blue: 0.16, alpha: 0.98)
    private static let softGlow = CGColor(srgbRed: 0.98, green: 0.31, blue: 0.16, alpha: 0.22)

    static let rectCornerRadius: CGFloat = 6
    static let arrowHeadLength: CGFloat = 20
    static let arrowHeadWidth: CGFloat = 18

    /// Zeichnet alle sichtbaren Markierungen (Blur wird übersprungen).
    static func paint(_ marks: [AppShotDrawing.Mark], in ctx: CGContext, scale: CGFloat, map: (CGPoint) -> CGPoint) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        for mark in marks {
            switch mark {
            case .stroke(let s):
                guard s.points.count >= 2 else { continue }
                let mapped = s.points.map(map)
                let path = CGMutablePath()
                path.move(to: mapped[0])
                for i in 1..<mapped.count {
                    let prev = mapped[i - 1], cur = mapped[i]
                    let mid = CGPoint(x: (prev.x + cur.x) / 2, y: (prev.y + cur.y) / 2)
                    path.addQuadCurve(to: mid, control: prev)
                }
                if let last = mapped.last { path.addLine(to: last) }
                strokeLayers(path, in: ctx, scale: scale)
            case .rect(let r):
                let a = map(CGPoint(x: r.minX, y: r.minY)), b = map(CGPoint(x: r.maxX, y: r.maxY))
                let box = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
                let radius = max(0, min(rectCornerRadius * scale, min(box.width, box.height) / 2))
                strokeLayers(CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil), in: ctx, scale: scale)
            case .arrow(let start, let end):
                arrow(from: map(start), to: map(end), in: ctx, scale: scale)
            case .pin(let pin):
                self.pin(pin.number, at: map(pin.point), in: ctx, scale: scale)
            case .blur:
                continue
            }
        }
    }

    private static func strokeLayers(_ path: CGPath, in ctx: CGContext, scale: CGFloat) {
        for (color, width) in [(softGlow, 11.0), (whiteHalo, 6.2), (vermilion, 4.0)] {
            ctx.addPath(path)
            ctx.setStrokeColor(color)
            ctx.setLineWidth(CGFloat(width) * scale)
            ctx.strokePath()
        }
    }

    /// Gerader Schaft bis an die Basis der gefüllten Spitze; die Spitze liegt exakt auf `end`.
    private static func arrow(from start: CGPoint, to end: CGPoint, in ctx: CGContext, scale: CGFloat) {
        let length = hypot(end.x - start.x, end.y - start.y)
        guard length > 0.5 else { return }
        let ux = (end.x - start.x) / length, uy = (end.y - start.y) / length
        let headLength = min(arrowHeadLength * scale, length * 0.7)
        let half = arrowHeadWidth / 2 * scale * headLength / (arrowHeadLength * scale)
        let base = CGPoint(x: end.x - ux * headLength, y: end.y - uy * headLength)
        let head = CGMutablePath()
        head.move(to: end)
        head.addLine(to: CGPoint(x: base.x - uy * half, y: base.y + ux * half))
        head.addLine(to: CGPoint(x: base.x + uy * half, y: base.y - ux * half))
        head.closeSubpath()
        let shaft = CGMutablePath()
        shaft.move(to: start)
        // etwas in die Spitze hinein, damit keine Fuge bleibt
        shaft.addLine(to: CGPoint(x: base.x + ux * headLength * 0.25, y: base.y + uy * headLength * 0.25))
        // Schicht für Schicht über Schaft UND Spitze: so entsteht keine weiße Naht dazwischen
        for (color, shaftWidth, rim) in [(softGlow, 11.0, 7.0), (whiteHalo, 6.2, 2.6)] {
            ctx.setStrokeColor(color)
            ctx.addPath(shaft); ctx.setLineWidth(CGFloat(shaftWidth) * scale); ctx.strokePath()
            ctx.addPath(head); ctx.setLineWidth(CGFloat(rim) * scale); ctx.strokePath()
        }
        ctx.setStrokeColor(vermilion)
        ctx.addPath(shaft); ctx.setLineWidth(4.0 * scale); ctx.strokePath()
        ctx.addPath(head); ctx.setFillColor(vermilion); ctx.fillPath()
    }

    private static func pin(_ number: Int, at c: CGPoint, in ctx: CGContext, scale: CGFloat) {
        let r = 13.5 * scale
        let haloR = 19.0 * scale
        ctx.setFillColor(softGlow)
        ctx.fillEllipse(in: CGRect(x: c.x - haloR, y: c.y - haloR, width: haloR * 2, height: haloR * 2))
        ctx.setFillColor(vermilion)
        ctx.fillEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
        ctx.setStrokeColor(whiteHalo)
        ctx.setLineWidth(2.4 * scale)
        ctx.strokeEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
        // Nummer zentriert in Weiß zeichnen
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let font = NSFont.systemFont(ofSize: 13.5 * scale, weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let label = "\(number)" as NSString
        let sz = label.size(withAttributes: attrs)
        label.draw(at: NSPoint(x: c.x - sz.width / 2, y: c.y - sz.height / 2 + 0.5 * scale), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Live-Vorschau einer Schwärzung: dunkles Milchglas mit Pixelraster und dunklem Rahmen, unverwechselbar zu Vermilion.
    static func paintBlurPreview(_ rect: CGRect, in ctx: CGContext, scale: CGFloat = 1) {
        let box = rect.standardized
        guard box.width > 0, box.height > 0 else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: box)
        ctx.setFillColor(CGColor(srgbRed: 0.07, green: 0.08, blue: 0.10, alpha: 0.90))
        ctx.fill(box)
        let cell = 9 * scale
        let columns = Int((box.width / cell).rounded(.up)), rows = Int((box.height / cell).rounded(.up))
        for row in 0..<max(0, rows) {
            for column in 0..<max(0, columns) {
                // festes, unregelmäßiges Muster: wirkt verpixelt und flackert beim Neuzeichnen nicht
                let shade = (column * 7 + row * 13 + column * row) % 5
                guard shade > 1 else { continue }
                ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.035 * CGFloat(shade - 1)))
                ctx.fill(CGRect(x: box.minX + CGFloat(column) * cell, y: box.minY + CGFloat(row) * cell, width: cell, height: cell))
            }
        }
        ctx.setStrokeColor(CGColor(srgbRed: 0.04, green: 0.05, blue: 0.07, alpha: 1))
        ctx.setLineWidth(5 * scale)
        ctx.stroke(box)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.38))
        ctx.setLineWidth(1 * scale)
        ctx.stroke(box.insetBy(dx: 3 * scale, dy: 3 * scale))
    }
}

/// Transparentes, nicht-aktivierendes Zeichen-Overlay über allen Monitoren (direkt unterhalb der SuperWispr-Pille).
/// Startet beim App-Shot, lässt die App vorne unverändert aktiv (kein Fokus-Klau), zeichnet live mit Links-Ziehen
/// oder setzt per Klick nummerierte Pins ①②③; ⇧ = Pfeil, ⌃ = Rechteck, ⌥/B = Blur, ⌘/D = durchklicken,
/// Rechtsklick/C leert, Z macht rückgängig.
@MainActor
final class AppShotDrawOverlay {
    private var panels: [DrawCanvasPanel] = []
    private(set) var drawing = AppShotDrawing()
    private(set) var isActive = false
    private var cursorPushed = false
    var onChanged: ((Int) -> Void)?
    /// Direkt nach jeder neuen Schwärzung, solange darunter noch genau das Gemeinte steht (Text mitlesen)
    var onBlurCommitted: ((CGRect) -> Void)?

    /// Taste B: jedes Ziehen schwärzt
    var blurMode = false
    /// Aktives Zielfenster (oder Bildschirm) in globalen CG-Koordinaten: bekommt im Zeichen-Modus einen dezenten roten Rahmen
    var activeFrameBounds: CGRect? = nil { didSet { redrawAll() } }
    /// App-Bedien-Modus (1× ⌘ oder Taste D): Overlay wird komplett ausgeblendet (`orderOut`), App ist 100 % frei bedienbar
    var drawPaused = false { didSet { applyMouseMode() } }
    /// Vorübergehend für `screencapture` ausgeblendet, damit weder Rahmen noch Leinwand mit aufs Foto kommen
    private var hiddenForCapture = false
    var isClickThrough: Bool { drawPaused }

    /// Unsichtbarer Treffer-Hintergrund (Alpha > 0): verhindert, dass macOS WindowServer Klicks durch `.clear`
    /// nach Fokus-Wechsel oder `orderOut`/`orderFrontRegardless` an das Fenster darunter durchfallen lässt.
    nonisolated static let hitCatcherColor = NSColor(white: 0, alpha: 0.005)

    func begin(frameBounds: CGRect? = nil, initiallyHidden: Bool = false) {
        finish()
        drawing = AppShotDrawing()
        blurMode = false
        drawPaused = false
        hiddenForCapture = initiallyHidden
        activeFrameBounds = frameBounds
        isActive = true
        let belowHUD = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)
        for screen in NSScreen.screens {
            let p = DrawCanvasPanel(contentRect: screen.frame,
                                    styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: false)
            p.level = belowHUD
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            p.backgroundColor = Self.hitCatcherColor
            p.isOpaque = false
            p.hasShadow = false
            p.ignoresMouseEvents = false
            p.hidesOnDeactivate = false
            p.canHide = false
            p.isReleasedWhenClosed = false
            let view = DrawCanvasView(frame: NSRect(origin: .zero, size: screen.frame.size), owner: self, screenFrame: screen.frame)
            p.contentView = view
            p.setFrame(screen.frame, display: false)
            if !initiallyHidden {
                p.orderFrontRegardless()
                p.invalidateCursorRects(for: view)
            }
            panels.append(p)
        }
        if !initiallyHidden {
            NSCursor.crosshair.push()
            cursorPushed = true
        }
    }

    func undo() {
        guard isActive, drawing.undo() else { return }
        redrawAll()
        onChanged?(drawing.count)
    }

    func redo() {
        guard isActive, drawing.redo() else { return }
        redrawAll()
        onChanged?(drawing.count)
    }

    func clear() {
        guard isActive else { return }
        drawing.clear()
        redrawAll()
        onChanged?(drawing.count)
    }

    /// Schaltet sauber zwischen Zeichen-Modus (sichtbarer roter Rahmen, `ignoresMouseEvents = false`, Fenster vorn)
    /// und App-Bedien-Modus (`orderOut`, normaler Cursor, 0 % Eingriff in Klicks/Scrollen der App darunter).
    private func applyMouseMode() {
        guard isActive else { return }
        let shouldShow = !drawPaused && !hiddenForCapture
        for p in panels {
            if shouldShow {
                p.backgroundColor = Self.hitCatcherColor
                p.ignoresMouseEvents = false
                p.orderFrontRegardless()
                if let v = p.contentView {
                    p.invalidateCursorRects(for: v)
                    v.needsDisplay = true
                }
            } else {
                p.ignoresMouseEvents = true
                p.orderOut(nil)
            }
        }
        if !shouldShow, cursorPushed {
            NSCursor.pop(); cursorPushed = false
        } else if shouldShow, !cursorPushed {
            NSCursor.crosshair.push(); cursorPushed = true
        }
    }

    /// Vor einem weiteren Bildschirmfoto: die Leinwand samt rotem Rahmen darf nie mit aufs Bild.
    func setHiddenTemporarily(_ hidden: Bool) {
        guard isActive else { return }
        hiddenForCapture = hidden
        applyMouseMode()
    }

    /// Für den Selftest: prüft, ob alle Overlay-Panels nach Fokus-Wechsel/Pause wieder wirklich klickfangend aktiv sind.
    var debugPanelsCapturing: Bool {
        isActive && !drawPaused && !hiddenForCapture && !panels.isEmpty
            && panels.allSatisfy { !$0.ignoresMouseEvents && $0.isVisible && ($0.backgroundColor?.alphaComponent ?? 0) > 0 }
    }
    var debugPanelsOrderedOut: Bool {
        isActive && drawPaused && panels.allSatisfy { $0.ignoresMouseEvents && !$0.isVisible }
    }

    /// Beendet das Overlay, räumt alle Fenster sofort weg (wichtig vor dem AX-Hit-Test!) und liefert die Markierungen.
    @discardableResult
    func finish() -> AppShotDrawing {
        let result = drawing
        isActive = false
        if cursorPushed { NSCursor.pop(); cursorPushed = false }
        for p in panels {
            p.ignoresMouseEvents = true
            p.orderOut(nil)
            p.close()
        }
        panels.removeAll()
        drawing = AppShotDrawing()   // sonst bekäme ein späterer App-Shot ohne Stift die alten Markierungen
        return result
    }

    fileprivate func commitGesture(_ tool: AppShotDrawing.Tool, points: [CGPoint], end: CGPoint) {
        guard isActive else { return }
        let before = drawing.count
        drawing.addGesture(tool, points: points, end: end)
        if drawing.count > before, case .blur(let rect)? = drawing.marks.last { onBlurCommitted?(rect) }
        redrawAll()
        onChanged?(drawing.count)
    }

    fileprivate func redrawAll() {
        for p in panels { p.contentView?.needsDisplay = true }
    }

    /// Wandelt ein globales NS-Punkt (unten links am Hauptbildschirm) in globale CG-Koordinaten (oben links) um.
    fileprivate static func toCG(_ nsGlobal: NSPoint) -> CGPoint {
        let mainH = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: nsGlobal.x, y: mainH - nsGlobal.y)
    }

    /// Wandelt globale CG-Koordinaten zurück in lokale View-Koordinaten dieses Monitors.
    fileprivate static func toLocal(_ cg: CGPoint, screenFrame: NSRect) -> NSPoint {
        let mainH = NSScreen.screens.first?.frame.height ?? 0
        let nsX = cg.x
        let nsY = mainH - cg.y
        return NSPoint(x: nsX - screenFrame.minX, y: nsY - screenFrame.minY)
    }
}

private final class DrawCanvasPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class DrawCanvasView: NSView {
    weak var owner: AppShotDrawOverlay?
    let screenFrame: NSRect
    private var livePoints: [CGPoint] = []
    private var liveEnd: CGPoint = .zero
    private var liveTool: AppShotDrawing.Tool = .pen

    init(frame: NSRect, owner: AppShotDrawOverlay, screenFrame: NSRect) {
        self.owner = owner
        self.screenFrame = screenFrame
        super.init(frame: frame)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    private func currentTool(_ event: NSEvent) -> AppShotDrawing.Tool {
        .from(event.modifierFlags, blurMode: owner?.blurMode ?? false)
    }

    override func mouseDown(with event: NSEvent) {
        liveTool = currentTool(event)
        liveEnd = AppShotDrawOverlay.toCG(NSEvent.mouseLocation)
        livePoints = [liveEnd]
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let tool = liveTool.latched(currentTool(event))
        let pt = AppShotDrawOverlay.toCG(NSEvent.mouseLocation)
        let moved = livePoints.last.map { hypot(pt.x - $0.x, pt.y - $0.y) >= 1.5 } ?? true
        guard moved || tool != liveTool else { return }
        liveTool = tool
        liveEnd = pt
        if moved { livePoints.append(pt) }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let tool = liveTool.latched(currentTool(event))
        let end = AppShotDrawOverlay.toCG(NSEvent.mouseLocation)
        let pts = livePoints
        livePoints.removeAll()
        liveTool = .pen
        owner?.commitGesture(tool, points: pts, end: end)
        needsDisplay = true
    }

    override func rightMouseDown(with event: NSEvent) {
        owner?.clear()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let owner, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let frame = screenFrame
        let map: (CGPoint) -> CGPoint = { AppShotDrawOverlay.toLocal($0, screenFrame: frame) }
        // Dezenter roter Rahmen ums aktive Zielfenster: unmissverständliches Signal „Zeichen-Modus aktiv“
        if !owner.drawPaused, let active = owner.activeFrameBounds, active.width > 40, active.height > 40 {
            let a = map(CGPoint(x: active.minX, y: active.minY)), b = map(CGPoint(x: active.maxX, y: active.maxY))
            let rawBox = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
            let visible = rawBox.intersection(bounds)
            if !visible.isNull, visible.width > 20, visible.height > 20 {
                let inset = visible.insetBy(dx: 2, dy: 2)
                let radius: CGFloat = min(10, min(inset.width, inset.height) / 4)
                let borderPath = CGPath(roundedRect: inset, cornerWidth: radius, cornerHeight: radius, transform: nil)
                ctx.saveGState()
                ctx.addPath(borderPath)
                ctx.setStrokeColor(CGColor(srgbRed: 0.98, green: 0.31, blue: 0.16, alpha: 0.24))
                ctx.setLineWidth(7)
                ctx.strokePath()
                ctx.addPath(borderPath)
                ctx.setStrokeColor(CGColor(srgbRed: 0.98, green: 0.31, blue: 0.16, alpha: 0.88))
                ctx.setLineWidth(2.5)
                ctx.strokePath()
                ctx.restoreGState()
            }
        }
        var marks = owner.drawing.marks
        if let start = livePoints.first {
            if liveTool == .pen {
                if livePoints.count >= 2 { marks.append(.stroke(.init(points: livePoints))) }
            } else if let shape = AppShotDrawing.shape(liveTool, from: start, to: liveEnd) {
                marks.append(shape)
            }
        }
        // wie beim Einbrennen: erst die Schwärzungen, die Vermilion-Markierungen obenauf
        for case .blur(let r) in marks {
            let a = map(CGPoint(x: r.minX, y: r.minY)), b = map(CGPoint(x: r.maxX, y: r.maxY))
            AppShotMarkPainter.paintBlurPreview(CGRect(x: a.x, y: b.y, width: b.x - a.x, height: a.y - b.y), in: ctx)
        }
        AppShotMarkPainter.paint(marks, in: ctx, scale: 1, map: map)
    }
}
