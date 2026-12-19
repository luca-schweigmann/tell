import Foundation
import Network
import Testing
@testable import TellClips
@testable import TellCore
@testable import TellMCP
@testable import TellMeetings

// MARK: - Hilfen

private let secret = Data("whsec_test_secret_0123456789abcdef".utf8)

/// Skriptierter Transport: nimmt Schritte der Reihe nach, danach 200. Merkt sich jeden Request.
private final class ScriptedTransport: WebhookHTTPTransport, @unchecked Sendable {
    enum Step { case status(Int), timeout, network }
    private let lock = NSLock()
    private var steps: [Step]
    private var seen: [WebhookRequest] = []

    init(_ steps: [Step] = []) { self.steps = steps }

    var requests: [WebhookRequest] { lock.withLock { seen } }

    func send(_ request: WebhookRequest) async throws -> WebhookResponse {
        let step: Step? = lock.withLock { seen.append(request); return steps.isEmpty ? nil : steps.removeFirst() }
        switch step {
        case .none: return WebhookResponse(statusCode: 200)
        case .status(let c): return WebhookResponse(statusCode: c)
        case .timeout: throw WebhookTransportError.timeout
        case .network: throw WebhookTransportError.network
        }
    }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var t: Date
    init(_ t: Date = Date(timeIntervalSince1970: 1_796_400_000)) { self.t = t }
    var now: Date { lock.withLock { t } }
    func advance(_ s: TimeInterval) { lock.withLock { t = t.addingTimeInterval(s) } }
}

private struct Rig {
    let home: URL
    let outbox: WebhookOutbox
    let transport: ScriptedTransport
    let clock = Clock()
    let archive: MeetingArchive
    let dispatcher: WebhookDispatcher
    let secrets: InMemoryWebhookSecretStore

