@testable import SuperWispr
import Foundation
import TellCore

/// Prüfungen für die Latenz-Hebel (ohne Modell, ohne Mikrofon): Sprechende-Erkennung, adaptiver Nachlauf,
/// spekulative Vor-Erkennung inklusive Abbruch bei Weitersprechen, Phasen-Uhr, paralleles Datei-Abschließen,
/// Korrektur-Regel, Politur-Frist und Leerlauf ohne Dauer-Takt.
@MainActor
enum SpeedFixtures {
    typealias Report = (String, Bool, String) -> Void

    /// Synthetisches Audio: Rauschen bei −60 dBFS, „Sprache“ = 220-Hz-Ton bei −20 dBFS (oder `speechDb`)
    nonisolated static func audio(_ parts: [(ms: Int, speech: Bool)], speechDb: Float = -20, seed: UInt64 = 7) -> [Int16] {
        var rng = seed
        func noise() -> Float {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int64(bitPattern: rng >> 11) % 2001 - 1000) / 1000
        }
        let floorAmp = powf(10, -60 / 20) * 1.7, speechAmp = powf(10, speechDb / 20) * 1.41
        var out: [Int16] = []
        var phase: Float = 0
        for p in parts {
            for _ in 0..<(p.ms * 16) {
                var v = noise() * floorAmp
                if p.speech { v += sinf(phase) * speechAmp; phase += 2 * .pi * 220 / 16_000 }
                out.append(Int16(max(-32767, min(32767, v * 32767))))
            }
        }
        return out
    }

    /// Fake-Erkennung: zählt Aufrufe, liefert die Länge als Text, optional verzögert
    final class FakeSTT: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [(n: Int, terms: [String])] = []
        var delayMs = 0
        var calls: [(n: Int, terms: [String])] { lock.withLock { _calls } }
        func run(_ pcm: [Int16], _ terms: [String]) async throws -> LocalSTT.Output {
            lock.withLock { _calls.append((pcm.count, terms)) }
            if delayMs > 0 { try? await Task.sleep(for: .milliseconds(delayMs)) }
            return LocalSTT.Output(text: "Vorab \(pcm.count).", ms: Double(delayMs))
        }
    }

}
