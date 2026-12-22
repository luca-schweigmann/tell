import Combine
import Foundation
import TellClips
import TellCore
import TellMCP
import TellMeetings

/// Webhook-Anbindung der App an die Engine in `TellMCP` (`WebhookConfig`, `WebhookOutbox`, `WebhookDispatcher`).
///
/// **Ohne Endpunkt kostet das nichts:** solange `webhooks.json` fehlt, passiert bei Diktat und Clip genau ein Dateitest. Es
/// gibt keinen Timer, keine `webhooks-outbox.db`, kein Netz. Erst mit einem aktiven Endpunkt reiht `emit` ein und stellt sofort
/// zu; ein Warte-Task läuft nur, solange Wiederholungen in der Outbox offen sind.
@MainActor
final class WebhookService: ObservableObject {
    /// Der Dienst der App. Offscreen-Renders tauschen ihn kurz gegen `preview(...)` (nie Dateien, nie Netz).
    static var shared = WebhookService()

    /// Letzter bekannter Zustand einer Zustellung für die Zeile in den Einstellungen
    struct Delivery: Equatable {
        enum State: Equatable { case none, ok, retrying, failed }
        var state: State
        var detail: String
    }

    enum AddError: Error, Equatable {
        case target(WebhookTargetError)
        case noEvents
        case secretNotStored
        case notSaved
    }

    @Published private(set) var endpoints: [WebhookEndpoint] = []
    @Published private(set) var delivery: [String: Delivery] = [:]
    @Published private(set) var testing: Set<String> = []

    /// Läuft gerade ein Zustell-Task (Zustellung oder Warten auf die nächste Wiederholung)?
    private(set) var pumping = false
    private var again = false
    private var sleeper: Task<Void, Never>?
    private var tests: [String: (result: WebhookDeliveryResult, at: Date)] = [:]
    private let isPreview: Bool
    private let secrets: WebhookSecretStore
    private lazy var dispatcher = WebhookDispatcher(secrets: secrets, privacy: {
        var p = AgentPrivacyStore().load()
        if UserDefaults.standard.bool(forKey: "incognitoMode") { p.deviceOnly = true }
        return p
    }, agents: { AgentAccessStore().load() }, history: .shared)

    /// Produktiv: Schlüsselbund. `TELL_WEBHOOK_SECRET_FILE` ersetzt ihn nur zusammen mit `SUPERWISPR_HOME` (isolierter
    /// Headless-E2E-Lauf ohne Schlüsselbund-Dialog), nie im normalen Betrieb.
    init() {
        isPreview = false
        let env = ProcessInfo.processInfo.environment
        if let file = env["TELL_WEBHOOK_SECRET_FILE"], !file.isEmpty, let home = env["SUPERWISPR_HOME"], !home.isEmpty {
            secrets = FileWebhookSecretStore(url: URL(fileURLWithPath: file))
        } else {
            secrets = KeychainWebhookSecretStore()
        }
        endpoints = WebhookConfig.load().endpoints
    }

    /// Fester Beispielzustand für Renders
    private init(preview endpoints: [WebhookEndpoint], delivery: [String: Delivery]) {
        isPreview = true
        secrets = InMemoryWebhookSecretStore()
        self.endpoints = endpoints
        self.delivery = delivery
    }

    static func preview(endpoints: [WebhookEndpoint], delivery: [String: Delivery]) -> WebhookService {
        WebhookService(preview: endpoints, delivery: delivery)
    }

    /// Gibt es überhaupt eine Konfiguration? Ein Dateitest, ohne Datei endet jede `emit…` hier.
    private var configured: Bool {
        !isPreview && FileManager.default.fileExists(atPath: WebhookConfig.defaultURL.path)
            && !AgentPrivacyStore().load().deviceOnly && !UserDefaults.standard.bool(forKey: "incognitoMode")
    }

    var outbox: WebhookOutbox { dispatcher.outbox }

    // MARK: Ereignisse

    /// Nach dem Speichern eines Diktats im Verlauf. Ob der Bereich an ist, prüft `AgentGate` im Dispatcher,
    /// nie für ausgeschlossene Apps, Kunde oder Lokal-Etiketten.
    func queueProfileDictation(id: Int) -> Bool {
        guard configured, let row = DictationHistory.shared.row(id: id),
              let permit = WebhookPermit.dictation(row, access: MCPAccessSettings.load()),
              dispatcher.emit(permit) > 0 else { return false }
        kick()
        return true
    }

    func emitDictation(id: Int, history: DictationHistory = .shared) {
        guard configured, let row = history.row(id: id) else { return }
        emit(WebhookPermit.dictation(row, access: MCPAccessSettings.load()))
    }