    init(endpoints: [WebhookEndpoint], steps: [ScriptedTransport.Step] = [], access: MCPAccessSettings = MCPAccessSettings(dictations: true),
         privacy: @escaping @Sendable () -> AgentPrivacy = { AgentPrivacy() },
         secrets: [String: Data]? = nil, resolver: @escaping WebhookHostResolver = { _ in ["93.184.216.34"] }) {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("tell-webhooks-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        archive = MeetingArchive(dir: home.appendingPathComponent("data/meetings"), keys: InMemoryJournalKey())
        outbox = WebhookOutbox(url: home.appendingPathComponent("data/webhooks-outbox.db"))
        transport = ScriptedTransport(steps)
        let store = InMemoryWebhookSecretStore(secrets ?? Dictionary(uniqueKeysWithValues: endpoints.map { ($0.secretRef, secret) }))
        self.secrets = store
        let cfg = WebhookConfig(sourceDevice: "tell-test", endpoints: endpoints)
        let clock = clock
        dispatcher = WebhookDispatcher(outbox: outbox, secrets: store, transport: transport, config: { cfg }, access: { access },
                                       privacy: privacy, archive: archive, resolver: resolver, now: { clock.now })
    }

    var homeIsEmpty: Bool { ((try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []).isEmpty }

    /// Datei samt `-wal`/`-journal` roh gelesen: enthält sie die Bytes?
    func onDisk(_ text: String) -> Bool {
        ["", "-wal", "-shm", "-journal"].contains { suffix in
            (try? Data(contentsOf: URL(fileURLWithPath: outbox.url.path + suffix)))?.range(of: Data(text.utf8)) != nil
        }
    }
}

private func endpoint(_ id: String = "ep-1", url: String = "https://hooks.example.org/tell",
                      events: [WebhookEvent] = WebhookEvent.subscribable, mode: WebhookPayloadMode = .idOnly,
                      enabled: Bool = true) -> WebhookEndpoint {
    WebhookEndpoint(id: id, url: url, events: events, payloadMode: mode, enabled: enabled, secretRef: "ref-\(id)")
}

private func row(_ id: Int = 4711, text: String = "Das ist ein Diktat über Quarzuhren.", app: String? = "com.apple.Notes") -> DictationHistory.Row {
    DictationHistory.Row(id: id, ts: 1_796_400_000, app: app, mode: "standard", raw: text, text: text, corrected: nil, sttMs: 10, polishMs: 5)
}

private func meeting(_ profile: MeetingPrivacyProfile, ended: Bool = true) -> Meeting {
    var m = SyntheticMeeting.make(profile: profile)
    m.id = "tm_test_1"
    m.endedAt = ended ? m.startedAt.addingTimeInterval(600) : nil
    if let end = m.endedAt { m.resultNotice = MeetingResultNotice(meeting: m, at: end) }
    return m
}

private func clip(_ profile: MeetingPrivacyProfile, state: ClipState = .ready) -> ClipManifest {
    ClipManifest(duration: 12.34, pixelWidth: 1920, pixelHeight: 1080,
                 source: .window(windowID: 7, title: "Geheimes Fenster", bundleID: "com.example.secret"), audio: ClipAudio(),
                 profile: profile, state: state, title: "Demo")
}

private func json(_ data: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:] }

// MARK: - Signatur

@Suite("Webhooks: HMAC-SHA256-Signatur")
struct WebhookSignatureTests {
    @Test("bekannter Vektor: RFC 4231 Testfall 2 und openssl-Gegenrechnung für \"<timestamp>.<body>\"")
    func signatureKnownVector() {
        #expect(WebhookSigner.hmacHex(key: Data("Jefe".utf8), message: Data("what do ya want for nothing?".utf8))
                == "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
        // printf '%s' '1765268130.{"schema":"tell.event.v1"}' | openssl dgst -sha256 -hmac 'whsec_test_secret_0123456789abcdef'
        let sig = WebhookSigner.signature(secret: secret, timestamp: 1_765_268_130, body: Data(#"{"schema":"tell.event.v1"}"#.utf8))
        #expect(sig == "sha256=3bb1991d26ae67dc191c8721c9bc9a2214bc0594e68f874918118df43b33bb0f")
    }

    @Test("Verifikation: gültig, manipulierter Body, falsches Secret, Replay-Fenster 300 s, kaputte Header")
    func verification() {
        let body = Data(#"{"a":1}"#.utf8)
        let now = Date(timeIntervalSince1970: 1_796_400_000)
        let ts = 1_796_400_000
        let sig = WebhookSigner.signature(secret: secret, timestamp: ts, body: body)
        #expect(WebhookSigner.verify(secret: secret, timestamp: String(ts), signature: sig, body: body, now: now))
        #expect(!WebhookSigner.verify(secret: secret, timestamp: String(ts), signature: sig, body: Data(#"{"a":2}"#.utf8), now: now))
        #expect(!WebhookSigner.verify(secret: Data("anderes-secret-0123456789".utf8), timestamp: String(ts), signature: sig, body: body, now: now))
        // Zeitstempel ist Teil der Signatur: ein anderer Zeitstempel mit alter Signatur scheitert
        #expect(!WebhookSigner.verify(secret: secret, timestamp: String(ts + 1), signature: sig, body: body, now: now))
        #expect(WebhookSigner.verify(secret: secret, timestamp: String(ts), signature: sig, body: body, now: now.addingTimeInterval(300)))
        #expect(!WebhookSigner.verify(secret: secret, timestamp: String(ts), signature: sig, body: body, now: now.addingTimeInterval(301)))
        #expect(!WebhookSigner.verify(secret: secret, timestamp: String(ts), signature: sig, body: body, now: now.addingTimeInterval(-301)))
        #expect(!WebhookSigner.verify(secret: secret, timestamp: nil, signature: sig, body: body, now: now))
        #expect(!WebhookSigner.verify(secret: secret, timestamp: String(ts), signature: nil, body: body, now: now))
        #expect(!WebhookSigner.verify(secret: secret, timestamp: String(ts), signature: String(sig.dropFirst(7)), body: body, now: now))
        #expect(!WebhookSigner.verify(secret: secret, timestamp: String(ts), signature: "sha256=zz", body: body, now: now))
    }
}

// MARK: - Privacy-Gate

@Suite("Webhooks: WebhookPermit (Privacy-Gate)")
struct WebhookPermitTests {
    @Test("Meetings: POINT und Kunde sind für jedes Ereignis hart gesperrt, privat und genai erlaubt")
    func meetingProfiles() {
        let events: [WebhookEvent] = [.meetingStarted, .meetingCompleted, .meetingFailed, .transcriptReady]
        for profile in [MeetingPrivacyProfile.point, .kunde] {
            for e in events { #expect(WebhookPermit.meeting(meeting(profile), event: e) == nil, "\(profile) \(e)") }
        }
        for profile in [MeetingPrivacyProfile.privat, .genai] {
            for e in events {
                var source = meeting(profile)
                if e == .meetingFailed {
                    source.segments = []
                    source.resultNotice = MeetingResultNotice(meeting: source, at: source.startedAt)
                }
                let p = WebhookPermit.meeting(source, event: e)
                #expect(p?.resource == .meeting && p?.resourceID == "tm_test_1" && p?.event == e, "\(profile) \(e)")
            }
        }
        // alle Profile sind entschieden: nur privat und genai kommen durch
        let allowed = MeetingPrivacyProfile.allCases.filter { WebhookPermit.meeting(meeting($0), event: .meetingStarted) != nil }
        #expect(Set(allowed) == [.privat, .genai])
    }

    @Test("Meeting: completed braucht ein Ende, andere Ereignisse sind kein Meeting-Ereignis")
    func meetingEvents() {
        var partial = meeting(.privat)
        partial.resultNotice = nil
        #expect(WebhookPermit.meeting(partial, event: .transcriptReady) == nil)
        #expect(WebhookPermit.meeting(partial, event: .meetingFailed) == nil)
        partial.segments = []
        let stale = MeetingResultNotice(meeting: partial, at: Date())
        partial = meeting(.privat)
        partial.resultNotice = stale
        #expect(WebhookPermit.meeting(partial, event: .transcriptReady) == nil)
        #expect(WebhookPermit.meeting(partial, event: .meetingFailed) != nil)
        #expect(WebhookPermit.meeting(meeting(.privat, ended: false), event: .meetingCompleted) == nil)
        #expect(WebhookPermit.meeting(meeting(.privat), event: .dictationCreated) == nil)
        #expect(WebhookPermit.meeting(meeting(.privat), event: .clipCreated) == nil)
        #expect(WebhookPermit.meeting(meeting(.privat), event: .test) == nil)
        let t = WebhookPermit.meeting(meeting(.privat), event: .transcriptReady)
        guard case .array(let segs)? = t?.inline["segments"] else { Issue.record("Segmente fehlen"); return }
        #expect(!segs.isEmpty)
    }

    @Test("Diktate: aus, solange dictations == false")
    func dictationOff() {
        #expect(WebhookPermit.dictation(row(), access: MCPAccessSettings(dictations: false)) == nil)
        #expect(WebhookPermit.dictation(row(), access: MCPAccessSettings()) == nil)
        let p = WebhookPermit.dictation(row(), access: MCPAccessSettings(dictations: true))
        #expect(p?.event == .dictationCreated && p?.resourceID == "4711")
        #expect(p?.inline["app"] == .string("com.apple.Notes") && p?.inline["mode"] == .string("standard"))
    }

    @Test("Diktate: Kunde, eigenes Lokal-Label und geschützte App blockieren, leerer Text auch")
    func dictationFilters() {
        let on = MCPAccessSettings(dictations: true, protectedApps: ["com.example.Vault"], protectedLabels: ["Projekt-Nord"])
        #expect(WebhookPermit.dictation(row(text: "Mail an den Kunde Müller vorbereiten"), access: on) == nil)
        #expect(WebhookPermit.dictation(row(text: "Notiz zu Projekt Nord"), access: on) == nil)
        #expect(WebhookPermit.dictation(row(text: "projekt_nord Termin"), access: on) == nil)
        #expect(WebhookPermit.dictation(row(app: "COM.EXAMPLE.VAULT"), access: on) == nil)
        #expect(WebhookPermit.dictation(row(text: "   "), access: on) == nil)
        // Kunde im Rohtext, auch wenn die Korrektur es nicht mehr nennt
        var r = row(text: "harmlos"); r.raw = "kunde schreibt"
        #expect(WebhookPermit.dictation(r, access: on) == nil)
        #expect(WebhookPermit.dictation(row(text: "Einkaufsliste Milch"), access: on) != nil)
    }

    @Test("Passwort-Apps bleiben gesperrt, auch wenn ein alter Stand sie aus der Liste genommen hat")
    func passwordAppsAlwaysBlocked() throws {
        let old = try JSONDecoder().decode(MCPAccessSettings.self, from: JSONEncoder().encode(MCPAccessSettings(dictations: true, protectedApps: [])))
        #expect(!MCPAccessSettings.passwordApps.isEmpty)
        for id in MCPAccessSettings.passwordApps {
            for app in [id, id.uppercased()] {
                #expect(WebhookPermit.dictation(row(app: app), access: old) == nil, "Webhook \(app)")
                #expect(AgentDictations.ProtectionFilter(access: old).blocks(app: app, variants: ["harmlos"]), "Agent \(app)")
            }
        }
        #expect(WebhookPermit.dictation(row(app: "com.apple.Notes"), access: old) != nil)
    }

    @Test("Clips: Lokal-Profile gesperrt, nie Pfad oder Fenstertitel, Aufnahme läuft noch = kein Ereignis")
    func clipProfiles() {
        #expect(WebhookPermit.clip(clip(.point), event: .clipCreated) == nil)
        #expect(WebhookPermit.clip(clip(.kunde), event: .clipCreated) == nil)
        #expect(WebhookPermit.clip(clip(.kunde), event: .transcriptReady, transcript: [ClipTranscriptSegment(start: 0, end: 2, text: "hallo")]) == nil)
        #expect(WebhookPermit.clip(clip(.privat, state: .recording), event: .clipCreated) == nil)
        for profile in [MeetingPrivacyProfile.privat, .genai] {
            let p = WebhookPermit.clip(clip(profile), event: .clipCreated)
            #expect(p?.resource == .clip)
            let text = String(describing: p?.inline ?? [:])
            #expect(!text.contains("Geheimes Fenster") && !text.contains("com.example.secret") && !text.contains("/") && !text.contains("file:"))
            #expect(p?.inline["duration_s"] == .double(12.3) && p?.inline["title"] == .string("Demo"))
        }
        #expect(WebhookPermit.clip(clip(.privat), event: .transcriptReady) == nil)   // ohne Transkript kein Ereignis
        #expect(WebhookPermit.clip(clip(.privat), event: .meetingStarted) == nil)
    }
}

// MARK: - Ziel-Prüfung

@Suite("Webhooks: URL- und SSRF-Prüfung")
struct WebhookTargetTests {
    @Test("erlaubt: https remote, Loopback auch per http, private LAN- und Tailscale-Ziele")
    func allowed() {
        for url in ["https://hooks.example.org/tell", "http://127.0.0.1:8787/hook", "http://[::1]:8787/hook", "http://localhost:8787/hook",
                    "https://[::1]/hook", "https://192.168.1.20:5678/hook", "https://100.64.1.2/hook", "https://[2606:4700::1111]/hook"] {
            #expect((try? WebhookTargetValidator.validate(url).get()) != nil, "\(url)")
        }
        #expect((try? WebhookTargetValidator.validate("http://127.0.0.1:8787/hook").get())?.isLoopback == true)
        #expect((try? WebhookTargetValidator.validate("https://hooks.example.org/x").get())?.needsResolution == true)
        #expect((try? WebhookTargetValidator.validate("https://192.168.1.20/x").get())?.needsResolution == false)
    }

    @Test("abgelehnt: http remote, Metadata, Link-Local, Multicast, 0.0.0.0, IPv4-in-IPv6, Zahlenformen, Zugangsdaten")
    func rejected() {
        let cases: [(String, WebhookTargetError)] = [
            ("http://example.com/hook", .schemeNotAllowed),
            ("http://169.254.169.254/latest/meta-data", .schemeNotAllowed),
            ("http://127.0.0.1.evil.example/hook", .schemeNotAllowed),
            ("http://localhost.evil.example/hook", .schemeNotAllowed),
            ("ftp://example.com/hook", .schemeNotAllowed),
            ("https://169.254.169.254/latest/meta-data/iam", .blockedAddress),
            ("https://169.254.0.1/x", .blockedAddress),
            ("https://0.0.0.0/x", .blockedAddress),
            ("https://0.1.2.3/x", .blockedAddress),
            ("https://224.0.0.251/x", .blockedAddress),
            ("https://239.255.255.250/x", .blockedAddress),
            ("https://127.0.0.2/x", .blockedAddress),
            ("https://100.100.100.200/x", .blockedAddress),
            ("https://[fe80::1]/x", .blockedAddress),
            ("https://[febf::1]/x", .blockedAddress),
            ("https://[ff02::1]/x", .blockedAddress),
            ("https://[::]/x", .blockedAddress),
            ("https://[fd00:ec2::254]/x", .blockedAddress),
            ("https://[::ffff:169.254.169.254]/x", .blockedAddress),
            ("https://[::ffff:a9fe:a9fe]/x", .blockedAddress),
            ("https://[64:ff9b::a9fe:a9fe]/x", .blockedAddress),
            ("https://2130706433/x", .ambiguousAddress),
            ("https://0x7f.1/x", .ambiguousAddress),
            ("https://0177.0.0.1/x", .ambiguousAddress),
            ("https://user:pw@hooks.example.org/x", .credentialsInURL),
            ("https://hooks.example.org%2f@evil/x", .credentialsInURL),
            ("https://hööks.example.org/x", .hostNotAllowed),
            ("", .invalidURL),
            ("https://", .invalidURL),
            ("nicht-eine-url", .invalidURL),
        ]
        for (url, expected) in cases {
            switch WebhookTargetValidator.validate(url) {
            case .success: Issue.record("\(url) wurde nicht abgelehnt")
            case .failure(let e): #expect(e == expected, "\(url): \(e)")
            }
        }
    }
}

// MARK: - Konfiguration

@Suite("Webhooks: webhooks.json und Secret")
struct WebhookConfigTests {
    @Test("Datei 0600, kein Secret im Klartext, Rundlauf; fehlt oder kaputt = keine Endpunkte")
    func fileAndSecret() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tell-webhook-cfg-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("webhooks.json")
        #expect(WebhookConfig.load(from: url).endpoints.isEmpty)
        let cfg = WebhookConfig(sourceDevice: "tell-mac", endpoints: [endpoint(mode: .inline)])
        try cfg.save(to: url)
        #expect(WebhookConfig.load(from: url) == cfg)
        let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(perms == 0o600)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.contains(String(decoding: secret, as: UTF8.self)) && text.contains("secret_ref") && text.contains("payload_mode"))
        try Data("{kaputt".utf8).write(to: url)
        #expect(WebhookConfig.load(from: url).endpoints.isEmpty)
    }

    @Test("aktiv nur mit eingeschaltetem Endpunkt, gültiger URL und Secret (≥ 16 Byte)")
    func activeEndpoints() {
        let eps = [endpoint("a"), endpoint("b", enabled: false), endpoint("c", url: "http://example.com/x"), endpoint("d"), endpoint("e")]
        let store = InMemoryWebhookSecretStore(["ref-a": secret, "ref-b": secret, "ref-c": secret, "ref-e": Data("kurz".utf8)])
        let cfg = WebhookConfig(endpoints: eps)
        #expect(cfg.activeEndpoints(secrets: store).map(\.id) == ["a"])
        #expect(generateWebhookSecret().count == 64)
    }
}

// MARK: - Outbox und Zustellung

@Suite("Webhooks: Outbox, Retry, Dead-Letter, Payload-Modi")
struct WebhookDeliveryTests {
    @Test("Queued standard meeting locked before restart never retries", arguments: [MeetingPrivacyProfile.point, .kunde])
    func retryAfterLock(_ profile: MeetingPrivacyProfile) async throws {
        let ep = endpoint(mode: .inline)
        let rig = Rig(endpoints: [ep], steps: [.status(503)])
        #expect(rig.archive.save(meeting(.privat)))
        let permit = try #require(WebhookPermit.meeting(meeting(.privat), event: .meetingCompleted))
        #expect(rig.dispatcher.emit(permit) == 1)
        #expect(await rig.dispatcher.deliverDue() == WebhookRunSummary(retrying: 1))
        #expect(rig.archive.save(meeting(profile)))
        rig.clock.advance(300)
        let clock = rig.clock
        let restarted = WebhookDispatcher(outbox: WebhookOutbox(url: rig.outbox.url), secrets: rig.secrets, transport: rig.transport,
            config: { WebhookConfig(sourceDevice: "test", endpoints: [ep]) }, privacy: { AgentPrivacy() },
            archive: rig.archive, resolver: { _ in Issue.record("DNS after lock"); return [] }, now: { clock.now })
        #expect(await restarted.deliverDue() == WebhookRunSummary(cancelled: 1))
        #expect(rig.transport.requests.count == 1)
        #expect(rig.outbox.count(.pending) == 0)
        #expect(!rig.onDisk(meeting(.privat).title))
    }

    let permit = WebhookPermit.dictation(row(), access: MCPAccessSettings(dictations: true))!

    @Test("ohne aktiven Endpunkt entsteht keine Datenbank und kein Netzaufruf")
    func noEndpointNoDatabase() async {
        let none = Rig(endpoints: [])
        #expect(none.dispatcher.emit(permit) == 0)
        _ = await none.dispatcher.deliverDue()
        _ = none.outbox.log()
        #expect(!none.outbox.exists && none.homeIsEmpty && none.transport.requests.isEmpty)

        // ausgeschaltet, ohne Secret, ungültiges Ziel oder anderes Ereignis: ebenfalls nichts
        let off = Rig(endpoints: [endpoint(enabled: false)])
        let noSecret = Rig(endpoints: [endpoint()], secrets: [:])
        let badURL = Rig(endpoints: [endpoint(url: "http://example.com/x")])
        let other = Rig(endpoints: [endpoint(events: [.clipCreated])])
        for rig in [off, noSecret, badURL, other] {
            #expect(rig.dispatcher.emit(permit) == 0)
            _ = await rig.dispatcher.deliverDue()
            #expect(!rig.outbox.exists && rig.homeIsEmpty && rig.transport.requests.isEmpty)
        }
    }

    @Test("Zustellung: signierte Header, Envelope nach Contract, Body danach aus der Datenbank")
    func successfulDelivery() async throws {
        let rig = Rig(endpoints: [endpoint(mode: .inline)])
        #expect(rig.dispatcher.emit(permit) == 1)
        #expect(rig.outbox.exists)
        let perms = try FileManager.default.attributesOfItem(atPath: rig.outbox.url.path)[.posixPermissions] as? Int
        #expect(perms == 0o600)
        #expect(rig.onDisk("Quarzuhren"))   // solange offen, liegt der Body für Wiederholungen in der Outbox
        let summary = await rig.dispatcher.deliverDue()
        #expect(summary == WebhookRunSummary(delivered: 1))

        let req = try #require(rig.transport.requests.first)
        let h = req.headers
        #expect(h["X-Tell-Event"] == "dictation.created" && h["Content-Type"]?.hasPrefix("application/json") == true)
        #expect(h["X-Tell-Delivery"] != nil && h["X-Tell-Timestamp"] == String(Int(rig.clock.now.timeIntervalSince1970)))
        #expect(h["X-Tell-Signature-256"]?.hasPrefix("sha256=") == true)
        #expect(WebhookSigner.verify(secret: secret, timestamp: h["X-Tell-Timestamp"], signature: h["X-Tell-Signature-256"], body: req.body,
                                     now: rig.clock.now))
        let env = json(req.body)
        #expect(env["schema"] as? String == "tell.event.v1" && env["event"] as? String == "dictation.created")
        #expect(env["resource_id"] as? String == "4711" && env["source_device"] as? String == "tell-test")
        #expect(env["payload_mode"] as? String == "inline" && env["occurred_at"] as? String == "2026-12-04T16:00:00Z")
        #expect(UUID(uuidString: env["event_id"] as? String ?? "") != nil)
        #expect(Set(env.keys) == ["schema", "event_id", "event", "occurred_at", "source_device", "resource_id", "payload_mode", "data"])

        let entry = try #require(rig.outbox.log().first)
        #expect(entry.status == .delivered && entry.attempts == 1 && entry.httpCode == 200 && entry.lastError == nil)
        #expect(entry.id == h["X-Tell-Delivery"])
        #expect(!rig.onDisk("Quarzuhren"))   // Body nach Zustellung genullt, Log ohne Inhalt
        #expect(rig.outbox.due(at: rig.clock.now.addingTimeInterval(9999)).isEmpty)
    }

