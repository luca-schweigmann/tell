import Foundation
import Testing
@testable import TellMeetings
import TellCore

/// Synthetische Testmeetings für T5 (erfundene Personen, keine echten Daten). Jedes enthält Zahlen, Beschlüsse,
/// Zusagen und mindestens einen Satz, den der lokale Verdichter nicht sicher umformen kann.
enum CondenseFixtures {
    static let owner = Attendee(name: "Alex Muster")

    static func me(_ id: String, _ t0: Double, _ t1: Double, _ text: String) -> TranscriptSegment {
        TranscriptSegment(id: id, source: .microphone,
                          attribution: SpeakerAttribution(speakerId: "owner", label: owner.name, status: .ownerAssumed, evidence: "Mikrofonspur"),
                          t0: t0, t1: t1, text: text)
    }

    static func them(_ id: String, _ t0: Double, _ t1: Double, _ text: String) -> TranscriptSegment {
        TranscriptSegment(id: id, source: .system(process: nil),
                          attribution: SpeakerAttribution(speakerId: "system-A", label: "Gegenüber", status: .unknown, evidence: "Systemaudio"),
                          t0: t0, t1: t1, text: text)
    }

    static func meeting(_ id: String, _ title: String, guest: Attendee, _ segments: [TranscriptSegment], _ notes: [MeetingNote]) -> Meeting {
        let start = Date(timeIntervalSince1970: 1_796_400_000)
        return Meeting(id: id, title: title, startedAt: start, endedAt: start.addingTimeInterval(1_800), profile: .privat,
                       consent: .memoryOnly, owner: owner, attendees: [owner, guest], segments: segments, notes: notes)
    }

    /// Website-Relaunch mit einer Kundin
    static let website = meeting("t5-website", "Website-Relaunch Abstimmung", guest: Attendee(name: "Mira Feld", email: "mira@example.com"), [
        them("w1", 12, 22, "Für die neuen Fotos haben wir ein Budget von 2.000 Euro eingeplant."),
        me("w2", 26, 30, "Okay."),
        them("w3", 40, 54, "Den Launch machen wir am 1. März, vorher war der 15. Februar geplant."),
        them("w4", 60, 72, "Wir haben dann 20 Prozent Rabatt für Bestandskunden beschlossen."),
        me("w5", 80, 88, "Ich kümmere mich bis Montag um die Texte für die Startseite."),
        them("w6", 100, 112, "Die Agentur braucht ungefähr 3 Wochen für das neue Design."),
        them("w7", 130, 140, "Ich frage morgen noch bei der Druckerei nach."),
    ], [
        MeetingNote(id: "n1", text: "Fotos Budget", typedAtOffset: 24),
        MeetingNote(id: "n2", text: "Launch Termin", typedAtOffset: 56),
        MeetingNote(id: "n3", text: "Rabatt Bestandskunden", typedAtOffset: 74),
        MeetingNote(id: "n4", text: "todo Texte Startseite", typedAtOffset: 90),
        MeetingNote(id: "n5", text: "Design Agentur", typedAtOffset: 114),
    ])

    /// Jour fixe im Trainerteam
    static let jourFixe = meeting("t5-jourfixe", "Jour fixe Trainerteam", guest: Attendee(name: "Janna Kurz"), [
        them("j1", 10, 20, "Ab Januar haben wir 4 Trainer für die Frühschicht, das reicht nicht."),
        them("j2", 30, 44, "Wir haben uns geeinigt, dass der Kurs um 18 Uhr bleibt und nicht auf 19 Uhr wandert."),
        me("j3", 50, 60, "Ich schreibe bis Freitag den neuen Schichtplan."),
        them("j4", 70, 84, "Die Hallenbelegung steigt im Februar auf 85 Prozent."),
        them("j5", 24, 29, "Ich sehe das mit der Frühschicht kritisch, wir finden keine Leute."),
    ], [
        MeetingNote(id: "n1", text: "Frühschicht Trainer", typedAtOffset: 22),
        MeetingNote(id: "n2", text: "Kurs Uhrzeit", typedAtOffset: 46),
        MeetingNote(id: "n3", text: "todo Schichtplan", typedAtOffset: 62),
        MeetingNote(id: "n4", text: "Hallenbelegung", typedAtOffset: 86),
    ])

