import Foundation
import Testing
@testable import TellCore

/// Welle 1b, Astra Re-Check #1: Satz-Abdeckung in Reihenfolge statt über die globale Wortmenge
@Suite("Welle 1b · Astra Re-Check #1: Satz-Zuordnung")
struct Wave1bRecheck1CoreTests {
    static let raw = "Morgen prüft Anna den Vertrag. Danach schickt Anna den Vertrag morgen an Jonas. "
        + "Jonas prüft dann die Zahlen und meldet sich bei Anna."
    static let dropped = "Danach schickt Anna den Vertrag morgen an Jonas. Jonas prüft dann die Zahlen und meldet sich bei Anna."

    @Test("Gestrichener Satz, dessen Wörter auch in Nachbarsätzen stehen: erkannt, Rohstück bleibt")
    func droppedSentenceWithSharedWords() async {
        // jedes Inhaltswort des gestrichenen Satzes steht noch irgendwo im Text: die globale Wortmenge sah nichts
        let have = Set(ChunkedPolish.contentWords(Self.dropped))
        #expect(Set(ChunkedPolish.contentWords("Morgen prüft Anna den Vertrag.")).isSubset(of: have))
        #expect(ChunkedPolish.missingSentence(raw: Self.raw, polished: Self.dropped) == "satz fehlt")
        // auch in der Mitte und am Ende gestrichen
        #expect(ChunkedPolish.missingSentence(raw: Self.raw, polished: "Morgen prüft Anna den Vertrag. Jonas prüft dann die Zahlen und meldet sich bei Anna.") == "satz fehlt")
        #expect(ChunkedPolish.missingSentence(raw: Self.raw + " Anna prüft morgen die Zahlen.", polished: Self.raw) == "satz fehlt")
        // normale Politur bleibt erlaubt: Füllwörter weg, Satzzeichen, leicht umgestellt
        #expect(ChunkedPolish.missingSentence(raw: "Ähm " + Self.raw, polished: Self.raw.replacingOccurrences(of: "Danach schickt Anna", with: "Danach schickt Anna dann")) == nil)
        #expect(ChunkedPolish.missingSentence(raw: Self.raw, polished: Self.raw.replacingOccurrences(of: "Jonas prüft dann", with: "Dann prüft Jonas")) == nil)

        let out = await ChunkedPolish.run(Self.raw, maxWords: 120, pieceBudgetMs: 500, totalBudgetMs: 2_000, unpolished: { $0 }) { _, _ in
            .init(text: Self.dropped, polished: true)
        }
        #expect(out.text == Self.raw && out.polishedCount == 0, "Rohstück unpoliert übernommen")
        #expect(out.pieces.first?.reason != nil)
    }

    @Test("Zuordnung: längste gemeinsame Wortfolge, jedes Wort der Politur zählt einmal")
    func alignmentConsumesEachWordOnce() {
        let a = ["anna", "prüft", "vertrag", "anna", "schickt", "vertrag"]
        #expect(ChunkedPolish.alignedWords(a, ["anna", "schickt", "vertrag"]).count == 3)
        #expect(ChunkedPolish.alignedWords(a, []).isEmpty && ChunkedPolish.alignedWords([], a).isEmpty)
        #expect(ChunkedPolish.alignedWords(a, a) == Set(a.indices))
    }
}
