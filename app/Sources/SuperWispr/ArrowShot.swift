import AppKit
@preconcurrency import ApplicationServices
import QuartzCore

/// Experiment „Pfeil ins Textfeld“ (Standard aus): Beim Loslassen schießt der Pfeil des Signets im Bogen aus der Pille,
/// wird im Flug zur Schreibmarke, schlägt an der Einfügestelle ein und läuft über den Text, sobald er dasteht.
///
/// Der Text wartet **nie** auf den Pfeil. Der Schuss startet beim Loslassen, die Erkennung läuft unverändert parallel.
/// Ohne verlässliche Position fliegt nichts.
@MainActor
final class ArrowShot {
    static let shared = ArrowShot()

    /// Ohne Ergebnis (sehr lange Umwandlung, Fehler ohne Rückmeldung) verschwindet die Marke von selbst
    private static let maximumStick: TimeInterval = 4
    /// Zu nah an der Pille sieht ein Schuss wie ein Zucken aus
    private static let minimumDistance: CGFloat = 60

    private let panel: NSPanel
    private let canvas = CALayer()
    /// Pfeil und spätere Schreibmarke; `nil` = nichts unterwegs
    private var mark: CALayer?
    private var caret = CGRect.zero
    private var pid: pid_t = 0
    private var landing: TimeInterval = 0
    private var generation = 0

