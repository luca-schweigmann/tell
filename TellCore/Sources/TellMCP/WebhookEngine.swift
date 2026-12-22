import CryptoKit
import Foundation
import Security
import TellClips
import TellCore
import TellSync
import TellMeetings

// Tell Webhooks (Contract `contract/events-v1.md`): Ereignisse, Privacy-Gate, Ziel-Prüfung, Signatur, Konfiguration.
// Zustell-Queue: `WebhookOutbox`, Versand: `WebhookDispatcher`. Standard aus, ohne aktiven Endpunkt passiert nichts.

// MARK: - Ereignisse und Envelope

public enum WebhookEvent: String, Codable, Sendable, CaseIterable {
    case dictationCreated = "dictation.created"
    case meetingCreated = "meeting.created"
    case meetingUpdated = "meeting.updated"
    case meetingDeleted = "meeting.deleted"

    var requiresIDOnly: Bool { self == .meetingCreated || self == .meetingUpdated || self == .meetingDeleted }

    case meetingStarted = "meeting.started"
    case meetingCompleted = "meeting.completed"
    case meetingFailed = "meeting.failed"
    case transcriptReady = "transcript.ready"
    case clipCreated = "clip.created"
    /// Ping aus den Einstellungen: nicht abonnierbar, nie mit Inhalt
    case test = "webhook.test"

    /// Abonnierbar sind nur die v1-Ereignisse
    public static var subscribable: [WebhookEvent] { allCases.filter { $0 != .test } }
}

public enum WebhookPayloadMode: String, Codable, Sendable {
    case idOnly = "id_only"
    case inline
}

