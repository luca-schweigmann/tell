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

    /// Wann eine Markierung entstand (Sekunden ab Aufnahmebeginn)
    struct Stamp: Sendable, Equatable { var start: Double; var end: Double }

    var marks: [Mark] = []
    /// App-Shot: jede sichtbare Markierung bekommt eine Nummer. Videos nummerieren weiter nur Pins.
    var numbersAll = false
    /// Läuft neben `marks`; fehlt ein Eintrag, ist der Zeitpunkt unbekannt
    private var stamps: [Stamp?] = []
    /// Redo-Stapel (⇧⌘Z). Jede neue Markierung leert ihn, wie in jeder Mac-App.
    private(set) var undone: [Mark] = []
    private var undoneStamps: [Stamp?] = []
    init(marks: [Mark] = [], numbersAll: Bool = false) { self.marks = marks; self.numbersAll = numbersAll }
    var canUndo: Bool { !marks.isEmpty }
    var canRedo: Bool { !undone.isEmpty }
    /// Gleichheit über das sichtbare Ergebnis, der Redo-Stapel zählt nicht
    static func == (a: AppShotDrawing, b: AppShotDrawing) -> Bool { a.marks == b.marks }

    private mutating func push(_ m: Mark, _ stamp: Stamp?) {
        while stamps.count < marks.count { stamps.append(nil) }
        stamps = Array(stamps.prefix(marks.count)) + [stamp]
        marks.append(m)
        undone.removeAll(); undoneStamps.removeAll()
    }
    private func stamp(_ i: Int) -> Stamp? { i < stamps.count ? stamps[i] : nil }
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

    mutating func addStroke(_ points: [CGPoint], stamp: Stamp? = nil) {
        guard let first = points.first else { return }
        if Self.pathLength(points) <= Self.clickMaxDistance {
            let nextNum = marks.reduce(0) { n, m in
                if case .pin(let p) = m { return max(n, p.number) }
                return n
            } + 1
            push(.pin(Pin(number: nextNum, point: first)), stamp)
        } else {
            push(.stroke(Stroke(points: points)), stamp)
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
    mutating func addGesture(_ tool: Tool, points: [CGPoint], end: CGPoint, stamp: Stamp? = nil) {
        if tool == .pen { addStroke(points, stamp: stamp); return }
        guard let start = points.first, let mark = Self.shape(tool, from: start, to: end) else { return }
        push(mark, stamp)
    }

    /// ⌘Z / Z / ⌫: letzte Markierung (Strich, Pin, Pfeil, Rahmen, Blur) zurück. false = nichts zu tun.
    @discardableResult
    mutating func undo() -> Bool {
        guard let last = marks.popLast() else { return false }
        undone.append(last)
        undoneStamps.append(stamp(marks.count))
        stamps = Array(stamps.prefix(marks.count))
        return true
    }

    /// ⇧⌘Z: zuletzt zurückgenommene Markierung wieder herstellen
    @discardableResult
    mutating func redo() -> Bool {
        guard let m = undone.popLast() else { return false }
        while stamps.count < marks.count { stamps.append(nil) }
        stamps.append(undoneStamps.popLast() ?? nil)
        marks.append(m)
        return true
    }

    mutating func clear() {
        marks.removeAll()
        undone.removeAll()
        stamps.removeAll(); undoneStamps.removeAll()
    }

    // MARK: Nummern

    /// Eine nummerierte Stelle: ein oder mehrere Striche, die zusammengehören (z. B. ein Kreuz)
    struct Spot: Sendable, Equatable {
        var number: Int
        var kind: String
        /// hier sitzt die Nummer
        var badge: CGPoint
        /// worauf gezeigt wird
        var point: CGPoint
        var region: CGRect
        var stamp: Stamp?
        var isPin: Bool
    }

    /// Striche gehören zusammen, wenn der nächste gleich danach und direkt daneben beginnt
    static let groupSeconds = 0.6
    static let groupDistance: CGFloat = 40

    /// Alle sichtbaren Markierungen in Reihenfolge, ab 1 fortlaufend nummeriert. Schwärzungen zählen nie.
    var spots: [Spot] {
        var out: [Spot] = []
        var lastWasStroke = false
        for (i, mark) in marks.enumerated() {
            let n = out.count + 1, t = stamp(i)
            func box(_ c: CGPoint, _ r: CGFloat) -> CGRect { CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2) }
            switch mark {
            case .blur: continue
            case .pin(let p):
                out.append(Spot(number: n, kind: "Punkt", badge: p.point, point: p.point, region: box(p.point, 24), stamp: t, isPin: true))
            case .arrow(let a, let b):
                out.append(Spot(number: n, kind: "Pfeil", badge: a, point: b, region: box(b, 24), stamp: t, isPin: false))
            case .rect(let r):
                out.append(Spot(number: n, kind: "Rahmen", badge: r.origin, point: CGPoint(x: r.midX, y: r.midY), region: r, stamp: t, isPin: false))
            case .stroke(let s):
                guard let b = Self.boundingBox(s.points) else { continue }
                if lastWasStroke, var prev = out.last, let t, let before = prev.stamp, t.start - before.end < Self.groupSeconds,
                   prev.region.insetBy(dx: -Self.groupDistance, dy: -Self.groupDistance).intersects(b.insetBy(dx: -1, dy: -1)) {
                    prev.region = prev.region.union(b)
                    prev.point = CGPoint(x: prev.region.midX, y: prev.region.midY)
                    prev.stamp?.end = t.end
                    out[out.count - 1] = prev
                    continue
                }
                // Nummer an die obere linke Schulter des Strichs, nicht auf das Umkreiste
                let corner = s.points.min { $0.x + $0.y < $1.x + $1.y } ?? b.origin
                out.append(Spot(number: n, kind: Self.isLoop(s.points) ? "Kreis" : "Strich", badge: corner,
                                point: CGPoint(x: b.midX, y: b.midY), region: b, stamp: t, isPin: false))
            }
            if case .stroke = mark { lastWasStroke = true } else { lastWasStroke = false }
        }
        return out
    }

    private static func isLoop(_ p: [CGPoint]) -> Bool {
        guard p.count > 5, let a = p.first, let b = p.last, let box = boundingBox(p) else { return false }
        return hypot(a.x - b.x, a.y - b.y) < 0.45 * max(box.width, box.height) && min(box.width, box.height) > 8
    }

    /// So wird gezeichnet: Pins tragen im App-Shot ihre laufende Nummer, die übrigen Markierungen ein Schild
    func painted(in bounds: CGRect?) -> (marks: [Mark], badges: [Pin]) {
        guard numbersAll else { return (marks, []) }
        let spots = spots
        var pins = spots.filter(\.isPin)[...]
        let shown = marks.map { m -> Mark in
            guard case .pin(var p) = m, let s = pins.popFirst() else { return m }
            p.number = s.number
            return .pin(p)
        }
        let inset: CGFloat = 15
        let badges = spots.filter { !$0.isPin }.map { s -> Pin in
            var p = s.badge
            if let b = bounds, b.width > 2 * inset, b.height > 2 * inset {   // nie angeschnitten am Bildrand
                p.x = min(max(p.x, b.minX + inset), b.maxX - inset)
                p.y = min(max(p.y, b.minY + inset), b.maxY - inset)
            }
            return Pin(number: s.number, point: p)
        }
        return (shown, badges)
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
        let shown = painted(in: bounds)
        AppShotMarkPainter.paint(shown.marks, badges: shown.badges, in: ctx, scale: max(1, min(sx, sy))) { p in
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
    static func paint(_ marks: [AppShotDrawing.Mark], badges: [AppShotDrawing.Pin] = [], in ctx: CGContext, scale: CGFloat, map: (CGPoint) -> CGPoint) {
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
        for b in badges { pin(b.number, at: map(b.point), in: ctx, scale: scale) }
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

    /// Schwärzung auf der Zeichenfläche: deckende Platte mit Pixelraster und dunklem Rahmen, unverwechselbar zu Vermilion.
    /// Nie durchscheinend: was darunter steht, darf auch beim Ziehen niemand mehr lesen.
    static func paintBlurPreview(_ rect: CGRect, in ctx: CGContext, scale: CGFloat = 1) {
        let box = rect.standardized
        guard box.width > 0, box.height > 0 else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: box)
        ctx.setFillColor(CGColor(srgbRed: 0.07, green: 0.08, blue: 0.10, alpha: 1))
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
    /// App-Shot: Markierungen nummerieren und mit der Uhr der Aufnahme stempeln
    var clock: (() -> Double)?
    /// Eingefrorenes Foto unter der Leinwand: gezeichnet wird genau auf dem Bild, das mitgeht (auch bei laufendem Video)
    private(set) var backdrop: AppShotPhoto?
    /// Verpixelte Stellen genau wie im fertigen Bild. Bis sie gerechnet sind (und beim Ziehen) deckt die Platte.
    private(set) var patches: [AppShotRender.Patch] = []
    private var patching: Task<Void, Never>?
    /// Vorübergehend für `screencapture` ausgeblendet, damit weder Rahmen noch Leinwand mit aufs Foto kommen
    private var hiddenForCapture = false
    var isClickThrough: Bool { drawPaused }
    /// Prüfungen laufen ohne Fenster
    var headless = false

    /// Unsichtbarer Treffer-Hintergrund (Alpha > 0): verhindert, dass macOS WindowServer Klicks durch `.clear`
    /// nach Fokus-Wechsel oder `orderOut`/`orderFrontRegardless` an das Fenster darunter durchfallen lässt.
    nonisolated static let hitCatcherColor = NSColor(white: 0, alpha: 0.005)

    func begin(frameBounds: CGRect? = nil, initiallyHidden: Bool = false, clock: (() -> Double)? = nil) {
        finish()
        drawing = AppShotDrawing()
        drawing.numbersAll = clock != nil
        self.clock = clock
        blurMode = false
        drawPaused = false
        hiddenForCapture = initiallyHidden
        activeFrameBounds = frameBounds
        isActive = true
        let belowHUD = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)
        for screen in headless ? [] : NSScreen.screens {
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
        if !initiallyHidden, !headless {
            NSCursor.crosshair.push()
            cursorPushed = true
        }
    }

    /// Nächstes (oder wieder geöffnetes) Bild: Foto darunter, dessen Markierungen darauf
    func present(_ photo: AppShotPhoto?, drawing next: AppShotDrawing) {
        guard isActive else { return }
        backdrop = photo
        drawing = next
        patches = []
        if let photo { activeFrameBounds = photo.bounds }
        // Foto und Abdeckung in einem Zug: sonst stünde das Rohbild beim Wiederöffnen einen Moment offen da
        CATransaction.begin()
        for p in panels {
            guard let v = p.contentView as? DrawCanvasView else { continue }
            v.repaint(now: true)
            v.setBackdrop(photo)
        }
        CATransaction.commit()
        cover()
    }

    /// Ersetzt die Platten durch dieselben verpixelten Stellen wie im fertigen Bild
    private func cover() {
        patching?.cancel()
        let rects = drawing.blurRects
        guard let photo = backdrop, !rects.isEmpty else { patches = []; return }
        patches.removeAll { !rects.contains($0.mark) }
        guard !rects.allSatisfy({ r in patches.contains { $0.mark == r } }) else { return }
        patching = Task { [weak self] in
            let done = await Task.detached(priority: .userInitiated) { AppShotRender.patches(photo, blurs: rects) }.value
            guard let self, !Task.isCancelled, isActive, drawing.blurRects == rects else { return }
            patches = done
            redrawAll()
        }
    }

    func setBackdrop(_ photo: AppShotPhoto?) { present(photo, drawing: drawing) }

    func undo() {
        guard isActive, drawing.undo() else { return }
        cover(); redrawAll()
        onChanged?(drawing.count)
    }

    func redo() {
        guard isActive, drawing.redo() else { return }
        cover(); redrawAll()
        onChanged?(drawing.count)
    }

    func clear() {
        guard isActive else { return }
        drawing.clear()
        cover(); redrawAll()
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
                    (v as? DrawCanvasView)?.repaint()
                }
            } else {
                p.ignoresMouseEvents = true
                p.orderOut(nil)
            }
        }
        if !shouldShow, cursorPushed {
            NSCursor.pop(); cursorPushed = false
        } else if shouldShow, !cursorPushed, !headless {
            NSCursor.crosshair.push(); cursorPushed = true
        }
    }

    /// Vor einem weiteren Bildschirmfoto: die Leinwand samt rotem Rahmen darf nie mit aufs Bild.
    func setHiddenTemporarily(_ hidden: Bool) {
        guard isActive else { return }
        hiddenForCapture = hidden
        applyMouseMode()
    }

    #if DEBUG || TELL_DEV
    /// Prüfungen: Markierungen setzen, ohne Mausereignisse zu erzeugen
    func testCommit(_ d: AppShotDrawing) {
        for m in d.marks {
            switch m {
            case .stroke(let s): commitGesture(.pen, points: s.points, end: s.points.last ?? .zero, startedAt: clock?())
            case .pin(let p): commitGesture(.pen, points: [p.point], end: p.point, startedAt: clock?())
            case .arrow(let a, let b): commitGesture(.arrow, points: [a], end: b, startedAt: clock?())
            case .rect(let r): commitGesture(.rect, points: [r.origin], end: CGPoint(x: r.maxX, y: r.maxY), startedAt: clock?())
            case .blur(let r): commitGesture(.blur, points: [r.origin], end: CGPoint(x: r.maxX, y: r.maxY), startedAt: clock?())
            }
        }
    }

    /// Die Zeichenfläche über `area` als Bild, wie sie auf dem Schirm steht, auch ohne Fenster. `drag`: mitten im Ziehen.
    func debugCanvas(_ area: CGRect, scale: CGFloat, drag: (tool: AppShotDrawing.Tool, from: CGPoint, to: CGPoint)? = nil) -> CGImage? {
        let h = NSScreen.screens.first?.frame.height ?? 0
        let v = DrawCanvasView(frame: NSRect(origin: .zero, size: area.size), owner: self,
                               screenFrame: NSRect(x: area.minX, y: h - area.maxY, width: area.width, height: area.height))
        v.setBackdrop(backdrop)
        return v.debugImage(scale: scale, drag: drag)
    }
    #endif

    /// Für den Selftest: prüft, ob alle Overlay-Panels nach Fokus-Wechsel/Pause wieder wirklich klickfangend aktiv sind.
    var debugPanelsCapturing: Bool {
        isActive && !drawPaused && !hiddenForCapture && !panels.isEmpty
            && panels.allSatisfy { !$0.ignoresMouseEvents && $0.isVisible && ($0.backgroundColor?.alphaComponent ?? 0) > 0 }
    }
    /// Die gemalten Markierungen sind die gesetzten: ohne das sieht Luca beim Zeichnen nichts
    var debugInkCurrent: Bool { !panels.isEmpty && panels.allSatisfy { ($0.contentView as? DrawCanvasView)?.paintedMarks == drawing.count } }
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
        patching?.cancel(); patches = []
        backdrop = nil
        clock = nil
        drawing = AppShotDrawing()   // sonst bekäme ein späterer App-Shot ohne Stift die alten Markierungen
        return result
    }

    fileprivate func commitGesture(_ tool: AppShotDrawing.Tool, points: [CGPoint], end: CGPoint, startedAt: Double?) {
        guard isActive else { return }
        let before = drawing.count
        drawing.addGesture(tool, points: points, end: end,
                           stamp: clock.map { let now = $0(); return .init(start: startedAt ?? now, end: now) })
        if drawing.count > before, case .blur(let rect)? = drawing.marks.last { onBlurCommitted?(rect) }
        cover(); redrawAll()
        onChanged?(drawing.count)
    }

    fileprivate func redrawAll() {
        for p in panels { (p.contentView as? DrawCanvasView)?.repaint() }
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
    private var liveStart: Double?
    private let backdropLayer = CALayer()
    private let ink = InkView()

    func setBackdrop(_ photo: AppShotPhoto?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.contents = photo?.image
        if let photo {
            let a = AppShotDrawOverlay.toLocal(CGPoint(x: photo.bounds.minX, y: photo.bounds.maxY), screenFrame: screenFrame)
            backdropLayer.frame = CGRect(origin: a, size: photo.bounds.size)
        }
        backdropLayer.isHidden = photo == nil
        CATransaction.commit()
    }

    init(frame: NSRect, owner: AppShotDrawOverlay, screenFrame: NSRect) {
        self.owner = owner
        self.screenFrame = screenFrame
        super.init(frame: frame)
        wantsLayer = true
        backdropLayer.isHidden = true
        backdropLayer.contentsGravity = .resize
        layer?.addSublayer(backdropLayer)
        ink.frame = bounds
        ink.autoresizingMask = [.width, .height]
        ink.paint = { [weak self] in self?.paintInk() }
        addSubview(ink)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    /// Die Leinwand selbst malt nichts: AppKit lässt ihr `needsDisplay` auf false, deshalb immer die Tinte direkt
    func repaint(now: Bool = false) {
        ink.needsDisplay = true
        if now { ink.display() }
    }

    #if DEBUG || TELL_DEV
    func debugImage(scale: CGFloat, drag: (tool: AppShotDrawing.Tool, from: CGPoint, to: CGPoint)?) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: Int(bounds.width * scale), height: Int(bounds.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        if let drag { liveTool = drag.tool; livePoints = [drag.from]; liveEnd = drag.to }
        ctx.scaleBy(x: scale, y: scale)
        ctx.saveGState()
        ctx.translateBy(x: backdropLayer.frame.minX, y: backdropLayer.frame.minY)
        backdropLayer.render(in: ctx)
        ctx.restoreGState()
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        paintInk()
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }
    #endif

    /// Wie viele fertige Markierungen zuletzt wirklich gemalt wurden (Prüfung auf der Bühne)
    private(set) var paintedMarks = 0
    /// Alle Mausereignisse gehören der Leinwand, nie der Tinte darüber
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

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
        liveStart = owner?.clock?()
        repaint()
    }

    override func mouseDragged(with event: NSEvent) {
        let tool = liveTool.latched(currentTool(event))
        let pt = AppShotDrawOverlay.toCG(NSEvent.mouseLocation)
        let moved = livePoints.last.map { hypot(pt.x - $0.x, pt.y - $0.y) >= 1.5 } ?? true
        guard moved || tool != liveTool else { return }
        liveTool = tool
        liveEnd = pt
        if moved { livePoints.append(pt) }
        repaint()
    }

    override func mouseUp(with event: NSEvent) {
        let tool = liveTool.latched(currentTool(event))
        let end = AppShotDrawOverlay.toCG(NSEvent.mouseLocation)
        let pts = livePoints
        livePoints.removeAll()
        liveTool = .pen
        owner?.commitGesture(tool, points: pts, end: end, startedAt: liveStart)
        repaint()
    }

    override func rightMouseDown(with event: NSEvent) {
        owner?.clear()
    }

    private func paintInk() {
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
        let shown = owner.drawing.painted(in: owner.activeFrameBounds)
        paintedMarks = owner.drawing.count
        var marks = shown.marks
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
        ctx.saveGState()
        ctx.interpolationQuality = .none
        for p in owner.patches {
            ctx.draw(p.image, in: CGRect(origin: map(CGPoint(x: p.area.minX, y: p.area.maxY)), size: p.area.size))
        }
        ctx.restoreGState()
        AppShotMarkPainter.paint(marks, badges: shown.badges, in: ctx, scale: 1, map: map)
    }
}

/// Tinte über dem eingefrorenen Foto
private final class InkView: NSView {
    var paint: (() -> Void)?
    override func draw(_ dirtyRect: NSRect) { paint?() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