    @Test("id_only schickt keinen Inhalt, inline schon (zwei Endpunkte, ein Ereignis)")
    func payloadModes() async throws {
        let rig = Rig(endpoints: [endpoint("a", url: "https://a.example.org/h", mode: .idOnly), endpoint("b", url: "https://b.example.org/h", mode: .inline)])
        #expect(rig.dispatcher.emit(permit) == 2)
        _ = await rig.dispatcher.deliverDue()
        let byHost = Dictionary(uniqueKeysWithValues: rig.transport.requests.map { ($0.url.host ?? "", $0) })
        let idOnly = try #require(byHost["a.example.org"]), inline = try #require(byHost["b.example.org"])
        #expect(!String(decoding: idOnly.body, as: UTF8.self).contains("Quarzuhren"))
        #expect(json(idOnly.body)["data"] as? [String: String] == ["resource": "dictation"])
        #expect(json(idOnly.body)["payload_mode"] as? String == "id_only")
        let data = try #require(json(inline.body)["data"] as? [String: Any])
        #expect(data["resource"] as? String == "dictation" && (data["text"] as? String)?.contains("Quarzuhren") == true)
        #expect(data["app"] as? String == "com.apple.Notes" && data["mode"] as? String == "standard")
        // gleiches Ereignis, gleiche event_id, aber eigene Zustellungs-ID je Endpunkt
        #expect(json(idOnly.body)["event_id"] as? String == json(inline.body)["event_id"] as? String)
        #expect(idOnly.headers["X-Tell-Delivery"] != inline.headers["X-Tell-Delivery"])
    }

