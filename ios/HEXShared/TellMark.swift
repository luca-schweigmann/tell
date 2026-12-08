import CoreGraphics

/// Tell's mark: a whole apple (no bite) with an arrow through it, on an 18 pt grid. Drawn
/// after the app icon (Variante A, "Vermilion & Obsidian"): a full, symmetric apple with a
/// bold stem curving right, no leaf, and a 45° arrow with a sharp head top right and a
/// compact two-blade fin at the tail. Core Graphics only, so the app, the keyboard and the
/// widgets all draw the same mark.
nonisolated enum TellMark {
    private static let appleScale: CGFloat = 0.27
    private static let appleOrigin = CGPoint(x: 9 - 52 * 0.27, y: 10.6 - 53 * 0.27)

    /// Stroke widths in 18-pt units.
    static let shaftWidth: CGFloat = 1.6
    static let stemWidth: CGFloat = 1.6
    /// The stem with the same 1.3 pt gap around it, cut out of the arrow.
    static let stemGap: CGFloat = 1.6 + 2.6

    private static func p(_ x: CGFloat, _ y: CGFloat, _ u: CGFloat) -> CGPoint {
        CGPoint(x: (appleOrigin.x + x * appleScale) * u, y: (appleOrigin.y + y * appleScale) * u)
    }

    /// The apple's body on the app icon's 100-unit grid: high round shoulders, a soft dimple
    /// for the stem, full flanks and two gentle lobes at the base.
    static func apple(unit u: CGFloat) -> CGPath {
        let m = CGMutablePath()
        m.move(to: p(52, 37.8, u))
        m.addCurve(to: p(32.2, 47.0, u), control1: p(44.6, 31.6, u), control2: p(32.2, 33.4, u))
        m.addCurve(to: p(46.6, 71.2, u), control1: p(32.2, 59.6, u), control2: p(39.8, 71.2, u))
        m.addCurve(to: p(52, 69.8, u), control1: p(49.2, 71.2, u), control2: p(50.4, 69.8, u))
        m.addCurve(to: p(57.4, 71.2, u), control1: p(53.6, 69.8, u), control2: p(54.8, 71.2, u))
        m.addCurve(to: p(71.8, 47.0, u), control1: p(64.2, 71.2, u), control2: p(71.8, 59.6, u))
        m.addCurve(to: p(52, 37.8, u), control1: p(71.8, 33.4, u), control2: p(59.4, 31.6, u))
        m.closeSubpath()
        return m
    }

    /// The stem: rises from the dimple and bends boldly to the right.
    static func stem(unit u: CGFloat) -> CGPath {
        let m = CGMutablePath()
        m.move(to: p(51.4, 39.0, u))
        m.addCurve(to: p(56.8, 29.8, u), control1: p(51.0, 34.0, u), control2: p(52.8, 30.6, u))
        return m
    }

    /// The arrow's tail, bottom left: the back end of the fin.
    private static let tail = CGPoint(x: 1.6, y: 16.4)

    /// The shaft at 45°, from inside the fin (its round cap hidden) into the head.
    static func shaft(unit u: CGFloat) -> (CGPoint, CGPoint) {
        (CGPoint(x: 2.2 * u, y: 15.8 * u), CGPoint(x: 14.6 * u, y: 3.4 * u))
    }

    /// The sharp triangular head, its tip in the top right corner, the back cut in a shallow
    /// notch so it reads as two barbs.
    static func head(unit u: CGFloat) -> CGPath {
        let m = CGMutablePath()
        m.addLines(between: [
            CGPoint(x: 16.9 * u, y: 1.1 * u), CGPoint(x: 11.5 * u, y: 1.8 * u),
            CGPoint(x: 13.7 * u, y: 4.3 * u), CGPoint(x: 16.2 * u, y: 6.5 * u),
        ])
        m.closeSubpath()
        return m
    }

    /// The fin at the tail: two compact blades, one each side of the shaft, swept back.
    static func fletching(unit u: CGFloat) -> CGPath {
        let r = 1 / 2.squareRoot()
        // `s` runs along the shaft towards the head, `w` out to one side.
        func at(_ s: CGFloat, _ w: CGFloat) -> CGPoint {
            CGPoint(x: (tail.x + (s + w) * r) * u, y: (tail.y + (w - s) * r) * u)
        }
        let m = CGMutablePath()
        for side: CGFloat in [-1, 1] {
            m.addLines(between: [at(0, 0), at(2.7, 0), at(1.6, 1.35 * side), at(-0.5, 1.35 * side)])
            m.closeSubpath()
        }
        return m
    }

    /// How far the arrow sits back while the bow is drawn ("Bereit"), in 18-pt units along
    /// the shaft. At 18 pt that is 2 pt, at 56 pt about 6 pt.
    static let retract: CGFloat = 2

    /// The arrow's offset for `pull` (0 = through the apple, 1 = drawn back), in `unit` boxes.
    static func arrowOffset(pull: CGFloat, unit u: CGFloat) -> CGSize {
        let d = retract * pull * u / 2.squareRoot()
        return CGSize(width: -d, height: d)
    }

    /// Draws the mark into an 18 × 18 `unit` box, top-left origin: the arrow (shaft, head, fin)
    /// with a 1.3 pt gap around the apple and stem, then the apple and its stem. `outline` draws the apple as a ring
    /// (Tell asleep); `pull` draws the arrow back (Tell ready); `stem` overrides the stem colour (default: `ink`).
    static func draw(in ctx: CGContext, unit u: CGFloat, ink: CGColor, apple appleColor: CGColor, stem stemColor: CGColor? = nil, outline: Bool = false, pull: CGFloat = 0) {
        ctx.saveGState()
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        let (a, b) = shaft(unit: u)
        let offset = arrowOffset(pull: pull, unit: u)
        ctx.saveGState()
        ctx.translateBy(x: offset.width, y: offset.height)
        ctx.setStrokeColor(ink)
        ctx.setFillColor(ink)
        ctx.setLineWidth(shaftWidth * u)
        ctx.setLineCap(.round)
        ctx.move(to: a)
        ctx.addLine(to: b)
        ctx.strokePath()
        ctx.addPath(head(unit: u))
        ctx.addPath(fletching(unit: u))
        ctx.fillPath()
        ctx.restoreGState()
        ctx.setBlendMode(.clear)
        ctx.addPath(apple(unit: u))
        ctx.fillPath()
        ctx.setLineWidth(2.6 * u)
        ctx.setLineCap(.round)
        ctx.addPath(apple(unit: u))
        ctx.strokePath()
        ctx.setLineWidth(stemGap * u)
        ctx.addPath(stem(unit: u))
        ctx.strokePath()
        ctx.setBlendMode(.normal)
        if outline {
            ctx.setStrokeColor(appleColor)
            ctx.setLineWidth(1.4 * u)
            ctx.addPath(apple(unit: u))
            ctx.strokePath()
        } else {
            ctx.setFillColor(appleColor)
            ctx.addPath(apple(unit: u))
            ctx.fillPath()
        }
        ctx.setStrokeColor(stemColor ?? ink)
        ctx.setLineWidth(stemWidth * u)
        ctx.setLineCap(.round)
        ctx.addPath(stem(unit: u))
        ctx.strokePath()
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }
}

