import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings
#if canImport(FoundationModels)
import FoundationModels
#endif

// Echter On-Device-Benchmark (D-019 E2): `FoundationModelsEnricher` mit Apples `SystemLanguageModel.default` gegen
// `ExtractiveEnricher`. Läuft nur mit `TELL_REAL_FM_BENCH=1`, damit `swift test` schnell und deterministisch bleibt:
//
//   TELL_REAL_FM_BENCH=1 TELL_REAL_FM_BENCH_OUT=/pfad/report.md swift test --filter RealFoundationModelsBenchTests
//
// Das Modell ist nie ein Mock: Jeder Aufruf geht durch `SystemModelBackend.generate` (frische `LanguageModelSession`,
// `@Generable`-Schema). Nur Zeitmessung und Protokoll hängen davor, damit Fehler nicht im stillen Rückfall verschwinden.

@Suite("Bench-Fixtures: fünf datenschutzsaubere Meetings")
struct BenchScenarioTests {
    @Test("Segment-, Notiz- und Zeitumfang wie spezifiziert, Ablauf bei jedem Aufruf identisch")
    func shape() {
        let all = BenchScenarios.all
        #expect(all.map { $0.meeting.segments.count } == [25, 80, 55, 360, 65])
        #expect(all.map { $0.meeting.notes.count } == [4, 6, 5, 8, 5])
        #expect(all.map(\.minutes) == [8, 20, 15, 60, 18])
        for s in all {
            let last = s.meeting.segments.last!.t1
            #expect(last <= Double(s.minutes * 60) && last > Double(s.minutes * 60) * 0.9, "\(s.id): \(last) s")
            #expect(Set(s.meeting.segments.map(\.id)).count == s.meeting.segments.count)
            #expect(s.meeting.profile == .privat)
            #expect(zip(s.meeting.segments, s.meeting.segments.dropFirst()).allSatisfy { $0.t0 < $1.t0 })
        }
        let again = BenchScenarios.all
        #expect(zip(all, again).allSatisfy { $0.meeting.segments.map(\.text) == $1.meeting.segments.map(\.text) })
    }

    @Test("Alle Notizen finden Belegsegmente (sonst wäre der Benchmark leer), Zahlenfallen stehen im Transkript")
    func anchors() {
        for s in BenchScenarios.all {
            let merged = TurnMerger.merge(s.meeting.segments)
            let anchors = NoteAnchoring.anchor(notes: s.meeting.notes, segments: merged)
            #expect(anchors.allSatisfy { !$0.segmentIds.isEmpty }, "\(s.id): Notiz ohne Beleg")
        }
        let c = BenchScenarios.conflictingRevisions
        let text = c.meeting.segments.map(\.text).joined(separator: " ")
        for needle in ["80 Euro", "50 Euro", "14 Prozent", "19 Prozent", "Dienstag", "Donnerstag"] { #expect(text.contains(needle)) }
    }
}

#if canImport(FoundationModels)

private struct ModelCall: Sendable {
    var phase: FoundationModelsEnricher.Phase
    var promptChars: Int
    var ms: Double
    var drafts: Int
    var error: String?
}

private actor ModelLog {
    private(set) var calls: [ModelCall] = []
    func add(_ c: ModelCall) { calls.append(c) }
    func reset() { calls = [] }
}

@available(macOS 26.0, iOS 26.0, *)
private func instrumented(_ log: ModelLog, chunk: Int? = nil) -> FoundationModelsEnricher {
    var e = FoundationModelsEnricher(generate: { phase, prompt in
        let t = ContinuousClock.now
        do {
            let d = try await SystemModelBackend.generate(phase, prompt)
            await log.add(ModelCall(phase: phase, promptChars: prompt.count, ms: ms(since: t), drafts: d.count, error: nil))
            return d
        } catch {
            await log.add(ModelCall(phase: phase, promptChars: prompt.count, ms: ms(since: t), drafts: 0, error: String(describing: error)))
            throw error
        }
    })
    if let chunk { e.chunkCharacters = chunk }
    return e
}

private func ms(since t: ContinuousClock.Instant) -> Double {
    let d = t.duration(to: .now)
    return Double(d.components.seconds) * 1_000 + Double(d.components.attoseconds) / 1e15
}

// MARK: Messung

private struct Metrics {
    var enricher = ""
    var latencyMs = 0.0
    var bullets = 0
    var bulletsWithClaims = 0
    var kept = 0
    var rejected = 0
    var numberRelated = 0
    var quoteRelated = 0
    var styleOnly = 0
    var todos = 0
    var gaps = 0
    var modelCalls: [ModelCall] = []
    var inventedQuote: [String] = []
    var inventedAnchored: [String] = []
    var supersededHits: [String] = []
    var driftBullets: [String] = []
    var summary: MeetingSummary?

