import Foundation
import Testing
@testable import TellCore

/// Welle F3 · TermSnapper-Speedup bei Parität: 400 Glossarbegriffe mit demselben Anlaut („s“) füllen eine
/// einzige Fuzzy-Gruppe. Der verlustfreie Vorfilter darf kein Ergebnis gegenüber der bisherigen Referenz ändern.
@Suite("Wave F3 · TermSnapper Anlaut-Gruppe: Parität und Skalierung")
struct WaveF3TermSnapperTests {
    static let roots = ["Super", "Samba", "Sonne", "Salbe", "Suppe", "Signal", "Säule", "Syper", "Zebra", "Zypresse"]
    static let tails = ["werk", "platz", "raum", "marke", "produkt", "system", "cloud", "karte", "fokus", "welle"]

    /// Deterministisch 400 verschiedene Begriffe, deren Lautschlüssel alle mit „s“ beginnt.
    static func sameOnsetTerms() -> [String] {
        var out: [String] = []
        out.reserveCapacity(400)
        for i in 0..<400 {
            let a = Character(Unicode.Scalar(97 + i / 100)!)
            let b = Character(Unicode.Scalar(97 + (i / 10) % 10)!)
            let c = Character(Unicode.Scalar(97 + i % 10)!)
            out.append(roots[i % roots.count] + String(a) + String(b) + String(c) + tails[(i / 10) % tails.count])
        }
        return out
    }

    /// 80 leicht verfälschte Wörter aus der 400er-Gruppe (jedes Fenster prüft alle Kandidaten der Anlaut-Gruppe).
    static func stressText(_ terms: [String]) -> String {
        var words: [String] = []
        for i in stride(from: 0, to: terms.count, by: 5) {
            var chars = Array(terms[i].lowercased())
            let mid = chars.count / 2
            chars[mid] = chars[mid] == "x" ? "y" : "x"
            words.append(String(chars).capitalized)
        }
        return words.joined(separator: " ")
    }

    /// Eingefrorene Ergebnisse der Implementierung vor dem Speedup (Commit 2c65dcd).
    @Test("400 Begriffe gleichen Anlauts: Text und snapped sind exakt wie die Referenz")
    func parity400SameOnsetGlossary() {
        let terms = Self.sameOnsetTerms()
        #expect(terms.count == 400 && Set(terms).count == 400)
        let cases: [(String, String, [String])] = [
            ("Superbase und Sambaaabwerk sind gut.",
             "Superbase und Sambaaabwerk sind gut.", []),
            ("Superaawerk, Signalahfkarte und Superaeaprodukt sind heute im Einsatz.",
             "Superaaawerk, Signalahfkarte und Superaeaprodukt sind heute im Einsatz.", ["Superaaawerk"]),
            ("Im Pfad /Superaawerk liegt Superaaawerk.de und info@superaaawerk.de.",
             "Im Pfad /Superaawerk liegt Superaaawerk.de und info@superaaawerk.de.", []),
            ("superaawerk und SUPERAAWERK bleiben, wie sie sind.",
             "superaawerk und Superaaawerk bleiben, wie sie sind.", ["Superaaawerk"]),
            ("Superbas und Superbase werden geprüft.",
             "Superbas und Superbase werden geprüft.", []),
            ("Sambaaabwerkssystem und Sambaaabwerk-System",
             "Sambaaabwerkssystem und Sambaaabwerk-System", []),
            ("Signalacfraum, Signalalahfkarte und Signaladfmarke",
             "Signalacfraum, Signalahfkarte und Signaladfmarke", ["Signalahfkarte"]),
            ("Xuperaaawerk ist kein Superaaawerk.",
             "Xuperaaawerk ist kein Superaaawerk.", []),
            ("Super-aaawerk und Signal-ahfkarte",
             "Superaaawerk und Signalahfkarte", ["Superaaawerk", "Signalahfkarte"]),
            ("Super aawerk und Signal ahfkarte",
             "Superaaawerk und Signalahfkarte", ["Superaaawerk", "Signalahfkarte"]),
            ("Superaawerk ist nicht Superaaawerk, aber Superaaawerk.",
             "Superaaawerk ist nicht Superaaawerk, aber Superaaawerk.", ["Superaaawerk"]),
            ("Säuleaabwerk und Saeuleaabwerk",
             "Säuleaagwerk und Saeuleaabwerk", ["Säuleaagwerk"]),
        ]
        for (input, expectedText, expectedSnapped) in cases {
            let got = TermSnapper.snap(input, terms: terms)
            #expect(got.text == expectedText, "\(input)")
            #expect(got.snapped == expectedSnapped, "\(input)")
        }
    }

    /// Die Obergrenzen (Länge + ASCII-Präsenzmaske) dürfen keinen Kandidaten verwerfen, dessen echte Ratio die
    /// Schwelle erreicht – geprüft über Wörter, Wortteile und kurze Lautschlüssel.
    @Test("Vorfilter ist verlustfrei: echte Ratio ≥ Schwelle passiert immer")
    func prefilterNeverDropsReachableCandidate() {
        let samples = ["superaaawerk", "superbase", "sambaaabwerk", "signalahfkarte", "zypresse",
                       "save", "sase", "sss", "säuleaagwerk", "xuperaaawerk", "super", "s", "säle"]
        for threshold in [TermSnapper.spellNeed, TermSnapper.phonNeed, TermSnapper.phonTight] {
            for a in samples {
                let as_ = Array(a.unicodeScalars)
                let aASCII = as_.allSatisfy(\.isASCII)
                for b in samples {
                    let bs_ = Array(b.unicodeScalars)
                    let ratio = SequenceMatcher(as_, bs_).ratio()
                    if ratio >= threshold {
                        let reaches = TermSnapper.mayReachThreshold(as_, aASCII, bs_, TermSnapper.AsciiMask(bs_),
                                                                    threshold: threshold)
                        #expect(reaches, "„\(a)“/„\(b)“ Ratio \(ratio) ≥ \(threshold)")
                    }
                }
            }
        }
    }

    @Test("400 Begriffe gleichen Anlauts bleiben bei 80 verfälschten Wörtern schnell")
    func scaling400SameOnsetGlossary() {
        let terms = Self.sameOnsetTerms()
        let text = Self.stressText(terms)
        #expect(text.split(separator: " ").count == 80)
        _ = TermSnapper.snap("Superaaawerk", terms: terms)   // Index-, Term- und Phon-Cache aufwärmen
        let started = Date()
        let result = TermSnapper.snap(text, terms: terms)
        let ms = Date().timeIntervalSince(started) * 1000
        #expect(result.snapped.count == 71)
        #expect(ms < 3000, "80 Wörter × 400 Anlaut-Kandidaten: \(Int(ms)) ms")
    }
}
