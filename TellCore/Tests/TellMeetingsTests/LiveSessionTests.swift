import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings

@Suite("Notiz-Editor: Zeitanker je Zeile")
struct NoteParagraphsTests {
    final class IDs { var n = 0; func next() -> String { n += 1; return "n\(n)" } }
    typealias P = NoteParagraphs.Paragraph

    @Test("Neue Zeile bekommt den Anker beim ersten Zeichen, nicht beim Zeilenumbruch")
    func stampOnFirstCharacter() {
        let ids = IDs()
        var r = NoteParagraphs.reconcile([P(id: nil, text: "")], stamps: [:], now: 5, newID: ids.next)
        #expect(r.stamps[r.ids[0]]?.typedAt == nil)
        r = NoteParagraphs.reconcile([P(id: r.ids[0], text: "Budget")], stamps: r.stamps, now: 34, newID: ids.next)
        #expect(r.stamps[r.ids[0]]?.typedAt == 34)
        // Enter am Zeilenende: neue leere Zeile übernimmt die ID per Attribut, bekommt aber eine eigene und noch keinen Anker
        let first = r.ids[0]
        r = NoteParagraphs.reconcile([P(id: first, text: "Budget"), P(id: first, text: "")], stamps: r.stamps, now: 40, newID: ids.next)
        #expect(r.ids[0] == first && r.ids[1] != first)
        #expect(r.stamps[r.ids[1]]?.typedAt == nil)
        r = NoteParagraphs.reconcile([P(id: first, text: "Budget"), P(id: r.ids[1], text: "Start 12. Januar")], stamps: r.stamps, now: 77, newID: ids.next)
        #expect(r.stamps[r.ids[1]]?.typedAt == 77)
        #expect(r.stamps[first]?.typedAt == 34)
    }

    @Test("Spätere Korrektur verschiebt den Anker nie, setzt nur editedAt")
    func editKeepsAnchor() {
        let ids = IDs()
        var r = NoteParagraphs.reconcile([P(id: nil, text: "Hallenmiete")], stamps: [:], now: 200, newID: ids.next)
        let id = r.ids[0]
        r = NoteParagraphs.reconcile([P(id: id, text: "Hallenmiete bleibt gleich")], stamps: r.stamps, now: 600, newID: ids.next)
        #expect(r.stamps[id] == NoteParagraphs.Stamp(typedAt: 200, editedAt: 600, text: "Hallenmiete bleibt gleich"))
    }

    @Test("Enter am Zeilenanfang: der alte Wortlaut behält ID und Anker")
    func splitKeepsOriginalText() {
        let ids = IDs()
        var r = NoteParagraphs.reconcile([P(id: nil, text: "Flyer")], stamps: [:], now: 80, newID: ids.next)
        let id = r.ids[0]
        r = NoteParagraphs.reconcile([P(id: id, text: ""), P(id: id, text: "Flyer")], stamps: r.stamps, now: 90, newID: ids.next)
        #expect(r.ids[1] == id && r.ids[0] != id)
        #expect(r.stamps[id]?.typedAt == 80)
    }

    @Test("Eingefügte Zeilen bekommen alle die aktuelle Zeit, geleerte verlieren den Anker")
    func pasteAndClear() {
        let ids = IDs()
        var r = NoteParagraphs.reconcile([P(id: nil, text: "a"), P(id: nil, text: "b")], stamps: [:], now: 12, newID: ids.next)
        #expect(Set(r.ids).count == 2 && r.ids.allSatisfy { r.stamps[$0]?.typedAt == 12 })
        r = NoteParagraphs.reconcile([P(id: r.ids[0], text: "  "), P(id: r.ids[1], text: "b")], stamps: r.stamps, now: 20, newID: ids.next)
        #expect(r.stamps[r.ids[0]]?.typedAt == nil)
        let notes = NoteParagraphs.notes(ids: r.ids, stamps: r.stamps)
        #expect(notes.map(\.text) == ["b"] && notes[0].typedAtOffset == 12)
    }

    @Test("Zeitmarke: mm:ss, ab einer Stunde h:mm:ss")
    func timeLabel() {
        #expect(MeetingTime.label(0) == "00:00")
        #expect(MeetingTime.label(252.9) == "04:12")
        #expect(MeetingTime.label(3_852) == "1:04:12")
        #expect(MeetingTime.label(-3) == "00:00")
    }

