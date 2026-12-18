import CryptoKit
import Foundation
import Network
import TellCore

// Bonjour-Peer-Sync im LAN (Network.framework, 0 Abhängigkeiten, 0 Server). Ablauf:
// 1. Gegenseitiger Tresor-Handshake: beide Seiten senden eine Zufallsnonce und beweisen per HMAC-SHA256 über
//    (Rolle ‖ Nonces ‖ Tresor-ID), dass sie denselben Sync-Schlüssel haben. Der Tresor-Fingerabdruck selbst geht
//    nie über die Leitung; fremde Tresore scheitern hier, bevor irgendein Blob fließt.
// 2. Danach ist jeder Frame AES-256-GCM mit Sitzungsschlüsseln je Richtung (HKDF aus Nonces) und Zähler-Nonce
//    versiegelt: auch Blob-Namen und Befehle sind Chiffrat. Nutzlast sind ausschließlich `TSB1`-Umschläge.
// 3. Anti-Entropie zwischen den lokalen Blob-Spiegeln über den gemeinsamen `SyncTransport`-Vertrag
//    (`BonjourPeerTransport` + `SyncReplicator`): LIST, fehlende GET, eigene PUT, DEL nach Verdichtung. Ein PUT wird
//    nur gespeichert, wenn Name gültig, Größe ≤ 8 MiB und der Umschlag sich mit dem Tresor öffnen lässt; ein DEL nur für
//    Blobs, die ein vollständiger Snapshot im eigenen Spiegel abdeckt.
// Frames: 4 Byte Länge (Big Endian) ‖ Inhalt, höchstens `PeerWire.maxFrame`; größere Ankündigung = Verbindung zu.

public enum PeerWire {
    public static let serviceType = "_tell-sync._tcp"
    static let magic = Data("TSP1".utf8)
    /// größter Frame (ein Blob + Kopf + Tag)
    public static let maxFrame = SyncBlobName.maxBytes + 1024
    public static let maxNames = 20_000
    static let nonceBytes = 16

    enum Op: UInt8 {
        case list = 0x01, get = 0x02, put = 0x03, bye = 0x04, del = 0x05
        case ok = 0x80, names = 0x81, blob = 0x82, stored = 0x83, deleted = 0x84, refused = 0xEE
    }

    public enum Failure: Error, Equatable {
        case closed, timeout, frameTooLarge, handshake, authFailed, protocolError(String), refused(String)
    }

    /// `peer_auth` aus der HKDF-Ableitung (`contract/tsb1.md`)
    static func peerKey(_ k: SyncKey) -> SymmetricKey { k.peerAuthKey }

    static func proof(_ k: SyncKey, role: String, client: Data, server: Data) -> Data {
        var m = Data("tell-peer-v1|\(role)|".utf8)
        m += client; m += server; m += Data(k.vaultID.utf8)
        return Data(HMAC<SHA256>.authenticationCode(for: m, using: peerKey(k)))
    }

    static func session(_ k: SyncKey, client: Data, server: Data, isClient: Bool) -> PeerSession {
        func key(_ info: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: peerKey(k), salt: client + server, info: Data("tell-peer-v1|\(info)".utf8), outputByteCount: 32)
        }
        let c2s = key("c2s"), s2c = key("s2c")
        return PeerSession(sendKey: isClient ? c2s : s2c, recvKey: isClient ? s2c : c2s)
    }

    static func randomNonce() -> Data { Data(SymmetricKey(size: .bits128).withUnsafeBytes { Array($0) }) }
}

/// Versiegelte Frames einer Sitzung: Nonce = 4 Null-Bytes ‖ 8-Byte-Zähler, je Richtung eigener Schlüssel.
/// Vertauschte, wiederholte oder gekippte Frames scheitern am Tag.
struct PeerSession {
    let sendKey: SymmetricKey
    let recvKey: SymmetricKey
    var sent: UInt64 = 0
    var received: UInt64 = 0

    static func nonce(_ n: UInt64) -> AES.GCM.Nonce {
        var b = Data(count: 4)
        withUnsafeBytes(of: n.bigEndian) { b.append(contentsOf: $0) }
        return try! AES.GCM.Nonce(data: b)
    }

    mutating func seal(_ plain: Data) throws -> Data {
        let box = try AES.GCM.seal(plain, using: sendKey, nonce: Self.nonce(sent))
        sent += 1
        return box.ciphertext + box.tag
    }

