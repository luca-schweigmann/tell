@testable import SuperWispr
import AppKit
import Foundation
import TellCore

/// Attrappe für Stufe 1 des `LocalPolisher`: feste Antwort, Fehler oder Verzögerung; zählt Aufrufe.
final class FakePolishModel: PolishLanguageModel, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(task: PolishTask, prompt: String)] = []
    var calls: Int { lock.withLock { _calls.count } }
    var lastPrompt: String? { lock.withLock { _calls.last?.prompt } }
    var available = true
    var answer: (String) -> String = { $0 }
    var error: Error?
    var delayMs = 0

    var name: String { "Attrappe" }
    var isAvailable: Bool { available }

    func respond(task: PolishTask, instructions: String, prompt: String) async throws -> String {
        lock.withLock { _calls.append((task, prompt)) }
        if delayMs > 0 { try await Task.sleep(for: .milliseconds(delayMs)) }
        if let error { throw error }
        let input = prompt.components(separatedBy: "\n").dropFirst().dropLast().joined(separator: "\n")
        return answer(input)
    }
}
@MainActor
enum PostprocessContracts {
    static func run(report: (String, Bool, String) -> Void) async {
        await polisher(report)
        await privacy(report)
        await routing(report)
        settings(report)
        clipboard(report)
    }

    // MARK: LocalPolisher

    /// D-022: Langdiktat (≈ 460 Wörter). Im Produkt aus (`chunkedLongTier1`, Real-Voice-Gate): Apple Intelligence
    /// bleibt bei der verlustfreien Stufe 0, kein Modellaufruf. Eingeschaltet stückweise: ein Stück kürzt still → es kommt
    /// unpoliert durch, alles andere poliert, kein Satz fehlt. Schwacher Mac: Budget gedeckelt, heiß kein Modell.
    private static func longDictation(_ report: (String, Bool, String) -> Void) async {
        let raw = (1...30).map { "ähm Satz \($0): wir prüfen heute die Zahlen für Projekt \($0 * 7) und nicht die alten Werte." }.joined(separator: " ")
        let gated = FakePolishModel()
        let product = LocalPolisher(engine: .appleIntelligence, terms: [], aliases: [:], model: gated)
        let pr = await product.polish(raw, mode: .default, rawMode: false)
        report("LocalPolisher Langdiktat im Produkt: stückweise aus (bench/real/ fehlt), Apple Intelligence bleibt bei Stufe 0",
               !LocalPolisher.chunkedLongTier1 && gated.calls == 0 && pr.fastPathReason == "lang" && pr.text == LocalPostprocess.process(raw),
               "\(gated.calls) Aufrufe, \(pr.fastPathReason ?? "-")")

        let fake = FakePolishModel()
        fake.answer = { input in
            if input.contains("Satz 9:") { return String(input.prefix(input.count / 3)) }   // stilles Kürzen
            return input.replacingOccurrences(of: "ähm ", with: "")
        }
        var p = LocalPolisher(engine: .appleIntelligence, terms: [], aliases: [:], model: fake)
        p.chunkedLong = true
        p.budgetMs = 800
        p.device = DeviceBudget(physicalMemory: 8 * DeviceBudget.gib)
        let r = await p.polish(raw, mode: .default, rawMode: false)
        let complete = (1...30).allSatisfy { r.text.contains("Satz \($0): wir prüfen heute die Zahlen für Projekt \($0 * 7) und nicht die alten Werte.") }
        let words = LocalPolisher.wordCount(raw)
        report("LocalPolisher Langdiktat (\(words) Wörter): stückweise poliert, Stück mit Schutzverletzung unpoliert, kein Satz fehlt",
               words > 450 && complete && r.tier == .appleIntelligence && fake.calls >= 4
               && (r.guardFallbackReason ?? "").hasPrefix("stückweise 1/"),
               "\(fake.calls) Stücke, \(r.guardFallbackReason ?? "alle poliert"), \(Int(r.ms)) ms")

        let hot = FakePolishModel()
        var h = LocalPolisher(engine: .appleIntelligence, terms: [], aliases: [:], model: hot)
        h.chunkedLong = true
        h.device = DeviceBudget(physicalMemory: 8 * DeviceBudget.gib, thermal: .critical)
        let hr = await h.polish(raw, mode: .default, rawMode: false)
        report("LocalPolisher Langdiktat auf heißem Mac: kein Modell, ganzer Text Stufe 0 ohne Verlust",
               hot.calls == 0 && hr.fastPathReason == "lang" && hr.text == LocalPostprocess.process(raw), "\(hot.calls) Aufrufe")
    }

