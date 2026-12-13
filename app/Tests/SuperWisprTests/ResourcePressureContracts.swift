@testable import SuperWispr
import AppKit
import Foundation
import TellCore
import TellMeetings

/// D-022 Welle 1b (schwache Macs): Meeting-Journal im Hintergrund am echten `MeetingsController` (400 Segmente,
/// 100 Notizen), Löschen und Schützen gegen späte Writes, Nachtranskription aus dem echten „Mit Audio“-Spool,
/// adaptives Clipboard-Restore auf einem privaten Pasteboard, `ClipFrameCache` mit Byte-Budget. Headless im Temp-Ordner.
@MainActor
enum ResourcePressureContracts {
    static func run(report: (String, Bool, String) -> Void) async {
        await meetings(report: report)
        await clipboard(report: report)
        frameCache(report: report)
        await polisherSlot(report: report)
    }

    // MARK: Meetings

    static func meetings(report: (String, Bool, String) -> Void) async {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-weakhw-\(UUID().uuidString)", isDirectory: true)
        let old = ProcessInfo.processInfo.environment["SUPERWISPR_HOME"]
        setenv("SUPERWISPR_HOME", root.appendingPathComponent("home").path, 1)
        let suite = "tell.weakhw.selftest.\(UUID().uuidString)"
        defer {
            if let old { setenv("SUPERWISPR_HOME", old, 1) } else { unsetenv("SUPERWISPR_HOME") }
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        let keys = InMemoryJournalKey()
        let clock = MeetingsContracts.Clock(1_000)
        var captures: [FakeMeetingCapture] = []
        func make() -> MeetingsController {
            let m = MeetingsController(defaults: defaults)
            m.archiveStore = MeetingArchive(dir: root.appendingPathComponent("meetings", isDirectory: true), keys: keys)
            m.meetingDatabase = MeetingDatabase(directory: root.appendingPathComponent("data", isDirectory: true))
            m.agentShares = AgentShareStore(url: root.appendingPathComponent("agent-shares.json"))
            m.enricher = ExtractiveEnricher()
            m.diskFree = { 50_000_000_000 }
            m.exportFolder = { root.appendingPathComponent("exports", isDirectory: true) }
            m.ownerName = "Alex Muster"
            m.monotonic = { clock.now }
            m.now = { Date(timeIntervalSince1970: 1_796_400_000 + clock.now) }
            m.recognitionReady = { true }
            m.makeCapture = { mic, sys in
                let c = FakeMeetingCapture(mic: mic, system: sys)
                captures.append(c)
                return c
            }
            return m
        }
        func settle() async {
            for _ in 0..<20 { await Task.yield() }
            try? await Task.sleep(for: .milliseconds(30))
        }

        // 1) 4-h-Meeting: 400 Segmente + 100 Notizen, Journal-Takte blockieren den Main-Thread nicht
        let m = make()
        m.newMeeting()
        m.setProfile(.privat)
        m.setTitle("Vier Stunden Workshop")
        _ = m.start()
        let id = m.meeting?.id ?? ""
        for i in 0..<400 {
            let t0 = Double(i) * 36
            m.append(source: i % 2 == 0 ? .microphone : .system(process: nil), t0: t0, t1: t0 + 6,
                     text: "Abschnitt \(i + 1): wir besprechen Punkt \(i % 41) und die Zahl \(i * 3) im Detail.")
        }
        clock.advance(4 * 3600)
        _ = m.editorChanged((1...100).map { .init(id: nil, text: "Notiz \($0) zu Punkt \($0 % 41)") })
        let snapshot = m.meeting
        let syncStart = Date()
        _ = snapshot.map { m.archiveStore.save($0) }
        let syncMs = Date().timeIntervalSince(syncStart) * 1000
        // 60 Takte direkt hintereinander (Notizen tippen, Takt feuert): der Main-Thread zahlt nur den Schnappschuss
        var tickMs = 0.0
        for i in 0..<60 {
            if i % 6 == 0 { m.append(source: .microphone, t0: 14_400 + Double(i), t1: 14_400.5 + Double(i), text: "Nachtrag \(i)") }
            let t0 = Date()
            m.commitInBackground()
            tickMs += Date().timeIntervalSince(t0) * 1000
        }
        let idle = m.journalWriter.waitIdle()
        await settle()
        let stats = m.journalWriter.stats
        let midDisk = m.archiveStore.meeting(id)
        let ticksOK = idle && tickMs / 60 < max(2, syncMs / 4) && stats.superseded > 0 && m.unsavedAge == 0 && !m.saveFailed
            && midDisk?.segments.count == 410 && midDisk?.notes.count == 100
        report("Weak-HW · Journal im Hintergrund (410 Segmente, 100 Notizen): Takt blockiert den Main-Thread nicht, koalesziert, nichts verloren",
               ticksOK, String(format: "Takt %.2f ms statt %.1f ms synchron, %d übersprungen, %d geschrieben, Platte %d Segmente",
                               tickMs / 60, syncMs, stats.superseded, stats.written, midDisk?.segments.count ?? -1))

        m.append(source: .system(process: nil), t0: 14_470, t1: 14_472, text: "Letzter Satz vor dem Stopp.")
        m.commitInBackground()   // Takt läuft noch, wenn gestoppt wird
        await m.stop()
        let final = m.archiveStore.meeting(id)
        report("Weak-HW · stop() flusht vollständig: letzter Satz, alle Notizen und Ende im versiegelten Journal",
               final?.segments.contains { $0.text == "Letzter Satz vor dem Stopp." } == true && final?.notes.count == 100
               && final?.endedAt != nil && (try? Data(contentsOf: m.archiveStore.url(id))).map(JournalCipher.isSealed) == true,
               "\(final?.segments.count ?? -1) Segmente, \(final?.notes.count ?? -1) Notizen")

        // 2) Löschen, während ein Hintergrund-Write unterwegs ist: kommt nie zurück
        let stale = m.meeting
        m.commitInBackground()
        let deleted = m.meeting.map { m.delete($0) } ?? false
        if let stale { m.journalWriter.enqueue(stale, archive: m.archiveStore) }   // später Takt nach dem Löschen
        _ = m.journalWriter.saveNow(stale ?? Meeting(id: id, title: "", startedAt: Date(), profile: .privat, consent: .memoryOnly, owner: Attendee(name: "x")),
                                    archive: m.archiveStore)
        _ = m.journalWriter.waitIdle()
        await settle()
        let relaunch = make()
        _ = relaunch.recoverAfterLaunch()
        report("Weak-HW · Löschen gegen laufenden Hintergrund-Write: Journal bleibt weg, auch nach Neustart (kein Wiederbeleben)",
               deleted && m.archiveStore.meeting(id) == nil && !FileManager.default.fileExists(atPath: m.archiveStore.url(id).path)
               && !relaunch.archive.contains { $0.id == id } && m.journalWriter.isFenced(id),
               "gelöscht \(deleted), gesperrt \(m.journalWriter.isFenced(id))")

        // 3) Schützen zu POINT während der Aufnahme, ein Privat-Takt ist noch unterwegs
        let p = make()
        p.newMeeting()
        p.setProfile(.privat)
        _ = p.start()
        let pid = p.meeting?.id ?? ""
        for i in 0..<400 { p.append(source: .microphone, t0: Double(i) * 3, t1: Double(i) * 3 + 2, text: "Kundendetail \(i)") }
        p.commitInBackground()           // Privat-Stand unterwegs
        p.setProfile(.point)
        p.append(source: .system(process: nil), t0: 1_300, t1: 1_302, text: "Danach geschützt.")
        p.commitInBackground()
        _ = p.journalWriter.waitIdle()
        let midProfile = p.archiveStore.meeting(pid)?.profile
        await p.stop()
        _ = p.journalWriter.waitIdle()
        report("Weak-HW · Schützen zu Firma während Hintergrund-Writes: kein älterer Privat-Stand überschreibt das Journal",
               midProfile == .point && p.archiveStore.meeting(pid)?.profile == .point && p.meeting?.profile == .point,
               "während \(midProfile?.rawValue ?? "-"), danach \(p.archiveStore.meeting(pid)?.profile.rawValue ?? "-")")

        // 4) Nachtranskription aus dem echten „Mit Audio“-Spool (16 kHz mono, mic + system), Profil POINT
        let a = make()
        a.newMeeting()
        a.setProfile(.point)
        a.mode = .consentAudio
        a.transcribe = { _ in throw CocoaError(.featureUnsupported) }   // Live-Erkennung scheitert
        let started = a.start(consentChannel: .chat)
        let aid = a.meeting?.id ?? ""
        _ = a.editorChanged([.init(id: nil, text: "Zahlen bis Freitag")])
        let notesBefore = a.notes
        if let c = captures.last {
            c.mic.append(MeetingsContracts.speech(3) + MeetingsContracts.zeros(1), t: 0)
            c.system.append(MeetingsContracts.zeros(1) + loud(3), t: 0)
        }
        clock.advance(5)
        await a.stop()
        let gapsBefore = a.meeting?.markers.filter { $0.kind == .gap && $0.detail.hasPrefix("Text fehlt") }.count ?? 0
        let offered = a.canRetranscribe
        // Erkennung lädt noch: sofort ehrlich melden, kein Lauf
        a.recognitionReady = { false }
        let notReady = await a.retranscribeFromAudio()
        let loadingNotice = a.problem
        a.recognitionReady = { true }
        report("Weak-HW · Nachtragen, solange die Erkennung lädt: sofortige Meldung statt Tausender gescheiterter Stücke",
               notReady == nil && loadingNotice == "Die Spracherkennung lädt noch. Gleich kannst du es erneut versuchen." && !a.retranscribing && a.canRetranscribe,
               loadingNotice ?? "-")
        a.transcribe = { pcm in
            (pcm.map { abs(Int($0)) }.max() ?? 0) < 12_000 ? "Ich schicke die Zahlen bis Freitag." : "Passt, dann bis Montag."
        }
        let added = await a.retranscribeFromAudio() ?? -1
        let rm = a.archiveStore.meeting(aid)
        let fresh = rm?.segments.filter { $0.id.hasPrefix("r") } ?? []
        // Sprecher, wie ein Agent sie über `tell-meetings show --json` sieht
        let freshIDs = Set(fresh.map(\.id))
        let transcript = rm.map { MeetingAgentJSON.full($0, summary: nil, includeProtected: true)["transcript"] as? [[String: Any]] ?? [] } ?? []
        let roles = Set(transcript.filter { freshIDs.contains($0["id"] as? String ?? "") }.compactMap { $0["speaker"] as? String })
        report("Weak-HW · Nachtranskription aus mic/system-WAV: Lücken gefüllt mit Du/Gegenüber, Firma, Notizen und Anker bleiben",
               started && gapsBefore > 0 && offered && added >= 2 && roles == ["Du", "Gegenüber"] && rm?.profile == .point
               && rm?.notes == a.notes && a.notes.map(\.text) == notesBefore.map(\.text) && !a.canRetranscribe
               && fresh.allSatisfy { $0.role == .me ? $0.text.hasPrefix("Ich") : $0.text.hasPrefix("Passt") },
               "Lücken \(gapsBefore), neu \(added), Rollen \(roles.sorted()), Profil \(rm?.profile.rawValue ?? "-")")

        // 5) Abbruch mitten im Lauf, danach ein Lauf ohne Sprache: ehrliche Meldungen, Rest bleibt anwählbar
        let b = make()
        b.newMeeting()
        b.setProfile(.privat)
        b.mode = .consentAudio
        b.transcribe = { _ in throw CocoaError(.featureUnsupported) }
        _ = b.start(consentChannel: .chat)
        if let c = captures.last {
            for i in 0..<6 { c.mic.append(MeetingsContracts.speech(3) + MeetingsContracts.zeros(1), t: Double(i) * 4) }
        }
        clock.advance(25)
        await b.stop()
        let audioCached = b.hasAudio() && b.audioAvailable
        b.transcribe = { _ in try await Task.sleep(for: .milliseconds(80)); return "Teil" }
        let run = Task { await b.retranscribeFromAudio() }
        for _ in 0..<300 where b.retranscribeProgress == 0 { try? await Task.sleep(for: .milliseconds(5)) }
        let midProgress = b.retranscribeProgress
        let wasRunning = b.retranscribing
        b.cancelRetranscribe()
        _ = await run.value
        let cancelNotice = b.problem ?? ""
        let stillOffered = b.canRetranscribe
        b.transcribe = { _ in "" }
        let none = await b.retranscribeFromAudio()
        let silentNotice = b.problem
        report("Weak-HW · Nachtragen abbrechbar mit Fortschritt, 0 Treffer ehrlich gemeldet, Audio-Status gecacht",
               audioCached && wasRunning && midProgress > 0 && midProgress < 1 && cancelNotice.hasPrefix("Nachtragen abgebrochen")
               && stillOffered && !b.retranscribing && none == 0 && silentNotice == "In den Lücken war keine Sprache zu erkennen."
               && !b.canRetranscribe,
               String(format: "Fortschritt %.2f, „%@“, danach „%@“", midProgress, cancelNotice, silentNotice ?? "-"))

        // 6) ⌘Q während der Aufnahme: ungesicherte Notizen und wartende Hintergrund-Writes landen synchron im Journal
        let q = make()
        q.newMeeting()
        q.setProfile(.privat)
        _ = q.start()
        let qid = q.meeting?.id ?? ""
        q.append(source: .microphone, t0: 1, t1: 3, text: "Kurz vor dem Beenden gesagt.")
        q.commitInBackground()
        _ = q.editorChanged([.init(id: nil, text: "Notiz direkt vor ⌘Q")])
        var other = Meeting(id: "quitother01", title: "Wartet", startedAt: Date(), profile: .privat, consent: .memoryOnly, owner: Attendee(name: "x"))
        other.endedAt = other.startedAt
        q.journalWriter.enqueue(other, archive: q.archiveStore)
        let flushed = await q.prepareForTermination()
        let afterQuit = make().archiveStore.meeting(qid)
        report("Weak-HW · ⌘Q (applicationShouldTerminate): Notizen, Text und wartende Journal-Writes gesichert",
               flushed && afterQuit?.notes.map(\.text) == ["Notiz direkt vor ⌘Q"]
               && afterQuit?.segments.contains { $0.text == "Kurz vor dem Beenden gesagt." } == true
               && q.archiveStore.meeting("quitother01") != nil && q.unsavedAge == 0,
               "Notizen \(afterQuit?.notes.count ?? -1), Segmente \(afterQuit?.segments.count ?? -1), wartender Write \(q.archiveStore.meeting("quitother01") != nil)")

        await recheck1(make: make, captures: { captures.last }, clock: clock, keys: keys, root: root, report: report)
    }

    // MARK: Astra Re-Check #1

    /// ⌘Q in „Nur Text“ (RAM-Puffer, hängende Erkennung, gescheitertes Sichern), „Zur Übersicht“ bei ungesichertem
    /// Stand, kein zweiter Nachtragelauf nach „Abbrechen“, Belegwiedergabe über `timeline.json`
    static func recheck1(make: () -> MeetingsController, captures: () -> FakeMeetingCapture?, clock: MeetingsContracts.Clock,
                         keys: InMemoryJournalKey, root: URL, report: (String, Bool, String) -> Void) async {
        // 7) ⌘Q in „Nur Text“: der Rest im RAM-Puffer wird vor dem Beenden noch erkannt und gesichert
        let t = make()
        t.newMeeting()
        t.setProfile(.privat)
        t.transcribe = { _ in "Kurz vor dem Beenden gesagt, noch im Puffer." }
        _ = t.start()
        let tid = t.meeting?.id ?? ""
        captures()?.mic.append(MeetingsContracts.speech(3) + MeetingsContracts.zeros(1), t: 0)
        clock.advance(4)
        let drained = await t.prepareForTermination()
        let afterDrain = make().archiveStore.meeting(tid)
        report("Welle 1b · ⌘Q in „Nur Text“: restlicher RAM-Puffer wird vor dem Beenden erkannt und gesichert",
               drained && t.mode == .memoryOnlyTranscript && !t.isRecording && afterDrain?.endedAt != nil
               && afterDrain?.segments.contains { $0.text == "Kurz vor dem Beenden gesagt, noch im Puffer." } == true,
               "gesichert \(drained), Segmente \(afterDrain?.segments.map(\.text) ?? [])")

        // 8) ⌘Q mit hängender Erkennung: nach der Frist beendet, laufendes Stück und Puffer-Rest als Lücke
        let h = make()
        h.newMeeting()
        h.setProfile(.privat)
        h.terminationLimit = 0.3
        h.transcribe = { _ in
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + 2) { c.resume() }
            }
            return "Zu spät."
        }
        _ = h.start()
        let hid = h.meeting?.id ?? ""
        captures()?.mic.append(MeetingsContracts.speech(3) + MeetingsContracts.zeros(1), t: 0)
        captures()?.system.append(loud(3), t: 0)
        clock.advance(4)
        let quitStart = Date()
        let hungOK = await h.prepareForTermination()
        let waited = Date().timeIntervalSince(quitStart)
        let hm = make().archiveStore.meeting(hid)
        let quitGaps = hm?.markers.filter { $0.kind == .gap && $0.detail.contains(MeetingsController.quitGapCause) } ?? []
        report("Welle 1b · ⌘Q mit hängender Erkennung: Obergrenze greift, laufendes Stück und Puffer-Rest bleiben als Lücke sichtbar",
               hungOK && waited < 1.5 && hm?.endedAt != nil && quitGaps.count == 2
               && quitGaps.contains { $0.detail.contains(MeetingAudioRecovery.gapLabel(.microphone)) }
               && quitGaps.contains { $0.detail.contains(MeetingAudioRecovery.gapLabel(.system)) },
               String(format: "%.2f s, Lücken %@", waited, quitGaps.map(\.detail).joined(separator: " | ")))

