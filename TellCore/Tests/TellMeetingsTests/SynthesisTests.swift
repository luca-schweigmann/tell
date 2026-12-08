import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings

private func seg(_ id: String, _ src: AudioSource, _ t0: Double, _ t1: Double, _ text: String, speaker: String? = nil) -> TranscriptSegment {
    let sid = speaker ?? (src == .microphone ? "owner" : "system-A")
    return TranscriptSegment(id: id, source: src,
                             attribution: SpeakerAttribution(speakerId: sid, label: sid, status: .candidate, evidence: "test"),
                             t0: t0, t1: t1, text: text)
}

@Suite("Turn-Merger und Echo")
struct MergerTests {
    let sys = AudioSource.system(process: "us.zoom.xos")

    @Test("Lautsprecher-Echo wird markiert, nicht gelöscht")
    func echoMarked() {
        let a = seg("a", sys, 10, 20, "wir haben fünfzig Euro pro Stunde beschlossen und fangen im Januar an")
        let b = seg("b", .microphone, 10.2, 19.8, "wir haben fünfzig Euro pro Stunde beschlossen und fangen im Januar an")
        let m = TurnMerger.merge([b, a])
        #expect(m.count == 2)
        #expect(m.first { $0.id == "b" }?.flags == [.suspectedEcho(of: "a")])
        #expect(TurnMerger.effective(m).map(\.id) == ["a"])
    }

    @Test("Gleichzeitiges „ja“ beider Sprecher bleibt zwei Äußerungen")
    func simultaneousYes() {
        let m = TurnMerger.merge([seg("a", sys, 5, 5.6, "Ja."), seg("b", .microphone, 5.05, 5.5, "Ja.")])
        #expect(m.allSatisfy { !$0.isSuspectedEcho })
    }

    @Test("Überlappende, aber verschiedene Aussagen sind kein Echo")
    func overlapDifferentText() {
        let m = TurnMerger.merge([seg("a", sys, 0, 10, "das Budget reicht für drei Kurse im Frühjahr"),
                                  seg("b", .microphone, 1, 9, "dann planen wir lieber zwei Kurse und einen Workshop")])
        #expect(m.allSatisfy { !$0.isSuspectedEcho })
    }

    @Test("Mikrofon vor dem Original ist kein Echo (Luca hat zuerst gesprochen)")
    func micFirstIsNotEcho() {
        let m = TurnMerger.merge([seg("a", sys, 3, 10, "wir starten mit dem neuen Kursplan im Januar"),
                                  seg("b", .microphone, 1, 8, "wir starten mit dem neuen Kursplan im Januar")])
        #expect(m.allSatisfy { !$0.isSuspectedEcho })
    }

    @Test("Merge ist idempotent")
    func idempotent() {
        let segs = SyntheticMeeting.make().segments
        #expect(TurnMerger.merge(TurnMerger.merge(segs)) == TurnMerger.merge(segs))
    }
}

@Suite("Notiz-Anker")
struct AnchorTests {
    @Test("Fenster [t−120, t+20], überlappende Fenster teilen Segmente exklusiv")
    func windowsExclusive() {
        let segs = [seg("a", .microphone, 10, 15, "Budget für den Kurs"), seg("b", .microphone, 50, 55, "Budget für den Workshop")]
        let notes = [MeetingNote(id: "n1", text: "Budget Kurs", typedAtOffset: 20), MeetingNote(id: "n2", text: "Budget Workshop", typedAtOffset: 60)]
        let a = NoteAnchoring.anchor(notes: notes, segments: segs)
        #expect(a[0].scope == .window && a[0].windowSegmentIds == ["a"])
        #expect(a[1].scope == .window && a[1].windowSegmentIds == ["b"])
        #expect(Set(a[0].windowSegmentIds).isDisjoint(with: a[1].windowSegmentIds))
    }

    @Test("Später notierte Entscheidung verweist auf früheren Turn (ganzes Meeting)")
    func globalFallback() {
        let segs = [seg("a", AudioSource.system(process: nil), 30, 40, "Die Hallenmiete bleibt bei 300 Euro"), seg("b", .microphone, 400, 410, "Wetter ist gut")]
        let a = NoteAnchoring.anchor(notes: [MeetingNote(id: "n", text: "Hallenmiete", typedAtOffset: 420)], segments: segs)
        #expect(a[0].scope == .global && a[0].segmentIds == ["a"])
    }

