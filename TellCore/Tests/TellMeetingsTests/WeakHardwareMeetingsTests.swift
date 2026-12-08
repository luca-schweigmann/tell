import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings

/// D-022 Welle 1b: Journal im Hintergrund (4-h-Meeting), Schutz gegen späte Writes, Nachtranskription aus WAV.
@Suite("D-022 Weak-HW · Meetings: Hintergrund-Journal und Audio-Nachtranskription")
struct WeakHardwareMeetingsTests {
    static func tempRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("tm-wave1b-\(UUID().uuidString)", isDirectory: true)
    }

    static let owner = Attendee(name: "Luca")

    /// Synthetisches 4-Stunden-Meeting: `segments` Segmente gleichmäßig über 4 h, `notes` Notizen
    static func longMeeting(id: String = "long4h0001", profile: MeetingPrivacyProfile = .privat, segments: Int = 2_400, notes: Int = 100) -> Meeting {
        let span = 4 * 3600.0 / Double(segments)
        let segs = (0..<segments).map { i -> TranscriptSegment in
            let mic = i % 2 == 0
            return TranscriptSegment(id: String(format: "s%04d", i + 1), source: mic ? .microphone : .system(process: nil),
                                     attribution: SpeakerAttribution(speakerId: mic ? "owner" : "system-A", label: mic ? "Luca" : "Gegenüber",
                                                                     status: mic ? .ownerAssumed : .unknown, evidence: "Test"),
                                     t0: Double(i) * span, t1: Double(i) * span + span * 0.9,
                                     text: "Segment \(i + 1): wir besprechen Punkt \(i % 37) und die Zahl \(i * 3) im Detail weiter")
        }
        let ns = (0..<notes).map { MeetingNote(id: "n\($0 + 1)", text: "Notiz \($0 + 1) zu Punkt \($0 % 37)", typedAtOffset: Double($0) * 140) }
        return Meeting(id: id, title: "Vier Stunden", startedAt: Date(timeIntervalSince1970: 1_800_000_000), profile: profile,
                       consent: .memoryOnly, owner: owner, attendees: [owner], segments: segs, notes: ns)
    }

    // MARK: 4-Stunden-Stress

    @Test("4h-Meeting (2.400 Segmente, 100 Notizen): Ticks kehren sofort zurück, koalesziert, Stopp flusht vollständig")
    func fourHourStress() throws {
        let root = Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let archive = MeetingArchive(dir: root, keys: InMemoryJournalKey())
        let writer = MeetingJournalWriter()
        let full = Self.longMeeting()

        // ein synchroner Write zum Vergleich (so lange hing früher jeder Takt auf dem Main-Thread)
        let syncStart = Date()
        #expect(archive.save(full))
        let syncMs = Date().timeIntervalSince(syncStart) * 1000

        // 300 Takte, je ein Segment mehr und Notizen wachsen mit: der Aufrufer wartet nie auf Encode/Seal/fsync
        var enqueueMs = 0.0
        let written = WHCounter()
        for tick in 0..<300 {
            var m = full
            m.segments = Array(full.segments.prefix(2_100 + tick))
            m.notes = Array(full.notes.prefix(tick / 3 + 1))
            let t0 = Date()
            writer.enqueue(m, archive: archive) { if $0 == .written { written.add() } }
            enqueueMs += Date().timeIntervalSince(t0) * 1000
        }
        #expect(writer.waitIdle())
        let s = writer.stats
        #expect(s.enqueued == 300)
        #expect(s.superseded > 0, "koaleszieren: alte Stände übersprungen")
        #expect(s.written + s.superseded == 300)
        #expect(s.written < 300)
        // Mittel je Takt deutlich unter einem synchronen Write (und absolut unter 2 ms)
        #expect(enqueueMs / 300 < max(2, syncMs / 4), "enqueue \(enqueueMs / 300) ms vs sync \(syncMs) ms")

        // Stopp: endgültiger Stand synchron, nach allen Hintergrund-Writes
        var final = full
        final.endedAt = final.startedAt.addingTimeInterval(4 * 3600)
        writer.enqueue(Self.longMeeting(segments: 10), archive: archive)   // älterer, noch wartender Stand
        #expect(writer.saveNow(final, archive: archive))
        #expect(writer.waitIdle())
        let disk = try #require(archive.meeting(full.id))
        #expect(disk.segments.count == 2_400 && disk.notes.count == 100 && disk.endedAt != nil)
        #expect(disk.segments.last?.text == full.segments.last?.text)
        #expect(FileManager.default.fileExists(atPath: archive.url(full.id).path))
        let bytes = try Data(contentsOf: archive.url(full.id))
        #expect(JournalCipher.isSealed(bytes), "Journal bleibt versiegelt (nie Klartext)")
    }

    @Test("Löschen während eines laufenden Hintergrund-Writes: Meeting kommt nie zurück")
    func deleteFencesInFlightWrite() throws {
        let root = Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let archive = MeetingArchive(dir: root, keys: InMemoryJournalKey())
        let writer = MeetingJournalWriter()
        let m = Self.longMeeting()
        #expect(archive.save(m))

        let gate = DispatchSemaphore(value: 0), started = DispatchSemaphore(value: 0)
        writer.beforeWrite = { _ in started.signal(); gate.wait() }
        writer.enqueue(m, archive: archive)
        #expect(started.wait(timeout: .now() + 5) == .success, "Hintergrund-Write läuft")

        // Löschen auf einem anderen Thread: `fence` muss auf den laufenden Write warten, erst dann wird gelöscht
        let deleted = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            writer.fence(m.id)
            try? archive.remove(m.id)
            deleted.signal()
        }
        #expect(deleted.wait(timeout: .now() + 0.3) == .timedOut, "Löschen wartet auf den laufenden Write")
        gate.signal()
        #expect(deleted.wait(timeout: .now() + 5) == .success)
        writer.beforeWrite = nil

        // späte Stände (Journal-Takt nach dem Löschen) werden verworfen, auch synchron
        let late = WHBox<MeetingJournalWriter.Result>()
        writer.enqueue(m, archive: archive) { late.set($0) }
        #expect(!writer.saveNow(m, archive: archive))
        #expect(writer.waitIdle())
        #expect(late.get() == .fenced)
        #expect(archive.meeting(m.id) == nil && !FileManager.default.fileExists(atPath: archive.url(m.id).path))
        #expect(writer.isFenced(m.id))
    }

    @Test("Schützen zu POINT während Hintergrund-Writes: kein älterer Privat-Stand überschreibt das Journal")
    func protectWinsOverOlderPrivateSnapshot() throws {
        let root = Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let archive = MeetingArchive(dir: root, keys: InMemoryJournalKey())
        let writer = MeetingJournalWriter()
        let priv = Self.longMeeting(profile: .privat)

        let gate = DispatchSemaphore(value: 0), started = DispatchSemaphore(value: 0)
        writer.beforeWrite = { _ in started.signal(); gate.wait() }
        writer.enqueue(priv, archive: archive)                       // läuft gerade (privat)
        #expect(started.wait(timeout: .now() + 5) == .success)
        writer.beforeWrite = nil
        var older = priv; older.title = "älterer Privat-Stand"
        let olderResult = WHBox<MeetingJournalWriter.Result>()
        writer.enqueue(older, archive: archive) { olderResult.set($0) }   // wartet (privat)

        var protected = priv
        let changed = protected.changeProfile(to: .point)
        #expect(changed)
        let done = DispatchSemaphore(value: 0)
        let ok = WHBox<Bool>()
        DispatchQueue.global().async {
            ok.set(writer.saveNow(protected, archive: archive))
            done.signal()
        }
        #expect(done.wait(timeout: .now() + 0.3) == .timedOut, "Schützen wartet auf den laufenden Write")
        gate.signal()
        #expect(done.wait(timeout: .now() + 5) == .success)
        #expect(writer.waitIdle())
        #expect(ok.get() == true)
        // der wartende Privat-Stand wurde verworfen oder vor dem Schutz geschrieben, nie danach
        #expect(archive.meeting(priv.id)?.profile == .point)
        #expect(archive.meeting(priv.id)?.title == priv.title)
        #expect(olderResult.get() == .fenced || olderResult.get() == .written)

        // `exclusive`: Aufräumarbeit sieht nie einen Write mittendrin
        writer.enqueue(protected, archive: archive)
        let seen = writer.exclusive { archive.meeting(priv.id)?.profile }
        #expect(seen == .point)
        #expect(writer.waitIdle())
    }

    // MARK: Nachtranskription aus WAV

    static func tone(_ seconds: Double, amp: Double, hz: Double = 220) -> [Int16] {
        (0..<Int(seconds * 16_000)).map { Int16(amp * sin(2 * .pi * hz * Double($0) / 16_000)) }
    }
    static func silence(_ seconds: Double) -> [Int16] { [Int16](repeating: 0, count: Int(seconds * 16_000)) }

    /// Fake-Erkenner: erkennt die Spur an der Lautstärke (mic leiser als system), zählt Aufrufe
    static func fakeTranscriber(_ calls: WHCounter) -> MeetingAudioRecovery.Transcribe {
        { samples in
            calls.add()
            let peak = samples.map { abs(Int($0)) }.max() ?? 0
            return peak < 10_000 ? "Ich schicke dir die Zahlen bis Freitag." : "Passt, dann besprechen wir das Montag."
        }
    }

    @Test("Echte 16-kHz-WAVs in mic + system: Lücken werden mit Du/Gegenüber gefüllt, POINT, Notizen und Anker bleiben")
    func retranscribeFillsGapsFromWav() async throws {
        let root = Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let id = "wavpoint01"
        let dir = root.appendingPathComponent("point/\(id)", isDirectory: true)
        for t in ["mic", "system"] { try FileManager.default.createDirectory(at: dir.appendingPathComponent(t), withIntermediateDirectories: true) }
        // mic: 0–5 s schon live erkannt, 5,5–11 s fehlt (Erkennung gescheitert); system: 2–8 s fehlt ganz
        let mic = Self.tone(5, amp: 6_000) + Self.silence(0.5) + Self.tone(5.5, amp: 6_000) + Self.silence(1)
        let system = Self.silence(2) + Self.tone(6, amp: 16_000, hz: 330) + Self.silence(4)
        _ = try WavWriter.write(samples: mic, to: dir.appendingPathComponent("mic/rec-20261204-100000-aaaa.wav"))
        _ = try WavWriter.write(samples: system, to: dir.appendingPathComponent("system/rec-20261204-100000-bbbb.wav"))

        let consent = ConsentRecord(mode: .consentAudio, givenAt: Date(), by: .chat)
        let live = TranscriptSegment(id: "s001", source: .microphone,
                                     attribution: SpeakerAttribution(speakerId: "owner", label: "Luca", status: .ownerAssumed, evidence: "Mikrofonspur"),
                                     t0: 0, t1: 5, text: "Hallo zusammen.")
        let notes = [MeetingNote(id: "n1", text: "Zahlen bis Freitag", typedAtOffset: 6.5), MeetingNote(id: "n2", text: "Montag", typedAtOffset: 7, editedAtOffset: 9)]
        let m = Meeting(id: id, title: "Kundentermin", startedAt: Date(timeIntervalSince1970: 1_800_000_000), endedAt: Date(timeIntervalSince1970: 1_800_000_012),
                        profile: .point, consent: consent, owner: Self.owner, attendees: [Self.owner], segments: [live], notes: notes,
                        markers: [TimelineMarker(kind: .gap, t: 5.5, detail: "Text fehlt von 00:05 bis 00:11 (Erkennung fehlgeschlagen, Audio lokal gesichert)")])

        // POINT ohne Erkennung auf diesem Gerät: abgelehnt, bevor etwas gelesen wird
        let calls = WHCounter()
        await #expect(throws: MeetingAudioRecovery.Failure.notOnDevice(.point)) {
            _ = try await MeetingAudioRecovery.retranscribe(m, audioRoot: root, onDevice: false, transcribe: Self.fakeTranscriber(calls))
        }
        #expect(calls.value == 0)

        let r = try await MeetingAudioRecovery.retranscribe(m, audioRoot: root, onDevice: true, transcribe: Self.fakeTranscriber(calls))
        let out = MeetingAudioRecovery.apply(r, to: m)
        #expect(r.added.count >= 2 && r.failedChunks == 0 && !r.cancelled && r.uncertainAfter == nil)
        #expect(r.added.allSatisfy { $0.id.hasPrefix("r") }, "Delta: nur neue Segmente")
        #expect(out.profile == .point && out.consent == consent && out.title == m.title && out.startedAt == m.startedAt && out.endedAt == m.endedAt)
        #expect(out.notes == notes, "Notizen und Zeitanker unverändert")
        #expect(out.segments.first { $0.id == "s001" }?.text == "Hallo zusammen.", "Live-Segment bleibt")
        let added = out.segments.filter { $0.id.hasPrefix("r") }
        let mine = added.filter { $0.role == .me }, theirs = added.filter { $0.role == .them }
        #expect(!mine.isEmpty && !theirs.isEmpty)
        #expect(mine.allSatisfy { $0.t0 >= 5 && $0.t1 <= 12.1 && $0.text.hasPrefix("Ich schicke") && $0.attribution.speakerId == "owner" })
        #expect(theirs.allSatisfy { $0.t0 >= 1.5 && $0.t1 <= 8.6 && $0.text.hasPrefix("Passt") && $0.attribution.label == "Gegenüber" })
        #expect(mine.map { MeetingAgentJSON.speaker($0) }.allSatisfy { $0 == "Du" })
        #expect(theirs.map { MeetingAgentJSON.speaker($0) }.allSatisfy { $0 == "Gegenüber" })
        #expect(out.segments.map(\.t0) == out.segments.map(\.t0).sorted())
        #expect(out.markers.first?.detail.hasSuffix(MeetingAudioRecovery.recoveredSuffix) == true)

        // zweiter Lauf: nichts mehr offen, nichts doppelt
        let again = try await MeetingAudioRecovery.retranscribe(out, audioRoot: root, onDevice: true, transcribe: Self.fakeTranscriber(calls))
        #expect(again.added.isEmpty && again.resolved.isEmpty)

        // ganz neu aufbauen (Transkript verloren): beide Spuren, wieder POINT, Notizen bleiben
        var lost = m; lost.segments = []
        let rebuilt = MeetingAudioRecovery.apply(
            try await MeetingAudioRecovery.retranscribe(lost, audioRoot: root, onDevice: true, transcribe: Self.fakeTranscriber(calls)), to: lost)
        #expect(rebuilt.segments.contains { $0.role == .me && $0.t0 < 1 })
        #expect(rebuilt.profile == .point && rebuilt.notes == notes)

        // Audio liegt unter einem anderen Profil: wird nie gelesen
        var wrong = m; wrong.profile = .kunde
        await #expect(throws: MeetingAudioRecovery.Failure.noAudio) {
            _ = try await MeetingAudioRecovery.retranscribe(wrong, audioRoot: root, onDevice: true, transcribe: Self.fakeTranscriber(calls))
        }
    }

    @Test("Erkennung scheitert in einem Stück: gezählt, Rest wird trotzdem nachgetragen; Audio wird fensterweise gelesen")
    func retranscribeSurvivesFailingChunk() async throws {
        let root = Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let id = "wavprivat1"
        let dir = root.appendingPathComponent("privat/\(id)/mic", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // zwei Dateien einer Spur schließen lückenlos an (zweite beginnt bei 8 s)
        _ = try WavWriter.write(samples: Self.tone(4, amp: 6_000) + Self.silence(4), to: dir.appendingPathComponent("rec-a.wav"))
        _ = try WavWriter.write(samples: Self.tone(4, amp: 6_000) + Self.silence(1), to: dir.appendingPathComponent("rec-b.wav"))
        let audio = try TrackAudio(files: MeetingAudioRecovery.files(audioDirectory: root.appendingPathComponent("privat/\(id)"))["mic"] ?? [])
        #expect(audio.spans.map(\.t) == [0, 8] && audio.end == 13 && audio.hasLegacy)
        #expect(try TrackAudio.read(audio.spans[1], from: 7.5, to: 8.5).count == 8_000, "nur innerhalb des Abschnitts")

        let m = Meeting(id: id, title: "", startedAt: Date(), profile: .privat, consent: ConsentRecord(mode: .consentAudio, givenAt: Date(), by: .chat),
                        owner: Self.owner)
        let n = WHCounter()
        let r = try await MeetingAudioRecovery.retranscribe(m, audioRoot: root, onDevice: false) { _ in
            n.add()
            if n.value == 1 { throw CocoaError(.featureUnsupported) }
            return "zweiter Teil"
        }
        #expect(r.failedChunks == 1 && r.added.count >= 1)
        #expect(r.added.allSatisfy { $0.t0 >= 7.9 && $0.t1 <= 12.1 && $0.role == .me && $0.text == "zweiter Teil" })
    }

    // MARK: Welle 1b Fix-Runde (Astra/Neon)

    static func seg(_ id: String, mic: Bool, _ t0: Double, _ t1: Double, _ text: String) -> TranscriptSegment {
        TranscriptSegment(id: id, source: mic ? .microphone : .system(process: nil),
                          attribution: SpeakerAttribution(speakerId: mic ? "owner" : "system-A", label: mic ? "Luca" : "Gegenüber",
                                                          status: mic ? .ownerAssumed : .unknown, evidence: "Test"),
                          t0: t0, t1: t1, text: text)
    }

    static func audioMeeting(_ id: String, profile: MeetingPrivacyProfile = .privat, segments: [TranscriptSegment] = [],
                             markers: [TimelineMarker] = []) -> Meeting {
        Meeting(id: id, title: "T", startedAt: Date(timeIntervalSince1970: 1_800_000_000), endedAt: Date(timeIntervalSince1970: 1_800_000_060),
                profile: profile, consent: ConsentRecord(mode: .consentAudio, givenAt: Date(), by: .chat), owner: owner,
                attendees: [owner], segments: segments, markers: markers)
    }

    static func writeTracks(_ root: URL, _ m: Meeting, mic: [Int16]?, system: [Int16]?) throws {
        let dir = MeetingAudioRecovery.directory(m, audioRoot: root)
        for (t, samples) in [("mic", mic), ("system", system)] {
            guard let samples else { continue }
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(t), withIntermediateDirectories: true)
            _ = try WavWriter.write(samples: samples, to: dir.appendingPathComponent("\(t)/rec-20261204-100000-aaaa.wav"))
        }
    }

    @Test("Delta: per Sync gelöschtes Segment bleibt gelöscht, Marken einzeln gegen den Ausgangsstand (nicht über die Anzahl)")
    func deltaNeverRevivesDeletedSegment() async throws {
        let root = Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let gap = TimelineMarker(kind: .gap, t: 5.5, detail: "Text fehlt von 00:05 bis 00:11 (Erkennung fehlgeschlagen)")
        let m = Self.audioMeeting("delta00001", segments: [Self.seg("s001", mic: true, 0, 5, "Hallo."), Self.seg("s002", mic: false, 0, 1, "Hi.")],
                                  markers: [gap])
        try Self.writeTracks(root, m, mic: Self.tone(5, amp: 6_000) + Self.silence(0.5) + Self.tone(5.5, amp: 6_000) + Self.silence(1), system: nil)
        let r = try await MeetingAudioRecovery.retranscribe(m, audioRoot: root, onDevice: true, transcribe: Self.fakeTranscriber(WHCounter()))
        #expect(!r.added.isEmpty && r.resolved == [gap])
        #expect(!r.added.contains { $0.id == "s001" || $0.id == "s002" }, "nie der alte Stand")

        // während des Laufs: s002 per Sync gelöscht, eine Marke dazugekommen, eine andere Marke geändert
        var cur = m
        cur.segments.removeAll { $0.id == "s002" }
        cur.markers.insert(TimelineMarker(kind: .highlight, t: 2, detail: ""), at: 0)
        cur.markers.append(TimelineMarker(kind: .gap, t: 30, detail: "Text fehlt von 00:30 bis 00:31"))
        cur.segments.append(Self.seg("r0001", mic: false, 40, 41, "Kam per Sync mit derselben ID."))
        let out = MeetingAudioRecovery.apply(r, to: cur)
        #expect(!out.segments.contains { $0.id == "s002" }, "gelöscht bleibt gelöscht")
        #expect(out.segments.count == cur.segments.count + r.added.count)
        #expect(Set(out.segments.map(\.id)).count == out.segments.count, "IDs eindeutig")
        #expect(out.segments.contains { $0.text == "Kam per Sync mit derselben ID." })
        #expect(out.markers.count == 3)
        #expect(out.markers[1].detail == gap.detail + MeetingAudioRecovery.recoveredSuffix)
        #expect(out.markers[2].detail == "Text fehlt von 00:30 bis 00:31", "nicht geprüfte Marke bleibt offen")
        #expect(out.markers[0].kind == .highlight)
    }

    @Test("Lücken je Spur und Zeitraum: Erfolg auf system hakt die mic-Lücke nie ab, gescheiterter Rest bleibt offen und anwählbar")
    func gapResolutionIsPerTrack() async throws {
        let root = Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let micGap = TimelineMarker(kind: .gap, t: 2, detail: "Text fehlt von 00:02 bis 00:06" + MeetingAudioRecovery.gapLabel(.microphone) + " (Erkennung fehlgeschlagen)")
        let sysGap = TimelineMarker(kind: .gap, t: 2, detail: "Text fehlt von 00:02 bis 00:06" + MeetingAudioRecovery.gapLabel(.system) + " (Erkennung fehlgeschlagen)")
        let m = Self.audioMeeting("pertrack01", segments: [Self.seg("s001", mic: true, 0, 2, "Hallo.")], markers: [micGap, sysGap])
        try Self.writeTracks(root, m, mic: Self.tone(6, amp: 6_000) + Self.silence(1),
                             system: Self.silence(2) + Self.tone(4, amp: 16_000, hz: 330) + Self.silence(1))
        let summary = MeetingAudioRecovery.summary(m, audioRoot: root)
        #expect(summary.hasAudio && abs(summary.end - 7) < 0.01)
        #expect(MeetingAudioRecovery.canRecover(m, audio: summary))

        // Mikrofon-Erkennung scheitert, Systemton klappt
        let first = try await MeetingAudioRecovery.retranscribe(m, audioRoot: root, onDevice: true) { pcm in
            guard (pcm.map { abs(Int($0)) }.max() ?? 0) >= 10_000 else { throw CocoaError(.featureUnsupported) }
            return "Passt."
        }
        #expect(first.failedChunks >= 1)
        #expect(first.resolved == [sysGap], "nur die Systemton-Lücke ist geprüft")
        let partly = MeetingAudioRecovery.apply(first, to: m)
        #expect(partly.markers[0].detail == micGap.detail && partly.markers[1].detail.hasSuffix(MeetingAudioRecovery.recoveredSuffix))
        #expect(MeetingAudioRecovery.canRecover(partly, audio: summary), "Rest bleibt anwählbar")

        // zweiter Lauf mit funktionierender Erkennung: jetzt auch das Mikrofon
        let second = try await MeetingAudioRecovery.retranscribe(partly, audioRoot: root, onDevice: true, transcribe: Self.fakeTranscriber(WHCounter()))
        let done = MeetingAudioRecovery.apply(second, to: partly)
        #expect(second.resolved.map(\.detail) == [micGap.detail])
        #expect(done.segments.contains { $0.role == .me && $0.t0 >= 2 })
        #expect(!MeetingAudioRecovery.canRecover(done, audio: summary))
    }

    @Test("Zeitachse neben der WAV: nach einem Geräteausfall landet Text exakt; Altdaten ohne Zeitachse tragen danach nichts ein")
    func timelineSidecarAfterOutage() async throws {
        let root = Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let outage = TimelineMarker(kind: .gap, t: 3, detail: "Mikrofon fehlt von 00:03 bis 00:20 (Gerätewechsel)")
        let m = Self.audioMeeting("outage0001", markers: [outage, TimelineMarker(kind: .routeChange, t: 20, detail: "Mikrofon: AirPods → MacBook")])
        let dir = MeetingAudioRecovery.directory(m, audioRoot: root).appendingPathComponent("mic", isDirectory: true)
        let sink = try ConsentAudioSink(directory: dir, consent: m.consent)
        let block = Self.tone(0.5, amp: 6_000)
        for i in 0..<6 { sink.append(block, t: Double(i) * 0.5) }          // 0 bis 3 s
        for i in 0..<6 { sink.append(block, t: 20 + Double(i) * 0.5) }     // Gerät weg, ab 20 s wieder da
        let wav = try #require(sink.finalize())
        let timeline = try #require(AudioTimeline.read(for: wav))
        #expect(timeline.sections == [.init(sample: 0, t: 0), .init(sample: 48_000, t: 20)])
        #expect(abs(MeetingAudioRecovery.summary(m, audioRoot: root).end - 23) < 0.01)

        let r = try await MeetingAudioRecovery.retranscribe(m, audioRoot: root, onDevice: true) { _ in "Gesagt." }
        #expect(r.uncertainAfter == nil)
        #expect(r.added.contains { $0.t0 < 3 } && r.added.contains { $0.t0 >= 19.9 && $0.t1 <= 23.1 })
        #expect(!r.added.contains { $0.t1 > 3.1 && $0.t0 < 19.9 }, "nichts in der Ausfall-Lücke")

        // Altdaten (vor der Zeitachse): ab dem Ausfall unbekannt, dort wird nichts vorgetäuscht
        try FileManager.default.removeItem(at: AudioTimeline.url(for: wav))
        let legacy = try await MeetingAudioRecovery.retranscribe(m, audioRoot: root, onDevice: true) { _ in "Gesagt." }
        #expect(legacy.uncertainAfter == 3)
        #expect(!legacy.added.isEmpty && legacy.added.allSatisfy { $0.t1 <= 3.01 })
        // Altdaten ohne Ausfall-Marke: wie bisher ab 0 lückenlos
        let plain = Self.audioMeeting("outage0001")
        let noOutage = try await MeetingAudioRecovery.retranscribe(plain, audioRoot: root, onDevice: true) { _ in "Gesagt." }
        #expect(noOutage.uncertainAfter == nil && noOutage.added.contains { $0.t1 > 3.5 })
    }

    @Test("Abgestürztes Meeting (wiederhergestellt): Audio länger als das letzte Segment wird angeboten und das Ende nachgetragen")
    func crashRecoveredTail() async throws {
        let root = Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let crash = TimelineMarker(kind: .gap, t: 4, detail: MeetingArchive.recoveredMarker)
        let m = Self.audioMeeting("crash00001", segments: [Self.seg("s001", mic: true, 0, 4, "Bis hierhin gesichert.")], markers: [crash])
        try Self.writeTracks(root, m, mic: Self.tone(4, amp: 6_000) + Self.silence(2) + Self.tone(4, amp: 6_000) + Self.silence(2), system: nil)
        let audio = MeetingAudioRecovery.summary(m, audioRoot: root)
        #expect(MeetingAudioRecovery.canRecover(m, audio: audio))
        #expect(!MeetingAudioRecovery.canRecover(m, audio: .init(hasAudio: true, end: 5)), "Audio endet mit dem Transkript: nichts anbieten")

        let r = try await MeetingAudioRecovery.retranscribe(m, audioRoot: root, onDevice: true) { _ in "Das fehlende Ende." }
        let out = MeetingAudioRecovery.apply(r, to: m)
        #expect(r.added.contains { $0.t0 >= 5.5 && $0.t1 <= 10.5 && $0.text == "Das fehlende Ende." })
        #expect(r.resolved == [crash])
        #expect(MeetingArchive.isRecovered(out), "bleibt als wiederhergestellt erkennbar")
        #expect(!MeetingAudioRecovery.canRecover(out, audio: audio))
    }

    @Test("Abbruch mitten im Lauf: Erkanntes bleibt, Rest offen, Fortschritt steigt; voller Lauf endet bei 1")
    func cancelKeepsRestOpen() async throws {
        let root = Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let gap = TimelineMarker(kind: .gap, t: 0, detail: "Text fehlt von 00:00 bis 01:00")
        let m = Self.audioMeeting("cancel0001", segments: [], markers: [gap])
        var mic: [Int16] = []
        for _ in 0..<10 { mic += Self.tone(4, amp: 6_000) + Self.silence(2) }
        try Self.writeTracks(root, m, mic: mic, system: nil)
        let calls = WHCounter()
        let seen = WHList()
        // eigener Task wie in der App (`retranscribeTask`), abgebrochen beim zweiten Stück („Abbrechen“)
        let r = try await Task {
            try await MeetingAudioRecovery.retranscribe(m, audioRoot: root, onDevice: true, progress: { seen.add($0) }) { _ in
                calls.add()
                if calls.value == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                return "Teil \(calls.value)"
            }
        }.value
        #expect(r.cancelled && calls.value == 2 && r.added.count == 2)
        #expect(r.resolved.isEmpty, "Rest bleibt offen")
        #expect(seen.values == seen.values.sorted() && (seen.values.last ?? 1) < 1)
        let partly = MeetingAudioRecovery.apply(r, to: m)
        #expect(MeetingAudioRecovery.canRecover(partly, audio: MeetingAudioRecovery.summary(m, audioRoot: root)))

        let full = WHList()
        let rest = try await MeetingAudioRecovery.retranscribe(partly, audioRoot: root, onDevice: true, progress: { full.add($0) }) { _ in "Rest." }
        #expect(!rest.cancelled && rest.resolved == [gap] && full.values.last == 1)
        // kein Transkript, aber geprüft und ohne Sprache: der Knopf bleibt nicht für immer stehen
        var silent = Self.audioMeeting("cancel0001", markers: [gap])
        let empty = try await MeetingAudioRecovery.retranscribe(silent, audioRoot: root, onDevice: true) { _ in "" }
        silent = MeetingAudioRecovery.apply(empty, to: silent)
        #expect(empty.added.isEmpty && empty.failedChunks == 0 && empty.resolved == [gap])
        #expect(!MeetingAudioRecovery.canRecover(silent, audio: MeetingAudioRecovery.summary(silent, audioRoot: root)))
    }

    @Test("Writer: Sperrliste gedeckelt (neueste 512), späte Writes einer frisch gelöschten ID bleiben abgewiesen")
    func tombstonesBounded() throws {
        let root = Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let archive = MeetingArchive(dir: root, keys: InMemoryJournalKey())
        let writer = MeetingJournalWriter()
        for i in 0..<600 { writer.fence(String(format: "gone%06d", i)) }
        writer.fence("gone000599")   // doppelt zählt nicht
        #expect(writer.fencedCount == MeetingJournalWriter.maxTombstones)
        #expect(!writer.isFenced("gone000000") && writer.isFenced("gone000599") && writer.isFenced("gone000088"))
        let late = WHBox<MeetingJournalWriter.Result>()
        var m = Self.longMeeting(id: "gone000599", segments: 2, notes: 0)
        writer.enqueue(m, archive: archive) { late.set($0) }
        #expect(writer.waitIdle() && late.get() == .fenced && archive.meeting(m.id) == nil)
        m.id = "alive00001"
        #expect(writer.saveNow(m, archive: archive))
    }

    @Test("Vollständig unsichere Altdaten-Spur (Ausfall ab 0 s) verhindert Schließen einer spurfreien Absturzmarke")
    func fullyUncertainTrackBlocksCrashMarkerClose() async throws {
        let root = Self.tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let outage = TimelineMarker(kind: .gap, t: 0, detail: "Mikrofon fehlt von 00:00 bis 00:10 (Gerätewechsel)")
        let crash = TimelineMarker(kind: .gap, t: 0, detail: MeetingArchive.recoveredMarker)
        let m = Self.audioMeeting("uncertain0", markers: [outage, crash])
        try Self.writeTracks(root, m, mic: Self.tone(6, amp: 6_000), system: Self.tone(6, amp: 16_000, hz: 330))
        let r = try await MeetingAudioRecovery.retranscribe(m, audioRoot: root, onDevice: true, transcribe: Self.fakeTranscriber(WHCounter()))
        #expect(r.uncertainAfter == 0)
        #expect(!r.resolved.contains(crash), "Absturzmarke darf trotz geprüfter Systemspur nicht geschlossen werden")
        let out = MeetingAudioRecovery.apply(r, to: m)
        #expect(out.markers.contains(crash))
    }
}

final class WHCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}

final class WHBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T?
    func set(_ x: T) { lock.withLock { v = x } }
    func get() -> T? { lock.withLock { v } }
}

final class WHList: @unchecked Sendable {
    private let lock = NSLock()
    private var v: [Double] = []
    func add(_ x: Double) { lock.withLock { v.append(x) } }
    var values: [Double] { lock.withLock { v } }
}
