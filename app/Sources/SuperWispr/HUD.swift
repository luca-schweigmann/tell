import AppKit
import Combine
import SwiftUI
import TellCore

enum ContextBadge: Equatable { case none, context, selection, raw }

enum RescueChoice { case recover, alreadyThere }

enum HUDPhase: Equatable {
    case hidden
    case recording(mode: Mode, locked: Bool)
    case processing(mode: Mode, duration: String? = nil)
    case working(String)          // lange Arbeit oder Warten: bleibt stehen, bis das Ergebnis da ist
    case done(ms: Int)            // ms bleibt intern (Verlauf/Log), VoiceOver sagt „Eingefügt“
    case sent(ms: Int)            // eingefügt + Enter (Shift beim Loslassen)
    case learned(String)          // „Gelernt: X → Y“ mit Rückgängig
    case clipboard
    case message(String)          // Hinweis/Schutz (orange)
    case info(String)             // ruhige Bestätigung ohne Warnfarbe
    case preview                  // Vorschau aus den Einstellungen: ziehen und andocken
    /// „Direkt an T3“ / App-Shot: Ziel-Chip, Kamera (Bildschirmfoto an/aus), fehlende Bildschirmaufnahme-Freigabe
    case recordingT3(target: String, withScreenshot: Bool, screenPermMissing: Bool)
    case sendingT3(target: String, inComposer: Bool = false)
    case sentT3(target: String, withScreenshot: Bool, inComposer: Bool = false)
    case copiedAppShot(withScreenshot: Bool)
    /// Eingefügt, Tell hat etwas entschieden (Snippet, Form): Zeile + 1-Klick-Rücknahme (`Wörtlich`, `Original`)
    case decided(label: String, action: String)
    /// Diktat im Rettungs-Puffer. Bei unbestätigter Übergabe zuerst das Feld prüfen.
    case rescued(RescueReason, id: UUID? = nil, privateUntil: String? = nil)
    /// ruhige Bestätigung mit Rücknahme („Snippet gespeichert: X“ + `Rückgängig`)
    case confirm(text: String, action: String)

    var isRecording: Bool {
        switch self {
        case .recording, .recordingT3: return true
        default: return false
        }
    }
    /// Aufnahme oder Verarbeitung läuft: Vorschau darf nicht dazwischenfunken
    var isBusy: Bool {
        switch self {
        case .recording, .processing, .working, .recordingT3, .sendingT3: return true
        default: return false
        }
    }
}

// MARK: - Anker (6 Snap-Punkte)

/// Position der Pille. Reine Geometrie (testbar): Ursprung je Anker und nächster Anker zu einer Position.
enum HUDAnchor: String, CaseIterable, Codable, Identifiable, Sendable {
    case topLeft, topCenter, topRight, bottomLeft, bottomCenter, bottomRight

    static let `default`: HUDAnchor = .topCenter
    var id: String { rawValue }

    var isTop: Bool { self == .topLeft || self == .topCenter || self == .topRight }
    var isLeft: Bool { self == .topLeft || self == .bottomLeft }
    var isRight: Bool { self == .topRight || self == .bottomRight }

    var title: String {
        switch self {
        case .topLeft: return "Oben links"
        case .topCenter: return "Oben mittig"
        case .topRight: return "Oben rechts"
        case .bottomLeft: return "Unten links"
        case .bottomCenter: return "Unten mittig"
        case .bottomRight: return "Unten rechts"
        }
    }

    /// Nachbar in Pfeilrichtung, am Rand bleibt es beim Anker (Tastaturbedienung des Positionsrasters).
    func moved(_ direction: MoveCommandDirection) -> HUDAnchor {
        let i = Self.allCases.firstIndex(of: self)!
        switch direction {
        case .left: return isLeft ? self : Self.allCases[i - 1]
        case .right: return isRight ? self : Self.allCases[i + 1]
        case .up: return isTop ? self : Self.allCases[i - 3]
        case .down: return isTop ? Self.allCases[i + 3] : self
        @unknown default: return self
        }
    }

    /// Ursprung (unten links, AppKit-Koordinaten) eines Rechtecks `panelSize` an diesem Anker.
    func origin(for panelSize: NSSize, in visibleFrame: NSRect, margin: CGFloat = 14) -> NSPoint {
        let x: CGFloat
        if isLeft { x = visibleFrame.minX + margin }
        else if isRight { x = visibleFrame.maxX - margin - panelSize.width }
        else { x = visibleFrame.midX - panelSize.width / 2 }
        let y = isTop ? visibleFrame.maxY - margin - panelSize.height : visibleFrame.minY + margin
        return NSPoint(x: x.rounded(), y: y.rounded())
    }

    /// Nächster Anker zur aktuellen Position (Abstand der Mittelpunkte).
    static func nearest(to origin: NSPoint, panelSize: NSSize, in visibleFrame: NSRect, margin: CGFloat = 14) -> HUDAnchor {
        let c = NSPoint(x: origin.x + panelSize.width / 2, y: origin.y + panelSize.height / 2)
        return allCases.min { a, b in
            dist(c, a.origin(for: panelSize, in: visibleFrame, margin: margin), panelSize)
                < dist(c, b.origin(for: panelSize, in: visibleFrame, margin: margin), panelSize)
        } ?? .default
    }

    private static func dist(_ c: NSPoint, _ o: NSPoint, _ s: NSSize) -> CGFloat {
        hypot(c.x - (o.x + s.width / 2), c.y - (o.y + s.height / 2))
    }

    var alignment: Alignment { isLeft ? .leading : (isRight ? .trailing : .center) }
}

// MARK: - Modell

@MainActor
final class HUDModel: ObservableObject {
    nonisolated static let barCount = 18
    @Published var phase: HUDPhase = .hidden {
        didSet {
            if !phase.isRecording { cancelHintUntil = nil }
            if phase != .hidden { lastVisible = phase }
        }
    }
    /// Zuletzt sichtbarer Zustand: wird beim Ausblenden weiter gezeichnet (kein leeres Schrumpfen)
    @Published private(set) var lastVisible: HUDPhase = .preview
    /// Panel nach dem Ausblenden abgeräumt (`orderOut`): Die Pille zeigt dann die ruhende Vorschau statt des letzten
    /// Zustands, damit im unsichtbaren Fenster keine TimelineView (Treffer, Glanzkante) weiterläuft. `present()` setzt
    /// es vor dem nächsten Zustand zurück, das Auftauchen federt wie bisher.
    @Published var orderedOut = false

    /// Rein, testbar: welcher Zustand gezeichnet wird. Ausgeblendet und abgeräumt: ruhende Vorschau (keine Animation).
    nonisolated static func displayedPhase(phase: HUDPhase, lastVisible: HUDPhase, orderedOut: Bool) -> HUDPhase {
        if phase != .hidden { return phase }
        return orderedOut ? .preview : lastVisible
    }
    @Published var levels: [Float] = Array(repeating: 0, count: HUDModel.barCount)
    /// Markierung aktiv = Umschreiben (Indigo-Label); andere Badges zeigt die Pille bewusst nicht
    @Published var badge: ContextBadge = .none
    @Published var hovering = false
    @Published var anchor: HUDAnchor = .default
    @Published var recordingStart = Date() {
        didSet { cancelHintUntil = nil }
    }
    @Published var cancelHintUntil: TimeInterval?

    func showsCancelHint(at uptime: TimeInterval) -> Bool {
        guard phase.isRecording, let cancelHintUntil else { return false }
        return uptime <= cancelHintUntil
    }
    var pillSize = NSSize(width: 140, height: DS.pillHeight)
    var onUndo: (() -> Void)?
    var onCancel: (() -> Void)?
    /// Knopf in `.decided` / `.rescued` / `.confirm`
    var onAction: (() -> Void)?
    var onRescue: ((UUID, RescueChoice) -> Void)?
    var onCloseRescue: ((UUID) -> Void)?
    /// Audio-Wahrheit der laufenden Aufnahme: Signet lebt erst ab echtem PCM, Störung als orange Zeile
    @Published var audio: AudioWatchdog.State = .live
    /// T3-Pille: Klick auf den Ziel-Chip (= Tab) und auf die Kamera (= S)
    var onT3Cycle: (() -> Void)?
    var onT3Camera: (() -> Void)?
    /// kurzer oranger Hinweis in der T3-Pille (z. B. „Ohne Bild, Freigabe fehlt“)
    @Published var t3Hint: String?
    /// Tasten-Legende unter der App-Shot-Pille (nur die ersten drei App-Shots, s. `Settings.consumeAppShotHint`)
    @Published var appShotLegend = false