    mutating func open(_ frame: Data) throws -> Data {
        guard frame.count >= 16 else { throw PeerWire.Failure.authFailed }
        do {
            let box = try AES.GCM.SealedBox(nonce: Self.nonce(received), ciphertext: frame.dropLast(16), tag: frame.suffix(16))
            let plain = try AES.GCM.open(box, using: recvKey)
            received += 1
            return plain
        } catch { throw PeerWire.Failure.authFailed }
    }
}

// MARK: - Verbindung (async um NWConnection)

final class FrameConnection: @unchecked Sendable {
    let conn: NWConnection
    private let queue = DispatchQueue(label: "tell-sync.peer.connection")
    private let lock = NSLock()
    private var deadline: DispatchWorkItem?
    private var timedOut = false
    private var cancelled = false
    /// nur Tests: jedes Byte, das über die Leitung geht (beide Richtungen)
    let tap: (@Sendable (Data) -> Void)?

    init(_ conn: NWConnection, tap: (@Sendable (Data) -> Void)? = nil) {
        self.conn = conn
        self.tap = tap
    }

    /// Verbindung öffnen (oder angenommene Verbindung starten) und auf `.ready` warten
    func start(timeout: TimeInterval) async throws {
        let once = Once()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            lock.withLock {
                guard !cancelled else { cont.resume(throwing: PeerWire.Failure.closed); return }
                armLocked(timeout)
                conn.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready: if once.take() { cont.resume() }
                    case .failed, .cancelled:
                        if once.take() { cont.resume(throwing: (self?.isTimedOut ?? false) ? PeerWire.Failure.timeout : PeerWire.Failure.closed) }
                    case .waiting: if once.take() { cont.resume(throwing: PeerWire.Failure.closed) }
                    default: break
                    }
                }
                conn.start(queue: queue)
            }
        }
    }

    /// Frist verlängern (z. B. nach bestandenem Handshake von kurz auf volle Sitzungsdauer)
    func rearm(timeout: TimeInterval) {
        lock.withLock {
            guard !cancelled else { return }
            deadline?.cancel()
            armLocked(timeout)
        }
    }

    /// Gesamtfrist: danach wird die Verbindung abgebrochen, jedes offene Lesen/Senden endet mit `timeout`
    private func armLocked(_ seconds: TimeInterval) {
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                guard !self.cancelled else { return }
                self.timedOut = true
                self.cancelled = true
                self.conn.cancel()
            }
        }
        deadline = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    var isTimedOut: Bool { lock.withLock { timedOut } }

    func cancel() {
        lock.withLock {
            guard !cancelled else { return }
            cancelled = true
            deadline?.cancel()
            conn.cancel()
        }
    }

    func readExactly(_ n: Int) async throws -> Data {
        var out = Data()
        while out.count < n {
            let need = n - out.count
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                lock.withLock {
                    guard !cancelled else { cont.resume(throwing: timedOut ? PeerWire.Failure.timeout : PeerWire.Failure.closed); return }
                    conn.receive(minimumIncompleteLength: 1, maximumLength: min(need, 1 << 20)) { [weak self] data, _, complete, error in
                        if let data, !data.isEmpty { cont.resume(returning: data); return }
                        if error != nil || complete {
                            cont.resume(throwing: (self?.isTimedOut ?? false) ? PeerWire.Failure.timeout : PeerWire.Failure.closed); return
                        }
                        cont.resume(returning: Data())
                    }
                }
            }
            out += chunk
        }
        tap?(out)
        return out
    }

    func send(_ data: Data) async throws {
        tap?(data)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            lock.withLock {
                guard !cancelled else { cont.resume(throwing: timedOut ? PeerWire.Failure.timeout : PeerWire.Failure.closed); return }
                conn.send(content: data, completion: .contentProcessed { [weak self] error in
                    if error != nil { cont.resume(throwing: (self?.isTimedOut ?? false) ? PeerWire.Failure.timeout : PeerWire.Failure.closed) } else { cont.resume() }
                })
            }
        }
    }

    func readFrame(limit: Int = PeerWire.maxFrame) async throws -> Data {
        let head = try await readExactly(4)
        let n = head.reduce(0) { ($0 << 8) | Int($1) }
        guard n <= limit else { cancel(); throw PeerWire.Failure.frameTooLarge }
        return n == 0 ? Data() : try await readExactly(n)
    }

    func sendFrame(_ body: Data) async throws {
        guard body.count <= PeerWire.maxFrame else { throw PeerWire.Failure.frameTooLarge }
        var head = Data(count: 4)
        let n = UInt32(body.count).bigEndian
        withUnsafeBytes(of: n) { head = Data($0) }
        try await send(head + body)
    }
}