    nonisolated private static let longRaw = "ähm ich wollte fragen ob wir morgen um 10 Uhr nicht doch lieber das Meeting mit dem Team machen"

    private static func polisher(_ report: (String, Bool, String) -> Void) async {
        let fake = FakePolishModel()
        fake.answer = { _ in "Ich wollte fragen, ob wir morgen um 10 Uhr nicht doch lieber das Meeting mit dem Team machen." }
        let p = LocalPolisher(engine: .appleIntelligence, terms: [], aliases: [:], model: fake)

        let short = await p.polish("ähm hallo wie geht's", mode: .default, rawMode: false)
        let code = await p.polish(longRaw, mode: .code, rawMode: false)
        let raw = await p.polish(longRaw, mode: .default, rawMode: true)
        var fastOnly = p; fastOnly.engine = .fastOnly
        let fo = await fastOnly.polish(longRaw, mode: .default, rawMode: false)
        report("LocalPolisher Stufe 0: kurze Äußerung, Modus code, Roh-Modus, „nur schnell“ → kein Modellaufruf",
               fake.calls == 0 && short.tier == .fast && short.fastPathReason == "kurz" && short.text == "hallo wie geht's"
               && code.fastPathReason == "code" && raw.fastPathReason == "roh" && fo.fastPathReason == "nur schnell" && short.ms < 5,
               "aufrufe=\(fake.calls) kurz=\(short.text) \(String(format: "%.2f", short.ms)) ms")

        // Real-Voice-Gate: `.auto` nur Selbstkorrekturen ans Modell; > 120 Wörter ohne Selbstkorrektur bleiben dort
        // ganz auf Stufe 0 (wie vorher), mit Apple Intelligence laufen sie stückweise (eigene Attrappe, s. u.)
        var auto = p; auto.engine = .auto
        let autoProse = await auto.polish(longRaw, mode: .default, rawMode: false)
        let veryLongRaw = Array(repeating: "wir prüfen heute die Zahlen", count: 30).joined(separator: " ")
        let veryLong = await auto.polish(veryLongRaw, mode: .default, rawMode: false)
        report("LocalPolisher: `.auto` lässt Fließtext auf Stufe 0 (Real-Voice-Gate), auch > 120 Wörter ohne Selbstkorrektur",
               fake.calls == 0 && autoProse.fastPathReason == "auto: nur Selbstkorrektur" && veryLong.fastPathReason == "lang"
               && veryLong.text == LocalPostprocess.process(veryLongRaw),
               "\(autoProse.fastPathReason ?? "-") / \(veryLong.fastPathReason ?? "-")")
        await longDictation(report)
        // Hebel 6: eindeutige „X, nein warte, Y“-Korrektur löst Stufe 0 selbst (kein Modell, < 5 ms)
        // Clean-Mac (mamac, M1 Pro): Text war richtig, aber die erste Korrektur im Prozess zahlte die kalte
        // Regex-Kompilierung doppelt (Weg-Entscheidung + Stufe 0) und riss die 5 ms. Jetzt: im init vorgewärmt, 1 Auflösung.
        let callsBefore = SelfCorrectionRule.stats.resolveCalls
        let autoRule = await auto.polish("ähm wir treffen uns morgen um 14 Uhr nein warte um 15 Uhr im Studio", mode: .default, rawMode: false)
        let ruleCalls = SelfCorrectionRule.stats.resolveCalls - callsBefore
        report("LocalPolisher: `.auto` + eindeutige Selbstkorrektur → Regel in Stufe 0, kein Modellaufruf", autoRule.tier == .fast
               && autoRule.fastPathReason == "regel: selbstkorrektur" && autoRule.text == "wir treffen uns morgen um 15 Uhr im Studio"
               && fake.calls == 0 && autoRule.ms < 5,
               "\(autoRule.fastPathReason ?? "-"): \(autoRule.text) · \(String(format: "%.2f", autoRule.ms)) ms")
        report("LocalPolisher: Korrektur-Regel im init vorgewärmt und genau 1 Auflösung pro Politur (Kaltstart nicht im Diktat)",
               SelfCorrectionRule.stats.isWarm && ruleCalls == 1, "warm=\(SelfCorrectionRule.stats.isWarm) (Kaltstart \(String(format: "%.1f", SelfCorrectionRule.stats.warmUpMs)) ms) auflösungen=\(ruleCalls)")
        // nicht eindeutig („doch lieber“ zwischen Marker und neuer Zeit) → weiter Stufe 1
        fake.answer = { _ in "Wir treffen uns morgen um 14 Uhr, nein warte, doch lieber um 15 Uhr im Studio." }
        let autoCorrection = await auto.polish("ähm wir treffen uns morgen um 14 Uhr nein warte doch lieber um 15 Uhr im Studio", mode: .default, rawMode: false)
        report("LocalPolisher: `.auto` + nicht eindeutige Selbstkorrektur → Stufe 1", autoCorrection.tier == .appleIntelligence
               && fake.calls == 1, "\(autoCorrection.tier) \(autoCorrection.guardFallbackReason ?? "") \(autoCorrection.text)")
        fake.answer = { _ in "Ich wollte fragen, ob wir morgen um 10 Uhr nicht doch lieber das Meeting mit dem Team machen." }

        let tier1 = await p.polish(longRaw, mode: .default, rawMode: false, contextTerms: ["GraphQL"])
        let correctionShort = await p.polish("um 14 Uhr nein 15", mode: .default, rawMode: false)
        report("LocalPolisher Stufe 1 (appleIntelligence): Fließtext → Modell, <transcript>-Rahmung, Guard bestanden; kurze Selbstkorrektur geht ans Modell",
               tier1.tier == .appleIntelligence && tier1.guardFallbackReason == nil && tier1.text.hasPrefix("Ich wollte fragen")
               && fake.lastPrompt?.hasPrefix("<transcript>") == true && correctionShort.fastPathReason == nil && fake.calls == 3,
               "\(tier1.tier) \(tier1.text)")

        // Modell verliert die Verneinung / halluziniert Code / antwortet zu spät / wirft → 0-ms-Rückfall auf Stufe 0
        fake.answer = { _ in "Ich wollte fragen, ob wir morgen um 10 Uhr doch lieber das Meeting mit dem Team machen." }
        let lostNeg = await p.polish(longRaw, mode: .default, rawMode: false)
        fake.answer = { _ in "```swift\nlet meeting = Date()\n```" }
        let fenced = await p.polish(longRaw, mode: .default, rawMode: false)
        fake.delayMs = 1500
        var quick = p; quick.budgetMs = 150
        let t0 = Date()
        let late = await quick.polish(longRaw, mode: .default, rawMode: false)
        let lateMs = Date().timeIntervalSince(t0) * 1000
        fake.delayMs = 0; fake.error = FakeError()
        let thrown = await p.polish(longRaw, mode: .default, rawMode: false)
        fake.error = nil
        let fastText = LocalPostprocess.process(longRaw)
        report("LocalPolisher: Verneinung weg, Codeblock, Frist, Fehler → Stufe 0 mit Grund, Text nie verloren",
               lostNeg.guardFallbackReason == "negation" && fenced.guardFallbackReason == "codeblock" && late.guardFallbackReason == "frist"
               && lateMs < 900 && thrown.guardFallbackReason?.hasPrefix("fehler") == true
               && [lostNeg, fenced, late, thrown].allSatisfy { $0.tier == .fast && $0.text == fastText },
               "neg=\(lostNeg.guardFallbackReason ?? "-") code=\(fenced.guardFallbackReason ?? "-") frist=\(late.guardFallbackReason ?? "-") in \(Int(lateMs)) ms, fehler=\(thrown.guardFallbackReason ?? "-")")

        // Modell lässt den großen Satzanfang und den Punkt weg (Fall 1)
        fake.answer = { _ in "ich wollte fragen, ob wir morgen um 10 Uhr nicht doch lieber das Meeting mit dem Team machen" }
        let edges = await p.polish("Ich wollte fragen ob wir morgen um 10 Uhr nicht doch lieber das Meeting mit dem Team machen.", mode: .default, rawMode: false)
        report("LocalPolisher: Satzanfang groß und Satzende wie gesprochen wiederhergestellt", edges.tier == .appleIntelligence
               && edges.text == "Ich wollte fragen, ob wir morgen um 10 Uhr nicht doch lieber das Meeting mit dem Team machen.", edges.text)

        fake.available = false
        let noAI = await p.polish(longRaw, mode: .default, rawMode: false)
        fake.available = true
        report("LocalPolisher: ohne Apple Intelligence Stufe 0 (kein Fehler)", noAI.tier == .fast && noAI.fastPathReason == "kein Apple Intelligence", noAI.fastPathReason ?? "-")

        // Umschreiben der Auswahl
        fake.answer = { _ in "- Punkt A\n- Punkt B" }
        let rw = await p.rewrite(selectedText: "Punkt A und dann noch Punkt B", instruction: "mach daraus stichpunkte")
        fake.answer = { _ in "Treffen Montag 10 Uhr" }
        let rwBad = await p.rewrite(selectedText: "Wir treffen uns am Montag im Büro", instruction: "mach's kürzer")
        let before = fake.calls
        fake.answer = { _ in "Wir treffen uns am Montag   im Büro" }   // Modell kopiert nur
        let rwCopy = await p.rewrite(selectedText: "Wir treffen uns am Montag im Büro", instruction: "mach's förmlich")
        let copyCalls = fake.calls - before
        report("LocalPolisher Umschreiben: Stichpunkte übernommen, erfundene Zahl → Auswahl bleibt, Kopie → 2. Fassung, dann „unverändert“",
               rw.text == "- Punkt A\n- Punkt B" && rwBad.text == nil && rwBad.reason == "neue Zahlen 10"
               && rwCopy.text == nil && rwCopy.reason == "unverändert" && copyCalls == 2
               && fake.lastPrompt?.hasPrefix("Aufgabe: Formuliere den Text förmlich") == true
               && LocalPolisher.rewriteTask(for: "auf Englisch bitte").hasPrefix("Übersetze den Text ins Englische"),
               "\(rw.text ?? "-") / \(rwBad.reason ?? "-") / Kopie: \(rwCopy.reason ?? "-") nach \(copyCalls) Aufrufen")
    }
    // MARK: Privatsphäre in der Pipeline

