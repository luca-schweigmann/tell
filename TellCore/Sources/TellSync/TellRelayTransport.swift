import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - HTTP

/// Kleinste HTTP-Schnittstelle für Relay und BYO-Speicher. Tests setzen einen In-Memory-Server ein.
public protocol SyncHTTPClient: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionHTTPClient: SyncHTTPClient {
    public let session: URLSession
    public init(session: URLSession = .shared) { self.session = session }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        #if canImport(FoundationNetworking)
        let (data, response) = try await session.data(for: request)
        #else
        // eigener Task-Delegate: gilt auch für `.shared` und für Sessions mit eigenem Delegate
        let (data, response) = try await session.data(for: request, delegate: SyncRedirectGuard())
        #endif
        guard let http = response as? HTTPURLResponse else { throw SyncTransportError.invalidResponse }
        return (data, http)
    }
}

/// Relay und BYO-Speicher folgen Weiterleitungen nur innerhalb desselben Ursprungs (Schema, Host, Port). Ein Wechsel
/// zu einem fremden Host oder von https auf http wird abgelehnt (die 3xx-Antwort kommt als Fehler zurück): sonst ginge
/// `Authorization` (Relay-Token, WebDAV-Passwort, SigV4) an einen fremden oder unverschlüsselten Server.
public final class SyncRedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    /// Rein, testbar: darf von `old` (ursprüngliche Anfrage) nach `new` weitergeleitet werden?
    public static func allows(from old: URL?, to new: URL?) -> Bool {
        guard let old, let new, let os = old.scheme?.lowercased(), let ns = new.scheme?.lowercased(),
              let oh = old.host?.lowercased(), let nh = new.host?.lowercased(), !oh.isEmpty else { return false }
        func port(_ u: URL, _ scheme: String) -> Int? { u.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : nil) }
        return os == ns && oh == nh && port(old, os) == port(new, ns)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(Self.allows(from: task.originalRequest?.url ?? response.url, to: request.url) ? request : nil)
    }
}

// MARK: - Tell Relay

/// Standard-Transport (D-017 · S1): Zero-Knowledge Cloudflare Worker (`tell-relay-worker/`, Vertrag
/// `contract/relay-api.md`). Der Server sieht nur `vault_id`, zufällige Namen, Größen und Zeitpunkte; der Token geht nur
/// als `Authorization: Bearer`, gespeichert wird dort nur sein SHA-256. Cursor = Server-Sequenz (dauerhaft).
public struct TellRelayTransport: SyncTransport {
    public let baseURL: URL
    public let vaultID: String
    let token: String
    let client: any SyncHTTPClient
    public var pageSize = 500

    public init(baseURL: URL, key: SyncKey, client: any SyncHTTPClient = URLSessionHTTPClient()) {
        self.baseURL = baseURL
        vaultID = key.vaultID
        token = key.relayToken
        self.client = client
    }

    public var durableCursor: Bool { true }

    var vaultURL: URL { baseURL.appendingPathComponent("v1/vault/\(vaultID)", isDirectory: false) }

    func request(_ method: String, _ url: URL, body: Data? = nil, json: Bool = false) -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            r.httpBody = body
            r.setValue(json ? "application/json" : "application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        return r
    }

    static func check(_ response: HTTPURLResponse, _ ok: Set<Int>) throws {
        guard !ok.contains(response.statusCode) else { return }
        switch response.statusCode {
        case 401: throw SyncTransportError.unauthorized
        case 403: throw SyncTransportError.forbidden
        case 404: throw SyncTransportError.notFound
        case 409: throw SyncTransportError.conflict
        case 413: throw SyncTransportError.tooLarge
        case 507: throw SyncTransportError.quotaExceeded
        default: throw SyncTransportError.http(response.statusCode)
        }
    }

    struct Page: Decodable {
        struct Item: Decodable { var name: String; var size: Int; var seq: String }
        var items: [Item]
        var next: String
        var more: Bool
    }

    public func list(after cursor: String?) async throws -> (items: [BlobMeta], nextCursor: String?) {
        var c = URLComponents(url: vaultURL.appendingPathComponent("blobs"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "after", value: cursor ?? "0"), URLQueryItem(name: "limit", value: String(pageSize))]
        let (data, response) = try await client.send(request("GET", c.url!))
        try Self.check(response, [200])
        guard let page = try? JSONDecoder().decode(Page.self, from: data) else { throw SyncTransportError.invalidResponse }
        return (page.items.map { BlobMeta(name: $0.name, size: $0.size, cursor: $0.seq) }, page.more ? page.next : nil)
    }

    public func download(_ name: String) async throws -> Data {
        guard SyncBlobName.isValid(name) else { throw SyncTransportError.invalidName }
        let (data, response) = try await client.send(request("GET", vaultURL.appendingPathComponent("blobs/\(name)")))
        try Self.check(response, [200])
        guard data.count <= SyncBlobName.maxBytes else { throw SyncTransportError.tooLarge }
        return data
    }

    public func upload(_ name: String, _ data: Data) async throws {
        guard SyncBlobName.isValid(name) else { throw SyncTransportError.invalidName }
        guard data.count <= SyncBlobName.maxBytes else { throw SyncTransportError.tooLarge }
        guard SyncEnvelope.hasSealedShape(data) else { throw SyncTransportError.unsealed }
        let (_, response) = try await client.send(request("PUT", vaultURL.appendingPathComponent("blobs/\(name)"), body: data))
        try Self.check(response, [200, 201])
    }

    public func delete(names: [String]) async throws {
        let valid = names.filter(SyncBlobName.isValid)
        for start in stride(from: 0, to: valid.count, by: 1000) {
            let body = try JSONEncoder().encode(["names": Array(valid[start..<min(start + 1000, valid.count)])])
            let (_, response) = try await client.send(request("DELETE", vaultURL.appendingPathComponent("blobs"), body: body, json: true))
            try Self.check(response, [200])
        }
    }

