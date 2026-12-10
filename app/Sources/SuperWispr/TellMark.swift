import AppKit
import SwiftUI

/// Marke „Tell“ in Variante A („Vermilion & Obsidian“, App-Icon `app/Resources/AppIcon-master-1024.png`): ganzer,
/// symmetrischer Apfel ohne Biss, kräftiger nach rechts gebogener Stiel (kein Blatt), ein Pfeil exakt im 45°-Schuss
/// von links unten nach rechts oben: kompakte zweiflügelige Finne, kräftiger Schaft, spitze Dreiecksspitze.
/// Geometrie im 18-pt-Raster (Menüleiste), alles in Ruhe innerhalb der 18×18-Box; skaliert für Pille und Kachel.
enum TellMark {
    /// Flugrichtung (45°, ↗) und Querachse (↘) in Bildschirmkoordinaten (y nach unten)
    static let direction = CGVector(dx: 0.7071, dy: -0.7071)
    private static let across = CGVector(dx: 0.7071, dy: 0.7071)
    /// Achse des Apfels; der Pfeil läuft auf x + y = 18 durch die Apfelmitte
    private static let cx: CGFloat = 8.4, cy: CGFloat = 9.6
    /// Apfel + Stiel um (cx, cy) verkleinert: Schaft vor der Spitze und hinter der Finne bleibt auch freigestellt sichtbar
    private static let appleScale: CGFloat = 0.9
    /// Pfeilspitze und Ende der Finne (Ruhelage)
    private static let tip = CGPoint(x: 17.2, y: 0.8)
    private static let tail = CGPoint(x: 1.15, y: 16.85)
    private static let headLength: CGFloat = 4.0, headHalf: CGFloat = 2.0, headNotch: CGFloat = 0.6
    private static let finSpan: CGFloat = 1.45, finLength: CGFloat = 2.5

    private static func along(_ p: CGPoint, _ t: CGFloat, _ s: CGFloat = 0) -> CGPoint {
        CGPoint(x: p.x + direction.dx * t + across.dx * s, y: p.y + direction.dy * t + across.dy * s)
    }

    private static func pt(_ x: CGFloat, _ y: CGFloat, _ u: CGFloat) -> CGPoint {
        CGPoint(x: (cx + x * appleScale) * u, y: (cy + (y - cy) * appleScale) * u)
    }

    /// Apfelkörper: breite Schultern, mittige Kerbe oben, zwei sanfte Backen unten (gespiegelt um `cx`)
    static func apple(unit u: CGFloat) -> CGPath {
        func r(_ x: CGFloat, _ y: CGFloat) -> CGPoint { pt(x, y, u) }
        func l(_ x: CGFloat, _ y: CGFloat) -> CGPoint { pt(-x, y, u) }
        let m = CGMutablePath()
        // rechte Hälfte (vermessen am 1024er-Master: Schulter oben, breiteste Stelle im oberen Drittel, runde Backen)
        let right: [(CGPoint, CGPoint, CGPoint)] = [
            (CGPoint(x: 2.95, y: 4.05), CGPoint(x: 0.8, y: 4.2), CGPoint(x: 1.8, y: 3.95)),
            (CGPoint(x: 6.05, y: 8.3), CGPoint(x: 5.0, y: 4.15), CGPoint(x: 6.1, y: 5.9)),
            (CGPoint(x: 4.6, y: 13.8), CGPoint(x: 6.05, y: 10.6), CGPoint(x: 5.5, y: 12.6)),
            (CGPoint(x: 1.9, y: 15.25), CGPoint(x: 3.8, y: 14.9), CGPoint(x: 2.8, y: 15.25)),
            (CGPoint(x: 0, y: 14.85), CGPoint(x: 1.1, y: 15.25), CGPoint(x: 0.5, y: 14.85)),
        ]
        m.move(to: r(0, 4.85))
        for (to, c1, c2) in right { m.addCurve(to: r(to.x, to.y), control1: r(c1.x, c1.y), control2: r(c2.x, c2.y)) }
        // linke Hälfte gespiegelt und rückwärts
        let starts = [CGPoint(x: 0, y: 4.85)] + right.map(\.0)
        for i in stride(from: right.count - 1, through: 0, by: -1) {
            let (_, c1, c2) = right[i], to = starts[i]
            m.addCurve(to: l(to.x, to.y), control1: l(c2.x, c2.y), control2: l(c1.x, c1.y))
        }
        m.closeSubpath()
        return m
    }