    private static func privacy(_ report: (String, Bool, String) -> Void) async {
        let samples = [Int16](repeating: 0, count: 16_000)
        let ane: DictationPipeline.LocalTranscribe = { _, _ in LocalSTT.Output(text: "mein geheimer Text für heute", ms: 5) }
        func rig() -> (PipelineContracts.Rig, DictationPipeline, PrivateSink) {
            let r = PipelineContracts.Rig()
            let sink = PrivateSink()
            var p = r.pipeline(local: ane)
            p.excludedApps = Settings.defaultExcludedApps
            p.pastePrivately = { t in sink.pasted.append(t); return .pasted }
            p.copyPrivately = { t in sink.copied.append(t) }
            p.copyOnly = { t in sink.copiedNormal.append(t) }
            p.rescue = { t, _, _ in sink.rescued.append(t) }
            return (r, p, sink)
        }
        do {   // Inkognito: nichts im Speicher, nichts im Verlauf, WAV weg
            let (r, p, sink) = rig()
            var q = r.req("com.apple.Notes"); q.incognito = true
            let out = await p.run(samples: samples, q)
            report("Privat: Inkognito → 0 Einträge im Verlauf, WAV gelöscht, Einfügen über den privaten Weg",
                   out.privacy == .incognito && r.store.all().isEmpty && !r.audioKept && r.history.count() == 0 && out.id == nil
                   && sink.pasted == ["mein geheimer Text für heute"] && r.pasted.isEmpty && out.kind == .pasted(.pasted),
                   "privacy=\(out.privacy?.rawValue ?? "-") store=\(r.store.all().count) wav=\(r.audioKept) verlauf=\(r.history.count())")
        }
        do {   // Passwort-Manager vorne
            let (r, p, sink) = rig()
            let out = await p.run(samples: samples, r.req("com.1password.1password"))
            report("Privat: ausgeschlossene App (1Password) → 0 Einträge, WAV gelöscht, kein Verlauf",
                   out.privacy == .excludedApp && r.store.all().isEmpty && !r.audioKept && r.history.count() == 0 && sink.pasted.count == 1,
                   "privacy=\(out.privacy?.rawValue ?? "-") store=\(r.store.all().count) wav=\(r.audioKept)")
        }
        do {   // erst beim Einfügen vorne (App gewechselt)
            let (r, p0, sink) = rig()
            var p = p0; p.frontApp = { "com.bitwarden.desktop" }
            let out = await p.run(samples: samples, r.req("com.apple.Notes"))
            report("Privat: beim Einfügen ist ein Passwort-Manager vorne → nichts gespeichert, WAV gelöscht",
                   out.privacy == .excludedApp && r.store.all().isEmpty && r.history.count() == 0 && !r.audioKept && sink.pasted.count == 1,
                   "\(out.privacy?.rawValue ?? "-")")
        }
        do {   // Passwortfeld: nie eingefügt, nie auf die Platte, nie ungefragt in die Zwischenablage (P0 #5: Rettungs-Puffer)
            let (r, p, sink) = rig()
            var ctx = DictationContext(bundleID: "com.apple.Safari"); ctx.secure = true
            let out = await p.run(samples: samples, r.req("com.apple.Safari", ctx: ctx))
            report("Privat: Passwortfeld → nicht eingefügt, 0 Einträge, WAV gelöscht, im Rettungs-Puffer statt Zwischenablage",
                   out.kind == .rescued(.secureField) && out.privacy == .secure && r.store.all().isEmpty && !r.audioKept && r.pasted.isEmpty
                   && sink.rescued.count == 1 && sink.copiedNormal.isEmpty && sink.copied.isEmpty,
                   "\(out.kind) store=\(r.store.all().count) wav=\(r.audioKept)")
        }
        do {   // Inkognito + Passwortfeld: Zwischenablage ohne Verlaufs-Eintrag
            let (r, p, sink) = rig()
            var ctx = DictationContext(bundleID: "x"); ctx.secure = true
            var q = r.req(ctx: ctx); q.incognito = true
            let out = await p.run(samples: samples, q)
            report("Privat: Inkognito im Passwortfeld → Rettungs-Puffer, keine Zwischenablage", out.kind == .rescued(.secureField)
                   && sink.rescued.count == 1 && sink.copied.isEmpty && sink.copiedNormal.isEmpty && r.store.all().isEmpty, "\(out.kind)")
        }
        do {   // Inkognito, Erkennung scheitert: auch dann keine WAV
            let (r, p0, _) = rig()
            var p = p0; p.local = { _, _ in throw FakeError() }
            var q = r.req(); q.incognito = true
            let out = await p.run(samples: samples, q)
            report("Privat: Inkognito + Erkennung scheitert → WAV trotzdem gelöscht, ehrlicher Hinweis",
                   !r.audioKept && out.hudMessage == "Nicht erkannt, privat, keine Aufnahme gespeichert", out.hudMessage ?? "-")
        }
        do {   // Gegenprobe: normales Diktat speichert wie bisher
            let (r, p, sink) = rig()
            let out = await p.run(samples: samples, r.req("com.apple.Notes"))
            report("Privat: Gegenprobe normales Diktat → Verlauf + WAV bleiben, normaler Einfügeweg",
                   out.privacy == nil && r.store.all().count == 1 && r.history.count() == 1 && out.id != nil && r.audioKept
                   && r.pasted.count == 1 && sink.pasted.isEmpty, "")
        }
    }

