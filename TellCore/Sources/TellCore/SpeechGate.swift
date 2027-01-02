import Accelerate
import Foundation

/// Sprach-Gate: Parakeet erfindet auf Stille, Rauschen oder einem Tastenklick ganze Wörter. Bevor ein Text
/// eingefügt wird, muss die Aufnahme nach Pegel nach Sprache aussehen (und Parakeet sich bei kurzen Funden sicher sein).
/// Merkmale: 20-ms-Rahmen in dBFS, Grundrauschen = 10-%-Perzentil, „laute“ Rahmen = über Grund + 10 dB und über −45 dBFS.
/// Bewusst nur für den ganzen Clip: Ränder abschneiden ist nicht sicher (leise Satzenden lägen unter der Schwelle,
/// gemessen: auch mit 0,8 s Rand fehlten Tokens in 25 von 598 Clips).
public enum SpeechGate {
    public static let frame = 320   // 20 ms @ 16 kHz

    public struct Features: Sendable, Equatable {
        public var seconds: Double
        public var peakDb: Float
        public var floorDb: Float      // 10-%-Perzentil
        public var p50Db: Float
        public var p95Db: Float
        /// Rahmen mit > floor + margin und > absoluter Grenze, in Sekunden
        public var loudSeconds: Double
        /// längster zusammenhängender Lauf solcher Rahmen (Lücken ≤ 60 ms überbrückt), Sekunden
        public var longestRun: Double
        public init(seconds: Double, peakDb: Float, floorDb: Float, p50Db: Float, p95Db: Float, loudSeconds: Double, longestRun: Double) {
            self.seconds = seconds; self.peakDb = peakDb; self.floorDb = floorDb; self.p50Db = p50Db; self.p95Db = p95Db
            self.loudSeconds = loudSeconds; self.longestRun = longestRun
        }
    }

    /// Inkrementeller, paritätsidentischer Akkumulator: speichert nur den dBFS-Pegel je 20-ms-Rahmen
    /// (20 min = 60.000 Float = 0,24 MB statt 76,8 MB Float-Samples) plus höchstens 319 Samples Rest im aktuellen Rahmen.
    /// Jeder Rahmen wird mit demselben `vDSP_measqv` über exakt dieselben 320 Samples gemessen wie im Voll-Array;
    /// `features`/`pre` liefern deshalb bit-identische Werte und dieselbe Entscheidung.
    public struct Accumulator: Sendable {
        private var frameDbs: [Float] = []
        /// fester Restpuffer für den unvollständigen Rahmen (max. 319 Samples)
        private var pending: [Float] = []
        private var pendingCount = 0
        private var sampleCount = 0

        public init() {
            pending = [Float](repeating: 0, count: SpeechGate.frame)
        }

        /// Anzahl verarbeiteter Eingabe-Samples (inklusive unvollständigem letzten Rahmen)
        public var totalSamples: Int { sampleCount }
        /// Anzahl fertiger 20-ms-Rahmen
        public var frameCount: Int { frameDbs.count }
        /// aktuell belegte kompakte Rahmenspeicherung in Bytes (ohne Objekt-Overhead)
        public var memoryBytes: Int { frameDbs.capacity * MemoryLayout<Float>.stride + pending.count * MemoryLayout<Float>.stride }
        /// Alias für `memoryBytes` (Diagnose und Tests)
        public var storedBytes: Int { memoryBytes }

        /// Fügt Float-Samples (z. B. Slack `-1…1`, 16 kHz) an. Chunk-Grenzen dürfen beliebig liegen.
        public mutating func append(_ samples: [Float]) {
            samples.withUnsafeBufferPointer { appendFloats($0) }
        }

        /// Fügt Int16-PCM (16 kHz) an, ohne ein großes Float-Array zu erzeugen (4096-Sample-Blöcke).
        /// Verwendet exakt dieselbe Skalierung wie `LocalSTT.floats`: vDSP_vflt16 · 1/32768.
        public mutating func append(_ samples: [Int16]) {
            guard !samples.isEmpty else { return }
            let block = 4_096
            var floats = [Float](repeating: 0, count: min(block, samples.count))
            var offset = 0
            while offset < samples.count {
                let n = min(block, samples.count - offset)
                if floats.count != n { floats = [Float](repeating: 0, count: n) }
                var scale: Float = 1.0 / 32768.0
                samples.withUnsafeBufferPointer { src in
                    floats.withUnsafeMutableBufferPointer { dst in
                        vDSP_vflt16(src.baseAddress! + offset, 1, dst.baseAddress!, 1, vDSP_Length(n))
                        vDSP_vsmul(dst.baseAddress!, 1, &scale, dst.baseAddress!, 1, vDSP_Length(n))
                    }
                }
                floats.withUnsafeBufferPointer { appendFloats($0) }
                offset += n
            }
        }

