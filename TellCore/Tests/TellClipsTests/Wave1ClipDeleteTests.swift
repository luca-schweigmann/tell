import Foundation
import Testing
@testable import TellClips
import TellCore

@Suite("Wave 1 · Geteilten Clip löschen widerruft zuerst den Link (P0-6)", .serialized)
struct Wave1ClipDeleteTests {
    @Test("Widerruf scheitert (offline): nichts gelöscht, link.json bleibt für den nächsten Versuch")
    func failClosed() async throws {
        let f = try await ClipUploaderTests.fixture()
        _ = try await ClipUploader(config: ClipUploaderTests.config, transport: RecordingTransport()).upload(f.package, store: f.store)
        let offline = RecordingTransport { _, _ in .failure(URLError(.notConnectedToInternet)) }
        await #expect(throws: ClipShareError.offline) {
            try await ClipUploader(config: ClipUploaderTests.config, transport: offline).delete(f.package, store: f.store)
        }
        #expect(FileManager.default.fileExists(atPath: f.package.url.path))
        #expect(f.package.shareLink()?.isLive == true)
        // ohne eingerichteten Worker genauso: kein stilles Löschen eines live Links
        await #expect(throws: ClipShareError.notConfigured) {
            try await ClipUploader(config: nil, transport: RecordingTransport()).delete(f.package, store: f.store)
        }
        #expect(FileManager.default.fileExists(atPath: f.package.linkURL.path))
    }

    @Test("Widerruf klappt: DELETE beim Worker, danach ist das Paket weg; ohne Link kein Request")
    func revokeThenDelete() async throws {
        let f = try await ClipUploaderTests.fixture()
        let t = RecordingTransport()
        let up = ClipUploader(config: ClipUploaderTests.config, transport: t)
        let link = try await up.upload(f.package, store: f.store)
        try await up.delete(f.package, store: f.store)
        #expect(t.sent.last?.method == "DELETE" && t.sent.last?.path == "/upload/\(link.remoteID)")
        #expect(!FileManager.default.fileExists(atPath: f.package.url.path))

        let g = try await ClipUploaderTests.fixture()
        let quiet = RecordingTransport()
        try await ClipUploader(config: nil, transport: quiet).delete(g.package, store: g.store)
        #expect(quiet.sent.isEmpty && !FileManager.default.fileExists(atPath: g.package.url.path))
    }
}

/// Zustandsbehafteter Clip-Worker hinter der echten `URLSession` (über `URLProtocol`, kein Socket): `PUT` legt ein
/// Objekt an, sobald der Request da ist (auch wenn die Antwort noch aussteht), `DELETE` entfernt alle Teile einer ID.
/// Das Video-`PUT` kann angehalten werden (Upload „in flight“), `DELETE` kann scheitern (Worker nicht erreichbar).
final class WorkerURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var objects: Set<String> = []
    nonisolated(unsafe) private static var log: [String] = []
    nonisolated(unsafe) static var holdVideo = false
    nonisolated(unsafe) static var failDelete = false
    nonisolated(unsafe) private static var held: [WorkerURLProtocol] = []

    static func reset() { lock.withLock { objects = []; log = []; holdVideo = false; failDelete = false; held = [] } }
    static var stored: Set<String> { lock.withLock { objects } }
    static var requests: [String] { lock.withLock { log } }
    static func set(hold: Bool? = nil, failDelete fail: Bool? = nil) {
        lock.withLock { if let hold { holdVideo = hold }; if let fail { failDelete = fail } }
    }
    static var videoInFlight: Bool { lock.withLock { !held.isEmpty } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let r = request, id = r.url!.lastPathComponent, method = r.httpMethod ?? ""
        let teil = URLComponents(url: r.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "teil" }?.value ?? "video"
        let hold = Self.lock.withLock { () -> Bool in
            Self.log.append("\(method) \(teil)")
            if method == "PUT" { Self.objects.insert("\(id)/\(teil)") }
            if method == "DELETE", !Self.failDelete { Self.objects = Self.objects.filter { !$0.hasPrefix(id + "/") } }
            if method == "PUT", teil == "video", Self.holdVideo { Self.held.append(self); return true }
            return false
        }
        if !hold { respond() }
    }

    func respond() {
        let r = request, id = r.url!.lastPathComponent
        let failed = r.httpMethod == "DELETE" && Self.lock.withLock { Self.failDelete }
        let status = failed ? 503 : (r.httpMethod == "DELETE" ? 200 : 201)
        let body = r.httpMethod == "DELETE" ? "{\"ok\":\(!failed)}" : "{\"ok\":true,\"url\":\"https://\(r.url!.host!)/c/\(id)\"}"
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: r.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                                              headerFields: ["Content-Type": "application/json"])!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        Self.lock.withLock { Self.held.removeAll { $0 === self } }
    }
}

