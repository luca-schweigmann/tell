import Foundation
import Testing
@testable import TellCore

/// D-022 Welle 1b: Langdiktat-Politur stückweise ohne stilles Kürzen, Clipboard-Fenster, Speicher-Budgets.
@Suite("D-022 Weak-HW · Core: Chunked Polish, Clipboard-Restore, Geräte-Budget")
struct WeakHardwareCoreTests {
    /// 46 Sätze à 10–11 Wörter (≈ 480 Wörter), jeder mit Zögerlaut am Anfang und eindeutiger Nummer
    static func longDictation(sentences: Int = 46) -> String {
        (1...sentences).map { i in
            "ähm Satz \(i): wir prüfen heute die Zahlen für Projekt \(i * 7) und nicht die alten Werte."
        }.joined(separator: " ")
    }

    @Test("Schneiden ist verlustfrei: Satz- und Absatzgrenzen, Zahl-Punkt, führender Leerraum, Text ohne Satzzeichen")
    func splitIsLossless() {
        let samples = [
            WeakHardwareCoreTests.longDictation(),
            "  Erster Absatz mit Inhalt.\n\nZweiter Absatz am 15. März mit z. B. Zahlen!\nDritte Zeile? Ja. ",
            Array(repeating: "wir prüfen heute die Zahlen", count: 60).joined(separator: " "),
            Array(repeating: "eins, zwei, drei, vier, fünf, sechs und sieben", count: 40).joined(separator: " "),
            "",
            "Kurz.",
        ]
        for s in samples {
            let pieces = ChunkedPolish.split(s, maxWords: 120)
            #expect(ChunkedPolish.join(pieces) == s, "verlustfrei: \(s.prefix(40))")
            #expect(pieces.allSatisfy { $0.words <= 120 })
        }
        let long = ChunkedPolish.split(WeakHardwareCoreTests.longDictation(), maxWords: 120)
        #expect(long.count >= 4)
        // an Satzgrenzen: jedes Stück endet mit einem Satzende
        #expect(long.allSatisfy { $0.text.hasSuffix(".") })
        // gleichmäßig statt 120 + Rest
        let words = long.map { $0.words }
        #expect((words.max() ?? 0) - (words.min() ?? 0) <= 30, "\(words)")
        // „am 15. März“ ist keine Satzgrenze
        let dates = ChunkedPolish.sentences("Wir treffen uns am 15. März im Büro. Danach essen.")
        #expect(dates.map(\.text) == ["Wir treffen uns am 15. März im Büro.", "Danach essen."])
        #expect(ChunkedPolish.sentences("Das gilt z. B. für Dr. Müller. ähm danach geht es weiter.").map(\.text) == ["Das gilt z. B. für Dr. Müller.", "ähm danach geht es weiter."])
        // Text ohne Satzzeichen wird an Wortgrenzen geteilt, nichts fehlt
        let raw = Array(repeating: "wir prüfen heute die Zahlen", count: 60).joined(separator: " ")
        #expect(ChunkedPolish.split(raw, maxWords: 120).count >= 3)
    }