    private var history = [Float](repeating: 0, count: HUDModel.barCount / 2)
    private var smoothed: Float = 0
    private var lastFrame: CFTimeInterval = 0

    /// Pegel je Audiopuffer: geglättet (schneller Anstieg, ruhiges Abklingen), höchstens 30 Bilder/s.
    func push(level: Float) {
        let l = max(0, min(1, level))
        smoothed += (l - smoothed) * (l > smoothed ? 0.55 : 0.18)
        let now = CACurrentMediaTime()
        guard now - lastFrame >= 1.0 / 30 else { return }
        lastFrame = now
        history.insert(smoothed, at: 0)
        history.removeLast()
        levels = Self.mirror(history)
    }

    func resetLevels() {
        history = Array(repeating: 0, count: Self.barCount / 2)
        smoothed = 0
        levels = Array(repeating: 0, count: Self.barCount)
    }

    /// Symmetrisch, mittengewichtet: neuester Pegel in der Mitte, ältere wandern nach außen.
    nonisolated static func mirror(_ half: [Float]) -> [Float] {
        let n = half.count
        guard n > 0 else { return [] }
        return (0..<(2 * n)).map { i in
            let d = i < n ? n - 1 - i : i - n
            let w = 0.55 + 0.45 * cos(Float(d) / Float(n) * .pi / 2)
            return max(0, min(1, half[d] * w))
        }
    }

    /// Sanfte Beispielwelle für die Vorschau (t in Sekunden).
    nonisolated static func previewLevels(_ t: Double) -> [Float] {
        let half = (0..<(barCount / 2)).map { d -> Float in
            let x = t * 2.1 - Double(d) * 0.42
            return Float(0.28 + 0.34 * (0.5 + 0.5 * sin(x)) * (0.6 + 0.4 * sin(x * 0.37 + 1)))
        }
        return mirror(half)
    }
}

// MARK: - Bildschirm + Wurf (reine Geometrie, testbar)

/// Ein angeschlossener Bildschirm, wie ihn die Pille sieht.
struct HUDScreenInfo: Equatable, Sendable {
    var name: String
    var frame: NSRect

    /// Bildschirm für die Pille: der gemerkte (`pinned`, per Name), sonst der mit der Maus, sonst der erste.
    /// "" oder abgesteckt -> aktiver Bildschirm. nil nur, wenn gar kein Bildschirm da ist.
    static func resolve(pinned: String, among screens: [HUDScreenInfo], mouse: NSPoint) -> Int? {
        if !pinned.isEmpty, let i = screens.firstIndex(where: { $0.name == pinned }) { return i }
        if let i = screens.firstIndex(where: { NSMouseInRect(mouse, $0.frame, false) }) { return i }
        return screens.isEmpty ? nil : 0
    }
}

/// Wurf beim Loslassen: Geschwindigkeit der letzten ~80 ms, um `lookahead` nach vorn projiziert.
enum HUDFlick {
    struct Sample: Sendable { var t: Double; var p: NSPoint }
    static let maxSpeed: CGFloat = 4_000

    /// Ruht die Maus vor dem Loslassen (> 60 ms ohne Bewegung), gibt es keinen Wurf.
    static func velocity(_ samples: [Sample], releasedAt t: Double, window: Double = 0.08) -> CGVector {
        guard let last = samples.last, t - last.t <= 0.06 else { return .zero }
        let recent = samples.filter { last.t - $0.t <= window }
        guard let first = recent.first, last.t - first.t >= 0.012 else { return .zero }
        let dt = CGFloat(last.t - first.t)
        var v = CGVector(dx: (last.p.x - first.p.x) / dt, dy: (last.p.y - first.p.y) / dt)
        let m = hypot(v.dx, v.dy)
        if m > maxSpeed { v.dx *= maxSpeed / m; v.dy *= maxSpeed / m }
        return v
    }

    static func project(_ p: NSPoint, velocity v: CGVector, lookahead: Double = DS.Motion.flickLookahead) -> NSPoint {
        NSPoint(x: p.x + v.dx * lookahead, y: p.y + v.dy * lookahead)
    }
}

// MARK: - Stil

/// Drei Pillen-Varianten. Eingebaut ist `.compact` (Variante B, Standard).
enum PillStyle: String, CaseIterable, Sendable {
    /// A — Sculpted Obsidian: 38 pt, Obsidian-Glas + Top-Specular-Rim, 18 Platin-Balken mit Vermilion-Peak-Glow
    case sculpted
    /// B — Ultra-Compact (Standard): 32 pt schlanke Kapsel, 12 enge Balken, ultra-minimalistisch
    case compact
    /// C — Ambient Glow: 40 pt mit dynamischem Vermilion-Unterlicht beim Sprechen
    case ambient

    var height: CGFloat { switch self { case .sculpted: 38; case .compact: 32; case .ambient: 40 } }
    var bars: Int { self == .compact ? 12 : HUDModel.barCount }
    var barWidth: CGFloat { self == .compact ? 2 : 2.5 }
    var barSpacing: CGFloat { self == .compact ? 1.75 : 2 }
    var barMax: CGFloat { switch self { case .sculpted: 20; case .compact: 15; case .ambient: 21 } }
    var padding: CGFloat { switch self { case .sculpted: 14; case .compact: 11; case .ambient: 15 } }
    var spacing: CGFloat { self == .compact ? 8 : 10 }
    var timerSpace: CGFloat { 42 }
    var font: Font { self == .compact ? DS.Typo.pillLabel : DS.Typo.pillLabelLarge }
    /// Vermilion-Kernglühen hinter den mittleren Balken (max. Deckkraft bei voller Stimme)
    var coreGlow: Double { switch self { case .sculpted: 0.30; case .compact: 0; case .ambient: 0.42 } }
    /// Unterlicht außerhalb der Kapsel (nur C)
    var underlight: Double { self == .ambient ? 0.55 : 0 }
}

// MARK: - Views

struct HUDView: View {
    @ObservedObject var model: HUDModel

