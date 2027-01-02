import Foundation
import Testing
import TellCore
@testable import TellMeetings

struct MeetingTrustTests {
    typealias Fixtures = WeakHardwareMeetingsTests

    @Test(arguments: [false, true])
    func missingFromStart(delayedPoll: Bool) {
        let meter = TrackMeter(startedAt: 100)
        var markers: [TimelineMarker] = []
        func poll(_ now: Double) {
            for gap in meter.takeInterruptions(now: now) {
                HotSwapTracker.recordGap(.system, start: gap.start, end: gap.end, in: &markers)
            }
        }
        poll(101)
        #expect(markers.isEmpty)
        if !delayedPoll {
            poll(102)
            poll(103)
            #expect(markers.count == 1)
        }
        meter.record([Int16](repeating: 0, count: 1600), now: 104, t: 4)
        poll(104)
        #expect(markers.map(\.detail) == ["Systemton fehlt von 00:00 bis 00:04 (keine Audiodaten)"])
        #expect(meter.evaluate(now: 104) == .silent(since: 100, digitalZeros: true))
    }

    @Test(arguments: [MeetingPrivacyProfile.point, .kunde])
    func staleJournalCannotReopenExport(_ profile: MeetingPrivacyProfile) throws {
        let root = Fixtures.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingArchive(dir: root, keys: InMemoryJournalKey())
        let writer = MeetingJournalWriter()
        let old = Fixtures.audioMeeting("privacy01")
        try #require(writer.saveNow(old, archive: store))
        try #require(store.exportableMeeting(old.id) != nil)
        var locked = old
        locked.profile = profile
        try #require(writer.saveNow(locked, archive: store))
        writer.enqueue(old, archive: store)
        writer.flush()
        #expect(store.exportableMeeting(old.id) == nil)
        #expect(store.meeting(old.id)?.profile == profile)
    }

    @Test func noPromisesOrDecisionsFromOpenQuestions() async throws {
        let text = "Schicke ich den Entwurf bis Freitag? Ich schicke den Vertrag nicht. Vielleicht übernehme ich die Planung. Wir haben noch nichts entschieden."
        let segment = Fixtures.seg("s1", mic: false, 0, 6, text)
        var m = Fixtures.audioMeeting("decisions01", segments: [segment])
        m.notes = [.init(id: "n1", text: "Entwurf Vertrag Planung", typedAtOffset: 6)]
        let summary = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(m)
        #expect(summary.todos.isEmpty)
        #expect(summary.bullets.flatMap(\.claims).map(\.text) == ["Ich schicke den Vertrag nicht."])
        #expect(!HybridSynthesizer.isDecision("Wir haben noch nichts entschieden."))
        #expect(!HybridSynthesizer.isDecision("Machen wir das so?"))
        #expect(HybridSynthesizer.isDecision("Wir haben den Start beschlossen."))
        #expect(HybridSynthesizer.isCommitment("Ich schicke den Entwurf bis Freitag."))
    }

    private func checkOriginalFact(_ sentence: String) async throws {
        let engine = HybridSynthesizer(enricher: ExtractiveEnricher())
        for mic in [true, false] {
            let segment = Fixtures.seg("s1", mic: mic, 5, 10, sentence)
            var meeting = Fixtures.audioMeeting("fact01", segments: [segment])
            let topic = try #require(TextTools.contentWords(sentence).last)
            meeting.notes = [.init(id: "n1", text: topic, typedAtOffset: 9)]
            let summary = try await engine.synthesize(meeting)
            let claim = EvidencedClaim(text: sentence, kind: .fact, evidence: [.init(segment: segment, quote: sentence)])
            #expect(summary.bullets.flatMap(\.claims) == [claim])
            #expect(summary.overview.isEmpty)
            #expect(summary.todos.isEmpty && OpenItem.make(summary).isEmpty)
            #expect(NumberGuard.verify(claim, segments: meeting.segments).isEmpty)
            let markdown = GranolaBundleExporter.summaryMarkdown(summary, meeting: meeting)
            #expect(markdown.contains("- \(sentence) [00:05,"))
            #expect(!markdown.contains("Kein passender Beleg") && !markdown.contains("**Entscheidung:**"))
            let mail = FollowUpDraft.make(meeting: meeting, summary: summary)
            #expect(mail.lines.map(\.kind) == [.fact])
            #expect(mail.lines.map(\.text) == [sentence])

            meeting.notes = []
            let plain = try await engine.synthesize(meeting)
            #expect(plain.todos.isEmpty && OpenItem.make(plain).isEmpty)
            #expect(plain.overview == (TextTools.contentWords(sentence).count >= 3 ? [claim] : []))
            #expect(FollowUpDraft.make(meeting: meeting, summary: plain).lines.allSatisfy { $0.kind == .fact && $0.text == sentence })
        }
    }