@Suite("Wave 1b · Clip-Widerruf und Löschen über die echte URLSession, Upload und Löschen nacheinander", .serialized)
struct Wave1bClipWorkerTests {
    static func transport() -> URLSessionClipTransport {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [WorkerURLProtocol.self]
        return URLSessionClipTransport(configuration: cfg)
    }

    @Test("Widerruf scheitert (503): link.json und Clip bleiben, Objekte bleiben gemeldet; Widerruf klappt: alles weg")
    func revokeBeforeDelete() async throws {
        WorkerURLProtocol.reset()
        let f = try await ClipUploaderTests.fixture()
        let up = ClipUploader(config: ClipUploaderTests.config, transport: Self.transport())
        let link = try await up.upload(f.package, store: f.store)
        #expect(WorkerURLProtocol.stored == ["\(link.remoteID)/video", "\(link.remoteID)/poster", "\(link.remoteID)/meta"])

        WorkerURLProtocol.set(failDelete: true)
        await #expect(throws: ClipShareError.server(503)) { try await up.delete(f.package, store: f.store) }
        #expect(FileManager.default.fileExists(atPath: f.package.url.path) && f.package.shareLink()?.isLive == true)
        #expect(WorkerURLProtocol.stored.count == 3)

        WorkerURLProtocol.set(failDelete: false)
        try await up.delete(f.package, store: f.store)
        #expect(WorkerURLProtocol.stored.isEmpty && !FileManager.default.fileExists(atPath: f.package.url.path))
        #expect(WorkerURLProtocol.requests.suffix(2) == ["DELETE video", "DELETE video"])
    }

    @Test("Löschen während das Video-PUT läuft: Upload bricht ab, Rückbau per DELETE, danach kein PUT mehr, nichts bleibt online")
    func deleteDuringUploadSerializes() async throws {
        WorkerURLProtocol.reset()
        let f = try await ClipUploaderTests.fixture()
        let up = ClipUploader(config: ClipUploaderTests.config, transport: Self.transport())
        WorkerURLProtocol.set(hold: true)
        let upload = Task { try await up.upload(f.package, store: f.store) }
        var waited = 0
        while !WorkerURLProtocol.videoInFlight && waited < 500 { try await Task.sleep(nanoseconds: 10_000_000); waited += 1 }
        #expect(WorkerURLProtocol.videoInFlight)   // Server hat das Video schon, Antwort steht aus
        let remote = try #require(f.package.shareLink()?.remoteID)
        #expect(WorkerURLProtocol.stored == ["\(remote)/video"])

        try await up.delete(f.package, store: f.store)
        let result = await upload.result
        #expect((try? result.get()) == nil)   // der Upload meldet den Abbruch, nie einen Link
        #expect(WorkerURLProtocol.stored.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: f.package.url.path))
        let log = WorkerURLProtocol.requests
        let lastDelete = try #require(log.lastIndex { $0.hasPrefix("DELETE") })
        #expect(!log[lastDelete...].contains { $0.hasPrefix("PUT") } && log.first == "PUT video")
        #expect(!log.contains("PUT poster") && !log.contains("PUT meta"))
        #expect(await !ClipOperationLane.shared.isBusy(ClipUploader.laneKey(f.package)))
    }
}