/// The one state system on every surface (Fable T1, "Der Apfel ist der Zustand"): app hero,
/// mini capsule, keyboard key, voice bar, Live Activity and Dynamic Island.
nonisolated enum TellMarkState: String, Codable, Equatable, Sendable {
    /// Tell sleeps, the microphone is cold: the apple as an outline, ink at 45 %.
    case cold
    /// Waiting for the first audio block. Filled
    /// apple in ink, arrow drawn back.
    case ready
    /// Audio is arriving (from the first real PCM block on): the apple in vermilion,
    /// breathing with the smoothed level.
    case listening
    /// The text is in: the arrow flies through and the apple springs. Never a green tick.
    case hit

    var isOutline: Bool { self == .cold }
    var isVermilion: Bool { self == .listening }
    /// Ink opacity: only the sleeping mark is dimmed.
    var inkOpacity: Double { self == .cold ? 0.45 : 1 }
    /// The arrow's pull: drawn back only while ready.
    var pull: CGFloat { self == .ready ? 1 : 0 }

    var accessibilityLabel: String {
        switch self {
        case .cold: "Tell schläft"
        case .ready: "Tell ist bereit"
        case .listening: "Tell hört zu"
        case .hit: "Eingefügt"
        }
    }
}

/// The breath: the apple's scale follows the voice, smoothed like the level bars (fast up,
/// slow down), between 1.00 and 1.06. It moves only when a level arrives, never on a clock:
/// silence means a still apple.
nonisolated struct MarkBreath: Equatable, Sendable {
    static let maxGrowth: CGFloat = 0.06
    /// Share of the gap closed per block: rising quickly, falling slowly.
    static let attack: Float = 0.55
    static let release: Float = 0.18

    private(set) var smoothed: Float = 0

    /// Feeds one level (0…1) and returns the apple's new scale.
    @discardableResult
    mutating func push(_ level: Float) -> CGFloat {
        let target = min(1, max(0, level))
        let k = target > smoothed ? Self.attack : Self.release
        smoothed += (target - smoothed) * k
        return scale
    }

    var scale: CGFloat { 1 + Self.maxGrowth * CGFloat(smoothed) }

    mutating func reset() { smoothed = 0 }
}

/// What the voice bar's mark shows while dictating (DESIGN.md D-008: never a red dot). The
/// mark only turns red once the first real audio block arrived, so it never claims to listen
/// while the microphone is still opening.
nonisolated enum RecordingMark: Equatable, Sendable {
    /// Not dictating: no mark.
    case hidden
    /// Recording has started, no audio yet: the filled apple in ink, still ("Bereit").
    case waiting
    /// Audio is arriving: the vermilion apple, breathing with the voice.
    case live

    /// A level from a real audio block. A digital-zero block (a muted or unplugged input)
    /// isn't one.
    static func isRealAudio(_ level: Float) -> Bool { level > 0.001 }

    static func state(recording: Bool, heardAudio: Bool) -> RecordingMark {
        guard recording else { return .hidden }
        return heardAudio ? .live : .waiting
    }

    /// The mark's scale for a level: rests at 1, grows at most 6 % for loud speech.
    static func scale(for level: Float) -> CGFloat {
        1 + MarkBreath.maxGrowth * CGFloat(min(1, max(0, level)))
    }

    var markState: TellMarkState {
        switch self {
        case .hidden: .cold
        case .waiting: .ready
        case .live: .listening
        }
    }
}