    @Test("500 dann 200: Wiederholung nach Backoff mit gleichem Body und gleicher Delivery-ID, neuer Zeitstempel")
    func retryAfterServerError() async throws {
        let rig = Rig(endpoints: [endpoint(mode: .inline)], steps: [.status(500)])
        rig.dispatcher.emit(permit)
        #expect(await rig.dispatcher.deliverDue() == WebhookRunSummary(retrying: 1))
        var entry = try #require(rig.outbox.log().first)
        #expect(entry.status == .pending && entry.attempts == 1 && entry.httpCode == 500 && entry.lastError == "http_500")
        // vor Ablauf der Wartezeit (1 s) passiert nichts
        #expect(await rig.dispatcher.deliverDue() == WebhookRunSummary())
        #expect(rig.transport.requests.count == 1)
        rig.clock.advance(1)
        #expect(await rig.dispatcher.deliverDue() == WebhookRunSummary(delivered: 1))
        let reqs = rig.transport.requests
        #expect(reqs.count == 2 && reqs[0].body == reqs[1].body)
        #expect(reqs[0].headers["X-Tell-Delivery"] == reqs[1].headers["X-Tell-Delivery"])
        #expect(reqs[0].headers["X-Tell-Timestamp"] != reqs[1].headers["X-Tell-Timestamp"])
        #expect(reqs[1].headers["X-Tell-Signature-256"] != reqs[0].headers["X-Tell-Signature-256"])
        entry = try #require(rig.outbox.log().first)
        #expect(entry.status == .delivered && entry.attempts == 2 && entry.httpCode == 200)
    }

