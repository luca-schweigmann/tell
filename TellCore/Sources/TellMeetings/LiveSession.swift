import Foundation
import TellCore

// Bausteine für die laufende Meeting-Ansicht (Mac und später iOS): Zeitanker je Notizzeile, Schnitt des RAM-Audios
// an Pausen fürs Live-Transkript, Sprecherrolle aus der Spur. Alles rein, ohne UI und ohne Dateizugriff.

/// Wer im Live-Transkript spricht, abgeleitet aus der Spur (nicht bewiesen, siehe `SpeakerAttribution`).
public enum SpeakerRole: String, Sendable, CaseIterable {
    /// Mikrofonspur des Geräts
    case me
    /// Systemaudio der Call-App
    case them
    /// Raum-Aufnahme
    case room
}

extension TranscriptSegment {
    public var role: SpeakerRole {
        switch source {
        case .microphone: .me
        case .system: .them
        case .room: .room
        }
    }
}

/// Meeting-Zeit als Zeitmarke: `04:12`, ab einer Stunde `1:04:12`.
public enum MeetingTime {
    public static func label(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        let h = s / 3600, m = (s % 3600) / 60, r = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, r) : String(format: "%02d:%02d", m, r)
    }
}

/// Notiz-Editor: ein Absatz ist eine Notiz. Der Editor merkt sich je Absatz eine ID (als Textattribut); nach jeder
/// Änderung vergibt `reconcile` IDs und Zeitanker neu. Regeln:
/// - Neue Zeile: Zeitanker beim ersten Zeichen (nicht schon beim Zeilenumbruch).
/// - Spätere Bearbeitung verschiebt den Anker nie, sie setzt nur `editedAt`.
/// - Wird eine Zeile geteilt, behält der Teil mit dem alten Wortlaut die ID, der andere wird neu.
/// - Eine geleerte Zeile verliert ihren Anker (neu getippt ist ein neuer Gedanke).
public enum NoteParagraphs {
    public struct Paragraph: Sendable, Equatable {
        public var id: String?
        public var text: String
        public init(id: String?, text: String) { self.id = id; self.text = text }
    }

    public struct Stamp: Codable, Sendable, Equatable {
        public var typedAt: Double?
        public var editedAt: Double?
        public var text: String
        public init(typedAt: Double?, editedAt: Double? = nil, text: String) {
            self.typedAt = typedAt; self.editedAt = editedAt; self.text = text
        }
    }

    public struct Result: Sendable, Equatable {
        /// ID je Absatz, gleiche Reihenfolge wie die Eingabe
        public var ids: [String]
        /// nur für die übergebenen Absätze
        public var stamps: [String: Stamp]
    }

    public static func reconcile(_ paragraphs: [Paragraph], stamps old: [String: Stamp], now: Double,
                                 newID: () -> String) -> Result {
        // Doppelte IDs (Zeile geteilt): Behalten darf der Absatz mit dem alten Wortlaut, sonst der erste.
        var keeper: [String: Int] = [:]
        for (i, p) in paragraphs.enumerated() {
            guard let id = p.id else { continue }
            if let k = keeper[id] {
                if paragraphs[k].text != old[id]?.text, p.text == old[id]?.text { keeper[id] = i }
            } else {
                keeper[id] = i
            }
        }
        var ids: [String] = []
        var stamps: [String: Stamp] = [:]
        for (i, p) in paragraphs.enumerated() {
            let id: String
            var stamp: Stamp
            if let pid = p.id, keeper[pid] == i {
                id = pid
                stamp = old[pid] ?? Stamp(typedAt: nil, text: "")
            } else {
                id = newID()
                stamp = Stamp(typedAt: nil, text: "")
            }
            let text = p.text.trimmingCharacters(in: .whitespaces)
            if text.isEmpty {
                stamp = Stamp(typedAt: nil, text: "")
            } else if stamp.typedAt == nil {
                stamp = Stamp(typedAt: now, text: p.text)
            } else if stamp.text != p.text {
                stamp.editedAt = now
                stamp.text = p.text
            }
            ids.append(id)
            stamps[id] = stamp
        }
        return Result(ids: ids, stamps: stamps)
    }

    /// Nicht-leere Absätze als Meeting-Notizen, in Editor-Reihenfolge und wörtlich.
    public static func notes(ids: [String], stamps: [String: Stamp]) -> [MeetingNote] {
        ids.compactMap { id in
            guard let s = stamps[id], let t = s.typedAt, !s.text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return MeetingNote(id: id, text: s.text, typedAtOffset: t, editedAtOffset: s.editedAt)
        }
    }
}

