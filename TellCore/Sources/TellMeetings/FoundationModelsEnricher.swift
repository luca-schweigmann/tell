import Foundation
import TellCore
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Lokales „Enhance“ (D-019 E2) mit Apples On-Device-Modell (FoundationModels, macOS/iOS 26). Je getippter Zeile sieht
/// das Modell nur das zeitlich verankerte Belegfenster, nie das ganze Meeting. Lange Fenster (60-Minuten-Meeting)
/// laufen als Map-Reduce: Map schlägt je Abschnitt (≤ `chunkCharacters` Zeichen) Aussagen mit Segment-ID und wörtlichem
/// Zitat vor, Reduce wählt aus allen Vorschlägen die besten. Jede Aussage geht danach durch `HybridSynthesizer.refine`,
/// also durch `NoteStyle` und `NumberGuard`: Eine erfundene Zahl oder ein falsches Zitat landet in `unsure`, nie in
/// den Notizen. Ohne Modell (OS < 26, Apple Intelligence aus, Modell lädt) oder bei einem Fehler des Modells liefert
/// `ExtractiveEnricher` die Zeile. Andere lokale Modelle (z. B. MLX auf dem Mac) docken über `Generate` an.
public struct FoundationModelsEnricher: NoteEnricher {
    /// Vorschlag des Modells: Aussage plus Beleg aus genau einem Segment
    public struct Draft: Sendable, Equatable {
        public var text: String
        public var kind: EvidencedClaim.Kind
        public var segmentId: String
        public var quote: String
        public init(text: String, kind: EvidencedClaim.Kind, segmentId: String, quote: String) {
            self.text = text; self.kind = kind; self.segmentId = segmentId; self.quote = quote
        }
    }

    public enum Phase: String, Sendable { case map, reduce }
    /// Ein lokaler Modellaufruf: Phase und fertiger Prompt → Vorschläge
    public typealias Generate = @Sendable (_ phase: Phase, _ prompt: String) async throws -> [Draft]

    public let endpoint: URL? = nil
    public var maxPerNote = 3
    /// Zeichen je Prompt. Apples Modell hat 4096 Token Kontext für Anweisung, Schema, Prompt und Antwort; 6000 Zeichen
    /// deutscher Text sind rund 2000 Token.
    public var chunkCharacters = 6_000
    let generate: Generate?
    let fallback = ExtractiveEnricher()

    /// Apples Systemmodell, falls verfügbar, sonst `ExtractiveEnricher`
    public init() { generate = Self.systemModel() }
    /// Eigenes lokales Modell (Tests, später MLX). nil = kein Modell, `ExtractiveEnricher` übernimmt.
    public init(generate: Generate?) { self.generate = generate }

    public var name: String { generate == nil ? fallback.name : "foundation-models-v1" }

    public func enrich(note: MeetingNote, evidence: [TranscriptSegment], meeting: Meeting) async throws -> [EvidencedClaim] {
        guard let generate, !evidence.isEmpty else { return try await fallback.enrich(note: note, evidence: evidence, meeting: meeting) }
        let drafts: [Draft]
        do {
            drafts = try await mapReduce(note: note.text, evidence: evidence, generate: generate)
        } catch {
            return try await fallback.enrich(note: note, evidence: evidence, meeting: meeting)
        }
        return drafts.prefix(maxPerNote).map { claim($0, evidence: evidence) }
    }

    /// Das Systemmodell paraphrasiert Zitate, setzt „Beschluss:“ vor Nicht-Beschlüsse und erfindet Nomen. Jeder Vorschlag wird
    /// deshalb vor dem Kürzen auf `maxPerNote` an den echten Text gebunden; Unbelegbares fällt weg, damit es keinen
    /// Platz der guten Aussagen belegt. Die Zahlenprüfung bleibt Sache von `NumberGuard`.
    func grounded(_ drafts: [Draft], note: String, evidence: [TranscriptSegment], topical: Bool) -> [Draft] {
        var good: [Draft] = [], unbound: [Draft] = []
        for d in drafts {
            switch Self.ground(d, note: note, evidence: evidence, topical: topical) {
            case .bound(let b): good.append(b)
            // falsches Zitat: weiter bis `NumberGuard`, das es unter „unsicher“ einträgt; hinter den guten, damit es keinen Platz nimmt
            case .unbound: unbound.append(d)
            case .dropped: break
            }
        }
        return good + unbound
    }