    public struct Usage: Decodable, Sendable, Equatable {
        public var bytes: Int
        public var count: Int
        public var quota: Int
        public var seq: String
    }

    public func usage() async throws -> Usage {
        let (data, response) = try await client.send(request("GET", vaultURL.appendingPathComponent("usage")))
        try Self.check(response, [200])
        guard let u = try? JSONDecoder().decode(Usage.self, from: data) else { throw SyncTransportError.invalidResponse }
        return u
    }

    // MARK: Background-URLSession (iOS)

    /// Upload-Anfrage ohne Körper für `URLSession(configuration: .background(…)).uploadTask(with:fromFile:)`:
    /// `nsurlsessiond` lädt fertig hoch, auch wenn iOS die App suspendiert. Wiederholungen sind idempotent (gleicher
    /// Name, gleiche Bytes → 200).
    public func backgroundUploadRequest(name: String, size: Int) throws -> URLRequest {
        guard SyncBlobName.isValid(name) else { throw SyncTransportError.invalidName }
        guard size <= SyncBlobName.maxBytes else { throw SyncTransportError.tooLarge }
        var r = request("PUT", vaultURL.appendingPathComponent("blobs/\(name)"))
        r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        r.setValue(String(size), forHTTPHeaderField: "Content-Length")
        return r
    }

    /// Blob für den Background-Upload in eine Datei legen (0600, nur versiegelte Bytes). Rückgabe: Datei-URL.
    public static func stageBackgroundUpload(name: String, data: Data, in dir: URL) throws -> URL {
        guard SyncBlobName.isValid(name) else { throw SyncTransportError.invalidName }
        guard SyncEnvelope.hasSealedShape(data) else { throw SyncTransportError.unsealed }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = dir.appendingPathComponent(name)
        guard FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return url
    }

    /// Fertiger Background-Upload-Task (der Aufrufer ruft `resume()`; Abschluss kommt über den Session-Delegate).
    public func backgroundUploadTask(session: URLSession, name: String, data: Data, stagingDir: URL) throws -> URLSessionUploadTask {
        let file = try Self.stageBackgroundUpload(name: name, data: data, in: stagingDir)
        let task = session.uploadTask(with: try backgroundUploadRequest(name: name, size: data.count), fromFile: file)
        task.taskDescription = "tell-sync-relay:\(name)"
        return task
    }

    // MARK: WebSocket-Wakeup (Desktop-Live-Push)

    public enum Wakeup: Sendable, Equatable {
        case hello(seq: String), new(seq: String), deleted(count: Int)
    }

    /// `wss://…/v1/vault/:id/ws` mit Bearer-Kopf
    public func wakeupRequest() -> URLRequest {
        var c = URLComponents(url: vaultURL.appendingPathComponent("ws"), resolvingAgainstBaseURL: false)!
        c.scheme = c.scheme == "http" ? "ws" : "wss"
        return request("GET", c.url!)
    }

    public static func parseWakeup(_ text: String) -> Wakeup? {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let type = obj["type"] as? String else { return nil }
        switch type {
        case "hello": return (obj["seq"] as? String).map { .hello(seq: $0) }
        case "new": return (obj["seq"] as? String).map { .new(seq: $0) }
        case "deleted": return (obj["count"] as? Int).map { .deleted(count: $0) }
        default: return nil
        }
    }
}

/// Hält einen WebSocket zum Relay offen (Hibernation auf Serverseite kostet nichts) und weckt den Sync, sobald ein
/// anderes Gerät etwas abgelegt hat. Daten kommen nie über den Socket, nur Weck-Signale.
public final class RelayWakeupListener: NSObject, @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionWebSocketTask?
    private var retry: Task<Void, Never>?
    private let onWake: @Sendable (TellRelayTransport.Wakeup) -> Void

    public init(onWake: @escaping @Sendable (TellRelayTransport.Wakeup) -> Void) { self.onWake = onWake }

    deinit { stop() }

    public func start(relay: TellRelayTransport, session: URLSession = .shared) {
        lock.withLock {
            retry?.cancel()
            task?.cancel(with: .goingAway, reason: nil)
            connect(relay.wakeupRequest(), session: session, delay: 1)
        }
    }

    // Called under lock. Only the current socket can schedule its successor.
    private func connect(_ request: URLRequest, session: URLSession, delay: Int) {
        retry = nil
        let socket = session.webSocketTask(with: request)
        task = socket
        socket.resume()
        receive(socket, request: request, session: session, delay: delay)
    }

    private func receive(_ socket: URLSessionWebSocketTask, request: URLRequest, session: URLSession, delay: Int) {
        socket.receive { [weak self, weak socket] result in
            guard let self, let socket else { return }
            switch result {
            case .success(let message):
                guard self.lock.withLock({ self.task === socket }) else { return }
                if case .string(let text) = message, let wake = TellRelayTransport.parseWakeup(text) { self.onWake(wake) }
                self.receive(socket, request: request, session: session, delay: 1)
            case .failure:
                self.lock.withLock {
                    guard self.task === socket else { return }
                    socket.cancel(with: .goingAway, reason: nil)
                    self.retry = Task { [weak self, weak socket] in
                        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                        guard let self, let socket else { return }
                        self.lock.withLock {
                            guard self.task === socket, !Task.isCancelled else { return }
                            self.connect(request, session: session, delay: min(delay * 2, 60))
                        }
                    }
                }
            }
        }
    }

    public func stop() {
        lock.withLock {
            retry?.cancel()
            retry = nil
            task?.cancel(with: .goingAway, reason: nil)
            task = nil
        }
    }
}