    @Test("Timeout und Netzfehler werden wiederholt")
    func retryAfterTimeout() async throws {
        let rig = Rig(endpoints: [endpoint()], steps: [.timeout, .network])
        rig.dispatcher.emit(permit)
        _ = await rig.dispatcher.deliverDue()
        #expect(rig.outbox.log().first?.lastError == "timeout" && rig.outbox.log().first?.httpCode == nil)
        rig.clock.advance(1)
        _ = await rig.dispatcher.deliverDue()
        #expect(rig.outbox.log().first?.lastError == "network_error" && rig.outbox.log().first?.attempts == 2)
        rig.clock.advance(4)   // zweite Wartezeit: 5 s
        #expect(await rig.dispatcher.deliverDue() == WebhookRunSummary())
        rig.clock.advance(1)
        #expect(await rig.dispatcher.deliverDue() == WebhookRunSummary(delivered: 1))
        #expect(rig.outbox.log().first?.attempts == 3 && rig.outbox.log().first?.status == .delivered)
    }

    @Test("Backoff 1 s, 5 s, 30 s, 2 min; nach 5 Fehlversuchen Dead-Letter, Body genullt, kein weiterer Versuch")
    func deadLetter() async throws {
        let rig = Rig(endpoints: [endpoint(mode: .inline)], steps: Array(repeating: .status(503), count: 10))
        rig.dispatcher.emit(permit)
        for wait in [1.0, 5, 30, 120] {
            _ = await rig.dispatcher.deliverDue()
            let e = try #require(rig.outbox.log().first)
            #expect(e.status == .pending)
            #expect(e.nextAttemptAt == rig.clock.now.timeIntervalSince1970 + wait)
            rig.clock.advance(wait)
        }
        #expect(rig.onDisk("Quarzuhren"))
        #expect(await rig.dispatcher.deliverDue() == WebhookRunSummary(dead: 1))
        let e = try #require(rig.outbox.log().first)
        #expect(e.status == .dead && e.attempts == 5 && e.httpCode == 503 && e.lastError == "http_503")
        #expect(!rig.onDisk("Quarzuhren"))
        rig.clock.advance(10_000)
        #expect(await rig.dispatcher.deliverDue() == WebhookRunSummary())
        #expect(rig.transport.requests.count == 5 && rig.outbox.count(.dead) == 1)
    }

    @Test("Redirect-Antwort (3xx) zählt als Fehlversuch")
    func redirectIsFailure() async throws {
        let rig = Rig(endpoints: [endpoint()], steps: [.status(302)])
        rig.dispatcher.emit(permit)
        _ = await rig.dispatcher.deliverDue()
        #expect(rig.outbox.log().first?.lastError == "redirect_blocked" && rig.outbox.log().first?.httpCode == 302)
    }

    @Test("fail-closed: Secret weg, Ziel auf Sperrliste per DNS, DNS-Fehler: nie gesendet")
    func failClosedAtSend() async throws {
        let rig = Rig(endpoints: [endpoint()])
        rig.dispatcher.emit(permit)
        _ = rig.secrets.removeSecret(for: "ref-ep-1")
        _ = await rig.dispatcher.deliverDue()
        #expect(rig.transport.requests.isEmpty && rig.outbox.log().first?.lastError == "secret_missing")

        let metadata = Rig(endpoints: [endpoint()], resolver: { _ in ["93.184.216.34", "169.254.169.254"] })
        metadata.dispatcher.emit(permit)
        _ = await metadata.dispatcher.deliverDue()
        #expect(metadata.transport.requests.isEmpty && metadata.outbox.log().first?.lastError == "target_blocked")

        let mapped = Rig(endpoints: [endpoint()], resolver: { _ in ["::ffff:169.254.169.254"] })
        mapped.dispatcher.emit(permit)
        _ = await mapped.dispatcher.deliverDue()
        #expect(mapped.transport.requests.isEmpty && mapped.outbox.log().first?.lastError == "target_blocked")

        let nxdomain = Rig(endpoints: [endpoint()], resolver: { _ in [] })
        nxdomain.dispatcher.emit(permit)
        _ = await nxdomain.dispatcher.deliverDue()
        #expect(nxdomain.transport.requests.isEmpty && nxdomain.outbox.log().first?.lastError == "dns_failed")

        // Loopback und IP-Literale brauchen keine Auflösung
        let loop = Rig(endpoints: [endpoint(url: "http://127.0.0.1:8787/hook")], resolver: { _ in [] })
        loop.dispatcher.emit(permit)
        _ = await loop.dispatcher.deliverDue()
        #expect(loop.transport.requests.count == 1)
    }