    @Test(arguments: [
        "Wir haben entschieden, das Angebot nicht zu verlängern.",
        "Ich schicke das Angebot bis Freitag, nicht die Rechnung.",
        "Wir haben entschieden das Angebot nicht zu verlängern.",
        "Das haben wir noch nicht beschlossen.",
        "Wir haben nicht entschieden, das Angebot zu verlängern.",
        "Ich schicke das Angebot nicht.",
        "Ich schicke keine Rechnung.",
        "Wir haben kein Budget beschlossen.",
        "Ich schicke keinen Vertrag.",
        "Wir haben mit keiner Abteilung etwas vereinbart.",
        "Wir haben keines der Angebote beschlossen.",
        "Wir haben keinerlei Budget beschlossen.",
        "Wir haben keins der Angebote beschlossen.",
        "Wir haben das Budget keinesfalls beschlossen.",
        "Niemand hat das Budget beschlossen.",
        "Wir haben mit niemandem einen Vertrag über 500 Euro vereinbart.",
        "Ich schicke niemandem den Vertrag.",
        "Wir haben niemanden für das Budget festgelegt.",
        "Ich schicke niemands Vertrag weiter.",
        "Wir haben das Budget nirgends festgelegt.",
        "Wir haben nix beschlossen.",
        "Wir haben kaum etwas vereinbart.",
        "Wir haben das Budget nie beschlossen.",
        "Wir haben das Budget niemals beschlossen.",
        "Wir haben weder Montag noch Freitag vereinbart.",
        "Ich schicke das Angebot ohne Anhang.",
        "Wir haben das Budget beschlossen, die Freigabe aber vertagt.",
        "Vielleicht schicke ich die Rechnung nicht."
    ])
    func negationKeepsTheSourceWithoutAssigningAnOwner(_ sentence: String) async throws {
        try await checkOriginalFact(sentence)
    }

    @Test(arguments: [
        "Wir haben noch nicht zu diesem Punkt entschieden.",
        "Beschlossen haben wir das Budget von 500 Euro noch nicht endgültig, sondern nur besprochen.",
        "Beschlossen ist noch nichts.",
        "Entschieden haben wir uns noch nicht.",
        "Beschlossen haben wir das Budget von 500 Euro noch nicht.",
        "Wir haben nicht beschlossen, den Vertrag zu verlängern.",
        "Wir haben nicht entschieden, sondern nur diskutiert.",
        "Wir haben nichts vereinbart, sondern nur diskutiert.",
        "Wir haben nicht endgültig vereinbart, sondern nur besprochen.",
        "Wir nehmen Anbieter B, das ist aber noch nicht beschlossen.",
        "Wir nehmen Anbieter B, aber entschieden ist noch nichts.",
        "Wir haben nicht 400 Euro beschlossen, sondern nur darüber gesprochen.",
        "Wir haben nicht 400 Euro beschlossen, sondern darüber diskutiert.",
        "Wir haben nicht 400 Euro beschlossen, sondern die Zahlen besprochen.",
        "Nicht vereinbart, sondern besprochen.",
        "nicht vereinbart, sondern besprochen"
    ])
    func withdrawnDecisionsRemainFacts(_ sentence: String) async throws {
        try await checkOriginalFact(sentence)
    }

    @Test(arguments: [
        "Den Vertrag nicht zu verlängern haben wir so beschlossen.",
        "Ich schicke nicht die Rechnung, sondern das Angebot.",
        "Wir haben beschlossen den Vertrag nicht weiterzuführen.",
        "Wir haben nicht den Montag, sondern den Freitag beschlossen.",
        "Ich schicke nicht zu euch."
    ])
    func preservesNegatedObjectsAndAlternatives(_ sentence: String) async throws {
        try await checkOriginalFact(sentence)
    }

    @Test(arguments: [
        "Ich schicke dir das Angebot nicht bis Freitag, sondern bis Montag.",
        "Ich schicke dir das Angebot nicht heute, sondern morgen.",
        "Ich schicke dir das Angebot nicht morgen, sondern am Freitag.",
        "Nicht morgen, sondern am Freitag schicke ich dir das Angebot.",
        "Ich schicke dir das Angebot nicht diese Woche, sondern nächste Woche.",
        "Ich schicke dir das Angebot nicht bis Freitag, sondern erst bis Montag.",
        "Ich schicke dir das Angebot bis Freitag, es geht nicht um den Preis, sondern um die Laufzeit."
    ])
    func correctedDeadlineDoesNotAssignTypedTask(_ sentence: String) async throws {
        try await checkOriginalFact(sentence)
        var meeting = Fixtures.audioMeeting("deadline01", segments: [Fixtures.seg("s1", mic: true, 0, 5, sentence)])
        meeting.notes = [.init(id: "n1", text: "todo Angebot schicken", typedAtOffset: 3)]
        let summary = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(meeting)
        #expect(OpenItem.make(summary) == [OpenItem(text: "Angebot schicken", noteId: "n1")])
        #expect(summary.bullets.first?.claims.map(\.text) == [sentence])
    }

    @Test func isolatedDateCorrectionHasNoTaskOrOwner() async throws {
        let fragment = "Nicht morgen, sondern am Freitag"
        try await checkOriginalFact(fragment)
        let (task, due) = HybridSynthesizer.splitDue(fragment)
        #expect(task == fragment && due == nil)
    }