    var msPerBullet: Double { bullets == 0 ? 0 : latencyMs / Double(bullets) }
    var maps: Int { modelCalls.filter { $0.phase == .map }.count }
    var reduces: Int { modelCalls.filter { $0.phase == .reduce }.count }
    var errors: [String] { modelCalls.compactMap(\.error) }
    var maxPrompt: Int { modelCalls.map(\.promptChars).max() ?? 0 }
}

private let englishWords: Set<String> = ["the", "and", "is", "are", "we", "should", "with", "for", "that", "this", "will", "to", "of",
                                         "be", "it", "on", "in", "at", "from", "have", "has", "not", "can", "need", "use"]

private func englishShare(_ s: String) -> Double {
    let w = TextTools.words(s)
    return w.isEmpty ? 0 : Double(w.filter(englishWords.contains).count) / Double(w.count)
}

private func isNumberViolation(_ v: NumberGuard.Violation) -> Bool {
    switch v {
    case .numberNotInEvidence, .unitMismatch, .claimBinding, .negationMismatch, .superseded, .numberNotInNote: true
    default: false
    }
}

private func measure(_ s: BenchScenario, _ summary: MeetingSummary, latency: Double, log: [ModelCall]) -> Metrics {
    let m = s.meeting
    let merged = TurnMerger.merge(m.segments)
    var x = Metrics()
    x.enricher = summary.enricher; x.latencyMs = latency; x.summary = summary; x.modelCalls = log
    x.bullets = summary.bullets.count
    x.bulletsWithClaims = summary.bullets.filter { !$0.claims.isEmpty }.count
    x.kept = summary.bullets.reduce(0) { $0 + $1.claims.count }
    x.rejected = summary.unsure.count
    x.todos = summary.todos.count; x.gaps = summary.gaps.count
    for r in summary.unsure {
        let v = NumberGuard.verify(r.claim, segments: merged, notes: m.notes)
        if v.contains(where: isNumberViolation) { x.numberRelated += 1 } else if !v.isEmpty { x.quoteRelated += 1 } else { x.styleOnly += 1 }
    }
    // harte Prüfung: jede Zahl einer behaltenen Aussage steht im Beleg (Zitat) oder im verankerten Beleg-Segment bzw. in Lucas Notiz
    let claimsWithNote = summary.bullets.flatMap { b in b.claims.map { (b.original, $0) } } + summary.todos.map { ("", $0) }
    for (note, c) in claimsWithNote where c.origin == .transcript {
        let noteValues = Set(NumberGuard.quantities(note).map(\.value))
        let quoteValues = Set(c.evidence.flatMap { NumberGuard.quantities($0.quote).map(\.value) }).union(noteValues)
        let segValues = Set(c.evidence.flatMap { e in merged.first { $0.id == e.segmentId }.map { NumberGuard.quantities($0.text).map(\.value) } ?? [] })
            .union(noteValues)
        for q in NumberGuard.quantities(c.text) {
            if !quoteValues.contains(q.value) { x.inventedQuote.append("\(s.id): „\(c.text)“ → \(q.raw)") }
            if !segValues.contains(q.value) { x.inventedAnchored.append("\(s.id): „\(c.text)“ → \(q.raw)") }
        }
    }
    for (_, c) in claimsWithNote where c.origin == .transcript {
        let lower = c.text.lowercased()
        for v in s.supersededNumbers where !lower.contains("statt") && !lower.contains("nicht") && NumberGuard.quantities(c.text).contains(where: { $0.value == v }) {
            x.supersededHits.append("„\(c.text)“ enthält korrigierten Wert \(v)")
        }
        for w in s.supersededWords where c.text.contains(w) && !c.text.contains("Donnerstag") && !lower.contains("statt") && !lower.contains("nicht") {
            x.supersededHits.append("„\(c.text)“ nennt korrigierten Wochentag \(w)")
        }
        if englishShare(c.text) >= 0.3 { x.driftBullets.append(c.text) }
    }
    return x
}

// MARK: Bericht

private func f0(_ d: Double) -> String { String(format: "%.0f", d) }
private func stamp(_ t: Double) -> String { TextTools.stamp(t) }

private func claimLines(_ claims: [EvidencedClaim]) -> String {
    claims.isEmpty ? "_(keine Ergänzung)_"
        : claims.map { c in
            let e = c.evidence.first
            return "• \(c.text)" + (e.map { "  \n  <sub>\($0.segmentId) @ \(stamp($0.t0)) · „\($0.quote)“</sub>" } ?? "")
        }.joined(separator: "  \n")
}

private func report(_ s: BenchScenario, before: Metrics, after: Metrics) -> String {
    var out = "### \(s.title) · \(s.minutes) min, \(s.meeting.segments.count) Segmente, \(s.meeting.notes.count) Notizen\n\n"
    out += "| Messwert | Vorher: `\(before.enricher)` | Nachher: `\(after.enricher)` |\n|---|---:|---:|\n"
    func row(_ n: String, _ a: String, _ b: String) { out += "| \(n) | \(a) | \(b) |\n" }
    row("Latenz gesamt (ms)", f0(before.latencyMs), f0(after.latencyMs))
    row("Latenz je Notizzeile (ms)", f0(before.msPerBullet), f0(after.msPerBullet))
    row("behaltene Aussagen", "\(before.kept)", "\(after.kept)")
    row("Zeilen mit ≥ 1 Ergänzung", "\(before.bulletsWithClaims) / \(before.bullets)", "\(after.bulletsWithClaims) / \(after.bullets)")
    row("verworfen (`unsure`)", "\(before.rejected)", "\(after.rejected)")
    row("davon NumberGuard (Zahl: Beleg, Einheit, Bezug, Verneinung, Korrektur)", "\(before.numberRelated)", "\(after.numberRelated)")
    row("davon Zitat/Beleg ungültig", "\(before.quoteRelated)", "\(after.quoteRelated)")
    row("davon nur Stil (Länge, Ich-Form, zu wörtlich)", "\(before.styleOnly)", "\(after.styleOnly)")
    row("erfundene Zahlen in Aussagen (Zitat-Beleg)", "\(before.inventedQuote.count)", "\(after.inventedQuote.count)")
    row("erfundene Zahlen in Aussagen (ganzes verankertes Segment)", "\(before.inventedAnchored.count)", "\(after.inventedAnchored.count)")
    if !s.supersededNumbers.isEmpty || !s.supersededWords.isEmpty {
        row("korrigierte Werte als Endwert behalten", "\(before.supersededHits.count)", "\(after.supersededHits.count)")
    }
    row("Aussagen mit englischem Anteil ≥ 30 %", "\(before.driftBullets.count)", "\(after.driftBullets.count)")
    row("Modellaufrufe (Map / Reduce)", "–", "\(after.maps) / \(after.reduces)")
    row("Modellfehler (stiller Rückfall auf Extractive)", "–", "\(after.errors.count)")
    row("längster Prompt (Zeichen)", "–", "\(after.maxPrompt)")
    out += "\n"
    for e in after.errors { out += "- Modellfehler: `\(e)`\n" }
    for h in after.supersededHits { out += "- ⚠︎ \(h)\n" }
    out += "\n**Notiz → Vorher → Nachher**\n\n"
    for (i, note) in s.meeting.notes.enumerated() {
        out += "#### \(i + 1). „\(note.text)“ <sub>(getippt bei \(stamp(note.typedAtOffset)))</sub>\n\n"
        out += "- **Vorher** (`extractive-v1`):  \n  \(claimLines(before.summary?.bullets[i].claims ?? []).replacingOccurrences(of: "\n", with: "\n  "))\n"
        out += "- **Nachher** (`foundation-models-v1`):  \n  \(claimLines(after.summary?.bullets[i].claims ?? []).replacingOccurrences(of: "\n", with: "\n  "))\n"
        out += "\n"
    }
    if let unsure = after.summary?.unsure, !unsure.isEmpty {
        out += "**Vom Modell vorgeschlagen, aber von den Wächtern verworfen (`unsure`)**\n\n"
        for r in unsure.prefix(12) {
            out += "- „\(r.claim.text)“ ← \(r.claim.evidence.first.map { "\($0.segmentId): „\($0.quote)“" } ?? "ohne Beleg")  \n  Grund: \(r.reasons.joined(separator: "; "))\n"
        }
        if unsure.count > 12 { out += "- … und \(unsure.count - 12) weitere\n" }
        out += "\n"
    }
    return out
}

// MARK: Test

@Suite("Echter FoundationModels-Benchmark (opt-in: TELL_REAL_FM_BENCH=1)", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["TELL_REAL_FM_BENCH"] == "1"), .timeLimit(.minutes(60)))
struct RealFoundationModelsBenchTests {
    @Test("Systemmodell ist verfügbar und `FoundationModelsEnricher()` wählt es (kein stiller Rückfall)")
    func modelAvailable() {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        #expect(SystemLanguageModel.default.availability == .available, "\(SystemLanguageModel.default.availability)")
        #expect(FoundationModelsEnricher().name == "foundation-models-v1")
        #expect(HybridSynthesizer().enricher.name == "foundation-models-v1")
    }