    @Test("Widerruf gilt sofort: Diktat-Freigabe zurück, Endpunkt aus oder Abo weg verwirft offene Zustellungen")
    func revocation() async throws {
        let ep = endpoint(mode: .inline)
        let revoked = Rig(endpoints: [ep], access: MCPAccessSettings(dictations: false))
        // Einreihen ist durch das Permit gesperrt (Freigabe war beim Einreihen an); hier simuliert der Zugriff den späteren Widerruf
        revoked.dispatcher.emit(permit)
        _ = await revoked.dispatcher.deliverDue()
        #expect(revoked.transport.requests.isEmpty && revoked.outbox.log().first?.status == .cancelled)
        #expect(revoked.outbox.log().first?.lastError == "access_revoked" && !revoked.onDisk("Quarzuhren"))

        // Endpunkt nachträglich aus: gleiche Outbox, neue Konfiguration
        let rig = Rig(endpoints: [ep])
        rig.dispatcher.emit(permit)
        let off = WebhookDispatcher(outbox: rig.outbox, secrets: rig.secrets, transport: rig.transport,
                                    config: { WebhookConfig(endpoints: [endpoint(mode: .inline, enabled: false)]) },
                                    access: { MCPAccessSettings(dictations: true) }, privacy: { AgentPrivacy() }, now: { rig.clock.now })
        #expect(await off.deliverDue() == WebhookRunSummary(cancelled: 1))
        #expect(rig.transport.requests.isEmpty && rig.outbox.log().first?.lastError == "endpoint_changed")
    }

    @Test("Einzelwiderruf eines Diktats bricht eingereihte Zustellung vor dem Versand ab und löscht Body")
    func individualDictationRevocation() async throws {
        let ep = endpoint(mode: .inline)
        let r1 = row(4711, text: "Geheimwort Alpha")
        let r2 = row(4712, text: "Harmlos Beta")
        let p1 = try #require(WebhookPermit.dictation(r1, access: MCPAccessSettings(dictations: true)))
        let p2 = try #require(WebhookPermit.dictation(r2, access: MCPAccessSettings(dictations: true)))
        let box = PrivacyBox()
        let rig = Rig(endpoints: [ep], privacy: { box.get() })
        #expect(rig.dispatcher.emit(p1) == 1)
        #expect(rig.dispatcher.emit(p2) == 1)
        // Einzelwiderruf für r1 vor deliverDue()
        var policy = AgentPrivacy()
        policy.hiddenDictations.insert(AgentPrivacy.historyID(r1.id, r1.ts))
        box.set(policy)
        let summary = await rig.dispatcher.deliverDue()
        #expect(summary == WebhookRunSummary(delivered: 1, cancelled: 1))
        #expect(rig.transport.requests.count == 1)
        #expect(json(rig.transport.requests[0].body)["resource_id"] as? String == "4712")
        #expect(!rig.onDisk("Geheimwort Alpha"))
        #expect(rig.outbox.log().first(where: { $0.lastError == "access_revoked" })?.status == .cancelled)
        // Bereits widerrufenes Diktat wird gar nicht erst eingereiht
        #expect(rig.dispatcher.emit(p1) == 0)

        // Auch Positivliste (selectedDictations) sperrt nicht enthaltene eingereihte Diktate
        let r3 = row(4713, text: "Nicht gewählt Gamma")
        let p3 = try #require(WebhookPermit.dictation(r3, access: MCPAccessSettings(dictations: true)))
        box.set(AgentPrivacy())
        #expect(rig.dispatcher.emit(p3) == 1)
        var allowOnlyOther = AgentPrivacy()
        allowOnlyOther.selectedDictations = [AgentPrivacy.historyID(r2.id, r2.ts)]
        box.set(allowOnlyOther)
        let summary2 = await rig.dispatcher.deliverDue()
        #expect(summary2 == WebhookRunSummary(cancelled: 1))
        #expect(rig.transport.requests.count == 1 && !rig.onDisk("Nicht gewählt Gamma"))
    }

    @Test("Gerätesperre während der DNS-Auflösung verbraucht keinen Versuch")
    func deviceOnlyDuringResolution() async throws {
        let box = PrivacyBox()
        let rig = Rig(endpoints: [endpoint()], privacy: { box.get() }, resolver: { _ in
            var locked = AgentPrivacy()
            locked.deviceOnly = true
            box.set(locked)
            return ["93.184.216.34"]
        })
        try #require(rig.dispatcher.emit(permit) == 1)
        #expect(await rig.dispatcher.deliverDue() == WebhookRunSummary())
        #expect(rig.transport.requests.isEmpty)
        let entry = try #require(rig.outbox.log().first)
        #expect(entry.status == .pending && entry.attempts == 0)
        #expect(rig.outbox.due(at: rig.clock.now).count == 1)
    }

    @Test("Nur auf diesem Gerät pausiert fällige Zustellungen ohne Fehlversuch und sperrt Test-Events")
    func deviceOnlyDefersOutbox() async throws {
        let ep = endpoint(mode: .inline)
        let box = PrivacyBox()
        let rig = Rig(endpoints: [ep], privacy: { box.get() })
        #expect(rig.dispatcher.emit(permit) == 1)
        var locked = AgentPrivacy()
        locked.deviceOnly = true
        box.set(locked)
        #expect(await rig.dispatcher.deliverDue() == WebhookRunSummary())
        #expect(await rig.dispatcher.deliverDue() == WebhookRunSummary())
        #expect(rig.transport.requests.isEmpty)
        #expect(rig.outbox.log().first?.status == .pending && rig.outbox.log().first?.attempts == 0)
        #expect(await rig.dispatcher.sendTestEvent(to: "ep-1") == WebhookDeliveryResult(ok: false, error: "device_only"))
        box.set(AgentPrivacy())
        #expect(await rig.dispatcher.deliverDue() == WebhookRunSummary(delivered: 1))
        #expect(rig.transport.requests.count == 1)
    }