    // MARK: Routing in der App (Stufe 0 / Stufe 1 / Roh-Modus)

    private static func routing(_ report: (String, Bool, String) -> Void) async {
        let samples = [Int16](repeating: 0, count: 16_000)
        let ane: DictationPipeline.LocalTranscribe = { _, _ in LocalSTT.Output(text: longRaw, ms: 5) }
        let fake = FakePolishModel()
        fake.answer = { _ in "Ich wollte fragen, ob wir morgen um 10 Uhr nicht doch lieber das Meeting mit dem Team machen." }
        do {   // auto → Fließtext Stufe 0 (Real-Voice-Gate), appleIntelligence → Stufe 1
            let r = PipelineContracts.Rig()
            var p = r.pipeline(local: ane)
            p.polisher = LocalPolisher(engine: .auto, model: fake)
            let auto = await p.run(samples: samples, r.req())
            p.polisher = LocalPolisher(engine: .appleIntelligence, model: fake)
            let ai = await p.run(samples: samples, r.req())
            report("Routing: auto → Stufe 0, appleIntelligence → Stufe 1, beides in der App",
                   auto.polishTier == .fast && ai.polishTier == .appleIntelligence
                   && r.pasted.last?.hasPrefix("Ich wollte fragen,") == true, "\(auto.polishTier?.rawValue ?? "-") / \(r.pasted.last ?? "-")")
        }
        do {   // nur schnell: nie ein Modell
            let r = PipelineContracts.Rig()
            var p = r.pipeline(local: ane)
            let before = fake.calls
            p.polisher = LocalPolisher(engine: .fastOnly, model: fake)
            let out = await p.run(samples: samples, r.req())
            report("Routing: „nur schnell“ → Stufe 0, kein Modell-Aufruf", out.polishTier == .fast && fake.calls == before
                   && r.pasted.count == 1, "\(out.polishTier?.rawValue ?? "-") calls=\(fake.calls - before)")
        }
        do {   // Roh-Modus (Terminal, T3): deterministisch wie früher der Daemon, auch wenn Apple Intelligence gewählt ist
            let r = PipelineContracts.Rig()
            var p = r.pipeline(local: ane)
            let before = fake.calls
            p.polisher = LocalPolisher(engine: .appleIntelligence, model: fake)
            let out = await p.run(samples: samples, r.req(raw: true))
            report("Routing: Roh-Modus → native Nachbearbeitung ohne Modell", out.polishTier == .fast && fake.calls == before
                   && r.pasted == [LocalPostprocess.process(longRaw)], "\(r.pasted)")
        }
        do {   // ohne Polisher: nur `LocalPostprocess` mit dem Glossar
            let r = PipelineContracts.Rig()
            var p = r.pipeline(local: ane)
            p.glossary = (["Meeting"], [:])
            let out = await p.run(samples: samples, r.req())
            report("Routing: ohne Polisher → LocalPostprocess mit Glossar", out.polishTier == nil
                   && r.pasted == [LocalPostprocess.process(longRaw, terms: ["Meeting"])] && r.store.last()?.status == "pending", "\(r.pasted)")
        }
        do {   // Umschreiben mit Apple Intelligence; abgelehnt → Auswahl bleibt
            let r = PipelineContracts.Rig()
            let ins: DictationPipeline.LocalTranscribe = { _, _ in LocalSTT.Output(text: "mach daraus stichpunkte", ms: 5) }
            var p = r.pipeline(local: ins)
            let rf = FakePolishModel(); rf.answer = { _ in "- Punkt A\n- Punkt B" }
            p.polisher = LocalPolisher(engine: .auto, model: rf)
            var ctx = DictationContext(bundleID: "com.apple.Notes"); ctx.selectedText = "Punkt A und Punkt B"
            let ok = await p.run(samples: samples, r.req("com.apple.Notes", ctx: ctx, rewrite: true))
            rf.answer = { _ in "Am 12. Mai: Punkt A" }
            let r2 = PipelineContracts.Rig()
            var p2 = r2.pipeline(local: ins); p2.polisher = LocalPolisher(engine: .auto, model: rf)
            let bad = await p2.run(samples: samples, r2.req("com.apple.Notes", ctx: ctx, rewrite: true))
            report("Routing: Umschreiben lokal; Guard lehnt ab → Auswahl unverändert",
                   ok.kind == .pasted(.pasted) && r.pasted == ["- Punkt A\n- Punkt B"]
                   && bad.kind == .rewriteUnavailable && r2.pasted.isEmpty && bad.hudMessage == "Umschreiben nicht sicher, Auswahl unverändert",
                   "\(r.pasted) / \(bad.kind) \(bad.guardFallbackReason ?? "-")")
        }
        do {   // „nur schnell“: kein Umschreiben (Auswahl bleibt), auto: umgeschrieben
            let ins: DictationPipeline.LocalTranscribe = { _, _ in LocalSTT.Output(text: "mach daraus stichpunkte", ms: 5) }
            var ctx = DictationContext(bundleID: "com.apple.Notes"); ctx.selectedText = "Punkt A und Punkt B"
            let rf = FakePolishModel(); rf.answer = { _ in "- Punkt A\n- Punkt B" }
            let r1 = PipelineContracts.Rig()
            var p1 = r1.pipeline(local: ins); p1.polisher = LocalPolisher(engine: .fastOnly, model: rf)
            let fast = await p1.run(samples: samples, r1.req("com.apple.Notes", ctx: ctx, rewrite: true))
            let callsAfterFast = rf.calls
            let r2 = PipelineContracts.Rig()
            var p2 = r2.pipeline(local: ins); p2.polisher = LocalPolisher(engine: .auto, model: rf)
            let auto = await p2.run(samples: samples, r2.req("com.apple.Notes", ctx: ctx, rewrite: true))
            report("Routing: „nur schnell“ schreibt nie um (Auswahl bleibt); auto → lokal umgeschrieben",
                   fast.kind == .rewriteUnavailable && r1.pasted.isEmpty && callsAfterFast == 0
                   && auto.polishTier == .appleIntelligence && r2.pasted == ["- Punkt A\n- Punkt B"] && rf.calls == 1,
                   "\(r1.pasted) / \(r2.pasted)")
        }
    }