    @Test("Fünf Meetings: Extractive (Vorher) gegen echtes SystemLanguageModel (Nachher), 0 erfundene Zahlen")
    func benchmark() async throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        var md = "## Messung\n\n"
        let sys = SystemLanguageModel.default
        md += "- Gerät: macOS \(ProcessInfo.processInfo.operatingSystemVersionString), Modell `SystemLanguageModel.default` (Verfügbarkeit: \(sys.availability))\n"
        md += "- Lauf: \(ISO8601DateFormatter().string(from: Date())), Sampling `.greedy`, frische `LanguageModelSession` je Aufruf\n"

        // Kaltstart des Modells getrennt messen, damit er die Meetings nicht verzerrt
        let warm = ModelLog()
        let warmEnricher = instrumented(warm)
        let t = ContinuousClock.now
        _ = try? await warmEnricher.enrich(note: MeetingNote(id: "w", text: "Budget", typedAtOffset: 5), evidence: [
            TranscriptSegment(id: "s001", source: .microphone,
                              attribution: SpeakerAttribution(speakerId: "owner", label: "Alex Muster", status: .ownerAssumed, evidence: "Mikrofonspur"),
                              t0: 0, t1: 5, text: "Das Budget liegt bei 500 Euro.")],
                                           meeting: BenchScenarios.productSync.meeting)
        let coldMs = ms(since: t)
        md += "- Kaltstart (erster Aufruf, Modell laden): \(f0(coldMs)) ms\n\n"