    func mapReduce(note: String, evidence: [TranscriptSegment], generate: Generate) async throws -> [Draft] {
        let chunks = Self.chunks(evidence, budget: chunkCharacters - Self.mapPrompt(note: note, segments: []).count)
        var drafts: [Draft] = []
        for c in chunks {
            try Task.checkCancellation()
            drafts += grounded(try await generate(.map, Self.mapPrompt(note: note, segments: c)), note: note, evidence: evidence, topical: chunks.count > 1).prefix(maxPerNote)
        }
        guard chunks.count > 1 || drafts.count > maxPerNote else { return drafts }
        // Reduce in Stufen, bis die Auswahl in einen Prompt passt und höchstens `maxPerNote` lang ist
        while drafts.count > maxPerNote {
            try Task.checkCancellation()
            var next: [Draft] = []
            for batch in Self.batches(drafts, note: note, budget: chunkCharacters, minimum: maxPerNote + 1) {
                next += grounded(try await generate(.reduce, Self.reducePrompt(note: note, drafts: batch)), note: note, evidence: evidence, topical: chunks.count > 1).prefix(maxPerNote)
            }
            guard next.count < drafts.count else { return Array(next.prefix(maxPerNote)) }
            drafts = next
        }
        return drafts
    }

    /// Vorschlag → Aussage. Unbekanntes Segment oder fremdes Zitat bleibt drin: NumberGuard weist es nachweisbar ab.
    func claim(_ d: Draft, evidence: [TranscriptSegment]) -> EvidencedClaim {
        let seg = evidence.first { $0.id == d.segmentId }
        let e = seg.map { Evidence(segment: $0, quote: d.quote) }
            ?? Evidence(segmentId: d.segmentId, quote: d.quote, t0: 0, t1: 0, speakerId: "")
        return EvidencedClaim(text: d.text, kind: d.kind, evidence: [e], speakerId: d.kind == .todo ? e.speakerId : nil)
    }

    // MARK: Bindung an den echten Text

    static let labels = ["beschluss:", "offen:", "todo:", "to-do:"]
    /// Verneinungen, die der Zahlenwächter nicht kennt, die aber den Sinn drehen („kaum noch gepflegt“)
    static let softNegations: Set<String> = ["kaum"]
    static let nounStop: Set<String> = ["beim", "eine", "einen", "einem", "einer", "alle", "alles", "auch", "noch", "nach", "dies", "diese",
                                        "dieser", "dieses", "dann", "wird", "sind", "gibt", "bleibt", "heute", "aktuell", "damit", "dabei"]

    static func stripLabel(_ text: String) -> String {
        var t = text.trimmingCharacters(in: .whitespaces)
        while let l = labels.first(where: { t.lowercased().hasPrefix($0) }) { t = String(t.dropFirst(l.count)).trimmingCharacters(in: .whitespaces) }
        return t
    }

    static func hasNegation(_ s: String) -> Bool {
        NumberGuard.hasNegation(s) || TextTools.words(s).contains(where: softNegations.contains)
    }

    /// Wortstamm-Gleichheit für Nomen: gleicher Anfang (mindestens 5 Zeichen, bei kurzen Wörtern das ganze Wort) oder Kompositum
    static func sameNoun(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        if min(a.count, b.count) >= 5, a.contains(b) || b.contains(a) { return true }
        return TextTools.commonPrefix(a, b) >= min(5, min(a.count, b.count)) && min(a.count, b.count) >= 4
    }

    /// Nomen der Aussage (groß geschrieben, ab 4 Buchstaben, Teile von Bindestrich-Komposita einzeln)
    static func nouns(_ s: String) -> [String] {
        s.split { !$0.isLetter }.map(String.init).filter {
            $0.count >= 4 && $0.first?.isUppercase == true && !TextTools.stopwords.contains($0.lowercased()) && !nounStop.contains($0.lowercased())
        }
    }

