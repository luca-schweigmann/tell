import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings

// Regressionen aus dem echten On-Device-Lauf (bench/real/meetings-enhance-bench.md): Alle Eingaben sind Antworten, die
// `SystemLanguageModel.default` tatsächlich geliefert hat (Mock-Modell, damit der Test deterministisch bleibt).

private func seg(_ id: String, _ t0: Double, _ text: String, label: String = "Sam Beispiel") -> TranscriptSegment {
    TranscriptSegment(id: id, source: .system(process: nil),
                      attribution: SpeakerAttribution(speakerId: "system-A", label: label, status: .candidate, evidence: "Test"),
                      t0: t0, t1: t0 + 9, text: text)
}

private func meeting(_ segments: [TranscriptSegment], notes: [MeetingNote] = []) -> Meeting {
    Meeting(id: "reg", title: "Regression", startedAt: Date(timeIntervalSince1970: 1_796_400_000), profile: .privat,
            consent: .memoryOnly, owner: Attendee(name: "Alex Muster"), segments: segments, notes: notes)
}

private func enrich(_ drafts: [FoundationModelsEnricher.Draft], note: String, evidence: [TranscriptSegment]) async throws -> [EvidencedClaim] {
    let e = FoundationModelsEnricher(generate: { _, _ in drafts })
    return try await e.enrich(note: MeetingNote(id: "n1", text: note, typedAtOffset: 30), evidence: evidence, meeting: meeting(evidence))
}

@Suite("Echtes Systemmodell: Bindung an den Text (D-019 E2)")
struct FoundationModelsGroundingTests {
    let team = seg("s004", 58, "Das Team-Paket kostet 29 Euro im Monat und enthält bis zu 5 Nutzer.")
    let ziel = seg("s024", 230, "Im Durchschnitt brauchen die Nutzer 14 Minuten, das Ziel wären höchstens 8 Minuten.")

    @Test("Paraphrasiertes oder gestutztes Zitat wird auf den echten Satz zurückgesetzt, falsche Segment-ID korrigiert, NumberGuard besteht")
    func quoteRepair() async throws {
        let claims = try await enrich([
            .init(text: "Team-Paket enthält bis zu 5 Nutzer", kind: .fact, segmentId: "s004", quote: "Das Team-Paket enthält bis zu 5 Nutzer."),
            .init(text: "Nutzer brauchen im Durchschnitt 14 Minuten", kind: .fact, segmentId: "s004", quote: "Im Durchschnitt brauchen die Nutzer 14 Minuten."),
        ], note: "Team-Paket und Nutzer", evidence: [team, ziel])
        #expect(claims.map { $0.evidence[0].segmentId } == ["s004", "s024"])
        #expect(claims[0].evidence[0].quote == "Das Team-Paket kostet 29 Euro im Monat und enthält bis zu 5 Nutzer.")
        // wörtlich vorhandenes Zitat bleibt knapp (der Schlusspunkt des Modells entfällt), nur die ID wird korrigiert
        #expect(claims[1].evidence[0].quote == "Im Durchschnitt brauchen die Nutzer 14 Minuten")
        #expect(claims.allSatisfy { NumberGuard.verify($0, segments: [team, ziel]).isEmpty })
    }

    @Test("Zahl des Modells ohne Beleg bleibt trotz Reparatur ein Fall für NumberGuard (85 stammt aus der Notiz, nicht aus dem Gespräch)")
    func repairDoesNotLaunderNumbers() async throws {
        let s = seg("s019", 270, "Und wie sieht es mit dem Testen aus? Wir brauchen mindestens 80 Prozent Testabdeckung.")
        let claims = try await enrich([.init(text: "Testabdeckung erreicht: 85 Prozent", kind: .fact, segmentId: "s019",
                                             quote: "Wir brauchen mindestens 80 Prozent Testabdeckung")],
                                      note: "Testabdeckung Ziel 85 %", evidence: [s])
        #expect(claims.count == 1)
        let v = NumberGuard.verify(claims[0], segments: [s])
        #expect(v.contains(.numberNotInEvidence("85 Prozent")), "\(v)")
    }