        private mutating func appendFloats(_ buffer: UnsafeBufferPointer<Float>) {
            let n = buffer.count
            guard n > 0, let base = buffer.baseAddress else { return }
            sampleCount += n
            var i = 0
            if pendingCount > 0 {
                let take = min(SpeechGate.frame - pendingCount, n)
                let start = pendingCount
                pending.withUnsafeMutableBufferPointer { dst in
                    for j in 0..<take { dst[start + j] = base[j] }
                }
                pendingCount += take
                i += take
                if pendingCount == SpeechGate.frame {
                    frameDbs.append(SpeechGate.measure(pending))
                    pendingCount = 0
                }
            }
            let whole = (n - i) / SpeechGate.frame
            if whole > 0 {
                for f in 0..<whole {
                    frameDbs.append(SpeechGate.measure(base + i + f * SpeechGate.frame))
                }
                i += whole * SpeechGate.frame
            }
            if i < n {
                let rest = n - i
                let start = pendingCount
                pending.withUnsafeMutableBufferPointer { dst in
                    for j in 0..<rest { dst[start + j] = base[i + j] }
                }
                pendingCount += rest
            }
        }

        /// Exakt dieselben Merkmale wie `SpeechGate.features` über das vollständige Float-Array.
        public func features(margin: Float = SpeechGate.margin, absMin: Float = SpeechGate.absMin) -> Features {
            SpeechGate.summarize(frameDbs, seconds: Double(sampleCount) / 16_000, margin: margin, absMin: absMin)
        }

        /// Meeting-Profil: robuster Sprachpegel eines Fensters vor der Verstärkung (20-ms-Rahmen).
        /// Ein einzelner Klick oder viele getrennte Impulse öffnen das Gate nicht.
        package func meetingLevel(in block: Range<Int>, context frames: Range<Int>) -> Float? {
            // Digitale Stille beim Anlaufen oder Abschalten ist kein Raumrauschen.
            let window = frameDbs[frames]
            guard let first = window.firstIndex(where: { $0 > -90 }),
                  let last = window.lastIndex(where: { $0 > -90 }), last - first + 1 >= 10 else { return nil }
            let levels = window[first...last]
            let sorted = levels.sorted()
            let level = sorted[SpeechGate.percentileIndex(sorted.count, 0.95)]
            // Durchgehend kräftigen Ton ohne Pause wie bisher unverändert an die Erkennung geben.
            if sorted[sorted.count / 2] >= -26 { return level }
            let floor = sorted[SpeechGate.percentileIndex(sorted.count, 0.10)]
            let threshold = max(floor + 8, -62)
            // Der Kontext stabilisiert die Schätzung, darf aber keinen Nachbarblock anheben.
            guard frameDbs[block].contains(where: { $0 > threshold }) else { return nil }
            var loud = 0, run = 0, longest = 0
            for db in levels {
                if db > threshold {
                    loud += 1
                    run += 1
                    longest = max(longest, run)
                } else {
                    run = 0
                }
            }
            return loud >= 10 && longest >= 4 ? level : nil
        }

        /// Vor der Erkennung: nil = sieht nach Sprache aus, sonst Grund (dann gar nicht erst erkennen).
        public func pre(margin: Float = SpeechGate.margin, absMin: Float = SpeechGate.absMin) -> String? {
            let seconds = Double(sampleCount) / 16_000
            if seconds < SpeechGate.minSeconds { return "zu kurz" }
            return SpeechGate.preFast(frameDbs, margin: margin, absMin: absMin)
        }
    }

    public static func measure(_ samples: [Float]) -> Float {
        samples.withUnsafeBufferPointer { p in measure(p.baseAddress!) }
    }

    @inline(__always)
    static func measure(_ p: UnsafePointer<Float>) -> Float {
        var ms: Float = 0
        vDSP_measqv(p, 1, &ms, vDSP_Length(frame))
        return ms > 1e-12 ? 10 * log10f(ms) : -120
    }

    public static func frameDb(_ s: [Float]) -> [Float] {
        let n = s.count / frame
        guard n > 0 else { return [] }
        var out = [Float](repeating: -120, count: n)
        s.withUnsafeBufferPointer { p in
            for i in 0..<n {
                out[i] = measure(p.baseAddress! + i * frame)
            }
        }
        return out
    }

    @inline(__always)
    private static func percentileIndex(_ count: Int, _ q: Double) -> Int {
        min(count - 1, max(0, Int(Double(count - 1) * q)))
    }

    public static func percentile(_ v: [Float], _ q: Double) -> Float {
        guard !v.isEmpty else { return -120 }
        let s = v.sorted()
        return s[percentileIndex(s.count, q)]
    }