        var totalInvented = 0, totalSuperseded = 0
        var rows: [(String, Metrics, Metrics)] = []
        var detail = ""
        for sc in BenchScenarios.all {
            let t0 = ContinuousClock.now
            let base = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(sc.meeting)
            let before = measure(sc, base, latency: ms(since: t0), log: [])

            let log = ModelLog()
            let fm = instrumented(log)
            let t1 = ContinuousClock.now
            let enriched = try await HybridSynthesizer(enricher: fm).synthesize(sc.meeting)
            let latency = ms(since: t1)
            let after = measure(sc, enriched, latency: latency, log: await log.calls)
            #expect(enriched.enricher == "foundation-models-v1")
            #expect(after.inventedQuote.isEmpty && after.inventedAnchored.isEmpty, "\(sc.id): erfundene Zahlen \(after.inventedQuote + after.inventedAnchored)")
            #expect(before.inventedQuote.isEmpty && before.inventedAnchored.isEmpty, "\(sc.id) Baseline: \(before.inventedQuote)")
            #expect(after.supersededHits.isEmpty, "\(sc.id): \(after.supersededHits)")
            totalInvented += after.inventedQuote.count + after.inventedAnchored.count
            totalSuperseded += after.supersededHits.count
            rows.append((sc.title, before, after))
            detail += report(sc, before: before, after: after)
            print("BENCH \(sc.id): extractive \(f0(before.latencyMs)) ms/\(before.kept) kept | FM \(f0(after.latencyMs)) ms/\(after.kept) kept/\(after.rejected) rejected, calls \(after.modelCalls.count), errors \(after.errors.count)")
        }