    @Test("Ohne Treffer bleibt die Notiz allein")
    func none() {
        let a = NoteAnchoring.anchor(notes: [MeetingNote(id: "n", text: "Quartalsziele", typedAtOffset: 5)],
                                     segments: [seg("a", .microphone, 0, 4, "Hallo zusammen")])
        #expect(a[0].scope == .none && a[0].segmentIds.isEmpty)
    }

    @Test("Echo zählt nie als Beleg")
    func echoNotEvidence() {
        let m = TurnMerger.merge(SyntheticMeeting.make().segments)
        let a = NoteAnchoring.anchor(notes: [MeetingNote(id: "n", text: "Kurs Stunde beschlossen", typedAtOffset: 34)], segments: m)
        #expect(!a[0].segmentIds.contains("s03"))
    }
}

@Suite("NumberGuard: Aussage-zu-Beleg")
struct NumberGuardTests {
    let s = seg("s", AudioSource.system(process: nil), 20, 32, SyntheticMeeting.budgetSentence, speaker: "system-A")

    func claim(_ text: String, quote: String? = nil, speaker: String? = nil) -> EvidencedClaim {
        EvidencedClaim(text: text, kind: .decision, evidence: [Evidence(segment: s, quote: quote ?? s.text)], speakerId: speaker)
    }

    @Test("Astra-Fall: „Beschluss: 15 Euro“ fällt durch, obwohl 15 im Beleg steht")
    func astraCase() {
        #expect(NumberGuard.verify(claim("Beschluss: 15 Euro pro Stunde"), segments: [s]) == [.claimBinding("15 Euro")])
        #expect(NumberGuard.verify(claim("Beschluss: 50 Euro pro Stunde"), segments: [s]).isEmpty)
        #expect(NumberGuard.verify(claim("Geplant waren ursprünglich 15 Euro pro Stunde"), segments: [s]).isEmpty)
        #expect(NumberGuard.verify(claim("Ursprünglicher Plan: 50 Euro"), segments: [s]) == [.claimBinding("50 Euro")])
    }

    @Test("Zahl fehlt, Einheit falsch")
    func missingAndUnit() {
        #expect(NumberGuard.verify(claim("Beschlossen: 60 Euro pro Stunde"), segments: [s]) == [.numberNotInEvidence("60 Euro")])
        #expect(NumberGuard.verify(claim("Beschlossen: 50 % mehr"), segments: [s]) == [.unitMismatch("50 %")])
    }

    @Test("Verneinung muss passen")
    func negation() {
        let n = seg("n", .microphone, 0, 5, "Die Miete steigt nicht auf 400 Euro.")
        let c = EvidencedClaim(text: "Miete steigt auf 400 Euro", kind: .fact, evidence: [Evidence(segment: n, quote: n.text)])
        #expect(NumberGuard.verify(c, segments: [n]) == [.negationMismatch("400 Euro")])
        let ok = EvidencedClaim(text: "Miete steigt nicht auf 400 Euro", kind: .fact, evidence: [Evidence(segment: n, quote: n.text)])
        #expect(NumberGuard.verify(ok, segments: [n]).isEmpty)
    }

    @Test("Selbstkorrektur im Beleg: „15 Euro, nein, 50 Euro“")
    func correction() {
        let k = seg("k", .microphone, 0, 5, "Der Preis ist 15 Euro, nein, Preis 50 Euro.")
        func c(_ t: String) -> EvidencedClaim { EvidencedClaim(text: t, kind: .fact, evidence: [Evidence(segment: k, quote: k.text)]) }
        #expect(NumberGuard.verify(c("Preis: 15 Euro"), segments: [k]) == [.superseded("15 Euro")])
        #expect(NumberGuard.verify(c("Preis: 50 Euro"), segments: [k]).isEmpty)
    }

