import Foundation
import TellCore
import XCTest
@testable import SuperWispr

/// Welle T4: Property-Based Tests für die Klick-auf-Wort-Korrektur (`WordFix`) und den Text-Schutz der lokalen Politur
/// (`LocalPolisher` + `ContentGuard`). Deterministisch: XorShift64 mit festem Seed; Fehlschläge nennen Seed und Eingabe.

private struct WordFixXorShift64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
    mutating func int(_ range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.upperBound - range.lowerBound + 1))
    }
    mutating func chance(_ p: Double) -> Bool { Double(next() % 10_000) / 10_000 < p }
    mutating func pick<T>(_ xs: [T]) -> T { xs[int(0...(xs.count - 1))] }
    static func caseSeed(_ base: UInt64, _ i: Int) -> UInt64 { base &+ UInt64(i) &* 0x9E37_79B9_7F4A_7C15 }
}

private enum WordGen {
    static let plain = ["Projekt", "Termin", "Straße", "Größe", "Übergabe", "Kunde", "heute", "morgen", "Ärger", "Öl",
                        "café", "naïve", "Bericht", "Vercel", "Supabase", "Tell", "Notiz", "Woche", "Antwort", "Mappe"]
    static let tricky = ["E-Mail", "3,5", "1.500", "z.B.", "don't", "Max-Planck-Institut", "C++", "iOS", "macOS", "👋",
                         "😀", "日本語", "שלום", "a\u{0301}", "co-op", "#hashtag", "@name", "50%", "x86_64", "Ä"]
    static let separators = [" ", " ", " ", ", ", ". ", "! ", "? ", "\n", "  ", " – ", " (", ") ", ": ", "; ", "\t"]
    static let written = ["Vercel", "Supabase", "Nordstern", "Größe", "Übersicht", "Kubernetes", "PostgreSQL", "Ölwechsel",
                          "naïve", "Zoë", "Ångström", "Tell", "T3", "SwiftUI", "macOS", "New York", "Max-Planck", "x"]

    static func text(_ g: inout WordFixXorShift64, words n: Int, tricky p: Double) -> String {
        var s = g.chance(0.2) ? g.pick(separators) : ""
        for k in 0..<n {
            s += g.chance(p) ? g.pick(tricky) : g.pick(plain)
            if k < n - 1 { s += g.pick(separators) }
        }
        if g.chance(0.4) { s += g.pick([".", "!", "?", " ", "\n", "…"]) }
        return s
    }

    /// Unicode-Müll: Emoji, kombinierende Zeichen, Nullbreite, RTL, Steuerzeichen, CJK, Leerraum.
    static func garbage(_ g: inout WordFixXorShift64) -> String {
        let atoms = ["a", "Z", "ß", "\u{0301}", "\u{200B}", "\u{200D}", "👨‍👩‍👧", "🇩🇪", "\u{202E}", "\u{0000}", "\r\n", "\n",
                     " ", "\t", "日本", "ك", "-", "'", "’", ".", "1", "٣", "\u{FEFF}", "Ǆ", "ﬁ", "🏳️‍🌈"]
        return (0..<g.int(0...30)).map { _ in g.pick(atoms) }.joined()
    }
}