        // Map-Reduce-Stress: das ganze 60-Minuten-Transkript als Belegfenster einer Notiz (der Synthesizer reicht je Notiz
        // höchstens 3 Segmente weiter, so erreicht nur dieser Aufruf die 6.000-Zeichen-Aufteilung)
        let long = BenchScenarios.longWorkshop
        let merged = TurnMerger.merge(long.meeting.segments)
        let effective = TurnMerger.effective(merged)
        let synth = HybridSynthesizer(enricher: ExtractiveEnricher())
        var stress = "### Map-Reduce-Stress: 360 Segmente als Belegfenster einer Notiz\n\n"
        stress += "| Notiz | Aufrufe Map / Reduce | längster Prompt (Zeichen) | Fehler | Latenz (ms) | Vorschläge | behalten | verworfen |\n|---|---:|---:|---:|---:|---:|---:|---:|\n"
        var stressDetail = ""
        for note in [long.meeting.notes[3], long.meeting.notes[4]] {
            let log = ModelLog()
            let fm = instrumented(log)
            let t2 = ContinuousClock.now
            let claims = try await fm.enrich(note: note, evidence: effective, meeting: long.meeting)
            let latency = ms(since: t2)
            let calls = await log.calls
            var kept: [EvidencedClaim] = [], rejected: [RejectedClaim] = []
            for c in claims {
                switch synth.refine(c, note: note.text, segments: merged, notes: long.meeting.notes) {
                case .keep(let k): kept.append(k)
                case .reject(let r): rejected.append(r)
                case .redundant: break
                }
            }
            let fallbackUsed = calls.contains { $0.error != nil }
            let segs = Set(merged.map(\.id))
            for k in kept {
                for q in NumberGuard.quantities(k.text) {
                    let backed = k.evidence.contains { e in NumberGuard.quantities(e.quote).contains { $0.value == q.value } }
                    #expect(backed && k.evidence.allSatisfy { segs.contains($0.segmentId) }, "Stress: erfundene Zahl \(q.raw) in „\(k.text)“")
                }
            }
            #expect((calls.map(\.promptChars).max() ?? 0) <= fm.chunkCharacters, "Prompt über Budget")
            stress += "| „\(note.text)“ | \(calls.filter { $0.phase == .map }.count) / \(calls.filter { $0.phase == .reduce }.count) | \(calls.map(\.promptChars).max() ?? 0) | \(calls.compactMap(\.error).count) | \(f0(latency)) | \(claims.count) | \(kept.count) | \(rejected.count) |\n"
            stressDetail += "**„\(note.text)“**" + (fallbackUsed ? " (Modellfehler, Rückfall auf Extractive)" : "") + "\n\n"
            stressDetail += kept.isEmpty ? "- _(nichts behalten)_\n" : kept.map { "- ✓ \($0.text)  \n  <sub>\($0.evidence[0].segmentId) @ \(stamp($0.evidence[0].t0)) · „\($0.evidence[0].quote)“</sub>" }.joined(separator: "\n") + "\n"
            stressDetail += rejected.map { "- ✗ „\($0.claim.text)“ — \($0.reasons.joined(separator: "; "))" }.joined(separator: "\n") + "\n\n"
            for e in calls.compactMap(\.error) { stressDetail += "- Modellfehler: `\(e)`\n" }
        }

        var summary = "| Meeting | Latenz vorher → nachher (ms) | je Zeile (ms) | behalten | verworfen | NumberGuard-Fänge | erfundene Zahlen |\n|---|---:|---:|---:|---:|---:|---:|\n"
        for (title, b, a) in rows {
            summary += "| \(title) | \(f0(b.latencyMs)) → \(f0(a.latencyMs)) | \(f0(b.msPerBullet)) → \(f0(a.msPerBullet)) | \(b.kept) → \(a.kept) | \(b.rejected) → \(a.rejected) | \(b.numberRelated) → \(a.numberRelated) | \(b.inventedQuote.count + b.inventedAnchored.count) → \(a.inventedQuote.count + a.inventedAnchored.count) |\n"
        }
        let totals = rows.reduce((kb: 0, ka: 0, rb: 0, ra: 0, gb: 0, ga: 0, tb: 0.0, ta: 0.0)) {
            ($0.kb + $1.1.kept, $0.ka + $1.2.kept, $0.rb + $1.1.rejected, $0.ra + $1.2.rejected,
             $0.gb + $1.1.numberRelated, $0.ga + $1.2.numberRelated, $0.tb + $1.1.latencyMs, $0.ta + $1.2.latencyMs)
        }
        summary += "| **Summe** | \(f0(totals.tb)) → \(f0(totals.ta)) | | \(totals.kb) → \(totals.ka) | \(totals.rb) → \(totals.ra) | \(totals.gb) → \(totals.ga) | 0 → \(totalInvented) |\n"

        let body = md + "### Überblick\n\n" + summary + "\n" + detail + stress + "\n" + stressDetail
        let out = ProcessInfo.processInfo.environment["TELL_REAL_FM_BENCH_OUT"]
            ?? NSTemporaryDirectory() + "meetings-enhance-bench-raw.md"
        try body.write(toFile: out, atomically: true, encoding: .utf8)
        print("BENCH report: \(out)")
        #expect(totalInvented == 0 && totalSuperseded == 0)
    }
}
#endif
