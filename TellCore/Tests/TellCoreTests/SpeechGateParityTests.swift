import XCTest
@testable import TellCore

/// Paritätsnachweis für den inkrementellen SpeechGate-Akkumulator:
/// gleiche Merkmale und gleiche Entscheidung wie das Voll-Array, beliebige Chunk-Grenzen,
/// kompakter Speicher (20 min < 1 MB statt 76,8 MB Float-Samples).
final class SpeechGateParityTests: XCTestCase {
    private struct RNG {
        var state: UInt64
        init(_ seed: UInt64) { state = seed }
        mutating func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double((state >> 11) % 2_000_001) / 1_000_000 - 1
        }
    }

    private func signal(seconds: Double, level: Float, seed: UInt64) -> [Float] {
        let n = Int(seconds * 16_000)
        var rng = RNG(seed)
        return (0..<n).map { _ in Float(rng.next()) * level }
    }

    private func whisper(_ seconds: Double, seed: UInt64) -> [Float] {
        let n = Int(seconds * 16_000)
        var rng = RNG(seed)
        var out = [Float](repeating: 0, count: n)
        let syllable = 2_880
        let period = 5_120
        var start = 1_600
        while start + syllable <= n {
            for i in 0..<syllable {
                let t = Double(i) / 16_000
                let env = Float(sin(Double.pi * Double(i) / Double(syllable)))
                let tone = Float(sin(2 * Double.pi * 150 * t) + 0.5 * sin(4 * Double.pi * 150 * t)) / 1.5
                out[start + i] = tone * env * 0.012 + Float(rng.next()) * 0.001
            }
            start += period
        }
        return out
    }

    private func withPauses(_ base: [Float], pauses: [(Double, Double)]) -> [Float] {
        var out = base
        for (at, duration) in pauses {
            let lo = max(0, Int(at * 16_000)), hi = min(out.count, Int((at + duration) * 16_000))
            if hi > lo { for i in lo..<hi { out[i] *= 0.002 } }
        }
        return out
    }

    private func spikes(_ seconds: Double, seed: UInt64) -> [Float] {
        var out = signal(seconds: seconds, level: 0.0005, seed: seed)
        var rng = RNG(seed &+ 99)
        for k in 0..<8 {
            let at = Int((0.4 + Double(k) * 0.7) * 16_000)
            guard at + 180 < out.count else { break }
            let amp = Float(0.35 + 0.5 * abs(rng.next()))
            for i in 0..<160 {
                out[at + i] += (i % 2 == 0 ? amp : -amp) * Float(exp(-Double(i) / 22))
            }
        }
        return out
    }

    private func feed(_ samples: [Float], chunks: [Int], offset: Int = 0) -> SpeechGate.Accumulator {
        var acc = SpeechGate.Accumulator()
        var i = 0, c = offset
        while i < samples.count {
            let n = min(max(1, chunks[c % chunks.count]), samples.count - i)
            acc.append(Array(samples[i..<(i + n)]))
            i += n; c += 1
        }
        return acc
    }

    private func assertParity(_ samples: [Float], chunks: [Int], _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let full = SpeechGate.features(samples)
        let acc = feed(samples, chunks: chunks)
        XCTAssertEqual(acc.features(), full, "Merkmale: \(name)", file: file, line: line)
        XCTAssertEqual(SpeechGate.pre(samples), acc.pre(), "Pre-Gate: \(name)", file: file, line: line)
        XCTAssertEqual(SpeechGate.pre(acc), SpeechGate.pre(samples), "Pre-Gate Akkumulator-API: \(name)", file: file, line: line)
        XCTAssertEqual(acc.totalSamples, samples.count, "Sample-Zähler: \(name)", file: file, line: line)
        XCTAssertEqual(acc.frameCount, samples.count / SpeechGate.frame, "Rahmenzahl: \(name)", file: file, line: line)
        XCTAssertEqual(SpeechGate.post(text: "Okay.", confidence: 0.5), SpeechGate.post(text: "Okay.", confidence: 0.5))
    }

    /// Mindestens 50 synthetische Fälle: Stille, Flüstern, kurze Wörter, lange Pausen, Spitzen, Mischungen.
    func testIncrementalAccumulatorParityAcrossFiftyPlusSyntheticCases() {
        var cases: [(String, [Float])] = []
        // Stille (inkl. sub-Rahmen-Reste)
        for (i, n) in [0, 1, 17, 319, 320, 321, 4_800, 16_000, 48_000].enumerated() {
            cases.append(("Stille \(n)", [Float](repeating: 0, count: n)))
            _ = i
        }
        // einzelne leise/tiefe Rahmen
        for i in 0..<8 {
            let n = 5_120 + i * 1_600
            cases.append(("Grundrauschen \(i)", signal(seconds: Double(n) / 16_000, level: 0.001 + Float(i) * 0.0002, seed: UInt64(10 + i))))
        }
        // Flüstern
        for i in 0..<8 {
            cases.append(("Flüstern \(i)", whisper(1.2 + Double(i % 4) * 0.35, seed: UInt64(30 + i))))
        }
        // kurze Wörter (Silbenstoß + Stille)
        for i in 0..<10 {
            var s = signal(seconds: 0.55 + Double(i) * 0.03, level: 0.012, seed: UInt64(50 + i))
            for k in 3_200..<min(s.count, 6_100) { s[k] *= 22 }
            cases.append(("kurzes Wort \(i)", s))
        }
        // lange Pausen mit Sprache davor/danach
        for i in 0..<8 {
            let parts = signal(seconds: 2.2 + Double(i) * 0.1, level: 0.06, seed: UInt64(70 + i))
            let pauses: [(Double, Double)] = [(0.3 + Double(i) * 0.05, 0.45 + Double(i % 3) * 0.15)]
            cases.append(("lange Pause \(i)", withPauses(parts, pauses: pauses)))
        }
        // Spitzen/Klicks auf Stille
        for i in 0..<8 {
            cases.append(("Spitzen \(i)", spikes(2.0 + Double(i) * 0.1, seed: UInt64(90 + i))))
        }
        // Mischfälle mit unterschiedlichen Pegeln und Längen
        for i in 0..<10 {
            var s = signal(seconds: 1.0 + Double(i) * 0.17, level: 0.03 + Float(i) * 0.004, seed: UInt64(110 + i))
            s = withPauses(s, pauses: [(0.2, 0.08), (0.6, 0.12)])
            cases.append(("Mischung \(i)", s))
        }
        // Randlängen exakt um Rahmengrenzen
        for d in [-1, 0, 1] {
            let n = 32 * SpeechGate.frame + d
            cases.append(("Rahmengrenze \(d)", signal(seconds: Double(n) / 16_000, level: 0.04, seed: UInt64(200 + d + 1))))
        }
        XCTAssertGreaterThanOrEqual(cases.count, 50)

        let chunkPatterns: [[Int]] = [
            [1], [7], [319], [320], [321], [1_000], [4_096], [17, 640, 3, 5_000, 319, 1],
        ]
        for (i, (name, samples)) in cases.enumerated() {
            assertParity(samples, chunks: chunkPatterns[i % chunkPatterns.count], "\(name) / chunks \(i % chunkPatterns.count)")
        }
    }

    /// 20 Minuten in 4096-Sample-Blöcken: identisch zum Voll-Array, Rahmenspeicher < 1 MB.
    func testTwentyMinuteSimulationMatchesFullArrayAndUsesUnderOneMegabyte() {
        let total = 20 * 60 * 16_000
        // 100-ms-Zyklus: 35 ms Sprache (mehrere Frequenzen), 65 ms Raumrauschen/Pause
        var rng = RNG(777)
        var cycle = [Float](repeating: 0, count: 1_600)
        for i in 0..<cycle.count {
            let t = Double(i) / 16_000
            if i < 560 {
                let tone = Float(sin(2 * Double.pi * 180 * t) + 0.4 * sin(2 * Double.pi * 360 * t)) * 0.08
                cycle[i] = tone + Float(rng.next()) * 0.0015
            } else {
                cycle[i] = Float(rng.next()) * 0.0015
            }
        }
        var full = [Float]()
        full.reserveCapacity(total)
        while full.count < total { full.append(contentsOf: cycle) }

        var acc = SpeechGate.Accumulator()
        var offset = 0
        while offset < full.count {
            let n = min(4_096, full.count - offset)
            acc.append(Array(full[offset..<(offset + n)]))
            offset += n
        }
        let expected = SpeechGate.features(full)
        XCTAssertEqual(acc.frameCount, 60_000)
        XCTAssertEqual(acc.totalSamples, total)
        XCTAssertEqual(acc.features(), expected)
        XCTAssertEqual(acc.pre(), SpeechGate.pre(full))
        XCTAssertLessThan(acc.memoryBytes, 1_000_000)
        // 60.000 Float-Rahmen = 240 kB, nicht 76,8 MB Float-Samples
        XCTAssertLessThan(acc.memoryBytes, 400_000)
        print("SpeechGate 20 min: \(acc.frameCount) Rahmen, \(acc.memoryBytes) Bytes")
    }

    /// Int16-Eingabe (PCM 16 kHz) liefert dieselben Merkmale wie der Float-Weg über 100.000+ Samples.
    func testInt16PathMatchesFloatPathWithoutLargeFloatArray() {
        let n = 6 * 16_000 + 137
        var rng = RNG(1234)
        let pcm: [Int16] = (0..<n).map { i in
            let tone = sin(2 * Double.pi * 210 * Double(i) / 16_000) * 0.2
            let noise = rng.next() * 0.002
            return Int16(max(-1, min(1, tone + noise)) * 32_767)
        }
        var acc = SpeechGate.Accumulator()
        acc.append(pcm)
        let floatSamples = pcm.map { Float($0) / 32768.0 }
        XCTAssertEqual(acc.features(), SpeechGate.features(floatSamples))
        XCTAssertEqual(SpeechGate.features(pcm), SpeechGate.features(floatSamples))
        XCTAssertEqual(acc.pre(), SpeechGate.pre(floatSamples))
        XCTAssertEqual(SpeechGate.pre(pcm), SpeechGate.pre(floatSamples))
        XCTAssertLessThan(acc.memoryBytes, 100_000)
    }

    // MARK: Welle C4: Referenz-Parität der Ein-Sortier/Fast-Pre-Pfade

    /// Alte, bewusst naive Implementierung (dreimal `percentile` = dreimal sortieren, volle Merkmale).
    private func referenceSummarize(_ db: [Float], seconds: Double, margin: Float, absMin: Float) -> SpeechGate.Features {
        let floor = SpeechGate.percentile(db, 0.10)
        let thr = max(floor + margin, absMin)
        var loud = 0, run = 0, best = 0, gap = 0
        for d in db {
            if d > thr { loud += 1; run += 1 + gap; gap = 0; best = max(best, run) }
            else if run > 0, gap < 3 { gap += 1 } else { run = 0; gap = 0 }
        }
        let f = Double(SpeechGate.frame) / 16_000
        return .init(seconds: seconds, peakDb: db.max() ?? -120, floorDb: floor,
                     p50Db: SpeechGate.percentile(db, 0.5), p95Db: SpeechGate.percentile(db, 0.95),
                     loudSeconds: Double(loud) * f, longestRun: Double(best) * f)
    }

    private func referencePre(_ samples: [Float]) -> String? {
        let seconds = Double(samples.count) / 16_000
        if seconds < SpeechGate.minSeconds { return "zu kurz" }
        let full = referenceSummarize(SpeechGate.frameDb(samples), seconds: seconds,
                                      margin: SpeechGate.margin, absMin: SpeechGate.absMin)
        return full.loudSeconds < SpeechGate.minLoudSeconds ? "keine Sprache (Pegel)" : nil
    }

    func testSingleSortSummarizeAndFastPreMatchReference() {
        var rng = RNG(4242)
        var dbs: [(String, [Float])] = [("leer", []), ("ein", [-42.5]), ("zwei gleich", [-60, -60]),
                                        ("konstant", [Float](repeating: -37.25, count: 100))]
        for (i, count) in [3, 8, 33, 320, 1_001].enumerated() {
            dbs.append(("zufall \(i)", (0..<count).map { _ in Float(rng.next()) * 80 - 60 }))
        }
        // exakt gleiche Werte, aufsteigend/absteigend, viele Bindungen
        dbs.append(("sortiert", (0..<500).map { Float($0) * 0.01 - 60 }))
        dbs.append(("umgekehrt", (0..<500).map { Float(499 - $0) * 0.01 - 60 }))
        dbs.append(("bindungen", (0..<600).map { Float(($0 / 4) % 7) - 50 }))

        for (name, db) in dbs {
            let seconds = Double(db.count * SpeechGate.frame) / 16_000
            let expected = referenceSummarize(db, seconds: seconds, margin: SpeechGate.margin, absMin: SpeechGate.absMin)
            XCTAssertEqual(SpeechGate.summarize(db, seconds: seconds, margin: SpeechGate.margin, absMin: SpeechGate.absMin),
                           expected, "Summarize \(name)")
        }

        // Reale synthetischen Signale inklusive Grenzfälle um minLoudSeconds
        for (i, samples) in [
            [Float](repeating: 0, count: 4_800),
            signal(seconds: 0.5, level: 0.001, seed: 900),
            whisper(1.3, seed: 901),
            withPauses(signal(seconds: 2.2, level: 0.06, seed: 902), pauses: [(0.3, 0.8901)]),
            spikes(2.0, seed: 903),
        ].enumerated() {
            XCTAssertEqual(SpeechGate.pre(samples), referencePre(samples), "Pre-Signal \(i)")
            let acc = feed(samples, chunks: [319, 320, 321, 4_096])
            XCTAssertEqual(acc.pre(), referencePre(samples), "Akkumulator-Pre-Signal \(i)")
            let full = referenceSummarize(SpeechGate.frameDb(samples), seconds: Double(samples.count) / 16_000,
                                          margin: SpeechGate.margin, absMin: SpeechGate.absMin)
            XCTAssertEqual(SpeechGate.features(samples), full, "Features-Signal \(i)")
        }
    }
}