    @Test("Tausenderpunkt und Dezimalkomma werden normalisiert")
    func normalization() {
        let z = seg("z", .microphone, 0, 5, "Wir rechnen mit 1.500 Euro Einnahmen und 2,5 Stunden Aufwand.")
        func c(_ t: String) -> EvidencedClaim { EvidencedClaim(text: t, kind: .fact, evidence: [Evidence(segment: z, quote: z.text)]) }
        #expect(NumberGuard.verify(c("Einnahmen: 1500 Euro"), segments: [z]).isEmpty)
        #expect(NumberGuard.verify(c("Aufwand 2,5 Stunden"), segments: [z]).isEmpty)
        #expect(NumberGuard.verify(c("Aufwand 25 Stunden"), segments: [z]) == [.numberNotInEvidence("25 Stunden")])
    }

    @Test("Zitat muss wörtlich im Segment stehen, Zeit und Sprecher müssen passen")
    func evidenceIntegrity() {
        #expect(NumberGuard.verify(claim("Beschluss: 50 Euro", quote: "wir haben 50 Euro beschlossen"), segments: [s]) == [.quoteNotInSegment("s")])
        var e = Evidence(segment: s, quote: s.text); e.t0 = 100; e.t1 = 110
        #expect(NumberGuard.verify(EvidencedClaim(text: "50 Euro beschlossen", kind: .decision, evidence: [e]), segments: [s]) == [.quoteOutsideSegmentTime("s")])
        #expect(NumberGuard.verify(claim("Beschluss: 50 Euro", speaker: "owner"), segments: [s]) == [.speakerMismatch("owner")])
        #expect(NumberGuard.verify(EvidencedClaim(text: "50 Euro", kind: .fact, evidence: []), segments: [s]) == [.missingEvidence])
        #expect(NumberGuard.verify(EvidencedClaim(text: "50 Euro", kind: .fact, evidence: [Evidence(segmentId: "x", quote: "50", t0: 0, t1: 1, speakerId: "a")]), segments: [s]) == [.unknownSegment("x")])
    }

    @Test("Zahlen aus Lucas Notiz sind Nutzerquelle")
    func userNote() {
        let note = MeetingNote(id: "n", text: "Budget 15 € (meine Schätzung)", typedAtOffset: 3)
        let ok = EvidencedClaim(text: "Budget 15 €", kind: .fact, origin: .userNote(noteId: "n"), evidence: [])
        #expect(NumberGuard.verify(ok, segments: [], notes: [note]).isEmpty)
        let bad = EvidencedClaim(text: "Budget 18 €", kind: .fact, origin: .userNote(noteId: "n"), evidence: [])
        #expect(NumberGuard.verify(bad, segments: [], notes: [note]) == [.numberNotInNote("18 €")])
    }
}

/// Simuliert ein Modell, das Zahlen falsch bindet (der typische Fehler kleiner LLMs).
private struct HallucinatingEnricher: NoteEnricher {
    let name = "fake-llm"
    let endpoint: URL? = nil
    func enrich(note: MeetingNote, evidence: [TranscriptSegment], meeting: Meeting) async throws -> [EvidencedClaim] {
        guard let s = evidence.first(where: { $0.text.contains("15 Euro") }) else { return [] }
        return [EvidencedClaim(text: "Beschluss: 15 Euro pro Stunde", kind: .decision, evidence: [Evidence(segment: s, quote: s.text)]),
                EvidencedClaim(text: "Beschluss: 50 Euro pro Stunde", kind: .decision, evidence: [Evidence(segment: s, quote: s.text)])]
    }
}

private struct CloudEnricher: NoteEnricher {
    let name = "cloud"
    let endpoint: URL? = URL(string: "https://api.anthropic.com/v1/messages")
    func enrich(note: MeetingNote, evidence: [TranscriptSegment], meeting: Meeting) async throws -> [EvidencedClaim] { [] }
}

@Suite("Hybrid-Synthese")
struct SynthesizerTests {
    @Test("Lucas Stichpunkte bleiben Gerüst: Reihenfolge und Wortlaut unverändert")
    func notesFirst() async throws {
        let m = SyntheticMeeting.make()
        let s = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(m)
        #expect(s.bullets.map(\.original) == m.notes.map(\.text))
        #expect(s.bullets.map(\.noteId) == ["n1", "n2", "n3", "n4"])
        #expect(s.bullets[3].scope == .global)
        #expect(s.unsure.isEmpty)
    }