    static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.canHide = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        return panel
    }

    private init() {
        panel = Self.makePanel()
        let view = NSView()
        view.wantsLayer = true
        view.layer?.addSublayer(canvas)
        panel.contentView = view
    }

    /// Schuss beim Loslassen. Position und Bahn entstehen abseits des Main-Threads, der Aufrufer wartet nicht.
    func fire(from start: NSPoint, pid: pid_t) {
        cancel()
        guard !DS.reducedMotion else { return }
        let shot = generation
        self.pid = pid
        Task.detached(priority: .userInitiated) {
            guard let found = CaretLocator.locate(pid: pid) else { return }
            await MainActor.run { [self] in
                // Inzwischen eingefügt, abgebrochen oder neu diktiert: kein verspäteter Pfeil
                guard generation == shot else { return }
                launch(from: start, to: CaretLocator.appKit(found))
            }
        }
    }

    /// Vorführung aus den Einstellungen: ein Schuss neben den Mauszeiger
    func demo(from start: NSPoint) {
        cancel()
        pid = 0
        let mouse = NSEvent.mouseLocation
        launch(from: start, to: NSRect(x: mouse.x - 14, y: mouse.y - 11, width: 0, height: 22))
        land()
    }

    /// Text ist da: Die Marke läuft von der alten zur neuen Schreibmarke über den Text und geht in die echte über.
    func land() {
        guard mark != nil else { generation += 1; return }
        generation += 1
        let shot = generation, pid = pid
        let wait = max(0, landing + 0.06 - CACurrentMediaTime())
        Task.detached(priority: .userInitiated) {
            let found = pid == 0 ? nil : CaretLocator.locate(pid: pid)
            await MainActor.run { [self] in
                guard generation == shot else { return }
                finish(after: wait, at: found.map(CaretLocator.appKit), shot: shot)
            }
        }
    }

    /// Kein Text (abgebrochen, nichts erkannt, gerettet) oder neue Aufnahme: sofort weg.
    func cancel() {
        generation += 1
        mark = nil
        canvas.sublayers = nil
        if panel.isVisible { panel.orderOut(nil) }
    }

    private func launch(from start: NSPoint, to target: NSRect) {
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(NSPoint(x: target.midX, y: target.midY), $0.frame, false) }) else { return }
        // Pille auf einem anderen Monitor: der Pfeil kommt vom Rand des Zielmonitors
        let from = NSPoint(x: min(max(start.x, screen.frame.minX), screen.frame.maxX), y: min(max(start.y, screen.frame.minY), screen.frame.maxY))
        guard hypot(target.midX - from.x, target.midY - from.y) >= Self.minimumDistance else { return }
        generation += 1
        let shot = generation
        // Ganze Breite: Die Marke läuft später noch über den eingefügten Text
        let low = min(from.y, target.minY) - 90, high = max(from.y, target.maxY) + 90
        let frame = NSRect(x: screen.frame.minX, y: low, width: screen.frame.width, height: high - low)
        caret = target
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.setFrame(frame, display: false)
        canvas.frame = CGRect(origin: .zero, size: frame.size)
        canvas.sublayers = nil
        panel.orderFrontRegardless()
        let now = canvas.convertTime(CACurrentMediaTime(), from: nil)
        mark = Self.compose(in: canvas, from: CGPoint(x: from.x - frame.minX, y: from.y - frame.minY),
                            to: target.offsetBy(dx: -frame.minX, dy: -frame.minY), at: now)
        CATransaction.commit()
        landing = CACurrentMediaTime() + ArrowFlight.duration
        DispatchQueue.main.asyncAfter(deadline: .now() + ArrowFlight.duration + Self.maximumStick) { [weak self] in
            guard let self, generation == shot else { return }
            finish(after: 0, at: nil, shot: shot)
        }
    }

    private func finish(after wait: TimeInterval, at new: NSRect?, shot: Int) {
        guard let mark else { return }
        let now = canvas.convertTime(CACurrentMediaTime(), from: nil) + wait
        // Nur auf derselben Zeile nach rechts: bei Umbruch oder unklarer Lage geht die Marke an Ort und Stelle auf
        let run = new.map { abs($0.midY - caret.midY) < 4 && $0.minX > caret.minX + 4 ? $0.minX - caret.minX : 0 } ?? 0
        let length = Self.sweep(mark, in: canvas, caret: caret.offsetBy(dx: -panel.frame.minX, dy: -panel.frame.minY), by: run, at: now)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait + length + 0.02) { [weak self] in
            guard let self, generation == shot else { return }
            cancel()
        }
    }

    // MARK: Ebenen (ohne Fenster, damit die Bildprüfung genau dasselbe zeichnet)

    /// Flug, Verwandlung und Einschlag. Läuft danach im Window-Server weiter, der Main-Thread ist frei.
    static func compose(in canvas: CALayer, from start: CGPoint, to caret: CGRect, at begin: TimeInterval) -> CALayer {
        let flight = ArrowFlight(from: start, caret: caret)
        let count = Int((ArrowFlight.duration + ArrowFlight.settle) * 120)
        let poses = (0...count).map { flight.pose(at: Double($0) / 120) }
        let total = Double(count) / 120
        func animate(_ layer: CALayer, _ key: String, _ values: [Any]) {
            let a = CAKeyframeAnimation(keyPath: key)
            a.values = values
            a.duration = total
            a.beginTime = begin
            a.fillMode = .backwards
            layer.add(a, forKey: key)
        }
        // Schweif: mehrere spitz zulaufende Lagen, hinten dünner und blasser
        for i in 1...6 {
            let trail = CAShapeLayer()
            trail.fillColor = DS.vermilionNS.withAlphaComponent(0.12).cgColor
            canvas.addSublayer(trail)
            animate(trail, "path", poses.map { flight.trail($0, share: CGFloat(i) / 6) })
        }
        let mark = CAShapeLayer()
        mark.fillColor = DS.vermilionNS.cgColor
        mark.shadowColor = DS.vermilionNS.cgColor
        mark.shadowOffset = .zero
        mark.path = flight.outline(flight.rest)
        mark.shadowOpacity = 0.55
        mark.shadowRadius = 5
        canvas.addSublayer(mark)
        animate(mark, "path", poses.map(flight.outline))
        animate(mark, "shadowOpacity", poses.map { min(1, 0.45 + 0.6 * $0.punch) })
        animate(mark, "shadowRadius", poses.map { 5 + 13 * $0.punch })
        return mark
    }

    /// Lauf über den eingefügten Text, dann Übergang in die echte Schreibmarke. Gibt die Dauer zurück.
    @discardableResult
    static func sweep(_ mark: CALayer, in canvas: CALayer, caret: CGRect, by run: CGFloat, at begin: TimeInterval) -> TimeInterval {
        let sweep: TimeInterval = run > 0 ? 0.20 : 0, fade: TimeInterval = 0.18
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if run > 0 {
            let move = CABasicAnimation(keyPath: "transform.translation.x")
            move.fromValue = 0
            move.toValue = run
            move.duration = sweep
            move.beginTime = begin
            move.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0, 0.2, 1)
            move.fillMode = .both
            move.isRemovedOnCompletion = false
            mark.add(move, forKey: "sweep")
            // Licht hinter der Marke: weich, der Text bleibt lesbar
            let light = CAGradientLayer()
            let length = min(run, 90)
            light.colors = [DS.vermilionNS.withAlphaComponent(0).cgColor, DS.vermilionNS.withAlphaComponent(0.17).cgColor]
            light.startPoint = CGPoint(x: 0, y: 0.5); light.endPoint = CGPoint(x: 1, y: 0.5)
            light.cornerRadius = 3
            light.anchorPoint = CGPoint(x: 1, y: 0.5)
            light.bounds = CGRect(x: 0, y: 0, width: length, height: max(4, caret.height - 4))
            light.position = CGPoint(x: caret.minX, y: caret.midY)
            light.opacity = 0
            canvas.insertSublayer(light, below: mark)
            let follow = move.copy() as! CABasicAnimation
            let grow = CABasicAnimation(keyPath: "transform.scale.x"); grow.fromValue = 0.01; grow.toValue = 1
            grow.duration = sweep * 0.5; grow.beginTime = begin; grow.fillMode = .backwards
            let glow = CAKeyframeAnimation(keyPath: "opacity"); glow.values = [1, 1, 0]; glow.keyTimes = [0, 0.5, 1]
            glow.duration = sweep + 0.12; glow.beginTime = begin
            light.add(follow, forKey: "sweep"); light.add(grow, forKey: "grow"); light.add(glow, forKey: "glow")
        }
        let out = CABasicAnimation(keyPath: "opacity")
        out.fromValue = 1
        out.toValue = 0
        out.beginTime = begin + sweep
        out.duration = fade
        out.fillMode = .both
        out.isRemovedOnCompletion = false
        mark.add(out, forKey: "out")
        CATransaction.commit()
        return sweep + fade
    }
}