    @Test("Meeting und Clip laufen über denselben Weg, POINT/Kunde erreichen die Outbox nie")
    func meetingAndClipFlow() async throws {
        let rig = Rig(endpoints: [endpoint(mode: .inline)])
        for e in [WebhookEvent.meetingStarted, .meetingCompleted, .meetingFailed, .transcriptReady] {
            #expect(WebhookPermit.meeting(meeting(.point), event: e) == nil && WebhookPermit.meeting(meeting(.kunde), event: e) == nil)
        }
        try #require(rig.archive.save(meeting(.privat)))
        #expect(rig.dispatcher.emit(WebhookPermit.meeting(meeting(.privat), event: .meetingCompleted)!) == 1)
        #expect(rig.dispatcher.emit(WebhookPermit.clip(clip(.genai), event: .clipCreated)!) == 1)
        _ = await rig.dispatcher.deliverDue()
        let events = Set(rig.transport.requests.compactMap { json($0.body)["event"] as? String })
        #expect(events == ["meeting.completed", "clip.created"])
        for r in rig.transport.requests { #expect(!String(decoding: r.body, as: UTF8.self).contains("Geheimes Fenster")) }
    }

    @Test("prune löscht nur abgeschlossene Zeilen")
    func prune() async throws {
        let rig = Rig(endpoints: [endpoint()], steps: [.status(200), .status(500)])
        rig.dispatcher.emit(permit)
        _ = await rig.dispatcher.deliverDue()
        rig.dispatcher.emit(permit)
        _ = await rig.dispatcher.deliverDue()
        rig.clock.advance(86_400)
        #expect(rig.outbox.prune(olderThan: 3600, at: rig.clock.now) == 1)
        #expect(rig.outbox.log().count == 1 && rig.outbox.log().first?.status == .pending)
    }
}

// MARK: - Echte URLSession gegen Loopback (keine Weiterleitung, Signatur kommt an)

/// Minimaler HTTP/1.1-Server auf 127.0.0.1 (Network.framework, zufälliger Port), jede Antwort schließt die Verbindung
private final class LoopServer: @unchecked Sendable {
    struct Req: Sendable { var path: String; var headers: [String: String]; var body: Data }
    private let listener: NWListener
    private let queue = DispatchQueue(label: "tell.webhook-loop")
    private let handler: @Sendable (Req) -> (Int, [String: String])
    private let lock = NSLock()
    private var paths: [String] = []
    private(set) var port: UInt16 = 0

    init(handler: @escaping @Sendable (Req) -> (Int, [String: String])) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        self.handler = handler
    }

    var hits: [String] { lock.withLock { paths } }

    func start() async throws {
        let ready = AsyncStream<UInt16> { cont in
            listener.stateUpdateHandler = { [listener] s in if case .ready = s { cont.yield(listener.port?.rawValue ?? 0); cont.finish() } }
        }
        listener.newConnectionHandler = { [weak self] c in c.start(queue: self?.queue ?? .main); self?.receive(c, Data()) }
        listener.start(queue: queue)
        for await p in ready { port = p }
    }

    func stop() { listener.cancel() }

    private func receive(_ c: NWConnection, _ buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let req = Self.parse(buf) {
                lock.withLock { paths.append(req.path) }
                let (status, headers) = handler(req)
                var head = "HTTP/1.1 \(status) X\r\nContent-Length: 0\r\nConnection: close\r\n"
                for (k, v) in headers { head += "\(k): \(v)\r\n" }
                c.send(content: Data((head + "\r\n").utf8), completion: .contentProcessed { _ in c.cancel() })
            } else if done || error != nil { c.cancel() } else { receive(c, buf) }
        }
    }

    static func parse(_ buf: Data) -> Req? {
        guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buf[buf.startIndex..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = head.first?.split(separator: " ") ?? []
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in head.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = buf[end.upperBound...]
        guard body.count >= length else { return nil }
        return Req(path: String(first[1]), headers: headers, body: Data(body.prefix(length)))
    }
}

@Suite("Webhooks: echte URLSession (Loopback)", .serialized)
struct WebhookURLSessionTests {
    @Test("Redirect wird nicht verfolgt: 302 auf ein internes Ziel erreicht das Ziel nie")
    func redirectNotFollowed() async throws {
        let target = try LoopServer { _ in (200, [:]) }
        try await target.start()
        defer { target.stop() }
        let redirecting = try LoopServer { _ in (302, ["Location": "http://127.0.0.1:\(target.port)/landing"]) }
        try await redirecting.start()
        defer { redirecting.stop() }

        let transport = URLSessionWebhookTransport()
        let r = try await transport.send(WebhookRequest(url: URL(string: "http://127.0.0.1:\(redirecting.port)/hook")!,
                                                        headers: ["Content-Type": "application/json"], body: Data("{}".utf8)))
        #expect(r.statusCode == 302)
        #expect(redirecting.hits == ["/hook"] && target.hits.isEmpty)

        // über den Dispatcher: Fehlversuch `redirect_blocked`, Ziel unberührt
        let rig = Rig(endpoints: [endpoint(url: "http://127.0.0.1:\(redirecting.port)/hook")])
        let live = WebhookDispatcher(outbox: rig.outbox, secrets: rig.secrets, transport: transport,
                                     config: { WebhookConfig(endpoints: [endpoint(url: "http://127.0.0.1:\(redirecting.port)/hook")]) },
                                     access: { MCPAccessSettings(dictations: true) }, privacy: { AgentPrivacy() }, now: { rig.clock.now })
        live.emit(WebhookPermit.dictation(row(), access: MCPAccessSettings(dictations: true))!)
        _ = await live.deliverDue()
        #expect(rig.outbox.log().first?.lastError == "redirect_blocked" && target.hits.isEmpty)
    }

    @Test("Ende zu Ende: Testereignis kommt signiert an, ohne Outbox")
    func testEventEndToEnd() async throws {
        let received = ReceivedBox()
        let capturing = try LoopServer { req in received.set(req); return (204, [:]) }
        try await capturing.start()
        defer { capturing.stop() }
        let url = "http://127.0.0.1:\(capturing.port)/hook"
        let rig = Rig(endpoints: [endpoint(url: url)])
        let live = WebhookDispatcher(outbox: rig.outbox, secrets: rig.secrets, transport: URLSessionWebhookTransport(),
                                     config: { WebhookConfig(sourceDevice: "tell-e2e", endpoints: [endpoint(url: url)]) },
                                     access: { MCPAccessSettings() }, privacy: { AgentPrivacy() }, now: { Date() })
        let result = await live.sendTestEvent(to: "ep-1")
        #expect(result == WebhookDeliveryResult(ok: true, httpCode: 204))
        let req = try #require(received.get())
        #expect(req.headers["x-tell-event"] == "webhook.test" && req.headers["user-agent"] == "Tell-Webhooks/1")
        #expect(WebhookSigner.verify(secret: secret, timestamp: req.headers["x-tell-timestamp"], signature: req.headers["x-tell-signature-256"],
                                     body: req.body))
        let env = json(req.body)
        #expect(env["event"] as? String == "webhook.test" && env["resource_id"] as? String == "ep-1" && env["payload_mode"] as? String == "id_only")
        #expect(env["source_device"] as? String == "tell-e2e" && (env["data"] as? [String: String]) == ["resource": "test"])
        #expect(!rig.outbox.exists)
        #expect(await live.sendTestEvent(to: "gibt-es-nicht") == WebhookDeliveryResult(ok: false, error: "endpoint_unknown"))
    }
}