    @Test("Art nur mit Anzeichen im Zitat: „Beschluss:“ ohne Beschluss wird Fakt ohne Etikett, echter Beschluss bleibt")
    func kindFidelity() async throws {
        let decided = seg("s020", 300, "Das haben wir klar beschlossen: Einladung zuerst, dann die Suche.")
        let claims = try await enrich([
            .init(text: "Beschluss: Ziel des Onboardings sollte 8 Minuten sein.", kind: .decision, segmentId: "s024", quote: "das Ziel wären höchstens 8 Minuten"),
            .init(text: "Beschluss: Einladung zuerst, dann Suche", kind: .decision, segmentId: "s020", quote: "Das haben wir klar beschlossen"),
        ], note: "Onboarding-Dauer Ziel Einladung Suche", evidence: [ziel, decided])
        #expect(claims.map(\.kind) == [.fact, .decision])
        #expect(claims.map(\.text) == ["Ziel des Onboardings sollte 8 Minuten sein.", "Beschluss: Einladung zuerst, dann Suche"])
    }

    @Test("Das Modell setzt „Beschluss:“ auch vor Fakten (kind fact): Etikett entfällt; Zwei-Wort-Aussagen ohne Zahl fallen weg, mit Zahl bleiben")
    func labelOnFactsAndShortClaims() async throws {
        let konten = seg("s002", 10, "Wir haben aktuell 1.850 aktive Konten, und 31 Prozent davon melden sich nie wieder an.")
        let drafts: [FoundationModelsEnricher.Draft] = [
            .init(text: "Beschluss: 1.850 aktive Konten sind vorhanden.", kind: .fact, segmentId: "s002", quote: "Wir haben aktuell 1.850 aktive Konten"),
            .init(text: "Konten gewachsen.", kind: .fact, segmentId: "s002", quote: "Wir haben aktuell 1.850 aktive Konten"),
            .init(text: "1.850 Konten", kind: .fact, segmentId: "s002", quote: "Wir haben aktuell 1.850 aktive Konten"),
        ]
        let original = try await enrich(drafts, note: "Aktive Konten", evidence: [konten])
        #expect(original == [.init(text: konten.text, kind: .fact, evidence: [.init(segment: konten, quote: konten.text)])])
        let affirmative = seg("s002", 10, "Wir haben aktuell 1.850 aktive Konten.")
        let claims = try await enrich(drafts, note: "Aktive Konten", evidence: [affirmative])
        #expect(claims.map(\.text) == ["1.850 aktive Konten sind vorhanden.", "1.850 Konten"], "\(claims.map(\.text))")
        #expect(claims.allSatisfy { $0.kind == .fact })
    }

    @Test("Langes Fenster (mehrere Abschnitte): ein Satz ohne Bezug zur Notiz („Passwortregeln“ bei „Single-Sign-on Frist“) wird nicht aufgegriffen")
    func offTopicDropped() async throws {
        let sso = seg("s161", 1600, "Beim Single-Sign-on fordern drei Großkunden eine Lösung bis zum 30. Juni.")
        let pw = seg("s357", 3500, "Die Passwortregeln sind für viele Anwender zu streng formuliert.")
        var e = FoundationModelsEnricher(generate: { _, prompt in
            prompt.contains("[s357]")
                ? [.init(text: "Die Passwortregeln werden vereinfacht.", kind: .fact, segmentId: "s357", quote: pw.text)]
                : [.init(text: "Single-Sign-on Lösung bis zum 30. Juni", kind: .fact, segmentId: "s161", quote: "eine Lösung bis zum 30. Juni")]
        })
        e.chunkCharacters = 150   // jedes Segment ein eigener Abschnitt
        let note = MeetingNote(id: "n1", text: "Single-Sign-on Frist", typedAtOffset: 30)
        let claims = try await e.enrich(note: note, evidence: [sso, pw], meeting: meeting([sso, pw]))
        #expect(claims.map(\.text) == ["Single-Sign-on Lösung bis zum 30. Juni"], "\(claims.map(\.text))")
        // im verankerten Fenster (ein Abschnitt) entscheidet der Anker, nicht das Wortlexikon: „Budget“ ~ „50 Euro“
        let budget = seg("s002", 20, "Wir haben dann 50 Euro pro Stunde beschlossen.")
        let one = try await enrich([.init(text: "Beschluss: 50 Euro pro Stunde", kind: .decision, segmentId: "s002", quote: "50 Euro pro Stunde beschlossen")],
                                   note: "Budget Yoga-Kurs", evidence: [budget])
        #expect(one.map(\.text) == ["Beschluss: 50 Euro pro Stunde"])
    }