/// Einmal-Schalter für Continuations aus mehreren Rückrufen
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
}

// MARK: - Sitzungen

/// Client-Seite einer authentifizierten Sitzung
final class PeerClientSession: @unchecked Sendable {
    let c: FrameConnection
    private var s: PeerSession

    private init(_ c: FrameConnection, _ s: PeerSession) { self.c = c; self.s = s }

    static func open(_ endpoint: NWEndpoint, key: SyncKey, timeout: TimeInterval, tap: (@Sendable (Data) -> Void)? = nil) async throws -> PeerClientSession {
        let c = FrameConnection(NWConnection(to: endpoint, using: .tcp), tap: tap)
        return try await open(c, key: key, timeout: timeout)
    }

    static func open(_ c: FrameConnection, key: SyncKey, timeout: TimeInterval) async throws -> PeerClientSession {
        do { try await c.start(timeout: timeout) } catch { c.cancel(); throw error }
        do {
            let nc = PeerWire.randomNonce()
            try await c.sendFrame(PeerWire.magic + nc)
            let hello = try await c.readFrame(limit: 256)
            guard hello.count == 4 + PeerWire.nonceBytes + 32, hello.prefix(4) == PeerWire.magic else { throw PeerWire.Failure.handshake }
            let ns = Data(hello.dropFirst(4).prefix(PeerWire.nonceBytes))
            let macS = Data(hello.suffix(32))
            // Server muss zuerst beweisen, dass er im selben Tresor ist (sonst geht kein eigener Beweis raus)
            guard macS == PeerWire.proof(key, role: "S", client: nc, server: ns) else { throw PeerWire.Failure.authFailed }
            try await c.sendFrame(PeerWire.proof(key, role: "C", client: nc, server: ns))
            let session = PeerClientSession(c, PeerWire.session(key, client: nc, server: ns, isClient: true))
            let ok = try await session.receive()
            guard ok.first == PeerWire.Op.ok.rawValue else { throw PeerWire.Failure.authFailed }
            return session
        } catch {
            c.cancel()
            // nach stehender TCP-Verbindung heißt „zu“ im Handshake: der Peer hat unseren Beweis abgelehnt
            if case PeerWire.Failure.closed = error { throw PeerWire.Failure.authFailed }
            throw error
        }
    }

    func send(_ op: PeerWire.Op, _ body: Data = Data()) async throws {
        try await c.sendFrame(try s.seal(Data([op.rawValue]) + body))
    }

    func receive() async throws -> Data { try s.open(try await c.readFrame()) }

    func request(_ op: PeerWire.Op, _ body: Data = Data()) async throws -> (PeerWire.Op, Data) {
        try await send(op, body)
        let r = try await receive()
        guard let first = r.first, let rop = PeerWire.Op(rawValue: first) else { throw PeerWire.Failure.protocolError("leere Antwort") }
        if rop == .refused { throw PeerWire.Failure.refused(String(decoding: r.dropFirst(), as: UTF8.self)) }
        return (rop, Data(r.dropFirst()))
    }

    func names() async throws -> [String] {
        let (op, body) = try await request(.list)
        guard op == .names, let names = try? JSONDecoder().decode([String].self, from: body), names.count <= PeerWire.maxNames else {
            throw PeerWire.Failure.protocolError("LIST")
        }
        return names.filter(SyncBlobName.isValid)
    }

    func get(_ name: String) async throws -> Data {
        let (op, body) = try await request(.get, Data(name.utf8))
        guard op == .blob else { throw PeerWire.Failure.protocolError("GET") }
        return body
    }

    func put(_ name: String, _ blob: Data) async throws {
        let n = Data(name.utf8)
        guard n.count < 256 else { throw PeerWire.Failure.protocolError("Name") }
        let (op, _) = try await request(.put, Data([UInt8(n.count)]) + n + blob)
        guard op == .stored else { throw PeerWire.Failure.protocolError("PUT") }
    }

