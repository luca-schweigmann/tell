import CoreGraphics
import Foundation

/// Webcam-Videobox: Größe, Form, Position (normiert), Vollbild. Reine Geometrie, gleiche Werte für Bildschirm-Vorschau
/// und Compositor. Koordinaten der Ausgabefläche in Pixeln, Ursprung oben links.
public struct CameraBoxLayout: Codable, Sendable, Equatable {
    public enum Size: String, Codable, Sendable, CaseIterable, Identifiable {
        case small, medium, large
        public var id: String { rawValue }
        /// Anteil an der kurzen Seite der Ausgabe
        public var fraction: CGFloat {
            switch self {
            case .small: 0.20
            case .medium: 0.28
            case .large: 0.40
            }
        }
        public var title: String {
            switch self {
            case .small: "Klein"
            case .medium: "Mittel"
            case .large: "Groß"
            }
        }
        public var next: Size {
            switch self {
            case .small: .medium
            case .medium: .large
            case .large: .small
            }
        }
    }

    public enum Shape: String, Codable, Sendable, CaseIterable, Identifiable {
        case circle, roundedRect
        public var id: String { rawValue }
        public var title: String { self == .circle ? "Rund" : "Rechteck" }
    }

    public var size: Size
    public var shape: Shape
    /// Mittelpunkt normiert (0…1, oben links). Bleibt beim Größenwechsel stehen, wird bei Bedarf in die Fläche geschoben.
    public var center: CGPoint
    public var fullscreen: Bool

    /// Abstand zum Rand, Anteil an der kurzen Seite
    public static let marginFraction: CGFloat = 0.035
    /// Seitenverhältnis des Rechtecks (Breite : Höhe)
    public static let rectAspect: CGFloat = 4.0 / 3.0
    /// Ecke des Rechtecks im Verhältnis zur Höhe
    public static let rectCornerFraction: CGFloat = 0.16

    public init(size: Size = .medium, shape: Shape = .circle, center: CGPoint = CGPoint(x: 0.12, y: 0.82), fullscreen: Bool = false) {
        self.size = size
        self.shape = shape
        self.center = center
        self.fullscreen = fullscreen
    }

    /// Loom-Standard: unten links in der Ecke
    public static func cornered(size: Size = .medium, shape: Shape = .circle, canvas: CGSize) -> CameraBoxLayout {
        var l = CameraBoxLayout(size: size, shape: shape, center: CGPoint(x: 0, y: 1))
        l = l.clamped(in: canvas)
        return l
    }

    public func boxSize(in canvas: CGSize) -> CGSize {
        let short = min(canvas.width, canvas.height)
        let h = (short * size.fraction).rounded()
        switch shape {
        case .circle: return CGSize(width: h, height: h)
        case .roundedRect: return CGSize(width: (h * Self.rectAspect).rounded(), height: h)
        }
    }

    public func margin(in canvas: CGSize) -> CGFloat { (min(canvas.width, canvas.height) * Self.marginFraction).rounded() }

    /// Bubble-Rahmen (ohne Vollbild), immer ganz innerhalb der Fläche mit Rand
    public func bubbleFrame(in canvas: CGSize) -> CGRect {
        let s = boxSize(in: canvas), m = margin(in: canvas)
        var x = center.x * canvas.width - s.width / 2
        var y = center.y * canvas.height - s.height / 2
        x = min(max(x, m), max(m, canvas.width - m - s.width))
        y = min(max(y, m), max(m, canvas.height - m - s.height))
        return CGRect(x: x.rounded(), y: y.rounded(), width: s.width, height: s.height)
    }

    /// Rahmen im Bild: Vollbild = ganze Fläche
    public func frame(in canvas: CGSize) -> CGRect {
        fullscreen ? CGRect(origin: .zero, size: canvas) : bubbleFrame(in: canvas)
    }

    public func cornerRadius(in canvas: CGSize) -> CGFloat {
        if fullscreen { return 0 }
        let f = bubbleFrame(in: canvas)
        return shape == .circle ? f.height / 2 : (f.height * Self.rectCornerFraction).rounded()
    }

    /// Mittelpunkt so verschoben, dass die Bubble ganz in der Fläche liegt
    public func clamped(in canvas: CGSize) -> CameraBoxLayout {
        guard canvas.width > 0, canvas.height > 0 else { return self }
        var l = self
        let f = bubbleFrame(in: canvas)
        l.center = CGPoint(x: f.midX / canvas.width, y: f.midY / canvas.height)
        return l
    }

    /// Ziehen um `delta` Pixel der Fläche
    public func dragged(by delta: CGSize, in canvas: CGSize) -> CameraBoxLayout {
        guard canvas.width > 0, canvas.height > 0 else { return self }
        var l = self
        l.center = CGPoint(x: center.x + delta.width / canvas.width, y: center.y + delta.height / canvas.height)
        return l.clamped(in: canvas)
    }
}