    @Test("Falsch gebundene Zahl eines Modells landet unter „unsicher“, nie in der Ausgabe")
    func hallucinationRejected() async throws {
        let s = try await HybridSynthesizer(enricher: HallucinatingEnricher()).synthesize(SyntheticMeeting.make())
        let texts = s.bullets.flatMap(\.claims).map(\.text)
        #expect(texts.contains("Beschluss: 50 Euro pro Stunde"))
        #expect(!texts.contains("Beschluss: 15 Euro pro Stunde"))
        #expect(s.unsure.map(\.claim.text) == ["Beschluss: 15 Euro pro Stunde"])
    }

    @Test("Cloud-Enricher bei POINT und Kunde: hart geblockt, auch mit erschlichener Erlaubnis", arguments: [MeetingPrivacyProfile.point, .kunde])
    func cloudBlocked(_ p: MeetingPrivacyProfile) async {
        let permit = MeetingPrivacyProfile.genai.cloudPermit(for: URL(string: "https://api.anthropic.com/v1/messages")!)
        #expect(permit != nil)
        await #expect(throws: HybridSynthesizer.Failure.networkNotPermitted(host: "api.anthropic.com", profile: p)) {
            try await HybridSynthesizer(enricher: CloudEnricher(), permit: permit).synthesize(SyntheticMeeting.make(profile: p))
        }
        await #expect(throws: HybridSynthesizer.Failure.self) {
            try await HybridSynthesizer(enricher: CloudEnricher()).synthesize(SyntheticMeeting.make(profile: p))
        }
    }

    @Test("Privat: Cloud-Enricher nur mit Klick-Erlaubnis")
    func privatWithClick() async throws {
        let url = URL(string: "https://api.anthropic.com/v1/messages")!
        await #expect(throws: HybridSynthesizer.Failure.self) {
            try await HybridSynthesizer(enricher: CloudEnricher()).synthesize(SyntheticMeeting.make(profile: .privat))
        }
        let permit = MeetingPrivacyProfile.privat.cloudPermit(for: url, userClicked: true)
        _ = try await HybridSynthesizer(enricher: CloudEnricher(), permit: permit).synthesize(SyntheticMeeting.make(profile: .privat))
    }

    @Test("To-dos nur aus Notiz oder Zusage, Lücken nur aus nicht notierten Teilen")
    func todosAndGaps() async throws {
        let s = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(SyntheticMeeting.make())
        #expect(s.todos.count == 2)
        #expect(s.todos.contains { if case .userNote("n3") = $0.origin { true } else { false } })
        // Zusage als offener Punkt, sachlich verdichtet; der Beleg bleibt Lucas wörtlicher Satz
        #expect(s.todos.contains { $0.text == "Entwurf für Flyer schicken, bis Freitag" && $0.speakerId == "owner"
            && $0.evidence.first?.quote.hasPrefix("Ich schicke dir bis Freitag") == true })
        #expect(s.gaps.count == 1 && s.gaps[0].segmentIds == ["s09"])
    }

    @Test("Jede Zahl der Ausgabe ist belegt (0 Halluzinationen)")
    func allNumbersVerified() async throws {
        let m = SyntheticMeeting.make()
        let s = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(m)
        let merged = TurnMerger.merge(m.segments)
        for c in s.bullets.flatMap(\.claims) + s.todos {
            #expect(NumberGuard.verify(c, segments: merged, notes: m.notes).isEmpty, "\(c.text)")
        }
    }

    @Test("Profil lässt sich nur verschärfen")
    func profileChange() {
        var m = SyntheticMeeting.make(profile: .point)
        #expect(!m.changeProfile(to: .privat) && m.profile == .point)
        var g = SyntheticMeeting.make(profile: .genai)
        #expect(g.changeProfile(to: .point) && g.profile == .point)
    }

    @Test("Sprechender Titel statt „New note“")
    func title() {
        let m = SyntheticMeeting.make()
        #expect(MeetingTitle.make(current: "New note", calendarTitle: m.calendarEventTitle, attendees: m.attendees, owner: m.owner, segments: m.segments) == "Yoga-Kurs Planung mit Sam")
        #expect(MeetingTitle.make(current: "", calendarTitle: nil, attendees: m.attendees, owner: m.owner, segments: []) == "Gespräch mit Sam Beispiel")
        #expect(MeetingTitle.make(current: "Jour Fixe", calendarTitle: "x", attendees: [], owner: m.owner, segments: []) == "Jour Fixe")
    }
}