    @Test(arguments: [
        "Wir nehmen nicht Anbieter A, sondern Anbieter B.",
        "Wir haben nicht 400 Euro vereinbart, sondern 350 Euro.",
        "Wir haben uns nicht auf Montag geeinigt, sondern auf Dienstag.",
        "Es wurde beschlossen den Vertrag nicht weiterzuführen.",
        "Wir haben vereinbart, dass Anna das Angebot nicht schickt, sondern Tom.",
        "Der Preis passt noch nicht, wir nehmen Anbieter B.",
        "Wir haben beschlossen, dass nicht Anna den Flyer macht, sondern Tom.",
        "Wir nehmen nicht nur Anbieter A, sondern auch Anbieter B.",
        "Wir haben nicht das Budget beschlossen, sondern den Zeitplan.",
        "Wir haben nicht den Flyer vereinbart, sondern die Broschüre.",
        "Wir haben nicht Montag vereinbart, sondern Dienstag.",
        "Wir haben vereinbart, nicht 400 Euro zu zahlen, sondern 350 Euro."
    ])
    func contrastingDecisionsRemainFacts(_ sentence: String) async throws {
        try await checkOriginalFact(sentence)
    }

    @Test(arguments: [
        "Ich kümmere mich nicht darum, sondern Anna.",
        "Nicht ich schicke das Angebot, sondern Anna.",
        "Ich mache nicht die Abrechnung, sondern der Steuerberater.",
        "Ich mache nicht die Abrechnung, sondern Anna macht das.",
        "Ich schicke nicht das Angebot, sondern Anna schickt es.",
        "Ich mache nicht die Abrechnung, sondern unser Steuerberater.",
        "Ich kümmere mich nicht darum, sondern meine Kollegin.",
        "Ich mache nicht die Abrechnung, sondern Anna macht das bis Freitag.",
        "Ich mache nicht die Abrechnung, sondern die Kollegin macht das.",
        "Ich schicke das Angebot nicht an Anna, sondern an Tom schickt es das Team.",
        "Ich erstelle nicht 2 Entwürfe, sondern 3 Kollegen übernehmen das.",
        "Ich schicke dir bis Freitag nicht das Angebot, sondern Anna schickt es.",
        "Ich mache nicht die Abrechnung, sondern jemand anderes.",
        "Ich schicke das Angebot noch nicht, sondern warte ab.",
        "Ich kümmere mich nicht darum, sondern die Hausverwaltung.",
        "Ich mache das nicht, sondern meine Kollegin übernimmt das."
    ])
    func rejectedActionDoesNotBelongToSpeaker(_ sentence: String) async throws {
        try await checkOriginalFact(sentence)
    }

    @Test(arguments: [
        "Der Preis passt noch nicht, ich schicke dir bis Montag ein neues Angebot.",
        "Der Vertrag ist noch nicht unterschrieben, ich kümmere mich bis Freitag darum.",
        "Wir haben noch nicht entschieden; ich schicke das Angebot bis Montag.",
        "Ich schicke das Angebot nicht an Anna, sondern an Tom.",
        "Ich schicke dir bis Freitag nicht das Angebot, sondern den Vertrag.",
        "Ich schicke nicht 2 Entwürfe, sondern 3 Entwürfe.",
        "Ich schicke nicht den Flyer, sondern eine Broschüre.",
        "Ich schicke dir das Angebot nicht bis Freitag, sondern später.",
        "Ich schicke die Rechnung nicht mehr, sondern rufe an."
    ])
    func mixedCommitmentsRemainFacts(_ sentence: String) async throws {
        try await checkOriginalFact(sentence)
    }

    @Test(arguments: [true, false])
    func affirmativeCommitmentKeepsDeadlineAndOwner(mic: Bool) async throws {
        let sentence = "Bis Freitag schicke ich dir das Angebot."
        let seg = Fixtures.seg("s1", mic: mic, 0, 6, sentence)
        var meeting = Fixtures.audioMeeting("promise01", segments: [seg])
        for note in [nil, "Angebot", "todo Angebot schicken"] {
            meeting.notes = note.map { [.init(id: "n1", text: $0, typedAtOffset: 3)] } ?? []
            let summary = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(meeting)
            let items = OpenItem.make(summary)
            #expect(items.map(\.text) == ["Angebot schicken"])
            #expect(items.first?.ownerId == seg.attribution.speakerId && items.first?.due == "bis Freitag")
            #expect(items.first?.evidence?.quote == sentence)
            let mail = FollowUpDraft.make(meeting: meeting, summary: summary)
            #expect(mail.lines.map(\.kind) == [.todo])
            #expect(mail.lines.first?.evidence.first?.quote == sentence)
        }
    }