    // MARK: Einstellungen

    private static func settings(_ report: (String, Bool, String) -> Void) {
        let suite = "tell40.selftest.\(UUID().uuidString)"
        guard let d = UserDefaults(suiteName: suite) else { report("Einstellungen: Test-Suite", false, suite); return }
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        // Bestand vor 4.0: nur alte Schlüssel
        d.set(false, forKey: "keepInClipboard"); d.set(false, forKey: "pasteEnabled"); d.set(true, forKey: "vocabularyBoost")
        d.set(true, forKey: "modelPolish"); d.set(420, forKey: "restoreDelayMs"); d.set("daemon", forKey: "polishEngine")
        let s = Settings(defaults: d)
        let kept = !s.keepInClipboard && !s.pasteEnabled && s.vocabularyBoost && s.restoreDelayMs == 420
        let defaults = s.polishEngine == .auto && !s.directAXInsert && !s.incognitoMode && s.excludedApps == Settings.defaultExcludedApps
        s.incognitoMode = true; s.polishEngine = .appleIntelligence; s.excludedApps = ["com.example.vault"]
        d.set("quatsch", forKey: "polishEngine")
        let again = Settings(defaults: d)
        report("Einstellungen: alter Bestand bleibt, „daemon“ (Tell ≤ 5.0) wird „Automatisch“, Speichern hält",
               kept && defaults && again.incognitoMode && again.polishEngine == .auto && again.excludedApps == ["com.example.vault"]
               && again.isExcluded("COM.example.Vault") && !again.isExcluded(nil) && !again.keepInClipboard,
               "kept=\(kept) defaults=\(defaults) engine=\(again.polishEngine.rawValue)")
    }