    var body: some View {
        let hidden = model.phase == .hidden
        let shown = HUDModel.displayedPhase(phase: model.phase, lastVisible: model.lastVisible, orderedOut: model.orderedOut)
        let rm = DS.reducedMotion
        let a = model.anchor
        // Aus der Ankerkante auftauchen: oben angedockt kommt sie von oben, unten von unten
        let edge = UnitPoint(x: a.isLeft ? 0 : (a.isRight ? 1 : 0.5), y: a.isTop ? 0 : 1)
        let tucked = hidden && !rm
        TimelineView(.animation(minimumInterval: shown == .preview ? 1.0 / 30 : 1.0 / 60, paused: hidden)) { ctx in
            HUDPill(phase: shown,
                    levels: shown == .preview
                        ? HUDModel.previewLevels(rm ? 1 : ctx.date.timeIntervalSinceReferenceDate)
                        : model.levels,
                    badge: model.badge,
                    elapsed: ctx.date.timeIntervalSince(model.recordingStart),
                    recordingKey: model.recordingStart,
                    hovering: model.hovering,
                    t3Hint: model.t3Hint,
                    cancelHint: model.showsCancelHint(at: ProcessInfo.processInfo.systemUptime),
                    appShotLegend: model.appShotLegend,
                    legendEdge: Alignment(horizontal: a.alignment.horizontal, vertical: a.isTop ? .bottom : .top),
                    audio: model.audio,
                    onUndo: { model.onUndo?() },
                    onCancel: { model.onCancel?() },
                    onAction: { model.onAction?() },
                    onRescue: { model.onRescue?($0, $1) },
                    onCloseRescue: { model.onCloseRescue?($0) },
                    onT3Cycle: { model.onT3Cycle?() },
                    onT3Camera: { model.onT3Camera?() })
                .background(GeometryReader { g in
                    Color.clear
                        .onAppear { model.pillSize = g.size }
                        .onChange(of: g.size) { _, s in model.pillSize = s }
                })
                .scaleEffect(x: tucked ? DS.Motion.pillHiddenScale.width : 1,
                             y: tucked ? DS.Motion.pillHiddenScale.height : 1, anchor: edge)
                .offset(y: tucked ? (a.isTop ? -DS.Motion.pillHiddenOffset : DS.Motion.pillHiddenOffset) : 0)
                .blur(radius: tucked ? DS.Motion.pillHiddenBlur : 0)
                .opacity(hidden ? 0 : 1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: a.alignment)
        .padding(HUDController.inset)
        .animation(rm ? DS.Motion.fade : (hidden ? DS.Motion.pillOut : DS.Motion.pillIn), value: hidden)
        .animation(rm ? DS.Motion.fade : DS.Motion.pillMorph, value: shown)
    }
}

/// Die Pille selbst, rein aus Parametern (auch für Offscreen-Renders).
struct HUDPill: View {
    var phase: HUDPhase
    var levels: [Float]
    var badge: ContextBadge = .none
    var elapsed: TimeInterval = 0
    var recordingKey: Date? = nil
    var hovering = false
    var style: PillStyle = .compact
    /// Systemmaterial hinter der Tönung (Offscreen-Renderer können es nicht zeichnen)
    var vibrancy = true
    var t3Hint: String? = nil
    static let cancelPrompt = "Nochmal Esc zum Abbrechen"
    var cancelHint = false
    /// Tasten-Legende am App-Shot (erste drei Male); `legendEdge`: Kante der Pille, an der sie hängt (unten bei oberen Ankern)
    var appShotLegend = false
    var legendEdge: Alignment = .bottom
    var audio: AudioWatchdog.State = .live
    var onUndo: () -> Void = {}
    var onCancel: () -> Void = {}
    var onAction: () -> Void = {}
    var onRescue: (UUID, RescueChoice) -> Void = { _, _ in }
    var onCloseRescue: (UUID) -> Void = { _ in }
    var onT3Cycle: () -> Void = {}
    var onT3Camera: () -> Void = {}

    private var showsLegend: Bool {
        if case .recordingT3 = phase { return appShotLegend }
        return false
    }

    private func perform(_ action: PillSpeech.Action) {
        switch action {
        case .cancel: onCancel()
        case .undo: onUndo()
        case .perform: onAction()
        case .nextTarget: onT3Cycle()
        case .toggleShot: onT3Camera()
        case .recover:
            if case .rescued(_, let id?, _) = phase { onRescue(id, .recover) }
        case .closeRescue:
            if case .rescued(let reason, let id?, _) = phase {
                if reason.mayAlreadyBeInserted { onRescue(id, .alreadyThere) } else { onCloseRescue(id) }
            }
        }
    }

    var body: some View {
        let speech = PillSpeech.of(phase, badge: badge, elapsed: elapsed, t3Hint: t3Hint, audio: audio)
        surface
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(cancelHint ? "\(speech.label). \(Self.cancelPrompt)" : speech.label)
            .accessibilityActions {
                // SwiftUI gibt die Aktionen in umgekehrter Reihenfolge weiter
                ForEach(Array(speech.actions.reversed().enumerated()), id: \.offset) { _, action in
                    Button(action.name) { perform(action.kind) }
                }
            }
            // Legende hängt außerhalb der Pille: Größe, Andocken und Hover der Pille bleiben unverändert
            .overlay(alignment: legendEdge) {
                if cancelHint {
                    Text(Self.cancelPrompt)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1).fixedSize()
                        .padding(.horizontal, DS.pillPromptInset)
                        .frame(height: 24)
                        .background(.background, in: Capsule())
                        .overlay(Capsule().strokeBorder(.primary.opacity(0.25)))
                        .offset(y: (legendEdge.vertical == .bottom ? 1 : -1) * (24 + AppShotLegend.gap))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                } else if showsLegend {
                    AppShotLegend(vibrancy: vibrancy)
                        .offset(y: (legendEdge.vertical == .bottom ? 1 : -1) * (AppShotLegend.height + AppShotLegend.gap))
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
    }

    /// Keep rich recovery controls, explicit modes and App-Shot actions intact.
    var usesStandardDictation: Bool {
        guard style == .compact, badge != .selection else { return false }
        switch phase {
        case .recording: return !audio.isFault
        case .processing, .done: return true
        default: return false
        }
    }

    @ViewBuilder private var surface: some View {
        if #available(macOS 26, *), style == .compact {
            if usesStandardDictation {
                DictationGlass(pill: self)
            } else {
                controls.frame(height: 36)
                    .modifier(DictationSurface(vibrancy: vibrancy))
                    .environment(\.glassPill, true)
            }
        } else {
            let glow = audio == .live ? Self.glow(phase, levels) : 0
            controls
                .background { PillChrome(style: style, vibrancy: vibrancy, glow: glow) }
                .modifier(PillDepth(style: style, glow: glow))
                .environment(\.colorScheme, .dark)
        }
    }

    private var controls: some View {
        PillContent(phase: phase, levels: levels, badge: badge, elapsed: elapsed, recordingKey: recordingKey, hovering: hovering, style: style,
                    t3Hint: t3Hint, audio: audio, onUndo: onUndo, onCancel: onCancel, onAction: onAction, onRescue: onRescue,
                    onCloseRescue: onCloseRescue, onT3Cycle: onT3Cycle, onT3Camera: onT3Camera)
    }

    /// Stimmstärke für das Kernglühen: Mittel der mittleren Balken, nur beim Sprechen
    static func glow(_ phase: HUDPhase, _ levels: [Float]) -> CGFloat {
        guard phase.isRecording, levels.count >= 4 else { return 0 }
        // (bei Störung liefert der Pegel ohnehin nichts: kein Glühen ohne echtes Signal)
        let m = levels.count / 2
        return CGFloat(levels[(m - 2)..<(m + 2)].reduce(0, +) / 4)
    }

    static func timer(_ t: TimeInterval) -> String {
        let s = Int(t)
        return "\(s / 60):" + String(format: "%02d", s % 60)
    }
}

/// Tasten-Legende unter der App-Shot-Pille: eine schmale Glaszeile, nur bei den ersten drei App-Shots.
struct AppShotLegend: View {
    var vibrancy = true
    /// Abstand zur Pille und Höhe der Zeile (zusammen < `HUDController.inset`, damit der Schatten Platz hat)
    nonisolated static let gap: CGFloat = 5
    nonisolated static let height: CGFloat = 20
    static let items: [(key: String, label: String)] = [("⌘", "bedienen / nächstes Bild"), ("⇧", "Pfeil"), ("⌃", "Rahmen"), ("B", "Verpixeln"), ("⌫", "zurück")]
    /// Als ein Satz (Bedienungshilfen, Selftest), ohne Punktkette
    static var text: String { items.map { "\($0.key) \($0.label)" }.joined(separator: ", ") }

    var body: some View {
        Group {
            if #available(macOS 26, *) {
                keys.modifier(DictationSurface(vibrancy: vibrancy))
            } else {
                keys
                    .background {
                        ZStack {
                            if vibrancy { HUDMaterial() }
                            Rectangle().fill(DS.pillGlass)
                        }.clipShape(Capsule())
                    }
                    .environment(\.colorScheme, .dark)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.text)
    }

    private var keys: some View {
        HStack(spacing: 5) {
            ForEach(Array(Self.items.enumerated()), id: \.offset) { _, item in
                HStack(spacing: 4) {
                    PillKeyCap(text: item.key)
                    Text(item.label).foregroundStyle(.primary)
                }
                .padding(.trailing, 4)
            }
        }
        .font(DS.Typo.pillMicro)
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 9)
        .frame(height: Self.height)
    }
}

/// Glas der Pille: Vibrancy, Obsidian-Verlauf, Kernglühen, Specular-Rand oben, dunkle Haarlinie außen.
struct PillChrome: View {
    var style: PillStyle = .compact
    var vibrancy = true
    var glow: CGFloat = 0