    @Test("Unbelegtes fällt weg: erfundenes Nomen, verlorene und erfundene Verneinung, Frage als Zitat, kaum Wortüberlapp")
    func droppedDrafts() async throws {
        let landing = seg("s015", 270, "Ich kümmere mich um die Landingpage-Texte und schicke sie dir bis Freitag.", label: "Alex Muster")
        let wissen = seg("s216", 600, "Die interne Wissensdatenbank wird vom Support kaum noch gepflegt.")
        let frage = seg("s027", 430, "Now the sync format. Wie groß dürfen die TSB1 Blobs sein?")
        let tag = seg("s030", 480, "Die Raummiete ist nicht 400 Euro, sondern 350 Euro für den ganzen Tag.")
        let all = [landing, wissen, frage, tag]
        let claims = try await enrich([
            .init(text: "Alex Muster hat einen Termin für Freitag.", kind: .fact, segmentId: "s015", quote: landing.text),
            .init(text: "Internationale Wissensdatenbank wird gepflegt.", kind: .fact, segmentId: "s216", quote: wissen.text),
            .init(text: "Beschluss: Wie groß TSB1 Blobs", kind: .decision, segmentId: "s027", quote: "Wie groß dürfen die TSB1 Blobs sein?"),
            .init(text: "Verpflegung wird nicht erwähnt.", kind: .fact, segmentId: "s030", quote: tag.text),
            .init(text: "Raummiete 350 €", kind: .fact, segmentId: "s030", quote: tag.text),
        ], note: "Raummiete", evidence: all)
        #expect(claims == [.init(text: tag.text, kind: .fact, evidence: [.init(segment: tag, quote: tag.text)])])
        let claim = try #require(claims.first)
        #expect(NumberGuard.verify(claim, segments: all).isEmpty)
    }

    @Test("Falsches Zitat bleibt sichtbar: wandert hinter die guten Vorschläge, belegt keinen Platz und landet unter „unsicher“")
    func unboundGoesToUnsure() async throws {
        let s = seg("s002", 20, "Wir setzen den Starttermin auf den 12. Januar fest.")
        var e = FoundationModelsEnricher(generate: { _, _ in [
            .init(text: "Miete 999 € im Monat", kind: .fact, segmentId: "s002", quote: "Die Miete kostet 999 Euro"),
            .init(text: "Echo", kind: .fact, segmentId: "s002", quote: "Transkript-Ausschnitt (ID, Sprecher, Text):"),
            .init(text: "Starttermin 12. Januar", kind: .fact, segmentId: "s002", quote: "Wir setzen den Starttermin auf den 12. Januar fest."),
        ] })
        e.maxPerNote = 2
        let m = meeting([s], notes: [MeetingNote(id: "n1", text: "Starttermin", typedAtOffset: 25)])
        let claims = try await e.enrich(note: m.notes[0], evidence: [s], meeting: m)
        #expect(claims.first?.text == "Starttermin 12. Januar" && claims.count == 2)
        let summary = try await HybridSynthesizer(enricher: e).synthesize(m)
        #expect(summary.bullets[0].claims.map(\.text) == ["Starttermin 12. Januar"])
        #expect(summary.unsure.map(\.claim.text).contains("Miete 999 € im Monat"))
    }

    @Test("Anweisung verbietet Sprechernamen und fordert unveränderte Zitate")
    func instructionsMentionRules() {
        for phase in [FoundationModelsEnricher.Phase.map, .reduce] {
            let i = FoundationModelsEnricher.instructions(phase)
            #expect(i.contains("keine Sprecher") && i.contains("unveränderter Satz") && i.contains("ausdrücklich getroffene Beschlüsse"))
        }
    }
}

@Suite("NumberGuard: Randfälle aus dem echten Modelllauf (Ordinaldaten, „sondern“, Korrekturen)")
struct NumberGuardRealModelEdgeTests {
    private func verify(_ claim: String, quote: String, id: String = "s1") -> [NumberGuard.Violation] {
        let s = seg(id, 10, quote)
        let c = EvidencedClaim(text: claim, kind: .fact, evidence: [Evidence(segment: s, quote: quote)])
        return NumberGuard.verify(c, segments: [s])
    }