    @Test func truncatedModelQuoteCannotReinstateRejectedAlternative() {
        let sentence = "Wir haben nicht 400 Euro vereinbart, sondern 350 Euro."
        let segment = Fixtures.seg("s1", mic: true, 0, 5, sentence)
        let stale = FoundationModelsEnricher.Draft(text: "400 Euro vereinbart", kind: .decision,
                                                   segmentId: "s1", quote: "400 Euro vereinbart")
        let original = FoundationModelsEnricher.Draft(text: sentence, kind: .fact, segmentId: "s1", quote: sentence)
        guard case .bound(let fact) = FoundationModelsEnricher.ground(stale, note: "Kosten", evidence: [segment]) else {
            Issue.record("Der Originalsatz zur Korrektur fehlt")
            return
        }
        #expect(fact == original)
    }

    @Test(arguments: ["Ist das Angebot nicht zu teuer?", "Kostet das Angebot nicht 500 Euro?"])
    func negativeQuestionStaysInTranscript(_ question: String) async throws {
        let segment = Fixtures.seg("s1", mic: true, 0, 5, question)
        var meeting = Fixtures.audioMeeting("question01", segments: [segment])
        let draft = FoundationModelsEnricher.Draft(text: "Angebot ist zu teuer", kind: .decision,
                                                  segmentId: segment.id, quote: "das Angebot nicht")
        let model = FoundationModelsEnricher { _, _ in [draft] }
        for engine in [HybridSynthesizer(enricher: model), HybridSynthesizer(enricher: ExtractiveEnricher())] {
            for note in [nil, "Angebot", "500 €"] {
                meeting.notes = note.map { [.init(id: "n1", text: $0, typedAtOffset: 4)] } ?? []
                let summary = try await engine.synthesize(meeting)
                #expect(summary.bullets.flatMap(\.claims).isEmpty)
                #expect(summary.overview.isEmpty && summary.todos.isEmpty)
                #expect(FollowUpDraft.make(meeting: meeting, summary: summary).lines.isEmpty)
            }
        }
    }

    @Test func typedNotesKeepTheirEvidenceInTheExport() async throws {
        let rent = "Die Miete beträgt nicht 400 Euro, sondern 350 Euro."
        let invoice = "Die Rechnung über 500 Euro ist noch nicht bezahlt."
        var meeting = Fixtures.audioMeeting("notes01", segments: [
            Fixtures.seg("s1", mic: true, 5, 10, rent),
            Fixtures.seg("s2", mic: true, 30, 35, invoice),
            Fixtures.seg("s3", mic: true, 45, 50, "Nein, noch nicht.")
        ])
        meeting.notes = [.init(id: "n1", text: "Miete", typedAtOffset: 10),
                         .init(id: "n2", text: "Rechnung", typedAtOffset: 35)]
        let summary = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(meeting)
        #expect(summary.bullets.map { $0.claims.map(\.text) } == [[rent], [invoice]])
        #expect(summary.bullets.map { $0.claims.first?.evidence.first?.segmentId } == ["s1", "s2"])
        #expect(summary.overview.isEmpty)
        let markdown = GranolaBundleExporter.summaryMarkdown(summary, meeting: meeting)
        #expect(markdown.contains("### Miete\n\n- \(rent) [00:05,"))
        #expect(markdown.contains("### Rechnung\n\n- \(invoice) [00:30,"))
        #expect(!markdown.contains("Kein passender Beleg"))
        #expect(FollowUpDraft.make(meeting: meeting, summary: summary).lines.map(\.text) == [rent, invoice])
    }

    @Test func numericNoteKeepsTheWholeCorrection() async throws {
        let text = "Die Miete beträgt nicht 400 Euro, sondern 350 Euro."
        let seg = Fixtures.seg("s1", mic: false, 5, 10, text)
        var meeting = Fixtures.audioMeeting("amount01", segments: [seg])
        meeting.notes = [.init(id: "n1", text: "350 €", typedAtOffset: 9)]
        let summary = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(meeting)
        #expect(summary.bullets.first?.claims.map(\.text) == [text])
        #expect(GranolaBundleExporter.summaryMarkdown(summary, meeting: meeting).contains("- \(text) [00:05,"))
    }

    @Test func correctionAfterThreeSentencesStillReachesTheNote() async throws {
        let correction = "Das Angebot wurde noch nicht bestätigt."
        let text = "Das Angebot liegt vor. Das Angebot ist aktuell. Das Angebot ist vollständig. " + correction
        var meeting = Fixtures.audioMeeting("late01", segments: [Fixtures.seg("s1", mic: true, 2, 8, text)])
        meeting.notes = [.init(id: "n1", text: "Angebot", typedAtOffset: 7)]
        let summary = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(meeting)
        #expect(summary.bullets.flatMap(\.claims).contains { $0.kind == .fact && $0.text == correction })
    }

