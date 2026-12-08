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
        public var dynamicDb: Float { p95Db - floorDb }
        public init(seconds: Double, peakDb: Float, floorDb: Float, p50Db: Float, p95Db: Float, loudSeconds: Double, longestRun: Double) {
            self.seconds = seconds; self.peakDb = peakDb; self.floorDb = floorDb; self.p50Db = p50Db; self.p95Db = p95Db
            self.loudSeconds = loudSeconds; self.longestRun = longestRun
        }
    }

    public static func frameDb(_ s: [Float]) -> [Float] {
        let n = s.count / frame
        guard n > 0 else { return [] }
        var out = [Float](repeating: -120, count: n)
        s.withUnsafeBufferPointer { p in
            for i in 0..<n {
                var ms: Float = 0
                vDSP_measqv(p.baseAddress! + i * frame, 1, &ms, vDSP_Length(frame))
                out[i] = ms > 1e-12 ? 10 * log10f(ms) : -120
            }
        }
        return out
    }

    public static func percentile(_ v: [Float], _ q: Double) -> Float {
        guard !v.isEmpty else { return -120 }
        let s = v.sorted()
        return s[min(s.count - 1, max(0, Int(Double(s.count - 1) * q)))]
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
        if features(s).loudSeconds < minLoudSeconds { return "keine Sprache (Pegel)" }
        return nil
    }

    /// Nach der Erkennung: wenige Wörter mit niedriger Konfidenz = erfunden.
    public static func post(text: String, confidence: Float) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace).count
        if words > 0, words <= lowConfWords, confidence < minConfidence { return "unsicher (\(String(format: "%.2f", confidence)))" }
        return nil
    }

    public static func features(_ s: [Float], margin: Float = SpeechGate.margin, absMin: Float = SpeechGate.absMin) -> Features {
        let db = frameDb(s)
        let floor = percentile(db, 0.10)
        let thr = max(floor + margin, absMin)
        var loud = 0, run = 0, best = 0, gap = 0
        for d in db {
            if d > thr { loud += 1; run += 1 + gap; gap = 0; best = max(best, run) }
            else if run > 0, gap < 3 { gap += 1 } else { run = 0; gap = 0 }
        }
        let f = Double(frame) / 16_000
        return Features(seconds: Double(s.count) / 16_000, peakDb: db.max() ?? -120, floorDb: floor,
                        p50Db: percentile(db, 0.5), p95Db: percentile(db, 0.95),
                        loudSeconds: Double(loud) * f, longestRun: Double(best) * f)
    }
}