/// Schneidet das RAM-Audio einer Spur fürs Live-Transkript an einer Pause: früh genug, dass der Text nach wenigen
/// Sekunden steht, nie mitten im Wort. Ohne Pause wird spätestens bei `maxChunk` am leisesten Moment geschnitten.
public struct PauseCutter: Sendable {
    public var rate = 16_000
    /// vorher wird nicht geschnitten (kurze Stücke erkennt das Modell schlechter)
    public var minChunk: Double = 3
    /// spätestens hier wird geschnitten
    public var maxChunk: Double = 9
    /// so lange muss es leise sein
    public var pause: Double = 0.3
    /// RMS-Schwelle für „leise“ (wie `StreamCut.pauseRMS`)
    public var quietRMS: Float = 0.006
    private var maxQuietRMS: Float?
    public init() {}

    public static var meeting: Self {
        var cutter = Self()
        cutter.minChunk = 2.5
        cutter.maxChunk = 6
        cutter.quietRMS = 0.0008 // −62 dBFS
        cutter.maxQuietRMS = 0.012 // −38 dBFS
        return cutter
    }

    static let frame = 160   // 10 ms

    /// RMS eines einzelnen 10-ms-Frames (`PauseCutter.frame` Samples ab `offset`).
    static func rmsOfFrame(_ samples: UnsafeBufferPointer<Int16>, offset: Int) -> Float {
        var acc: Float = 0
        for i in offset..<(offset + frame) {
            let v = Float(samples[i]) / 32_768
            acc += v * v
        }
        return (acc / Float(frame)).squareRoot()
    }

    func frameRMS(_ s: [Int16], limit: Int = .max) -> [Float] {
        let frames = min(s.count / Self.frame, limit)
        var out = [Float](repeating: 0, count: frames)
        s.withUnsafeBufferPointer { p in
            for f in 0..<frames {
                out[f] = Self.rmsOfFrame(p, offset: f * Self.frame)
            }
        }
        return out
    }

    /// Leiseste 50 ms plus knapp 4 dB Spielraum für schwankendes Raumrauschen.
    /// Ohne Pegelabfall um mindestens 6 dB bleibt die feste Untergrenze, auch bei leisem Dauerton.
    private func pauseThreshold(frames: Int, rmsAt: (Int) -> Float) -> Float {
        guard let maxQuietRMS else { return quietRMS }
        var floor = Float.greatestFiniteMagnitude, peak: Float = 0
        for end in stride(from: 5, through: frames, by: 5) {
            var level: Float = 0
            for i in (end - 5)..<end { level += rmsAt(i) }
            level /= 5
            floor = min(floor, level)
            peak = max(peak, level)
        }
        return max(quietRMS, min(maxQuietRMS, floor * 1.5, peak * 0.5))
    }

    /// Schnittindex (Samples ab Anfang) aus vorberechneten 10-ms-Frame-RMS-Werten (O(Frames), ohne Sample-Scan
    /// und ohne `[Float]`-Allokation). Semantisch identisch zu `cut(_ samples: [Int16])`.
    public func cut(frameCount: Int, rmsAt: (Int) -> Float) -> Int? {
        let fps = rate / Self.frame
        let minF = Int(minChunk * Double(fps)), maxF = Int(maxChunk * Double(fps)), pauseF = max(1, Int(pause * Double(fps)))
        guard frameCount >= minF + pauseF else { return nil }
        let threshold = pauseThreshold(frames: min(frameCount, maxF), rmsAt: rmsAt)
        // erste Pause nach minChunk: Schnitt in ihrer Mitte
        var run = 0
        for f in minF..<min(frameCount, maxF) {
            run = rmsAt(f) < threshold ? run + 1 : 0
            if run >= pauseF { return (f - pauseF / 2) * Self.frame }
        }
        guard frameCount >= maxF else { return nil }
        // keine Pause: leisester 120-ms-Moment in den letzten 3 s vor maxChunk
        let win = 12
        let searchStart = max(minF, maxF - 3 * fps)
        let searchEnd = maxF - win
        guard searchStart <= searchEnd else { return maxF * Self.frame }
        var best = searchEnd, bestE = Float.greatestFiniteMagnitude
        for f in searchStart...searchEnd {
            var e: Float = 0
            for k in f..<(f + win) { e += rmsAt(k) }
            if e < bestE { bestE = e; best = f }
        }
        return (best + win / 2) * Self.frame
    }