    /// Stiel: wächst senkrecht aus der Kerbe und biegt kräftig nach rechts
    static func stem(unit u: CGFloat) -> CGPath {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { pt(x, y, u) }
        let m = CGMutablePath()
        m.move(to: p(0, 5.1))
        m.addCurve(to: p(1.9, 1.3), control1: p(-0.1, 3.3), control2: p(0.55, 1.8))
        return m
    }

    /// Pfeilschaft von der Finne bis in die Spitze; `shift` schiebt entlang der Flugrichtung zurück (Animation)
    static func shaft(unit u: CGFloat, shift: CGFloat = 0) -> (CGPoint, CGPoint) {
        let a = along(tail, 0.9 - shift), b = along(tip, -headLength + headNotch + 0.2 - shift)
        return (CGPoint(x: a.x * u, y: a.y * u), CGPoint(x: b.x * u, y: b.y * u))
    }

    /// Spitze: scharfes Dreieck mit leicht eingezogener Rückkante
    static func head(unit u: CGFloat, shift: CGFloat = 0) -> CGPath {
        let t = along(tip, -shift), base = along(tip, -headLength - shift)
        let pts = [t, along(base, 0, headHalf), along(base, headNotch), along(base, 0, -headHalf)]
        let m = CGMutablePath()
        m.addLines(between: pts.map { CGPoint(x: $0.x * u, y: $0.y * u) })
        m.closeSubpath()
        return m
    }

    /// Finne: zwei kompakte, nach hinten gepfeilte Flügel am Pfeilende (links unten)
    static func fletching(unit u: CGFloat, shift: CGFloat = 0) -> CGPath {
        let e = along(tail, -shift)
        let m = CGMutablePath()
        for side: CGFloat in [1, -1] {
            let pts = [along(e, finLength), along(e, finLength * 0.5, side * finSpan),
                       along(e, -0.05, side * finSpan), along(e, 0.6)]
            m.addLines(between: pts.map { CGPoint(x: $0.x * u, y: $0.y * u) })
            m.closeSubpath()
        }
        return m
    }

    /// Ganzer Pfeil (Finne + Schaft + Spitze) als eine Fläche: halbtransparente Geister zeigen keine Überlappungen
    static func arrow(unit u: CGFloat, shift: CGFloat = 0, shaftWidth w: CGFloat = 1.6) -> CGPath {
        let (a, b) = shaft(unit: u, shift: shift)
        let line = CGMutablePath(); line.move(to: a); line.addLine(to: b)
        return line.copy(strokingWithWidth: w * u, lineCap: .butt, lineJoin: .miter, miterLimit: 4)
            .union(head(unit: u, shift: shift)).union(fletching(unit: u, shift: shift))
    }

    /// AppKit/CG (Menüleiste): Pfeil mit Freistellung um den Apfel, dann Apfel + Stiel. Koordinaten oben-links (flipped).
    static func draw(in ctx: CGContext, unit u: CGFloat, ink: CGColor, apple appleColor: CGColor) {
        ctx.saveGState()
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.setStrokeColor(ink); ctx.setFillColor(ink)
        ctx.addPath(arrow(unit: u)); ctx.fillPath()
        // Freistellung: Apfel + 1,3 pt Rand aus dem Pfeil ausstanzen (nur in dieser Ebene)
        ctx.setBlendMode(.clear)
        ctx.addPath(apple(unit: u)); ctx.fillPath()
        ctx.setLineWidth(2.6 * u); ctx.addPath(apple(unit: u)); ctx.strokePath()
        ctx.setBlendMode(.normal)
        ctx.setFillColor(appleColor); ctx.addPath(apple(unit: u)); ctx.fillPath()
        ctx.setLineCap(.round)
        ctx.setStrokeColor(ink); ctx.setLineWidth(1.6 * u); ctx.addPath(stem(unit: u)); ctx.strokePath()
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }
}