    /// Echter Beleg: Das Zitat steht wörtlich im Segment. Sonst wird auf den Satz zurückgesetzt, aus dem das Modell
    /// erkennbar zitiert hat (Zitatwörter zu mindestens 60 % darin), auch wenn es die Segment-ID verwechselt hat.
    static func locate(_ d: Draft, in evidence: [TranscriptSegment]) -> (segment: TranscriptSegment, quote: String)? {
        var quote = TextTools.normalizedSpaces(d.quote)
        // das Modell setzt gern einen Schlusspunkt, wo im Segment ein Komma steht
        while let l = quote.last, ".!?…,;:".contains(l), !quote.dropLast().allSatisfy(\.isNumber) { quote.removeLast() }
        guard !quote.isEmpty else { return nil }
        func has(_ s: TranscriptSegment) -> Bool { TextTools.normalizedSpaces(s.text).range(of: quote, options: .caseInsensitive) != nil }
        if let own = evidence.first(where: { $0.id == d.segmentId }), has(own) { return (own, quote) }
        if let other = evidence.first(where: has) { return (other, quote) }
        let q = Set(TextTools.words(quote))
        guard q.count >= 2 else { return nil }
        var best: (segment: TranscriptSegment, quote: String, score: Double)?
        for s in evidence {
            for sentence in TextTools.sentences(TextTools.normalizedSpaces(s.text)) {
                let hit = Double(q.intersection(Set(TextTools.words(sentence))).count) / Double(q.count)
                let score = hit + (s.id == d.segmentId ? 0.001 : 0)
                if score > (best?.score ?? 0) { best = (s, sentence, score) }
            }
        }
        guard let best, best.score >= 0.6 else { return nil }
        return (best.segment, best.quote)
    }

    enum Grounding { case bound(Draft), unbound, dropped }

    /// `.unbound`: das Zitat steht nirgends im Belegfenster. `.dropped`: Zitat ist eine Frage, die Aussage erfindet oder
    /// verliert eine Verneinung oder nennt Nomen ohne Beleg in Zitat, Notiz oder Sprechername oder (nur bei langen Fenstern) kein Wort mit der Notiz gemein hat. Die Art bleibt nur mit
    /// Anzeichen im Zitat („Beschluss“ braucht einen Beschlusshinweis, sonst ist es ein Fakt).
    static func ground(_ draft: Draft, note: String, evidence: [TranscriptSegment], topical: Bool = false) -> Grounding {
        guard let hit = locate(draft, in: evidence) else { return .unbound }
        var d = draft
        d.segmentId = hit.segment.id
        d.quote = hit.quote
        let spoken = TextTools.normalizedSpaces(hit.segment.text)
        let question = d.quote.hasSuffix("?") || spoken.range(of: d.quote, options: .caseInsensitive).map { spoken[$0.upperBound...].first == "?" } == true
        guard !question else { return .dropped }
        if d.kind == .decision, !HybridSynthesizer.isDecision(d.quote) { d.kind = .fact }
        if d.kind == .todo, !HybridSynthesizer.isCommitment(d.quote) { d.kind = .fact }
        // das Modell setzt „Beschluss:“ auch vor Fakten; das Etikett gehört nur an echte Beschlüsse
        let bare = stripLabel(d.text)
        let text = d.kind == .decision ? "\(NoteStyle.decisionPrefix) \(bare)" : bare
        // eine Aussage ohne Zahl und unter drei Wörtern („Ziel erreicht.“) sagt nichts, was die Notiz nicht schon sagt
        guard NoteStyle.wordCount(bare) >= 3 || !NumberGuard.quantities(bare).isEmpty else { return .dropped }
        // Über ein langes Fenster (Map-Reduce) greift das Modell sonst irgendeinen Satz auf: die Aussage muss zur Notiz passen.
        // Im verankerten Fenster (höchstens 3 Segmente mit Wortüberlapp) hat das schon der Anker geleistet („Budget“ ~ „50 Euro“).
        let noteWords = topical ? TextTools.contentWords(note) : []
        let claimWords = TextTools.contentWords(bare + " " + d.quote)
        if !noteWords.isEmpty, !noteWords.contains(where: { n in claimWords.contains { $0 == n || (min($0.count, n.count) >= 4 && TextTools.commonPrefix($0, n) >= 4) } }) {
            return .dropped
        }
        let claimNeg = hasNegation(bare), quoteNeg = hasNegation(d.quote)
        if claimNeg && !quoteNeg { return .dropped }
        if quoteNeg && !claimNeg && NumberGuard.quantities(bare).isEmpty { return .dropped }
        let support = Set(TextTools.words([d.quote, note, hit.segment.attribution.label].joined(separator: " ")))
        for n in nouns(bare) where !support.contains(where: { sameNoun($0, n.lowercased()) }) { return .dropped }
        d.text = text
        return .bound(d)
    }

    // MARK: Prompts

    static func line(_ s: TranscriptSegment) -> String {
        "[\(s.id)] \(s.attribution.label): \(TextTools.normalizedSpaces(s.text))"
    }

