import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Mitschnitt der Modellaufrufe (das echte Systemmodell läuft in Tests nie: jeder Test injiziert `Generate`)
private actor Calls {
    var list: [(phase: FoundationModelsEnricher.Phase, prompt: String)] = []
    func add(_ p: FoundationModelsEnricher.Phase, _ s: String) { list.append((p, s)) }
}

private func segmentIDs(_ prompt: String) -> [String] {
    let re = try! NSRegularExpression(pattern: #"\[(s\d+)\]"#)
    let ns = prompt as NSString
    return re.matches(in: prompt, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
}

private func say(_ id: String, _ t0: Double, _ text: String) -> TranscriptSegment {
    TranscriptSegment(id: id, source: .system(process: nil),
                      attribution: SpeakerAttribution(speakerId: "system-A", label: "Sam Beispiel", status: .candidate, evidence: "Test"),
                      t0: t0, t1: t0 + 9, text: text)
}

/// 60 Minuten: alle 10 s ein Segment (360 Stück)
private func hour() -> [TranscriptSegment] {
    (0..<360).map { i in say(String(format: "s%03d", i + 1), Double(i * 10), "Abschnitt \(i + 1): Hallenbelegung und Kursplanung für die kommende Woche, alles wie besprochen.") }
}

@Suite("FoundationModelsEnricher (D-019 E2): lokales Enhance, Map-Reduce, NumberGuard, Rückfall")
struct FoundationModelsEnricherTests {
    @Test("Je Notizzeile sieht das Modell genau ihr zeitlich verankertes Belegfenster, Belege kommen mit Zeit und Sprecher zurück")
    func perAnchoredBullet() async throws {
        let m = SyntheticMeeting.make()
        let calls = Calls()
        let e = FoundationModelsEnricher(generate: { phase, prompt in
            await calls.add(phase, prompt)
            return segmentIDs(prompt).contains("s06")
                ? [.init(text: "Starttermin 12. Januar", kind: .fact, segmentId: "s06", quote: "Starttermin ist der 12. Januar")] : []
        })
        let s = try await HybridSynthesizer(enricher: e).synthesize(m)
        #expect(s.enricher == "foundation-models-v1")
        #expect(s.bullets.map(\.original) == m.notes.map(\.text))

        let merged = TurnMerger.merge(m.segments), effective = Set(TurnMerger.effective(merged).map(\.id))
        let anchored = zip(m.notes, NoteAnchoring.anchor(notes: m.notes, segments: merged))
            .map { ($0.text, $1.segmentIds.filter(effective.contains)) }.filter { !$0.1.isEmpty }
        let list = await calls.list
        #expect(!anchored.isEmpty && list.count == anchored.count && list.allSatisfy { $0.phase == .map })
        for (call, (note, ids)) in zip(list, anchored) {
            #expect(segmentIDs(call.prompt) == ids, "Prompt darf nur das verankerte Fenster enthalten")
            #expect(call.prompt.hasPrefix("Notiz: \(note)\n"))
        }

        let s06 = try #require(m.segment("s06"))
        let claims = try await e.enrich(note: m.notes[1], evidence: [s06], meeting: m)
        #expect(claims.count == 1)
        #expect(claims[0].evidence == [Evidence(segmentId: "s06", quote: "Starttermin ist der 12. Januar", t0: 60, t1: 75, speakerId: "system-A")])
        #expect(NumberGuard.verify(claims[0], segments: m.segments).isEmpty)
    }

    @Test("60-Minuten-Transkript: Map über mehrere Abschnitte im Budget, jedes Segment genau einmal, Reduce mit exakten Segment-IDs")
    func mapReduceHour() async throws {
        let segments = hour()
        let m = Meeting(id: "hour", title: "Planung", startedAt: Date(timeIntervalSince1970: 1_796_400_000), profile: .privat,
                        consent: .memoryOnly, owner: Attendee(name: "Alex"), segments: segments,
                        notes: [MeetingNote(id: "n1", text: "Kursplanung", typedAtOffset: 3_590)])
        let calls = Calls()
        let e = FoundationModelsEnricher(generate: { phase, prompt in
            await calls.add(phase, prompt)
            // Map: je Abschnitt eine Aussage zum ersten Segment; Reduce: ersten und letzten Vorschlag behalten
            let ids = segmentIDs(prompt) + (phase == .reduce ? prompt.split(separator: "\n").compactMap { l in
                l.split(separator: "|").dropFirst().first.map { $0.trimmingCharacters(in: .whitespaces) } } : [])
            let picked = phase == .map ? Array(ids.prefix(1)) : [ids.first, ids.last].compactMap { $0 }
            return picked.map { id in
                .init(text: "Kursplanung kommende Woche", kind: .fact, segmentId: id, quote: "Hallenbelegung und Kursplanung für die kommende Woche")
            }
        })
        let claims = try await e.enrich(note: m.notes[0], evidence: segments, meeting: m)
        let list = await calls.list
        let maps = list.filter { $0.phase == .map }, reduces = list.filter { $0.phase == .reduce }
        #expect(maps.count >= 6, "\(maps.count) Abschnitte")
        #expect(list.allSatisfy { $0.prompt.count <= e.chunkCharacters }, "Prompt über Budget: \(list.map(\.prompt.count).max() ?? 0)")
        let seen = maps.flatMap { segmentIDs($0.prompt) }
        #expect(seen == segments.map(\.id), "jedes Segment genau einmal, in Reihenfolge")
        #expect(!reduces.isEmpty)
        #expect(claims.count <= e.maxPerNote)
        #expect(claims.map { $0.evidence[0].segmentId } == ["s001", segmentIDs(maps.last!.prompt).first!])
        #expect(claims.allSatisfy { NumberGuard.verify($0, segments: segments).isEmpty })

        // ganzes 60-Minuten-Meeting durch den Synthesizer: jede Zeile bleibt, jeder Prompt im Budget
        var long = m
        long.notes = stride(from: 300.0, through: 3_600, by: 600).enumerated().map { MeetingNote(id: "n\($0)", text: "Kursplanung Woche", typedAtOffset: $1) }
        let all = Calls()
        let e2 = FoundationModelsEnricher(generate: { phase, prompt in await all.add(phase, prompt); return [] })
        let s = try await HybridSynthesizer(enricher: e2).synthesize(long)
        #expect(s.bullets.count == long.notes.count)
        #expect(await all.list.allSatisfy { $0.prompt.count <= e2.chunkCharacters })
    }

    @Test("NumberGuard läuft auf jeder Modell-Aussage: 0 erfundene Zahlen in den Notizen, alles Erfundene unter „unsicher“")
    func numberGuardOnEveryClaim() async throws {
        let m = SyntheticMeeting.make()
        var e = FoundationModelsEnricher(generate: { _, prompt in
            guard segmentIDs(prompt).contains("s02") else { return [] }
            return [
                .init(text: "Beschluss: 50 Euro pro Stunde", kind: .decision, segmentId: "s02", quote: "aber wir haben dann 50 Euro pro Stunde beschlossen"),
                .init(text: "Beschluss: 80 Euro pro Stunde", kind: .decision, segmentId: "s02", quote: "aber wir haben dann 50 Euro pro Stunde beschlossen"),
                .init(text: "Miete 999 € im Monat", kind: .fact, segmentId: "s02", quote: "Die Miete kostet 999 Euro"),
                .init(text: "Budget 70 € je Stunde", kind: .fact, segmentId: "s99", quote: "70 Euro pro Stunde"),
            ]
        })
        e.maxPerNote = 4
        let s = try await HybridSynthesizer(enricher: e).synthesize(m)
        let kept = s.bullets.flatMap(\.claims)
        #expect(kept.map(\.text).contains("Beschluss: 50 Euro pro Stunde"))
        var invented: [String] = []
        for c in kept {
            let backed = Set(c.evidence.flatMap { NumberGuard.quantities($0.quote).map(\.value) })
            invented += NumberGuard.quantities(c.text).map(\.value).filter { !backed.contains($0) }
        }
        #expect(invented.isEmpty, "erfundene Zahlen: \(invented)")
        let unsure = Set(s.unsure.map(\.claim.text))
        #expect(unsure.isSuperset(of: ["Beschluss: 80 Euro pro Stunde", "Miete 999 € im Monat", "Budget 70 € je Stunde"]), "\(unsure)")
    }

    @Test("Ohne Modell oder bei Modellfehler übernimmt ExtractiveEnricher, Ergebnis wie bisher")
    func fallback() async throws {
        struct Unavailable: Error {}
        let m = SyntheticMeeting.make()
        let baseline = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(m)
        let none = FoundationModelsEnricher(generate: nil)
        #expect(none.name == "extractive-v1")
        let a = try await HybridSynthesizer(enricher: none).synthesize(m)
        let b = try await HybridSynthesizer(enricher: FoundationModelsEnricher(generate: { _, _ in throw Unavailable() })).synthesize(m)
        for s in [a, b] {
            #expect(s.bullets.map { $0.claims.map(\.text) } == baseline.bullets.map { $0.claims.map(\.text) })
            #expect(s.unsure.map(\.claim.text) == baseline.unsure.map(\.claim.text))
        }
        #expect(a.enricher == "extractive-v1")
        // Standard ohne Argument: Systemmodell, falls vorhanden; sonst derselbe Rückfall
        #expect(["foundation-models-v1", "extractive-v1"].contains(HybridSynthesizer().enricher.name))
    }

    #if canImport(FoundationModels)
    @Test("@Generable-Antwort wird zu Vorschlägen: Art, Segment-ID und Zitat bleiben exakt, unbekannte Art wird Fakt")
    func generableParsing() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let json = #"{"claims":[{"text":"Beschluss: 50 Euro pro Stunde","kind":"decision","segmentId":"s02","quote":"50 Euro pro Stunde beschlossen"},"#
            + #"{"text":"Flyer schicken","kind":"todo","segmentId":"s07","quote":"Ich schicke dir bis Freitag den Entwurf"},"#
            + #"{"text":"Halle","kind":"sonstiges","segmentId":"s08","quote":"Hallenmiete"}]}"#
        let parsed = try GeneratedClaims(GeneratedContent(json: json))
        #expect(parsed.drafts == [
            .init(text: "Beschluss: 50 Euro pro Stunde", kind: .decision, segmentId: "s02", quote: "50 Euro pro Stunde beschlossen"),
            .init(text: "Flyer schicken", kind: .todo, segmentId: "s07", quote: "Ich schicke dir bis Freitag den Entwurf"),
            .init(text: "Halle", kind: .fact, segmentId: "s08", quote: "Hallenmiete"),
        ])
    }
    #endif
}