    /// Podcast-Vorbesprechung
    static let podcast = meeting("t5-podcast", "Podcast Folge 12 Vorbesprechung", guest: Attendee(name: "Kim Ober", email: "kim@example.com"), [
        them("p1", 8, 20, "Die Folge soll höchstens 45 Minuten lang sein, das hat bei Folge 11 gut funktioniert."),
        them("p2", 30, 40, "Wir nehmen am 9. Dezember um 10 Uhr auf."),
        me("p3", 44, 52, "Ich buche bis Mittwoch das Studio für 3 Stunden."),
        them("p4", 60, 72, "Für Werbung rechnen wir mit 250 Euro pro Folge."),
    ], [
        MeetingNote(id: "n1", text: "Länge Folge", typedAtOffset: 22),
        MeetingNote(id: "n2", text: "Aufnahme im Dezember", typedAtOffset: 42),
        MeetingNote(id: "n3", text: "todo Studio buchen", typedAtOffset: 54),
        MeetingNote(id: "n4", text: "Werbung", typedAtOffset: 74),
    ])

    static var all: [Meeting] { [SyntheticMeeting.make(), website, jourFixe, podcast] }
}

@Suite("Verdichtete Notizen (T5)")
struct CondensedNotesTests {
    static func lines(_ s: MeetingSummary) -> [EvidencedClaim] {
        s.bullets.flatMap(\.claims) + s.todos.filter { $0.origin == .transcript }
    }

    @Test("Ausgabe der Testmeetings (zum Ansehen)")
    func dump() async throws {
        for m in CondenseFixtures.all {
            let s = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(m)
            print("== \(m.title)")
            for b in s.bullets {
                print("  \(b.original)")
                for c in b.claims { print("    [\(c.kind.rawValue)] \(c.text)") }
            }
            for t in s.todos { print("  todo: \(t.text)") }
            for g in s.gaps { print("  gap: \(g.line ?? "-") / \(g.keywords)") }
            for u in s.unsure { print("  weg: \(u.claim.text) (\(u.reasons.joined(separator: "; ")))") }
        }
    }