    var body: some View {
        ZStack {
            if vibrancy { HUDMaterial() }
            Rectangle().fill(DS.pillGlass)
            if style.coreGlow > 0 {
                Ellipse()
                    .fill(RadialGradient(colors: [DS.vermilion.opacity(style.coreGlow * Double(glow)), .clear],
                                         center: .center, startRadius: 0, endRadius: 46))
                    .frame(width: 104, height: style.height * 1.15)
                    .blur(radius: 6)
            }
        }
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(DS.pillRim, lineWidth: DS.pillRimWidth))
        .overlay(CapsuleHairline().fill(DS.pillHairline))
    }
}

/// 0,5-pt-Haarlinie direkt außerhalb der Kapsel. Bewusst kein `Capsule()`: dessen Kontur lässt nachgemessen
/// 1 px breite, 21 pt hohe Striche an beiden Enden stehen (Render auf 1×-Monitor), der Kreisbogen nicht.
private struct CapsuleHairline: Shape {
    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: -0.25, dy: -0.25)
        let radius = min(r.width, r.height) / 2
        return Path(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil))
            .strokedPath(StrokeStyle(lineWidth: 0.5))
    }
}

/// Tiefe: Kontakt- + Umgebungsschatten, bei C zusätzlich Vermilion-Unterlicht unter der Kapsel.
struct PillDepth: ViewModifier {
    var style: PillStyle
    var glow: CGFloat

    func body(content: Content) -> some View {
        content
            .compositingGroup()
            .shadow(color: DS.pillContactShadow, radius: 1, y: 0.5)
            .shadow(color: DS.pillShadow, radius: 14, y: 5)
            .background {
                if style.underlight > 0 {
                    Ellipse()
                        .fill(DS.vermilion.opacity(style.underlight * Double(glow)))
                        .frame(width: 120, height: 16)
                        .blur(radius: 13)
                        .offset(y: style.height / 2 + 2)
                }
            }
            .environment(\.colorScheme, .dark)
    }
}

/// Inhalt je Zustand (ohne Glas), auch einzeln für den Morph im Motion-Render.
struct PillContent: View {
    /// Ein Wechsel des Werkzeugs oder ein bewusst verworfenes Bild braucht keine Warnung.
    static func shotWarning(_ hint: String?, permissionMissing: Bool) -> Bool {
        guard let hint else { return permissionMissing }
        switch hint {
        case "Stift", "Verpixeln", "Ohne Bild": return false
        default: return !(hint.hasPrefix("Bild ") && hint.hasSuffix(" verworfen"))
        }
    }

    @Environment(\.glassPill) private var glass
    var phase: HUDPhase
    var levels: [Float]
    var badge: ContextBadge = .none
    var elapsed: TimeInterval = 0
    var recordingKey: Date? = nil
    var hovering = false
    var style: PillStyle = .compact
    var t3Hint: String? = nil
    var audio: AudioWatchdog.State = .live
    var onUndo: () -> Void = {}
    var onCancel: () -> Void = {}
    var onAction: () -> Void = {}
    var onRescue: (UUID, RescueChoice) -> Void = { _, _ in }
    var onCloseRescue: (UUID) -> Void = { _ in }
    var onT3Cycle: () -> Void = {}
    var onT3Camera: () -> Void = {}

    var body: some View {
        HStack(spacing: style.spacing) {
            content
        }
        .padding(.horizontal, style.padding)
        .frame(height: style.height)
        .animation(DS.reducedMotion ? DS.Motion.fade : DS.Motion.snappy, value: hovering)
    }

    private var label: Font { style.font }

    private func mark(_ state: TellMarkState, level: Float = 0, warning: Bool = false) -> some View {
        Group {
            if warning && glass {
                Image(systemName: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.palette).foregroundStyle(.black, DS.warning)
                    .frame(width: 18, height: 18)
            } else {
                TellStateMark(state: state, level: level, size: 16, onDark: !glass)
                    .overlay {
                        if warning { Circle().strokeBorder(DS.warning, lineWidth: 1).frame(width: 21, height: 21) }
                    }
            }
        }
    }

