import AppKit
import EventKit
import Foundation
import TellCore
import TellMeetings

/// Meetings in der App (headless): Sidebar, kein Autostart, Start nur auf Klick, Live-Transkript aus dem RAM,
/// Spur-Watchdog (P0 #1), Journal ≤ 5 s und Recovery (P0 #3), Profilbindung und keine Auto-Zwischenablage (P0 #9),
/// Export wie Granola. Keine Geräte: Aufnahme über die Attrappe, virtuelle Uhren, alles im Temp-Ordner.
@MainActor
enum MeetingsSelfTest {
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var t: Double
        init(_ t: Double) { self.t = t }
        var now: Double { lock.withLock { t } }
        func advance(_ d: Double) { lock.withLock { t += d } }
    }

    static func speech(_ s: Double) -> [Int16] { (0..<Int(s * 16_000)).map { Int16(sin(Double($0) * 0.07) * 0.2 * 32_767) } }
    static func zeros(_ s: Double) -> [Int16] { [Int16](repeating: 0, count: Int(s * 16_000)) }

    static func run(report: (String, Bool, String) -> Void) async {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-meetings-selftest-\(UUID().uuidString)", isDirectory: true)
        let old = ProcessInfo.processInfo.environment["SUPERWISPR_HOME"]
        setenv("SUPERWISPR_HOME", root.appendingPathComponent("home").path, 1)
        let suite = "tell.meetings.selftest.\(UUID().uuidString)"
        defer {
            if let old { setenv("SUPERWISPR_HOME", old, 1) } else { unsetenv("SUPERWISPR_HOME") }
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        let archive = root.appendingPathComponent("meetings", isDirectory: true)
        let keys = InMemoryJournalKey()   // Selftest fasst den echten Schlüsselbund nie an
        let clock = Clock(1_000)
        var captures: [MeetingsRenderer.FakeCapture] = []
        var wall = Date(timeIntervalSince1970: 1_796_400_000)
        nonisolated(unsafe) var transcribed = 0

        func make() -> MeetingsController {
            let m = MeetingsController(defaults: defaults)
            m.archiveStore = MeetingArchive(dir: archive, keys: keys)
            m.meetingDatabase = MeetingDatabase(directory: root.appendingPathComponent("data", isDirectory: true))
            m.enricher = ExtractiveEnricher()   // deterministisch, nie das Systemmodell im Selftest
            m.diskFree = { 50_000_000_000 }
            m.exportFolder = { root.appendingPathComponent("vault/02_reference/sources/tell-meetings", isDirectory: true) }
            m.ownerName = "Alex Muster"
            m.monotonic = { clock.now }
            m.now = { wall }
            m.recognitionReady = { true }
            m.makeCapture = { mic, sys in
                let c = MeetingsRenderer.FakeCapture(mic: mic, system: sys)
                captures.append(c)
                return c
            }
            m.transcribe = { pcm in
                transcribed += 1
                return pcm.count > 16_000 ? "Satz \(transcribed) mit genug Wörtern für den Test" : ""
            }
            return m
        }

        // 1) Sidebar (Tell 5.0, T6): Meetings an zweiter Stelle, ⌘2, nicht in den Einstellungen
        let idx = MainSection.allCases.firstIndex(of: .meetings).map { $0 + 1 }
        report("Meetings: zweiter Sidebar-Bereich zwischen Verlauf und Wörtern (⌘2), kein Einstellungs-Unterpunkt",
               MainSection.primary == [.history, .meetings, .words] && idx == 2 && !MainSection.meetings.isSettings
               && MainSection.meetings.title == "Meetings" && MainSection.meetings.symbol == "person.2",
               "⌘\(idx ?? 0) \(MainSection.primary.map(\.title))")

        // 2) Kein Autostart: Call-Erkennung zeigt nur den Hinweis
        let m = make()
        m.observe(processes: [(bundleID: "us.zoom.xos", runningInput: true)], selfBundleID: nil)
        let suggested = m.suggestion?.appName == "Zoom" && captures.isEmpty && !m.isRecording
        m.dismissSuggestion()
        m.observe(processes: [(bundleID: "us.zoom.xos", runningInput: true)], selfBundleID: nil)
        let staysDismissed = m.suggestion == nil
        m.observe(processes: [], selfBundleID: nil)
        m.observe(processes: [(bundleID: "us.zoom.xos", runningInput: true)], selfBundleID: nil)
        let comesBack = m.suggestion != nil
        m.observe(processes: [(bundleID: "de.lucaschweigmann.superwispr", runningInput: true)], selfBundleID: "de.lucaschweigmann.superwispr")
        report("Meetings § 201: Call-Erkennung zeigt nur „Call in Zoom“, öffnet nie Mikrofon/Systemaudio; × gilt bis zum Ende des Calls; Tell selbst zählt nie",
               suggested && staysDismissed && comesBack && m.suggestion == nil && captures.isEmpty && !m.isRecording,
               "suggested=\(suggested) dismissed=\(staysDismissed) back=\(comesBack) captures=\(captures.count)")

        // 2b) Kalender (D-019 E4): eine Minute vorher nur ein Hinweis mit Titel und Teilnehmern, nie ein Start
        await calendarChecks(make: make, captures: { captures.count }, wall: { wall }, setWall: { wall = $0 }, report: report)
        captures.removeAll()   // der Klick-Start aus dem Kalender-Test zählt nicht für die folgenden Prüfungen

        // 3) Ohne lokales Modell bleibt Start gesperrt (kein Online-Ersatz), „Mit Audio“ nur mit Einwilligung
        m.newMeeting()
        m.recognitionReady = { false }
        let blocked = !m.start() && captures.isEmpty && m.problem != nil
        m.recognitionReady = { true }
        m.mode = .consentAudio
        let noConsent = !m.start(consentChannel: nil) && captures.isEmpty && !m.isRecording
        report("Meetings: Start gesperrt ohne lokale Erkennung (P0 #9), „Mit Audio“ ohne Einwilligung verweigert, kein Gerät geöffnet",
               blocked && noConsent, "blocked=\(blocked) noConsent=\(noConsent)")

        // 4) Klick auf Starten (Nur Text, POINT): RAM-Senken mit Watchdog, Profil sofort im Journal gebunden
        m.mode = .memoryOnlyTranscript
        m.setProfile(.point)
        m.setTitle("")
        let started = m.start()
        let cap = captures.last
        let ramOnly = cap.map { unwrap($0.mic) is MemoryOnlyAudioBuffer && unwrap($0.system) is MemoryOnlyAudioBuffer && $0.mic is MeteredSink
            && ($0.mic as? MeteredSink)?.inner is MeetingLevelTap } ?? false
        let journaled = MeetingArchive(dir: archive, keys: keys).load().first { $0.id == m.meeting?.id }
        report("Meetings: Start nur per Klick, Nur Text = RAM-Puffer hinter Watchdog, Profil Firma ab Sekunde 0 im Journal",
               started && captures.count == 1 && cap?.started == 1 && ramOnly && journaled?.profile == .point && journaled?.endedAt == nil
               && m.savedThrough == 0,
               "started=\(started) ramOnly=\(ramOnly) journal=\(journaled?.profile.rawValue ?? "fehlt")")

        // 5) Profil nur strenger, Hinweistext wie ConsentNotice
        m.setProfile(.privat)
        report("Meetings: Profil während der Aufnahme nur strenger (Firma → Privat verweigert), Hinweis wie ConsentNotice",
               m.profile == .point && !m.canChoose(.privat) && m.noticeText == ConsentNotice.chatText(mode: .memoryOnlyTranscript, profile: .point)
               && m.noticeText.contains("nichts geht in eine Cloud"),
               m.profile.rawValue)

        // 6) Watchdog: Mikrofon liefert Nullen, Systemaudio gar nichts → beide < 3 s sichtbar, getrennt
        guard let cap else { report("Meetings: Attrappe fehlt", false, ""); return }
        var micNoticeAt: Double?, sysNoticeAt: Double?
        for step in 1...12 {
            cap.mic.append(zeros(0.25), t: Double(step) * 0.25)
            clock.advance(0.25)
            m.checkTracks()
            if micNoticeAt == nil, m.micHealth.isProblem { micNoticeAt = Double(step) * 0.25 }
            if sysNoticeAt == nil, m.systemHealth.isProblem { sysNoticeAt = Double(step) * 0.25 }
        }
        let micText = m.trackNotice?.text
        let zerosSeen = m.micHealth == .silent(since: 1_000, digitalZeros: true)
        var sysNoFrames = false
        if case .noFrames = m.systemHealth { sysNoFrames = true }
        // Erholung: 0,75 s echtes Signal auf beiden Spuren
        for step in 1...3 {
            cap.mic.append(speech(0.25), t: 3 + Double(step) * 0.25)
            cap.system.append(speech(0.25), t: 3 + Double(step) * 0.25)
            clock.advance(0.25)
        }
        m.checkTracks()
        report("Meetings Watchdog (P0 #1): Mikrofon-Nullen und fehlendes Systemaudio getrennt < 3 s sichtbar, Erholung nach 0,5 s Signal",
               (micNoticeAt ?? 9) < 3 && (sysNoticeAt ?? 9) < 3 && zerosSeen && sysNoFrames
               && micText == "Mikrofon liefert nur Stille" && m.micHealth == .ok && m.systemHealth == .ok && m.trackNotice == nil,
               "mic \(micNoticeAt ?? -1) s, system \(sysNoticeAt ?? -1) s, \(micText ?? "-")")

        // 7) Live-Transkript aus dem RAM: Stücke an Pausen, Du/Gegenüber, sortiert, Audio danach weg
        for sink in [cap.mic, cap.system] { (unwrap(sink) as? MemoryOnlyAudioBuffer)?.purge() }
        transcribed = 0
        cap.mic.append(speech(3) + zeros(0.5) + speech(1), t: 10)
        cap.system.append(speech(4) + zeros(0.5), t: 5)
        await m.drain(force: false)
        let roles = m.visibleSegments.map(\.role)
        let sorted = m.visibleSegments.map(\.t0) == m.visibleSegments.map(\.t0).sorted()
        report("Meetings Live-Transkript: Pausen-Stücke aus dem RAM erkannt, Call (5 s) vor Du (10 s), Rest wartet im RAM",
               m.visibleSegments.count == 2 && roles == [.them, .me] && sorted && m.transcribeCalls >= 2,
               "\(m.visibleSegments.map { "\($0.role.label)@\(Int($0.t0))" })")

        // 8) Journal ≤ 5 s (P0 #3): Notizen und Text landen ohne Stopp dauerhaft auf der Platte
        wall = wall.addingTimeInterval(34)
        _ = m.editorChanged([.init(id: nil, text: "Budget 50 Euro pro Stunde")])
        wall = wall.addingTimeInterval(43)
        _ = m.editorChanged([.init(id: m.noteIDs.first, text: "Budget 50 Euro pro Stunde"), .init(id: nil, text: "todo Flyer an Sam")])
        let dirty = m.unsavedAge >= 0
        try? await Task.sleep(for: .milliseconds(1_400))
        let onDisk = MeetingArchive(dir: archive, keys: keys).load().first { $0.id == m.meeting?.id }
        let notesOnDisk = onDisk?.notes.map(\.text) ?? []
        let anchors = onDisk?.notes.map(\.typedAtOffset) ?? []
        report("Meetings Journal (P0 #3): Notizen mit Zeitanker und Live-Text nach ≤ 5 s dauerhaft gesichert, „Gesichert bis“ läuft mit",
               dirty && notesOnDisk == ["Budget 50 Euro pro Stunde", "todo Flyer an Sam"] && anchors == [34, 77]
               && (onDisk?.segments.count ?? 0) == 2 && (m.savedThrough ?? 0) >= 77 && !m.saveFailed,
               "notes=\(notesOnDisk) anchors=\(anchors) saved=\(m.savedThrough ?? -1)")

        // 9) Kill während der Aufnahme: zweite App-Instanz stellt wieder her, Profil POINT bleibt, Export bleibt POINT
        let crashedID = m.meeting?.id ?? ""
        let other = make()
        let recovered = other.recoverAfterLaunch()
        let r = recovered.first { $0.id == crashedID }
        var recoveredExport = false
        if let r {
            let s = try? await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(r)
            let out = root.appendingPathComponent("recovered-export", isDirectory: true)
            if let s, let res = try? GranolaBundleExporter.export(r, summary: s, to: out),
               let data = try? Data(contentsOf: res.url.appendingPathComponent("note.json")),
               let text = String(data: data, encoding: .utf8) {
                let folder = MeetingPrivacyProfile.point.folderName
                recoveredExport = text.contains("\"name\" : \"\(folder)\"") || text.contains("\"name\": \"\(folder)\"")
            }
        }
        report("Meetings Recovery (P0 #3/#9): abgebrochenes Meeting kommt mit Ende, Lücken-Marke, Notizen und Profil Firma zurück, Export bleibt Firma",
               r != nil && r?.profile == .point && r?.endedAt != nil && r.map(MeetingArchive.isRecovered) == true
               && r?.notes.count == 2 && recoveredExport && other.archive.contains { $0.id == crashedID },
               "recovered=\(recovered.count) profile=\(r?.profile.rawValue ?? "-") export=\(recoveredExport)")

        // 10) Stopp: letzter Commit, Hybrid-Notizen mit Lucas Wortlaut, sprechender Titel, Export wie Granola
        wall = wall.addingTimeInterval(30)
        m.observe(processes: [(bundleID: "us.zoom.xos", runningInput: true)], selfBundleID: nil)
        let quietWhileRecording = m.suggestion == nil
        await m.stop()
        m.observe(processes: [(bundleID: "us.zoom.xos", runningInput: true)], selfBundleID: nil)
        let noRepeat = quietWhileRecording && m.suggestion == nil
        let final = MeetingArchive(dir: archive, keys: keys).load().first { $0.id == crashedID }
        let bullets = m.summary?.bullets.map(\.original) ?? []
        m.export()
        var bundleOK = false, again = false
        if case .done(let u) = m.exportState {
            let files = Set((try? FileManager.default.contentsOfDirectory(atPath: u.path)) ?? [])
            bundleOK = files.isSuperset(of: ["note.json", "metadata.md", "summary.md", "transcript.json", "transcript.md", "notes.md"])
                && u.path.contains("02_reference/sources/tell-meetings/") && u.lastPathComponent.hasSuffix(" -- tm_\(crashedID)")
            again = (try? GranolaBundleExporter.export(m.meeting!, summary: m.summary!, to: u.deletingLastPathComponent())) == .unchanged(u)
        }
        let micBuf = unwrap(cap.mic) as? MemoryOnlyAudioBuffer
        let micLeft = micBuf?.bufferedSeconds ?? -1
        report("Meetings Stopp: Audio im RAM verworfen, Ende gesichert, Notizen wörtlich als Gerüst, Titel nie leer, Export ins Vault-Bundle, zweiter Export idempotent, derselbe Call fragt danach nicht erneut",
               m.isFinished && cap.stopped == 1 && micLeft == 0 && final?.endedAt != nil && bullets == ["Budget 50 Euro pro Stunde", "todo Flyer an Sam"]
               && !(m.meeting?.title ?? "").isEmpty && bundleOK && again && noRepeat,
               "noRepeat=\(noRepeat) title=\(m.meeting?.title ?? "") bullets=\(bullets.count) bundle=\(bundleOK) again=\(again)")

        // 11) Nur Text schreibt nie Audio; Mit Audio nur mit Einwilligung in den Profil-Ordner (0600)
        let home = root.appendingPathComponent("home")
        let wavs = { ((try? FileManager.default.subpathsOfDirectory(atPath: home.path)) ?? []).filter { $0.hasSuffix(".wav") || $0.hasSuffix(".wav.part") } }
        let beforeAudio = wavs()
        let a = make()
        a.newMeeting()
        a.setProfile(.kunde)
        a.mode = .consentAudio
        let ok = a.start(consentChannel: .chat)
        captures.last?.mic.append(speech(1), t: 0)
        try? await Task.sleep(for: .milliseconds(1_200))
        await a.stop()
        let afterAudio = wavs()
        let consent = a.meeting?.consent
        let perms = afterAudio.compactMap { p -> Int? in
            (try? FileManager.default.attributesOfItem(atPath: home.appendingPathComponent(p).path)[.posixPermissions] as? NSNumber)?.intValue
        }
        report("Meetings Audio: Nur Text schreibt kein WAV; Mit Audio nur nach Einwilligung (Chat, Zeitpunkt) unter data/meetings/audio/kunde, Dateien 0600",
               beforeAudio.isEmpty && ok && consent?.by == .chat && consent?.givenAt != nil
               && !afterAudio.isEmpty && afterAudio.allSatisfy { $0.contains("data/meetings/audio/kunde/") } && perms.allSatisfy { $0 == 0o600 },
               "vorher \(beforeAudio.count), nachher \(afterAudio.count) \(afterAudio.prefix(2))")

        // 12) Quelltext: keine Netz-API, Zwischenablage nur per Klick auf „Hinweis kopieren“, keine Gedankenstriche
        sourceChecks(report)

        // 13) Info.plist: Systemaudio-Freigabe mit Begründung
        let script = SelfTestRepoRoot.app?.appendingPathComponent("build-app.sh")
        if let script, let text = try? String(contentsOf: script, encoding: .utf8) {
            report("Meetings Info.plist: NSAudioCaptureUsageDescription (Systemaudio) neben dem Mikrofon, Kalender-Freigabe mit lokaler Begründung",
                   text.contains("<key>NSAudioCaptureUsageDescription</key><string>") && text.contains("NSMicrophoneUsageDescription")
                   && text.contains("<key>NSCalendarsFullAccessUsageDescription</key><string>Nur wenn du „Termine vorschlagen“")
                   && text.contains("<key>NSCalendarsUsageDescription</key><string>"), "")
        } else {
            report("Meetings Info.plist: Prüfung übersprungen (Build-Skript nicht neben dem Build)", true, "")
        }

        // 14) Notiz-Spalte: Zeitmarken im Format mm:ss, Rolle je Spur, einheitliche Datenschutz-Sprache (U5)
        report("Meetings Anzeige: Zeitmarke 04:12 / 1:04:12, Sprecherwörter Du/Call/Raum, Profile Standard/Lokal (Kunde), Alt-Profil heißt Lokal",
               MeetingTime.label(252) == "04:12" && MeetingTime.label(3_852) == "1:04:12"
               && SpeakerRole.allCases.map(\.label) == ["Du", "Call", "Raum"]
               && MeetingsController.profiles.map(\.menuTitle) == ["Standard", "Lokal (Kunde)"] && MeetingPrivacyProfile.point.menuTitle == "Lokal",
               "")

        await phase3(report: report, make: make, archive: archive, keys: keys, root: root, clock: clock, captures: { captures })
        await document(report: report, make: make, archive: archive, root: root, clock: clock, captures: { captures })
    }

    /// Senken-Kette bis zum RAM-Puffer: Watchdog → Pegel → Puffer
    static func unwrap(_ s: any TrackSink) -> any TrackSink {
        var x = s
        if let m = x as? MeteredSink { x = m.inner }
        if let t = x as? MeetingLevelTap { x = t.inner }
        return x
    }

    /// Phase 3: Hot-Swap (P0 #2), verschlüsseltes Journal, Speicher-Wächter (P0 #8), Wichtiger Moment, Suche.
    static func phase3(report: (String, Bool, String) -> Void, make: () -> MeetingsController, archive: URL,
                       keys: InMemoryJournalKey, root: URL, clock: Clock, captures: () -> [MeetingsRenderer.FakeCapture]) async {
        // 15) Hot-Swap: Mikrofon fällt bei 5,0 s weg, Systemton läuft weiter, neues Gerät ab 7,25 s
        let h = make()
        h.newMeeting()
        h.setProfile(.privat)
        _ = h.start()
        guard let cap = captures().last else { report("Hot-Swap: Attrappe fehlt", false, ""); return }
        cap.mic.append(speech(4.5) + zeros(0.5), t: 0)
        cap.system.append(speech(4.5) + zeros(0.5), t: 0)
        clock.advance(5)
        h.handleRoute(CaptureRouteEvent(track: .microphone, phase: .lost, t: 5.0))
        // während der Lücke: nur das Gegenüber spricht, der Watchdog läuft weiter
        var noticeDuringGap: String?
        for step in 0..<9 {
            cap.system.append(speech(0.25), t: 5 + Double(step) * 0.25)
            clock.advance(0.25)
            h.checkTracks()
            if noticeDuringGap == nil { noticeDuringGap = h.trackNotice?.text }
        }
        cap.system.append(zeros(0.5), t: 7.25)
        let systemHealthy = h.systemHealth == .ok
        h.handleRoute(CaptureRouteEvent(track: .microphone, phase: .restored, t: 7.25, device: "MacBook Pro-Mikrofon"))
        // neues Gerät liefert in Echtzeit-Häppchen (wie der Audio-Callback), beide Spuren laufen
        for step in 0..<12 {
            let t = 7.25 + Double(step) * 0.25
            cap.mic.append(step < 10 ? speech(0.25) : zeros(0.25), t: t)
            cap.system.append(speech(0.25), t: t + 0.5)
            clock.advance(0.25)
            h.checkTracks()
        }
        await h.drain(force: false)
        let markers = h.meeting?.markers ?? []
        let gap = markers.first { $0.kind == .gap }
        let route = markers.first { $0.kind == .routeChange }
        let themInGap = h.visibleSegments.contains { $0.role == .them && $0.t0 < 7.25 && $0.t1 > 5.0 }
        let meAfter = h.visibleSegments.contains { $0.role == .me && $0.t0 >= 7.25 }
        h.commit()
        let onDisk = MeetingArchive(dir: archive, keys: keys).meeting(h.meeting?.id ?? "")
        report("Hot-Swap (P0 #2): Mikrofon weg bei 00:05, gleiche Sitzung läuft weiter, Gegenüber wird in der Lücke weiter transkribiert, neues Gerät ab 00:07, Lücke exakt 5,0 bis 7,25 s im Transkript und im Journal",
               noticeDuringGap == "Mikrofon getrennt, Tell verbindet das neue Gerät" && systemHealthy && gap?.t == 5.0
               && gap?.detail == "Mikrofon fehlt von 00:05 bis 00:07 (Gerätewechsel)" && route?.t == 7.25
               && route?.detail == "Mikrofon: MacBook Pro-Mikrofon" && themInGap && meAfter && h.reconnecting.isEmpty
               && h.trackNotice == nil && h.isRecording && cap.started == 1 && cap.stopped == 0 && onDisk?.markers.contains(where: { $0.kind == .gap }) == true
               && h.timelineMarkers.contains { $0.kind == .gap },
               "Hinweis „\(noticeDuringGap ?? "-")“, Lücke \(gap?.t ?? -1)…\(route?.t ?? -1) „\(gap?.detail ?? "-")“ / „\(route?.detail ?? "-")“, Gegenüber in Lücke \(themInGap), Du danach \(meAfter), System \(systemHealthy), danach „\(h.trackNotice?.text ?? "nichts")“, Journal \(onDisk != nil)")

        // 16) Wichtiger Moment: 1 Klick, sofort im Journal, Doppelklick zählt einmal, Agent-JSON mit Kontext
        clock.advance(1)
        let moment = h.markMoment()
        let double = h.markMoment()
        let journaled = MeetingArchive(dir: archive, keys: keys).meeting(h.meeting?.id ?? "")?.markers.filter { $0.kind == .highlight }.count
        let agent = h.meeting.map { MeetingAgentJSON.full($0, summary: nil, includeProtected: false) }
        let agentMoments = (agent?["highlights"] as? [[String: Any]])?.first
        report("Wichtiger Moment: ein Klick ohne Tastenkürzel setzt den Marker auf die Meeting-Zeit, sofort gesichert, Doppelklick zählt einmal, Agents bekommen ihn mit Transkript-Kontext",
               moment != nil && double == nil && journaled == 1 && h.lastMoment == moment?.t
               && (agentMoments?["context"] as? [[String: Any]])?.isEmpty == false && h.timelineMarkers.contains { $0.kind == .highlight },
               "t=\(moment?.t ?? -1) journal=\(journaled ?? -1)")
        await h.stop()

        // 17) Journal verschlüsselt: auf der Platte nur AES-GCM, fremder Schlüssel liest nichts, Klartext aus Phase 2 wird umgestellt
        let files = ((try? FileManager.default.contentsOfDirectory(at: archive, includingPropertiesForKeys: nil)) ?? []).filter { !$0.lastPathComponent.hasPrefix(".") }
        let sealedAll = !files.isEmpty && files.allSatisfy { f in
            f.pathExtension == "sealed" && ((try? Data(contentsOf: f)).map { JournalCipher.isSealed($0) && $0.range(of: Data("Budget".utf8)) == nil && $0.range(of: Data("Satz".utf8)) == nil } ?? false)
        }
        let stranger = MeetingArchive(dir: archive, keys: InMemoryJournalKey()).loadAll()
        var legacy = SyntheticMeeting.make(profile: .kunde); legacy.id = "legacy-phase2"
        try? MeetingArchive.encoder.encode(legacy).write(to: archive.appendingPathComponent("legacy-phase2.json"))
        let relaunch = make()
        _ = relaunch.recoverAfterLaunch()
        let migrated = !FileManager.default.fileExists(atPath: archive.appendingPathComponent("legacy-phase2.json").path)
            && relaunch.archive.contains { $0.id == "legacy-phase2" && $0.profile == .kunde }
        report("Journal verschlüsselt (AES-256-GCM, Schlüssel im Schlüsselbund): \(files.count) Dateien nur Chiffrat ohne Klartext, fremder Schlüssel liest 0, Phase-2-Klartext beim Start umgestellt",
               sealedAll && stranger.meetings.isEmpty && stranger.unreadable.count == files.count && migrated,
               "Dateien \(files.count), versiegelt \(sealedAll), fremd lesbar \(stranger.meetings.count), migriert \(migrated)")

        // 18) Speicher-Wächter: 1,9 GB warnt vor „Mit Audio“, unter Reserve kein Audio-Start, während der Aufnahme Audio anhalten, Text weiter
        nonisolated(unsafe) var free: Int64 = 1_900_000_000
        let d = make()
        d.diskFree = { free }
        d.newMeeting()
        d.setProfile(.privat)
        d.mode = .consentAudio
        let warnBefore = d.diskNotice?.text
        free = 150_000_000
        let blocked = !d.start(consentChannel: .chat) && (d.problem ?? "").contains("Zu wenig Speicher für Audio")
        free = 1_900_000_000
        let started = d.start(consentChannel: .chat)
        captures().last?.mic.append(speech(1), t: 0)
        free = 150_000_000
        d.checkDisk()
        captures().last?.mic.append(speech(2) + zeros(0.6), t: 1)
        clock.advance(3)
        await d.drain(force: false)
        let halted = d.audioHalted && d.meeting?.markers.contains { $0.kind == .gap && $0.detail.hasPrefix("Audio angehalten") } == true
        let textGoesOn = d.commit() && !(d.meeting?.segments.isEmpty ?? true)
        let urgent = d.diskNotice
        await d.stop()
        report("Speicher-Wächter (P0 #8): „Speicher knapp, noch 1,9 GB“ vor Mit Audio, unter Reserve kein Audio-Start, während der Aufnahme Audio angehalten und markiert, Text wird weiter gesichert",
               warnBefore == "Speicher knapp, noch 1,9 GB" && blocked && started && halted && textGoesOn && urgent?.urgent == true,
               "vorher „\(warnBefore ?? "-")“, gesperrt \(blocked), angehalten \(halted), Text \(textGoesOn), Zeile „\(urgent?.text ?? "-")“")

        // 19) Suche über alle Meetings: Notiz, Transkript und Moment, Klick öffnet das Meeting an der Stelle
        let s = make()
        s.reloadArchive()
        s.searchQuery = "satz"
        let r = s.searchResult
        let hit = r.hits.first { $0.field == .transcript }
        if let hit { s.open(hit) }
        s.searchQuery = "BUDGET pro stunde"
        let notes = s.searchResult.hits.filter { $0.field == .note }
        report("Suche „Alle Meetings durchsuchen“: Transkript-, Notiz- und Titeltreffer mit Zitat-Snippet (ohne Groß-/Kleinschreibung), Klick öffnet das Meeting mit markierter Stelle, Firma/Kunde lokal durchsuchbar",
               !r.hits.isEmpty && hit != nil && s.screen == .document && s.focusedSegment == hit?.refId && s.transcriptVisible
               && !notes.isEmpty && r.withheldMeetings == 0,
               "Treffer \(r.hits.count), Notizen \(notes.count), Fokus \(s.focusedSegment ?? "-")")

        // 20) POINT-Meeting komplett rund: vor Start Schloss + „Nur Text“, 1-Klick Hinweis kopiert & speichert Zeit+Kanal, gezielter Einzel-Export
        let p = make()
        p.newMeeting()
        p.setProfile(.point)
        p.setTitle("Synthetisches Firmen-Teammeeting")
        let preMetaOK = p.profileWords == "Lokal" && p.mode == .memoryOnlyTranscript && !p.canShareWithAgent
        let pb = NSPasteboard.withUniqueName()
        p.copyNotice(to: pb)
        let noticeCopied = (pb.string(forType: .string) ?? "").contains("kein Audio gespeichert")
            && (pb.string(forType: .string) ?? "").contains("nichts geht in eine Cloud")
        let pStarted = p.start()
        let pConsentOK = p.meeting?.consent.mode == .memoryOnlyTranscript && p.meeting?.consent.givenAt != nil
            && p.meeting?.consent.by == .chat && (p.meeting?.consent.noticeText ?? "").contains("kein Audio gespeichert")
        p.append(source: .microphone, t0: 0, t1: 4, text: "Wir prüfen die neue Kurseinteilung ab Montag.")
        _ = p.editorChanged([NoteParagraphs.Paragraph(id: nil, text: "Neue Kurseinteilung ab Montag")])
        await p.stop()
        await p.refreshSummary()
        p.export()
        let exportedURL: URL? = if case .done(let u) = p.exportState { u } else { nil }
        let bundleOK = exportedURL.map { u in
            ["note.json", "metadata.md", "summary.md", "transcript.json", "transcript.md", "notes.md"]
                .allSatisfy { FileManager.default.fileExists(atPath: u.appendingPathComponent($0).path) }
            && ((try? String(contentsOf: u.appendingPathComponent("transcript.md"), encoding: .utf8)) ?? "").contains("source: tell-meetings")
        } ?? false
        report("Firmen-Meeting komplett: vor Start „Lokal“ + Nur Text, 1-Klick-Hinweis (§ 201) protokolliert Zeit+Kanal, gezielter Einzel-Export ins Granola-Bundle",
               preMetaOK && noticeCopied && pStarted && pConsentOK && bundleOK,
               "meta=\(p.profileWords) hinweis=\(noticeCopied) einwilligung=\(pConsentOK) export=\(bundleOK)")
    }

    static let meetingFiles = ["MeetingsController.swift", "MeetingsViews.swift", "MeetingNotesEditor.swift", "MeetingHintPanel.swift",
                               "MeetingDocument.swift", "MeetingEvidence.swift", "MeetingDrawer.swift", "MeetingLevels.swift",
                               "LocalCalendarMonitor.swift"]
    /// Dateien des Dokuments: keine Rahmen um Belege, keine Kästen
    static let documentFiles = ["MeetingsViews.swift", "MeetingDocument.swift", "MeetingEvidence.swift", "MeetingDrawer.swift", "MeetingLevels.swift"]

    /// Kalender-Hinweis: Fenster [−5 min, +60 s], Titel und Teilnehmer, × je Termin, Call + Termin ein Hinweis, Start nur
    /// per Klick und mit Termin-Daten, danach kein zweiter Hinweis. Harte Invariante: `observe(events:)` öffnet nie ein Gerät.
    static func calendarChecks(make: () -> MeetingsController, captures: () -> Int, wall: () -> Date, setWall: (Date) -> Void,
                               report: (String, Bool, String) -> Void) async {
        let base = wall(), before = captures()
        let c = make()
        let jour = CalendarEventCandidate(id: "jf@1", title: "Jour fixe Fitness", start: base.addingTimeInterval(45),
                                          attendees: ["Lena Beispiel", "Sam Beispiel", "Jonas Muster"])
        let later = CalendarEventCandidate(id: "later@1", title: "Später", start: base.addingTimeInterval(61))
        let allDay = CalendarEventCandidate(id: "frei@1", title: "Urlaub", start: base.addingTimeInterval(30), isAllDay: true)
        c.observe(events: [later, allDay])
        let quietOutside = c.suggestion == nil
        c.observe(events: [jour, later, allDay])
        let hinted = c.suggestion?.event == jour && c.suggestion?.headline == "Termin: Jour fixe Fitness"
        c.observe(processes: [(bundleID: "us.zoom.xos", runningInput: true)], selfBundleID: nil)
        let merged = c.suggestion?.headline == "Jour fixe Fitness in Zoom" && c.suggestion?.event?.attendees == jour.attendees
        c.observe(processes: [], selfBundleID: nil)
        setWall(base.addingTimeInterval(45 + 4 * 60))
        c.observe(events: [jour])
        let stillDuring = c.suggestion?.event?.id == jour.id
        setWall(base.addingTimeInterval(45 + 5 * 60 + 1))
        c.observe(events: [jour])
        let goneAfter = c.suggestion == nil
        setWall(base)
        for _ in 0..<50 { c.observe(events: [jour, later]) }
        let noAutoStart = captures() == before && !c.isRecording && c.meeting == nil
        c.dismissSuggestion()
        c.observe(events: [jour])
        let dismissed = c.suggestion == nil
        report("Meetings Kalender (D-019 E4, § 201): 60 s vorher Hinweis mit Titel und Teilnehmern, außerhalb des Fensters still, ganztägig nie, × je Termin, 0 Autostart",
               quietOutside && hinted && merged && stillDuring && goneAfter && noAutoStart && dismissed,
               "außen=\(quietOutside) hinweis=\(hinted) call=\(merged) während=\(stillDuring) danach=\(goneAfter) auto=\(!noAutoStart) weg=\(dismissed)")

        // Start nur per Klick: Titel und Teilnehmer aus dem Termin, nach dem Stopp kein zweiter Hinweis für denselben Termin
        let d = make()
        d.observe(events: [jour])
        d.startFromSuggestion()
        let started = d.isRecording && captures() == before + 1 && d.meeting?.title == jour.title
            && d.meeting?.attendees.map(\.name) == ["Alex Muster"] + jour.attendees && d.meeting?.calendarEventTitle == jour.title
        await d.stop()
        d.observe(events: [jour])
        report("Meetings Kalender: „Notizen starten“ übernimmt Titel und Teilnehmer, danach meldet sich derselbe Termin nicht noch einmal",
               started && d.suggestion == nil && !d.isRecording, "titel=\(d.meeting?.title ?? "-") teilnehmer=\(d.meeting?.attendees.map(\.name) ?? [])")

        // EventKit-Abbild: echte `EKEvent`-Objekte, nie gespeichert (kein Kalenderzugriff, Lucas Kalender bleibt unberührt).
        // Prüft die Umsetzung Termin → Kandidat von `LocalCalendarMonitor` und den Weg bis zum Hinweis; Zugriffsstatus nur gelesen.
        let t = wall(), store = EKEventStore(), n = captures()
        func event(_ title: String?, in s: TimeInterval, allDay: Bool = false) -> EKEvent {
            let e = EKEvent(eventStore: store)
            e.title = title; e.startDate = t.addingTimeInterval(s); e.endDate = t.addingTimeInterval(s + 1_800); e.isAllDay = allDay
            return e
        }
        let jourEK = LocalCalendarMonitor.candidate(event("  Jour fixe  ", in: 45))
        let blankEK = LocalCalendarMonitor.candidate(event(" ", in: 55))
        let freeEK = LocalCalendarMonitor.candidate(event("Urlaub", in: 30, allDay: true))
        let e = make()
        e.observe(events: [freeEK, blankEK, jourEK])
        let access = LocalCalendarMonitor.currentAccess()
        report("Meetings Kalender (EventKit-Abbild): EKEvent → Kandidat (Titel getrimmt, leerer Titel „Termin“, ganztägig erkannt, ID je Vorkommen), Hinweis zum nächsten Termin, ganztägig nie, 0 Autostart",
               jourEK.title == "Jour fixe" && blankEK.title == "Termin" && freeEK.isAllDay && !jourEK.isAllDay
               && jourEK.id.hasSuffix("@\(Int(t.addingTimeInterval(45).timeIntervalSince1970))") && jourEK.id != blankEK.id
               && e.suggestion?.event?.title == "Jour fixe" && !e.isRecording && e.meeting == nil && captures() == n,
               "zugriff=\(access) hinweis=\(e.suggestion?.headline ?? "-") ids=\(jourEK.id != blankEK.id)")
    }

    static func sourceChecks(_ report: (String, Bool, String) -> Void) {
        guard let dir = Tell40SelfTest.sourceDirectory else {
            report("Meetings Quelltext: übersprungen (keine Quellen neben dem Build)", true, ""); return
        }
        var all = ""
        var read = 0
        for f in meetingFiles {
            if let t = try? String(contentsOf: dir.appendingPathComponent(f), encoding: .utf8) { all += t; read += 1 }
        }
        let network = ["URLSession", "NWConnection", "URLRequest", "CFStream", "Network"].filter { all.contains("import \($0)") || all.contains("\($0)(") }
        let pasteWrites = all.components(separatedBy: "setString(").count - 1
        let dashes = all.filter { $0 == "\u{2014}" || $0 == "\u{2013}" }.count
        let sending = ["NSSharingService", "MFMailCompose", "SMTP", "sendMail", "NSAppleScript"].filter { all.contains($0) }
        report("Meetings Quelltext (P0 #9, T8): keine Netz-API, kein Mail-Versand (nur mailto-Entwurf), genau drei Zwischenablage-Stellen (Hinweis kopieren, Video-Einwilligungs-Hinweis kopieren, Follow-up kopieren, nur per Klick), 0 Gedankenstriche",
               read == meetingFiles.count && network.isEmpty && sending.isEmpty && pasteWrites == 3 && dashes == 0
               && all.contains("NSWorkspace.shared.open($0)"),
               "Dateien \(read)/\(meetingFiles.count), Netz \(network), Versand \(sending), setString \(pasteWrites), Striche \(dashes)")
        // Kalender: kein Startpfad, Systemdialog nur aus `requestAccess` (Klick), nie beim Start der App
        let cal = (try? String(contentsOf: dir.appendingPathComponent("LocalCalendarMonitor.swift"), encoding: .utf8)) ?? ""
        let calStarts = ["meetings.start(", "startFromSuggestion", "DualTrackCapture", "AVAudio"].filter { cal.contains($0) }
        let prompts = cal.components(separatedBy: "requestFullAccessToEvents").count - 1
        report("Meetings Kalender Quelltext (§ 201): LocalCalendarMonitor kennt keinen Start und kein Audio, fragt nur in requestAccess nach dem Kalender",
               !cal.isEmpty && calStarts.isEmpty && prompts == 1 && cal.contains("guard access == .granted"), "Start \(calStarts), Dialoge \(prompts)")
        var doc = ""
        for f in documentFiles { doc += (try? String(contentsOf: dir.appendingPathComponent(f), encoding: .utf8)) ?? "" }
        let frames = ["strokeBorder", ".stroke(", "overlay(Capsule", "TellCard", "TellSection("].filter { doc.contains($0) }
        let old = ["Nur Text (RAM)", "Gegenüber\"", "RecordingClock", "EvidenceChip"].filter { doc.contains($0) }
        report("Meeting-Dokument (T4/T5): 0 Rahmen und Kästen um Belege und Abschnitte, kein „Nur Text (RAM)“, keine zweite Uhr, keine Beleg-Pillen",
               !doc.isEmpty && frames.isEmpty && old.isEmpty, "Rahmen \(frames), Altlasten \(old)")
    }
}