extension TellMark {
    /// Kalter Zustand (Menüleiste in Ruhe, Tell schläft): nur Umriss von Apfel und Stiel, Pfeil schlanker.
    static func drawOutline(in ctx: CGContext, unit u: CGFloat, ink: CGColor) {
        ctx.saveGState()
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.setStrokeColor(ink); ctx.setFillColor(ink)
        ctx.addPath(arrow(unit: u, shaftWidth: 1.4)); ctx.fillPath()
        ctx.setBlendMode(.clear)
        ctx.addPath(apple(unit: u)); ctx.fillPath()
        ctx.setLineWidth(2.6 * u); ctx.addPath(apple(unit: u)); ctx.strokePath()
        ctx.setBlendMode(.normal)
        ctx.setLineCap(.round)
        ctx.setLineWidth(1.25 * u); ctx.addPath(apple(unit: u)); ctx.strokePath()
        ctx.setLineWidth(1.6 * u); ctx.addPath(stem(unit: u)); ctx.strokePath()
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }
}

/// Zustände des Tell-Apfels (T1, D-008, D-009): **Der Apfel ist der Zustand.** Ein Zeichen trägt jeden Zustand auf
/// jeder Fläche (Menüleiste, Diktat-Pille, App-Shot-Pille, Meeting-Kopf, Call-Hinweis). Kein roter Punkt, kein
/// Spinner, kein grünes Häkchen daneben.
enum TellMarkState: Equatable, Sendable {
    /// Umriss, Elfenbein 45 %: Tell schläft, Mikro kalt
    case cold
    /// gefüllt Elfenbein, Pfeil 1,5 Einheiten zurückgezogen (Bogen gespannt): Taste unten, noch kein echtes Audio
    case ready
    /// Vermilion, füllt sich in 120 ms von unten, atmet mit dem geglätteten Pegel (1,00 bis 1,06): Audio kommt an
    case listening
    /// Vermilion ruhig, eine Glanzkante läuft einmal über den Apfel (nur wenn Umwandeln ≥ 250 ms dauert)
    case processing
    /// Pfeil trifft, Apfel federt: Text ist drin
    case hit

    var accessibilityName: String {
        switch self {
        case .cold: "Tell ruht"
        case .ready: "Tell ist bereit"
        case .listening: "Tell hört zu"
        case .processing: "Tell wandelt um"
        case .hit: "Eingefügt"
        }
    }
}

/// Das Apfel-Zeichen in einem Zustand. Layout-Größe `size`², der Apfel bewegt sich in einer Aufnahme nie von der
/// Stelle (Atmen skaliert um die Mitte, höchstens 0,5 pt je Kante bei 16 pt).
struct TellStateMark: View {
    var state: TellMarkState
    /// geglätteter Pegel 0…1 (dieselbe dB-Kurve wie die Balken), treibt das Atmen, nie ein Timer
    var level: Float = 0
    var size: CGFloat = 16
    /// auf Obsidian (Pille, Call-Hinweis): Elfenbein; im Fenster: Label-Farbe
    var onDark = true
    @Environment(\.pillClock) private var clock
    @Environment(\.colorScheme) private var scheme

    /// Pfeil im gespannten Zustand (Glyph-Einheiten zurück entlang der Flugrichtung); so weit, dass die Spitze ganz
    /// sichtbar bleibt und die Finne sichtbar nach hinten wandert
    nonisolated static let drawBack: CGFloat = 1.5
    nonisolated static func breath(_ level: Float) -> CGFloat { 1 + 0.06 * CGFloat(min(1, max(0, level))) }