    /// Der Apfel bleibt beim Abbrechen sichtbar. Nur das kleine Abzeichen wechselt.
    private func recordSlot(locked: Bool, warning: Bool = false) -> some View {
        mark(Self.markState(audio), level: Float(HUDPill.glow(phase, levels)), warning: warning || audio.isFault)
            .overlay(alignment: .bottomTrailing) {
                if locked && !hovering && !glass {
                    Image(systemName: "lock.fill")
                        .font(DS.Typo.pillBadge)
                        .foregroundStyle(.primary)
                        .background(.background, in: Circle())
                        .offset(x: 2.5, y: 2.5)
                }
            }
            .frame(width: 18, height: 18)
            .overlay {
                if hovering {
                    Button(action: onCancel) {
                        Image(systemName: "xmark")
                            .font(DS.Typo.pillCancel).foregroundStyle(.white)
                            .frame(width: 13, height: 13)
                            .background(DS.pillTop, in: Circle())
                            .frame(width: 24, height: 24, alignment: .bottomTrailing)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Aufnahme abbrechen")
                }
            }
    }

    /// T1: Taste unten ohne Audio = gespannt (Elfenbein), echtes Audio = Vermilion mit Atem, Störung = Umriss
    static func markState(_ audio: AudioWatchdog.State) -> TellMarkState {
        switch audio {
        case .live: .listening
        case .waiting: .ready
        case .noSignal, .silent: .cold
        }
    }

    private var timerText: some View {
        Text(HUDPill.timer(elapsed))
            .font(label.monospacedDigit())
            .foregroundStyle(.primary)
            .lineLimit(1).fixedSize()
            // Kein `.numericText()`: CoreGraphics behält jede Zwischengröße der Ziffern, 25 MB je Minute sichtbarer Uhr
            .contentTransition(.identity)
            .animation(DS.Motion.respecting(DS.Motion.snappy), value: Int(elapsed))
    }

    /// Die Welle und die Zeit teilen sich eine Spur. Die Kapsel bleibt selbst bei 9:59 → 10:00 stabil.
    private var recordingMeter: some View {
        let timed = elapsed >= 5
        let track = CGFloat(style.bars) * (style.barWidth + style.barSpacing) - style.barSpacing + style.timerSpace
        return Waveform(levels: levels, style: style, active: audio == .live, expanded: !timed)
            .frame(width: track, alignment: .leading)
            .overlay(alignment: .trailing) {
                if timed { timerText.transition(.opacity.animation(DS.Motion.respecting(DS.Motion.fade.delay(0.10)))) }
            }
            .animation(DS.Motion.respecting(DS.Motion.gentle), value: timed)
    }

    @ViewBuilder private func rescue(_ reason: RescueReason, id: UUID?, privateUntil: String?) -> some View {
        let message = reason.message(privateUntil: privateUntil)
        let secondary = reason.closeTitle
        let close: () -> Void = {
            guard let id else { return }
            if reason.mayAlreadyBeInserted { onRescue(id, .alreadyThere) }
            else { onCloseRescue(id) }
        }
        mark(.ready, warning: true)
        Text(message).font(label).foregroundStyle(.primary).lineLimit(1)
        if hovering {
            Button(action: close) {
                if reason.mayAlreadyBeInserted {
                    Text(secondary).font(DS.Typo.pillCaption)
                        .frame(height: 24).contentShape(Rectangle())
                } else {
                    Image(systemName: "xmark").font(DS.Typo.pillMicro)
                        .frame(width: 20, height: 24).contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .fixedSize()
            .help(secondary)
            .transition(.opacity)
        }
        PillActionButton(title: reason.actionTitle, hovering: hovering) {
            if let id { onRescue(id, .recover) }
        }
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .hidden:
            EmptyView()
        case .recording(_, let locked):
            recordSlot(locked: locked)
            if glass && locked { Image(systemName: "lock.fill").font(.caption.bold()) }
            if let fault = audio.message {
                // Stille Audio-Fehler: eine ruhige orange Zeile statt Balken, die Aufnahme läuft weiter
                MicFaultLine(text: fault, font: label, showIcon: !glass)
                if elapsed >= 5 { timerText }
            } else {
                recordingMeter
            }
            if badge == .selection {
                Text("Umschreiben").font(DS.Typo.sectionLabel).foregroundStyle(DS.rewriteIndigoText)
            }
        case .recordingT3(let target, let shot, let permMissing):
            let warning = Self.shotWarning(t3Hint, permissionMissing: permMissing)
            recordSlot(locked: false, warning: warning)
            T3TargetChip(target: target, action: onT3Cycle)
            if let t3Hint {
                Text(t3Hint).font(DS.Typo.pillCaption.weight(warning ? .semibold : .medium))
                    .foregroundStyle(warning ? DS.warning : Color.primary).lineLimit(1)
                    .fixedSize().transition(.opacity)
            } else {
                Waveform(levels: levels, style: style, active: audio == .live)
            }
            AppShotPhotoToggle(armed: shot, permissionMissing: permMissing, action: onT3Camera)
        case .sendingT3(let target, let inComposer):
            mark(.processing)
            Text(inComposer ? "In \(target) …" : "An \(target) …").font(label).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
        case .sentT3(let target, let shot, let inComposer):
            // Der Treffer bestätigt allein (T1): kein grünes Häkchen
            TellHitDone(label: inComposer ? "App-Shot eingefügt" : "→ \(target)", font: label, spacing: style.spacing)
            if shot {
                Image(systemName: "camera.fill").font(DS.Typo.pillMicro).foregroundStyle(.primary)
            }
        case .copiedAppShot(let shot):
            TellHitDone(label: "App-Shot kopiert, mit", font: label, spacing: style.spacing)
            PillKeyCap(text: "⌘V")
            Text("einfügen").font(label).foregroundStyle(.primary).lineLimit(1).fixedSize()
            if shot {
                Image(systemName: "camera.fill").font(DS.Typo.pillMicro).foregroundStyle(.primary)
            }
        case .processing(_, let duration):
            // Die 250-ms-Schwelle liegt vor der ganzen Zeile, nie ein leeres Textfeld zeigen.
            mark(.processing)
            Text(badge == .selection ? "Umschreiben …" : "Wandle um …")
                .font(label).foregroundStyle(badge == .selection ? DS.rewriteIndigoText : .primary)
                .lineLimit(1).fixedSize()
            if let duration {
                Text(duration).font(label.monospacedDigit()).foregroundStyle(.primary)
            }
        case .working(let text):
            mark(.processing)
            Text(text).font(label).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
        case .done:
            TellHitDone(label: "Eingefügt", font: label, spacing: style.spacing)
        case .decided(let text, let action):
            TellHitDone(label: text, font: label, spacing: style.spacing)
            PillActionButton(title: action, hovering: hovering, action: onAction)
        case .rescued(let reason, let id, let privateUntil):
            rescue(reason, id: id, privateUntil: privateUntil)
        case .confirm(let text, let action):
            // z. B. „Snippet gespeichert“: der Apfel-Treffer bestätigt, kein grünes Häkchen
            TellHitDone(label: text, font: label, spacing: style.spacing)
            PillActionButton(title: action, hovering: hovering, action: onAction)
        case .sent:
            TellHitDone(label: "Gesendet", font: label, spacing: style.spacing)
            PillKeyCap(text: "↵")
        case .learned(let text):
            mark(.ready)
            Text(text).font(label).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
            Button(action: onUndo) {
                Text("Rückgängig").font(DS.Typo.pillCaption.weight(.semibold)).foregroundStyle(.primary)
                    .padding(.horizontal, 9).padding(.vertical, 3)
                    .background(Capsule().fill(Color.primary.opacity(hovering ? 0.24 : 0.16)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        case .clipboard:
            mark(.ready)
            Text("In Zwischenablage").font(label).foregroundStyle(.primary)
        case .message(let text):
            mark(.ready, warning: true)
            Text(text).font(label).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
        case .info(let text):
            mark(.ready)
            Text(text).font(label).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
        case .preview:
            mark(.ready)
            Waveform(levels: levels, style: style, peaks: false)
            Text("Ziehen zum Andocken").font(label).foregroundStyle(.primary)
        }
    }
}

/// NSVisualEffectView (.hudWindow, immer dunkel) hinter der Obsidian-Tönung.
struct HUDMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        v.appearance = NSAppearance(named: .darkAqua)
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

extension EnvironmentValues {
    /// Offscreen-Motion-Render: feste Uhr (s) statt laufender Animation für Spinner und Aufnahme-Punkt
    @Entry var glassPill = false
    @Entry var pillClock: Double? = nil
}

/// Modus der App-Shot-Pille (T13): als unsichtbares Präfix im Ziel-Text, gezeigt als gezeichnete Glyphe, nie als Emoji.
enum AppShotChipMode: Equatable {
    case draw, free, plain
    static let drawPrefix = "draw:"
    static let freePrefix = "free:"

    static func parse(_ target: String) -> (mode: AppShotChipMode, text: String) {
        if target.hasPrefix(drawPrefix) { return (.draw, String(target.dropFirst(drawPrefix.count))) }
        if target.hasPrefix(freePrefix) { return (.free, String(target.dropFirst(freePrefix.count))) }
        return (.plain, target)
    }

    static func label(_ mode: AppShotChipMode, _ text: String) -> String {
        switch mode {
        case .draw: drawPrefix + text
        case .free: freePrefix + text
        case .plain: text
        }
    }

    /// Anzahl gesicherter Bilder als Wort (statt Kamera-Emoji mit Zahl)
    static func shots(_ n: Int) -> String { n == 1 ? "1 Bild" : "\(n) Bilder" }

    var glyph: String? {
        switch self {
        case .draw: "pencil.tip"
        case .free: "cursorarrow"
        case .plain: nil
        }
    }
}

/// Ziel-Chip der T3-/App-Shot-Pille: Zeichnen (ruhiges Platin-Glas, Stift-Glyphe), Frei bedienen (Indigo, Zeiger-Glyphe),
/// normale Chats als `→ ORCHESTRATOR`. Vermilion bleibt beim Apfel/Audio (DESIGN.md §2).
struct T3TargetChip: View {
    var target: String
    var action: () -> Void
    private var parsed: (mode: AppShotChipMode, text: String) { AppShotChipMode.parse(target) }
    private var displayText: String { parsed.mode == .plain ? "→ \(parsed.text)" : parsed.text }
    private var chipFill: Color { parsed.mode == .draw ? DS.Clip.neutralChipFill : DS.t3Indigo.opacity(DS.t3ChipOpacity) }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let glyph = parsed.mode.glyph {
                    Image(systemName: glyph).font(DS.Typo.pillMicro.weight(.semibold)).foregroundStyle(.primary)
                }
                Text(displayText)
                    .font(DS.Typo.pillCaption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: DS.Shots.maxChipWidth)
            .fixedSize()
            .padding(.horizontal, 8)
            .frame(height: 19)
            .background(Capsule().fill(chipFill))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(parsed.mode == .plain ? "Ziel-Chat: Tab oder Klick wählt den nächsten" : "⌘ kurz drücken wechselt zwischen Zeichnen und Bedienen")
    }
}

/// Tastenkappe in der Pille (z. B. `⌘V` nach dem App-Shot): Glyphe auf leiser Fläche, kein Rahmen.
struct PillKeyCap: View {
    var text: String
    var body: some View {
        Text(text).font(DS.Typo.pillMicro.weight(.semibold)).foregroundStyle(.primary)
            .padding(.horizontal, 5).frame(height: 16)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.primary.opacity(0.12)))
            .fixedSize()
    }
}

/// Kamera der T3-Pille: aus (weiß 40 %), an (camera.fill, Vermilion), Freigabe fehlt (orange). Klick = S.
struct T3CameraButton: View {
    var armed: Bool
    var permissionMissing: Bool
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: armed ? "camera.fill" : "camera")
                .font(DS.Typo.pillMicro)
                .foregroundStyle(permissionMissing ? DS.warning : (armed ? DS.vermilionBright : Color.primary.opacity(0.65)))
                .overlay(alignment: .bottomTrailing) {
                    if permissionMissing {
                        Image(systemName: "exclamationmark.circle.fill").font(DS.Typo.pillBadge)
                            .foregroundStyle(DS.warning).background(Circle().inset(by: 1).fill(Color.black))
                            .offset(x: 3, y: 2)
                    }
                }
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(permissionMissing ? "Bildschirmaufnahme nicht erlaubt, Text geht ohne Bild" : "S oder Klick: Bildschirmfoto an/aus")
    }
}