@MainActor
final class MacWordFixAndPolisherPBTTests: XCTestCase {
    private func tempDir(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tell-t4-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // fängt: Klick-Korrektur ersetzt mehr als genau das angeklickte Wort (Nachbarwort, Satzzeichen, Leerraum oder
    // Zeilenumbruch beschädigt), trifft bei Umlauten/Emoji/Bindestrich den falschen Bereich oder ändert die Wortanzahl.
    func testReplacingWordTouchesExactlyOneWord() {
        let base: UInt64 = 0x7E11_5001
        var checkedNeighbours = 0
        for i in 0..<400 {
            let seed = WordFixXorShift64.caseSeed(base, i)
            var g = WordFixXorShift64(seed: seed)
            let text = WordGen.text(&g, words: g.int(1...(g.chance(0.1) ? 400 : 25)), tricky: g.chance(0.5) ? 0.3 : 0)
            let words = WordFix.words(in: text)
            guard !words.isEmpty else { continue }
            let index = g.int(0...(words.count - 1))
            let written = g.pick(WordGen.written)
            let padded = g.chance(0.3) ? "  \(written)\n" : written
            let ctx = "seed=0x\(String(seed, radix: 16)) fall=\(i) index=\(index) written=\(padded.debugDescription) text=\(text.debugDescription)"

            let out = WordFix.replacingWord(at: index, in: text, with: padded)
            let range = words[index].range
            let expected = String(text[..<range.lowerBound]) + written + String(text[range.upperBound...])
            XCTAssertEqual(out, expected, "mehr als ein Wort ersetzt: \(ctx)")
            XCTAssertTrue(out.hasPrefix(String(text[..<range.lowerBound])), "Vorderteil beschädigt: \(ctx)")
            XCTAssertTrue(out.hasSuffix(String(text[range.upperBound...])), "Hinterteil beschädigt: \(ctx)")

            // Einfache Schreibweise zwischen Leerraum: alle anderen Wörter bleiben exakt, die Anzahl bleibt gleich.
            let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
            let after = range.upperBound == text.endIndex ? nil : text[range.upperBound]
            if written.allSatisfy(\.isLetter), before.map({ $0.isWhitespace }) ?? true, after.map({ $0.isWhitespace || ".,!?".contains($0) }) ?? true,
               !text.contains(where: { "-'’.,%#@_".contains($0) && $0 != "," && $0 != "." }) {
                checkedNeighbours += 1
                let now = WordFix.words(in: out).map(\.word)
                var want = words.map(\.word)
                want[index] = written
                XCTAssertEqual(now, want, "Nachbarwort verändert: \(ctx)")
            }

            // Outcome ohne Merken: gleicher Text, `changedText` genau dann, wenn sich etwas änderte.
            let o = WordFix.apply(text: text, at: index, written: padded, heard: words[index].word, remember: false,
                                  store: LocalGlossaryStore(url: URL(fileURLWithPath: "/dev/null/kein-glossar.json")))
            XCTAssertEqual(o, WordFix.Outcome(text: expected, changedText: expected != text, remembered: false, valid: true), "\(ctx)")
        }
        XCTAssertGreaterThanOrEqual(checkedNeighbours, 100, "zu wenige Nachbar-Prüfungen")
    }

    // fängt: Absturz oder Textänderung bei ungültigem Index, leerer/mehrzeiliger Schreibweise oder Unicode-Müll
    // (Emoji-Sequenzen, kombinierende Zeichen, Nullbreite, RTL, NUL); `words(in:)` liefert überlappende Bereiche oder
    // Leerraum als Wort (ICU bei „ x?“: Klick auf die Lücke ersetzte das Leerzeichen und verklebte zwei Wörter).
    func testGarbageAndInvalidInputsNeverCrashOrChangeText() {
        // Regression des gefundenen Fehlers (T4): exakt die Fälle, in denen ICU Leerraum als Wort meldet.
        for t in [" x?", " T3? Ja", "  x? ", " 👋 x?", "\nx?"] {
            XCTAssertFalse(WordFix.words(in: t).contains { $0.word.allSatisfy(\.isWhitespace) }, "Leerraum-Wort in \(t.debugDescription)")
        }
        XCTAssertEqual(WordFix.replacingWord(at: 0, in: " x?", with: "Vercel"), " Vercel?", "Lücke statt Wort ersetzt")
        let base: UInt64 = 0x7E11_5002
        for i in 0..<400 {
            let seed = WordFixXorShift64.caseSeed(base, i)
            var g = WordFixXorShift64(seed: seed)
            let text = g.chance(0.5) ? WordGen.garbage(&g) : WordGen.text(&g, words: g.int(1...8), tricky: 0.6)
            let words = WordFix.words(in: text)
            let ctx = "seed=0x\(String(seed, radix: 16)) fall=\(i) text=\(text.debugDescription)"

            var last = text.startIndex
            for w in words {
                XCTAssertGreaterThanOrEqual(w.range.lowerBound, last, "Bereiche überlappen: \(ctx)")
                XCTAssertEqual(String(text[w.range]), w.word, "\(ctx)")
                XCTAssertFalse(w.word.isEmpty, "\(ctx)")
                XCTAssertFalse(w.word.allSatisfy(\.isWhitespace), "Leerraum als klickbares Wort: \(ctx)")
                last = w.range.upperBound
            }
            let index = g.int(-3...(words.count + 3))
            let written = g.pick(["", " ", "\n", "\t \n", "Vercel", "Neu\nZeile", String(repeating: "x", count: 65), "ok"])
            let out = WordFix.replacingWord(at: index, in: text, with: written)
            let trimmed = written.trimmingCharacters(in: .whitespacesAndNewlines)
            if !words.indices.contains(index) || trimmed.isEmpty {
                XCTAssertEqual(out, text, "ungültige Eingabe änderte den Text: \(ctx) index=\(index) written=\(written.debugDescription)")
            } else {
                let r = words[index].range
                XCTAssertEqual(out, String(text[..<r.lowerBound]) + trimmed + String(text[r.upperBound...]), "\(ctx)")
            }
            // `apply` prüft die Schreibweise vor jeder Änderung (eine Zeile, ≤ 64 Zeichen).
            let o = WordFix.apply(text: text, at: index, written: written, heard: "x", remember: false,
                                  store: LocalGlossaryStore(url: URL(fileURLWithPath: "/dev/null/kein-glossar.json")))
            if !LocalGlossaryStore.validTerm(trimmed) {
                XCTAssertEqual(o, WordFix.Outcome(text: text, changedText: false, remembered: false, valid: false), "\(ctx)")
            }
            XCTAssertEqual(WordFix.wordIndex(from: WordFix.url(forWordAt: abs(index))!), abs(index), "\(ctx)")
        }
    }

    // fängt: „Korrigieren und merken“ speichert die falsche Schreibweise, einen Alias auf sich selbst, verliert den Begriff,
    // schreibt bei ungültiger Eingabe ins Glossar oder ist nicht idempotent (zweiter Klick ändert das Glossar).
    func testRememberWritesGlossaryExactlyAndIdempotently() throws {
        let base: UInt64 = 0x7E11_5003
        let dir = try tempDir("glossary")
        defer { try? FileManager.default.removeItem(at: dir) }
        let heardPool = ["fussel", "Vercel", "VERCEL", "super base", "  Supa   Base ", "t drei", "schweig mann", "zoe",
                         "ang ström", "größe", "Groesse", "x", "", "  ", "mehr\nzeilig", String(repeating: "h", count: 70)]
        for i in 0..<320 {
            let seed = WordFixXorShift64.caseSeed(base, i)
            var g = WordFixXorShift64(seed: seed)
            let store = LocalGlossaryStore(url: dir.appendingPathComponent("g-\(i).json"))
            let text = WordGen.text(&g, words: g.int(1...12), tricky: 0.2)
            let words = WordFix.words(in: text)
            guard !words.isEmpty else { continue }
            let index = g.int(0...(words.count - 1))
            var written = g.pick(WordGen.written + ["", "Neu\nZeile", String(repeating: "y", count: 65), " Tell "])
            if g.chance(0.15) { written = words[index].word }   // Schreibweise = gehört
            let heard = g.chance(0.3) ? words[index].word : g.pick(heardPool)
            let w = written.trimmingCharacters(in: .whitespacesAndNewlines)
            let ctx = "seed=0x\(String(seed, radix: 16)) fall=\(i) written=\(written.debugDescription) heard=\(heard.debugDescription)"

            let o = WordFix.apply(text: text, at: index, written: written, heard: heard, remember: true, store: store)
            let data = store.load()
            guard LocalGlossaryStore.validTerm(w) else {
                XCTAssertEqual(o, WordFix.Outcome(text: text, changedText: false, remembered: false, valid: false), "\(ctx)")
                XCTAssertTrue(data.terms.isEmpty && data.aliases.isEmpty, "ungültige Eingabe im Glossar: \(ctx)")
                continue
            }
            XCTAssertTrue(o.valid && o.remembered, "gültiger Begriff nicht gemerkt: \(ctx)")
            XCTAssertEqual(o.text, WordFix.replacingWord(at: index, in: text, with: w), "\(ctx)")
            XCTAssertTrue(data.terms.contains(w), "Schreibweise fehlt in den Begriffen: \(ctx)")
            XCTAssertEqual(data.terms.filter { $0 == w }.count, 1, "Begriff doppelt: \(ctx)")
            let key = LocalGlossaryStore.heardKey(heard)
            if WordFix.alias(heard: heard, written: w) != nil, LocalGlossaryStore.validTerm(key), key != w {
                XCTAssertEqual(data.aliases[key], w, "Alias „gehört als“ fehlt: \(ctx)")
            } else {
                XCTAssertTrue(data.aliases.isEmpty, "Alias ohne Unterschied gespeichert: \(ctx) aliases=\(data.aliases)")
            }
            XCTAssertFalse(data.aliases.contains { $0.key == $0.value }, "Alias auf sich selbst: \(ctx)")
            XCTAssertNil(WordFix.alias(heard: w.uppercased(), written: w), "\(ctx)")

            // Zweiter Klick: gleiches Ergebnis, Glossar unverändert.
            let again = WordFix.apply(text: text, at: index, written: written, heard: heard, remember: true, store: store)
            XCTAssertEqual(again, o, "zweiter Klick anders: \(ctx)")
            let data2 = store.load()
            XCTAssertEqual(data2.terms, data.terms, "zweiter Klick änderte Begriffe: \(ctx)")
            XCTAssertEqual(data2.aliases, data.aliases, "zweiter Klick änderte Aliase: \(ctx)")
        }
    }

    /// Feindliche Attrappe für Apple Intelligence: jede Antwortform, die kleine Modelle real liefern.
    private enum ModelMode: CaseIterable {
        case identity, dropNumber, dropNegation, preamble, empty, whitespace, codeblock, markup, truncate, truncateKeepingGuards, inflate,
            throwing, slow
    }

    private struct AdversarialModel: PolishLanguageModel {
        let mode: ModelMode
        var name: String { "Feindliche Attrappe" }
        var isAvailable: Bool { true }
        func respond(task: PolishTask, instructions: String, prompt: String) async throws -> String {
            let raw = prompt.replacingOccurrences(of: "<transcript>\n", with: "").replacingOccurrences(of: "\n</transcript>", with: "")
            let words = raw.split(separator: " ").map(String.init)
            switch mode {
            case .identity: return raw
            case .dropNumber: return words.filter { !$0.contains(where: \.isNumber) }.joined(separator: " ")
            case .dropNegation:
                return words.filter { !ContentGuard.negations.contains($0.lowercased().trimmingCharacters(in: .punctuationCharacters)) }
                    .joined(separator: " ")
            case .preamble: return "Hier ist der bereinigte Text: \(raw)"
            case .empty: return ""
            case .whitespace: return "  \n "
            case .codeblock: return "```\n\(raw)\n```"
            case .markup: return "<selection>\(raw)</selection>"
            case .truncate: return words.prefix(max(1, words.count * 2 / 5)).joined(separator: " ")
            case .truncateKeepingGuards:
                // still gekürzt, aber Zahlen und Verneinungen bleiben: nur der Längen-Schutz kann das erkennen
                return words.enumerated().filter { k, w in
                    k < max(1, words.count * 2 / 5) || w.contains(where: \.isNumber)
                        || ContentGuard.negations.contains(w.lowercased().trimmingCharacters(in: .punctuationCharacters))
                }.map(\.element).joined(separator: " ")
            case .inflate: return Array(repeating: raw, count: 3).joined(separator: " ")
            case .throwing: throw FakeError()
            case .slow:
                try await Task.sleep(for: .milliseconds(400))
                return raw
            }
        }
    }

    /// Eigenes Orakel (unabhängig von `ContentGuard`): Anteil verlorener Inhaltswörter. Die Rohtexte hier haben keine
    /// Zögerlaute und keine Korrektur-Marker, also gilt die einfache 35-%-Grenze.
    private static func contentLoss(raw: String, polished: String) -> Double {
        func count(_ s: String) -> Int {
            s.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "_") }.count
        }
        let r = count(raw)
        return r == 0 ? 0 : Double(r - min(r, count(polished))) / Double(r)
    }

    // fängt: Die Politur übernimmt eine Modellantwort, die Zahlen oder Verneinungen verliert, eine Einleitung,
    // Codeblock oder Markup erfindet, still mehr als 35 % kürzt oder aufbläht; Fehler/Frist verlieren Text statt auf
    // die verlustfreie Stufe 0 zurückzufallen.
    func testPolisherNeverAcceptsDamagedModelOutput() async {
        let base: UInt64 = 0x7E11_5004
        let vocab = ["Projekt", "Termin", "Bericht", "Kunde", "Angebot", "Planung", "Rechnung", "Woche", "Freitag", "Team",
                     "Notiz", "Ablauf", "Version", "Liste", "Vorlage", "Mappe", "schicken", "prüfen", "morgen", "heute"]
        let negs = ["nicht", "kein", "keine", "nie", "ohne"]
        var accepted = 0, rejected = 0, lengthOnly = 0
        for i in 0..<330 {
            let seed = WordFixXorShift64.caseSeed(base, i)
            var g = WordFixXorShift64(seed: seed)
            var words = (0..<g.int(8...90)).map { _ in g.pick(vocab) }
            for _ in 0..<g.int(1...3) { words.insert(String(g.int(0...99_999)), at: g.int(0...words.count)) }
            for _ in 0..<g.int(1...3) { words.insert(g.pick(negs), at: g.int(0...words.count)) }
            if g.chance(0.3) { words.insert("1.500", at: g.int(0...words.count)) }
            let raw = words.joined(separator: " ") + (g.chance(0.5) ? "." : "")
            let mode: ModelMode = i < ModelMode.allCases.count * 4
                ? ModelMode.allCases[i % ModelMode.allCases.count]
                : g.chance(0.04) ? .slow : g.pick(ModelMode.allCases.filter { $0 != .slow })
            var polisher = LocalPolisher(engine: .appleIntelligence, model: AdversarialModel(mode: mode))
            polisher.modelSlot = ChunkedPolish.ModelSlot()   // eigener Platz: eine langsame Antwort blockiert keinen anderen Fall
            polisher.budgetMs = 150
            let ctx = "seed=0x\(String(seed, radix: 16)) fall=\(i) mode=\(mode) raw=\(raw.debugDescription)"

            let r = await polisher.polish(raw, mode: .default, rawMode: false)
            let stage0 = polisher.stage0(raw, mode: .default, rawMode: false)
            XCTAssertNil(r.fastPathReason, "Modell gar nicht gefragt: \(ctx)")
            XCTAssertFalse(r.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Text verloren: \(ctx)")
            XCTAssertNil(ContentGuard.guardViolation(raw: raw, polished: r.text), "Zahl/Verneinung verloren: \(ctx) → \(r.text)")
            XCTAssertLessThanOrEqual(Self.contentLoss(raw: raw, polished: r.text), 0.35, "still gekürzt: \(ctx) → \(r.text)")
            switch r.tier {
            case .appleIntelligence:
                accepted += 1
                XCTAssertNil(ContentGuard.validatePolish(raw: raw, polished: r.text), "\(ctx)")
                XCTAssertNil(r.guardFallbackReason, "\(ctx)")
            case .fast:
                rejected += 1
                XCTAssertEqual(r.text, stage0, "Rückfall ist nicht Stufe 0: \(ctx)")
                XCTAssertNotNil(r.guardFallbackReason, "Rückfall ohne Grund: \(ctx)")
            }
            switch mode {
            case .identity:
                XCTAssertEqual(r.tier, .appleIntelligence, "saubere Antwort verworfen: \(ctx) grund=\(r.guardFallbackReason ?? "-")")
            case .truncate, .truncateKeepingGuards:
                // Kürzen bis 35 % der Inhaltswörter ist erlaubt (Zögerlaute, Dopplungen); darüber muss es verworfen werden.
                let answer = (try? await AdversarialModel(mode: mode).respond(task: .clean, instructions: "",
                                                                                 prompt: "<transcript>\n\(raw)\n</transcript>")) ?? ""
                if Self.contentLoss(raw: raw, polished: answer) > 0.35 {
                    if ContentGuard.guardViolation(raw: raw, polished: answer) == nil { lengthOnly += 1 }
                    XCTAssertEqual(r.tier, .fast, "still um > 35 % gekürzt übernommen: \(ctx) → \(r.text)")
                }
            case .dropNumber, .dropNegation, .preamble, .empty, .whitespace, .codeblock, .markup, .inflate, .throwing, .slow:
                XCTAssertEqual(r.tier, .fast, "beschädigte Antwort übernommen: \(ctx) → \(r.text)")
            }
        }
        XCTAssertGreaterThanOrEqual(accepted, 20, "zu wenige akzeptierte Fälle")
        XCTAssertGreaterThanOrEqual(rejected, 200, "zu wenige verworfene Fälle")
        XCTAssertGreaterThanOrEqual(lengthOnly, 10, "zu wenige Fälle, die nur der Längen-Schutz erkennt")
    }
}