    func delete(_ names: [String]) async throws -> Int {
        let body = try JSONEncoder().encode(Array(names.prefix(PeerWire.maxNames)))
        let (op, reply) = try await request(.del, body)
        guard op == .deleted, let n = try? JSONDecoder().decode(Int.self, from: reply) else { throw PeerWire.Failure.protocolError("DEL") }
        return n
    }

    func close() async {
        try? await send(.bye)
        c.cancel()
    }
}

// MARK: - Server (Listener + Bonjour-Anzeige)

public final class BonjourSyncServer: @unchecked Sendable {
    public struct Stats: Sendable, Equatable {
        public var connections = 0
        public var authFailures = 0
        public var stored = 0
        public var refused = 0
        public var oversized = 0
        public var deleted = 0
    }

    let key: SyncKey
    let mirror: FolderTransport
    let advertise: Bool
    public let serviceName: String
    let maxConnections: Int
    let sessionTimeout: TimeInterval
    private let queue = DispatchQueue(label: "tell-sync.peer.listener")
    private let lock = NSLock()
    private var listener: NWListener?
    private var active: [ObjectIdentifier: FrameConnection] = [:]
    private var stopped = false
    private var _stats = Stats()
    let tap: (@Sendable (Data) -> Void)?

    /// `advertise` false: nur Port (Tests auf Loopback, kein mDNS). Der Dienstname ist zufällig, nie Geräte- oder Nutzername.
    public init(key: SyncKey, mirror: FolderTransport, advertise: Bool = true, serviceName: String? = nil,
                maxConnections: Int = 4, sessionTimeout: TimeInterval = 30, tap: (@Sendable (Data) -> Void)? = nil) {
        self.key = key
        self.mirror = mirror
        self.advertise = advertise
        self.serviceName = serviceName ?? "Tell-" + PeerWire.randomNonce().prefix(3).map { String(format: "%02x", $0) }.joined()
        self.maxConnections = maxConnections
        self.sessionTimeout = sessionTimeout
        self.tap = tap
    }

    public var stats: Stats { lock.withLock { _stats } }
    private func count(_ f: (inout Stats) -> Void) { lock.withLock { f(&_stats) } }