/// Stille Audio-Fehler in der Pille: `mic.slash` + kurze Zeile in Warnorange (DESIGN.md › Warnung), nie ein Dialog, nie ein Ton.
struct MicFaultLine: View {
    var text: String
    var font: Font = DS.Typo.pillLabel
    var showIcon = true
    var body: some View {
        HStack(spacing: 5) {
            if showIcon {
                Image(systemName: "mic.slash.fill").font(DS.Typo.pillMicro.weight(.semibold)).foregroundStyle(DS.warning)
            }
            Text(text).font(font).foregroundStyle(.primary)
        }
        .lineLimit(1)
        .fixedSize()
        .transition(.opacity)
    }
}

/// Ein Knopf rechts in der Pille (`Wörtlich`, `Original`, `Einfügen`, `Rückgängig`): Kapsel, nimmt nie den Fokus.
struct PillActionButton: View {
    var title: String
    var hovering = false
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(DS.Typo.pillCaption.weight(.semibold)).foregroundStyle(.primary)
                .padding(.horizontal, 9).padding(.vertical, 3)
                .background(Capsule().fill(Color.primary.opacity(hovering ? 0.24 : 0.16)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
    }
}

/// Platin-Balken; laute Spitzen färben sich Vermilion und glühen leicht.
struct Waveform: View {
    @Environment(\.glassPill) private var glass
    var levels: [Float]
    var style: PillStyle = .compact

    var active = true
    var peaks = true
    var expanded = false

    /// Mittlere `n` Balken (kompakte Pille zeigt weniger, die Mitte bleibt die neueste)
    static func center(_ levels: [Float], _ n: Int) -> [Float] {
        guard levels.count > n else { return levels }
        return Array(levels.dropFirst((levels.count - n) / 2).prefix(n))
    }

    var body: some View {
        let bars = Self.center(levels, style.bars)
        // Gleichbleibende Identitäten halten die aktuelle Silbe beim Einblenden der Zeit in der Mitte.
        let extra: CGFloat = expanded ? style.timerSpace : 0
        let grow = extra / (3 * CGFloat(style.bars))
        let gap = style.barSpacing + (extra - grow * CGFloat(style.bars)) / CGFloat(style.bars - 1)
        HStack(spacing: gap) {
            ForEach(bars.indices, id: \.self) { i in
                let l = active ? CGFloat(min(1, max(0, bars[i]))) : 0
                let peak = peaks ? Double(max(0, (l - 0.55) * 1.8)) : 0
                Capsule()
                    .fill(glass ? AnyShapeStyle(Color.primary) : AnyShapeStyle(DS.platinum))
                    .opacity(0.55 + 0.42 * l)
                    .overlay(Capsule().fill(DS.vermilionBright.opacity(peak)))
                    .shadow(color: DS.vermilion.opacity(peak * 0.7), radius: 2.5)
                    .frame(width: style.barWidth + grow, height: 3 + (style.barMax - 3) * l)
            }
        }
        .frame(height: style.barMax)
        .animation(DS.reducedMotion ? nil : .linear(duration: 1.0 / 30), value: levels)
        .accessibilityHidden(true)
    }
}

// MARK: - Panel

/// NSHostingView, der den ersten Klick annimmt (Panel ist nie Key-Window).
final class HUDHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Nicht-aktivierendes Panel: stiehlt nie den Fokus, lässt sich aber ziehen.
final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    var onDragBegan: (() -> Void)?
    var onDragMoved: (() -> Void)?
    var onDragEnded: (() -> Void)?
    private(set) var isDragging = false
    /// Geschwindigkeit (pt/s) beim Loslassen, für den Wurf zum Anker
    private(set) var releaseVelocity = CGVector.zero
    private var downScreen: NSPoint?
    private var downOrigin = NSPoint.zero
    private var dragSamples: [HUDFlick.Sample] = []

    init(size: NSSize) {
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.nonactivatingPanel, .borderless],
                   backing: .buffered, defer: false)
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        canHide = false
        isReleasedWhenClosed = false
        isMovable = false   // wir ziehen selbst (mit Snap), nie das System
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    override func sendEvent(_ e: NSEvent) {
        switch e.type {
        case .leftMouseDown:
            downScreen = NSEvent.mouseLocation
            downOrigin = frame.origin
            isDragging = false
            releaseVelocity = .zero
            dragSamples = [HUDFlick.Sample(t: e.timestamp, p: NSEvent.mouseLocation)]
            super.sendEvent(e)
        case .leftMouseDragged:
            guard let start = downScreen else { super.sendEvent(e); return }
            let now = NSEvent.mouseLocation
            if !isDragging {
                guard hypot(now.x - start.x, now.y - start.y) > 3 else { return }
                isDragging = true
                cancelPendingClick(e)
                onDragBegan?()
            }
            setFrameOrigin(NSPoint(x: downOrigin.x + now.x - start.x, y: downOrigin.y + now.y - start.y))
            dragSamples.append(HUDFlick.Sample(t: e.timestamp, p: now))
            if dragSamples.count > 24 { dragSamples.removeFirst(dragSamples.count - 24) }
            onDragMoved?()
        case .leftMouseUp:
            downScreen = nil
            if isDragging {
                releaseVelocity = HUDFlick.velocity(dragSamples, releasedAt: e.timestamp)
                dragSamples = []
                isDragging = false
                onDragEnded?()
                return
            }
            super.sendEvent(e)
        default:
            super.sendEvent(e)
        }
    }

    func cancelDrag() {
        downScreen = nil
        isDragging = false
    }

    /// Ziehen beginnt auf einem Knopf (× / Rückgängig): Klick weit außerhalb beenden, damit er nicht auslöst.
    private func cancelPendingClick(_ e: NSEvent) {
        if let up = NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: -10_000, y: -10_000), modifierFlags: [],
                                       timestamp: e.timestamp, windowNumber: windowNumber, context: nil,
                                       eventNumber: e.eventNumber, clickCount: 1, pressure: 0) {
            super.sendEvent(up)
        }
    }
}

/// Dezenter Zielrahmen am nächsten Snap-Punkt während des Ziehens.
final class SnapGuidePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 180, height: DS.pillHeight),
                   styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        canHide = false
        isReleasedWhenClosed = false
        alphaValue = 0
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let guide = ZStack {
            Capsule().fill(Color.white.opacity(0.10))
            Capsule().strokeBorder(Color.black.opacity(0.18), lineWidth: 2)
            Capsule().strokeBorder(Color.white.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        }
        contentView = NSHostingView(rootView: guide)
    }

    func show(at rect: NSRect, below other: NSWindow) {
        if frame != rect {
            if alphaValue > 0, !DS.reducedMotion {
                NSAnimationContext.runAnimationGroup { c in
                    c.duration = 0.14
                    c.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    animator().setFrame(rect, display: true)
                }
            } else {
                setFrame(rect, display: true)
            }
        }
        if !isVisible { order(.below, relativeTo: other.windowNumber) }
        if alphaValue < 1 {
            NSAnimationContext.runAnimationGroup { c in c.duration = 0.12; animator().alphaValue = 1 }
        }
    }

    func hide() {
        guard isVisible else { return }
        NSAnimationContext.runAnimationGroup({ c in c.duration = 0.12; animator().alphaValue = 0 },
                                             completionHandler: { [weak self] in
            MainActor.assumeIsolated { if self?.alphaValue == 0 { self?.orderOut(nil) } }
        })
    }
}

// MARK: - Controller