    /// Schnittindex (Samples ab Anfang) aus einem vorberechneten Frame-RMS-Array.
    public func cut(frameRMS rms: [Float]) -> Int? {
        cut(frameCount: rms.count) { rms[$0] }
    }

    /// Schnittindex (Samples ab Anfang) oder nil = weiter sammeln.
    public func cut(_ s: [Int16]) -> Int? {
        let fps = rate / Self.frame
        let minF = Int(minChunk * Double(fps)), maxF = Int(maxChunk * Double(fps)), pauseF = max(1, Int(pause * Double(fps)))
        let frameCount = s.count / Self.frame
        guard frameCount >= minF + pauseF else { return nil }
        return cut(frameRMS: frameRMS(s, limit: maxF))
    }

    /// Nur Stille (Raumrauschen): gar nicht erst erkennen lassen.
    public func isSilent(_ s: [Int16]) -> Bool {
        let frames = s.count / Self.frame
        guard frames > 0 else { return true }
        let threshold = quietRMS * 2
        let loud = s.withUnsafeBufferPointer { buf in
            var count = 0
            for f in 0..<frames where Self.rmsOfFrame(buf, offset: f * Self.frame) >= threshold {
                count += 1
            }
            return count
        }
        return loud < 8 && Double(loud) / Double(frames) < 0.03
    }

    /// Stille-Erkennung direkt auf vorberechneten Frame-RMS-Werten.
    public func isSilent(frameCount: Int, rmsAt: (Int) -> Float) -> Bool {
        guard frameCount > 0 else { return true }
        let threshold = quietRMS * 2
        var loud = 0
        for f in 0..<frameCount where rmsAt(f) >= threshold { loud += 1 }
        return loud < 8 && Double(loud) / Double(frameCount) < 0.03
    }
}

// MARK: - Spur-Watchdog (Reliability-Spec P0 #1)

/// Zustand einer erwarteten Spur, wie ihn die Oberfläche zeigt.
public enum TrackHealth: Sendable, Equatable {
    /// frische Frames mit hörbarem Signal
    case ok
    /// seit `since` (monotone Sekunde) kommen keine Frames mehr (oder kamen nie)
    case noFrames(since: Double)
    /// Frames kommen, aber nur digitale Nullen oder unter −80 dBFS; `digitalZeros` = exakt 0
    case silent(since: Double, digitalZeros: Bool)

    public var isProblem: Bool { self != .ok }
}

/// Misst eine Spur vor `TrackSink.append`: Callback-Alter, gültige Frames, RMS und Spitze je 100-ms-Fenster.
/// Bewertet wird außerhalb des Audio-Callbacks (`evaluate`, z. B. alle 250 ms). Zahlen zählen nicht als Signal:
/// eine Spur aus lauter Nullen ist „still“, nie „ok“.
public final class TrackMeter: @unchecked Sendable {
    /// Ausfall- bzw. Stille-Grenze (s)
    public static let failAfter = 2.0
    /// so lange muss wieder Signal da sein, bevor die Warnung verschwindet
    public static let recoverAfter = 0.5
    /// −80 dBFS
    public static let audibleRMS: Float = 1e-4

    private let lock = NSLock()
    private let started: Double
    private var lastFrame: Double?
    // Meeting-Uhr der Samples, unabhängig von der Ankunftszeit des Callbacks.
    private var sampleEnd: Double?
    private var interruptionReported = false
    private var interruptions: [(start: Double, end: Double)] = []
    private var lastAudible: Double?
    private var runStart: Double?
    private var lastWindowZeros = true
    private var reported: TrackHealth = .ok
    public private(set) var frames = 0
    public private(set) var audibleFrames = 0
    public private(set) var peak: Float = 0

    public init(startedAt: Double) { started = startedAt }