    @Test("Ordinaldatum „vom 3. bis zum 14. Februar“ reißt die 14 nicht mehr von ihrem Bezugswort; falsches Datum fällt weiter durch")
    func ordinalDates() {
        let q = "Wir haben zwei Wochen, vom 3. bis zum 14. Februar."
        #expect(verify("Sprint 14 dauert vom 3. bis zum 14. Februar.", quote: q).isEmpty)
        #expect(!verify("Sprint 14 dauert vom 3. bis zum 20. Februar.", quote: q).isEmpty)
        // ein Satzende nach einer Zahl bleibt eine Grenze
        let cs = NumberGuard.clauses("Wir haben 3. Danach folgen 5 Termine")
        #expect(cs.map(\.text) == ["Wir haben 3", " Danach folgen 5 Termine"], "\(cs.map(\.text))")
        #expect(NumberGuard.clauses("Termin am 12. Januar, 14 Uhr").map(\.text) == ["Termin am 12. Januar", " 14 Uhr"])
    }

    @Test("„nicht 400 Euro, sondern 350 Euro“: 350 gehört zur Raummiete, 400 bleibt abgewiesen")
    func sondern() {
        let q = "Die Raummiete ist nicht 400 Euro, sondern 350 Euro für den ganzen Tag."
        #expect(verify("Die Raummiete beträgt 350 Euro.", quote: q).isEmpty)
        #expect(!verify("Die Raummiete beträgt 400 Euro.", quote: q).isEmpty)
        #expect(!verify("Der Caterer kostet 350 Euro.", quote: q).isEmpty, "fremdes Bezugswort darf nicht erben")
    }

    @Test("„14 Prozent gerechnet, ach nee, es sind 19 Prozent“: 19 gehört zur Mehrwertsteuer, 14 ist korrigiert")
    func correction() {
        let q = "Bei der Mehrwertsteuer habe ich mit 14 Prozent gerechnet, ach nee, es sind natürlich 19 Prozent."
        #expect(verify("Die Mehrwertsteuer beträgt 19 Prozent.", quote: q).isEmpty)
        #expect(verify("Die Mehrwertsteuer beträgt 14 Prozent.", quote: q).contains(.superseded("14 Prozent")))
        #expect(!verify("Das Gehalt steigt um 19 Prozent.", quote: q).isEmpty)
    }
}

@Suite("NumberGuard: Korrektur im Folgesatz und Wochentage (Halluzinationsköder aus dem echten Lauf)")
struct NumberGuardCorrectionTailTests {
    private func verify(_ claim: String, quote: String, segment: String) -> [NumberGuard.Violation] {
        let s = seg("s1", 10, segment)
        let c = EvidencedClaim(text: claim, kind: .fact, evidence: [Evidence(segment: s, quote: quote)])
        return NumberGuard.verify(c, segments: [s])
    }

    @Test("Zitat endet vor der Korrektur im nächsten Satz: der alte Wert ist trotzdem überholt, der neue besteht")
    func tailCorrection() {
        let segment = "Beim Eintritt hatte ich 80 Euro im Kopf. Nein, warte, es sind 50 Euro Eintritt."
        #expect(verify("Eintritt 80 €", quote: "Beim Eintritt hatte ich 80 Euro im Kopf", segment: segment).contains(.superseded("80 €")))
        let v = verify("Eintritt 50 €", quote: "es sind 50 Euro Eintritt", segment: segment)
        #expect(v.isEmpty, "\(v)")
        // ohne Korrektur im Rest des Segments bleibt ein Zitat gültig
        #expect(verify("Eintritt 80 €", quote: "Beim Eintritt hatte ich 80 Euro im Kopf",
                       segment: "Beim Eintritt hatte ich 80 Euro im Kopf. Das passt so.").isEmpty)
    }

    @Test("Wochentag wie eine Zahl: korrigierter Tag fällt durch, genannter Tag besteht, erfundener Tag fällt durch")
    func weekdays() {
        let segment = "Der Workshop soll am Dienstag stattfinden. Warte, am Dienstag ist der Raum belegt, also am Donnerstag."
        let first = "Der Workshop soll am Dienstag stattfinden"
        #expect(verify("Workshop am Dienstag", quote: first, segment: segment).contains(.superseded("Dienstag")))
        #expect(verify("Workshop am Donnerstag", quote: "also am Donnerstag", segment: segment).isEmpty)
        #expect(verify("Workshop am Freitag", quote: first, segment: segment).contains(.numberNotInEvidence("Freitag")))
        // Komposita sind keine Wochentage, Wochentag in Zusage mit Frist bleibt gültig
        #expect(verify("Dienstagsrunde klären", quote: first, segment: segment).isEmpty)
        #expect(verify("Entwurf schicken, bis Freitag", quote: "Ich schicke dir bis Freitag den Entwurf", segment: "Ich schicke dir bis Freitag den Entwurf.").isEmpty)
    }
}