@MainActor
final class HUDController {
    /// Luft um die Pille im Panel (Schatten, Auftauchen aus der Kante), Panel selbst ist fest
    /// (34 pt: unter bzw. über der Pille hat auch die Tasten-Legende der ersten App-Shots Platz)
    static let inset: CGFloat = 34
    static let panelSize = NSSize(width: 672, height: DS.pillHeight + 2 * inset)
    /// Abstand der Pille vom sichtbaren Bildschirmrand
    static let margin: CGFloat = 14
    /// Ruhige Erfolgs-Pille: kurz sichtbar, dann sofort Platz für das nächste Diktat (150 ms statt ~1,35 s).
    static let successHold: TimeInterval = DS.Motion.hitDuration

    /// Der Verlauf liest das laufende HUD nur während eines Diktats. Kein zweiter Pegel oder Taktgeber.
    private(set) static weak var liveModel: HUDModel?
    /// Abschuss für `ArrowShot`: das Signet links in der Pille
    var arrowOrigin: NSPoint { NSPoint(x: pillScreenRect.minX + 20, y: pillScreenRect.midY) }
    let model = HUDModel()
    private let panel = HUDPanel(size: HUDController.panelSize)
    private let guide = SnapGuidePanel()
    private var hideTask: Task<Void, Never>?
    private var orderOutTask: Task<Void, Never>?
    private var hoverTimer: Timer?
    private var anchorObservation: AnyCancellable?
    private var screenObservation: AnyCancellable?
    /// Name des Bildschirms, auf dem die Pille gerade sitzt
    private var placedScreenName: String?
    /// Session-ID, der `model.recordingStart` gehört (kein Neustart der Uhr bei HUD-Updates derselben Session)
    private var recordingSessionID: Int?

    init() {
        Self.liveModel = model
        // Schließen blendet nur die Pille aus. Das Diktat bleibt im Rettungs-Puffer.
        model.onCloseRescue = { [weak self] id in
            guard let self, case .rescued(_, let current, _) = self.model.phase, current == id else { return }
            self.hide()
        }
        let host = HUDHostingView(rootView: HUDView(model: model))
        host.frame = NSRect(origin: .zero, size: Self.panelSize)
        panel.contentView = host
        host.layoutSubtreeIfNeeded()   // verborgenen Zustand einmal auswerten: das erste Auftauchen federt schon
        model.anchor = Settings.shared.hudAnchor
        panel.onDragBegan = { [weak self] in self?.updateGuide() }
        panel.onDragMoved = { [weak self] in self?.updateGuide() }
        panel.onDragEnded = { [weak self] in self?.dragEnded() }
        anchorObservation = Settings.shared.$hudAnchor.dropFirst().removeDuplicates().sink { [weak self] a in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.anchorChanged(a) } }
        }
        screenObservation = Settings.shared.$hudScreenName.dropFirst().removeDuplicates().sink { [weak self] name in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.screenChanged(name) } }
        }
    }

    var isVisible: Bool { model.phase != .hidden }

    /// T1: „Verarbeiten“ erst ab 250 ms. Bis dahin bleibt der letzte Zustand stehen, kurze Umwandlungen gehen direkt
    /// in den Treffer über (kein Flackern).
    private var gate = PillPhaseGate()
    private var gateTask: Task<Void, Never>?

    func armCancel(until deadline: TimeInterval) {
        guard model.phase.isRecording, deadline >= ProcessInfo.processInfo.systemUptime else { return }
        model.cancelHintUntil = deadline
        announce(HUDPill.cancelPrompt)
    }

    func show(_ phase: HUDPhase, hideAfter: TimeInterval? = nil, sessionID: Int? = nil) {
        if !phase.isRecording { model.cancelHintUntil = nil }
        gateTask?.cancel(); gateTask = nil
        hideTask?.cancel()
        orderOutTask?.cancel()
        let now = ProcessInfo.processInfo.systemUptime
        guard let due = gate.request(phase, at: now) else {
            // Das Mikrofon ist bereits aus. Während der kurzen Wartezeit das Signal zurücknehmen.
            if model.phase.isRecording { model.audio = .waiting }
            let since = gate.pending?.since ?? now
            let remaining = max(0, PillPhaseGate.delay - (now - since))
            gateTask = Task { [weak self] in
                if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
                guard !Task.isCancelled, let self, let due = self.gate.fire(at: ProcessInfo.processInfo.systemUptime) else { return }
                self.apply(due, hideAfter: hideAfter, sessionID: sessionID)
            }
            return
        }
        apply(due, hideAfter: hideAfter, sessionID: sessionID)
    }

    nonisolated static func shouldResetRecordingStart(sessionID: Int?, previousSessionID: Int?, wasRecording: Bool) -> Bool {
        if let sessionID { return previousSessionID != sessionID }
        return !wasRecording
    }

    private func apply(_ phase: HUDPhase, hideAfter: TimeInterval?, sessionID: Int? = nil) {
        guard phase != .hidden else { hide(); return }
        if phase.isRecording, Self.shouldResetRecordingStart(sessionID: sessionID, previousSessionID: recordingSessionID,
                                                             wasRecording: model.phase.isRecording) {
            model.recordingStart = Date()
        }
        if phase.isRecording, let sessionID { recordingSessionID = sessionID }
        switch phase {
        case .decided, .confirm, .learned:
            break   // frisch gesetzte Aktions-/Rückgängig-Closures gehören zu dieser Phase
        default:
            model.onAction = nil
            model.onUndo = nil
        }
        present()
        if phase != model.phase, let text = PillSpeech.announcement(phase) { announce(text) }
        model.phase = phase
        if let hideAfter { scheduleHide(after: hideAfter) }
    }

    /// Vorschau aus den Einstellungen (nie während einer Aufnahme/Verarbeitung)
    func preview() {
        guard !model.phase.isBusy else { return }
        show(.preview, hideAfter: 6)
    }

    func hide() {
        gateTask?.cancel(); gateTask = nil
        gate.cancel()
        hideTask?.cancel()
        // Alle per-Diktat-Closures freigeben (sie halten sonst Ergebnis/Beleg/Auswahl bis zum nächsten Diktat fest).
        model.onAction = nil
        model.onUndo = nil
        model.phase = .hidden
        model.hovering = false
        panel.cancelDrag()
        panel.ignoresMouseEvents = true
        guide.hide()
        stopHoverTracking()
        orderOutTask?.cancel()
        orderOutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.3))
            guard !Task.isCancelled, let self, self.model.phase == .hidden else { return }
            self.panel.orderOut(nil)
            // unsichtbar: auf die ruhende Vorschau umschalten, ohne Morph-Animation (nichts läuft im Leerlauf)
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { self.model.orderedOut = true }
        }
    }

    func push(level: Float) { model.push(level: level) }

    /// Audio-Zustand der Aufnahme setzen; Störungen bekommt ein Bildschirmleser genau einmal angesagt.
    func setAudio(_ state: AudioWatchdog.State) {
        guard model.audio != state else { return }
        model.audio = state
        if let text = state.message { announce(text) }
    }

    private func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
    func resetLevels() { model.resetLevels() }

    // MARK: Position

    /// Panel-Ursprung für einen Anker: Pille sitzt `margin` vom Rand, Panel-Luft wird abgezogen.
    static func panelOrigin(_ anchor: HUDAnchor, in visibleFrame: NSRect) -> NSPoint {
        anchor.origin(for: panelSize, in: visibleFrame, margin: margin - inset)
    }

    /// Lage der Pille im Panel bei gegebenem Anker (Pille ist je nach Anker links/mittig/rechts ausgerichtet).
    static func pillOffset(_ anchor: HUDAnchor, pill: NSSize) -> NSPoint {
        let x: CGFloat
        if anchor.isLeft { x = inset } else if anchor.isRight { x = panelSize.width - inset - pill.width }
        else { x = (panelSize.width - pill.width) / 2 }
        return NSPoint(x: x, y: (panelSize.height - pill.height) / 2)
    }

    var pillScreen: NSScreen? { panel.screen }
    var pillScreenRect: NSRect {
        let o = Self.pillOffset(model.anchor, pill: model.pillSize)
        return NSRect(origin: NSPoint(x: panel.frame.minX + o.x, y: panel.frame.minY + o.y), size: model.pillSize)
    }

    private static func screen(containing p: NSPoint) -> NSScreen? {
        let all = NSScreen.screens
        return HUDScreenInfo.resolve(pinned: "", among: all.map { HUDScreenInfo(name: $0.localizedName, frame: $0.frame) }, mouse: p)
            .map { all[$0] } ?? NSScreen.main
    }

    /// Gemerkter Bildschirm (Ziehen oder Einstellung), sonst der mit der Maus.
    static func targetScreen(pinned: String = Settings.shared.hudScreenName, mouse: NSPoint = NSEvent.mouseLocation) -> NSScreen? {
        let all = NSScreen.screens
        return HUDScreenInfo.resolve(pinned: pinned, among: all.map { HUDScreenInfo(name: $0.localizedName, frame: $0.frame) }, mouse: mouse)
            .map { all[$0] } ?? NSScreen.main
    }

    private func present() {
        if model.orderedOut { model.orderedOut = false }
        let screen = Self.targetScreen()
        // Im Modus „Aktiver Bildschirm (Maus)“ folgt die Pille auch dann sofort dem Maus-Monitor, wenn sie
        // gerade noch auf einem anderen Monitor ausblendete.
        let followMouseSwitch = Settings.shared.hudScreenName.isEmpty && screen?.localizedName != placedScreenName
        if (!(panel.isVisible && isVisible) || followMouseSwitch), let screen {
            let anchor = Settings.shared.hudAnchor
            withTransaction(Transaction(animation: nil)) { model.anchor = anchor }
            panel.setFrameOrigin(Self.panelOrigin(anchor, in: screen.visibleFrame))
            placedScreenName = screen.localizedName
        }
        panel.orderFrontRegardless()
        startHoverTracking()
    }

    /// Anker in den Einstellungen geändert: sichtbar? dann hingleiten.
    private func anchorChanged(_ a: HUDAnchor) {
        guard a != model.anchor, !panel.isDragging else { return }
        guard isVisible, panel.isVisible else {
            withTransaction(Transaction(animation: nil)) { model.anchor = a }
            return
        }
        guard let screen = Self.screen(containing: NSPoint(x: pillScreenRect.midX, y: pillScreenRect.midY)) else { return }
        move(to: a, on: screen)
    }

    /// Bildschirm in den Einstellungen gewählt: sichtbare Pille gleitet auf ihn (gleicher Anker).
    private func screenChanged(_ name: String) {
        guard isVisible, panel.isVisible, !panel.isDragging, let screen = Self.targetScreen(pinned: name),
              screen.localizedName != placedScreenName else { return }
        move(to: model.anchor, on: screen)
    }

    /// Neu ausrichten ohne Sprung, dann zum Anker gleiten (0,22 s ease-out, sofort bei Reduced Motion).
    private func move(to anchor: HUDAnchor, on screen: NSScreen) {
        let pill = pillScreenRect
        let newOffset = Self.pillOffset(anchor, pill: pill.size)
        withTransaction(Transaction(animation: nil)) { model.anchor = anchor }
        panel.setFrameOrigin(NSPoint(x: pill.minX - newOffset.x, y: pill.minY - newOffset.y))
        placedScreenName = screen.localizedName
        let target = NSRect(origin: Self.panelOrigin(anchor, in: screen.visibleFrame), size: Self.panelSize)
        if DS.reducedMotion {
            panel.setFrame(target, display: true)
        } else {
            // Dauer wächst leicht mit dem Weg (höchstens 0,28 s), Kurve bremst weich ab wie eine Feder ohne Überschwingen
            let d = hypot(target.minX - panel.frame.minX, target.minY - panel.frame.minY)
            NSAnimationContext.runAnimationGroup { c in
                c.duration = min(DS.Motion.dockMaxDuration, 0.18 + Double(d) / 9_000)
                c.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
                panel.animator().setFrame(target, display: true)
            }
        }
    }

    /// Nächster Anker auf dem Bildschirm mit der Maus; mit `velocity` wird der Wurf 0,08 s nach vorn projiziert.
    private func nearestAnchor(velocity: CGVector = .zero) -> (HUDAnchor, NSScreen)? {
        guard let screen = Self.screen(containing: NSEvent.mouseLocation) else { return nil }
        let pill = pillScreenRect
        let o = HUDFlick.project(pill.origin, velocity: velocity)
        return (HUDAnchor.nearest(to: o, panelSize: pill.size, in: screen.visibleFrame, margin: Self.margin), screen)
    }

    private func updateGuide() {
        guard let (a, screen) = nearestAnchor() else { return }
        let size = model.pillSize
        let rect = NSRect(origin: a.origin(for: size, in: screen.visibleFrame, margin: Self.margin), size: size)
        guide.show(at: rect, below: panel)
    }

    private func dragEnded() {
        guide.hide()
        guard let (a, screen) = nearestAnchor(velocity: panel.releaseVelocity) else { return }
        move(to: a, on: screen)   // setzt model.anchor + placedScreenName: die Beobachter greifen danach nicht mehr
        // Anker immer merken; Bildschirm nur dann festpinnen, wenn der Nutzer ihn bereits auf einen festen Monitor gestellt hat
        // (sonst bleibt „Aktiver Bildschirm (Maus)“ erhalten und die Pille folgt weiter über alle Monitore).
        Settings.shared.hudAnchor = a
        if !Settings.shared.hudScreenName.isEmpty {
            Settings.shared.hudScreenName = screen.localizedName
        }
    }

    // MARK: Hover + Durchklicken

    /// Panel ist breiter als die Pille: Maus nur über der Pille annehmen, sonst durchklicken lassen.
    /// Gleichzeitig Hover-Zustand (× zeigen, Ausblenden pausieren) – unabhängig von Key-Window/Tracking-Areas.
    private func startHoverTracking() {
        guard hoverTimer == nil else { return }
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickHover() }
        }
        tickHover()
    }

    private func stopHoverTracking() {
        hoverTimer?.invalidate()
        hoverTimer = nil
    }

    private func tickHover() {
        guard isVisible else { return }
        if panel.isDragging { panel.ignoresMouseEvents = false; return }
        let inside = pillScreenRect.insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation)
        if panel.ignoresMouseEvents == inside { panel.ignoresMouseEvents = !inside }
        if model.hovering != inside { model.hovering = inside }
    }

    // MARK: Ausblenden

    /// Ausblenden nach `delay`; pausiert, solange die Maus über der Pille ist oder gezogen wird.
    private func scheduleHide(after delay: TimeInterval) {
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            var paused = false
            while !Task.isCancelled, let self {
                if self.model.hovering || self.panel.isDragging {
                    paused = true
                    try? await Task.sleep(for: .milliseconds(300))
                    continue
                }
                if paused { paused = false; try? await Task.sleep(for: .milliseconds(900)); continue }
                break
            }
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }
}

