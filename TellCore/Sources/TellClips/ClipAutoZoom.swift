import CoreGraphics
import Foundation

/// Kritisch gedämpfte Feder (ohne Überschwingen): Sprungantwort und kausaler Filter.
public enum ClipSpring {
    /// Anteil eines Sprungs, der nach `t` Sekunden erreicht ist (0…1), Eigenfrequenz `omega` (rad/s)
    public static func step(_ t: Double, omega: Double) -> Double {
        guard t > 0 else { return 0 }
        let x = omega * t
        return 1 - (1 + x) * exp(-x)
    }
}

/// Auto-Zoom auf Mausklicks für den Export: Kamerafahrt auf die Klickstelle, halten, weich zurück.
/// Lineare Überlagerung von Federsprüngen: Zoom und Fokus sind stetig, ohne Ruck und ohne Überschwingen,
/// und für jedes Bild unabhängig berechenbar (Export kann jede Zeit direkt abfragen).
public struct ClipAutoZoomPlan: Sendable, Equatable {
    public struct Segment: Sendable, Equatable {
        public var start: Double
        public var end: Double
        public var center: CGPoint
    }

    public static let zoomFactor: CGFloat = 1.8
    /// Fahrt beginnt kurz vor dem Klick (der Export kennt die Zukunft)
    public static let leadIn: Double = 0.35
    /// so lange bleibt der Zoom nach dem letzten Klick stehen
    public static let hold: Double = 1.6
    /// Läge zwischen Rausfahren und nächstem Reinfahren weniger als das, bleibt der Zoom stehen und der Fokus gleitet
    /// (kein Pumpen). Segmente überlappen so nie: der Faktor bleibt immer zwischen 1 und `zoomFactor`.
    public static let mergeGap: Double = 0.8
    /// Federsteifigkeit: ~95 % nach rund 0,55 s
    public static let omega: Double = 8.5

    public let segments: [Segment]
    public let duration: Double

    public init(clicks: [ClickEvent], duration: Double) {
        self.duration = duration
        let usable = clicks.filter { $0.button == .left && $0.isInsideCanvas && $0.time >= 0 && $0.time <= duration }
            .sorted { $0.time < $1.time }
        var segs: [Segment] = []
        var focusChanges: [(time: Double, point: CGPoint)] = []
        for c in usable {
            if var last = segs.last, c.time - Self.leadIn <= last.end + Self.mergeGap {
                last.end = c.time + Self.hold
                segs[segs.count - 1] = last
            } else {
                segs.append(Segment(start: max(0, c.time - Self.leadIn), end: c.time + Self.hold, center: c.point))
            }
            focusChanges.append((max(0, c.time - Self.leadIn), c.point))
        }
        segments = segs
        self.focusChanges = focusChanges
    }

    private let focusChanges: [(time: Double, point: CGPoint)]

    public static func == (a: ClipAutoZoomPlan, b: ClipAutoZoomPlan) -> Bool {
        a.segments == b.segments && a.duration == b.duration
    }

    /// Zoomfaktor (≥ 1) zur Zeit t
    public func scale(at t: Double) -> CGFloat {
        var s = 1.0
        for seg in segments {
            s += Double(Self.zoomFactor - 1) * (ClipSpring.step(t - seg.start, omega: Self.omega) - ClipSpring.step(t - seg.end, omega: Self.omega))
        }
        return CGFloat(max(1, s))
    }

    /// Fokuspunkt (normiert) zur Zeit t: gleitet von Klick zu Klick
    public func focus(at t: Double) -> CGPoint {
        guard let first = focusChanges.first else { return CGPoint(x: 0.5, y: 0.5) }
        var x = Double(first.point.x), y = Double(first.point.y)
        for i in 1..<max(1, focusChanges.count) where i < focusChanges.count {
            let prev = focusChanges[i - 1].point, cur = focusChanges[i]
            let k = ClipSpring.step(t - cur.time, omega: Self.omega)
            x += Double(cur.point.x - prev.x) * k
            y += Double(cur.point.y - prev.y) * k
        }
        return CGPoint(x: x, y: y)
    }

    /// Ausschnitt der Ausgabe (Pixel, oben links), der zur Zeit t auf die volle Fläche vergrößert wird.
    /// Bleibt immer ganz im Bild; bei Faktor 1 ist es exakt die ganze Fläche.
    public func cropRect(at t: Double, canvas: CGSize) -> CGRect {
        let s = scale(at: t)
        let full = CGRect(origin: .zero, size: canvas)
        guard s > 1.0005 else { return full }
        let w = canvas.width / s, h = canvas.height / s
        let f = focus(at: t)
        var x = f.x * canvas.width - w / 2, y = f.y * canvas.height - h / 2
        x = min(max(0, x), canvas.width - w)
        y = min(max(0, y), canvas.height - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    public var isEmpty: Bool { segments.isEmpty }
}

/// Geglätteter Mauszeiger: kausaler, kritisch gedämpfter Filter über die Cursor-Spur (läuft auch live mit).
public struct ClipSmoothCursor: Sendable {
    public static let omega: Double = 18
    private var position: CGPoint?
    private var velocity = CGVector(dx: 0, dy: 0)
    private var lastTime: Double?

    public init() {}

    /// Nächste Position, wenn das Ziel zur Zeit t bei `target` liegt
    public mutating func advance(to target: CGPoint, at t: Double) -> CGPoint {
        guard let p = position, let last = lastTime else {
            position = target
            lastTime = t
            return target
        }
        var dt = t - last
        lastTime = t
        guard dt > 0 else { return p }
        var pos = p, vel = velocity
        let w = Self.omega
        // in kleinen Schritten integrieren, stabil auch bei Rucklern
        while dt > 0 {
            let h = min(dt, 1.0 / 240)
            let ax = w * w * Double(target.x - pos.x) - 2 * w * Double(vel.dx)
            let ay = w * w * Double(target.y - pos.y) - 2 * w * Double(vel.dy)
            vel.dx += CGFloat(ax * h)
            vel.dy += CGFloat(ay * h)
            pos.x += vel.dx * CGFloat(h)
            pos.y += vel.dy * CGFloat(h)
            dt -= h
        }
        position = pos
        velocity = vel
        return pos
    }

    /// Ganze Spur geglättet abtasten (für Export und Tests)
    public static func smoothed(_ samples: [CursorSample], at times: [Double]) -> [CGPoint] {
        var filter = ClipSmoothCursor()
        var idx = 0
        var out: [CGPoint] = []
        guard let first = samples.first else { return times.map { _ in CGPoint(x: 0.5, y: 0.5) } }
        var target = first.point
        for t in times {
            while idx < samples.count, samples[idx].time <= t { target = samples[idx].point; idx += 1 }
            out.append(filter.advance(to: target, at: t))
        }
        return out
    }
}