    private var ink: Color {
        if onDark { return DS.markIvory }
        return scheme == .dark ? DS.markIvory : Color.primary
    }

    var body: some View {
        Group {
            switch state {
            case .hit:
                if let clock { TellHitCanvas(t: clock, size: size) } else { TellHitPlayer(size: size) }
            default:
                TellMarkCanvas(fill: state == .listening || state == .processing ? 1 : 0,
                               cold: state == .cold, ink: ink, size: size,
                               sheen: state == .processing ? (clock.map { min(1, $0 / TellMarkCanvas.sheenDuration) } ?? -1) : nil)
                    .animation(DS.Motion.respecting(.easeOut(duration: 0.12)), value: state)
                    .scaleEffect(state == .listening ? Self.breath(level) : 1, anchor: .center)
                    .animation(DS.reducedMotion ? nil : .linear(duration: 1.0 / 30), value: level)
            }
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.accessibilityName)
    }
}

/// Spielt den Treffer einmal ab (ab Erscheinen), danach Endbild. Reduced Motion: sofort Endbild.
/// Nach `TellHitCanvas.duration` hält die TimelineView an (kein 60-fps-Neuzeichnen des Endbilds).
struct TellHitPlayer: View {
    var size: CGFloat = 16
    @State private var start: Date?
    @State private var finished = false
    var body: some View {
        let still = DS.reducedMotion || start == nil || finished
        TimelineView(.animation(minimumInterval: 1 / 60, paused: still)) { tl in
            let t = still ? 2 : tl.date.timeIntervalSince(start ?? tl.date)
            TellHitCanvas(t: min(2, t), size: size)
        }
        .onAppear { if !DS.reducedMotion { finished = false; start = Date() } }
        .task(id: start) {
            guard start != nil else { return }
            try? await Task.sleep(for: .seconds(TellHitCanvas.duration + TellHitCanvas.settleMargin))
            if !Task.isCancelled { finished = true }
        }
    }
}

/// Zeichnet Umriss, Elfenbein und Vermilion-Füllung (von unten, `fill` 0…1, animierbar) und optional eine Glanzkante.
struct TellMarkCanvas: View, Animatable {
    var fill: Double
    var cold: Bool
    var ink: Color
    var size: CGFloat
    /// nil = keine Glanzkante; -1 = läuft einmal ab Erscheinen; 0…1 = feste Stelle (Offscreen-Render)
    var sheen: Double?
    @State private var sheenStart: Date?
    /// Glanzkante einmal durchgelaufen: TimelineView hält an (auch wenn `.processing` länger stehen bleibt)
    @State private var sheenFinished = false
    /// Dauer des Glanz-Durchlaufs (s)
    nonisolated static let sheenDuration: Double = 0.7

    /// Rand der Zeichenfläche in Glyph-Einheiten (≥ `TellStateMark.drawBack` + Finne)
    private static let pad: CGFloat = 4

    nonisolated var animatableData: Double {
        get { fill }
        set { fill = newValue }
    }