    /// Vom Audio-Thread: `now` = monotone Sekunde beim Eintreffen.
    public func record(_ s: [Int16], now: Double, t: Double? = nil) {
        guard !s.isEmpty else { return }
        let win = 1_600   // 100 ms @ 16 kHz
        var audible = false, zeros = true, pk: Float = 0, audibleCount = 0
        var i = 0
        while i < s.count {
            let e = min(s.count, i + win)
            var acc: Float = 0
            for j in i..<e {
                let v = Float(s[j]) / 32_768
                if s[j] != 0 { zeros = false }
                acc += v * v
                pk = max(pk, abs(v))
            }
            if (acc / Float(e - i)).squareRoot() >= Self.audibleRMS { audible = true; audibleCount += e - i }
            i = e
        }
        lock.lock(); defer { lock.unlock() }
        if let t {
            let end = sampleEnd ?? 0
            if interruptionReported || t - end >= Self.failAfter {
                interruptions.append((end, max(t, end)))
            }
            interruptionReported = false
            sampleEnd = t + Double(s.count) / AudioTimeline.rate
        }
        frames += s.count
        audibleFrames += audibleCount
        peak = max(peak, pk)
        lastFrame = now
        lastWindowZeros = zeros
        if audible {
            if let la = lastAudible, now - la <= 0.3, runStart != nil {} else { runStart = now }
            lastAudible = now
        }
    }

    /// Zustand jetzt; merkt sich den gemeldeten Zustand (Erholung erst nach `recoverAfter` Signal).
    public func evaluate(now: Double) -> TrackHealth {
        lock.lock(); defer { lock.unlock() }
        let frameRef = lastFrame ?? started
        var next = reported
        if now - frameRef >= Self.failAfter {
            if case .noFrames = reported {} else { next = .noFrames(since: frameRef) }
        } else if let la = lastAudible, now - la < Self.failAfter {
            if reported == .ok || la - (runStart ?? la) >= Self.recoverAfter { next = .ok }
        } else if lastFrame != nil {
            let since = lastAudible ?? started
            if now - since >= Self.failAfter {
                if case .silent(let s0, _) = reported { next = .silent(since: s0, digitalZeros: lastWindowZeros) }
                else { next = .silent(since: since, digitalZeros: lastWindowZeros) }
            }
        }
        reported = next
        return next
    }

    public func isStalled(now: Double) -> Bool {
        lock.withLock { now - (lastFrame ?? started) >= Self.failAfter }
    }

    /// Ein Tap kann ohne Gerätemeldung einfrieren. Auch bei verzögertem Watchdog
    /// bleiben die Grenzen der fehlenden Frames erhalten. Digitale Stille zählt als Audio.
    public func takeInterruptions(now: Double) -> [(start: Double, end: Double?)] {
        lock.withLock {
            var out: [(start: Double, end: Double?)] = interruptions.map { ($0.start, $0.end) }
            interruptions.removeAll(keepingCapacity: true)
            if !interruptionReported, now - (lastFrame ?? started) >= Self.failAfter {
                interruptionReported = true
                out.append((sampleEnd ?? 0, nil))
            }
            return out
        }
    }

    /// Hörbares Signal angekommen (nicht nur Samples). Für `capture-probe` und Tests.
    public var heardSignal: Bool { lock.withLock { audibleFrames > 0 } }
}

/// Senke mit Watchdog: misst, dann weiter an die eigentliche Senke. `start` ist die Meeting-Sekunde, an der diese
/// Aufnahme beginnt: 0 beim Start, nach einer Pause später. Die Quelle zählt je Aufnahme ab 0.
public final class MeteredSink: TrackSink, @unchecked Sendable {
    public let meter: TrackMeter
    public let inner: any TrackSink
    private let start: Double
    private let clock: @Sendable () -> Double
    private let lock = NSLock()
    private var closed = false
    private var end = 0.0
    public init(_ inner: any TrackSink, meter: TrackMeter, start: Double = 0, clock: @escaping @Sendable () -> Double) {
        self.inner = inner; self.meter = meter; self.start = start; self.clock = clock
    }
    public func routeChanged() { inner.routeChanged() }
    public func append(_ samples: [Int16], t: Double) {
        lock.withLock {
            guard !closed else { return }
            meter.record(samples, now: clock(), t: t)
            inner.append(samples, t: start + t)
            end = start + t + Double(samples.count) / AudioTimeline.rate
        }
    }

    /// Wartet auf eine laufende Lieferung. Danach kommt kein Sample mehr durch, auch nicht aus einem späten Callback.
    /// Rückgabe: Meeting-Sekunde hinter dem letzten Sample, 0 ohne Audio.
    @discardableResult
    public func close() -> Double { lock.withLock { closed = true; return end } }
}
