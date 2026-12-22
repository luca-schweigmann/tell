import Foundation
import CryptoKit
import TellMeetings
import TellCore

// MARK: - Transport

public struct WebhookRequest: Sendable, Equatable {
    public var url: URL
    public var headers: [String: String]
    public var body: Data
    var pinnedAddress: String?
    var stillAllowed: (@Sendable () -> Bool)?

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.url == rhs.url && lhs.headers == rhs.headers && lhs.body == rhs.body && lhs.pinnedAddress == rhs.pinnedAddress
    }
}

public struct WebhookResponse: Sendable, Equatable {
    public var statusCode: Int
    public init(statusCode: Int) { self.statusCode = statusCode }
}

public enum WebhookTransportError: Error, Sendable, Equatable {
    case timeout
    case blockedTarget
    case revoked
    case network
}

/// Austauschbarer HTTP-Weg (Tests: deterministisch, produktiv: `URLSessionWebhookTransport`)
public protocol WebhookHTTPTransport: Sendable {
    func send(_ request: WebhookRequest) async throws -> WebhookResponse
}

/// Produktiv: eigene `URLSession`, 10 s Timeout, keine Weiterleitungen (SSRF per 302), kein Cookie-Speicher, kein Cache
public struct URLSessionWebhookTransport: WebhookHTTPTransport {
    public static let timeout: TimeInterval = 10
    private let session: URLSession

    public init() {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = Self.timeout
        c.timeoutIntervalForResource = Self.timeout
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        c.waitsForConnectivity = false
        session = URLSession(configuration: c)
    }

    /// Lehnt jede Weiterleitung ab: der Task endet mit der 3xx-Antwort selbst
    private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    public func send(_ request: WebhookRequest) async throws -> WebhookResponse {
        // zweite Absicherung neben dem Dispatcher: auch ein direkter Aufruf sendet nie an ein verbotenes Ziel
        guard case .success = WebhookTargetValidator.validate(request.url.absoluteString) else { throw WebhookTransportError.blockedTarget }
        if let address = request.pinnedAddress {
            return try await PinnedWebhook.send(request, address: address)
        }
        #if os(iOS)
        throw WebhookTransportError.blockedTarget
        #else
        var r = URLRequest(url: request.url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: Self.timeout)
        r.httpMethod = "POST"
        r.httpBody = request.body
        r.httpShouldHandleCookies = false
        for (k, v) in request.headers { r.setValue(v, forHTTPHeaderField: k) }
        do {
            let (_, response) = try await session.data(for: r, delegate: NoRedirect())
            guard let http = response as? HTTPURLResponse else { throw WebhookTransportError.network }
            return WebhookResponse(statusCode: http.statusCode)
        } catch let e as WebhookTransportError {
            throw e
        } catch let e as URLError where e.code == .timedOut {
            throw WebhookTransportError.timeout
        } catch {
            throw WebhookTransportError.network
        }
        #endif
    }
}

/// Löst einen Namen in numerische Adressen auf (Tests: fest vorgegeben)
public typealias WebhookHostResolver = @Sendable (String) -> [String]

public func systemWebhookResolve(_ host: String) -> [String] {
    var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0, ai_addrlen: 0,
                         ai_canonname: nil, ai_addr: nil, ai_next: nil)
    var head: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, nil, &hints, &head) == 0, let first = head else { return [] }
    defer { freeaddrinfo(head) }
    var out: [String] = []
    var cur: UnsafeMutablePointer<addrinfo>? = first
    while let p = cur {
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if p.pointee.ai_family == AF_INET {
            p.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sa in
                var a = sa.pointee.sin_addr
                if inet_ntop(AF_INET, &a, &buf, socklen_t(buf.count)) != nil { out.append(String(cString: buf)) }
            }
        } else if p.pointee.ai_family == AF_INET6 {
            p.pointee.ai_addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sa in
                var a = sa.pointee.sin6_addr
                if inet_ntop(AF_INET6, &a, &buf, socklen_t(buf.count)) != nil { out.append(String(cString: buf)) }
            }
        }
        cur = p.pointee.ai_next
    }
    return out
}

// MARK: - Dispatcher

