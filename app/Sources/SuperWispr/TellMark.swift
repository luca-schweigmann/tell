import CoreGraphics

/// Tell C. The source paths use the 32 × 32 SVG grid. Callers pass one eighteenth
/// of the logical side, independent of screen scale and breathing transforms.
nonisolated enum TellMark {
    /// Signal Vermilion light (#D63A24); dunkle Flächen bekommen den adaptiven Wert über `DS.vermilionNS`.
    static let red = CGColor(srgbRed: 0xD6/255, green: 0x3A/255, blue: 0x24/255, alpha: 1)
    static let light = CGColor(srgbRed: 244/255, green: 239/255, blue: 230/255, alpha: 1)
    private static func small(_ u: CGFloat) -> Bool { u * 18 <= 20 }
    private static func scaled(_ path: Frozen, _ u: CGFloat) -> CGPath {
        var t = CGAffineTransform(scaleX: u * 18/32, y: u * 18/32)
        return path.path.copy(using: &t)!
    }

    // design/tell-mark/C. Only immutable copies escape the builders. CGPath itself
    // has no Sendable conformance, as CGMutablePath is a subclass.
    private struct Frozen: @unchecked Sendable {
        let path: CGPath
        init(_ builder: (CGMutablePath) -> Void) {
            let buffer = CGMutablePath()
            builder(buffer)
            path = buffer.copy()!
        }
    }

    private static let smallWindow = Frozen { p in
        p.move(to: CGPoint(x: -32, y: -14.8))
        p.addLine(to: CGPoint(x: 46.8, y: 64))
        p.addLine(to: CGPoint(x: -32, y: 64))
        p.closeSubpath()
        p.move(to: CGPoint(x: -15.7, y: -32))
        p.addLine(to: CGPoint(x: 64, y: -32))
        p.addLine(to: CGPoint(x: 64, y: 47.7))
        p.closeSubpath()
    }

    private static let largeWindow = Frozen { p in
        p.move(to: CGPoint(x: -32, y: -15.3))
        p.addLine(to: CGPoint(x: 47.3, y: 64))
        p.addLine(to: CGPoint(x: -32, y: 64))
        p.closeSubpath()
        p.move(to: CGPoint(x: -16.7, y: -32))
        p.addLine(to: CGPoint(x: 64, y: -32))
        p.addLine(to: CGPoint(x: 64, y: 48.7))
        p.closeSubpath()
    }

    private static let smallArrow = Frozen { p in
        p.move(to: CGPoint(x: 31.8, y: 0.2))
        p.addLine(to: CGPoint(x: 29.8, y: 8.6))
        p.addLine(to: CGPoint(x: 28.1, y: 5.5))
        p.addLine(to: CGPoint(x: 6.1, y: 27.5))
        p.addQuadCurve(to: CGPoint(x: 2.95, y: 31.85), control: CGPoint(x: 6.1, y: 30.3))
        p.addLine(to: CGPoint(x: 3.5, y: 28.5))
        p.addLine(to: CGPoint(x: 0.15, y: 29.05))
        p.addQuadCurve(to: CGPoint(x: 4.5, y: 25.9), control: CGPoint(x: 1.7, y: 25.9))
        p.addLine(to: CGPoint(x: 26.5, y: 3.9))
        p.addLine(to: CGPoint(x: 23.4, y: 2.2))
        p.closeSubpath()
    }

    private static let largeArrow = Frozen { p in
        p.move(to: CGPoint(x: 31.85, y: 0.15))
        p.addLine(to: CGPoint(x: 29.6, y: 8.3))
        p.addLine(to: CGPoint(x: 28.4, y: 5))
        p.addLine(to: CGPoint(x: 6, y: 27.4))
        p.addQuadCurve(to: CGPoint(x: 2.95, y: 31.85), control: CGPoint(x: 6, y: 30.4))
        p.addLine(to: CGPoint(x: 3.45, y: 28.55))
        p.addLine(to: CGPoint(x: 0.15, y: 29.05))
        p.addQuadCurve(to: CGPoint(x: 4.6, y: 26), control: CGPoint(x: 1.6, y: 26))
        p.addLine(to: CGPoint(x: 27, y: 3.6))
        p.addLine(to: CGPoint(x: 23.7, y: 2.4))
        p.closeSubpath()
        p.move(to: CGPoint(x: 26.8, y: 3.1))
        p.addLine(to: CGPoint(x: 30.25, y: 1.75))
        p.addLine(to: CGPoint(x: 28.2, y: 3.95))
        p.closeSubpath()
    }

    private static let stemPath = Frozen { p in
        p.move(to: CGPoint(x: 14.5, y: 8.35))
        p.addCurve(to: CGPoint(x: 19.15, y: 1.1), control1: CGPoint(x: 13.8, y: 5.4), control2: CGPoint(x: 15.9, y: 2.1))
        p.addLine(to: CGPoint(x: 20, y: 3.6))
        p.addQuadCurve(to: CGPoint(x: 16.5, y: 8.35), control: CGPoint(x: 16.55, y: 5.1))
        p.addQuadCurve(to: CGPoint(x: 14.5, y: 8.35), control: CGPoint(x: 15.5, y: 8.8))
        p.closeSubpath()
    }

    private static let fruit = Frozen { p in
        p.move(to: CGPoint(x: 15.5, y: 10.4))
        p.addCurve(to: CGPoint(x: 10.75, y: 8.55), control1: CGPoint(x: 13.75, y: 10.4), control2: CGPoint(x: 12.85, y: 8.55))
        p.addCurve(to: CGPoint(x: 5.25, y: 15.7), control1: CGPoint(x: 7.4, y: 8.55), control2: CGPoint(x: 5, y: 11.5))
        p.addCurve(to: CGPoint(x: 12.65, y: 26.6), control1: CGPoint(x: 5.5, y: 20.25), control2: CGPoint(x: 9.35, y: 26.6))
        p.addCurve(to: CGPoint(x: 15.5, y: 25.8), control1: CGPoint(x: 13.85, y: 26.6), control2: CGPoint(x: 14.45, y: 25.8))
        p.addCurve(to: CGPoint(x: 18.35, y: 26.6), control1: CGPoint(x: 16.55, y: 25.8), control2: CGPoint(x: 17.15, y: 26.6))
        p.addCurve(to: CGPoint(x: 25.75, y: 15.7), control1: CGPoint(x: 21.65, y: 26.6), control2: CGPoint(x: 25.5, y: 20.25))
        p.addCurve(to: CGPoint(x: 20.25, y: 8.55), control1: CGPoint(x: 26, y: 11.5), control2: CGPoint(x: 23.6, y: 8.55))
        p.addCurve(to: CGPoint(x: 15.5, y: 10.4), control1: CGPoint(x: 18.15, y: 8.55), control2: CGPoint(x: 17.25, y: 10.4))
        p.closeSubpath()
    }

    private static let highlight = Frozen { p in
        p.move(to: CGPoint(x: 8, y: 16.9))
        p.addCurve(to: CGPoint(x: 10.9, y: 11.25), control1: CGPoint(x: 7.15, y: 14.35), control2: CGPoint(x: 8.25, y: 11.25))
        p.addCurve(to: CGPoint(x: 11.28, y: 12.86), control1: CGPoint(x: 12.1, y: 11.25), control2: CGPoint(x: 12.36, y: 12.5))
        p.addQuadCurve(to: CGPoint(x: 8.8, y: 16.8), control: CGPoint(x: 9.42, y: 13.52))
        p.addQuadCurve(to: CGPoint(x: 8, y: 16.9), control: CGPoint(x: 8.45, y: 17.7))
        p.closeSubpath()
    }

    private static let smallOutline = Frozen { p in
        p.move(to: CGPoint(x: 15.5, y: 11.181))
        p.addCurve(to: CGPoint(x: 11.273, y: 9.535), control1: CGPoint(x: 13.942, y: 11.181), control2: CGPoint(x: 13.142, y: 9.535))
        p.addCurve(to: CGPoint(x: 6.377, y: 15.898), control1: CGPoint(x: 8.291, y: 9.535), control2: CGPoint(x: 6.155, y: 12.16))
        p.addCurve(to: CGPoint(x: 12.963, y: 25.599), control1: CGPoint(x: 6.6, y: 19.948), control2: CGPoint(x: 10.026, y: 25.599))
        p.addCurve(to: CGPoint(x: 15.5, y: 24.887), control1: CGPoint(x: 14.031, y: 25.599), control2: CGPoint(x: 14.566, y: 24.887))
        p.addCurve(to: CGPoint(x: 18.037, y: 25.599), control1: CGPoint(x: 16.434, y: 24.887), control2: CGPoint(x: 16.968, y: 25.599))
        p.addCurve(to: CGPoint(x: 24.623, y: 15.898), control1: CGPoint(x: 20.973, y: 25.599), control2: CGPoint(x: 24.4, y: 19.948))
        p.addCurve(to: CGPoint(x: 19.727, y: 9.535), control1: CGPoint(x: 24.845, y: 12.16), control2: CGPoint(x: 22.709, y: 9.535))
        p.addCurve(to: CGPoint(x: 15.5, y: 11.181), control1: CGPoint(x: 17.858, y: 9.535), control2: CGPoint(x: 17.058, y: 11.181))
        p.closeSubpath()
    }

    private static let largeOutline = Frozen { p in
        p.move(to: CGPoint(x: 15.5, y: 11.003))
        p.addCurve(to: CGPoint(x: 11.154, y: 9.311), control1: CGPoint(x: 13.899, y: 11.003), control2: CGPoint(x: 13.075, y: 9.311))
        p.addCurve(to: CGPoint(x: 6.121, y: 15.853), control1: CGPoint(x: 8.088, y: 9.311), control2: CGPoint(x: 5.893, y: 12.01))
        p.addCurve(to: CGPoint(x: 12.892, y: 25.827), control1: CGPoint(x: 6.35, y: 20.016), control2: CGPoint(x: 9.873, y: 25.827))
        p.addCurve(to: CGPoint(x: 15.5, y: 25.095), control1: CGPoint(x: 13.99, y: 25.827), control2: CGPoint(x: 14.539, y: 25.095))
        p.addCurve(to: CGPoint(x: 18.108, y: 25.827), control1: CGPoint(x: 16.461, y: 25.095), control2: CGPoint(x: 17.01, y: 25.827))
        p.addCurve(to: CGPoint(x: 24.879, y: 15.853), control1: CGPoint(x: 21.127, y: 25.827), control2: CGPoint(x: 24.65, y: 20.016))
        p.addCurve(to: CGPoint(x: 19.846, y: 9.311), control1: CGPoint(x: 25.108, y: 12.01), control2: CGPoint(x: 22.912, y: 9.311))
        p.addCurve(to: CGPoint(x: 15.5, y: 11.003), control1: CGPoint(x: 17.925, y: 9.311), control2: CGPoint(x: 17.101, y: 11.003))
        p.closeSubpath()
    }

    static func apple(unit u: CGFloat) -> CGPath { scaled(fruit, u) }
    static func stem(unit u: CGFloat) -> CGPath { scaled(stemPath, u) }
    static func glint(unit u: CGFloat) -> CGPath { scaled(highlight, u) }
    static func window(unit u: CGFloat) -> CGPath { scaled(small(u) ? smallWindow : largeWindow, u) }
    static func contour(unit u: CGFloat) -> CGPath { scaled(small(u) ? smallOutline : largeOutline, u) }
    static func stroke(unit u: CGFloat) -> CGFloat { (small(u) ? 2 : 1.55) * u * 18/32 }
    static func arrow(unit u: CGFloat, shift: CGFloat = 0) -> CGPath {
        let amount = shift * u / CGFloat(2).squareRoot()
        var t = CGAffineTransform(translationX: -amount, y: amount).scaledBy(x: u * 18/32, y: u * 18/32)
        return (small(u) ? smallArrow : largeArrow).path.copy(using: &t)!
    }

    static func drawOutline(in ctx: CGContext, unit u: CGFloat, ink: CGColor) {
        draw(in: ctx, unit: u, ink: ink, apple: ink, outline: true)
    }

    static func draw(in ctx: CGContext, unit u: CGFloat, ink: CGColor, apple color: CGColor,
                     stem stemColor: CGColor? = nil, outline: Bool = false) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.saveGState()
        ctx.addPath(window(unit: u))
        ctx.clip()
        ctx.setFillColor(ink)
        ctx.addPath(arrow(unit: u))
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()
        ctx.setFillColor(stemColor ?? ink)
        ctx.addPath(stem(unit: u))
        ctx.fillPath()
        if outline {
            ctx.setStrokeColor(ink)
            ctx.setLineWidth(stroke(unit: u))
            ctx.addPath(contour(unit: u))
            ctx.strokePath()
        } else {
            ctx.addPath(apple(unit: u))
            if color == ink {
                ctx.setFillColor(ink)
                ctx.addPath(glint(unit: u))
                ctx.fillPath(using: .evenOdd)
            } else {
                ctx.setFillColor(color)
                ctx.fillPath()
                ctx.setFillColor(light)
                ctx.addPath(glint(unit: u))
                ctx.fillPath()
            }
        }
    }
}