/// Kleiner JSON-Wert, Sendable und deterministisch kodierbar (Schlüssel sortiert)
public enum WebhookJSON: Sendable, Equatable, Codable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([WebhookJSON])
    case object([String: WebhookJSON])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int.self) { self = .int(v) }
        else if let v = try? c.decode(Double.self) { self = .double(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([WebhookJSON].self) { self = .array(v) }
        else { self = .object(try c.decode([String: WebhookJSON].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
}

/// Das feste JSON-Objekt aus `events-v1.md`
public struct WebhookEnvelope: Codable, Sendable, Equatable {
    public static let schemaName = "tell.event.v1"

    public var schema: String = WebhookEnvelope.schemaName
    public var eventID: String
    public var event: WebhookEvent
    public var occurredAt: String
    public var sourceDevice: String
    public var resourceID: String
    public var payloadMode: WebhookPayloadMode
    public var data: [String: WebhookJSON]

    enum CodingKeys: String, CodingKey {
        case schema, event, data
        case eventID = "event_id", occurredAt = "occurred_at", sourceDevice = "source_device"
        case resourceID = "resource_id", payloadMode = "payload_mode"
    }

    /// Rohe Body-Bytes: sie werden signiert und unverändert gesendet (auch bei Wiederholung)
    public func body() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self)
    }
}

// MARK: - Privacy-Gate

/// Beleg, dass für genau diese Ressource ein Ereignis gesendet werden darf. Nur die Fabriken unten können ihn bauen, und
/// nur der Dispatcher nimmt ihn an: ohne Permit gibt es keinen Weg zur Outbox. Wie `CloudPermit`: für POINT und Kunde ist
/// er nicht konstruierbar, es gibt keinen Schalter, der das umgeht.
public struct WebhookPermit: Sendable, Equatable {
    public enum Resource: String, Sendable { case dictation, meeting, clip }

    public let event: WebhookEvent
    public let resource: Resource
    public let resourceID: String
    public let occurredAt: Date
    public let privacyKey: String?
    /// Felder für `payload_mode: inline`. Liegen erst im Permit, damit sie nie an einer Freigabe vorbei entstehen.
    let inline: [String: WebhookJSON]

    private init(event: WebhookEvent, resource: Resource, resourceID: String, occurredAt: Date,
                 privacyKey: String? = nil, inline: [String: WebhookJSON]) {
        self.event = event; self.resource = resource; self.resourceID = resourceID; self.occurredAt = occurredAt
        self.privacyKey = privacyKey; self.inline = inline
    }

    /// `dictation.created`: nur bei `access.dictations == true`, nie aus geschützten Apps, nie mit Kunde oder Lokal-Label
    /// (dieselbe Prüfung wie `AgentDictations.search`).
    public static func dictation(_ row: DictationHistory.Row, access: MCPAccessSettings) -> WebhookPermit? {
        guard access.dictations else { return nil }
        var access = access
        access.protectedLabels += ["POINT", "Lokal"]
        let text = (row.corrected ?? row.text ?? row.raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !AgentDictations.ProtectionFilter(access: access).blocks(row) else { return nil }
        var inline: [String: WebhookJSON] = ["text": .string(text)]
        if let app = row.app { inline["app"] = .string(app) }
        if let mode = row.mode { inline["mode"] = .string(mode) }
        return WebhookPermit(event: .dictationCreated, resource: .dictation, resourceID: String(row.id),
                             occurredAt: Date(timeIntervalSince1970: row.ts),
                             privacyKey: AgentPrivacy.historyID(row.id, row.ts), inline: inline)
    }

    public static func dictation(_ value: SyncDictation, access: MCPAccessSettings) -> WebhookPermit? {
        guard access.dictations, value.valid, !AgentDictations.ProtectionFilter(access: access).isProtected(value.text) else { return nil }
        return WebhookPermit(event: .dictationCreated, resource: .dictation, resourceID: value.id.uuidString,
                             occurredAt: Date(timeIntervalSince1970: value.createdAt),
                             privacyKey: value.id.uuidString, inline: ["text": .string(value.text)])
    }

    /// Validate the transition without rebuilding a long inline transcript on every retry.
    static func meetingTime(_ m: Meeting, event: WebhookEvent) -> Date? {
        switch m.profile {
        case .point, .kunde: return nil
        case .privat, .genai: break
        }
        switch event {
        case .meetingCreated, .meetingStarted: return m.startedAt
        case .meetingUpdated: return m.endedAt
        case .meetingDeleted: return nil
        case .meetingCompleted: return m.endedAt
        case .meetingFailed:
            guard let notice = m.resultNotice, notice.phase != .ready else { return nil }
            return m.endedAt
        case .transcriptReady:
            guard let notice = m.resultNotice, notice.phase == .ready,
                  MeetingAudioRecovery.transcriptReady(m) else { return nil }
            return Date(timeIntervalSince1970: Double(notice.changedAtMS) / 1000)
        case .dictationCreated, .clipCreated, .test: return nil
        }
    }

    /// POINT und Kunde bleiben für alle Meeting-Ereignisse gesperrt.
    public static func meeting(_ m: Meeting, event: WebhookEvent, at now: Date = Date()) -> WebhookPermit? {
        guard let at = meetingTime(m, event: event) else { return nil }
        let iso = { (d: Date) in WebhookJSON.string(d.formatted(.iso8601)) }
        var inline: [String: WebhookJSON] = ["title": .string(m.title)]
        switch event {
        case .meetingCreated, .meetingUpdated:
            return WebhookPermit(event: event, resource: .meeting, resourceID: m.id, occurredAt: now, inline: [:])
        case .meetingDeleted: return nil
        case .meetingStarted:
            inline["started_at"] = iso(m.startedAt)
        case .meetingFailed:
            inline = [:]
        case .meetingCompleted:
            inline["started_at"] = iso(m.startedAt)
            inline["ended_at"] = iso(at)
            inline["segment_count"] = .int(m.segments.count)
        case .transcriptReady:
            inline["segments"] = .array(m.segments.map { s in
                .object(["id": .string(s.id), "start_ms": .int(Int((s.t0 * 1000).rounded())), "end_ms": .int(Int((s.t1 * 1000).rounded())),
                         "channel": .string(MeetingAgentJSON.channel(s)), "text": .string(s.text)])
            })
        case .dictationCreated, .clipCreated, .test: return nil
        }
        return WebhookPermit(event: event, resource: .meeting, resourceID: m.id, occurredAt: at, inline: inline)
    }

    public static func deleted(_ proof: MeetingCleanup.Deletion) -> WebhookPermit {
        WebhookPermit(event: .meetingDeleted, resource: .meeting, resourceID: proof.id, occurredAt: proof.date, inline: [:])
    }

    /// `clip.created` und `transcript.ready` für Clips. Lokal-Profile: `nil`. Nie ein Dateipfad, nie Frames oder Audio, nie
    /// der Fenstertitel der Quelle; Transkript nur aus Abschnitten ganz im Ausschnitt.
    public static func clip(_ c: ClipManifest, event: WebhookEvent, transcript: [ClipTranscriptSegment] = [], at now: Date = Date())
        -> WebhookPermit? {
        guard !c.policy.isOfflineOnly, c.state != .recording else { return nil }
        var inline: [String: WebhookJSON] = [:]
        if let t = c.title { inline["title"] = .string(t) }
        switch event {
        case .clipCreated:
            inline["duration_s"] = .double((c.duration * 10).rounded() / 10)
            inline["created_at"] = .string(c.createdAt.formatted(.iso8601))
        case .transcriptReady:
            let kept = ClipTranscript.contained(transcript, in: c.trim)
            guard !kept.isEmpty else { return nil }
            inline["segments"] = .array(kept.map {
                .object(["start_ms": .int(Int(($0.start * 1000).rounded())), "end_ms": .int(Int(($0.end * 1000).rounded())), "text": .string($0.text)])
            })
        default: return nil
        }
        return WebhookPermit(event: event, resource: .clip, resourceID: c.id.uuidString.lowercased(),
                             occurredAt: event == .clipCreated ? c.createdAt : now, inline: inline)
    }
}

// MARK: - Ziel-Prüfung (SSRF)

public enum WebhookTargetError: Error, Sendable, Equatable {
    case invalidURL
    case schemeNotAllowed
    case credentialsInURL
    case hostNotAllowed
    case ambiguousAddress
    case blockedAddress
}

/// Eine geprüfte Ziel-URL. Nur `WebhookTargetValidator.validate` baut sie.
public struct WebhookTarget: Sendable, Equatable {
    public let url: URL
    public let host: String
    public let isLoopback: Bool
    fileprivate init(url: URL, host: String, isLoopback: Bool) { self.url = url; self.host = host; self.isLoopback = isLoopback }

    /// Brauchen wir eine DNS-Auflösung vor dem Senden? Nicht bei Loopback und IP-Literalen.
    public var needsResolution: Bool { !isLoopback && WebhookTargetValidator.parseIP(host) == nil }
}

public enum WebhookTargetValidator {
    /// `https://` für Remote, `http://` nur für exaktes Loopback; keine Zugangsdaten, keine mehrdeutigen Zahlenformen,
    /// keine Adresse aus der Sperrliste (`contract/events-v1.md`).
    public static func validate(_ raw: String) -> Result<WebhookTarget, WebhookTargetError> {
        guard let c = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)), let scheme = c.scheme?.lowercased(),
              var host = c.host?.lowercased(), !host.isEmpty, let url = c.url else { return .failure(.invalidURL) }
        guard scheme == "http" || scheme == "https" else { return .failure(.schemeNotAllowed) }
        guard c.user == nil, c.password == nil else { return .failure(.credentialsInURL) }
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        let loopback = isLoopbackName(host)
        if loopback { return .success(WebhookTarget(url: url, host: host, isLoopback: true)) }
        guard scheme == "https" else { return .failure(.schemeNotAllowed) }
        // `0177.0.0.1` liest der Resolver oktal als 127.0.0.1, `inet_pton` dezimal als 177.0.0.1: führende Nullen nie zulassen
        if host.allSatisfy({ $0.isNumber || $0 == "." }), host.split(separator: ".").contains(where: { $0.count > 1 && $0.hasPrefix("0") }) {
            return .failure(.ambiguousAddress)
        }
        if parseIP(host) != nil {
            return isBlocked(host) ? .failure(.blockedAddress) : .success(WebhookTarget(url: url, host: host, isLoopback: false))
        }
        // kein Doppelpunkt (kaputtes IPv6, Zonen), nur ASCII-Hostzeichen (IDN als Punycode)
        guard host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "." || $0 == "_") }) else {
            return .failure(.hostNotAllowed)
        }
        // `2130706433`, `0x7f.1`, `0177.0.0.1`: der Resolver liest das als IPv4, `inet_pton` nicht. Ein Name endet nie auf Ziffern.
        let last = host.split(separator: ".").last.map(String.init) ?? host
        if last.allSatisfy(\.isNumber) || last.hasPrefix("0x") { return .failure(.ambiguousAddress) }
        return .success(WebhookTarget(url: url, host: host, isLoopback: false))
    }

    public static func mobileTarget(_ raw: String, privateNetwork: Bool) -> WebhookTarget? {
        guard case .success(let target) = validate(raw), !target.isLoopback, target.url.scheme?.lowercased() == "https",
              target.url.fragment == nil, (1...65535).contains(target.url.port ?? 443),
              target.needsResolution || mobileAddress(target.host, privateNetwork: privateNetwork) else { return nil }
        return target
    }

    public static func mobileAddress(_ address: String, privateNetwork: Bool) -> Bool {
        guard let ip = parseIP(address), !isBlocked(ip) else { return false }
        switch ip {
        case .v4(let b):
            if b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
                || (b[0] == 100 && (64...127).contains(b[1])) { return privateNetwork }
            return !(b[0...2] == [192, 0, 0] || b[0...2] == [192, 0, 2] || b[0] == 198 && (18...19).contains(b[1])
                     || b == [168, 63, 129, 16] || b[0...2] == [198, 51, 100] || b[0...2] == [203, 0, 113])
        case .v6(let b):
            // Global unicast only. Exclude transition mechanisms, documentation and special use.
            return b[0] & 0xe0 == 0x20 && !(b[0] == 0x20 && (b[1] == 2 || b[1] == 1 && b[2] < 2))
                && b[0...3] != [0x20, 1, 0x0d, 0xb8]
        }
    }

    public static func isLoopbackName(_ host: String) -> Bool { host == "127.0.0.1" || host == "::1" || host == "localhost" }

    enum IP: Equatable { case v4([UInt8]), v6([UInt8]) }

    static func parseIP(_ s: String) -> IP? {
        var v4 = in_addr()
        if inet_pton(AF_INET, s, &v4) == 1 { return .v4(withUnsafeBytes(of: &v4) { Array($0) }) }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, s, &v6) == 1 { return .v6(withUnsafeBytes(of: &v6) { Array($0) }) }
        return nil
    }

    /// Sperrliste für Remote-Ziele. Unlesbare Adresse gilt als gesperrt.
    public static func isBlocked(_ address: String) -> Bool {
        guard let ip = parseIP(address) else { return true }
        return isBlocked(ip)
    }

    static func isBlocked(_ ip: IP) -> Bool {
        switch ip {
        case .v4(let b):
            if b[0] == 0 || b[0] == 127 { return true }                       // 0.0.0.0/8, 127.0.0.0/8
            if b[0] == 169 && b[1] == 254 { return true }                     // Link-Local, Cloud-Metadata
            if b[0] >= 224 { return true }                                    // Multicast 224/4, reserviert 240/4
            return b == [100, 100, 100, 200]                                  // Alibaba-Metadata
        case .v6(let b):
            let zeros = { (r: Range<Int>) in b[r].allSatisfy { $0 == 0 } }
            if zeros(0..<16) { return true }                                  // ::
            if zeros(0..<15) && b[15] == 1 { return true }                    // ::1 (nur der Name `[::1]` ist erlaubt)
            if b[0] == 0xfe && (b[1] & 0xc0) == 0x80 { return true }          // fe80::/10
            if b[0] == 0xff { return true }                                   // ff00::/8
            if b == [0xfd, 0x00, 0x0e, 0xc2] + [UInt8](repeating: 0, count: 10) + [0x02, 0x54] { return true }  // fd00:ec2::254 (AWS)
            if zeros(0..<10) && b[10] == 0xff && b[11] == 0xff { return isBlocked(.v4(Array(b[12..<16]))) }   // ::ffff:a.b.c.d
            if zeros(0..<12) { return isBlocked(.v4(Array(b[12..<16]))) }                                     // ::a.b.c.d
            if b[0] == 0, b[1] == 0x64, b[2] == 0xff, b[3] == 0x9b, zeros(4..<12) { return isBlocked(.v4(Array(b[12..<16]))) }  // 64:ff9b::/96
            if b[0] == 0x20 && b[1] == 0x02 { return isBlocked(.v4(Array(b[2..<6]))) }                       // 6to4
            return false
        }
    }
}