/// Reine Geometrie des Schusses. Der Umriss wird entlang der Bahn gebogen und schrumpft stufenlos vom Pfeil in die
/// Schreibmarke: eine Form, kein Überblenden.
struct ArrowFlight {
    static let duration: TimeInterval = 0.30
    static let settle: TimeInterval = 0.35

    struct Pose {
        var tip: CGFloat, length: CGFloat, speed: CGFloat, punch: CGFloat, trailFade: CGFloat
        /// (Abstand hinter der Spitze, halbe Breite)
        var profile: [(CGFloat, CGFloat)]
    }

    private let points: [CGPoint]
    private let distances: [CGFloat]
    private let curve: CGFloat
    private let up: CGFloat
    private let end: CGPoint
    let height: CGFloat
    private var total: CGFloat { curve + height }

    /// Die Bahn verlässt den Apfel in Richtung des Signet-Pfeils und trifft senkrecht auf die Schreibmarke.
    init(from start: CGPoint, caret: CGRect) {
        height = min(max(caret.height, 14), 60)
        up = caret.midY >= start.y ? 1 : -1
        end = CGPoint(x: caret.midX, y: caret.midY - up * height / 2)
        let d = max(1, hypot(end.x - start.x, end.y - start.y))
        let diagonal = CGFloat(0.5).squareRoot()
        var v = CGVector(dx: 0.35 * (end.x - start.x) / d + 0.65 * diagonal, dy: 0.35 * (end.y - start.y) / d + 0.65 * diagonal * up)
        let n = max(0.001, hypot(v.dx, v.dy)); v = CGVector(dx: v.dx / n, dy: v.dy / n)
        let c1 = CGPoint(x: start.x + v.dx * d * 0.42, y: start.y + v.dy * d * 0.42)
        let c2 = CGPoint(x: end.x, y: end.y - up * d * 0.45)
        var pts: [CGPoint] = [], dist: [CGFloat] = []
        for i in 0...160 {
            let t = CGFloat(i) / 160, u = 1 - t
            let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, e = t * t * t
            let p = CGPoint(x: a * start.x + b * c1.x + c * c2.x + e * end.x, y: a * start.y + b * c1.y + c * c2.y + e * end.y)
            dist.append(pts.last.map { dist[dist.count - 1] + hypot(p.x - $0.x, p.y - $0.y) } ?? 0)
            pts.append(p)
        }
        points = pts; distances = dist; curve = dist[160]
    }

    private func at(_ distance: CGFloat) -> (CGPoint, CGVector) {
        if distance >= curve { return (CGPoint(x: end.x, y: end.y + up * (distance - curve)), CGVector(dx: 0, dy: up)) }
        let q = max(0, distance)
        var a = 0, b = 160
        while b - a > 1 { let m = (a + b) / 2; if distances[m] <= q { a = m } else { b = m } }
        let k = (q - distances[a]) / max(0.001, distances[b] - distances[a])
        let dx = points[b].x - points[a].x, dy = points[b].y - points[a].y, l = max(0.001, hypot(dx, dy))
        return (CGPoint(x: points[a].x + dx * k, y: points[a].y + dy * k), CGVector(dx: dx / l, dy: dy / l))
    }