    @Test(arguments: [false, true])
    func rejectedModelQuoteCannotHideTheOriginal(withSecondFact: Bool) async throws {
        let text = "Ich schicke nicht den Flyer, sondern eine Broschüre."
        let segment = Fixtures.seg("s1", mic: false, 5, 10, text)
        var meeting = Fixtures.audioMeeting("quote01", segments: [segment])
        meeting.notes = [.init(id: "n1", text: "Flyer", typedAtOffset: 9)]
        let extra = "Der Flyer kostet 50 Euro."
        if withSecondFact { meeting.segments.append(Fixtures.seg("s2", mic: true, 11, 15, extra)) }
        let model = FoundationModelsEnricher { _, _ in
            var drafts = [FoundationModelsEnricher.Draft(text: "Flyer 999 €", kind: .todo, segmentId: "s1", quote: "Preis 999 Euro")]
            if withSecondFact { drafts.append(.init(text: "Flyer 50 €", kind: .fact, segmentId: "s2", quote: extra)) }
            return drafts
        }
        let summary = try await HybridSynthesizer(enricher: model).synthesize(meeting)
        let claims = summary.bullets.flatMap(\.claims)
        #expect(summary.unsure.map(\.claim.text) == ["Flyer 999 €"])
        #expect(claims.contains(.init(text: text, kind: .fact, evidence: [.init(segment: segment, quote: text)])))
        #expect(claims.count == (withSecondFact ? 2 : 1))
        #expect(summary.todos.isEmpty)
        #expect(!GranolaBundleExporter.summaryMarkdown(summary, meeting: meeting).contains("999"))
    }

    @Test func modelKeepsTheWholeCorrectionEvenWhenTheShortAmountIsRight() async throws {
        let text = "Die Miete beträgt nicht 400 Euro, sondern 350 Euro."
        let segment = Fixtures.seg("s1", mic: true, 3, 9, text)
        let draft = FoundationModelsEnricher.Draft(text: "Miete 350 €", kind: .fact, segmentId: segment.id, quote: text)
        guard case .bound(let bound) = FoundationModelsEnricher.ground(draft, note: "Miete", evidence: [segment]) else {
            Issue.record("Die belegte Korrektur fehlt")
            return
        }
        let model = FoundationModelsEnricher { _, _ in [draft] }
        let claim = model.claim(bound, evidence: [segment])
        let engine = HybridSynthesizer(enricher: model)
        guard case .keep(let result) = engine.refine(claim, note: "Miete", segments: [segment], notes: []) else {
            Issue.record("Der bestätigte Betrag fehlt")
            return
        }
        #expect(result.text == text && result.kind == .fact)
        #expect(result.evidence == [.init(segment: segment, quote: text)])
        #expect(NumberGuard.verify(result, segments: [segment]).isEmpty)
        var meeting = Fixtures.audioMeeting("rent01", segments: [segment])
        meeting.notes = [.init(id: "n1", text: "Miete", typedAtOffset: 7)]
        let summary = try await engine.synthesize(meeting)
        #expect(summary.bullets.flatMap(\.claims) == [result])
    }

    @Test func longFactKeepsBothTimesAndTheNegation() async throws {
        let text = "Wir haben uns geeinigt, dass der Kurs um 18 Uhr bleibt und nicht auf 19 Uhr wandert."
        var meeting = Fixtures.audioMeeting("times01", segments: [Fixtures.seg("s1", mic: true, 0, 8, text)])
        meeting.notes = [.init(id: "n1", text: "Kurs", typedAtOffset: 6)]
        let summary = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(meeting)
        let claim = try #require(summary.bullets.first?.claims.first)
        #expect(claim.kind == .fact && claim.text == text)
        #expect(claim.evidence.first?.quote == text)
    }

    @Test func shortRepliesDoNotFillOverviewOrMail() async throws {
        let replies = (0..<40).map { i in
            Fixtures.seg("s\(i)", mic: true, Double(i * 90), Double(i * 90 + 3), "Nein, noch nicht.")
        }
        let meeting = Fixtures.audioMeeting("noise01", segments: replies)
        let engine = HybridSynthesizer(enricher: ExtractiveEnricher())
        let summary = try await engine.synthesize(meeting)
        #expect(summary.overview.isEmpty)
        #expect(FollowUpDraft.make(meeting: meeting, summary: summary).lines.isEmpty)

        var longer = meeting
        for i in longer.segments.indices {
            longer.segments[i].text = "Der Testlauf \(i) ist noch nicht abgeschlossen."
        }
        let sampled = try await engine.synthesize(longer)
        #expect(sampled.overview.count == 12)
    }

    @Test(arguments: [
        "Die Rechnung über 500 Euro ist noch nicht bezahlt.",
        "Die Rechnung über 500 Euro ist da, aber noch nicht bezahlt.",
        "Die Miete beträgt nicht 400 Euro, sondern 350 Euro.",
        "Der Preis ist nicht verhandelbar: 500 Euro.",
        "Der Preis ist nicht 400 Euro, sondern 350, nein, 300 Euro."
    ])
    func negativeFactStaysIntact(_ sentence: String) async throws {
        let seg = Fixtures.seg("s1", mic: true, 0, 6, sentence)
        let original = FoundationModelsEnricher.Draft(text: sentence, kind: .fact, segmentId: seg.id, quote: sentence)
        if case .bound(let fact) = FoundationModelsEnricher.ground(original, note: "Kosten", evidence: [seg]) {
            #expect(fact.kind == .fact && fact.text == sentence)
        } else { Issue.record("Belegter Fakt verworfen") }
        var meeting = Fixtures.audioMeeting("facts01", segments: [seg])
        for note in [nil, "Rechnung Miete Preis"] {
            meeting.notes = note.map { [.init(id: "n1", text: $0, typedAtOffset: 4)] } ?? []
            let summary = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(meeting)
            let claims = summary.overview + summary.bullets.flatMap(\.claims)
            #expect(claims.map(\.kind) == [.fact])
            #expect(claims.map(\.text) == [sentence])
            #expect(OpenItem.make(summary).isEmpty)
            #expect(FollowUpDraft.make(meeting: meeting, summary: summary).lines.map(\.text) == [sentence])
        }
    }