// MARK: - Signatur

public enum WebhookSigner {
    public static let replayWindow = 300

    public static func hmacHex(key: Data, message: Data) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key))).hex
    }

    /// `sha256=<hex>` über `"<timestamp>.<body>"` (Body-Bytes unverändert)
    public static func signature(secret: Data, timestamp: Int, body: Data) -> String {
        "sha256=" + hmacHex(key: secret, message: Data("\(timestamp).".utf8) + body)
    }

    /// Prüfung für Empfänger (und Tests): Replay-Fenster, dann zeitkonstanter HMAC-Vergleich über die rohen Body-Bytes
    public static func verify(secret: Data, timestamp: String?, signature: String?, body: Data, now: Date = Date(),
                              tolerance: Int = replayWindow) -> Bool {
        guard let timestamp, let ts = Int(timestamp), abs(Int(now.timeIntervalSince1970) - ts) <= tolerance,
              let signature, signature.hasPrefix("sha256="), let mac = Data(hex: String(signature.dropFirst(7))) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: Data("\(ts).".utf8) + body, using: SymmetricKey(data: secret))
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }

    init?(hex: String) {
        guard hex.count % 2 == 0, hex.allSatisfy(\.isHexDigit) else { return nil }
        var out = Data(capacity: hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            out.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        self = out
    }
}