    @Test("Sprecherrolle folgt der Spur")
    func roles() {
        let m = SyntheticMeeting.make()
        #expect(m.segments.first { $0.id == "s01" }?.role == .me)
        #expect(m.segments.first { $0.id == "s02" }?.role == .them)
    }
}

@Suite("Live-Transkript: RAM-Stücke an Pausen")
struct LiveChunkTests {
    static func speech(_ seconds: Double, amp: Double = 0.2) -> [Int16] {
        (0..<Int(seconds * 16_000)).map { Int16(sin(Double($0) * 0.07) * amp * 32_767) }
    }
    static func silence(_ seconds: Double) -> [Int16] { [Int16](repeating: 0, count: Int(seconds * 16_000)) }

    @Test("Schnitt in der ersten Pause nach 3 s, vorher nie")
    func cutsAtPause() {
        let c = PauseCutter()
        #expect(c.cut(Self.speech(2) + Self.silence(0.5)) == nil)
        let s = Self.speech(4) + Self.silence(0.5) + Self.speech(2)
        let cut = c.cut(s)
        #expect(cut != nil)
        #expect(Double(cut!) / 16_000 > 4 && Double(cut!) / 16_000 < 4.4)
    }

    @Test("Ohne Pause spätestens bei 9 s, davor wird gesammelt")
    func forcedCut() {
        let c = PauseCutter()
        #expect(c.cut(Self.speech(8)) == nil)
        let cut = c.cut(Self.speech(10))
        #expect(cut != nil && Double(cut!) / 16_000 <= 9 && Double(cut!) / 16_000 >= 6)
    }

    @Test("Stille wird erkannt und nicht transkribiert")
    func silenceDetected() {
        let c = PauseCutter()
        #expect(c.isSilent(Self.silence(4)))
        #expect(!c.isSilent(Self.speech(1) + Self.silence(3)))
    }

    @Test("takeChunk gibt bis zur Pause heraus, Rest bleibt mit richtiger Zeit, nie mehr als zwei Blöcke")
    func takeChunkWipes() {
        let buf = MemoryOnlyAudioBuffer(blockSeconds: 12)
        let c = PauseCutter()
        buf.append(Self.speech(4) + Self.silence(0.5), t: 100)
        buf.append(Self.speech(1), t: 104.5)
        #expect(buf.takeChunk(cut: c.cut) != nil)
        let rest = buf.bufferedSeconds
        #expect(rest > 1 && rest < 1.5)
        #expect(buf.takeChunk(cut: c.cut) == nil)   // Rest zu kurz: weiter sammeln
        let tail = buf.takeBlock(force: true)
        #expect(tail != nil && tail!.t > 104 && tail!.t < 104.4)
        #expect(buf.bufferedSeconds == 0)
        buf.append(Self.speech(30), t: 0)
        #expect(buf.bufferedSeconds <= 24)
    }

    @Test("TeeSink gibt jedes Stück an beide Senken")
    func tee() {
        let a = MemoryOnlyAudioBuffer(), b = MemoryOnlyAudioBuffer()
        let tee = TeeSink(a, b)
        tee.append(Self.speech(1), t: 3)
        #expect(a.bufferedSeconds == 1 && b.bufferedSeconds == 1)
    }
}

@Suite("Spur-Watchdog: Nullen sind kein Signal (P0 #1)")
struct TrackWatchdogTests {
    static let tone = LiveChunkTests.speech(0.1)
    static let zeros = [Int16](repeating: 0, count: 1_600)

    @Test("Nullspur mit frischen Zeitstempeln wird vor 3 s „still“, obwohl Samples ankommen")
    func zerosAreSilent() {
        let m = TrackMeter(startedAt: 0)
        var firstProblem: Double?
        var t = 0.0
        while t < 4 {
            m.record(Self.zeros, now: t)
            if firstProblem == nil, m.evaluate(now: t).isProblem { firstProblem = t }
            t += 0.25
        }
        #expect(m.frames > 0)                    // altes Kriterium „Samples > 0“ wäre durchgekommen
        #expect(!m.heardSignal)                  // neues Kriterium scheitert
        #expect(firstProblem != nil && firstProblem! < 3)
        #expect(m.evaluate(now: 4) == .silent(since: 0, digitalZeros: true))
    }