    @Test func repeatedNegativeFactKeepsEverySourceOnce() async throws {
        let fact = "Die Rechnung über 500 Euro ist noch nicht bezahlt."
        let meeting = Fixtures.audioMeeting("repeat01", segments: [
            Fixtures.seg("s1", mic: true, 0, 5, fact),
            Fixtures.seg("s2", mic: true, 25, 30, fact)
        ])
        let summary = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(meeting)
        #expect(summary.overview.map(\.text) == [fact])
        #expect(summary.overview.first?.evidence.map(\.segmentId) == ["s1", "s2"])
        #expect(FollowUpDraft.make(meeting: meeting, summary: summary).lines.map(\.text) == [fact])
    }

    @Test(arguments: [
        "Die Rechnung über 500 Euro ist noch nicht bezahlt.",
        "Die Rechnung über 500 Euro ist da, aber noch nicht bezahlt."
    ], ["Rechnung über 500 Euro bezahlt", "Rechnung über 500 Euro noch nicht bezahlt"])
    func invoiceDraftMustKeepNegationEvenWithAmount(_ sentence: String, proposal: String) async throws {
        let segment = Fixtures.seg("s1", mic: true, 3, 9, sentence)
        let original = EvidencedClaim(text: sentence, kind: .fact, evidence: [.init(segment: segment, quote: sentence)])
        var meeting = Fixtures.audioMeeting("invoice01", segments: [segment])
        let note = MeetingNote(id: "n1", text: "Rechnung", typedAtOffset: 7)
        meeting.notes = [note]
        for quote in ["Die Rechnung über 500 Euro", String(sentence.dropFirst(4).dropLast()), sentence] {
            let model = FoundationModelsEnricher { _, _ in
                [.init(text: proposal, kind: .fact, segmentId: segment.id, quote: quote)]
            }
            let claims = try await model.enrich(note: note, evidence: [segment], meeting: meeting)
            #expect(claims == [original])
            let summary = try await HybridSynthesizer(enricher: model).synthesize(meeting)
            #expect(summary.bullets.flatMap(\.claims) == [original])
            #expect(FollowUpDraft.make(meeting: meeting, summary: summary).lines.map(\.text) == [sentence])
            #expect(GranolaBundleExporter.summaryMarkdown(summary, meeting: meeting).contains("- \(sentence) [00:03,"))
        }
    }

    @Test func verbatimFactsStillRequireACompleteSourceAndCorrectAttribution() {
        let text = "Der Preis ist nicht 400 Euro, sondern 350, nein, 300 Euro."
        let segment = Fixtures.seg("s1", mic: true, 3, 9, text)
        let source = Evidence(segment: segment, quote: text)
        var claim = EvidencedClaim(text: text, kind: .fact, evidence: [source])
        #expect(NumberGuard.verify(claim, segments: [segment]).isEmpty)
        var withReply = segment
        for reply in ["Nein, noch nicht.", "Nein, der Termin ist am Montag."] {
            withReply.text = text + " " + reply
            #expect(NumberGuard.verify(claim, segments: [withReply]).isEmpty)
        }
        claim.evidence[0].speakerId = "other"
        #expect(NumberGuard.verify(claim, segments: [segment]) == [.speakerMismatch("s1")])
        claim.evidence = [source]
        claim.evidence[0].t0 = 0
        #expect(NumberGuard.verify(claim, segments: [segment]) == [.quoteOutsideSegmentTime("s1")])
        claim.text = "350"
        claim.evidence = [.init(segment: segment, quote: claim.text)]
        #expect(NumberGuard.verify(claim, segments: [segment]).contains(.superseded("350")))
        claim.text = "Preis 999 Euro."
        claim.evidence = [.init(segment: segment, quote: claim.text)]
        #expect(NumberGuard.verify(claim, segments: [segment]) == [.quoteNotInSegment("s1")])
    }

    @Test func weekdayCorrectionInsideTheQuoteIsVisibleButALaterOneSupersedesIt() {
        let text = "Wir kommen nicht am Montag, nein, am Dienstag."
        let segment = Fixtures.seg("s1", mic: true, 1, 4, text)
        let claim = EvidencedClaim(text: text, kind: .fact, evidence: [.init(segment: segment, quote: text)])
        let price = Fixtures.seg("s2", mic: true, 4, 7, "Nein, es kostet 50 Euro.")
        let date = Fixtures.seg("s3", mic: true, 4, 7, "Nein, am Freitag.")
        #expect(NumberGuard.verify(claim, segments: [segment, price]).isEmpty)
        #expect(NumberGuard.verify(claim, segments: [segment, date]).contains(.superseded("Dienstag")))
    }