private final class ReceivedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var req: LoopServer.Req?
    func set(_ r: LoopServer.Req) { lock.withLock { req = r } }
    func get() -> LoopServer.Req? { lock.withLock { req } }
}

private final class PrivacyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = AgentPrivacy()
    func set(_ p: AgentPrivacy) { lock.withLock { value = p } }
    func get() -> AgentPrivacy { lock.withLock { value } }
}

struct MeetingLifecycleWebhookTests {
    @Test(arguments: [MeetingPrivacyProfile.point, .kunde])
    func lockedBeforeReconnect(_ profile: MeetingPrivacyProfile) async throws {
        let rig = Rig(endpoints: [endpoint(mode: .inline)], steps: [.network])
        defer { try? FileManager.default.removeItem(at: rig.home) }
        let archive = rig.archive
        var m = meeting(.privat)
        try #require(archive.save(m))
        let permit = try #require(WebhookPermit.meeting(m, event: .transcriptReady))
        try #require(rig.dispatcher.emit(permit) == 1)
        try #require(await rig.dispatcher.deliverDue() == WebhookRunSummary(retrying: 1))
        let locked = m.changeProfile(to: profile)
        try #require(locked)
        try #require(archive.save(m))
        rig.clock.advance(10)
        #expect(await rig.dispatcher.deliverDue() == WebhookRunSummary(cancelled: 1))
        #expect(rig.transport.requests.count == 1)
        #expect(rig.outbox.count(.pending) == 0)
    }

    @Test(arguments: ["shares", "cleanup", "journal", "protected"])
    func unverifiedStatusBlocksRetry(_ fault: String) async throws {
        let rig = Rig(endpoints: [endpoint(mode: .inline)], steps: [.network])
        defer { try? FileManager.default.removeItem(at: rig.home) }
        let m = meeting(.privat)
        try #require(rig.archive.save(m))
        let permit = try #require(WebhookPermit.meeting(m, event: .transcriptReady))
        try #require(rig.dispatcher.emit(permit) == 1)
        try #require(await rig.dispatcher.deliverDue() == WebhookRunSummary(retrying: 1))
        let broken = Data("invalid".utf8)
        switch fault {
        case "shares": try broken.write(to: rig.archive.dir.appendingPathComponent("agent-shares.json"))
        case "cleanup": try broken.write(to: rig.archive.dir.appendingPathComponent(".pending-cleanup.json"))
        case "journal": try broken.write(to: rig.archive.url(m.id))
        default:
            let db = MeetingDatabase(directory: rig.archive.dir.deletingLastPathComponent())
            _ = try db.save(meeting(.point))
        }
        rig.clock.advance(10)
        #expect(await rig.dispatcher.deliverDue() == WebhookRunSummary(cancelled: 1))
        #expect(rig.transport.requests.count == 1)
        #expect(rig.dispatcher.emit(permit) == 0)
    }

    @Test func tightenedDuringResolution() async throws {
        let ep = endpoint(mode: .inline)
        let rig = Rig(endpoints: [ep])
        defer { try? FileManager.default.removeItem(at: rig.home) }
        let archive = rig.archive
        try #require(archive.save(meeting(.privat)))
        let dispatcher = WebhookDispatcher(outbox: rig.outbox, secrets: rig.secrets, transport: rig.transport,
                                          config: { WebhookConfig(sourceDevice: "test", endpoints: [ep]) },
                                          access: { MCPAccessSettings() }, privacy: { AgentPrivacy() }, archive: archive,
                                          resolver: { _ in
            _ = archive.save(meeting(.kunde))
            return ["93.184.216.34"]
        })
        let permit = try #require(WebhookPermit.meeting(meeting(.privat), event: .transcriptReady))
        try #require(dispatcher.emit(permit) == 1)
        #expect(await dispatcher.deliverDue() == WebhookRunSummary(cancelled: 1))
        #expect(rig.transport.requests.isEmpty)
        #expect(dispatcher.emit(permit) == 0)
    }

    @Test func noReadyEventForUnresolvedGap() {
        var m = meeting(.privat)
        m.markers.append(.init(kind: .gap, t: 12, detail: "Text fehlt · Mikrofon"))
        #expect(WebhookPermit.meeting(m, event: .meetingCompleted) != nil)
        #expect(WebhookPermit.meeting(m, event: .transcriptReady) == nil)
        m.markers[m.markers.count - 1].detail += MeetingAudioRecovery.recoveredSuffix
        #expect(WebhookPermit.meeting(m, event: .transcriptReady) != nil)
        m.markers.append(.init(kind: .gap, t: 13, detail: "Systemton fehlt ab 00:13"))
        #expect(WebhookPermit.meeting(m, event: .transcriptReady) == nil)
    }

    @Test func noReadyEventWhileStillRecording() {
        #expect(WebhookPermit.meeting(meeting(.privat, ended: false), event: .transcriptReady) == nil)
    }

    @Test func replayAcrossRestartAndReconnect() async throws {
        let endpoints = [endpoint("a"), endpoint("b", mode: .inline)]
        let rig = Rig(endpoints: endpoints, steps: [.network, .network])
        defer { try? FileManager.default.removeItem(at: rig.home) }
        try #require(rig.archive.save(meeting(.privat)))
        let ready = try #require(WebhookPermit.meeting(meeting(.privat), event: .transcriptReady))
        #expect(rig.dispatcher.emit(ready) == 2)
        _ = await rig.dispatcher.deliverDue()
        #expect(rig.outbox.log().map(\.status) == [.pending, .pending])

        let cfg = WebhookConfig(sourceDevice: "tell-test", endpoints: endpoints)
        let clock = rig.clock
        clock.advance(5)
        let reopened = WebhookDispatcher(outbox: WebhookOutbox(url: rig.outbox.url), secrets: rig.secrets,
                                         transport: rig.transport, config: { cfg }, access: { MCPAccessSettings() },
                                         privacy: { AgentPrivacy() }, archive: rig.archive, resolver: { _ in ["93.184.216.34"] }, now: { clock.now })
        #expect(reopened.emit(ready) == 0)
        #expect(await reopened.deliverDue() == WebhookRunSummary(delivered: 2))
        #expect(reopened.emit(ready) == 0)
        #expect(await reopened.deliverDue() == WebhookRunSummary())
        #expect(rig.transport.requests.count == 4)
        #expect(Set(rig.outbox.log().map(\.eventID)).count == 1)
        let completed = try #require(WebhookPermit.meeting(meeting(.privat), event: .meetingCompleted))
        #expect(reopened.emit(completed) == 2)
        #expect(reopened.emit(completed) == 0)
    }
}