    var body: some View {
        let running = sheen == -1 && sheenStart != nil && !DS.reducedMotion && !sheenFinished
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !running)) { tl in
            let s: Double? = {
                guard let sheen else { return nil }
                if sheen >= 0 { return sheen }
                guard let start = sheenStart, !DS.reducedMotion, !sheenFinished else { return nil }
                let p = tl.date.timeIntervalSince(start) / Self.sheenDuration
                return p <= 1 ? p : nil
            }()
            // Zeichenfläche ragt über die Layout-Box hinaus: der gespannte Pfeil (`.ready`) wird nie abgeschnitten
            Color.clear.frame(width: size, height: size)
                .overlay(alignment: .topLeading) {
                    Canvas { ctx, _ in
                        ctx.translateBy(x: Self.pad * size / 18, y: Self.pad * size / 18)
                        draw(&ctx, sheen: s)
                    }
                    .frame(width: (18 + 2 * Self.pad) * size / 18, height: (18 + 2 * Self.pad) * size / 18)
                    .offset(x: -Self.pad * size / 18, y: -Self.pad * size / 18)
                }
        }
        .onAppear { if sheen == -1 { sheenFinished = false; sheenStart = Date() } }
        .task(id: sheenStart) {
            guard sheenStart != nil else { return }
            try? await Task.sleep(for: .seconds(Self.sheenDuration + TellHitCanvas.settleMargin))
            if !Task.isCancelled { sheenFinished = true }
        }
        .allowsHitTesting(false)
    }

    private func draw(_ ctx: inout GraphicsContext, sheen: Double?) {
        let u = size / 18
        let apple = Path(TellMark.apple(unit: u))
        let box = apple.boundingRect
        let back = cold ? 0 : TellStateMark.drawBack
        // Pfeil (Freistellung um den Apfel wie in der Menüleiste)
        var a = ctx
        a.clip(to: apple, options: .inverse)
        a.clip(to: apple.strokedPath(StrokeStyle(lineWidth: 2.6 * u)), options: .inverse)
        let arrowInk = cold ? ink.opacity(0.45) : ink
        a.fill(Path(TellMark.arrow(unit: u, shift: back, shaftWidth: cold ? 1.3 : 1.6)), with: .color(arrowInk))
        if cold {
            ctx.stroke(apple, with: .color(ink.opacity(0.45)), lineWidth: 1.2 * u)
        } else {
            ctx.fill(apple, with: .color(ink))
            if fill > 0 {
                var v = ctx
                let h = box.height * CGFloat(min(1, fill))
                v.clip(to: Path(CGRect(x: box.minX - u, y: box.maxY - h, width: box.width + 2 * u, height: h + u)))
                v.fill(apple, with: .color(DS.vermilion))
            }
            if let sheen {
                var g = ctx
                g.clip(to: apple)
                let x = box.minX - box.width * 0.6 + box.width * 2.2 * CGFloat(sheen)
                let band = Path(CGRect(x: x, y: box.minY - u, width: box.width * 0.45, height: box.height + 2 * u))
                g.fill(band, with: .linearGradient(Gradient(colors: [.white.opacity(0), .white.opacity(0.55), .white.opacity(0)]),
                                                   startPoint: CGPoint(x: x, y: 0), endPoint: CGPoint(x: x + box.width * 0.45, y: 0)))
            }
        }
        ctx.stroke(Path(TellMark.stem(unit: u)), with: .color(cold ? ink.opacity(0.45) : (fill > 0.5 ? DS.markIvory : ink)),
                   style: StrokeStyle(lineWidth: 1.6 * u, lineCap: .round))
    }
}

/// Mikro-Animation „Eingefügt“ (≈ 0,8 s): Pfeil (Finne, Schaft, Spitze) schießt mit Bewegungsspur im 45°-Schuss von links unten heran, durchschlägt den Apfel,
/// Apfel staucht und federt nach, Ring-Puls und drei Saftspritzer, dann gleitet „Eingefügt“ herein.
/// Zeichnet über die eigene 18-pt-Box hinaus (Overlay), damit der Pfeil sichtbar aus der Pille heranfliegt.
/// Reduced Motion, feste Render-Uhr oder Offscreen-Render (kein onAppear): Endzustand.
/// Nach `TellHitCanvas.duration` hält die TimelineView an: das Endbild bleibt stehen, nichts zeichnet mit 60 fps weiter.
struct TellHitDone: View {
    var label: String = "Eingefügt"
    var font: Font = DS.pillFont
    var spacing: CGFloat = DS.pillSpacing
    var size: CGFloat = 16
    @State private var start: Date?
    @State private var finished = false
    @Environment(\.pillClock) private var clock