/// Zustand der Kamera in einem Ausgabebild
public struct CameraRenderState: Sendable, Equatable {
    public var frame: CGRect
    public var cornerRadius: CGFloat
    /// 0 = Bubble, 1 = Vollbild (für Rand und Schatten, die im Vollbild verschwinden)
    public var fullscreenAmount: CGFloat
}

/// Kamera über die Zeit: Layout-Wechsel mit Zeitpunkt. Größen-, Form- und Vollbild-Wechsel gleiten weich,
/// Ziehen folgt sofort (die Hand ist schon die Animation).
public struct ClipCameraTrack: Codable, Sendable, Equatable {
    public struct Change: Codable, Sendable, Equatable {
        public var time: Double
        public var layout: CameraBoxLayout
        public var animated: Bool
    }

    /// Dauer eines weichen Wechsels (s): kurz genug, um nicht zu schwimmen, lang genug für ein ruhiges Auge
    public static let transitionDuration: Double = 0.42

    public private(set) var changes: [Change]
    /// Kamera fiel ab hier aus (getrennt, verweigert, hängt): danach ist im Video kein Kamerabild mehr
    public private(set) var endedAt: Double?

    public init(initial: CameraBoxLayout) {
        changes = [Change(time: 0, layout: initial, animated: false)]
    }

    /// Kamera ab `t` aus dem Bild nehmen (einmalig, früheste Zeit gilt)
    public mutating func end(at t: Double) {
        let t = max(0, t.isFinite ? t : 0)
        endedAt = min(endedAt ?? t, t)
    }

    public func isVisible(at t: Double) -> Bool { endedAt.map { t < $0 } ?? true }

    public var initial: CameraBoxLayout { changes[0].layout }
    public var current: CameraBoxLayout { changes[changes.count - 1].layout }

    /// Neues Layout ab `t` (monoton). Gleiches Layout wird ignoriert.
    public mutating func set(_ layout: CameraBoxLayout, at t: Double, animated: Bool) {
        guard layout != current else { return }
        let t = max(t, changes[changes.count - 1].time)
        changes.append(Change(time: t, layout: layout, animated: animated))
    }

    /// Ausgangszustand eines Wechsels: dort, wo die Kamera beim Beginn tatsächlich stand (auch mitten in einer Animation)
    public func state(at t: Double, canvas: CGSize) -> CameraRenderState {
        var idx = 0
        for (i, c) in changes.enumerated() where c.time <= t { idx = i }
        let change = changes[idx]
        let target = Self.rest(change.layout, canvas)
        guard idx > 0, change.animated else { return target }
        let p = (t - change.time) / Self.transitionDuration
        guard p < 1 else { return target }
        let from = state(at: change.time - 1e-6, canvas: canvas)
        return Self.mix(from, target, Self.ease(max(0, p)))
    }

    static func rest(_ l: CameraBoxLayout, _ canvas: CGSize) -> CameraRenderState {
        CameraRenderState(frame: l.frame(in: canvas), cornerRadius: l.cornerRadius(in: canvas), fullscreenAmount: l.fullscreen ? 1 : 0)
    }

    /// Kritisch gedämpft wirkendes Ease (smootherstep): startet und landet ohne Ruck, kein Überschwingen
    public static func ease(_ x: Double) -> Double {
        let x = min(1, max(0, x))
        return x * x * x * (x * (x * 6 - 15) + 10)
    }

    static func mix(_ a: CameraRenderState, _ b: CameraRenderState, _ k: Double) -> CameraRenderState {
        let k = CGFloat(k)
        func lerp(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * k }
        return CameraRenderState(
            frame: CGRect(x: lerp(a.frame.minX, b.frame.minX), y: lerp(a.frame.minY, b.frame.minY),
                          width: lerp(a.frame.width, b.frame.width), height: lerp(a.frame.height, b.frame.height)),
            cornerRadius: lerp(a.cornerRadius, b.cornerRadius),
            fullscreenAmount: lerp(a.fullscreenAmount, b.fullscreenAmount))
    }

    /// Auf den Trim begrenzt: Layout am neuen Start gilt ab 0, laufende Animation wird dort abgeschlossen
    public func trimmed(to trim: ClipTrim) -> ClipCameraTrack {
        var startLayout = initial
        for c in changes where c.time <= trim.start { startLayout = c.layout }
        var out = ClipCameraTrack(initial: startLayout)
        for c in changes where c.time > trim.start && trim.contains(c.time) {
            out.set(c.layout, at: c.time - trim.start, animated: c.animated)
        }
        if let endedAt { out.end(at: endedAt - trim.start) }
        return out
    }
}