    @Test("Verdichtete Zeilen erfüllen die Stilregeln, verneinte Aussagen bleiben vollständig belegt")
    func style() async throws {
        var total = 0
        for m in CondenseFixtures.all {
            let s = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(m)
            let merged = TurnMerger.merge(m.segments)
            let lines = Self.lines(s) + s.gaps.compactMap { g in g.line.map { EvidencedClaim(text: $0, kind: .fact, evidence: [g.excerpt]) } }
            #expect(lines.count >= 3, "\(m.title): nur \(lines.count) Zeilen")
            let verbatim = Set(merged.filter { NumberGuard.hasNegation($0.text) }.map {
                EvidencedClaim(text: $0.text, kind: .fact, evidence: [.init(segment: $0, quote: $0.text)])
            })
            #expect(verbatim.isSubset(of: lines))
            for c in lines where !verbatim.contains(c) {
                total += 1
                #expect(NoteStyle.wordCount(c.text) <= 14, "\(c.text)")
                #expect(!TextTools.words(c.text).contains(where: NoteStyle.personal.contains), "Ich-Form: \(c.text)")
                if c.kind == .decision { #expect(c.text.hasPrefix("Beschluss: "), "\(c.text)") }
                for seg in merged {
                    let o = NoteStyle.overlap(c.text, with: seg.text)
                    #expect(o <= 0.6, "\(c.text) deckt sich zu \(Int(o * 100)) % mit \(seg.id)")
                }
            }
        }
        #expect(total >= 12)
    }

    @Test("Beschluss zuerst, mit Alternative: „Beschluss: 50 € je Stunde statt 15 €“")
    func decisionFirst() async throws {
        let s = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(SyntheticMeeting.make())
        #expect(s.bullets[0].claims.map(\.text).contains("Beschluss: 50 € je Stunde statt 15 €"))
        let w = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(CondenseFixtures.website)
        #expect(w.bullets.flatMap(\.claims).contains { $0.kind == .decision && $0.text.hasPrefix("Beschluss: 20 %") })
    }

    @Test("100 % der Zahlen in ergänzten Zeilen öffnen einen Beleg mit gleicher Zahl, 0 Zahlen ohne Quelle")
    func everyNumberHasEvidence() async throws {
        var numbers = 0
        for m in CondenseFixtures.all {
            let s = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(m)
            let merged = TurnMerger.merge(m.segments)
            for c in Self.lines(s) {
                let spans = NumberGuard.numberSpans(c.text)
                let links = HybridSynthesizer.numberLinks(in: c.text, evidence: c.evidence)
                numbers += spans.count
                #expect(links.count == spans.count, "\(c.text): \(links.count) von \(spans.count) Zahlen mit Beleg")
                for l in links {
                    #expect(merged.contains { $0.id == l.evidence.segmentId && $0.text.contains(l.evidence.quote) })
                    #expect((c.text as NSString).substring(with: NSRange(location: l.location, length: l.length)) == l.text)
                }
                #expect(NumberGuard.verify(c, segments: merged, notes: m.notes).isEmpty, "\(c.text)")
            }
            // Zahlen in Lucas eigener Zeile: Beleg aus dem Transkript, wenn dort derselbe Wert steht
            for b in s.bullets where !NumberGuard.numberSpans(b.original).isEmpty {
                let links = HybridSynthesizer.numberLinks(in: b.original, evidence: b.sources ?? [])
                #expect(!links.isEmpty, "\(b.original)")
            }
        }
        #expect(numbers >= 8)
    }

    @Test("Unbekanntes Ich-Verb ohne Verneinung wird ausgelassen und gezählt")
    func omittedNotCopied() async throws {
        var meeting = CondenseFixtures.jourFixe
        let unknown = "Ich sehe das mit der Frühschicht kritisch, wir finden zu wenige Leute."
        meeting.segments.append(CondenseFixtures.them("j6", 25, 28, unknown))
        let j = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(meeting)
        let all = Self.lines(j).map(\.text)
        #expect(all.contains("Ich sehe das mit der Frühschicht kritisch, wir finden keine Leute."))
        #expect(!all.contains { $0.contains("wenige") })
        #expect(j.unsure.contains { $0.claim.text == unknown })
    }

    @Test("Zusage wird offener Punkt mit Besitzer und Frist, Lucas todo bekommt sie zugeordnet")
    func openItems() async throws {
        let s = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(SyntheticMeeting.make())
        let items = OpenItem.make(s)
        let flyer = items.first { $0.noteId == "n3" }
        #expect(flyer?.text == "Flyer-Entwurf an Sam" && flyer?.ownerId == "owner" && flyer?.due == "bis Freitag" && flyer?.evidence?.segmentId == "s07")
        #expect(items.count == 1)
        let w = OpenItem.make(try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(CondenseFixtures.website))
        #expect(w.contains { $0.noteId == "n4" && $0.ownerId == "owner" && $0.due == "bis Montag" })
    }

    @Test("Lucas Zeile: Zahlen bekommen Belege aus dem verankerten Transkript")
    func noteSources() async throws {
        let s = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(SyntheticMeeting.make())
        let b = s.bullets[1]
        let links = HybridSynthesizer.numberLinks(in: b.original, evidence: b.sources ?? [])
        #expect(links.map(\.text) == ["12", "1.500 €"])
        #expect(links.allSatisfy { $0.evidence.segmentId == "s06" })
    }
}

@Suite("Follow-up-Entwurf (T8)")
struct FollowUpDraftTests {
    @Test("3 bis 6 Zeilen, Empfänger aus den Teilnehmern, Betreff, jede Zahl und jede Zusage mit Beleg")
    func draft() async throws {
        for m in CondenseFixtures.all {
            let s = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(m)
            let d = FollowUpDraft.make(meeting: m, summary: s)
            #expect((FollowUpDraft.minLines...FollowUpDraft.maxLines).contains(d.lines.count), "\(m.title): \(d.lines.count) Zeilen")
            #expect(d.subject.hasPrefix("Follow-up: ") && !d.to.contains { $0.name == m.owner.name })
            for l in d.lines {
                let spans = NumberGuard.numberSpans(l.text)
                if l.kind == .todo || !spans.isEmpty { #expect(!l.evidence.isEmpty, "\(l.text)") }
                #expect(HybridSynthesizer.numberLinks(in: l.text, evidence: l.evidence).count == spans.count, "\(l.text)")
                for e in l.evidence { #expect(m.segments.contains { $0.id == e.segmentId && $0.text.contains(e.quote) }) }
            }
            #expect(d.body.contains(d.greeting) && d.lines.allSatisfy { d.body.contains($0.text) })
        }
    }

    @Test("Yoga: Beschluss zuerst, Lucas Zusage in seinen Worten, mailto ohne Senden")
    func yoga() async throws {
        let m = SyntheticMeeting.make()
        let d = FollowUpDraft.make(meeting: m, summary: try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(m))
        #expect(d.greeting == "Hallo Sam," && d.closing.hasSuffix("Alex"))
        #expect(d.lines.first?.text == "Beschluss: 50 € je Stunde statt 15 €")
        #expect(d.lines.contains { $0.kind == .todo && $0.text.hasPrefix("Ich schicke dir bis Freitag") && $0.evidence.first?.t0 == 80 })
        let url = try #require(d.mailto)
        #expect(url.scheme == "mailto" && url.absoluteString.contains("subject=Follow-up%3A%20New%20note"))
        let w = FollowUpDraft.make(meeting: CondenseFixtures.website, summary: try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(CondenseFixtures.website))
        #expect(w.mailto?.absoluteString.hasPrefix("mailto:mira@example.com?subject=") == true)
        #expect(w.lines.contains { $0.text == "Von dir: Bei Druckerei nachfragen, morgen" })
    }
}