    var body: some View {
        let still = DS.reducedMotion || clock != nil || start == nil || finished
        TimelineView(.animation(minimumInterval: 1 / 60, paused: still)) { tl in
            let t = still ? 2 : tl.date.timeIntervalSince(start ?? tl.date)
            let p = min(1, max(0, (t - TellHitCanvas.impact + 0.04) / 0.22))
            let e = 1 - pow(1 - p, 3)
            HStack(spacing: spacing) {
                TellHitCanvas(t: t, size: size)
                Text(label).font(font).foregroundStyle(.white)
                    .opacity(e).offset(x: CGFloat(1 - e) * -8)
                    .blur(radius: CGFloat(1 - e) * 2)
            }
        }
        .onAppear { if !DS.reducedMotion && clock == nil { finished = false; start = Date() } }
        .task(id: start) {
            guard start != nil else { return }
            try? await Task.sleep(for: .seconds(TellHitCanvas.duration + TellHitCanvas.settleMargin))
            if !Task.isCancelled { finished = true }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }
}

/// Kompakte Variante ohne Text (z. B. Vorschau)
struct TellHit: View {
    var size: CGFloat = 16
    var body: some View { TellHitCanvas(t: 2, size: size) }
}

/// Ein Bild der Treffer-Animation zur Zeit `t` (s). Layout-Größe `size`², gezeichnet wird in einer größeren Fläche.
struct TellHitCanvas: View {
    var t: Double
    var size: CGFloat = 16
    /// ruhendes Signet (noch kein Audio): Apfel in gedämpftem Platin, kein Pfeil, kein Treffer
    var dormant = false
    nonisolated static let impact = 0.24
    /// Gesamtdauer der Animation (s): Text ist bei 0,42 s da, Ring-Puls bei 0,62 s, Spritzer bei 0,66 s fertig; das
    /// Nachfedern des Apfels (exp(−6,5·w)) liegt bei 1,2 s unter 0,3 %. Danach zeigen die Player das Endbild (t = 2).
    nonisolated static let duration: Double = 1.2
    /// Luft nach `duration`, bevor die TimelineView anhält
    nonisolated static let settleMargin: Double = 0.05
    /// Rest-Bewegung (Stauchen/Nachfedern) zur Zeit `t` (0…1); für den Selftest des Stopp-Zeitpunkts
    nonisolated static func residualMotion(at t: Double) -> Double {
        let w = max(0, t - impact)
        let ring = max(0, 1 - w / 0.38), splash = max(0, 1 - w / 0.42)
        let text = max(0, 1 - (t - impact + 0.04) / 0.22)
        return t < impact ? 1 : max(exp(-6.5 * w), exp(-9 * w), ring, splash, min(1, text))
    }
    /// Zeichenfläche in Glyph-Einheiten: 22 links, 6 oben/unten zusätzlich
    private static let padL: CGFloat = 22, padV: CGFloat = 6

    var body: some View {
        let u = size / 18
        Color.clear.frame(width: size, height: size)
            .overlay(alignment: .topLeading) {
                Canvas { ctx, _ in draw(&ctx, u: u) }
                    .frame(width: (18 + Self.padL) * u, height: (18 + 2 * Self.padV) * u)
                    .offset(x: -Self.padL * u, y: -Self.padV * u)
                    .allowsHitTesting(false)
            }
    }