    /// Nach dem Beenden einer Clip-Aufnahme. Das Permit gibt es nie für Lokal-Profile, es trägt nie einen Pfad.
    func emitClip(_ manifest: ClipManifest, event: WebhookEvent = .clipCreated) {
        guard configured else { return }
        emit(WebhookPermit.clip(manifest, event: event))
    }

    /// Meeting-Ereignisse (`meeting.started`, `meeting.completed`, `transcript.ready`). POINT und Kunde liefern immer `nil`.
    func emitMeeting(_ meeting: Meeting, event: WebhookEvent) {
        guard configured else { return }
        if event == .meetingCreated || event == .meetingUpdated {
            guard let records = try? AgentShareStore().checkedRecords(),
                  AgentGate.load().meeting(meeting, records[meeting.id]) else { return }
        }
        emit(WebhookPermit.meeting(meeting, event: event))
    }

    /// `nil` (kein Permit) tut nichts: der Aufrufer reicht ein abgelehntes Permit unverändert durch.
    func emit(_ permit: WebhookPermit?) {
        guard configured, let permit else { return }
        if dispatcher.emit(permit) > 0 { kick() }
    }

    // MARK: Zustellen

    /// Nach dem App-Start: liegen noch offene Wiederholungen in der Outbox, weiter zustellen. Sonst nur Dateitests.
    func resumeIfNeeded() {
        guard configured, WebhookOutbox().exists, !WebhookConfig.load().activeEndpoints(secrets: secrets).isEmpty,
              outbox.count(.pending) > 0 else { return }
        kick()
    }

    /// Fällige Zustellungen jetzt, danach schlafen bis zur nächsten Wiederholung, solange eine offen ist
    private func kick() {
        guard !isPreview else { return }
        if pumping { again = true; sleeper?.cancel(); return }
        pumping = true
        Task { await pump() }
    }

    private func pump() async {
        repeat {
            again = false
            guard configured else { break }
            await dispatcher.deliverDue()
            refreshDelivery()
            if again { continue }
            guard configured, let next = outbox.nextAttempt() else { break }
            let nap = Task<Void, Never> { try? await Task.sleep(for: .seconds(max(1, next.timeIntervalSinceNow))) }
            sleeper = nap
            await nap.value
            sleeper = nil
            again = true
        } while again
        outbox.prune(olderThan: 7 * 86_400)
        pumping = false
    }

    /// Wartet, bis keine Zustellung mehr läuft oder ansteht (Probe und Tests)
    func waitUntilIdle(timeout: TimeInterval = 60) async {
        let end = Date().addingTimeInterval(timeout)
        while pumping, Date() < end { try? await Task.sleep(for: .milliseconds(50)) }
    }

    // MARK: Einstellungen

    /// Neuer Endpunkt: Ziel prüfen, Secret erzeugen und im Schlüsselbund ablegen, Konfiguration speichern. Das Secret kommt
    /// genau einmal zurück (zum Kopieren), danach steht es nirgends im Klartext.
    func add(url raw: String, events: [WebhookEvent], mode: WebhookPayloadMode) -> Result<(endpoint: WebhookEndpoint, secret: String), AddError> {
        guard !isPreview else { return .failure(.notSaved) }
        let target: WebhookTarget
        switch WebhookTargetValidator.validate(raw) {
        case .success(let t): target = t
        case .failure(let e): return .failure(.target(e))
        }
        let chosen = WebhookEvent.subscribable.filter(events.contains)
        guard !chosen.isEmpty else { return .failure(.noEvents) }
        let secret = generateWebhookSecret()
        let ref = "ep-\(UUID().uuidString.lowercased())"
        guard secrets.setSecret(secret, for: ref) else { return .failure(.secretNotStored) }
        let ep = WebhookEndpoint(id: String(UUID().uuidString.lowercased().prefix(8)), url: target.url.absoluteString, events: chosen,
                                 payloadMode: mode, enabled: true, secretRef: ref)
        var cfg = WebhookConfig.load()
        cfg.endpoints.append(ep)
        do { try cfg.save() } catch {
            secrets.removeSecret(for: ref)
            return .failure(.notSaved)
        }
        endpoints = cfg.endpoints
        return .success((ep, String(decoding: secret, as: UTF8.self)))
    }

    func setEnabled(_ on: Bool, id: String) {
        guard !isPreview else { return }
        var cfg = WebhookConfig.load()
        guard let i = cfg.endpoints.firstIndex(where: { $0.id == id }) else { return }
        cfg.endpoints[i].enabled = on
        guard (try? cfg.save()) != nil else { return }
        endpoints = cfg.endpoints
        settleOutbox()
    }