// MARK: - Secret (nie im Klartext in `webhooks.json`)

public protocol WebhookSecretStore: Sendable {
    func secret(for ref: String) -> Data?
    func setSecret(_ secret: Data, for ref: String) -> Bool
    @discardableResult func removeSecret(for ref: String) -> Bool
}

extension WebhookSecretStore {
    /// Kürzer ist kein Secret: lieber nichts senden als unsigniert oder schwach signiert (fail-closed)
    public static var minimumSecretBytes: Int { 16 }

    func usableSecret(for ref: String) -> Data? {
        guard !ref.isEmpty, let s = secret(for: ref), s.count >= Self.minimumSecretBytes else { return nil }
        return s
    }
}

/// Neues Secret: 32 Zufallsbytes als Hex (64 Zeichen), zum Kopieren in den Empfänger
public func generateWebhookSecret() -> Data {
    Data(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.hex.utf8)
}

/// Für Tests und Geräte ohne Schlüsselbund
public final class InMemoryWebhookSecretStore: WebhookSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var secrets: [String: Data]

    public init(_ secrets: [String: Data] = [:]) { self.secrets = secrets }

    public func secret(for ref: String) -> Data? { lock.withLock { secrets[ref] } }
    public func setSecret(_ secret: Data, for ref: String) -> Bool { lock.withLock { secrets[ref] = secret }; return true }
    public func removeSecret(for ref: String) -> Bool { lock.withLock { secrets.removeValue(forKey: ref) != nil } }
}