    private func draw(_ ctx: inout GraphicsContext, u: CGFloat) {
        ctx.translateBy(x: Self.padL * u, y: Self.padV * u)
        if dormant {
            let apple = Path(TellMark.apple(unit: u))
            ctx.fill(apple, with: .color(Color(white: 0.86).opacity(0.30)))
            ctx.stroke(apple, with: .color(.white.opacity(0.28)), lineWidth: 0.6 * u)
            ctx.stroke(Path(TellMark.stem(unit: u)), with: .color(.white.opacity(0.42)), style: StrokeStyle(lineWidth: 1.6 * u, lineCap: .round))
            return
        }
        let T = Self.impact
        let fly = min(1, max(0, t / T))
        let ease = 1 - pow(1 - fly, 3)
        let shift = CGFloat(1 - ease) * 30
        let w = max(0, t - T), hit: Double = t >= T ? 1 : 0
        let decay = exp(-6.5 * w) * hit
        let applePath = Path(TellMark.apple(unit: u))
        let c = applePath.boundingRect
        // Twang: Pfeil schwingt um den Apfel
        let twang = sin(w * .pi * 16) * exp(-9 * w) * hit * 5

        func arrow(_ g: GraphicsContext, shift s: CGFloat, alpha: Double) {
            var a = g
            a.opacity = alpha
            a.clip(to: applePath, options: .inverse)
            a.clip(to: applePath.strokedPath(StrokeStyle(lineWidth: 2.6 * u)), options: .inverse)
            a.translateBy(x: c.midX, y: c.midY); a.rotate(by: .degrees(twang)); a.translateBy(x: -c.midX, y: -c.midY)
            a.fill(Path(TellMark.arrow(unit: u, shift: s)), with: .color(DS.markIvory))
        }
        if t > 0 {
            if fly < 1 {   // Bewegungsspur: zwei Geister hinter dem Pfeil
                arrow(ctx, shift: shift + 5, alpha: 0.30 * (1 - fly))
                arrow(ctx, shift: shift + 10, alpha: 0.14 * (1 - fly))
            }
            arrow(ctx, shift: shift, alpha: min(1, fly * 4))
        }
        // Ring-Puls beim Treffer
        let rp = min(1, max(0, w / 0.38))
        if hit > 0 && rp < 1 {
            let r = (7 + 5.5 * (1 - pow(1 - rp, 3))) * u
            ctx.stroke(Path(ellipseIn: CGRect(x: c.midX - r, y: c.midY - r, width: 2 * r, height: 2 * r)),
                       with: .color(DS.vermilion.opacity(0.75 * (1 - rp))), lineWidth: 1.1 * u * (1 - rp) + 0.3)
        }
        // Saftspritzer am Austritt (oben rechts)
        let dp = min(1, max(0, w / 0.42))
        if hit > 0 && dp < 1 {
            let exit = CGPoint(x: 12.5 * u, y: 5.5 * u)
            for (vx, vy, r) in [(1.0, -0.55, 1.0), (0.35, -1.0, 0.8), (1.15, 0.15, 0.7)] as [(CGFloat, CGFloat, CGFloat)] {
                let tt = CGFloat(dp) * 0.42
                let x = exit.x + vx * 26 * u * tt, y = exit.y + vy * 26 * u * tt + 40 * u * tt * tt
                let rr = r * u * CGFloat(1 - dp)
                ctx.fill(Path(ellipseIn: CGRect(x: x - rr, y: y - rr, width: 2 * rr, height: 2 * rr)),
                         with: .color(DS.vermilion.opacity(1 - dp * dp)))
            }
        }
        // Apfel: kurzes Anwachsen beim Erscheinen, Stauchung + Nachfedern beim Treffer
        let pop = min(1, max(0, t / 0.12))
        let appear = 0.82 + 0.18 * (1 - pow(1 - pop, 3))
        let wobble = sin(w * .pi * 9) * decay
        var apple = ctx
        apple.translateBy(x: c.midX, y: c.maxY)
        apple.rotate(by: .degrees(-10 * wobble))
        apple.scaleBy(x: appear * (1 + 0.12 * decay), y: appear * (1 - 0.10 * decay))
        apple.translateBy(x: -c.midX, y: -c.maxY)
        apple.fill(applePath, with: .color(DS.vermilion))
        apple.stroke(Path(TellMark.stem(unit: u)), with: .color(DS.markIvory), style: StrokeStyle(lineWidth: 1.6 * u, lineCap: .round))
    }
}