    @Test("Keine Frames: Ausfall vor 3 s; gesunde zweite Spur bleibt ok")
    func noFramesVsHealthy() {
        let dead = TrackMeter(startedAt: 0), live = TrackMeter(startedAt: 0)
        var t = 0.0, deadAt: Double?
        while t < 3.5 {
            live.record(Self.tone, now: t)
            if deadAt == nil, case .noFrames = dead.evaluate(now: t) { deadAt = t }
            #expect(live.evaluate(now: t) == .ok)
            t += 0.25
        }
        #expect(deadAt != nil && deadAt! < 3)
    }

    @Test("Eingefrorener Tap: Frames hören auf, Zustand wechselt auf Ausfall")
    func frozenTap() {
        let m = TrackMeter(startedAt: 0)
        for i in 0..<10 { m.record(Self.tone, now: Double(i) * 0.1) }
        #expect(m.evaluate(now: 1) == .ok)
        #expect(m.evaluate(now: 2.7) == .ok)    // 1,8 s ohne Frames: noch keine Meldung
        guard case .noFrames(let since) = m.evaluate(now: 2.95) else { Issue.record("kein Ausfall gemeldet"); return }
        #expect(abs(since - 0.9) < 0.001)        // < 3 s nach dem letzten Frame sichtbar
    }

    @Test("Nach Stille erst nach 0,5 s Signal wieder ok, Pause in Gesprächen bleibt ruhig still")
    func recovery() {
        let m = TrackMeter(startedAt: 0)
        var t = 0.0
        while t < 3 { m.record(Self.zeros, now: t); _ = m.evaluate(now: t); t += 0.1 }
        #expect(m.evaluate(now: 3).isProblem)
        m.record(Self.tone, now: 3.0); m.record(Self.tone, now: 3.1)
        #expect(m.evaluate(now: 3.2).isProblem)  // 0,1 s Signal reicht nicht
        for i in 2...7 { m.record(Self.tone, now: 3.0 + Double(i) * 0.1) }
        #expect(m.evaluate(now: 3.75) == .ok)
    }

    @Test("Leise unter −80 dBFS zählt wie Nullen, ist aber keine digitale Null")
    func belowMinus80() {
        let m = TrackMeter(startedAt: 0)
        let faint = [Int16](repeating: 2, count: 1_600)   // ≈ −84 dBFS
        var t = 0.0
        while t < 2.6 { m.record(faint, now: t); t += 0.1 }
        #expect(m.evaluate(now: 2.6) == .silent(since: 0, digitalZeros: false))
    }

    @Test("MeteredSink misst und reicht weiter; Verdrängung im RAM wird als Zeitraum gemeldet")
    func meteredAndEvictions() {
        let buf = MemoryOnlyAudioBuffer(blockSeconds: 1)
        let sink = MeteredSink(buf, meter: TrackMeter(startedAt: 0), clock: { 0.5 })
        sink.append(LiveChunkTests.speech(3), t: 10)
        #expect(sink.meter.heardSignal && buf.bufferedSeconds == 2)
        let e = buf.takeEvictions()
        #expect(e.count == 1 && e[0].t0 == 10 && abs(e[0].t1 - 11) < 0.001)
        #expect(buf.takeEvictions().isEmpty)
    }
}

@Suite("Journal und Agent-JSON (P0 #3, #9)")
struct ArchiveAndAgentTests {
    static func tempDir() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tm-archive-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("Journal: atomar, 0600, ohne Ende gespeichertes Meeting kommt mit Lücken-Marke und Profil zurück")
    func journalRecovery() throws {
        let dir = Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingArchive(dir: dir, keys: InMemoryJournalKey())
        var m = SyntheticMeeting.make(profile: .point)
        m.endedAt = nil
        #expect(store.save(m))
        let mode = (try FileManager.default.attributesOfItem(atPath: store.url(m.id).path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(".\(m.id).tmp").path))
        #expect((try dir.resourceValues(forKeys: [.isExcludedFromBackupKey])).isExcludedFromBackup == true)
        let r = store.recover()
        #expect(r.count == 1 && r[0].profile == .point && MeetingArchive.isRecovered(r[0]))
        #expect(r[0].endedAt == m.startedAt.addingTimeInterval(600))   // späteste Notiz bei 600 s
        #expect(store.recover().isEmpty)                                  // zweimal öffnen: nichts doppelt
        #expect(store.load().first?.notes.map(\.text) == m.notes.map(\.text))
    }