    private func bent(_ profile: [(CGFloat, CGFloat)], tip: CGFloat) -> CGPath {
        var left: [CGPoint] = [], right: [CGPoint] = []
        for (back, half) in profile {
            let (p, t) = at(tip - back)
            left.append(CGPoint(x: p.x - t.dy * half, y: p.y + t.dx * half))
            right.append(CGPoint(x: p.x + t.dy * half, y: p.y - t.dx * half))
        }
        let path = CGMutablePath()
        path.addLines(between: left + right.reversed())
        path.closeSubpath()
        return path
    }

    func outline(_ p: Pose) -> CGPath { bent(p.profile, tip: p.tip) }

    func trail(_ p: Pose, share: CGFloat) -> CGPath {
        let from = p.length * 0.92
        let to = max(from, min(p.tip, p.length + p.speed * 70 * share * p.trailFade))
        return bent((0...20).map { let k = CGFloat($0) / 20; return (from + (to - from) * k, p.trailFade * (1.5 * pow(1 - k, 1.1) + 0.1)) }, tip: p.tip)
    }

    /// Ruhelage: die Schreibmarke
    var rest: Pose { pose(at: 60) }

    func pose(at t: TimeInterval) -> Pose {
        let p = Self.clamp(CGFloat(t / Self.duration))
        let e = Self.ease(p)
        let speed = p < 1 ? (Self.ease(min(1, p + 0.02)) - Self.ease(max(0, p - 0.02))) / 0.04 : 0
        let after = CGFloat(t - Self.duration)
        let punch = after > 0 ? max(0, exp(-after * 16) * cos(after * 34)) : 0
        let m = Self.smooth(0.70, 1, e), grow = max(0.05, Self.smooth(0, 0.16, e))
        let tip = total * e
        let length = min(Self.mix(34 + 26 * min(speed / 2.2, 1), height, m) * grow, max(tip, 1))
        let extra = height * 0.16 * punch
        let w = Self.mix(1.75, 1.35, m) * Self.mix(0.6, 1, grow) * (1 + 1.2 * punch)
        let head = (1 - Self.smooth(0, 0.85, m)) * grow, fin = (1 - Self.smooth(0, 0.6, m)) * grow
        let headLength = 13 * max(0.35, head), headHalf = w + 5.6 * head
        let finLength = 11 * max(0.3, fin), finHalf = w + 4 * fin
        let full = length + extra, round = Self.smooth(0.55, 1, m), cap = min(w, full / 2)
        func arc(_ q: CGFloat) -> CGFloat { w * max(0, 1 - (1 - q) * (1 - q)).squareRoot() }
        var out: [(CGFloat, CGFloat)] = []
        func add(_ b: CGFloat, _ half: CGFloat) { out.append((min(max(b, 0), full), half)) }
        for i in 0...6 { let q = CGFloat(i) / 6; add(q * Self.mix(headLength, cap, round), Self.mix(headHalf * q, arc(q), round)) }
        add(Self.mix(headLength - 2.6 * head, cap, round), w)
        let a = max(headLength, cap), b = max(a, full - finLength)
        for i in 1...18 { add(Self.mix(a, b, CGFloat(i) / 18), w) }
        // Finne mit Kerbe → rundes Ende, immer gleich viele Punkte (sonst springt die Pfad-Animation)
        let finTail: [(CGFloat, CGFloat)] = [(full - finLength * 0.45, finHalf), (full - finLength * 0.2, finHalf), (full, finHalf), (full - 1.4 * fin, w), (full - 2.8 * fin, w * 0.4), (full - 2.8 * fin, 0)]
        for (i, f) in finTail.enumerated() { let q = 1 - CGFloat(i) / 5; add(Self.mix(f.0, full - cap * q, round), Self.mix(f.1, arc(q), round)) }
        return Pose(tip: tip + extra / 2, length: full, speed: speed, punch: punch,
                    trailFade: after > 0 ? max(0, 1 - after / 0.12) : 1, profile: out)
    }

    private static func clamp(_ x: CGFloat) -> CGFloat { min(1, max(0, x)) }
    private static func mix(_ a: CGFloat, _ b: CGFloat, _ k: CGFloat) -> CGFloat { a + (b - a) * k }
    private static func smooth(_ a: CGFloat, _ b: CGFloat, _ x: CGFloat) -> CGFloat { let k = clamp((x - a) / (b - a)); return k * k * (3 - 2 * k) }
    /// cubic-bezier(0.45, 0, 0.3, 1)
    private static func ease(_ x: CGFloat) -> CGFloat {
        guard x > 0, x < 1 else { return clamp(x) }
        func b(_ p1: CGFloat, _ p2: CGFloat, _ t: CGFloat) -> CGFloat { let u = 1 - t; return 3 * u * u * t * p1 + 3 * u * t * t * p2 + t * t * t }
        var lo: CGFloat = 0, hi: CGFloat = 1
        for _ in 0..<22 { let t = (lo + hi) / 2; if b(0.45, 0.3, t) < x { lo = t } else { hi = t } }
        return b(0, 1, (lo + hi) / 2)
    }
}