    func remove(id: String) {
        guard !isPreview else { return }
        var cfg = WebhookConfig.load()
        guard let ep = cfg.endpoints.first(where: { $0.id == id }) else { return }
        cfg.endpoints.removeAll { $0.id == id }
        guard (try? cfg.save()) != nil else { return }
        secrets.removeSecret(for: ep.secretRef)
        endpoints = cfg.endpoints
        delivery[id] = nil
        tests[id] = nil
        settleOutbox()
    }

    /// Widerruf gilt sofort: offene Zustellungen eines entfernten oder ausgeschalteten Endpunkts werden verworfen
    private func settleOutbox() {
        if WebhookOutbox().exists { kick() }
    }

    /// „Test senden“: direkt an den Endpunkt, ohne Outbox und ohne Inhalt
    @discardableResult
    func sendTest(id: String) async -> WebhookDeliveryResult? {
        guard !isPreview, !AgentPrivacyStore().load().deviceOnly else { return nil }
        testing.insert(id)
        let result = await dispatcher.sendTestEvent(to: id)
        tests[id] = (result, Date())
        testing.remove(id)
        refreshDelivery()
        return result
    }

    // MARK: Zustand der Zeilen

    func refreshDelivery() {
        guard !isPreview else { return }
        var next: [String: Delivery] = [:]
        let reader = WebhookOutbox()
        for ep in endpoints {
            let last = reader.exists ? reader.log(endpointID: ep.id, limit: 1).first : nil
            let test = tests[ep.id]
            if let test, test.at.timeIntervalSince1970 >= (last?.updatedAt ?? 0) {
                next[ep.id] = Self.delivery(test: test.result, at: test.at)
            } else if let last {
                next[ep.id] = Self.delivery(entry: last)
            }
        }
        delivery = next
    }

    static func delivery(test r: WebhookDeliveryResult, at: Date) -> Delivery {
        r.ok ? Delivery(state: .ok, detail: "Test zugestellt, \(ago(at))")
             : Delivery(state: .failed, detail: "Test fehlgeschlagen: \(reason(r.error ?? "unknown")), \(ago(at))")
    }

    static func delivery(entry e: WebhookOutbox.Entry) -> Delivery {
        let at = Date(timeIntervalSince1970: e.updatedAt)
        switch e.status {
        case .delivered: return Delivery(state: .ok, detail: "Zugestellt, \(ago(at))")
        case .pending: return Delivery(state: .retrying, detail: "Neuer Versuch folgt (\(reason(e.lastError ?? "unknown")))")
        case .dead: return Delivery(state: .failed, detail: "Fehlgeschlagen: \(reason(e.lastError ?? "unknown")), \(ago(at))")
        case .cancelled: return Delivery(state: .none, detail: "Verworfen, \(ago(at))")
        }
    }

    /// Kurzcode der Engine als ehrlicher deutscher Satzteil
    static func reason(_ code: String) -> String {
        if code.hasPrefix("http_") { return "HTTP \(code.dropFirst(5))" }
        switch code {
        case "target_rejected": return "Adresse nicht erlaubt"
        case "target_blocked": return "Ziel gesperrt"
        case "secret_missing": return "Secret fehlt"
        case "dns_failed": return "Adresse nicht auflösbar"
        case "timeout": return "Zeitüberschreitung"
        case "network_error": return "Netzwerkfehler"
        case "redirect_blocked": return "Weiterleitung blockiert"
        case "endpoint_unknown": return "Endpunkt unbekannt"
        default: return "unbekannter Fehler"
        }
    }

    private static func ago(_ date: Date) -> String {
        if Date().timeIntervalSince(date) < 5 { return "gerade eben" }
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "de_DE")
        f.unitsStyle = .short
        return f.localizedString(for: date, relativeTo: Date())
    }
}

/// Secret-Speicher als Datei (JSON `{ref: base64}`, 0600). Nur für den isolierten Headless-E2E-Lauf, siehe `WebhookService.init`.
final class FileWebhookSecretStore: WebhookSecretStore, @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()

    init(url: URL) { self.url = url }

    private func read() -> [String: String] {
        guard let data = try? Data(contentsOf: url), let map = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return map
    }

    private func write(_ map: [String: String]) -> Bool {
        guard let data = try? JSONEncoder().encode(map), (try? data.write(to: url, options: .atomic)) != nil else { return false }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return true
    }

    func secret(for ref: String) -> Data? { lock.withLock { read()[ref].flatMap { Data(base64Encoded: $0) } } }

    func setSecret(_ secret: Data, for ref: String) -> Bool {
        lock.withLock { var m = read(); m[ref] = secret.base64EncodedString(); return write(m) }
    }

    @discardableResult
    func removeSecret(for ref: String) -> Bool {
        lock.withLock { var m = read(); let had = m.removeValue(forKey: ref) != nil; return write(m) && had }
    }
}