public struct WebhookDeliveryResult: Sendable, Equatable {
    public var ok: Bool
    public var httpCode: Int?
    /// kurzer Fehlercode (`http_500`, `timeout`, `secret_missing` …), nie Inhalt
    public var error: String?
}

public struct WebhookRunSummary: Sendable, Equatable {
    public var delivered = 0
    public var retrying = 0
    public var dead = 0
    public var cancelled = 0
}

/// Reiht Ereignisse ein (`emit`, nur mit `WebhookPermit`) und stellt fällige Zustellungen zu (`deliverDue`).
/// Ohne aktiven Endpunkt passiert nichts: weder eine Datenbank noch ein Netzaufruf.
public final class WebhookDispatcher: Sendable {
    private let config: @Sendable () -> WebhookConfig
    private let secrets: WebhookSecretStore
    private let transport: WebhookHTTPTransport
    private let resolver: WebhookHostResolver
    private let access: @Sendable () -> MCPAccessSettings
    private let privacy: @Sendable () -> AgentPrivacy
    private let agents: (@Sendable () -> AgentAccess)?
    private let now: @Sendable () -> Date
    public let outbox: WebhookOutbox
    private let busy = Busy()
    private let meetings: MeetingCleanup
    public struct MobilePolicy: Sendable {
        let privateNetwork: @Sendable () -> Bool
        let permits: @Sendable (WebhookPermit.Resource, String, WebhookEvent, WebhookJSON?) -> Bool

        public init(privateNetwork: @escaping @Sendable () -> Bool,
                    permits: @escaping @Sendable (WebhookPermit.Resource, String, WebhookEvent, WebhookJSON?) -> Bool) {
            self.privateNetwork = privateNetwork
            self.permits = permits
        }
    }
    private let history: DictationHistory?
    private let mobile: MobilePolicy?

    // Ein alter Outbox-Eintrag ist kein Freigabebeleg. Auch während des Profilwechsels
    // und bei unlesbarem Journal oder Sperrstatus bleibt der Inhalt auf dem Gerät.
    private func allowsMeeting(_ id: String, event: WebhookEvent) -> Bool {
        if let mobile { return mobile.permits(.meeting, id, event, nil) }
        do {
            guard MeetingID.isSafe(id), try !meetings.heldFromMirroring().contains(id),
                  try !meetings.database.hasProtectedCopy(id) else { return false }
            let share = try meetings.shares.checkedRecords()[id]
            let gate = gate()
            if event == .meetingDeleted {
                guard gate.isOpen(.meetings),
                      (share == nil && gate.agents.meetings == .on) || (share?.isExcluded == true && share?.revokedByDeletion == true),
                      meetings.archive.isAbsent(id), try meetings.database.meeting(id) == nil else { return false }
                return true
            }
            guard share?.isExcluded != true, let m = meetings.archive.exportableMeeting(id) else { return false }
            if event == .meetingCreated || event == .meetingUpdated {
                guard gate.meeting(m, share) else { return false }
            }
            return WebhookPermit.meetingTime(m, event: event) != nil
        } catch { return false }
    }