/// Wo steht die Schreibmarke? Nur Lage, nie Inhalt. Passwortfelder liefern nichts. Läuft abseits des Main-Threads.
enum CaretLocator {
    private static let timeout: Float = 0.06
    private static let editable: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    /// Schreibmarke in Bildschirmkoordinaten (Ursprung oben links, Breite 0), nil = keine verlässliche Stelle
    static func locate(pid: pid_t) -> CGRect? {
        guard let app = ContextCapture.externalApplication(pid) else { return nil }
        AXUIElementSetMessagingTimeout(app, timeout)
        guard let raw = copy(app, kAXFocusedUIElementAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        let element = raw as! AXUIElement
        AXUIElementSetMessagingTimeout(element, timeout)
        let role = copy(element, kAXRoleAttribute) as? String
        guard !ContextCapture.isSecure(role: role, subrole: copy(element, kAXSubroleAttribute) as? String) else { return nil }
        let frame = frame(of: element)
        if let rect = caret(of: element), let c = plausible(caret: rect, field: frame) { return c }
        guard let role, editable.contains(role), let frame else { return nil }
        return fallback(field: frame, isEmpty: (copy(element, kAXNumberOfCharactersAttribute) as? Int) == 0)
    }

    /// Rein, testbar: nur plausible Schreibmarken. Manche Apps melden (0, 0), Riesenflächen oder Stellen außerhalb des Felds.
    static func plausible(caret r: CGRect, field: CGRect?) -> CGRect? {
        guard r.height >= 6, r.height <= 120, r.minX.isFinite, r.minY.isFinite, r.origin != .zero else { return nil }
        let p = CGPoint(x: r.minX, y: r.midY)
        if let field, field.width > 0, !field.insetBy(dx: -12, dy: -12).contains(p) { return nil }
        return CGRect(x: r.minX, y: r.minY, width: 0, height: r.height)
    }

    /// Rein, testbar: ohne Schreibmarke nur dort raten, wo der Text sicher landet: im leeren Feld.
    static func fallback(field f: CGRect, isEmpty: Bool) -> CGRect? {
        guard isEmpty, f.width >= 40, f.height >= 14 else { return nil }
        return CGRect(x: f.minX + 10, y: f.height <= 44 ? f.midY - 9 : f.minY + 9, width: 0, height: 18)
    }

    /// Ursprung oben links (Bedienungshilfen) → unten links (AppKit)
    @MainActor static func appKit(_ r: CGRect) -> NSRect { NSRect(x: r.minX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - r.maxY, width: r.width, height: r.height) }

    private static func caret(of element: AXUIElement) -> CGRect? {
        if let range = ContextCapture.selectedRange(of: element) {
            if let r = bounds(element, CFRange(location: range.location, length: 0)), r.height > 0 { return r }
            // Einige Apps kennen nur Rechtecke echter Zeichen: rechte Kante des Zeichens davor, sonst linke des nächsten
            if range.location > 0, let r = bounds(element, CFRange(location: range.location - 1, length: 1)), r.height > 0 {
                return CGRect(x: r.maxX, y: r.minY, width: 0, height: r.height)
            }
            if let r = bounds(element, CFRange(location: range.location, length: 1)), r.height > 0 { return r }
        }
        // Safari, Chromium, Electron
        guard let marker = copy(element, "AXSelectedTextMarkerRange") else { return nil }
        return rect(parameterized(element, "AXBoundsForTextMarkerRange", marker))
    }

    private static func bounds(_ element: AXUIElement, _ range: CFRange) -> CGRect? {
        var range = range
        guard let value = AXValueCreate(.cfRange, &range) else { return nil }
        return rect(parameterized(element, kAXBoundsForRangeParameterizedAttribute, value))
    }

    private static func frame(of element: AXUIElement) -> CGRect? { rect(copy(element, "AXFrame")) }

    private static func rect(_ raw: CFTypeRef?) -> CGRect? {
        guard let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var r = CGRect.zero
        return AXValueGetValue(raw as! AXValue, .cgRect, &r) ? r : nil
    }

    private static func copy(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var out: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &out) == .success ? out : nil
    }

    private static func parameterized(_ element: AXUIElement, _ name: String, _ parameter: CFTypeRef) -> CFTypeRef? {
        var out: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(element, name as CFString, parameter, &out) == .success ? out : nil
    }
}