    /// Segmente in Abschnitte teilen, die zusammen höchstens `budget` Zeichen haben (ein Segment wird nie geteilt,
    /// sonst stünde sein Zitat in zwei Prompts halb)
    static func chunks(_ segments: [TranscriptSegment], budget: Int) -> [[TranscriptSegment]] {
        var out: [[TranscriptSegment]] = [], cur: [TranscriptSegment] = [], size = 0
        for s in segments {
            let n = line(s).count + 1
            if size + n > budget, !cur.isEmpty { out.append(cur); cur = []; size = 0 }
            cur.append(s); size += n
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    static func batches(_ drafts: [Draft], note: String, budget: Int, minimum: Int) -> [[Draft]] {
        var out: [[Draft]] = [], cur: [Draft] = []
        for d in drafts {
            if cur.count >= minimum, reducePrompt(note: note, drafts: cur + [d]).count > budget { out.append(cur); cur = [] }
            cur.append(d)
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    static func mapPrompt(note: String, segments: [TranscriptSegment]) -> String {
        """
        Notiz: \(note)
        Transkript-Ausschnitt (ID, Sprecher, Text):
        \(segments.map(line).joined(separator: "\n"))
        """
    }

    static func reducePrompt(note: String, drafts: [Draft]) -> String {
        """
        Notiz: \(note)
        Vorschläge (Art, Segment-ID, Zitat, Aussage):
        \(drafts.map { "- \($0.kind.rawValue) | \($0.segmentId) | „\($0.quote)“ | \($0.text)" }.joined(separator: "\n"))
        """
    }

    static func instructions(_ phase: Phase) -> String {
        let common = """
        Du ergänzt eine getippte Meeting-Notiz auf Deutsch. Jede Aussage: höchstens 14 Wörter, sachlich, ohne ich, wir \
        oder du, nur ausdrücklich getroffene Beschlüsse (beschlossen, vereinbart, entschieden) beginnen mit „Beschluss:“. Jede Aussage nennt genau ein Segment und ein wörtliches Zitat aus \
        genau diesem Segment; das Zitat ist ein unveränderter Satz oder Satzteil. Nenne keine Sprecher und keine Namen. Nenne \
        nur Zahlen, die wörtlich im Zitat stehen. Nichts erfinden und nichts umdeuten; lieber keine Aussage.
        """
        switch phase {
        case .map: return common + " Nutze nur den gegebenen Ausschnitt. Höchstens 3 Aussagen, nur was zur Notiz passt."
        case .reduce: return common + " Wähle aus den Vorschlägen höchstens 3 aus, die die Notiz am besten ergänzen. Segment-ID und Zitat unverändert übernehmen."
        }
    }

    static func kind(_ raw: String) -> EvidencedClaim.Kind { EvidencedClaim.Kind(rawValue: raw.lowercased()) ?? .fact }

    // MARK: Apples Systemmodell

    static func systemModel() -> Generate? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *), SystemLanguageModel.default.availability == .available {
            return { phase, prompt in try await SystemModelBackend.generate(phase, prompt) }
        }
        #endif
        return nil
    }
}

#if canImport(FoundationModels)
/// Strukturierte Antwort des Systemmodells (`@Generable`: das Modell kann nur dieses Schema ausgeben)
@available(macOS 26.0, iOS 26.0, *)
@Generable
struct GeneratedClaims {
    @Guide(description: "Höchstens 3 Aussagen, die die Notiz ergänzen", .maximumCount(3))
    var claims: [GeneratedClaim]

    var drafts: [FoundationModelsEnricher.Draft] {
        claims.map { .init(text: $0.text, kind: FoundationModelsEnricher.kind($0.kind), segmentId: $0.segmentId, quote: $0.quote) }
    }
}

@available(macOS 26.0, iOS 26.0, *)
@Generable
struct GeneratedClaim {
    @Guide(description: "Notizzeile, höchstens 14 Wörter, sachlich")
    var text: String
    @Guide(description: "Art der Aussage", .anyOf(["fact", "decision", "todo"]))
    var kind: String
    @Guide(description: "ID des Belegsegments, genau wie im Ausschnitt, z. B. s012")
    var segmentId: String
    @Guide(description: "Wörtliches Zitat aus genau diesem Segment")
    var quote: String
}

@available(macOS 26.0, iOS 26.0, *)
enum SystemModelBackend {
    /// Eine frische Sitzung je Aufruf: kein Verlauf, der das Kontextfenster füllt
    static func generate(_ phase: FoundationModelsEnricher.Phase, _ prompt: String) async throws -> [FoundationModelsEnricher.Draft] {
        let session = LanguageModelSession(instructions: FoundationModelsEnricher.instructions(phase))
        let r = try await session.respond(to: prompt, generating: GeneratedClaims.self, options: GenerationOptions(samplingMode: .greedy))
        return r.content.drafts
    }
}
#endif