    /// Startet den Listener; Rückgabe: Port. `port` 0 = beliebiger freier Port.
    public func start(port: UInt16 = 0) async throws -> UInt16 {
        let l = try NWListener(using: .tcp, on: port == 0 ? .any : NWEndpoint.Port(rawValue: port) ?? .any)
        if advertise { l.service = NWListener.Service(name: serviceName, type: PeerWire.serviceType) }
        l.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            let c = FrameConnection(conn, tap: self.tap)
            let id = ObjectIdentifier(c)
            let admitted = self.lock.withLock {
                guard !self.stopped, self.active.count < self.maxConnections else { return false }
                self.active[id] = c
                self._stats.connections += 1
                return true
            }
            guard admitted else { c.cancel(); return }
            Task {
                await self.serve(c)
                self.lock.withLock { _ = self.active.removeValue(forKey: id) }
            }
        }
        let once = Once()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            l.stateUpdateHandler = { [weak l] state in
                switch state {
                case .ready: if once.take() { cont.resume(returning: l?.port?.rawValue ?? 0) }
                case .failed(let e): if once.take() { cont.resume(throwing: e) }
                case .cancelled: if once.take() { cont.resume(throwing: PeerWire.Failure.closed) }
                default: break
                }
            }
            lock.withLock {
                guard !stopped, listener == nil else { cont.resume(throwing: PeerWire.Failure.closed); return }
                listener = l
                l.start(queue: queue)
            }
        }
    }

    /// Namen, die ein vollständiger Snapshot im Spiegel abdeckt
    static func coveredNames(in mirror: FolderTransport, key: SyncKey) -> Set<String> {
        var state = RemoteSyncState()
        let names = Set((try? mirror.list()) ?? [])
        var opened: [String: (digest: Data, bundle: ChangeBundle)] = [:]
        SyncReplicator.inspect(mirror: mirror, names: names, state: &state, key: key, cache: &opened)
        return Set(state.inspected.values.filter { !$0.covers.isEmpty && $0.parts.allSatisfy(names.contains) }.flatMap(\.covers))
            .subtracting(state.inspected.filter { !$0.value.covers.isEmpty }.keys)
    }

    public func stop() {
        lock.withLock {
            stopped = true
            listener?.cancel()
            listener = nil
            for connection in active.values { connection.cancel() }
            active.removeAll()
        }
    }

    func serve(_ c: FrameConnection) async {
        defer { c.cancel() }
        do {
            try await c.start(timeout: min(sessionTimeout, 3))
            let hello = try await c.readFrame(limit: 256)
            guard hello.count == 4 + PeerWire.nonceBytes, hello.prefix(4) == PeerWire.magic else { count { $0.authFailures += 1 }; return }
            let nc = Data(hello.dropFirst(4)), ns = PeerWire.randomNonce()
            try await c.sendFrame(PeerWire.magic + ns + PeerWire.proof(key, role: "S", client: nc, server: ns))
            let macC = try await c.readFrame(limit: 256)
            guard macC == PeerWire.proof(key, role: "C", client: nc, server: ns) else { count { $0.authFailures += 1 }; return }
            c.rearm(timeout: sessionTimeout)
            var s = PeerWire.session(key, client: nc, server: ns, isClient: false)
            func reply(_ op: PeerWire.Op, _ body: Data = Data()) async throws { try await c.sendFrame(try s.seal(Data([op.rawValue]) + body)) }
            try await reply(.ok)
            while true {
                let req = try s.open(try await c.readFrame())
                guard let first = req.first, let op = PeerWire.Op(rawValue: first) else { return }
                let body = Data(req.dropFirst())
                switch op {
                case .list:
                    let names = Array(((try? mirror.list()) ?? []).filter(SyncBlobName.isValid).prefix(PeerWire.maxNames))
                    try await reply(.names, try JSONEncoder().encode(names))
                case .get:
                    let name = String(decoding: body, as: UTF8.self)
                    let source = FolderSyncTransport(dir: mirror.dir)
                    guard let d = try? source.download(name), SyncBlobName.accepts(d, key: key) else {
                        try await reply(.refused, Data("unbekannt".utf8)); continue
                    }
                    try await reply(.blob, d)
                case .put:
                    guard let n = body.first.map(Int.init), body.count > 1 + n else { try await reply(.refused, Data("format".utf8)); continue }
                    let name = String(decoding: body.dropFirst().prefix(n), as: UTF8.self)
                    let blob = Data(body.dropFirst(1 + n))
                    guard SyncBlobName.isValid(name), SyncBlobName.accepts(blob, key: key) else {
                        count { $0.refused += 1 }
                        try await reply(.refused, Data("abgelehnt".utf8)); continue
                    }
                    try lock.withLock {
                        guard !stopped else { throw PeerWire.Failure.closed }
                        try mirror.upload(name, blob)
                        _stats.stored += 1
                    }
                    try await reply(.stored)
                case .del:
                    guard let names = try? JSONDecoder().decode([String].self, from: body), names.count <= PeerWire.maxNames else {
                        try await reply(.refused, Data("format".utf8)); continue
                    }
                    // Nur löschen, was ein vollständiger Snapshot im eigenen Spiegel abdeckt (Inhalt bleibt erhalten)
                    let covered = BonjourSyncServer.coveredNames(in: mirror, key: key)
                    let doomed = names.filter { SyncBlobName.isValid($0) && covered.contains($0) }
                    try lock.withLock {
                        guard !stopped else { throw PeerWire.Failure.closed }
                        try mirror.delete(names: doomed)
                        _stats.deleted += doomed.count
                    }
                    try await reply(.deleted, try JSONEncoder().encode(doomed.count))
                case .bye: return
                default: return
                }
            }
        } catch PeerWire.Failure.frameTooLarge {
            count { $0.oversized += 1 }
        } catch PeerWire.Failure.authFailed {
            count { $0.authFailures += 1 }
        } catch {}
    }
}

// MARK: - Transport (Entdecken + Austausch)

/// Ein authentifizierter LAN-Peer als `SyncTransport` (gleiches `TSB1`-Format wie Relay und BYO). Eine Sitzung,
/// Anfragen strikt nacheinander; nach Gebrauch `close()`.
public final class BonjourPeerTransport: SyncTransport, @unchecked Sendable {
    let session: PeerClientSession

    init(session: PeerClientSession) { self.session = session }

    public static func connect(_ endpoint: NWEndpoint, key: SyncKey, timeout: TimeInterval = 20,
                               tap: (@Sendable (Data) -> Void)? = nil) async throws -> BonjourPeerTransport {
        BonjourPeerTransport(session: try await PeerClientSession.open(endpoint, key: key, timeout: timeout, tap: tap))
    }