    @Test("Backup: auch ein schon vorhandener Meeting-Ordner (Agent-Freigaben legen ihn zuerst an) bleibt außen vor")
    func existingFolderStaysOutOfBackup() throws {
        let dir = Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #expect(MeetingArchive(dir: dir, keys: InMemoryJournalKey()).save(SyntheticMeeting.make(profile: .point)))
        let fresh = URL(fileURLWithPath: dir.path, isDirectory: true)
        #expect(try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @Test("Agent-JSON: POINT ohne Freigabe nur Metadaten (kein Titel, keine Notizen, keine Zitate)")
    func protectedWithheld() async throws {
        let m = SyntheticMeeting.make(profile: .point)
        let s = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(m)
        let d = MeetingAgentJSON.full(m, summary: s, includeProtected: false)
        let text = String(data: MeetingAgentJSON.data(d), encoding: .utf8) ?? ""
        #expect(d.isEmpty)
        #expect(!text.contains("Budget") && !text.contains("Euro") && !text.contains("Yoga"))
    }

    @Test("Agent-JSON: Privat bzw. freigegeben mit Hybrid-Notizen, Transkript, Belegen und Echo-Markierung")
    func fullForAgents() async throws {
        let m = SyntheticMeeting.make(profile: .privat)
        let s = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(m)
        let d = MeetingAgentJSON.full(m, summary: s, includeProtected: false)
        let bullets = d["hybrid_notes"] as? [[String: Any]] ?? []
        #expect(bullets.map { $0["original"] as? String } == m.notes.map(\.text))
        let claims = bullets.flatMap { $0["claims"] as? [[String: Any]] ?? [] }
        let quotes = claims.flatMap { $0["evidence"] as? [[String: Any]] ?? [] }.compactMap { $0["quote"] as? String }
        #expect(!quotes.isEmpty && quotes.allSatisfy { q in m.segments.contains { $0.text.contains(q) } })
        let transcript = d["transcript"] as? [[String: Any]] ?? []
        #expect(transcript.count == m.segments.count)
        #expect(transcript.first { $0["id"] as? String == "s03" }?["suspected_echo"] as? Bool == true)
        #expect(Set(transcript.compactMap { $0["speaker"] as? String }) == ["Du", "Gegenüber"])
        #expect((d["todos"] as? [Any])?.count == 2 && (d["not_noted"] as? [Any])?.isEmpty == false)
        // Auch veraltete Aufrufer können den Profilschutz nicht abschalten.
        let p = MeetingAgentJSON.full(SyntheticMeeting.make(profile: .point), summary: s, includeProtected: true)
        #expect(p.isEmpty)
        // gültiges JSON
        #expect((try? JSONSerialization.jsonObject(with: MeetingAgentJSON.data(d))) != nil)
    }
}

@Test("Abschluss bleibt bis zur Bestätigung im Meeting-Journal")
func resultNoticeSurvivesRestart() throws {
    for gap in [false, true] {
        for empty in [false, true] {
            var m = SyntheticMeeting.make(profile: .privat)
            m.markers = gap ? [TimelineMarker(kind: .gap, t: 1, detail: "Test")] : []
            if empty { m.segments = [] }
            m.resultNotice = MeetingResultNotice(meeting: m, at: Date(timeIntervalSince1970: 123.5))
            for acknowledged in [false, true] {
                m.resultNotice?.acknowledged = acknowledged
                let restored = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(m))
                let notice = try #require(restored.resultNotice)
                let expected: MeetingResultNotice.Phase = empty ? .failedRetryable : gap ? .partialRecovery : .ready
                #expect(notice.phase == expected)
                #expect(notice.acknowledged == acknowledged)
                #expect(notice.changedAtMS == 123500)
                let header = MeetingAgentJSON.header(restored, includeProtected: false)
                #expect((header["ready_at_ms"] != nil) == (expected == .ready))
            }
        }
    }
}