        // 8b) „Stopp“ und danach ⌘Q bei hängender Erkennung: übernimmt den laufenden Drain, markiert Lücken und sichert
        let s = make()
        s.newMeeting()
        s.setProfile(.privat)
        s.terminationLimit = 0.3
        s.transcribe = { _ in
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + 2) { c.resume() }
            }
            return "Zu spät nach Stopp."
        }
        _ = s.start()
        let sid = s.meeting?.id ?? ""
        captures()?.mic.append(MeetingsContracts.speech(3) + MeetingsContracts.zeros(1), t: 0)
        captures()?.system.append(loud(3), t: 0)
        clock.advance(4)
        let stopping = Task { await s.stop(summarize: false) }
        for _ in 0..<100 where !s.finishing { try? await Task.sleep(for: .milliseconds(5)) }
        let stopQuitStart = Date()
        let stopQuitOK = await s.prepareForTermination()
        let stopQuitWaited = Date().timeIntervalSince(stopQuitStart)
        let sm = make().archiveStore.meeting(sid)
        let stopQuitGaps = sm?.markers.filter { $0.kind == .gap && $0.detail.contains(MeetingsController.quitGapCause) } ?? []
        report("Welle 1b · Stopp + ⌘Q bei hängender Erkennung: übernimmt laufenden Drain, markiert Lücken und sichert",
               stopQuitOK && stopQuitWaited < 1.5 && sm?.endedAt != nil && stopQuitGaps.count == 2
               && stopQuitGaps.contains { $0.detail.contains(MeetingAudioRecovery.gapLabel(.microphone)) }
               && stopQuitGaps.contains { $0.detail.contains(MeetingAudioRecovery.gapLabel(.system)) },
               String(format: "%.2f s, Lücken %@", stopQuitWaited, stopQuitGaps.map(\.detail).joined(separator: " | ")))
        _ = stopping

        // 9) ⌘Q, Sichern scheitert: Tell bleibt offen, Meeting offen, „Erneut sichern“ sichtbar und wirksam
        let f = make()
        f.newMeeting()
        f.setProfile(.privat)
        _ = f.start()
        let fid = f.meeting?.id ?? ""
        f.append(source: .microphone, t0: 1, t1: 2, text: "Darf beim Beenden nicht verloren gehen.")
        let blocked = root.appendingPathComponent("blocked-\(UUID().uuidString)")
        try? Data().write(to: blocked)
        let good = f.archiveStore
        f.archiveStore = MeetingArchive(dir: blocked, keys: keys)
        let quitOK = await f.prepareForTermination()
        let held = !quitOK && f.meeting?.id == fid && f.isFinished && f.saveFailed && f.hasTerminationWork
            && f.screen == .document && f.drawer == .transcript && f.problem == MeetingsController.quitUnsavedNotice
        f.archiveStore = good
        let retried = f.retrySave()
        report("Welle 1b · ⌘Q, Sichern scheitert: Beenden abgelehnt, Meeting bleibt offen mit „Erneut sichern“, danach gesichert",
               held && retried && f.problem == nil && !f.saveFailed
               && good.meeting(fid)?.segments.contains { $0.text == "Darf beim Beenden nicht verloren gehen." } == true,
               "abgelehnt \(!quitOK), gehalten \(held), erneut \(retried)")

        // 10) „Zur Übersicht“ bei ungesichertem Stand: nur nach erfolgreichem Sichern
        f.archiveStore = MeetingArchive(dir: blocked, keys: keys)
        f.setTitle("Umbenannt ohne Platte")
        _ = f.retrySave()
        f.showList()
        let stayed = f.screen == .document && f.meeting?.id == fid && f.drawer == .transcript && f.saveFailed
            && f.problem == MeetingsController.leaveUnsavedNotice
        f.archiveStore = good
        f.showList()
        report("Welle 1b · „Zur Übersicht“ bei ungesichertem Stand: bleibt beim Meeting, bis das Sichern klappt",
               stayed && f.screen == .list && !f.saveFailed && good.meeting(fid)?.title == "Umbenannt ohne Platte",
               "geblieben \(stayed), danach \(f.screen), Titel \(good.meeting(fid)?.title ?? "-")")

        // 11) „Abbrechen“ beim Nachtragen: Lauf bleibt gesperrt bis zum echten Ende, kein zweiter Lauf, kein doppelter Text
        let d = make()
        d.newMeeting()
        d.setProfile(.privat)
        d.mode = .consentAudio
        d.transcribe = { _ in throw CocoaError(.featureUnsupported) }
        _ = d.start(consentChannel: .chat)
        for i in 0..<6 { captures()?.mic.append(MeetingsContracts.speech(3) + MeetingsContracts.zeros(1), t: Double(i) * 4) }
        clock.advance(25)
        await d.stop()
        // Erkennung ignoriert das Abbrechen (wie ein blockierender Modellaufruf)
        d.transcribe = { _ in
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { c.resume() }
            }
            return "Einmal gesagt."
        }
        let first = Task { await d.retranscribeFromAudio() }
        for _ in 0..<300 where d.retranscribeProgress == 0 { try? await Task.sleep(for: .milliseconds(5)) }
        d.cancelRetranscribe()
        let locked = d.retranscribing && !d.canRetranscribe
        let second = await d.retranscribeFromAudio()
        let firstAdded = await first.value ?? -1
        let afterFirst = d.meeting?.segments.filter { $0.id.hasPrefix("r") }.count ?? -1
        let offered = d.canRetranscribe
        let third = await d.retranscribeFromAudio()
        let fresh = d.meeting?.segments.filter { $0.id.hasPrefix("r") } ?? []
        let unique = Set(fresh.map { Int(($0.t0 * 10).rounded()) }).count == fresh.count
        report("Welle 1b · Nachtragen abgebrochen: Lauf bleibt bis zum echten Ende gesperrt, kein zweiter Lauf auf demselben Stand, kein doppelter Text",
               locked && second == nil && firstAdded >= 1 && afterFirst == firstAdded && offered && (third ?? 0) >= 1 && unique
               && !d.retranscribing && !d.canRetranscribe,
               "gesperrt \(locked), zweiter \(second.map(String.init) ?? "nil"), erst \(firstAdded), dann \(third ?? -1), eindeutig \(unique)")

        // 12) Belegwiedergabe über timeline.json: Meeting-Sekunde 21 nach einem Ausfall = Sekunde 4 in der WAV
        let e = make()
        e.newMeeting()
        e.setProfile(.privat)
        e.mode = .consentAudio
        e.transcribe = { _ in "Beleg." }
        _ = e.start(consentChannel: .chat)
        captures()?.mic.append(MeetingsContracts.speech(3), t: 0)
        captures()?.mic.append(MeetingsContracts.speech(3), t: 20)
        clock.advance(24)
        await e.stop()
        var playedAt: [Double] = []
        e.playAudio = { _, at in playedAt.append(at); return true }
        let played = e.play(Evidence(segmentId: "fehlt", quote: "Beleg", t0: 21, t1: 22, speakerId: "owner"))
        report("Welle 1b · Belegwiedergabe: Abschnitt aus timeline.json, Meeting-Sekunde 21 spielt ab Dateisekunde 4",
               played && playedAt.count == 1 && abs((playedAt.first ?? -1) - 4) < 0.05 && e.playingFrom == 21,
               "abgespielt ab \(playedAt.map { String(format: "%.2f", $0) })")
    }

    // MARK: Modellplatz

    /// Modell, das seine Frist überzieht und das Abbrechen ignoriert (wie ein blockierender Aufruf)
    final class StuckPolishModel: PolishLanguageModel, @unchecked Sendable {
        let holdMs: Int
        private let lock = NSLock()
        private var n = 0
        init(holdMs: Int) { self.holdMs = holdMs }
        var calls: Int { lock.withLock { n } }
        var name: String { "Hängt" }
        var isAvailable: Bool { true }
        func respond(task: PolishTask, instructions: String, prompt: String) async throws -> String {
            lock.withLock { n += 1 }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(holdMs)) { c.resume() }
            }
            return prompt.components(separatedBy: "\n").dropFirst().dropLast().joined(separator: "\n")
        }
    }

    static func polisherSlot(report: (String, Bool, String) -> Void) async {
        let stuck = StuckPolishModel(holdMs: 600)
        var p = LocalPolisher(engine: .appleIntelligence, terms: [], aliases: [:], model: stuck)
        p.budgetMs = 150
        p.modelSlot = ChunkedPolish.ModelSlot()
        let text = "Wir treffen uns morgen früh im Büro und besprechen dann die neue Planung für das Projekt."
        let first = await p.polish(text, mode: .default, rawMode: false)
        let held = p.modelSlot.isBusy
        let second = await p.polish(text, mode: .default, rawMode: false)
        try? await Task.sleep(for: .milliseconds(700))
        let freed = !p.modelSlot.isBusy

        // stückweise (Langdiktat): der Frist-Rahmen gibt den Platz nicht frei, weitere Stücke stapeln nicht
        let stuckLong = StuckPolishModel(holdMs: 600)
        var long = LocalPolisher(engine: .appleIntelligence, terms: [], aliases: [:], model: stuckLong)
        long.chunkedLong = true
        long.budgetMs = 150
        long.modelSlot = ChunkedPolish.ModelSlot()
        let raw = (1...40).map { "Im Abschnitt \($0) planen wir das Projekt gemeinsam weiter." }.joined(separator: " ")
        let longOut = await long.polish(raw, mode: .default, rawMode: false)
        let longHeld = long.modelSlot.isBusy
        try? await Task.sleep(for: .milliseconds(700))
        report("Welle 1b · Modellplatz im echten model.respond-Task: Frist überzogen und Abbruch ignoriert, Platz bleibt bis zum echten Ende belegt",
               first.guardFallbackReason == "frist" && held && second.guardFallbackReason == LocalPolisher.ModelBusy.reason
               && stuck.calls == 1 && freed && stuckLong.calls == 1 && longHeld && longOut.text.contains("Abschnitt 40")
               && longOut.guardFallbackReason?.contains(LocalPolisher.ModelBusy.reason) == true,
               "erst \(first.guardFallbackReason ?? "-"), dann \(second.guardFallbackReason ?? "-"), Aufrufe \(stuck.calls)/\(stuckLong.calls), lang „\(longOut.guardFallbackReason ?? "-")“")
    }

    /// lauter als `MeetingsContracts.speech` (Systemspur erkennbar)
    static func loud(_ s: Double) -> [Int16] { (0..<Int(s * 16_000)).map { Int16(sin(Double($0) * 0.09) * 0.6 * 32_767) } }

    // MARK: Clipboard

    static func clipboard(report: (String, Bool, String) -> Void) async {
        let pb = NSPasteboard(name: NSPasteboard.Name("tell.selftest.weakhw.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        let slack = FrontApp(pid: 0, bundleID: "com.tinyspeck.slackmacgap", name: "Slack", bundleURL: nil)
        let textEdit = FrontApp(pid: 0, bundleID: "com.apple.TextEdit", name: "TextEdit", bundleURL: nil)
        let slow = Paster.restoreDelay(setting: 150, app: slack), native = Paster.restoreDelay(setting: 150, app: textEdit)

        // Slack: nach 200 ms liegt noch das Diktat (Slack liest verzögert), nach 380 ms wieder die alte Zwischenablage
        pb.clearContents(); pb.setString("alte Zwischenablage", forType: .string)
        var snap = PasteboardSnapshot(pb)
        var ours = Paster.write("Diktat", to: pb, transient: true)
        let restore = Paster.scheduleRestore(snap, to: pb, ours: ours, delayMs: slow)
        try? await Task.sleep(for: .milliseconds(200))
        let stillDictation = pb.string(forType: .string) == "Diktat"
        let restored = await restore.value && pb.string(forType: .string) == "alte Zwischenablage"

        // Nutzer kopiert während des Fensters selbst: seine Kopie bleibt
        snap = PasteboardSnapshot(pb)
        ours = Paster.write("Diktat 2", to: pb, transient: true)
        let guarded = Paster.scheduleRestore(snap, to: pb, ours: ours, delayMs: 60)
        pb.clearContents(); pb.setString("vom Nutzer kopiert", forType: .string)
        let skipped = !(await guarded.value) && pb.string(forType: .string) == "vom Nutzer kopiert"
        report("Weak-HW · Clipboard-Restore adaptiv: Slack 380 ms, TextEdit 150 ms, eigene Kopie des Nutzers wird nie überschrieben",
               slow == 380 && native == 150 && stillDictation && restored && skipped,
               "Slack \(slow) ms, TextEdit \(native) ms, nach 200 ms Diktat \(stillDictation), zurück \(restored), Nutzer-Kopie bleibt \(skipped)")

        // Unbekannte Electron-App (echtes Temp-Bundle): einmal ins Bundle schauen, danach nur Speicher; bekannte IDs nie
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-electron-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("Unbekannt.app", isDirectory: true)
        try? FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents/Frameworks/Electron Framework.framework", isDirectory: true),
                                                 withIntermediateDirectories: true)
        let native2 = root.appendingPathComponent("Nativ.app", isDirectory: true)
        try? FileManager.default.createDirectory(at: native2.appendingPathComponent("Contents/Frameworks/Sparkle.framework", isDirectory: true),
                                                 withIntermediateDirectories: true)
        let cache = ContextCapture.frameworkCache
        let before = cache.misses
        let electron = FrontApp(pid: 0, bundleID: "com.example.unknown-electron", name: "Unbekannt", bundleURL: bundle)
        let plain = FrontApp(pid: 0, bundleID: "com.example.native", name: "Nativ", bundleURL: native2)
        let first = Paster.restoreDelay(setting: 150, app: electron)
        let started = Date()
        var again = 0
        for _ in 0..<200 { again = Paster.restoreDelay(setting: 150, app: electron) }
        let cachedMs = Date().timeIntervalSince(started) * 1000 / 200
        let plainDelay = Paster.restoreDelay(setting: 150, app: plain)
        let slackBundle = root.appendingPathComponent("Slack.app", isDirectory: true)
        let slackDelay = Paster.restoreDelay(setting: 150, app: FrontApp(pid: 0, bundleID: "com.tinyspeck.slackmacgap", name: "Slack", bundleURL: slackBundle))
        let misses = cache.misses - before
        report("Weak-HW · Unbekannte Electron-App (Temp-Bundle mit Electron Framework): 380 ms, Bundle-Blick einmal gecacht, bekannte IDs ohne Disk",
               first == 380 && again == 380 && plainDelay == 150 && slackDelay == 380 && misses == 2 && !cache.contains(slackBundle.path),
               String(format: "Electron %d ms, nativ %d ms, Slack %d ms, %d Bundle-Blicke, danach %.3f ms je Einfügen", first, plainDelay, slackDelay, misses, cachedMs))
    }

    // MARK: Bild-Cache

    static func frameCache(report: (String, Bool, String) -> Void) {
        let air = DeviceBudget(physicalMemory: 8 * DeviceBudget.gib)
        let cache = ClipFrameCache(budget: air)
        // 4K-Filmstreifen beim Scrubben: Bildkosten ohne echte Pixel (Größe zählt), 12 × ~32 MiB
        let frame4k = NSImage(size: NSSize(width: 3840, height: 2160))
        let cost = ClipFrameCache.cost(frame4k)
        for i in 0..<12 { cache.store(frames: [frame4k], key: "clip-\(i)") }
        let kept = (0..<12).filter { cache.cachedFrames(key: "clip-\($0)") != nil }.count
        let resident = kept * cost
        cache.removeAll()
        let small = NSImage(size: NSSize(width: 160, height: 90))
        for i in 0..<40 { cache.store(frames: Array(repeating: small, count: 12), key: "strip-\(i)") }
        let smallKept = (0..<40).filter { cache.cachedFrames(key: "strip-\($0)") != nil }.count
        let shared = ClipFrameCache.shared
        report("Weak-HW · ClipFrameCache: 8-GB-Mac 48 MiB Budget, echte Bildkosten (B × H × 4), 4K-Scrubbing bleibt unter dem Limit",
               cache.costLimit == 48 * DeviceBudget.mib && cache.countLimit == 64 && cost == 3840 * 2160 * 4
               && resident <= cache.stripCostLimit + cost && kept < 12 && smallKept == 40
               && shared.costLimit <= 128 * DeviceBudget.mib && shared.countLimit > 0,
               "Limit \(cache.costLimit / DeviceBudget.mib) MiB, 4K behalten \(kept)/12 (\(resident / DeviceBudget.mib) MiB), Streifen \(smallKept)/40, App \(shared.costLimit / DeviceBudget.mib) MiB")
        cache.removeAll()
    }
}