@Suite("MeetingDatabase (D-017 · S4): Standard in tell.db, Lokal nur in tell-protected.db")
struct MeetingDatabaseTests {
    private func temp() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tm-db-\(UUID().uuidString)", isDirectory: true)
    }

    private func json(_ m: Meeting) throws -> Data {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; e.dateEncodingStrategy = .secondsSince1970
        return try e.encode(m)
    }

    @Test("Standard-Meeting: verlustfrei in tell.db (Transkript, Notizen, Zeitanker, Einwilligung, Marker), zweites Sichern ohne Outbox-Zeile")
    func standardLossless() throws {
        let dir = temp(); defer { try? FileManager.default.removeItem(at: dir) }
        var m = SyntheticMeeting.make(profile: .privat)
        m.markers = [TimelineMarker(kind: .highlight, t: 42, detail: "Budget")]
        m.notes[1].editedAtOffset = 81
        m.doneItems = ["n:n1", "t:Angebot schicken"]   // abgehakt bleibt abgehakt
        let db = MeetingDatabase(directory: dir)
        #expect(try db.save(m))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(TellDatabase.protectedFileName).path))
        let back = try #require(try db.meeting(m.id))
        #expect(try json(back) == json(m))
        let std = try TellDatabase.open(.standard, in: dir)
        let pending = try std.pendingChanges().count
        #expect(try !db.save(m), "unverändert: nichts geschrieben")
        #expect(try std.pendingChanges().count == pending)
        #expect(try std.search("Hallenmiete").map(\.id) == [m.id])
    }

    @Test("POINT und Kunde: nur tell-protected.db; Profilwechsel nach POINT entfernt die Kopie aus tell.db", arguments: [MeetingPrivacyProfile.point, .kunde])
    func lokalOnlyProtected(_ p: MeetingPrivacyProfile) throws {
        let dir = temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let db = MeetingDatabase(directory: dir)
        let lokal = SyntheticMeeting.make(profile: p)
        #expect(try !db.save(lokal), "Lokal ändert tell.db nie")
        let std = try TellDatabase.open(.standard, in: dir), prot = try TellDatabase.open(.protected, in: dir)
        #expect(try std.meeting(lokal.id) == nil && std.search("Hallenmiete").isEmpty && std.pendingChanges().isEmpty)
        #expect(try prot.meeting(lokal.id)?.profile == p.rawValue)
        #expect(throws: TellDatabase.Failure.protectedProfile(p.rawValue)) { try std.saveMeeting(MeetingDatabase.record(lokal), updated: 1) }

        var moved = SyntheticMeeting.make(profile: .privat)
        moved.id = "wird-strenger"
        #expect(try db.save(moved))
        let stricter = moved.changeProfile(to: p)
        #expect(stricter)
        #expect(try db.save(moved), "tell.db hat sich geändert (Kopie entfernt)")
        #expect(try std.meeting(moved.id) == nil && prot.meeting(moved.id) != nil)
        #expect(try db.delete(moved.id) == false && prot.meeting(moved.id) == nil)
    }
}