    @Test("450+-Wörter-Diktat: Stücke poliert, Schutzverletzung und Frist kommen unpoliert durch, nichts fehlt")
    func longDictationNeverTruncated() async {
        let raw = WeakHardwareCoreTests.longDictation()
        #expect(raw.split(whereSeparator: \.isWhitespace).count >= 450)
        let pieces = ChunkedPolish.split(raw, maxWords: 120)
        let calls = CallLog()
        let started = Date()
        let out = await ChunkedPolish.run(raw, maxWords: 120, pieceBudgetMs: 300, totalBudgetMs: 6_000, unpolished: { $0 }) { piece, budget in
            calls.add(budget)
            if piece.contains("Satz 13:") {
                // Modell kürzt still auf die Hälfte (Schutzverletzung) und meldet trotzdem „poliert“
                let half = piece.split(separator: " ").prefix(piece.split(separator: " ").count / 2).joined(separator: " ")
                return .init(text: half, polished: true)
            }
            if piece.contains("Satz 25:") {
                try? await Task.sleep(for: .seconds(3))   // hängt: Frist greift
                return .init(text: "zu spät", polished: true)
            }
            return .init(text: piece.replacingOccurrences(of: "ähm ", with: ""), polished: true)
        }
        let ms = Date().timeIntervalSince(started) * 1000
        #expect(out.pieces.count == pieces.count)
        #expect(ms < 2_500, "Frist je Stück: \(ms) ms")
        // nichts gekürzt: jeder Satz mit Nummer und Projektzahl ist da, in der richtigen Reihenfolge
        var cursor = out.text.startIndex
        for i in 1...46 {
            guard let r = out.text.range(of: "Satz \(i): wir prüfen heute die Zahlen für Projekt \(i * 7) und nicht die alten Werte.", range: cursor..<out.text.endIndex) else {
                Issue.record("Satz \(i) fehlt"); return
            }
            cursor = r.upperBound
        }
        let reasons = out.pieces.compactMap(\.reason)
        #expect(reasons.contains("frist"))
        #expect(reasons.contains { $0 != "frist" }, "Schutzregel greift: \(reasons)")
        #expect(out.unpolishedCount == 2 && out.polishedCount == pieces.count - 2)
        // unpolierte Stücke kommen wörtlich (mit „ähm“), polierte ohne
        for (p, r) in zip(pieces, out.pieces) {
            if r.polished { #expect(!r.text.contains("ähm")) } else { #expect(r.text == p.text) }
        }
        #expect(!out.text.contains("zu spät"))
    }

    @Test("Gesamtbudget aufgebraucht: restliche Stücke unpoliert, ohne Modellaufruf; leere Antwort fällt zurück")
    func budgetExhaustedPassesThrough() async {
        let raw = WeakHardwareCoreTests.longDictation()
        let calls = CallLog()
        let out = await ChunkedPolish.run(raw, maxWords: 120, pieceBudgetMs: 400, totalBudgetMs: 200, unpolished: { $0 }) { piece, _ in
            calls.add(0)
            try? await Task.sleep(for: .milliseconds(100))
            return .init(text: calls.count == 1 ? "  " : piece, polished: true)
        }
        #expect(out.text == raw, "unpoliert wörtlich")
        #expect(calls.count <= 2)
        #expect(out.pieces.contains { $0.reason == "budget" })
        #expect(out.pieces.first?.reason == "leer")
    }

    /// 100 Inhaltswörter in 7 Sätzen; Satz 4 (15 Inhaltswörter, keine Zahl, keine Verneinung) ist der, den ein Modell
    /// still weglässt
    static let hundredWords = [
        "Morgen besprechen wir gemeinsam die Planung für das kommende Quartal im großen Besprechungsraum oben.",
        "Danach schauen Lena und Jonas sich die offenen Aufgaben aus dem letzten Sprint genauer an.",
        "Wichtig bleibt dabei, dass jede Abteilung ihre Prioritäten selbst festlegt und rechtzeitig mitteilt.",
        "Außerdem möchte Marketing gerne frische Fotos vom Team haben, idealerweise draußen beim Sommerfest im Garten hinter dem Gebäude.",
        "Die Buchhaltung braucht dafür eine kurze Freigabe von Stefan bevor irgendwelche Rechnungen bezahlt werden.",
        "Zum Schluss klären wir gemeinsam, welche Themen beim nächsten Treffen wirklich ganz oben stehen müssen.",
        "Bitte bringt eure Notizen mit und schickt mir vorher eure wichtigsten Punkte als kurze Liste.",
    ].joined(separator: " ")

    @Test("Satz-Abdeckung: Modell lässt einen ganzen Satz (15 von 100 Inhaltswörtern, ohne Zahl/Verneinung) still weg, Stück kommt unpoliert")
    func droppedSentenceFallsBack() async {
        let raw = Self.hundredWords
        let dropped = "Außerdem möchte Marketing gerne frische Fotos vom Team haben, idealerweise draußen beim Sommerfest im Garten hinter dem Gebäude."
        let polished = raw.replacingOccurrences(of: dropped + " ", with: "")
        #expect(raw.split(whereSeparator: \.isWhitespace).count >= 95)
        // die bisherigen Regeln lassen das durch (unter 35 % Verlust, keine Zahl, keine Verneinung) …
        #expect(ContentGuard.validatePolish(raw: raw, polished: polished) == nil)
        // … die Satz-Abdeckung nicht
        #expect(ChunkedPolish.missingSentence(raw: raw, polished: polished) == "satz fehlt")
        // normale Politur (Füllwörter raus, Satzzeichen, Großschreibung) bleibt erlaubt
        let cleaned = raw.replacingOccurrences(of: "gerne ", with: "").replacingOccurrences(of: "Morgen", with: "morgen")
        #expect(ChunkedPolish.missingSentence(raw: "ähm " + raw, polished: cleaned) == nil)
        // eine Selbstkorrektur darf ihren korrigierten Teil entfernen
        #expect(ChunkedPolish.missingSentence(raw: "Wir treffen uns am Montag im Büro. Nein, warte, am Dienstag im Büro.",
                                              polished: "Wir treffen uns am Dienstag im Büro.") == nil)

