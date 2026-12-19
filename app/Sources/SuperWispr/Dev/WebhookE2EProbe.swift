#if DEBUG || TELL_DEV
import Foundation
import TellClips
import TellCore
import TellMCP
import TellMeetings

/// `Tell --webhook-e2e-probe http://127.0.0.1:<port>`: der echte `WebhookService` mit echtem `WebhookDispatcher`, echter
/// Outbox und echtem `URLSessionWebhookTransport` gegen einen Empfänger auf Loopback (`app/scripts/webhook-e2e.sh`).
/// Läuft headless in einem frischen `SUPERWISPR_HOME` mit `TELL_WEBHOOK_SECRET_FILE` (kein Schlüsselbund-Dialog), schreibt
/// nie in den echten Tell-Ordner und sendet nur an `127.0.0.1`. Die Zeilen `PROBE …` sind der Lauf, die Gegenprüfung
/// (HMAC, Header, Anzahl) macht der Empfänger unabhängig in Python.
@MainActor
enum WebhookE2EProbe {
    static func run(base: String) async -> Int32 {
        let env = ProcessInfo.processInfo.environment
        guard let home = env["SUPERWISPR_HOME"], !home.isEmpty, env["TELL_WEBHOOK_SECRET_FILE"]?.isEmpty == false else {
            print("FEHLER: SUPERWISPR_HOME und TELL_WEBHOOK_SECRET_FILE müssen gesetzt sein (isolierter Lauf).")
            return 2
        }
        guard let root = URL(string: base), root.scheme == "http", root.host == "127.0.0.1", root.port != nil else {
            print("FEHLER: nur http://127.0.0.1:<port> erlaubt.")
            return 2
        }
        let svc = WebhookService.shared
        let history = DictationHistory.shared
        let dbPath = WebhookOutbox.defaultURL.path
        func p(_ s: String) { print("PROBE \(s)") }
        func flag(_ b: Bool) -> String { b ? "ja" : "nein" }

        // Stufe 1: ohne Endpunkt entsteht nichts (keine Datei, kein Timer)
        try? MCPAccessSettings(dictations: true, protectedApps: ["com.example.vault"], protectedLabels: ["Projekt-Nord"]).save()
        let dictation = history.record(app: "com.apple.Notes", mode: "default", raw: "Bitte morgen um neun den Bericht schicken",
                                       text: "Bitte morgen um neun den Bericht schicken.", sttMs: 60, polishMs: 0)
        svc.emitDictation(id: dictation ?? -1)
        svc.emitClip(clip(.privat))
        p("stage=no-endpoint config_file=\(flag(FileManager.default.fileExists(atPath: WebhookConfig.defaultURL.path))) "
          + "outbox_db=\(flag(FileManager.default.fileExists(atPath: dbPath))) timer_running=\(flag(svc.pumping))")

        if CommandLine.arguments.contains("--idle-only") { return 0 }

        // Stufe 2: zwei Endpunkte (Nur IDs / Mit Text), Testereignis
        guard case .success(let a) = svc.add(url: base + "/idonly", events: WebhookEvent.subscribable, mode: .idOnly),
              case .success(let b) = svc.add(url: base + "/inline", events: [.dictationCreated, .clipCreated], mode: .inline) else {
            print("FEHLER: Endpunkt ließ sich nicht anlegen")
            return 1
        }
        p("stage=configured endpoints=\(svc.endpoints.count) outbox_db=\(flag(FileManager.default.fileExists(atPath: dbPath)))")
        for ep in [a.endpoint, b.endpoint] {
            let r = await svc.sendTest(id: ep.id)
            p("stage=test endpoint=\(ep.id) ok=\(flag(r?.ok ?? false)) http=\(r?.httpCode ?? 0)")
        }

        // Stufe 3: Diktat-Freigabe aus, dann an: erlaubtes Diktat und Clip gehen raus
        try? MCPAccessSettings(dictations: false).save()
        svc.emitDictation(id: dictation ?? -1)
        p("stage=optin-off queued_pending=\(svc.outbox.count(.pending))")
        try? MCPAccessSettings(dictations: true, protectedApps: ["com.example.vault"], protectedLabels: ["Projekt-Nord"]).save()
        svc.emitDictation(id: dictation ?? -1)
        svc.emitClip(clip(.privat))
        await svc.waitUntilIdle()
        p("stage=allowed delivered=\(svc.outbox.count(.delivered)) pending=\(svc.outbox.count(.pending)) dead=\(svc.outbox.count(.dead)) timer_running=\(flag(svc.pumping))")

        // Stufe 4: geschützte Fälle, hier darf kein einziger Request entstehen
        let before = svc.outbox.count(.delivered) + svc.outbox.count(.pending) + svc.outbox.count(.dead)
        let vault = history.record(app: "com.example.vault", mode: "default", raw: "geheim", text: "Das Passwort steht im Tresor.", sttMs: 1, polishMs: 0)
        let kunde = history.record(app: "com.apple.Notes", mode: "default", raw: "x", text: "Angebot für Kunde Nord besprechen.", sttMs: 1, polishMs: 0)
        let label = history.record(app: "com.apple.Notes", mode: "default", raw: "x", text: "Projekt-Nord Budget freigeben.", sttMs: 1, polishMs: 0)
        for id in [vault, kunde, label] { svc.emitDictation(id: id ?? -1) }
        svc.emitClip(clip(.point))
        svc.emitClip(clip(.kunde))
        svc.emit(WebhookPermit.meeting(finished(.point), event: .meetingCompleted))
        svc.emit(WebhookPermit.meeting(finished(.kunde), event: .transcriptReady))
        await svc.waitUntilIdle()
        let after = svc.outbox.count(.delivered) + svc.outbox.count(.pending) + svc.outbox.count(.dead)
        p("stage=blocked cases=7 queued=\(after - before) (erwartet 0: Tresor-App, Kunde, eigenes Etikett, Clip POINT, Clip Kunde, Meeting POINT, Meeting Kunde)")

        // Stufe 5: Gegenprobe, ein erlaubtes Meeting-Profil geht durch, nicht über App-Pfad, nur zum Beleg der Engine
        let probe = finished(.privat)
        let archive = MeetingArchive()
        do {
            try FileManager.default.createDirectory(at: archive.dir, withIntermediateDirectories: true)
            try MeetingArchive.encoder.encode(probe).write(to: archive.legacyURL(probe.id), options: .withoutOverwriting)
        } catch { return 2 }
        defer { try? FileManager.default.removeItem(at: archive.legacyURL(probe.id)) }
        svc.emit(WebhookPermit.meeting(probe, event: .meetingCompleted))
        await svc.waitUntilIdle()
        let total = svc.outbox.count(.delivered)
        p("stage=done delivered=\(total) pending=\(svc.outbox.count(.pending)) dead=\(svc.outbox.count(.dead)) timer_running=\(flag(svc.pumping))")

        // Stufe 6: Wiederholung. Der erste Versuch an /flaky scheitert (500): der Timer läuft nur, solange er offen ist
        guard case .success(let c) = svc.add(url: base + "/flaky", events: [.dictationCreated], mode: .idOnly) else { return 1 }
        svc.emitDictation(id: dictation ?? -1)
        try? await Task.sleep(for: .milliseconds(400))
        p("stage=retry-open pending=\(svc.outbox.count(.pending)) timer_running=\(flag(svc.pumping))")
        await svc.waitUntilIdle()
        let flaky = svc.outbox.log(endpointID: c.endpoint.id, limit: 1).first
        p("stage=retry-done flaky_status=\(flaky?.status.rawValue ?? "?") attempts=\(flaky?.attempts ?? 0) pending=\(svc.outbox.count(.pending)) "
          + "dead=\(svc.outbox.count(.dead)) timer_running=\(flag(svc.pumping))")
        return svc.outbox.count(.pending) == 0 && svc.outbox.count(.dead) == 0 ? 0 : 1
    }

    private static func clip(_ profile: MeetingPrivacyProfile) -> ClipManifest {
        ClipManifest(duration: 12.34, pixelWidth: 1920, pixelHeight: 1080,
                     source: .window(windowID: 7, title: "Geheimes Fenster", bundleID: "com.example.secret"), audio: ClipAudio(),
                     profile: profile, state: .ready, title: "Demo-Clip")
    }

    private static func finished(_ profile: MeetingPrivacyProfile) -> Meeting {
        var m = SyntheticMeeting.make(profile: profile)
        m.endedAt = m.startedAt.addingTimeInterval(600)
        return m
    }
}
#endif