    static func connect(_ c: FrameConnection, key: SyncKey, timeout: TimeInterval) async throws -> BonjourPeerTransport {
        BonjourPeerTransport(session: try await PeerClientSession.open(c, key: key, timeout: timeout))
    }

    public var durableCursor: Bool { false }

    public func list(after cursor: String?) async throws -> (items: [BlobMeta], nextCursor: String?) {
        (try await session.names().map { BlobMeta(name: $0) }, nil)
    }

    public func download(_ name: String) async throws -> Data {
        do { return try await session.get(name) } catch PeerWire.Failure.refused { throw SyncTransportError.notFound }
    }

    public func upload(_ name: String, _ data: Data) async throws { try await session.put(name, data) }

    public func delete(names: [String]) async throws { _ = try await session.delete(names) }

    public func close() async { await session.close() }
}

/// Findet Tell-Geräte im WLAN (`_tell-sync._tcp`) und gleicht den lokalen Blob-Spiegel mit jedem ab.
/// Läuft nur auf ausdrücklichen Aufruf: kein Hintergrund-Netz, solange die App den Sync nicht einschaltet.
public struct BonjourSyncTransport: Sendable {
    public struct Exchange: Sendable, Equatable {
        public var pulled = 0
        public var pushed = 0
        public var rejected = 0
        public var deleted = 0
    }

    public let key: SyncKey
    public let mirror: FolderTransport
    /// eigener Dienst (wird beim Entdecken übersprungen)
    public let ownServiceName: String?
    public var timeout: TimeInterval = 20
    private let gate: SyncTransferGate

    public init(key: SyncKey, mirror: FolderTransport, ownServiceName: String? = nil, gate: SyncTransferGate = SyncTransferGate()) {
        self.key = key
        self.mirror = mirror
        self.ownServiceName = ownServiceName
        self.gate = gate
    }

    /// Dienste im lokalen Netz für `seconds` sammeln
    public func discover(seconds: TimeInterval = 2) async -> [NWEndpoint] {
        let browser = NWBrowser(for: .bonjour(type: PeerWire.serviceType, domain: nil), using: .tcp)
        let found = Box<[NWEndpoint]>([])
        let own = ownServiceName
        browser.browseResultsChangedHandler = { results, _ in
            found.set(results.map(\.endpoint).filter { ep in
                if case .service(let name, _, _, _) = ep, name == own { return false }
                return true
            })
        }
        return await withTaskCancellationHandler {
            defer { browser.cancel() }
            do {
                try gate.whileActive { browser.start(queue: DispatchQueue(label: "tell-sync.peer.browser")) }
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return try gate.whileActive { found.get() }
            } catch { return [] }
        } onCancel: {
            browser.cancel()
        }
    }

    /// Spiegel mit einem Peer abgleichen (gemeinsamer `SyncReplicator`): fehlende holen (nur gültige, zu öffnende
    /// Umschläge), eigene schicken, durch Snapshots ersetzte beim Peer löschen.
    public func exchange(with endpoint: NWEndpoint, tap: (@Sendable (Data) -> Void)? = nil) async throws -> Exchange {
        let c = FrameConnection(NWConnection(to: endpoint, using: .tcp), tap: tap)
        return try await withTaskCancellationHandler {
            defer { c.cancel() }
            try gate.whileActive {}
            let peer = try await BonjourPeerTransport.connect(c, key: key, timeout: timeout)
            var state = RemoteSyncState()
            let copied = try await SyncReplicator.replicate(mirror: mirror, remote: peer, state: &state, key: key, gate: gate)
            await peer.close()
            return Exchange(pulled: copied.pulled, pushed: copied.pushed, rejected: copied.rejected, deleted: copied.deleted)
        } onCancel: {
            c.cancel()
        }
    }

    /// Alle gefundenen Peers nacheinander; Fehler einzelner Peers stoppen die anderen nicht
    public func syncWithPeers(discoverSeconds: TimeInterval = 2) async -> [Result<Exchange, Error>] {
        var out: [Result<Exchange, Error>] = []
        for ep in await discover(seconds: discoverSeconds) {
            guard !Task.isCancelled else { break }
            do { out.append(.success(try await exchange(with: ep))) } catch { out.append(.failure(error)) }
        }
        return out
    }
}

final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    func set(_ v: T) { lock.withLock { value = v } }
    func get() -> T { lock.withLock { value } }
}