    // Gleicher Übergang nach einem Neustart, gleiche IDs. Die Outbox fügt atomar nur neue IDs ein.
    private static func stableID(_ fields: [String]) -> String {
        var bytes = Array(SHA256.hash(data: Data(fields.joined(separator: "\0").utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }.uuidString.lowercased()
    }

    private final class Busy: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        func acquire() -> Bool { lock.withLock { if on { return false }; on = true; return true } }
        func release() { lock.withLock { on = false } }
    }

    public init(outbox: WebhookOutbox = WebhookOutbox(), secrets: WebhookSecretStore = KeychainWebhookSecretStore(),
                transport: WebhookHTTPTransport = URLSessionWebhookTransport(),
                config: @escaping @Sendable () -> WebhookConfig = { WebhookConfig.load() },
                access: @escaping @Sendable () -> MCPAccessSettings = { MCPAccessSettings.load() },
                privacy: @escaping @Sendable () -> AgentPrivacy = { AgentPrivacyStore().load() },
                archive: MeetingArchive = MeetingArchive(),
                agents: (@Sendable () -> AgentAccess)? = nil,
                history: DictationHistory? = nil,
                mobile: MobilePolicy? = nil,
                resolver: @escaping WebhookHostResolver = systemWebhookResolve,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.history = history
        self.mobile = mobile
        meetings = MeetingCleanup(archive: archive, database: MeetingDatabase(directory: archive.dir.deletingLastPathComponent()),
                                  shares: AgentShareStore(url: archive.dir.appendingPathComponent("agent-shares.json")),
                                  audioRoot: archive.dir.appendingPathComponent("audio"))
        self.outbox = outbox; self.secrets = secrets; self.transport = transport; self.config = config
        self.access = access; self.privacy = privacy; self.agents = agents; self.resolver = resolver; self.now = now
    }

    /// Dieselbe Prüfstelle wie MCP und CLI
    private func gate() -> AgentGate { AgentGate(agents: agents?(), privacy: privacy(), lists: access()) }

    // MARK: Einreihen

    /// Eine Zustellung je aktivem, abonniertem Endpunkt. Rückgabe: Zahl der eingereihten Zustellungen (0 = nichts passiert).
    @discardableResult
    public func emit(_ permit: WebhookPermit) -> Int {
        let cfg = config()
        // Die Sperrliste hat das Permit schon belegt, `deliverDue` prüft sie vor dem Senden noch einmal
        let gate = mobile == nil && permit.resource != .meeting ? AgentGate(agents: agents?(), privacy: privacy(), lists: MCPAccessSettings(dictations: true)) : gate()
        guard gate.event(permit.resource, id: permit.resourceID, key: permit.privacyKey) else { return 0 }
        let targets = cfg.activeEndpoints(secrets: secrets).filter { $0.subscribes(to: permit.event) }
        guard !targets.isEmpty else { return 0 }
        let meeting = permit.resource == .meeting
        guard !meeting || allowsMeeting(permit.resourceID, event: permit.event) else { return 0 }
        let stable = (meeting && permit.event != .meetingUpdated && permit.event != .meetingDeleted) || (mobile != nil && permit.resource == .dictation)
        let eventID = stable ? Self.stableID([cfg.sourceDevice, permit.event.rawValue, permit.privacyKey ?? permit.resourceID])
                             : UUID().uuidString.lowercased()
        var queued = 0
        for ep in targets {
            if let mobile {
                guard WebhookTargetValidator.mobileTarget(ep.url, privateNetwork: mobile.privateNetwork()) != nil,
                      mobile.permits(permit.resource, permit.resourceID, permit.event, permit.inline["text"]) else { continue }
            }
            let mode = permit.event.requiresIDOnly ? WebhookPayloadMode.idOnly : ep.payloadMode
            var data: [String: WebhookJSON] = mode == .inline ? permit.inline : [:]
            data["resource"] = .string(permit.resource.rawValue)
            let envelope = WebhookEnvelope(eventID: eventID, event: permit.event, occurredAt: permit.occurredAt.formatted(.iso8601),
                                           sourceDevice: cfg.sourceDevice, resourceID: permit.resourceID, payloadMode: mode,
                                           data: data)
            guard let body = try? envelope.body() else { continue }
            let deliveryID = stable ? Self.stableID([eventID, ep.id]) : UUID().uuidString.lowercased()
            if meeting && (!self.gate().event(.meeting, id: permit.resourceID, key: nil)
                           || !allowsMeeting(permit.resourceID, event: permit.event)) { continue }
            if outbox.enqueue(id: deliveryID, endpointID: ep.id, event: permit.event.rawValue,
                              resource: permit.resource.rawValue, eventID: eventID, body: body,
                              privacyKey: permit.privacyKey, at: now()) { queued += 1 }
        }
        return queued
    }

    // MARK: Zustellen

    /// Alle fälligen Zustellungen (parallel), danach Status, Versuche und nächster Termin in der Outbox. Ein zweiter
    /// gleichzeitiger Aufruf kehrt sofort leer zurück.
    @discardableResult
    public func deliverDue() async -> WebhookRunSummary {
        var summary = WebhookRunSummary()
        guard busy.acquire() else { return summary }
        defer { busy.release() }
        // The desktop app and a headless reader may share this outbox.
        guard outbox.exists else { return summary }
        let fd = open(outbox.url.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return summary }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return summary }
        let cfg = config()
        let gate = gate()
        // Im Modus „Nur auf diesem Gerät“ bleiben ausstehende Zustellungen zurückgestellt ohne Fehlversuch.
        guard !gate.privacy.deviceOnly else { return summary }
        var work: [(WebhookOutbox.Due, WebhookEndpoint, WebhookEvent, String?)] = []
        for due in outbox.due(at: now()) {
            let e = due.entry
            // Widerruf gilt sofort: Endpunkt gelöscht oder aus, Abo weg, Diktat-Freigabe zurückgenommen
            guard let ep = cfg.endpoints.first(where: { $0.id == e.endpointID }), ep.enabled, let event = WebhookEvent(rawValue: e.event),
                  ep.subscribes(to: event) else {
                outbox.cancel(id: e.id, reason: "endpoint_changed", at: now()); summary.cancelled += 1; continue
            }
            guard let envelope = try? JSONDecoder().decode(WebhookEnvelope.self, from: due.body),
                  envelope.event == event, envelope.data["resource"] == .string(e.resource),
                  let resource = WebhookPermit.Resource(rawValue: e.resource),
                  !event.requiresIDOnly || (resource == .meeting && envelope.payloadMode == .idOnly && envelope.data.count == 1),
                  gate.event(resource, id: envelope.resourceID, key: e.privacyKey),
                  resource != .meeting || allowsMeeting(envelope.resourceID, event: event) else {
                outbox.cancel(id: e.id, reason: "access_revoked", at: now()); summary.cancelled += 1; continue
            }
            work.append((due, ep, event, resource == .meeting ? envelope.resourceID : nil))
        }
        let results = await withTaskGroup(of: (String, WebhookDeliveryResult).self) { group in
            for (due, ep, event, meetingID) in work {
                group.addTask {
                    let result = await self.attempt(ep, deliveryID: due.entry.id, event: event, body: due.body, meetingID: meetingID, privacyKey: due.entry.privacyKey)
                    return (due.entry.id, result)
                }
            }
            var out: [String: WebhookDeliveryResult] = [:]
            for await (id, r) in group { out[id] = r }
            return out
        }
        for (due, _, _, _) in work {
            guard let r = results[due.entry.id] else { continue }
            if r.error == "meeting_locked" {
                outbox.cancel(id: due.entry.id, reason: "access_revoked", at: now())
                summary.cancelled += 1
            } else if r.ok, let code = r.httpCode {
                outbox.markDelivered(id: due.entry.id, httpCode: code, at: now()); summary.delivered += 1
            } else if r.error == "access_revoked" {
                outbox.cancel(id: due.entry.id, reason: "access_revoked", at: now()); summary.cancelled += 1
            } else if r.error == "device_only" {
                continue
            } else if outbox.markFailure(id: due.entry.id, httpCode: r.httpCode, error: r.error ?? "unknown", at: now()) == .dead {
                summary.dead += 1
            } else {
                summary.retrying += 1
            }
        }
        return summary
    }