/// Schlüsselbund (generisches Passwort, nur dieses Gerät, nie iCloud). `secretRef` ist der Kontoname.
public struct KeychainWebhookSecretStore: WebhookSecretStore {
    public let service: String
    public init(service: String = "ai.tell.webhooks") { self.service = service }

    private func query(_ ref: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: ref,
         kSecAttrSynchronizable as String: false]
    }

    public func secret(for ref: String) -> Data? {
        var q = query(ref)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    public func setSecret(_ secret: Data, for ref: String) -> Bool {
        removeSecret(for: ref)
        var add = query(ref)
        add[kSecValueData as String] = secret
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrLabel as String] = "Tell Webhook"
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    public func removeSecret(for ref: String) -> Bool { SecItemDelete(query(ref) as CFDictionary) == errSecSuccess }
}

// MARK: - Konfiguration (`<TellHome>/webhooks.json`, 0600, ohne Secret)

public struct WebhookEndpoint: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var url: String
    public var events: [WebhookEvent]
    public var payloadMode: WebhookPayloadMode
    public var enabled: Bool
    /// Schlüsselbund-Referenz auf das Secret, nie das Secret selbst
    public var secretRef: String

    enum CodingKeys: String, CodingKey {
        case id, url, events, enabled
        case payloadMode = "payload_mode", secretRef = "secret_ref"
    }

    public init(id: String, url: String, events: [WebhookEvent], payloadMode: WebhookPayloadMode = .idOnly, enabled: Bool = true,
                secretRef: String) {
        self.id = id; self.url = url; self.events = events; self.payloadMode = payloadMode; self.enabled = enabled
        self.secretRef = secretRef
    }

    public func subscribes(to event: WebhookEvent) -> Bool { event != .test && events.contains(event) }
}

public struct WebhookConfig: Codable, Sendable, Equatable {
    public static let fileName = "webhooks.json"

    public var schema: Int = 1
    public var sourceDevice: String
    public var endpoints: [WebhookEndpoint]

    enum CodingKeys: String, CodingKey {
        case schema, endpoints
        case sourceDevice = "source_device"
    }

    public init(sourceDevice: String = "tell", endpoints: [WebhookEndpoint] = []) {
        self.sourceDevice = sourceDevice; self.endpoints = endpoints
    }

    public static var defaultURL: URL { TellHome.url.appendingPathComponent(fileName) }

    /// Fehlt, unlesbar oder kaputt: keine Endpunkte (fail-closed)
    public static func load(from url: URL = defaultURL) -> WebhookConfig {
        guard let data = try? Data(contentsOf: url), let c = try? JSONDecoder().decode(Self.self, from: data), c.schema == 1 else { return Self() }
        return c
    }

    public func save(to url: URL = WebhookConfig.defaultURL) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try e.encode(self).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Aktiv = eingeschaltet, Ziel-URL gültig und Secret im Speicher. Nur dafür wird gesendet und eine Outbox angelegt.
    public func activeEndpoints(secrets: WebhookSecretStore) -> [WebhookEndpoint] {
        endpoints.filter { ep in
            guard ep.enabled, case .success = WebhookTargetValidator.validate(ep.url) else { return false }
            return secrets.usableSecret(for: ep.secretRef) != nil
        }
    }
}
