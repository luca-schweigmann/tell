#if DEBUG || TELL_DEV
import AppKit
import SwiftUI
import TellClips
import TellCore
import TellMeetings

/// `SuperWispr --render-meetings <ordner>`: Meetings-Ansicht offscreen in 2× (hell und dunkel), mit einem erfundenen
/// Beispiel-Meeting (keine echten Personen). Aufnahme läuft über eine Attrappe: kein Mikrofon, kein Systemaudio,
/// kein Schreiben außerhalb eines temporären Ordners.
@MainActor
enum MeetingsRenderer {
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var t: Double
        init(_ t: Double) { self.t = t }
        var now: Double { lock.withLock { t } }
        func advance(_ d: Double) { lock.withLock { t += d } }
    }

    /// Attrappe statt `DualTrackCapture`: zählt Starts, öffnet kein Gerät
    final class FakeCapture: MeetingCapture {
        var started = 0, stopped = 0
        let mic: any TrackSink, system: any TrackSink
        init(mic: any TrackSink, system: any TrackSink) { self.mic = mic; self.system = system }
        func start(session: MeetingSessionState) throws {
            guard session.isRecording else { throw MeetingSessionState.StartError.consentMissing }
            started += 1
        }
        func stop() { stopped += 1 }
        var markers: [TimelineMarker] { [] }
        var onRouteEvent: (@Sendable (CaptureRouteEvent) -> Void)?
    }

    @MainActor final class Box<T> { var value: T?; init() {} }

    /// Async-Vorbereitung aus synchronem Code abwarten (Hauptlauf bleibt frei für SwiftUI und Tasks)
    static func wait<T>(_ work: @escaping @MainActor () async -> T) -> T {
        let box = Box<T>()
        Task { @MainActor in box.value = await work() }
        while box.value == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return box.value!
    }

    static let start = Date(timeIntervalSince1970: 1_796_400_000)

    static let defaultsSuite = "tell.meetings.render"
    /// Render schreibt nur in einen Temp-Ordner, nie in den Schlüsselbund
    static let renderKeys = InMemoryJournalKey()
    static var lastCapture: FakeCapture?

    /// Controller mit Attrappe, virtueller Uhr, eigenen Defaults und Archiv im Temp-Ordner
    static func controller(_ m: MeetingsController, archive: URL) {
        m.defaults = UserDefaults(suiteName: defaultsSuite) ?? .standard
        m.archiveStore = MeetingArchive(dir: archive, keys: renderKeys)
        m.meetingDatabase = MeetingDatabase(directory: archive.appendingPathComponent("data", isDirectory: true))
        m.enricher = ExtractiveEnricher()
        m.diskFree = { 48_000_000_000 }
        m.exportFolder = { archive.appendingPathComponent("export", isDirectory: true) }
        m.ownerName = SyntheticMeeting.owner.name
        m.monotonic = { 1_000 }
        m.recognitionReady = { true }
        m.makeCapture = { let c = FakeCapture(mic: $0, system: $1); lastCapture = c; return c }
        m.now = { start }
    }

    static func typeNote(_ m: MeetingsController, _ lines: [String], at seconds: Double) {
        m.now = { start.addingTimeInterval(seconds) }
        var paragraphs = m.noteIDs.compactMap { id in m.noteStamps[id].map { NoteParagraphs.Paragraph(id: id, text: $0.text) } }
        paragraphs.append(contentsOf: lines.map { NoteParagraphs.Paragraph(id: nil, text: $0) })
        _ = m.editorChanged(paragraphs)
    }

    static func feed(_ m: MeetingsController, upTo t: Double) {
        for s in SyntheticMeeting.make().segments where s.t1 <= t {
            m.append(source: s.source, t0: s.t0, t1: s.t1, text: s.text)
        }
    }

    /// Aktives Meeting bei Minute 1:32: drei Notizen mit Zeitmarke, Live-Transkript rechts
    static func active(_ state: AppState, archive: URL) {
        let m = state.meetings
        controller(m, archive: archive)
        m.newMeeting()
        m.setProfile(.point)
        m.setTitle("Yoga-Kurs Planung mit Sam")
        m.mode = .memoryOnlyTranscript
        m.start()
        feed(m, upTo: 90)
        typeNote(m, ["Budget Yoga-Kurs"], at: 34)
        typeNote(m, ["Start 12. Januar, 1.500 € Einnahmen"], at: 77)
        typeNote(m, ["todo Flyer-Entwurf an Sam"], at: 90)
        // „Marker“ beim Starttermin
        m.now = { start.addingTimeInterval(64) }
        m.markMoment()
        // erster echter Ton: das Signet wird lebendig
        lastCapture?.mic.append((0..<8_000).map { Int16(sin(Double($0) * 0.07) * 6_000) }, t: 91)
        m.checkTracks()
        m.now = { start.addingTimeInterval(91) }
        m.commit()
        m.now = { start.addingTimeInterval(92) }
        // beide Spuren mit Ton: die Mini-Pegel im Kopf zeigen echten Pegel
        m.micLevel.record(rms: 0.035, now: 1_000)
        m.systemLevel.record(rms: 0.09, now: 1_000)
        m.screen = .document
    }

    /// Dasselbe Meeting in der Pause, das Transkript zeigt die Pausenmarke
    static func paused(_ state: AppState, archive: URL) {
        active(state, archive: archive)
        wait { await state.meetings.pause() }
        state.meetings.drawer = .transcript
    }

    /// Call-Spur bleibt 21 s stumm, obwohl ein Call läuft: `Call` orange, Metazeile „Call-Ton kommt nicht an“
    static func callSilent(_ state: AppState, archive: URL) {
        let m = state.meetings
        controller(m, archive: archive)
        let clock = Clock(1_000)
        m.monotonic = { clock.now }
        m.callAudioExpected = { true }
        m.newMeeting()
        m.setProfile(.point)
        m.setTitle("Yoga-Kurs Planung mit Sam")
        m.start()
        feed(m, upTo: 40)
        typeNote(m, ["Budget Yoga-Kurs"], at: 34)
        for step in 1...84 {
            lastCapture?.mic.append((0..<4_000).map { Int16(sin(Double($0) * 0.07) * 6_000) }, t: Double(step) * 0.25)
            clock.advance(0.25)
            m.checkTracks()
        }
        m.micLevel.record(rms: 0.035, now: clock.now)
        m.now = { start.addingTimeInterval(41) }
        m.commit()
        m.screen = .document
    }

    /// Beispiel-Meeting mit Sam (erfunden), fertig und mit Teilnehmern
    static func openFinished(_ m: MeetingsController, archive: URL) {
        controller(m, archive: archive)
        m.agentShares = AgentShareStore(url: archive.appendingPathComponent("agent-shares.json"))
        var meeting = SyntheticMeeting.make(profile: .point)
        meeting.title = "Yoga-Kurs Planung mit Sam"
        meeting.attendees = [SyntheticMeeting.owner, Attendee(name: "Sam Beispiel", email: "sam@example.com")]
        m.open(meeting)
        m.selectTab(.enhanced)
        _ = wait { await m.refreshSummary(); return true }
        m.screen = .document
    }

    /// Ergänzte Notizen, die Zahl „1.500 €“ angeklickt: Karte mit Originalsatz, oben `Follow-up`
    static func evidence(_ state: AppState, archive: URL) {
        let m = state.meetings
        openFinished(m, archive: archive)
        guard let s = m.summary else { return }
        let model = MeetingNotesModel.make(s, meeting: m.meeting)
        if let row = model.rows.first(where: { $0.kind != .note && $0.links.contains { $0.text.contains("1.500") } }),
           let link = row.links.first(where: { $0.text.contains("1.500") }) {
            m.showEvidence(link.evidence, anchor: row.id, number: link.text)
        }
    }

    /// Follow-up-Entwurf in der Schublade
    static func followUpDraft(_ state: AppState, archive: URL) {
        let m = state.meetings
        openFinished(m, archive: archive)
        _ = wait { await m.showFollowUp(); return true }
    }

    /// Transkript offen, Beleg des Beschlusses markiert
    static func transcriptOpen(_ state: AppState, archive: URL) {
        let m = state.meetings
        openFinished(m, archive: archive)
        if let e = m.summary?.bullets.flatMap(\.claims).first(where: { $0.kind == .decision })?.evidence.first { m.reveal(e.segmentId) }
    }

    /// Fertiges Meeting: ergänzte Notizen mit Belegen, To-dos, Nicht notiert, Export-Knopf
    static func finished(_ state: AppState, archive: URL) {
        let m = state.meetings
        controller(m, archive: archive)
        m.newMeeting()
        m.setProfile(.point)
        m.setTitle("Yoga-Kurs Planung mit Sam")
        m.start()
        feed(m, upTo: 400)
        typeNote(m, ["Budget Yoga-Kurs"], at: 34)
        typeNote(m, ["Start 12. Januar, 1.500 € Einnahmen"], at: 77)
        typeNote(m, ["todo Flyer-Entwurf an Sam"], at: 90)
        typeNote(m, ["Hallenmiete bleibt gleich"], at: 600)
        m.now = { start.addingTimeInterval(610) }
        wait { await m.stop() }
        m.selectTab(.enhanced)
        _ = wait { await m.refreshSummary(); return true }
        // Beleg des Beschlusses angeklickt: Stelle im Transkript markiert
        if let e = m.summary?.bullets.flatMap(\.claims).first(where: { $0.kind == .decision })?.evidence.first { m.reveal(e.segmentId) }
        m.screen = .document
    }

    /// Übersicht mit Call-Hinweis und vier vergangenen Meetings
    static func list(_ state: AppState, archive: URL) {
        let m = state.meetings
        controller(m, archive: archive)
        let store = MeetingArchive(dir: archive, keys: renderKeys)
        let owner = SyntheticMeeting.owner
        let now = Date()
        let samples: [(String, MeetingPrivacyProfile, Double, Double)] = [
            ("Yoga-Kurs Planung mit Sam", .point, -3_600, 2_220),
            ("Website-Relaunch Abstimmung", .kunde, -26 * 3_600, 1_560),
            ("Jour fixe Trainerteam", .point, -3 * 86_400, 2_700),
            ("Podcast Folge 12 Vorbesprechung", .privat, -6 * 86_400, 960),
        ]
        for (i, s) in samples.enumerated() {
            let startDate = now.addingTimeInterval(s.2)
            store.save(Meeting(id: "render\(i)", title: s.0, startedAt: startDate, endedAt: startDate.addingTimeInterval(s.3),
                               profile: s.1, consent: .memoryOnly, owner: owner, attendees: [owner]))
        }
        m.reloadArchive()
        m.observe(processes: [(bundleID: "us.zoom.xos", runningInput: true)], selfBundleID: nil)
        m.screen = .list
    }

    /// Übersicht mit Suche „budget“: Treffer aus Notizen, Moment und Transkript über mehrere Meetings
    static func search(_ state: AppState, archive: URL) {
        let m = state.meetings
        controller(m, archive: archive)
        let store = MeetingArchive(dir: archive, keys: renderKeys)
        let now = Date()
        var a = SyntheticMeeting.make(profile: .point)
        a.id = "render-a"; a.title = "Yoga-Kurs Planung mit Sam"; a.startedAt = now.addingTimeInterval(-3_600); a.endedAt = a.startedAt.addingTimeInterval(610)
        a.markers.append(TimelineMarker(kind: .highlight, t: 64, detail: "Budget steht"))
        var b = SyntheticMeeting.make(profile: .kunde)
        b.id = "render-b"; b.title = "Website-Relaunch Abstimmung"; b.startedAt = now.addingTimeInterval(-26 * 3_600); b.endedAt = b.startedAt.addingTimeInterval(1_560)
        b.notes = [MeetingNote(id: "n1", text: "Budget für Fotos klären", typedAtOffset: 312)]
        b.segments = [TranscriptSegment(id: "s01", source: .system(process: nil),
                                        attribution: SpeakerAttribution(speakerId: "system-A", label: "Gegenüber", status: .unknown, evidence: "Systemaudio"),
                                        t0: 298, t1: 306, text: "Für die neuen Fotos haben wir ein Budget von 2.000 Euro eingeplant.")]
        var c = SyntheticMeeting.make(profile: .privat)
        c.id = "render-c"; c.title = "Podcast Folge 12 Vorbesprechung"; c.startedAt = now.addingTimeInterval(-6 * 86_400); c.endedAt = c.startedAt.addingTimeInterval(960)
        c.notes = [MeetingNote(id: "n1", text: "Gästeliste", typedAtOffset: 30)]
        c.segments = []
        for x in [a, b, c] { store.save(x) }
        m.reloadArchive()
        m.searchQuery = "budget"
        m.screen = .list
    }

    /// Gerätewechsel mitten im Meeting: AirPods weg bei 00:47, MacBook-Mikrofon ab 00:49, Gegenüber lief durch
    static func hotSwap(_ state: AppState, archive: URL) {
        let m = state.meetings
        controller(m, archive: archive)
        m.newMeeting()
        m.setProfile(.privat)
        m.setTitle("Yoga-Kurs Planung mit Sam")
        m.start()
        lastCapture?.mic.append((0..<8_000).map { Int16(sin(Double($0) * 0.07) * 6_000) }, t: 1)
        feed(m, upTo: 66)
        typeNote(m, ["Budget Yoga-Kurs"], at: 34)
        m.handleRoute(CaptureRouteEvent(track: .microphone, phase: .lost, t: 47.2))
        m.handleRoute(CaptureRouteEvent(track: .microphone, phase: .restored, t: 49.6, device: "MacBook Pro-Mikrofon"))
        m.handleRoute(CaptureRouteEvent(track: .microphone, phase: .lost, t: 70.4))
        m.checkTracks()
        m.now = { start.addingTimeInterval(72) }
        m.commit()
        m.screen = .document
    }

    /// Vor dem Start: Profil, Modus, Hinweis kopieren, leeres Notizfeld
    static func ready(_ state: AppState, archive: URL) {
        let m = state.meetings
        controller(m, archive: archive)
        m.newMeeting()
        m.setProfile(.point)
        m.screen = .document
    }


    // MARK: Meeting-Video (opt-in): Schalter, REC VIDEO, Fenster-Wahl, Karte im fertigen Meeting

    /// Controller mit synthetischer Bildquelle: echter Recorder und `ClipWriter`, aber kein Fenster und keine Freigabe nötig
    static func videoController(_ state: AppState, archive: URL, windows: [CallWindowCandidate]) -> MeetingsController {
        let m = state.meetings
        controller(m, archive: archive)
        m.now = Date.init
        m.monotonic = { ProcessInfo.processInfo.systemUptime }
        m.agentShares = AgentShareStore(url: archive.appendingPathComponent("agent-shares.json"))
        m.clipStore = ClipStore(root: archive.appendingPathComponent("Clips", isDirectory: true), keys: renderKeys)
        m.listVideoWindows = { windows }
        m.makeVideoRecorder = { dir, w, mic, sys in
            try MeetingVideoRecorder(directory: dir, window: w, tapMic: mic, tapSystem: sys, source: MeetingVideoE2EProbe.SyntheticWindowSource())
        }
        return m
    }

    static let zoomWindow = CallWindowCandidate(windowID: 1, bundleID: "us.zoom.xos", appName: "Zoom", title: "Zoom Meeting", width: 1280, height: 720)

    @discardableResult
    static func pollUntil(_ seconds: Double = 8, _ cond: @escaping @MainActor () -> Bool) -> Bool {
        wait {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end, !cond() { try? await Task.sleep(for: .milliseconds(50)) }
            return cond()
        }
    }

    /// Alle Video-Bilder (hell und dunkel) nach `dir`. Schreibt nur in `tmp` (eigenes `SUPERWISPR_HOME`).
    static func renderVideo(dir: URL, tmp: URL) -> Bool {
        let home = tmp.appendingPathComponent("home", isDirectory: true)
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let previous = ProcessInfo.processInfo.environment["SUPERWISPR_HOME"]
        setenv("SUPERWISPR_HOME", home.path, 1)
        defer { if let previous { setenv("SUPERWISPR_HOME", previous, 1) } else { unsetenv("SUPERWISPR_HOME") } }
        var ok = true
        func shoot(_ name: String, _ state: AppState) {
            for dark in [false, true] {
                let url = dir.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png")
                let data = SettingsRenderer.snapshot(MeetingsPane(state: state, meetings: state.meetings), size: MeetingLayout.window, dark: dark,
                                                     styleMask: MainWindowController.styleMask, style: MainWindowController.style)
                let done = data.map { (try? $0.write(to: url)) != nil } ?? false
                print("\(done ? "OK" : "FEHLER") \(url.path)")
                ok = ok && done
            }
        }
        func fresh(_ n: String, windows: [CallWindowCandidate] = [zoomWindow]) -> (AppState, MeetingsController) {
            let state = SettingsRenderer.sampleState()
            state.previewMeetings = true
            state.mainSection = .meetings
            let m = videoController(state, archive: tmp.appendingPathComponent(n, isDirectory: true), windows: windows)
            return (state, m)
        }
        // 1 vor dem Start: Opt-in an, Einwilligungs-Hinweis kopieren
        do {
            let (state, m) = fresh("bereit")
            m.newMeeting(); m.setProfile(.privat); m.setVideoOptIn(true); m.screen = .document
            shoot("meeting-video-bereit", state)
        }
        // 1b gesperrt in POINT/Lokal
        do {
            let (state, m) = fresh("gesperrt")
            m.newMeeting(); m.setProfile(.point); m.setVideoOptIn(true); m.screen = .document
            shoot("meeting-video-gesperrt", state)
        }
        // 2 Aufnahme läuft: permanente rote Anzeige REC VIDEO
        do {
            let (state, m) = fresh("aktiv")
            m.newMeeting(); m.setProfile(.privat); m.setTitle("Testimonial-Gespräch mit Sam"); m.setVideoOptIn(true)
            _ = m.start(consentChannel: .chat)
            pollUntil { m.videoState.isRecording }
            m.monotonic = { 1_000 }   // ab hier feste Uhr: kein Wächter-Hinweis im Standbild
            feed(m, upTo: 90)
            typeNote(m, ["Zitat für die Website: Kurs hat mir geholfen"], at: 40)
            lastCapture?.mic.append((0..<8_000).map { Int16(sin(Double($0) * 0.07) * 6_000) }, t: 91)
            m.micLevel.record(rms: 0.035, now: m.monotonic()); m.systemLevel.record(rms: 0.09, now: m.monotonic())
            m.screen = .document
            shoot("meeting-video-aktiv", state)
            wait { await m.stop(summarize: false); return true }
        }
        // 3 mehrdeutig: Fenster wählen
        do {
            let chrome1 = CallWindowCandidate(windowID: 11, bundleID: "com.google.Chrome", appName: "Chrome", title: "Posteingang", width: 1400, height: 900)
            let chrome2 = CallWindowCandidate(windowID: 12, bundleID: "com.google.Chrome", appName: "Chrome", title: "Angebot Yoga-Kurs", width: 1400, height: 900)
            let (state, m) = fresh("waehlen", windows: [chrome1, chrome2])
            m.newMeeting(); m.setProfile(.privat); m.setVideoOptIn(true)
            _ = m.start(consentChannel: .verbal)
            pollUntil { m.videoState == .needsWindow }
            m.screen = .document
            shoot("meeting-video-fenster-waehlen", state)
            wait { await m.stop(summarize: false); return true }
        }
        // 4 fertig: Karte mit Größe, Ablauf, In TellClips öffnen, Video jetzt löschen (Standard) und gesperrt (nachträglich Lokal)
        for locked in [false, true] {
            let (state, m) = fresh(locked ? "fertig-gesperrt" : "fertig")
            m.newMeeting(); m.setProfile(.privat); m.setTitle("Testimonial-Gespräch mit Sam"); m.setVideoOptIn(true)
            _ = m.start(consentChannel: .chat)
            pollUntil { m.videoState.isRecording }
            feed(m, upTo: 120)
            wait {
                for step in 0..<20 {
                    lastCapture?.mic.append((0..<4_000).map { Int16(sin(Double($0) * 0.07) * 6_000) }, t: Double(step) * 0.25)
                    try? await Task.sleep(for: .milliseconds(250))
                }
                await m.stop(summarize: false)
                return true
            }
            m.selectTab(.enhanced)
            if locked { m.setProfile(.point) }
            m.refreshAudioState()
            m.screen = .document
            shoot(locked ? "meeting-video-fertig-gesperrt" : "meeting-video-fertig", state)
        }
        return ok
    }

    static func run(dir path: String) -> Int32 {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let dir = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-meetings-render-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsSuite) }
        var ok = true
        let jobs: [(String, (AppState, URL) -> Void)] = [
            ("01-aktives-meeting", active), ("01-pausiertes-meeting", paused), ("02-ergaenzte-notizen", finished), ("03-uebersicht", list), ("03-uebersicht-suche", search),
            ("03-leer", { state, url in
                controller(state.meetings, archive: url)
                state.meetings.screen = .list
            }),
            ("04-langer-titel", { state, url in
                ready(state, archive: url)
                state.meetings.setTitle("Projektbesprechung zur Einführung der neuen Software an allen Standorten im kommenden Frühjahr")
            }),
            ("04-bereit", ready), ("06-geraetewechsel", hotSwap),
        ]
        for (name, setup) in jobs {
            for dark in [false, true] {
                let state = SettingsRenderer.sampleState()
                state.previewMeetings = true
                state.mainSection = .meetings
                setup(state, tmp.appendingPathComponent("\(name)-\(dark)", isDirectory: true))
                let url = dir.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png")
                let data = SettingsRenderer.snapshot(MainRootView(state: state, settings: state.settings),
                                                     size: SettingsRenderer.windowSize, dark: dark,
                                                     styleMask: MainWindowController.styleMask, style: MainWindowController.style)
                let done = data.map { (try? $0.write(to: url)) != nil } ?? false
                print("\(done ? "OK" : "FEHLER") \(url.path)")
                ok = ok && done
            }
        }
        // Kopf gemessen (Haupt-Thread): genau Kopfzeile + Metazeile, in jedem Zustand gleich hoch
        for (name, setup) in [("bereit", ready), ("aktiv", active), ("fertig", evidence)] as [(String, (AppState, URL) -> Void)] {
            let state = SettingsRenderer.sampleState()
            state.previewMeetings = true
            setup(state, tmp.appendingPathComponent("kopf-\(name)", isDirectory: true))
            let host = NSHostingView(rootView: MeetingHeaderView(state: state, meetings: state.meetings, askConsent: .constant(false))
                .frame(width: MeetingLayout.columnMax))
            let h = host.fittingSize.height
            let fits = abs(h - MeetingHeaderView.height) < 1
            print("\(fits ? "OK" : "FEHLER") Kopf \(name): \(Int(h)) pt (Kopfzeile + Metazeile = \(Int(MeetingHeaderView.height)) pt)")
            ok = ok && fits
        }
        // Meeting-Dokument allein in 980 × 640 pt (Zielgröße des Meeting-Fensters)
        let documents: [(String, (AppState, URL) -> Void)] = [
            ("meeting-aktiv", active), ("meeting-ergaenzt-beleg", evidence), ("meeting-followup", followUpDraft),
            ("meeting-transkript", transcriptOpen), ("meeting-call-stumm", callSilent), ("meeting-bereit", ready),
        ]
        for (name, setup) in documents {
            for dark in [false, true] {
                let state = SettingsRenderer.sampleState()
                state.previewMeetings = true
                state.mainSection = .meetings
                setup(state, tmp.appendingPathComponent("\(name)-\(dark)", isDirectory: true))
                let url = dir.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png")
                let data = SettingsRenderer.snapshot(MeetingsPane(state: state, meetings: state.meetings),
                                                     size: MeetingLayout.window, dark: dark,
                                                     styleMask: MainWindowController.styleMask, style: MainWindowController.style)
                let done = data.map { (try? $0.write(to: url)) != nil } ?? false
                print("\(done ? "OK" : "FEHLER") \(url.path)")
                ok = ok && done
            }
        }
        ok = renderVideo(dir: dir, tmp: tmp) && ok
        // Call-Hinweis oben rechts, auf hellem und dunklem Schreibtisch
        for dark in [false, true] {
            let m = MeetingsController(defaults: UserDefaults(suiteName: defaultsSuite) ?? .standard)
            m.observe(processes: [(bundleID: "us.zoom.xos", runningInput: true)], selfBundleID: nil)
            let view = MeetingHintView(meetings: m, vibrancy: false)
                .padding(24)
                .background(dark ? Color(white: 0.12) : Color(white: 0.96))
            let url = dir.appendingPathComponent("05-call-hinweis-\(dark ? "dark" : "light").png")
            let size = CGSize(width: MeetingHintPanelController.size.width + 48, height: MeetingHintPanelController.size.height + 48)
            let data = SettingsRenderer.snapshot(view, size: size, dark: dark, styleMask: [.borderless], style: { _ in })
            let done = data.map { (try? $0.write(to: url)) != nil } ?? false
            print("\(done ? "OK" : "FEHLER") \(url.path)")
            ok = ok && done
        }
        return ok ? 0 : 1
    }
}
#endif