#if os(macOS)
import AppKit
import SwiftUI

/// Zustände des Tell-Apfels (T1, D-008, D-009): **Der Apfel ist der Zustand.** Ein Zeichen trägt jeden Zustand auf
/// jeder Fläche (Menüleiste, Diktat-Pille, App-Shot-Pille, Meeting-Kopf, Call-Hinweis). Kein roter Punkt, kein
/// Spinner, kein grünes Häkchen daneben.
enum TellMarkState: Equatable, Sendable {
    /// Umriss, Elfenbein 45 %: Tell schläft, Mikro kalt
    case cold
    /// Gefüllt in Schriftfarbe. Taste unten, noch kein echtes Audio.
    case ready
    /// Vermilion, füllt sich in 120 ms von unten, atmet mit dem geglätteten Pegel (1,00 bis 1,06): Audio kommt an
    case listening
    /// Platinfarbene Textzeilen mit einmaligem Glanz (nur wenn Umwandeln ≥ 250 ms dauert)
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

    nonisolated static func breath(_ level: Float) -> CGFloat { 1 + 0.06 * CGFloat(min(1, max(0, level))) }

    private var ink: Color {
        if onDark { return DS.markIvory }
        return scheme == .dark ? DS.markIvory : Color.primary
    }

    var body: some View {
        Group {
            switch state {
            case .hit:
                // Treffer: Apfel in Signal-Vermilion, Pfeil/Ring in der Schriftfarbe der Fläche (nie Elfenbein auf hellem Glas)
                if let clock { TellHitCanvas(t: clock, size: size, ink: ink, apple: DS.vermilion) } else { TellHitPlayer(size: size, ink: ink, apple: DS.vermilion) }
            default:
                TellMarkCanvas(fill: state == .listening ? 1 : 0,
                               cold: state == .cold, ink: ink, size: size,
                               sheen: state == .processing ? (clock.map { min(1, $0 / TellMarkCanvas.sheenDuration) } ?? -1) : nil)
                    .animation(DS.Motion.respecting(.easeOut(duration: 0.12)), value: state)
                    .scaleEffect(state == .listening && !DS.reducedMotion ? Self.breath(level) : 1, anchor: .center)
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
    var ink: Color = DS.markIvory
    var apple: Color? = nil
    @State private var start: Date?
    @State private var finished = false
    var body: some View {
        let still = DS.reducedMotion || start == nil || finished
        TimelineView(.animation(minimumInterval: 1 / 60, paused: still)) { tl in
            let t = still ? 2 : tl.date.timeIntervalSince(start ?? tl.date)
            TellHitCanvas(t: min(2, t), size: size, ink: ink, apple: apple)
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

    /// Rand der Zeichenfläche in Glyph-Einheiten.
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
            // Die Welle darf beim Einblenden über die Box hinausragen.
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
        if self.sheen != nil {
            // Lesbare Silhouette auch ohne Bewegung oder Farbe.
            for row in 0..<3 {
                let width: CGFloat = row == 2 ? 9 : 15
                let rect = CGRect(x: 1.5 * u, y: CGFloat(3 + 5 * row) * u, width: width * u, height: 2 * u)
                let light = sheen.map { max(0, 1 - abs($0 * 4 - Double(row + 1))) } ?? 0
                ctx.fill(Path(roundedRect: rect, cornerRadius: u), with: .color(ink.opacity(0.72 + light * 0.28)))
            }
            return
        }
        let apple = Path(TellMark.apple(unit: u))
        let box = apple.boundingRect
        var arrow = ctx
        arrow.clip(to: Path(TellMark.window(unit: u)))
        let tone = cold ? ink.opacity(0.45) : ink
        arrow.fill(Path(TellMark.arrow(unit: u)), with: .color(tone), style: FillStyle(eoFill: true))
        ctx.fill(Path(TellMark.stem(unit: u)), with: .color(tone))
        if cold {
            ctx.stroke(Path(TellMark.contour(unit: u)), with: .color(tone), lineWidth: TellMark.stroke(unit: u))
        } else {
            var mono = apple
            mono.addPath(Path(TellMark.glint(unit: u)))
            ctx.fill(mono, with: .color(ink), style: FillStyle(eoFill: true))
            if fill > 0 {
                var v = ctx
                let h = box.height * CGFloat(min(1, fill))
                v.clip(to: Path(CGRect(x: box.minX - u, y: box.maxY - h, width: box.width + 2 * u, height: h + u)))
                v.fill(apple, with: .color(DS.vermilion))
                v.fill(Path(TellMark.glint(unit: u)), with: .color(Color(cgColor: TellMark.light)))
            }
        }
    }
}

/// Mikro-Animation „Eingefügt“ (≈ 0,8 s): Pfeil (Finne, Schaft, Spitze) schießt mit Bewegungsspur im 45°-Schuss von links unten heran, durchschlägt den Apfel,
/// Apfel staucht und federt nach, Ring-Puls und drei Saftspritzer, dann gleitet „Eingefügt“ herein.
/// Zeichnet über die eigene 18-pt-Box hinaus (Overlay), damit der Pfeil sichtbar aus der Pille heranfliegt.
/// Reduced Motion, feste Render-Uhr oder Offscreen-Render (kein onAppear): Endzustand.
/// Nach `TellHitCanvas.duration` hält die TimelineView an: das Endbild bleibt stehen, nichts zeichnet mit 60 fps weiter.
struct TellHitDone: View {
    @Environment(\.glassPill) private var glass
    var label: String = "Eingefügt"
    var font: Font = DS.pillFont
    var spacing: CGFloat = DS.pillSpacing
    var size: CGFloat = 16
    @State private var start: Date?
    @State private var finished = false
    @Environment(\.pillClock) private var clock

    var body: some View {
        if glass {
            HStack(spacing: spacing) {
                TellLogo(size: size, accent: true)
                Text(label).font(font).foregroundStyle(.primary)
            }
        } else {
            legacy
        }
    }

    @ViewBuilder private var legacy: some View {
        let still = DS.reducedMotion || clock != nil || start == nil || finished
        TimelineView(.animation(minimumInterval: 1 / 60, paused: still)) { tl in
            let t = clock ?? (still ? 2 : tl.date.timeIntervalSince(start ?? tl.date))
            HStack(spacing: spacing) {
                TellHitCanvas(t: t, size: size, apple: DS.vermilion)
                // 0 ms Textfreigabe: die Bestätigung steht sofort, der Pfeil trifft daneben ein.
                Text(label).font(font).foregroundStyle(.white)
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
    var ink: Color = DS.markIvory
    /// Füllung des Apfels; nil = `ink`. Der Treffer nutzt Signal-Vermilion, damit er auf jeder Fläche klar steht.
    var apple: Color? = nil
    /// Treffer sitzt nach 60 ms, die sichtbare Bestätigung schließt in 150 ms ab (`DS.Motion.hitDuration`).
    nonisolated static let impact = 0.06
    /// Gesamtdauer des weichen Nachfederns (s), falls die Pille stehen bleibt; im Alltag blendet sie nach 150 ms aus.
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
            ctx.stroke(Path(TellMark.contour(unit: u)), with: .color(ink.opacity(0.45)), lineWidth: TellMark.stroke(unit: u))
            ctx.fill(Path(TellMark.stem(unit: u)), with: .color(ink.opacity(0.45)))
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
            a.clip(to: Path(TellMark.window(unit: u)))
            a.translateBy(x: c.midX, y: c.midY); a.rotate(by: .degrees(twang)); a.translateBy(x: -c.midX, y: -c.midY)
            a.fill(Path(TellMark.arrow(unit: u, shift: s)), with: .color(ink), style: FillStyle(eoFill: true))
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
                       with: .color(ink.opacity(0.75 * (1 - rp))), lineWidth: 1.1 * u * (1 - rp) + 0.3)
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
                         with: .color(ink.opacity(1 - dp * dp)))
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
        var body = applePath
        body.addPath(Path(TellMark.glint(unit: u)))
        apple.fill(body, with: .color(self.apple ?? ink), style: FillStyle(eoFill: true))
        apple.fill(Path(TellMark.stem(unit: u)), with: .color(ink))
    }
}

#endif