    // MARK: Zwischenablage + Direct AX (nur Regeln, nie ausgeführt)

    private static func clipboard(_ report: (String, Bool, String) -> Void) {
        let pb = NSPasteboard(name: NSPasteboard.Name("de.lucaschweigmann.superwispr.selftest.tell40"))
        defer { pb.releaseGlobally() }
        func types() -> Set<NSPasteboard.PasteboardType> { Set(pb.pasteboardItems?.first?.types ?? []) }
        Paster.write("a", to: pb, transient: true)
        let transient = types()
        Paster.write("b", to: pb, transient: false, concealed: true)
        let concealed = types()
        Paster.write("c", to: pb, transient: false)
        let plain = types()
        report("Zwischenablage: transient = Transient + Concealed, privat liegen lassen = Concealed, normal = keins",
               transient.isSuperset(of: [Paster.transientType, Paster.concealedType])
               && concealed.contains(Paster.concealedType) && !concealed.contains(Paster.transientType)
               && !plain.contains(Paster.concealedType) && !plain.contains(Paster.transientType), "")
        let chrome = FrontApp(pid: 1, bundleID: "com.google.Chrome", name: "Chrome", bundleURL: nil)
        let ghostty = FrontApp(pid: 1, bundleID: "com.mitchellh.ghostty", name: "Ghostty", bundleURL: nil)
        let notes = FrontApp(pid: 1, bundleID: "com.apple.Notes", name: "Notizen", bundleURL: nil)
        report("Direct AX: nie in Chromium/Electron, Terminals oder ohne App (dort ⌘V); native Apps erlaubt",
               Paster.directAXUnsupported(chrome) && Paster.directAXUnsupported(ghostty) && Paster.directAXUnsupported(nil)
               && !Paster.directAXUnsupported(notes), "")
    }
}
/// Aufgezeichnete private Einfüge-/Kopierwege im Selftest
@MainActor
final class PrivateSink {
    var pasted: [String] = []
    var copied: [String] = []
    var copiedNormal: [String] = []
    var rescued: [String] = []
}