/// Rein, testbar (T1): Verarbeiten-Zustände (`processing`, `sendingT3`) erscheinen erst, wenn sie 250 ms stehen.
/// Kommt vorher ein anderer Zustand (Treffer, Hinweis), wird der wartende verworfen.
struct PillPhaseGate {
    nonisolated static let delay: TimeInterval = 0.25
    private(set) var pending: (phase: HUDPhase, since: TimeInterval)?

    static func isDeferred(_ p: HUDPhase) -> Bool {
        switch p {
        case .processing, .sendingT3: true
        default: false
        }
    }

    /// Zustand, der sofort gezeigt wird; nil = warten (der letzte Zustand bleibt stehen).
    /// Derselbe wartende Zustand erneut angefragt lässt `since` unverändert (kein Timer-Reset, sonst wird
    /// „Wandle um …“ bei laufenden Statusmeldungen nie sichtbar).
    mutating func request(_ p: HUDPhase, at t: TimeInterval) -> HUDPhase? {
        if Self.isDeferred(p) {
            if let pending, pending.phase == p { return nil }
            pending = (p, t)
            return nil
        }
        pending = nil
        return p
    }

    /// Nach Ablauf: wartender Zustand, wenn er noch gilt und lange genug stand
    mutating func fire(at t: TimeInterval) -> HUDPhase? {
        guard let p = pending, t - p.since >= Self.delay - 0.001 else { return nil }
        pending = nil
        return p.phase
    }

    mutating func cancel() { pending = nil }
}