    /// Testereignis direkt an einen Endpunkt (auch ausgeschaltet), ohne Outbox und ohne Inhalt
    public func sendTestEvent(to endpointID: String) async -> WebhookDeliveryResult {
        let cfg = config()
        guard let ep = cfg.endpoints.first(where: { $0.id == endpointID }) else { return WebhookDeliveryResult(ok: false, error: "endpoint_unknown") }
        let envelope = WebhookEnvelope(eventID: UUID().uuidString.lowercased(), event: .test, occurredAt: now().formatted(.iso8601),
                                       sourceDevice: cfg.sourceDevice, resourceID: ep.id, payloadMode: .idOnly,
                                       data: ["resource": .string("test")])
        guard let body = try? envelope.body() else { return WebhookDeliveryResult(ok: false, error: "encode_failed") }
        return await attempt(ep, deliveryID: UUID().uuidString.lowercased(), event: .test, body: body)
    }

    /// Ein Sendeversuch: Ziel prüfen, DNS gegen die Sperrliste prüfen, Secret holen (fail-closed), signieren, senden
    func attempt(_ ep: WebhookEndpoint, deliveryID: String, event: WebhookEvent, body: Data, meetingID: String? = nil, privacyKey: String? = nil) async -> WebhookDeliveryResult {
        func fail(_ code: String, _ http: Int? = nil) -> WebhookDeliveryResult { WebhookDeliveryResult(ok: false, httpCode: http, error: code) }
        func meetingAllowed() -> Bool {
            guard let id = meetingID else { return true }
            return config().endpoints.contains(ep) && gate().event(.meeting, id: id, key: nil)
                && allowsMeeting(id, event: event)
        }
        guard !privacy().deviceOnly else { return fail("device_only") }
        guard meetingAllowed() else { return fail("meeting_locked") }
        guard case .success(let target) = WebhookTargetValidator.validate(ep.url) else { return fail("target_rejected") }
        guard let secret = secrets.usableSecret(for: ep.secretRef) else { return fail("secret_missing") }
        let privateNetwork = mobile?.privateNetwork() ?? false
        var pinned: String?
        if mobile != nil {
            guard WebhookTargetValidator.mobileTarget(ep.url, privateNetwork: privateNetwork) != nil else { return fail("target_blocked") }
            let addresses = target.needsResolution ? resolver(target.host) : [target.host]
            guard let address = addresses.first else { return fail("dns_failed") }
            guard addresses.allSatisfy({ WebhookTargetValidator.mobileAddress($0, privateNetwork: privateNetwork) })
            else { return fail("target_blocked") }
            pinned = address
        } else if target.needsResolution {
            let addresses = resolver(target.host)
            if addresses.isEmpty { return fail("dns_failed") }
            if addresses.contains(where: WebhookTargetValidator.isBlocked) { return fail("target_blocked") }
        }
        guard meetingAllowed() else { return fail("meeting_locked") }
        let ts = Int(now().timeIntervalSince1970)
        var request = WebhookRequest(url: target.url, headers: [
            "Content-Type": "application/json; charset=utf-8", "User-Agent": "Tell-Webhooks/1",
            "X-Tell-Event": event.rawValue, "X-Tell-Delivery": deliveryID, "X-Tell-Timestamp": String(ts),
            "X-Tell-Signature-256": WebhookSigner.signature(secret: secret, timestamp: ts, body: body),
        ], body: body)
        do {
            guard !privacy().deviceOnly else { return fail("device_only") }
            if let history, event == .dictationCreated {
                guard let envelope = try? JSONDecoder().decode(WebhookEnvelope.self, from: body),
                      let id = Int(envelope.resourceID), let row = history.row(id: id),
                      let permit = WebhookPermit.dictation(row, access: access()), permit.privacyKey == privacyKey,
                      gate().event(.dictation, id: envelope.resourceID, key: privacyKey) else { return fail("access_revoked") }
            }
            if let mobile {
                let allowed: @Sendable () -> Bool = { [weak self] in
                    guard let self, !self.privacy().deviceOnly, self.config().endpoints.contains(ep),
                          mobile.privateNetwork() == privateNetwork else { return false }
                    if event == .test { return true }
                    guard let envelope = try? JSONDecoder().decode(WebhookEnvelope.self, from: body),
                          case .string(let name) = envelope.data["resource"], let resource = WebhookPermit.Resource(rawValue: name)
                    else { return false }
                    return self.gate().event(resource, id: envelope.resourceID, key: privacyKey)
                        && mobile.permits(resource, envelope.resourceID, event, envelope.data["text"])
                }
                guard allowed() else { return fail("access_revoked") }
                request.stillAllowed = allowed
            }
            request.pinnedAddress = pinned
            let code = try await transport.send(request).statusCode
            switch code {
            case 200..<300: return WebhookDeliveryResult(ok: true, httpCode: code)
            case 300..<400: return fail("redirect_blocked", code)
            default: return fail("http_\(code)", code)
            }
        } catch WebhookTransportError.revoked {
            return fail("access_revoked")
        } catch WebhookTransportError.timeout {
            return fail("timeout")
        } catch WebhookTransportError.blockedTarget {
            return fail("target_blocked")
        } catch {
            return fail("network_error")
        }
    }
}
