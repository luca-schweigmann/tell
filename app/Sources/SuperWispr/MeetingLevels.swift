import AppKit
import SwiftUI
import TellMeetings

/// Aktueller Pegel einer Meeting-Spur. Der Audio-Thread schreibt RMS und Zeit (`record`), die Ansicht liest bis zu
/// 30-mal pro Sekunde (`perceptual`). Dieselbe dB-Kurve wie die Pille: `rms → 20·log10 → (dB + 46)/36 → ^0,82`.
final class MeetingLevel: @unchecked Sendable {
    private let lock = NSLock()
    private var rms: Float = 0
    private var at: Double = -.infinity

    /// ohne neue Frames fällt der Pegel nach dieser Zeit auf 0 (stumme Spur zeigt eine flache Linie)
    static let staleAfter = 0.35

    func record(rms: Float, now: Double) { lock.withLock { self.rms = rms; at = now } }

    func reset() { lock.withLock { rms = 0; at = -.infinity } }

    /// 0…1, wahrgenommen; 0 wenn die letzten Frames älter als `staleAfter` sind
    func perceptual(now: Double) -> Float {
        let (r, t) = lock.withLock { (rms, at) }
        guard now - t <= Self.staleAfter else { return 0 }
        return AudioCapture.perceptualLevel(rms: r)
    }
}

/// Senke vor dem RAM-Puffer: misst den RMS jedes Blocks für die Mini-Pegel, dann weiter an die eigentliche Senke.
final class MeetingLevelTap: TrackSink, @unchecked Sendable {
    let inner: any TrackSink
    let level: MeetingLevel
    private let clock: @Sendable () -> Double

    init(_ inner: any TrackSink, level: MeetingLevel, clock: @escaping @Sendable () -> Double) {
        self.inner = inner; self.level = level; self.clock = clock
    }

    func routeChanged() { inner.routeChanged() }

    func append(_ samples: [Int16], t: Double) {
        if !samples.isEmpty {
            var acc: Float = 0
            for s in samples { let v = Float(s) / 32_768; acc += v * v }
            level.record(rms: (acc / Float(samples.count)).squareRoot(), now: clock())
        }
        inner.append(samples, t: t)
    }
}

/// „Leave dictation out of meetings“: ersetzt die Mikrofon-Samples der Meeting-Spur während eines Diktats durch
/// exakt gleich lange Stille. Zeitachse, Spool und Video-Ton bleiben dadurch synchron; im Transkript taucht das
/// private Chat-Diktat nie als „Ich“-Zeile auf.
final class MeetingDictationGate: TrackSink, @unchecked Sendable {
    let inner: any TrackSink
    private let lock = NSLock()
    /// Token des Diktats, das gerade stumm geschaltet ist (nil = Spur läuft normal)
    private var owner: Int?

    init(_ inner: any TrackSink) { self.inner = inner }

    var isMuted: Bool { lock.withLock { owner != nil } }

    func begin(_ token: Int) { lock.withLock { owner = token } }

    func end(_ token: Int) {
        lock.withLock { if owner == token { owner = nil } }
    }

    func routeChanged() { inner.routeChanged() }

    func append(_ samples: [Int16], t: Double) {
        let muted = lock.withLock { owner != nil }
        if muted {
            inner.append([Int16](repeating: 0, count: samples.count), t: t)
        } else {
            inner.append(samples, t: t)
        }
    }
}

/// Glättung wie die Pille (schneller Anstieg 0,55, ruhiges Abklingen 0,18) und ein kurzer Verlauf für die 5 Balken.
@MainActor
final class MeetingLevelSmoother {
    private(set) var value: Float = 0
    private(set) var history: [Float] = Array(repeating: 0, count: 5)
    private var started = false
    private var frame = 0

    func step(_ target: Float) -> [Float] {
        if !started {
            // erstes Bild: gleich ein ruhiger Verlauf statt eines einzelnen Balkens
            value = target; started = true
            history = [0.62, 0.86, 1, 0.9, 0.74].map { $0 * target }
            return history
        }
        value += (target - value) * (target > value ? 0.55 : 0.18)
        frame += 1
        // alle 3 Bilder (10 pro Sekunde) rückt der Verlauf weiter: die Balken leben, ohne zu flackern
        if frame % 3 == 0 || history.allSatisfy({ $0 == 0 }) { history = Array(history.dropFirst()) + [value] }
        else { history[history.count - 1] = value }
        return history
    }
}

/// Mini-Pegel im Meeting-Kopf: 5 Platin-Balken, 14 pt hoch, Wort daneben (`Du`, `Call`). Höchstens 30 Bilder/s.
/// `warn` färbt das Wort orange (Spur kommt nicht an), die Balken liegen dann flach.
struct MeetingLevelMeter: View {
    let label: String
    let level: MeetingLevel
    var warn = false
    var active = true
    /// monotone Uhr wie im Controller (Render und Selftest: virtuell)
    let now: () -> Double

    static let fps: Double = 30
    static let barCount = 5
    static let height: CGFloat = 14
    static let barWidth: CGFloat = 2.5
    static let barGap: CGFloat = 2
    /// Mitte am höchsten, wie ein Klang
    static let profile: [CGFloat] = [0.55, 0.8, 1.0, 0.8, 0.55]

    @State private var smoother = MeetingLevelSmoother()
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 5) {
            TimelineView(.animation(minimumInterval: 1 / Self.fps, paused: !active)) { _ in
                bars(warn || !active ? Array(repeating: 0, count: Self.barCount) : smoother.step(level.perceptual(now: now())))
            }
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(warn ? DS.warning : DS.detail)
                .fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(warn ? "\(label): kein Ton" : label)
    }

    private func bars(_ values: [Float]) -> some View {
        HStack(alignment: .center, spacing: Self.barGap) {
            ForEach(0..<Self.barCount, id: \.self) { i in
                let v = CGFloat(values[i]) * Self.profile[i]
                RoundedRectangle(cornerRadius: Self.barWidth / 2, style: .continuous)
                    .fill(fill)
                    .opacity(0.55 + 0.42 * Double(min(1, v)))
                    .frame(width: Self.barWidth, height: max(Self.barWidth, Self.height * v))
            }
        }
        .frame(height: Self.height)
    }

    /// Platin im Dunkeln, Obsidian-Tinte im Hellen (Platin wäre auf Weiß unsichtbar)
    private var fill: LinearGradient {
        scheme == .dark
            ? DS.platinum
            : LinearGradient(colors: [Color(red: 0.23, green: 0.24, blue: 0.28), DS.pillBottom], startPoint: .top, endPoint: .bottom)
    }
}

/// Tell-Signet im Meeting-Kopf: das Apfel-Zustandssystem (T1). Bereit (gespannt) ohne Ton, hört ab echtem Ton und
/// atmet mit dem Pegel (1,00 bis 1,06), nie nach Uhr.
struct MeetingHeaderMark: View {
    let isLive: Bool
    /// 0…1, geglätteter Pegel der lauteren Spur
    var level: Float = 0

    var body: some View {
        TellStateMark(state: isLive ? .listening : .ready, level: isLive ? level : 0, size: 15, onDark: false)
            .accessibilityLabel(isLive ? "Aufnahme läuft, Ton kommt an" : "Aufnahme läuft, wartet auf Ton")
            .accessibilityValue(isLive ? "Mikrofon und Systemton kommen an" : "Noch kein Signal auf beiden Spuren")
    }
}