    @Test func correctionAcrossChunkBoundary() {
        let first = Fixtures.seg("s1", mic: true, 0, 4, "Das Budget beträgt 50 Euro.")
        let next = Fixtures.seg("s2", mic: true, 4, 8, "Nein, warte, das Budget beträgt 80 Euro.")
        let other = Fixtures.seg("s3", mic: false, 4, 8, next.text)
        let claim = EvidencedClaim(text: "Budget 50 Euro", kind: .fact, evidence: [.init(segment: first, quote: first.text)])
        #expect(NumberGuard.verify(claim, segments: [first, other]).isEmpty)
        #expect(!NumberGuard.verify(claim, segments: [first, next]).isEmpty)
        let literal = EvidencedClaim(text: first.text, kind: .fact, evidence: claim.evidence)
        #expect(NumberGuard.verify(literal, segments: [first, next]).contains(.superseded("50 Euro")))
    }

    @Test func modelCannotTurnIntentIntoOutcome() {
        let seg = Fixtures.seg("s1", mic: true, 0, 4, "Wir wollen das Ziel im Sommer erreichen.")
        let draft = FoundationModelsEnricher.Draft(text: "Ziel im Sommer erreicht", kind: .fact,
                                                  segmentId: seg.id, quote: seg.text)
        guard case .dropped = FoundationModelsEnricher.ground(draft, note: "Ziel", evidence: [seg]) else {
            Issue.record("Aus einem Ziel wurde ein Ergebnis")
            return
        }
    }

    @Test func noNotesStillHaveEvidenceAndAnEncryptedCache() async throws {
        let root = Fixtures.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingArchive(dir: root, keys: InMemoryJournalKey())
        var m = Fixtures.audioMeeting("overview01", profile: .kunde, segments: [
            Fixtures.seg("s1", mic: false, 0, 4, "Das Budget beträgt 50 Euro pro Stunde."),
            Fixtures.seg("s2", mic: false, 5, 8, "Wir haben den Start im April beschlossen."),
            Fixtures.seg("s3", mic: true, 9, 14, "Ich schicke den Entwurf bis Freitag."),
            Fixtures.seg("s4", mic: false, 15, 17, "Ist der Liefertermin schon entschieden?")
        ])
        let summary = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(m)
        #expect(summary.bullets.isEmpty)
        #expect(summary.overview.map(\.kind) == [.fact, .decision])
        #expect(summary.overview.compactMap { $0.evidence.first?.segmentId } == ["s1", "s2"])
        #expect(summary.todos.map(\.speakerId) == ["owner"])
        m.cachedSummary = summary
        try #require(store.save(m))
        var saved = try #require(store.meeting(m.id))
        #expect(saved.cachedSummary?.overview == summary.overview)
        #expect(MeetingDatabase.meeting(MeetingDatabase.record(saved))?.cachedSummary == nil)
        #expect(store.exportableMeeting(m.id) == nil)
        saved.segments[0].text = "Geändert"
        #expect(saved.cachedSummary == nil)
        try #require(store.save(saved))
        #expect(!store.cacheSummary(summary, for: m))
        #expect(store.meeting(m.id)?.segments == saved.segments)
        try store.remove(m.id)
        #expect(!store.cacheSummary(summary, for: m))
        #expect(store.isAbsent(m.id))
        m.notes.append(.init(id: "n1", text: "Termin", typedAtOffset: 12))
        #expect(m.cachedSummary == nil)
    }

    @Test func oneModelBudgetForAllNotes() async throws {
        let model = FoundationModelsEnricher(generate: { _, _ in
            try await Task.sleep(for: .seconds(60))
            return []
        })
        var meeting = SyntheticMeeting.make(profile: .point)
        meeting.notes += (0..<24).map { .init(id: "extra\($0)", text: "Budget", typedAtOffset: 25) }
        let offline = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(meeting)
        let start = ContinuousClock.now
        let summary = try await HybridSynthesizer(interactive: model, budget: .milliseconds(80)).synthesize(meeting)
        #expect(start.duration(to: .now) < .seconds(2))
        #expect(!summary.bullets.flatMap(\.claims).isEmpty)
        #expect(summary.bullets.flatMap(\.claims) == offline.bullets.flatMap(\.claims))
        #expect(summary.bullets.map(\.original) == meeting.notes.map(\.text))
        meeting.cachedSummary = summary
        #expect(meeting.cachedSummary == nil)
        meeting.cachedSummary = offline
        #expect(meeting.cachedSummary != nil)
    }