    // Gemessen (test400 + dev200, 600 Clips Ultra): kleinste Lautdauer echter Sprache 0,42 s, kleinste
    // Konfidenz bei ≤ 3 Wörtern 0,855. Phantome auf Lucas Leer-Aufnahmen: ≤ 0,2 s laut, Konfidenz 0,45–0,55.
    public static let minSeconds = 0.3          // FluidAudio nimmt darunter ohnehin nichts an
    public static let minLoudSeconds = 0.25
    public static let margin: Float = 10        // dB über dem Grundrauschen
    public static let absMin: Float = -45       // dBFS
    public static let lowConfWords = 3
    public static let minConfidence: Float = 0.75

    /// An, außer `SUPERWISPR_SPEECH_GATE=0` oder UserDefaults `speechGate` = false (für Messungen).
    public static var enabled: Bool {
        if ProcessInfo.processInfo.environment["SUPERWISPR_SPEECH_GATE"] == "0" { return false }
        return UserDefaults.standard.object(forKey: "speechGate") as? Bool ?? true
    }

    /// Vor der Erkennung: nil = sieht nach Sprache aus, sonst Grund (dann gar nicht erst erkennen).
    public static func pre(_ s: [Float]) -> String? {
        let seconds = Double(s.count) / 16_000
        if seconds < minSeconds { return "zu kurz" }
        return preFast(frameDb(s), margin: SpeechGate.margin, absMin: SpeechGate.absMin)
    }

    /// Int16-Variante: rechnet blockweise über den Akkumulator, ohne ein volles Float-Array anzulegen.
    public static func pre(_ s: [Int16]) -> String? {
        guard Double(s.count) / 16_000 >= minSeconds else { return "zu kurz" }
        var acc = Accumulator()
        acc.append(s)
        return acc.pre()
    }

    /// Parität wie `pre(_ s: [Float])`, aber ohne die Samples zu kopieren.
    public static func pre(_ a: Accumulator, margin: Float = SpeechGate.margin, absMin: Float = SpeechGate.absMin) -> String? {
        a.pre(margin: margin, absMin: absMin)
    }

    /// Nach der Erkennung: wenige Wörter mit niedriger Konfidenz = erfunden.
    public static func post(text: String, confidence: Float) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace).count
        if words > 0, words <= lowConfWords, confidence < minConfidence { return "unsicher (\(String(format: "%.2f", confidence)))" }
        return nil
    }

    static func summarize(_ db: [Float], seconds: Double, margin: Float, absMin: Float) -> Features {
        let f = Double(frame) / 16_000
        guard !db.isEmpty else {
            return Features(seconds: seconds, peakDb: -120, floorDb: -120, p50Db: -120, p95Db: -120,
                            loudSeconds: 0, longestRun: 0)
        }
        // Einmal sortieren statt dreimal: floor (10 %), p50/p95 und peak direkt aus derselben Kopie.
        let sorted = db.sorted()
        let n = sorted.count
        let floor = sorted[percentileIndex(n, 0.10)]
        let p50 = sorted[percentileIndex(n, 0.50)]
        let p95 = sorted[percentileIndex(n, 0.95)]
        let thr = max(floor + margin, absMin)
        var loud = 0, run = 0, best = 0, gap = 0
        for d in db {
            if d > thr { loud += 1; run += 1 + gap; gap = 0; best = max(best, run) }
            else if run > 0, gap < 3 { gap += 1 } else { run = 0; gap = 0 }
        }
        return Features(seconds: seconds, peakDb: sorted[n - 1], floorDb: floor,
                        p50Db: p50, p95Db: p95,
                        loudSeconds: Double(loud) * f, longestRun: Double(best) * f)
    }

    /// Vor der Erkennung reichen Grundrauschen (10-%-Perzentil) und Lautdauer; p50/p95/peak/longestRun
    /// werden nicht berechnet. Sortiert einmal und liefert dasselbe Ergebnis wie `summarize(...).loudSeconds`.
    private static func preFast(_ db: [Float], margin: Float, absMin: Float) -> String? {
        let floor: Float
        if db.isEmpty {
            floor = -120
        } else {
            let sorted = db.sorted()
            floor = sorted[percentileIndex(sorted.count, 0.10)]
        }
        let thr = max(floor + margin, absMin)
        var loud = 0
        for d in db where d > thr { loud += 1 }
        let f = Double(frame) / 16_000
        return Double(loud) * f < minLoudSeconds ? "keine Sprache (Pegel)" : nil
    }

    public static func features(_ s: [Float], margin: Float = SpeechGate.margin, absMin: Float = SpeechGate.absMin) -> Features {
        let db = frameDb(s)
        return summarize(db, seconds: Double(s.count) / 16_000, margin: margin, absMin: absMin)
    }

    /// Int16-Variante über den Block-Akkumulator (kein 76,8-MB-Float-Array bei 20 Minuten).
    public static func features(_ s: [Int16], margin: Float = SpeechGate.margin, absMin: Float = SpeechGate.absMin) -> Features {
        var acc = Accumulator()
        acc.append(s)
        return acc.features(margin: margin, absMin: absMin)
    }
}
