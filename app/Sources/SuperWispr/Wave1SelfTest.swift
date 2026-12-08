import AppKit
import Foundation
import TellCore
import TellMCP
import TellMeetings

/// Wave 1 (P0-Härtung): gerettete Aufnahmen überleben „Erneut umwandeln“ im Privatmodus, „gesichert“ nur mit Datei,
/// Erkennungsfehler im Meeting werden zur sichtbaren Lücke, nachträglich strengeres Profil wird sofort gebunden,
/// Löschen räumt Audio, Freigabe und Export ab, Absturz-Audio der Meetings wird geheilt. Alles headless im Temp-Ordner.
@MainActor
enum Wave1SelfTest {
    static func run(report: (String, Bool, String) -> Void) async {
        await dictation(report: report)
        await meetings(report: report)
        sync(report: report)
    }

    /// Was ein Agent über die echte `tell-mcp`-Zeilenschnittstelle sieht (Journal frisch von der Platte, Freigaben)
    static func agentSees(_ m: MeetingsController) async -> Int {
        let archive = m.archiveStore, shares = m.agentShares
        let server = MCPServer(config: .init(meetings: { archive.load() }, glossary: { LocalGlossaryData() }, shares: shares,
                                             enricher: ExtractiveEnricher()))
        let line = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"tell_list_meetings","arguments":{}}}"#
        guard let out = await server.handle(line: line),
              let obj = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any],
              let result = obj["result"] as? [String: Any], let sc = result["structuredContent"] as? [String: Any] else { return -1 }
        return sc["total"] as? Int ?? -1
    }

    // MARK: Sync

    static func sync(report: (String, Bool, String) -> Void) {
        let skipped = DeviceSync.summary(.init(pulled: 2, oversized: 1, quarantined: 2))
        let quiet = DeviceSync.summary(.init())
        report("Wave 1b · Sync-Zeile meldet übergroße und noch unlesbare Einträge statt „aktuell“",
               skipped == "2 empfangen, 1 Eintrag zu groß, bleibt nur hier, 2 Einträge brauchen ein Tell-Update" && quiet == "aktuell",
               "„\(skipped)“")
    }

    // MARK: Diktat

    static func dictation(report: (String, Bool, String) -> Void) async {
        let samples = [Int16](repeating: 0, count: 16_000)
        let fails: DictationPipeline.LocalTranscribe = { _, _ in throw FakeError() }

        // P0-5: „Erneut umwandeln“ im Inkognito-Modus behält die (einzige) gerettete WAV
        let kept = PipelineSelfTest.Rig()
        var req = kept.req()
        req.incognito = true
        req.keepRecording = true
        let out = await kept.pipeline(local: fails).run(samples: samples, req)
        let control = PipelineSelfTest.Rig()
        var plain = control.req()
        plain.incognito = true
        let normal = await control.pipeline(local: fails).run(samples: samples, plain)
        report("Wave 1 · Erneut umwandeln im Privatmodus löscht die gerettete WAV nie (normales Inkognito-Diktat schon)",
               kept.audioKept && out.recordingKept && out.hudMessage == "Aufnahme gesichert – im Menü erneut umwandeln"
               && !control.audioKept && !normal.recordingKept,
               "behalten \(kept.audioKept) hud „\(out.hudMessage ?? "-")“, Inkognito gelöscht \(!control.audioKept)")

        // „gesichert“ nur, wenn es eine Datei gibt
        let none = PipelineSelfTest.Rig()
        var noFile = none.req()
        noFile.recording = nil
        let lost = await none.pipeline(local: fails).run(samples: samples, noFile)
        report("Wave 1 · HUD sagt „gesichert“ nur mit gesicherter Aufnahme",
               !lost.recordingKept && lost.hudMessage == "Nicht erkannt – Aufnahme ließ sich nicht sichern",
               "hud „\(lost.hudMessage ?? "-")“")

        // Platte bleibt voll während des Diktats: RAM gedeckelt, Dauerfehler erkannt, Datei unvollständig → nie „gesichert“
        let full = PipelineSelfTest.Rig()
        guard let spool = try? RecordingSpool(directory: full.dir.appendingPathComponent("spool")) else {
            report("Wave 1b · Spool bei voller Platte", false, "Spool nicht anlegbar"); return
        }
        spool.pendingCap = 16_000
        spool.append([Int16](repeating: 4, count: 8_000))
        spool.flushNow()
        spool.writeChunk = { _, _ in throw POSIXError(.ENOSPC) }
        var bounded = true
        for _ in 0..<6 {
            spool.append([Int16](repeating: 4, count: 16_000))
            spool.flushNow()
            bounded = bounded && spool.pendingSamples <= 16_000
        }
        let stopWanted = spool.persistentlyFailing
        let finalizing = Task.detached { spool.finish() }
        var p = full.pipeline(local: fails)
        p.recordingIntact = DictationPipeline.spoolIntact(finalizing)
        var r = full.req()
        r.recording = spool.partURL.deletingPathExtension()
        let enospc = await p.run(samples: samples, r)
        let fin = await finalizing.value
        let partial = fin.url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        // Gegenprobe: vollständiger Spool gilt als gesichert
        let okRig = PipelineSelfTest.Rig()
        guard let good = try? RecordingSpool(directory: okRig.dir.appendingPathComponent("spool")) else { return }
        good.append([Int16](repeating: 4, count: 16_000))
        let goodTask = Task.detached { good.finish() }
        var gp = okRig.pipeline(local: fails)
        gp.recordingIntact = DictationPipeline.spoolIntact(goodTask)
        var gr = okRig.req()
        gr.recording = good.partURL.deletingPathExtension()
        let kept2 = await gp.run(samples: samples, gr)
        report("Wave 1b · Platte dauerhaft voll: RAM-Puffer gedeckelt, Aufnahme stoppt, unvollständige Datei heißt nie „gesichert“",
               bounded && stopWanted && !fin.complete && partial && !enospc.recordingKept
               && enospc.hudMessage == "Nicht erkannt – Aufnahme ließ sich nicht sichern" && kept2.recordingKept,
               "gedeckelt \(bounded), Stopp \(stopWanted), verloren \(fin.lostSamples), hud „\(enospc.hudMessage ?? "-")“, Gegenprobe \(kept2.recordingKept)")
    }

    // MARK: Meetings

    static func meetings(report: (String, Bool, String) -> Void) async {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-wave1-\(UUID().uuidString)", isDirectory: true)
        let old = ProcessInfo.processInfo.environment["SUPERWISPR_HOME"]
        setenv("SUPERWISPR_HOME", root.appendingPathComponent("home").path, 1)
        let suite = "tell.wave1.selftest.\(UUID().uuidString)"
        defer {
            if let old { setenv("SUPERWISPR_HOME", old, 1) } else { unsetenv("SUPERWISPR_HOME") }
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        let data = root.appendingPathComponent("data", isDirectory: true)
        let exports = root.appendingPathComponent("vault/02_reference/sources/tell-meetings", isDirectory: true)
        let keys = InMemoryJournalKey()
        let clock = MeetingsSelfTest.Clock(1_000)
        var captures: [MeetingsRenderer.FakeCapture] = []
        var syncPings = 0

        func make() -> MeetingsController {
            let m = MeetingsController(defaults: defaults)
            m.archiveStore = MeetingArchive(dir: root.appendingPathComponent("meetings", isDirectory: true), keys: keys)
            m.meetingDatabase = MeetingDatabase(directory: data)
            m.agentShares = AgentShareStore(url: root.appendingPathComponent("agent-shares.json"))
            m.enricher = ExtractiveEnricher()
            m.diskFree = { 50_000_000_000 }
            m.exportFolder = { exports }
            m.ownerName = "Alex Muster"
            m.monotonic = { clock.now }
            m.now = { Date(timeIntervalSince1970: 1_796_400_000 + clock.now) }
            m.recognitionReady = { true }
            m.onSyncableChange = { syncPings += 1 }
            m.makeCapture = { mic, sys in
                let c = MeetingsRenderer.FakeCapture(mic: mic, system: sys)
                captures.append(c)
                return c
            }
            m.transcribe = { _ in "Wir besprechen das Budget für den Sommerkurs" }
            return m
        }
        func finishedPrivat(_ m: MeetingsController, title: String) async -> String? {
            m.newMeeting()
            m.setProfile(.privat)
            m.setTitle(title)
            guard m.start() else { return nil }
            m.append(source: .microphone, t0: 0, t1: 4, text: "Wir besprechen das Budget für den Sommerkurs.")
            await m.stop()
            return m.meeting?.id
        }

        // P0-2: Erkennung wirft mitten im Meeting → sichtbare Lücke statt still fehlendem Text
        let g = make()
        g.newMeeting()
        g.setProfile(.privat)
        _ = g.start()
        g.transcribe = { _ in throw FakeError() }
        captures.last?.mic.append(MeetingsSelfTest.speech(3), t: 0)
        clock.advance(4)
        await g.drain(force: true)
        let gap = g.meeting?.markers.first { $0.kind == .gap && $0.detail.contains("Erkennung fehlgeschlagen") }
        let told = (g.problem ?? "").hasPrefix("Text fehlt") && (g.meeting?.segments.isEmpty ?? false)
        await g.stop()
        let honest = gap?.detail.contains("gesichert") == false && gap?.detail.contains("WAV") == false
        report("Wave 1 · Erkennungsfehler im Meeting wird als Lücke markiert (kein stiller Textverlust)",
               gap != nil && told && honest && g.archiveStore.meeting(g.meeting?.id ?? "")?.markers.contains { $0.kind == .gap } == true,
               "Marker „\(gap?.detail ?? "-")“")

        // Mit Audio: „Audio lokal gesichert“ nur, weil die Spur die Stelle nachweislich in der Datei hat
        let ga = make()
        ga.newMeeting()
        ga.setProfile(.privat)
        ga.mode = .consentAudio
        _ = ga.start(consentChannel: .chat)
        ga.transcribe = { _ in throw FakeError() }
        captures.last?.mic.append(MeetingsSelfTest.speech(3), t: 0)
        clock.advance(4)
        await ga.drain(force: true)
        let audioGap = ga.meeting?.markers.first { $0.kind == .gap && $0.detail.contains("Erkennung fehlgeschlagen") }?.detail ?? ""
        await ga.stop()
        report("Wave 1b · STT-Lücke mit Audio sagt ehrlich „Audio lokal gesichert“ (nie „aus der WAV neu erkennbar“)",
               audioGap.hasSuffix("(Erkennung fehlgeschlagen, Audio lokal gesichert)") && !audioGap.contains("WAV"),
               "Marker „\(audioGap)“")

        // P0-7: fertiges Privat-Meeting nachträglich auf POINT: sofort gesichert, Freigabe weg, nicht mehr in tell.db
        let e = make()
        let eid = await finishedPrivat(e, title: "Eskalation") ?? ""
        let shared = e.shareWithAgent()
        let audioPrivat = MeetingsController.audioDirectory(profile: .privat, meetingID: eid)
        try? FileManager.default.createDirectory(at: audioPrivat.appendingPathComponent("mic"), withIntermediateDirectories: true)
        let inStandardBefore = ((try? TellDatabase.open(.standard, in: data).meeting(eid)) ?? nil) != nil
        let pings = syncPings
        let seenBefore = await agentSees(e)
        e.setProfile(.point)
        let seenAfter = await agentSees(e)
        let journal = e.archiveStore.meeting(eid)?.profile
        let inStandard = ((try? TellDatabase.open(.standard, in: data).meeting(eid)) ?? nil) != nil
        let inProtected = ((try? TellDatabase.open(.protected, in: data).meeting(eid)) ?? nil) != nil
        let revoked: Bool = if case .revoked = e.agentShares.state(eid) { true } else { false }
        let audioMoved = !FileManager.default.fileExists(atPath: audioPrivat.path)
            && FileManager.default.fileExists(atPath: MeetingsController.audioDirectory(profile: .point, meetingID: eid).path)
        report("Wave 1 · Privat → Firma nach dem Meeting: Journal und tell-protected.db sofort, tell.db-Kopie weg (Sync-Löschung), Agenten-Freigabe widerrufen, Audio umgezogen",
               shared && inStandardBefore && journal == .point && !inStandard && inProtected && revoked && syncPings > pings && audioMoved
               && seenBefore == 1 && seenAfter == 0 && e.protectionPending == nil,
               "Journal \(journal?.rawValue ?? "-"), tell.db \(inStandard), geschützt \(inProtected), widerrufen \(revoked), Sync \(syncPings - pings), Audio \(audioMoved), Agent \(seenBefore)→\(seenAfter)")

        // Privat → POINT während der Aufnahme (Mit Audio): sofort widerrufen und für den Agenten weg, Audio nach dem Stopp
        let l = make()
        l.newMeeting()
        l.setProfile(.privat)
        l.setTitle("Live-Eskalation")
        l.mode = .consentAudio
        let liveStarted = l.start(consentChannel: .chat)
        let lid = l.meeting?.id ?? ""
        captures.last?.mic.append(MeetingsSelfTest.speech(2), t: 0)
        l.append(source: .microphone, t0: 0, t1: 2, text: "Das bleibt jetzt in der Firma.")
        let liveShared = l.shareWithAgent()
        let liveBefore = await agentSees(l)
        l.setProfile(.point)
        let liveAfter = await agentSees(l)
        let liveRevoked: Bool = if case .revoked = l.agentShares.state(lid) { true } else { false }
        let liveJournal = l.archiveStore.meeting(lid)?.profile
        let privatLive = MeetingsController.audioDirectory(profile: .privat, meetingID: lid)
        let pointLive = MeetingsController.audioDirectory(profile: .point, meetingID: lid)
        let waits = l.protectionPending == "Geschützt, Audio zieht nach dem Stopp um" && FileManager.default.fileExists(atPath: privatLive.path)
        await l.stop()
        let wavs = ((try? FileManager.default.contentsOfDirectory(atPath: pointLive.appendingPathComponent("mic").path)) ?? []).filter { $0.hasSuffix(".wav") }
        let liveMoved = !FileManager.default.fileExists(atPath: privatLive.path) && !wavs.isEmpty
        let liveStd = ((try? TellDatabase.open(.standard, in: data).meeting(lid)) ?? nil) != nil
        let liveProt = ((try? TellDatabase.open(.protected, in: data).meeting(lid)) ?? nil) != nil
        report("Wave 1b · Privat → Firma live: Freigabe sofort widerrufen, tell-mcp sofort 0, Journal Firma; Audio zieht nach dem Stopp um, fertige Fassung nur in tell-protected.db",
               liveStarted && liveShared && liveBefore == 1 && liveAfter == 0 && liveRevoked && liveJournal == .point && waits
               && liveMoved && !liveStd && liveProt && l.protectionPending == nil,
               "Agent \(liveBefore)→\(liveAfter), widerrufen \(liveRevoked), wartet \(waits), umgezogen \(liveMoved) (\(wavs.count) WAV), tell.db \(liveStd), geschützt \(liveProt)")

        // P0-4: Löschen räumt Audio (jedes Profil), Agenten-Freigabe, Export und beide Datenbanken ab
        let d = make()
        let did = await finishedPrivat(d, title: "Zum Löschen") ?? ""
        _ = d.shareWithAgent()
        d.export()
        let exported: Bool = if case .done = d.exportState { true } else { false }
        let audio = MeetingsController.audioDirectory(profile: .privat, meetingID: did)
        try? FileManager.default.createDirectory(at: audio.appendingPathComponent("mic"), withIntermediateDirectories: true)
        try? Data([1, 2, 3]).write(to: audio.appendingPathComponent("mic/rec-x.wav"))
        guard let doomed = d.meeting else { report("Wave 1 · Meeting löschen: kein Meeting", false, ""); return }
        let seenDoomed = await agentSees(d)
        let deleted = d.delete(doomed)
        let closed = d.meeting == nil && d.screen == .list
        let seenGone = await agentSees(d)
        let bundles = ((try? FileManager.default.contentsOfDirectory(atPath: exports.path)) ?? []).filter { $0.hasSuffix("tm_\(did)") }
        let shareGone: Bool = if case .shared = d.agentShares.state(did) { false } else { true }
        let dbGone = ((try? d.meetingDatabase.meeting(did)) ?? nil) == nil
        report("Wave 1 · Meeting löschen entfernt Audio, Agenten-Freigabe, Export-Bundle, Journal und Datenbank",
               deleted && closed && seenDoomed == 1 && seenGone == 0
               && exported && !FileManager.default.fileExists(atPath: audio.path) && bundles.isEmpty && shareGone && dbGone
               && d.archiveStore.meeting(did) == nil && !MeetingID.isSafe("../x") && MeetingID.isSafe(did),
               "geschlossen \(closed), Agent \(seenDoomed)→\(seenGone), Export \(exported), Audio weg \(!FileManager.default.fileExists(atPath: audio.path)), Bundles \(bundles.count), Freigabe weg \(shareGone), DB weg \(dbGone)")

        // Ein Teilschritt scheitert (Audio-Ordner gesperrt): kein „gelöscht“, Meeting verschwindet aus der Liste, Neustart holt nach
        let fdel = make()
        let fid = await finishedPrivat(fdel, title: "Gesperrt") ?? ""
        let faudio = MeetingsController.audioDirectory(profile: .privat, meetingID: fid)
        try? FileManager.default.createDirectory(at: faudio.appendingPathComponent("mic"), withIntermediateDirectories: true)
        try? Data([9]).write(to: faudio.appendingPathComponent("mic/rec-y.wav"))
        let lockDir = faudio.deletingLastPathComponent()
        chmod(lockDir.path, 0o500)
        let partial = fdel.meeting.map { fdel.delete($0) } ?? true
        let hidden = !fdel.archive.contains { $0.id == fid }
        let honestProblem = fdel.problem?.hasPrefix("Meeting nicht vollständig gelöscht (Audio)") == true
        chmod(lockDir.path, 0o700)
        let relaunch = make()
        _ = relaunch.recoverAfterLaunch()
        let healedDelete = !FileManager.default.fileExists(atPath: faudio.path) && relaunch.cleanup.pending().isEmpty
            && relaunch.archiveStore.meeting(fid) == nil && !relaunch.archive.contains { $0.id == fid }
        report("Wave 1b · Löschen mit gescheitertem Teilschritt meldet das ehrlich, merkt es dauerhaft und der Neustart räumt fertig",
               !partial && hidden && honestProblem && healedDelete,
               "gemeldet „\(fdel.problem ?? "-")“, ausgeblendet \(hidden), nach Neustart sauber \(healedDelete)")

        // Sync meldet ein Standard-Meeting als gelöscht: dieselbe Aufräumarbeit; ein lokal geschütztes Meeting bleibt
        let sd = make()
        let sid = await finishedPrivat(sd, title: "Sync-Löschen") ?? ""
        _ = sd.shareWithAgent()
        sd.export()
        let saudio = MeetingsController.audioDirectory(profile: .privat, meetingID: sid)
        try? FileManager.default.createDirectory(at: saudio.appendingPathComponent("mic"), withIntermediateDirectories: true)
        // wie die Sync-Transaktion: erst dauerhaft merken, dann verliert `tell.db` die Zeile, danach die Nacharbeit
        try? sd.recordSyncDeletes([sid])
        _ = try? sd.meetingDatabase.removeStandardCopy(sid)
        sd.applySynced(upserted: [], deleted: [sid])
        let sBundles = ((try? FileManager.default.contentsOfDirectory(atPath: exports.path)) ?? []).filter { $0.hasSuffix("tm_\(sid)") }
        let sShare: Bool = if case .shared = sd.agentShares.state(sid) { false } else { true }
        let syncCleaned = sd.meeting == nil && sd.archiveStore.meeting(sid) == nil && !FileManager.default.fileExists(atPath: saudio.path)
            && sBundles.isEmpty && sShare
        let kept = make()
        let kid = await finishedPrivat(kept, title: "Lokal geschützt") ?? ""
        kept.setProfile(.point)
        kept.applySynced(upserted: [], deleted: [kid])
        let localKept = kept.archiveStore.meeting(kid)?.profile == .point
            && ((try? TellDatabase.open(.protected, in: data).meeting(kid)) ?? nil) != nil
        report("Wave 1b · Sync-Löschen räumt Freigabe, Audio, Export und Journal ab; lokal geschütztes Firmen-Meeting bleibt",
               syncCleaned && localKept, "aufgeräumt \(syncCleaned), Firma bleibt \(localKept)")

        func stdHas(_ id: String) -> Bool { ((try? TellDatabase.open(.standard, in: data).meeting(id)) ?? nil) != nil }
        func protHas(_ id: String) -> Bool { ((try? TellDatabase.open(.protected, in: data).meeting(id)) ?? nil) != nil }

        // Re-Check #1 · 2: Sync-Löschen in der Transaktion gemerkt, Absturz vor `applySynced`, Neustart spiegelt nichts zurück
        let cr = make()
        let crid = await finishedPrivat(cr, title: "Sync-Absturz") ?? ""
        let crRow = stdHas(crid)
        let recorded = (try? cr.recordSyncDeletes([crid])) != nil
        let rowGone = (try? cr.meetingDatabase.removeStandardCopy(crid)) == true   // Commit der Sync-Transaktion
        let crBoot = make()   // Absturz: `applySynced` lief nie
        _ = crBoot.recoverAfterLaunch()
        let noResurrection = !stdHas(crid) && crBoot.archiveStore.meeting(crid) == nil && !crBoot.archive.contains { $0.id == crid }
            && crBoot.cleanup.pending().isEmpty
        report("Wave 1c · Sync-Löschen ist vor dem Commit dauerhaft gemerkt: Absturz davor, Neustart löscht statt das Journal zurückzuspiegeln",
               crRow && recorded && rowGone && noResurrection,
               "Zeile vorher \(crRow), gemerkt \(recorded), nach Neustart weg \(noResurrection)")

        // Re-Check #1 · 3: POINT-Journal unlesbar + Sync-Löschen → tell-protected.db und Audio bleiben
        let up = make()
        let upid = await finishedPrivat(up, title: "Firma unlesbar") ?? ""
        up.setProfile(.point)
        let upAudio = MeetingsController.audioDirectory(profile: .point, meetingID: upid)
        try? FileManager.default.createDirectory(at: upAudio.appendingPathComponent("mic"), withIntermediateDirectories: true)
        try? Data([4]).write(to: upAudio.appendingPathComponent("mic/rec-p.wav"))
        try? Data("kaputt".utf8).write(to: up.archiveStore.url(upid))
        let unreadable = up.archiveStore.meeting(upid) == nil
        up.applySynced(upserted: [], deleted: [upid])
        let protKept = unreadable && protHas(upid) && FileManager.default.fileExists(atPath: upAudio.appendingPathComponent("mic/rec-p.wav").path)
            && FileManager.default.fileExists(atPath: up.archiveStore.url(upid).path)
        report("Wave 1c · Unlesbares Firmen-Journal + Sync-Löschen: tell-protected.db-Zeile, Audio und Journal-Datei bleiben",
               protKept, "unlesbar \(unreadable), geschützt \(protHas(upid)), Audio \(FileManager.default.fileExists(atPath: upAudio.path))")

        // Re-Check #1 · 4: Löschen während `stop()` noch erkennt → läuft danach, das Meeting wird nie zurückgeschrieben
        let rs = make()
        rs.newMeeting()
        rs.setProfile(.privat)
        rs.setTitle("Löschen im Stopp")
        _ = rs.start()
        let rsid = rs.meeting?.id ?? ""
        captures.last?.mic.append(MeetingsSelfTest.speech(3), t: 0)
        clock.advance(4)
        rs.transcribe = { _ in try await Task.sleep(nanoseconds: 30_000_000); return "Das wird gleich gelöscht." }
        let stopping = Task { await rs.stop() }
        var spins = 0
        while !rs.finishing && spins < 1_000 { await Task.yield(); spins += 1 }
        let duringStop = rs.finishing && !rs.isRecording
        let queuedDelete = rs.meeting.map { !rs.delete($0) } ?? false
        let notYet = rs.archiveStore.meeting(rsid) != nil
        await stopping.value
        let gone = rs.meeting == nil && !rs.finishing && rs.archiveStore.meeting(rsid) == nil && !stdHas(rsid)
            && !rs.archive.contains { $0.id == rsid } && rs.cleanup.pending().isEmpty
        report("Wave 1c · Löschen während stop() (drain): wird gemerkt, läuft nach dem Stopp und schreibt das Meeting nie zurück",
               duringStop && queuedDelete && notYet && gone,
               "im Stopp \(duringStop), gemerkt \(queuedDelete), danach weg \(gone)")

        // Re-Check #1 · 6: POINT-Schützen mit gescheitertem Journal offen → Start spiegelt das alte Privat-Journal nicht nach tell.db
        let es = make()
        let esid = await finishedPrivat(es, title: "Schutz offen") ?? ""
        let blocker = es.archiveStore.dir.appendingPathComponent(".\(esid).tmp", isDirectory: true)
        try? FileManager.default.createDirectory(at: blocker.appendingPathComponent("x"), withIntermediateDirectories: true)
        es.setProfile(.point)
        let stillPrivat = es.archiveStore.meeting(esid)?.profile == .privat
        let esBoot = make()
        _ = esBoot.recoverAfterLaunch()
        let heldBack = stillPrivat && !stdHas(esid) && protHas(esid)
        try? FileManager.default.removeItem(at: blocker)
        let esBoot2 = make()
        _ = esBoot2.recoverAfterLaunch()
        let settled = esBoot2.archiveStore.meeting(esid)?.profile == .point && !stdHas(esid) && protHas(esid)
            && esBoot2.cleanup.pending().isEmpty
        report("Wave 1c · Offenes Firmen-Schützen (Journal scheitert): Neustart spiegelt das alte Privat-Journal nicht zurück nach tell.db",
               heldBack && settled, "Journal noch Privat \(stillPrivat), tell.db frei \(!stdHas(esid)), danach Firma \(settled)")

        // P0-3: abgebrochene `.wav.part` unter audio/<profil>/<id>/{mic,system} wird beim Start zur WAV
        let crashed = MeetingsController.audioDirectory(profile: .kunde, meetingID: "crash1")
        var parts: [URL] = []
        for track in ["mic", "system"] {
            let dir = crashed.appendingPathComponent(track, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let part = dir.appendingPathComponent("rec-20261204-101500-abcd.wav.part")
            var bytes = WavWriter.data(samples: [])   // Kopf mit Länge 0 wie direkt nach dem Start
            bytes += [Int16](repeating: 500, count: 32_000).withUnsafeBufferPointer { Data(buffer: $0) }
            try? bytes.write(to: part)
            parts.append(part)
        }
        let healed = MeetingsController.recoverAudioOrphans()
        let playable = healed.allSatisfy { ((try? WavReader.read16kMono($0.path))?.count ?? 0) == 32_000 }
        report("Wave 1 · Absturz-Audio der Meetings (.wav.part in mic/system) wird beim Start zur abspielbaren WAV",
               healed.count == 2 && playable && parts.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) },
               "geheilt \(healed.count), abspielbar \(playable)")
    }
}