        let out = await ChunkedPolish.run(raw, maxWords: 120, pieceBudgetMs: 500, totalBudgetMs: 2_000, unpolished: { $0 }) { _, _ in
            .init(text: polished, polished: true)
        }
        #expect(out.text == raw, "Original unpoliert übernommen")
        #expect(out.pieces.first?.reason == "satz fehlt" && out.polishedCount == 0)
    }

    @Test("Modellplatz: Aufruf ignoriert den Abbruch nach der Frist, weitere Stücke kommen sofort unpoliert statt zu stapeln")
    func nonCooperativeTimeoutHoldsSlot() async {
        let raw = WeakHardwareCoreTests.longDictation()
        let pieces = ChunkedPolish.split(raw, maxWords: 120)
        #expect(pieces.count >= 4)
        let calls = CallLog()
        let slot = ChunkedPolish.ModelSlot()
        let started = Date()
        let out = await ChunkedPolish.run(raw, maxWords: 120, pieceBudgetMs: 100, totalBudgetMs: 5_000, slot: slot, unpolished: { $0 }) { piece, _ in
            calls.add(0)
            // hängt 1000 ms und reagiert nicht auf `cancel()` (wie ein blockierender Modellaufruf)
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) { c.resume() }
            }
            return .init(text: piece, polished: true)
        }
        let ms = Date().timeIntervalSince(started) * 1000
        #expect(calls.count == 1, "kein zweiter Aufruf, solange der erste läuft")
        #expect(out.pieces.first?.reason == "frist")
        #expect(out.pieces.dropFirst().allSatisfy { $0.reason == "modell belegt" && !$0.polished })
        #expect(out.text == raw)
        #expect(ms < 750, "Rest kommt sofort: \(ms) ms")
        #expect(slot.isBusy, "Platz bleibt belegt bis zum echten Ende")
        try? await Task.sleep(for: .milliseconds(1_200))
        #expect(!slot.isBusy, "danach wieder frei")
    }

    @Test("Adaptives Clipboard-Restore: Electron/Chromium/Browser ≥ 380 ms, native Apps bleiben schnell, changeCount-Schutz")
    func clipboardRestorePolicy() {
        typealias P = ClipboardRestorePolicy
        #expect(P.delayMs(setting: 150, bundleID: "com.apple.TextEdit", chromiumFramework: false) == 150)
        #expect(P.delayMs(setting: 150, bundleID: "com.tinyspeck.slackmacgap", chromiumFramework: false) == 380)
        #expect(P.delayMs(setting: 150, bundleID: "com.Microsoft.VSCode", chromiumFramework: false) == 380)
        #expect(P.delayMs(setting: 150, bundleID: "com.google.Chrome", chromiumFramework: false) == 380)
        #expect(P.delayMs(setting: 150, bundleID: "com.unknown.electronapp", chromiumFramework: true) == 380)
        #expect(P.delayMs(setting: 0, bundleID: "notion.id", chromiumFramework: false) == 380)
        #expect(P.delayMs(setting: 450, bundleID: "com.figma.Desktop", chromiumFramework: false) == 450)
        #expect(P.delayMs(setting: 5_000, bundleID: "md.obsidian", chromiumFramework: false) == P.maxMs)
        #expect(P.delayMs(setting: 150, bundleID: nil, chromiumFramework: false) == 150)
        for id in ["com.hnc.Discord", "com.linear", "company.thebrowser.Browser", "com.apple.Safari"] {
            #expect(P.isSlowReader(bundleID: id, chromiumFramework: false), "\(id)")
        }
        #expect(P.shouldRestore(currentChangeCount: 42, ours: 42))
        #expect(!P.shouldRestore(currentChangeCount: 43, ours: 42), "Nutzer hat inzwischen kopiert")
        #expect(!P.shouldRestore(currentChangeCount: -1, ours: -1), "Schreiben gescheitert: nie zurücklegen")
    }

    @Test("Geräte-Budget: 8-GB-Mac 48 MiB Bild-Cache, echte Bildkosten, Langpolitur-Budget gedeckelt, heiß ohne Modell")
    func deviceBudget() {
        let air = DeviceBudget(physicalMemory: 8 * DeviceBudget.gib)
        let pro = DeviceBudget(physicalMemory: 16 * DeviceBudget.gib)
        let studio = DeviceBudget(physicalMemory: 64 * DeviceBudget.gib)
        #expect(air.isWeak && !pro.isWeak && !studio.isWeak)
        #expect(air.frameCacheCostLimit == 48 * DeviceBudget.mib && air.frameCacheCountLimit == 64)
        #expect(pro.frameCacheCostLimit == 96 * DeviceBudget.mib && studio.frameCacheCostLimit == 128 * DeviceBudget.mib)
        #expect(DeviceBudget.imageCost(width: 3840, height: 2160) == 3840 * 2160 * 4)
        // ein 4K-Frame kostet ~32 MiB: höchstens einer passt ins 8-GB-Budget, Filmstreifen-Bilder (160 px) Hunderte
        #expect(DeviceBudget.imageCost(width: 3840, height: 2160) < air.frameCacheCostLimit)
        #expect(2 * DeviceBudget.imageCost(width: 3840, height: 2160) > air.frameCacheCostLimit)
        #expect(air.longPolishBudgetMs(pieces: 20, pieceBudgetMs: 800) == 4_000)
        #expect(pro.longPolishBudgetMs(pieces: 20, pieceBudgetMs: 800) == 8_000)
        #expect(pro.longPolishBudgetMs(pieces: 3, pieceBudgetMs: 800) == 2_400)
        #expect(DeviceBudget(physicalMemory: 32 * DeviceBudget.gib, thermal: .critical).longPolishBudgetMs(pieces: 5, pieceBudgetMs: 800) == 0)
        #expect(DeviceBudget(physicalMemory: 32 * DeviceBudget.gib, thermal: .serious).isWeak)
        #expect(DeviceBudget(physicalMemory: 32 * DeviceBudget.gib, lowPower: true).isWeak)
    }
}

final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var budgets: [Double] = []
    func add(_ b: Double) { lock.withLock { budgets.append(b) } }
    var count: Int { lock.withLock { budgets.count } }
}