    @Test func continuousOverflowKeepsOneInterval() throws {
        let buffer = MemoryOnlyAudioBuffer(blockSeconds: 0.25)
        let samples = [Int16](repeating: 500, count: 160)
        for n in 0..<3050 { buffer.append(samples, t: Double(n) / 100) }
        let evictions = buffer.takeEvictions()
        try #require(evictions.count == 1)
        #expect(evictions[0].t0 == 0)
        #expect(abs(evictions[0].t1 - 30) < 1 / 16_000)
    }

    @Test func shortSpeechSurvivesPauseAndRecovery() async throws {
        let root = Fixtures.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let short = Fixtures.tone(0.16, amp: 6000)
        #expect(!PauseCutter().isSilent(short + Fixtures.silence(11)))
        let m = Fixtures.audioMeeting("brief01")
        try Fixtures.writeTracks(root, m, mic: short, system: nil)
        let result = try await MeetingAudioRecovery.retranscribe(m, audioRoot: root, onDevice: true) { pcm in
            #expect(pcm == short)
            return "Ja."
        }
        #expect(result.added.map(\.text) == ["Ja."])
    }

    @Test(arguments: [true, false])
    func failedTimelinePreservesWavAndOtherTrack(retry: Bool) async throws {
        let root = Fixtures.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let m = Fixtures.audioMeeting("timeline01", markers: [.init(kind: .gap, t: 0, detail: MeetingArchive.recoveredMarker)])
        let dir = MeetingAudioRecovery.directory(m, audioRoot: root)
        let sink = try ConsentAudioSink(directory: dir.appendingPathComponent("mic"), consent: m.consent)
        try FileManager.default.createDirectory(at: sink.timelineURL, withIntermediateDirectories: true)
        sink.append(Fixtures.tone(2, amp: 6000), t: 5)
        sink.checkpoint()
        #expect(sink.timelineWriteFailed)
        if retry { try FileManager.default.removeItem(at: sink.timelineURL) }
        let wav = try #require(sink.finalize())
        #expect(sink.timelineWriteFailed == !retry)
        #expect(try WavReader.read16kMono(wav.path).count == 32_000)
        try Fixtures.writeTracks(root, m, mic: nil, system: Fixtures.tone(2, amp: 6000))
        let location = MeetingAudioRecovery.locate(m, track: "mic", at: 5, audioRoot: root)
        #expect((location != nil) == retry)
        let result = try await MeetingAudioRecovery.retranscribe(m, audioRoot: root, onDevice: true) { _ in "Test" }
        #expect(result.added.contains { $0.role == .them })
        #expect(result.added.contains { $0.role == .me && $0.t0 >= 5 } == retry)
        if !retry { #expect(result.resolved.isEmpty && result.uncertainAfter == 0) }
    }

    @Test func differingNumberOrNegationIsNotEcho() {
        let original = "Wir geben den neuen Entwurf für insgesamt 50 Euro frei."
        let system = Fixtures.seg("sys", mic: false, 0, 4, original)
        for text in [original.replacingOccurrences(of: "50", with: "80"), original.replacingOccurrences(of: "frei", with: "nicht frei")] {
            let mic = Fixtures.seg("mic", mic: true, 0, 4, text)
            #expect(TurnMerger.effective(TurnMerger.merge([mic, system])).count == 2)
        }
    }

    @Test func numericAnchorAndCrossSpeakerSearch() async throws {
        var m = Fixtures.audioMeeting("numeric01", profile: .point, segments: [
            Fixtures.seg("s1", mic: true, 0, 4, "Der Entwurf ist fertig."),
            Fixtures.seg("s2", mic: false, 5, 8, "Das Budget beträgt 50 Euro."),
            Fixtures.seg("s3", mic: true, 9, 11, "Die Auslastung liegt bei 50 Prozent.")
        ])
        m.notes = [.init(id: "n1", text: "50 €", typedAtOffset: 11)]
        let result = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(m)
        #expect(result.bullets.first?.sources?.map(\.segmentId) == ["s2"])
        let query = "Budget Entwurf"
        let local = MeetingSearch.search(query, in: [m], includeProtected: true, acrossTranscript: true)
        #expect(local.hits.map(\.refId) == ["s2"])
        #expect(local.hits.first?.speaker == "Gegenüber")
        #expect(MeetingSearch.search(query, in: [m], includeProtected: false, acrossTranscript: true).hits.isEmpty)
    }

    @Test func rejectedNumbersStayOutOfExport() async throws {
        var m = Fixtures.audioMeeting("rejected01", segments: [Fixtures.seg("s1", mic: false, 1, 3, "Das Budget beträgt 50 Euro.")])
        m.notes = [.init(id: "n1", text: "Budget", typedAtOffset: 4)]
        let model = FoundationModelsEnricher { _, _ in
            [.init(text: "Budget 999 Euro", kind: .fact, segmentId: "s1", quote: "Das Budget beträgt 50 Euro.")]
        }
        let summary = try await HybridSynthesizer(enricher: model).synthesize(m)
        #expect(summary.unsure.count == 1)
        let markdown = GranolaBundleExporter.summaryMarkdown(summary, meeting: m)
        #expect(!markdown.contains("999"))
    }
}
