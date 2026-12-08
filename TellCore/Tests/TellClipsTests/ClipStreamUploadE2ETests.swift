import CryptoKit
import Foundation
import Testing
@testable import TellClips
import TellCore

/// Nachbau des Streaming-Vertrags (`contract/clips-streaming.md`) hinter einem echten Loopback-HTTP-Server:
/// init mit Betreiber-Token, Stücke mit Clip-Token, finalize setzt die Stücke zusammen, Widerruf über `DELETE /upload/<id>`.
final class FakeStreamWorker: @unchecked Sendable {
    static let operatorToken = "geheim-123"
    private let lock = NSLock()
    private(set) var log: [String] = []
    private(set) var chunkSizes: [Int] = []
    private var chunks: [String: [Int: Data]] = [:]
    private var tokens: [String: String] = [:]
    private(set) var finalized: [String: Data] = [:]
    private(set) var revoked: Set<String> = []
    private(set) var posters: Set<String> = []
    private(set) var finalizeBodies: [[String: Any]] = []
    /// Antwort vor der normalen Verarbeitung ersetzen (z. B. 503 beim ersten Versuch eines Stücks)
    var inject: (@Sendable (LoopbackHTTPServer.Request, Int) -> LoopbackHTTPServer.Response?)?
    var streaming = true
    var onChunk: (@Sendable (Int) -> Void)?

    var requests: [String] { lock.withLock { log } }

    func handle(_ r: LoopbackHTTPServer.Request) -> LoopbackHTTPServer.Response {
        let n = lock.withLock { () -> Int in
            log.append("\(r.method) \(r.path)")
            return log.count
        }
        if let injected = inject?(r, n) { return injected }
        let segs = r.path.split(separator: "/").map(String.init)
        let bearer = r.header("Authorization")?.replacingOccurrences(of: "Bearer ", with: "")
        if ["point", "kunde"].contains(r.header("X-Tell-Privacy") ?? "") { return .json(403, ["ok": false, "error": "privacy_local_only"]) }
        if segs.first == "upload", segs.count == 2 {
            guard bearer == Self.operatorToken else { return .json(401, ["ok": false, "error": "unauthorized"]) }
            let id = segs[1]
            if r.method == "DELETE" {
                lock.withLock { _ = revoked.insert(id); finalized[id] = nil; chunks[id] = nil }
                return .json(200, ["ok": true, "revoked": id])
            }
            if r.method == "PUT" { lock.withLock { finalized[id] = r.body }; return .json(201, ["ok": true, "url": "https://clips.example.com/c/\(id)"]) }
        }
        guard streaming, segs.starts(with: ["api", "clips", "stream"]) else { return .json(405, ["ok": false, "error": "method_not_allowed"]) }
        if segs.count == 4, segs[3] == "init", r.method == "POST" {
            guard bearer == Self.operatorToken else { return .json(401, ["ok": false, "error": "unauthorized"]) }
            let body = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] ?? [:]
            guard ["privat", "genai", "standard"].contains(body["privacy"] as? String ?? "") else {
                return .json(403, ["ok": false, "error": "privacy_local_only"])
            }
            let id = ClipRemoteID.make(), token = ClipRemoteID.make() + ClipRemoteID.make()
            lock.withLock { tokens[id] = token; chunks[id] = [:] }
            return .json(201, ["ok": true, "id": id, "uploadToken": token, "expiresAt": NSNull(),
                               "limits": ["maxChunkBytes": 8 << 20, "maxChunks": 900, "maxClipBytes": 1 << 30, "uploadWindowSeconds": 86400]])
        }
        guard segs.count >= 5 else { return .json(404, ["ok": false, "error": "not_found"]) }
        let id = segs[3]
        guard let token = lock.withLock({ tokens[id] }), bearer == token else { return .json(401, ["ok": false, "error": "unauthorized"]) }
        if lock.withLock({ revoked.contains(id) }) { return .json(410, ["ok": false, "error": "revoked"]) }
        switch (segs[4], r.method) {
        case ("chunk", "PUT"):
            guard segs.count == 6, let seq = Int(segs[5]), !r.body.isEmpty else { return .json(400, ["ok": false, "error": "invalid_seq"]) }
            if seq == 0, r.body.count < 8 || r.body[4..<8] != Data("ftyp".utf8) { return .json(415, ["ok": false, "error": "not_a_video"]) }
            let existing = lock.withLock { chunks[id]?[seq] }
            if let existing { return existing == r.body ? .json(200, ["ok": true, "seq": seq, "duplicate": true]) : .json(409, ["ok": false, "error": "chunk_conflict"]) }
            lock.withLock { chunks[id]?[seq] = r.body; chunkSizes.append(r.body.count) }
            onChunk?(seq)
            return .json(201, ["ok": true, "seq": seq, "bytes": r.body.count])
        case ("finalize", "POST"):
            let body = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] ?? [:]
            guard let count = body["chunks"] as? Int, let bytes = body["bytes"] as? Int else {
                return .json(400, ["ok": false, "error": "chunks_and_bytes_required"])
            }
            let have = lock.withLock { chunks[id] ?? [:] }
            let missing = (0..<count).filter { have[$0] == nil }
            if !missing.isEmpty { return .json(409, ["ok": false, "error": "missing_chunks", "missing": missing]) }
            let file = (0..<count).reduce(into: Data()) { $0.append(have[$1]!) }
            guard file.count == bytes else { return .json(409, ["ok": false, "error": "size_mismatch", "bytes": file.count]) }
            lock.withLock { finalized[id] = file; finalizeBodies.append(body) }
            return .json(201, ["ok": true, "id": id, "url": "https://clips.example.com/c/\(id)", "expiresAt": NSNull()])
        case ("poster", "PUT"):
            lock.withLock { _ = posters.insert(id) }
            return .json(201, ["ok": true])
        default:
            return .json(404, ["ok": false, "error": "not_found"])
        }
    }

    func file(_ id: String) -> Data? { lock.withLock { finalized[id] } }
    /// Ein gespeichertes Stück verwerfen (der nächste `finalize` meldet es als fehlend)
    func drop(_ id: String, seq: Int) { lock.withLock { _ = chunks[id]?.removeValue(forKey: seq) } }
    func isRevoked(_ id: String) -> Bool { lock.withLock { revoked.contains(id) } }
}

/// Wave 4A (D-022): echter HTTP-Loopback, Upload in Stücken direkt aus der Datei, Retry nach 503, Widerruf, fail-closed
@Suite("Streaming-Clip-Upload über echten Loopback-HTTP-Server (D-022)", .serialized)
struct ClipStreamUploadE2ETests {
    static let worker = ClipWorkerConfig(base: "https://clips.example.com", token: FakeStreamWorker.operatorToken)!
    static let tuning = ClipStreamTuning(chunkBytes: 256 << 10, maxAttempts: 4, retryBase: 0.01)

    /// Exportdatei mit MP4-Kopf (`ftyp`) und `bytes` Zufallsdaten als eigene Exportdatei des Pakets
    static func bigExport(_ p: ClipPackage, bytes: Int) throws -> ClipExporter.Result {
        let src = FileManager.default.temporaryDirectory.appendingPathComponent("tell-stream-\(UUID().uuidString).mp4")
        var data = Data([0, 0, 0, 0x18] + Array("ftypisom".utf8))
        var g = SystemRandomNumberGenerator()
        data.append(contentsOf: (0..<bytes).map { _ in UInt8.random(in: 0...255, using: &g) })
        try data.write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }
        return ClipExporter.adoptForTesting(src, in: p)
    }

    static func server(_ worker: FakeStreamWorker) async throws -> LoopbackHTTPServer {
        let s = try LoopbackHTTPServer { worker.handle($0) }
        try await s.start()
        return s
    }

    final class Progress: @unchecked Sendable {
        let lock = NSLock()
        var values: [Double] = []
        func add(_ v: Double) { lock.withLock { values.append(v) } }
    }

    @Test("Mehrteiliger Upload aus der Datei, Retry nach 503, Link live, Widerruf räumt ab")
    func multiChunkRetryRevoke() async throws {
        let f = try await ClipUploaderTests.fixture()
        let worker = FakeStreamWorker()
        // erster Versuch von Stück 2 bekommt 503: derselbe Request mit denselben Bytes kommt noch einmal
        let failed = Progress()
        worker.inject = { r, _ in
            guard r.path.hasSuffix("/chunk/2"), failed.values.isEmpty else { return nil }
            failed.add(1)
            return .json(503, ["ok": false, "error": "uploads_disabled"])
        }
        let server = try await Self.server(worker)
        defer { server.stop() }
        let export = try Self.bigExport(f.package, bytes: 3 << 20)
        let original = try Data(contentsOf: export.url)
        let progress = Progress()
        let up = ClipUploader(config: Self.worker, transport: LoopbackTransport(port: server.port), tuning: Self.tuning)

        let link = try await up.uploadStreamed(f.package, export: export, store: f.store, onProgress: { progress.add($0) })

        #expect(link.isLive && link.url?.absoluteString == "https://clips.example.com/c/\(link.remoteID)")
        #expect(worker.file(link.remoteID) == original, "Server setzt genau die Export-Bytes zusammen")
        let chunkPuts = worker.requests.filter { $0.contains("/chunk/") }
        let expectedPuts = original.count / (256 << 10) + 2
        #expect(chunkPuts.count == expectedPuts, "13 Stücke plus eine Wiederholung: \(chunkPuts.count)")
        #expect(worker.requests.filter { $0.hasSuffix("/chunk/2") }.count == 2)
        #expect(worker.chunkSizes.allSatisfy { $0 <= 256 << 10 }, "kein Stück größer als 256 KiB")
        #expect(progress.values.first == 0 && progress.values.last == 1 && progress.values == progress.values.sorted())
        #expect(worker.requests.first == "POST /api/clips/stream/init")
        let fin = try #require(worker.finalizeBodies.first)
        #expect(fin["title"] as? String == f.package.manifest.displayTitle && fin["bytes"] as? Int == original.count)
        let lines = (fin["transcript"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
        #expect(!lines.contains("vor dem Schnitt"), "Herausgeschnittenes geht nie mit")
        #expect(f.package.shareLink()?.isLive == true)
        #expect(!FileManager.default.fileExists(atPath: export.url.path), "Exportdatei gehört dem Upload und ist weg")

        try await up.revoke(f.package, store: f.store)
        #expect(worker.isRevoked(link.remoteID) && worker.file(link.remoteID) == nil)
        #expect(worker.requests.last == "DELETE /upload/\(link.remoteID)")
        #expect(f.package.shareLink() == nil)
    }

    @Test("Init-Body trägt keinen Titel; Stücke nutzen das Clip-Token, nie das Betreiber-Token")
    func initCarriesNoContent() async throws {
        let f = try await ClipUploaderTests.fixture()
        let worker = FakeStreamWorker()
        let seen = Progress()
        worker.inject = { r, _ in
            if r.path.hasSuffix("/init") {
                let o = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] ?? [:]
                if o["title"] == nil, o["transcript"] == nil { seen.add(1) }
            }
            if r.path.contains("/chunk/"), r.header("Authorization") == "Bearer \(FakeStreamWorker.operatorToken)" { seen.add(-100) }
            return nil
        }
        let server = try await Self.server(worker)
        defer { server.stop() }
        _ = try await ClipUploader(config: Self.worker, transport: LoopbackTransport(port: server.port), tuning: Self.tuning)
            .uploadStreamed(f.package, export: try Self.bigExport(f.package, bytes: 600 << 10), store: f.store)
        #expect(seen.values == [1])
    }

    @Test("POINT, Kunde, fehlendes oder kaputtes Siegel und umgeschriebener geladener Clip: kein Byte erreicht den Server")
    func failClosedBeforeFirstByte() async throws {
        let worker = FakeStreamWorker()
        let server = try await Self.server(worker)
        defer { server.stop() }
        let up = ClipUploader(config: Self.worker, transport: LoopbackTransport(port: server.port), tuning: Self.tuning)
        func expectBlocked(_ p: ClipPackage, store: ClipStore, _ label: String) async throws {
            do {
                _ = try await up.uploadStreamed(p, export: try Self.bigExport(p, bytes: 64 << 10), store: store)
                Issue.record("\(label): Upload lief")
            } catch let e as ClipShareError {
                guard case .privacyLocalOnly = e else { Issue.record("\(label): \(e)"); return }
            }
        }
        for profile in [MeetingPrivacyProfile.point, .kunde] {
            let f = try await ClipUploaderTests.fixture(profile: profile)
            try await expectBlocked(f.package, store: f.store, profile.rawValue)
        }
        // Siegel fehlt
        let missing = try await ClipUploaderTests.fixture()
        try FileManager.default.removeItem(at: missing.package.url.appendingPathComponent(ClipProfileSeal.sealName))
        try await expectBlocked(missing.package, store: missing.store, "Siegel fehlt")
        // Siegel beschädigt
        let broken = try await ClipUploaderTests.fixture()
        try Data("{\"kaputt\":true}".utf8).write(to: broken.package.url.appendingPathComponent(ClipProfileSeal.sealName))
        try await expectBlocked(broken.package, store: broken.store, "Siegel kaputt")
        // Inhalt nach dem Siegeln ausgetauscht
        let swapped = try await ClipUploaderTests.fixture()
        try Data(repeating: 0xB2, count: 1000).write(to: swapped.package.videoURL)
        try await expectBlocked(swapped.package, store: swapped.store, "Video getauscht")
        // bereits geladener privat-Clip, auf der Platte inzwischen POINT: der Stand im Speicher öffnet nichts
        let loaded = try await ClipUploaderTests.fixture()
        var m = loaded.package.manifest
        m.profile = .point
        try loaded.store.writeManifest(m, in: loaded.package.url)
        try await expectBlocked(loaded.package, store: loaded.store, "geladen, dann POINT")

        #expect(worker.requests.isEmpty, "Requests am Server: \(worker.requests)")
    }

    @Test("Abbruch per Task.cancel mitten im Upload baut den Link zurück")
    func cancelRollsBack() async throws {
        let f = try await ClipUploaderTests.fixture()
        let worker = FakeStreamWorker()
        let server = try await Self.server(worker)
        defer { server.stop() }
        let up = ClipUploader(config: Self.worker, transport: LoopbackTransport(port: server.port), tuning: Self.tuning)
        let export = try Self.bigExport(f.package, bytes: 4 << 20)
        let started = AsyncStream<Void>.makeStream()
        worker.onChunk = { seq in if seq == 1 { started.continuation.yield(); started.continuation.finish() } }
        let task = Task { try await up.uploadStreamed(f.package, export: export, store: f.store) }
        for await _ in started.stream { break }
        task.cancel()
        let result = await task.result
        #expect((try? result.get()) == nil)
        let id = try #require(worker.requests.compactMap { $0.hasPrefix("DELETE /upload/") ? String($0.dropFirst("DELETE /upload/".count)) : nil }.first)
        #expect(worker.isRevoked(id) && worker.file(id) == nil)
        #expect(f.package.shareLink() == nil, "kein Link bleibt stehen")
        #expect(worker.requests.filter { $0.contains("/chunk/") }.count < 16, "nicht alle Stücke gesendet")
    }

    @Test("Worker ohne Streaming (405): bisheriger Direkt-Upload")
    func fallsBackToDirectUpload() async throws {
        let f = try await ClipUploaderTests.fixture()
        let worker = FakeStreamWorker()
        worker.streaming = false
        let server = try await Self.server(worker)
        defer { server.stop() }
        let export = try Self.bigExport(f.package, bytes: 300 << 10)
        let original = try Data(contentsOf: export.url)
        let link = try await ClipUploader(config: Self.worker, transport: LoopbackTransport(port: server.port), tuning: Self.tuning)
            .uploadStreamed(f.package, export: export, store: f.store)
        #expect(link.isLive)
        #expect(worker.requests.first == "POST /api/clips/stream/init")
        #expect(worker.requests.contains("PUT /upload/\(link.remoteID)"))
        #expect(worker.file(link.remoteID) == original, "Direkt-Upload überträgt dieselben Export-Bytes")
    }

    @Test("Tageskontingent (429, Retry-After 1 h): kein Warten, Rückbau, Link nicht live")
    func quotaFailsFast() async throws {
        let f = try await ClipUploaderTests.fixture()
        let worker = FakeStreamWorker()
        worker.inject = { r, _ in r.path.hasSuffix("/chunk/1") ? .json(429, ["ok": false, "error": "quota_exceeded"], headers: ["Retry-After": "3600"]) : nil }
        let server = try await Self.server(worker)
        defer { server.stop() }
        let clock = ContinuousClock.now
        do {
            _ = try await ClipUploader(config: Self.worker, transport: LoopbackTransport(port: server.port), tuning: Self.tuning)
                .uploadStreamed(f.package, export: try Self.bigExport(f.package, bytes: 700 << 10), store: f.store)
            Issue.record("Upload lief trotz Kontingent")
        } catch let e as ClipShareError {
            #expect(e == .quotaExceeded)
            #expect(e.description == "Tageslimit des Clip-Workers erreicht. Morgen erneut versuchen. Der Clip bleibt lokal.")
        }
        #expect(ContinuousClock.now - clock < .seconds(20))
        #expect(worker.requests.contains { $0.hasPrefix("DELETE /upload/") })
        #expect(f.package.shareLink() == nil)
    }

    // MARK: Astra-P0/P1 und Neon-Must-Fixes (Wave 4A Härtung)

    /// Manifest auf der Platte auf POINT umschreiben (wie eine Profiländerung während des Uploads)
    static func switchToPoint(_ p: ClipPackage, store: ClipStore) {
        var m = p.manifest
        m.profile = .point
        try? store.writeManifest(m, in: p.url)
    }

    static func deleted(_ worker: FakeStreamWorker) -> [String] {
        worker.requests.compactMap { $0.hasPrefix("DELETE /upload/") ? String($0.dropFirst("DELETE /upload/".count)) : nil }
    }

    static func expectPrivacyStop(_ up: ClipUploader, _ f: (package: ClipPackage, store: ClipStore), export: ClipExporter.Result) async {
        do {
            _ = try await up.uploadStreamed(f.package, export: export, store: f.store)
            Issue.record("Upload lief trotz POINT")
        } catch let e as ClipShareError {
            guard case .privacyLocalOnly = e else { Issue.record("falscher Fehler: \(e)"); return }
        } catch {
            Issue.record("falscher Fehler: \(error)")
        }
    }

    @Test("P0: Clip wird nach init POINT, bevor ein Stück rausgeht: 0 Datenbytes, Sitzung per DELETE zurückgebaut")
    func profileSwitchAfterInit() async throws {
        let f = try await ClipUploaderTests.fixture()
        let worker = FakeStreamWorker()
        worker.inject = { r, _ in
            if r.path.hasSuffix("/init") { Self.switchToPoint(f.package, store: f.store) }
            return nil
        }
        let server = try await Self.server(worker)
        defer { server.stop() }
        let up = ClipUploader(config: Self.worker, transport: LoopbackTransport(port: server.port), tuning: Self.tuning)
        await Self.expectPrivacyStop(up, (f.package, f.store), export: try Self.bigExport(f.package, bytes: 600 << 10))
        #expect(worker.chunkSizes.isEmpty, "kein Stück erreicht den Server")
        #expect(!worker.requests.contains { $0.contains("/chunk/") || $0.hasSuffix("/finalize") || $0.hasSuffix("/poster") })
        #expect(Self.deleted(worker).count == 1, "angelegte Sitzung wird zurückgebaut: \(worker.requests)")
        #expect(f.package.shareLink() == nil)
    }

    @Test("P0: Clip wird mitten im Upload POINT: kein weiteres Stück, kein finalize, DELETE")
    func profileSwitchMidUpload() async throws {
        let f = try await ClipUploaderTests.fixture()
        let worker = FakeStreamWorker()
        worker.onChunk = { seq in if seq == 1 { Self.switchToPoint(f.package, store: f.store) } }
        let server = try await Self.server(worker)
        defer { server.stop() }
        let up = ClipUploader(config: Self.worker, transport: LoopbackTransport(port: server.port), tuning: Self.tuning)
        await Self.expectPrivacyStop(up, (f.package, f.store), export: try Self.bigExport(f.package, bytes: 2 << 20))
        #expect(worker.requests.filter { $0.contains("/chunk/") }.count == 2, "nach dem Wechsel geht kein Stück mehr raus")
        #expect(!worker.requests.contains { $0.hasSuffix("/finalize") || $0.hasSuffix("/poster") })
        let id = try #require(Self.deleted(worker).first)
        #expect(worker.isRevoked(id) && worker.file(id) == nil)
        #expect(f.package.shareLink() == nil)
    }

    @Test("P0: Wechsel auf POINT während eines 503: die Wiederholung geht nicht raus")
    func profileSwitchBeforeRetry() async throws {
        let f = try await ClipUploaderTests.fixture()
        let worker = FakeStreamWorker()
        worker.inject = { r, _ in
            guard r.path.hasSuffix("/chunk/1") else { return nil }
            Self.switchToPoint(f.package, store: f.store)
            return .json(503, ["ok": false, "error": "busy"])
        }
        let server = try await Self.server(worker)
        defer { server.stop() }
        let up = ClipUploader(config: Self.worker, transport: LoopbackTransport(port: server.port), tuning: Self.tuning)
        await Self.expectPrivacyStop(up, (f.package, f.store), export: try Self.bigExport(f.package, bytes: 1 << 20))
        #expect(worker.requests.filter { $0.hasSuffix("/chunk/1") }.count == 1, "keine Wiederholung nach dem Wechsel")
        #expect(Self.deleted(worker).count == 1)
    }

    @Test("P0: alter Worker (405) und Clip inzwischen POINT: kein Direkt-PUT")
    func profileSwitchBeforeFallback() async throws {
        let f = try await ClipUploaderTests.fixture()
        let worker = FakeStreamWorker()
        worker.streaming = false
        worker.inject = { r, _ in
            if r.path.hasSuffix("/init") { Self.switchToPoint(f.package, store: f.store) }
            return nil
        }
        let server = try await Self.server(worker)
        defer { server.stop() }
        let up = ClipUploader(config: Self.worker, transport: LoopbackTransport(port: server.port), tuning: Self.tuning)
        await Self.expectPrivacyStop(up, (f.package, f.store), export: try Self.bigExport(f.package, bytes: 300 << 10))
        #expect(worker.requests == ["POST /api/clips/stream/init"], "\(worker.requests)")
    }

    @Test("P1: 409 missing_chunks sendet das Stück mit gleichem Hash nach und schließt ab")
    func missingChunksResent() async throws {
        let f = try await ClipUploaderTests.fixture()
        let worker = FakeStreamWorker()
        let once = Progress()
        worker.inject = { [weak worker] r, _ in
            guard r.path.hasSuffix("/finalize"), once.values.isEmpty else { return nil }
            once.add(1)
            worker?.drop(r.path.split(separator: "/").map(String.init)[3], seq: 1)
            return nil
        }
        let server = try await Self.server(worker)
        defer { server.stop() }
        let export = try Self.bigExport(f.package, bytes: 700 << 10)
        let original = try Data(contentsOf: export.url)
        let link = try await ClipUploader(config: Self.worker, transport: LoopbackTransport(port: server.port), tuning: Self.tuning)
            .uploadStreamed(f.package, export: export, store: f.store)
        #expect(link.isLive)
        #expect(worker.requests.filter { $0.hasSuffix("/chunk/1") }.count == 2, "Stück 1 einmal nachgesendet")
        #expect(worker.file(link.remoteID) == original)
    }

    @Test("P1: Exportdatei nach dem ersten Durchlauf verändert: nachgefordertes Stück geht nicht raus, DELETE")
    func missingChunkTamperedAborts() async throws {
        let f = try await ClipUploaderTests.fixture()
        let worker = FakeStreamWorker()
        let export = try Self.bigExport(f.package, bytes: 700 << 10)
        let once = Progress()
        let url = export.url
        worker.inject = { [weak worker] r, _ in
            guard r.path.hasSuffix("/finalize"), once.values.isEmpty else { return nil }
            once.add(1)
            worker?.drop(r.path.split(separator: "/").map(String.init)[3], seq: 1)
            // dieselbe Datei (gleicher Inode) an Stelle von Stück 1 überschreiben
            if let h = try? FileHandle(forWritingTo: url) {
                try? h.seek(toOffset: UInt64(256 << 10) + 10)
                try? h.write(contentsOf: Data(repeating: 0xEE, count: 64))
                try? h.close()
            }
            return nil
        }
        let server = try await Self.server(worker)
        defer { server.stop() }
        do {
            _ = try await ClipUploader(config: Self.worker, transport: LoopbackTransport(port: server.port), tuning: Self.tuning)
                .uploadStreamed(f.package, export: export, store: f.store)
            Issue.record("Upload lief mit veränderter Datei")
        } catch let e as ClipShareError {
            #expect(e == .exportMismatch)
        }
        #expect(worker.requests.filter { $0.hasSuffix("/chunk/1") }.count == 1, "verändertes Stück nie gesendet")
        let id = try #require(Self.deleted(worker).first)
        #expect(worker.isRevoked(id))
        #expect(f.package.shareLink() == nil)
    }

    @Test("P1: init trägt einen festen Idempotency-Key; 503 wiederholt mit demselben Schlüssel")
    func initIdempotencyKeyStable() async throws {
        let f = try await ClipUploaderTests.fixture()
        let worker = FakeStreamWorker()
        final class Keys: @unchecked Sendable { let lock = NSLock(); var all: [String] = [] }
        let keys = Keys()
        worker.inject = { r, _ in
            guard r.path.hasSuffix("/init") else { return nil }
            let first = keys.lock.withLock { () -> Bool in
                keys.all.append(r.header("Idempotency-Key") ?? "")
                return keys.all.count == 1
            }
            return first ? .json(503, ["ok": false, "error": "busy"]) : nil
        }
        let server = try await Self.server(worker)
        defer { server.stop() }
        let link = try await ClipUploader(config: Self.worker, transport: LoopbackTransport(port: server.port), tuning: Self.tuning)
            .uploadStreamed(f.package, export: try Self.bigExport(f.package, bytes: 300 << 10), store: f.store)
        #expect(link.isLive)
        #expect(keys.all.count == 2 && keys.all[0] == keys.all[1] && UUID(uuidString: keys.all[0]) != nil, "\(keys.all)")
    }

    @Test("P1: Antwort auf init geht nach dem Absenden verloren: kein zweites init, ehrlicher Fehler, kein Stück")
    func initNotDuplicatedOnLostResponse() async throws {
        let f = try await ClipUploaderTests.fixture()
        let worker = FakeStreamWorker()
        worker.inject = { r, _ in r.path.hasSuffix("/init") ? .dropConnection : nil }
        let server = try await Self.server(worker)
        defer { server.stop() }
        do {
            _ = try await ClipUploader(config: Self.worker, transport: LoopbackTransport(port: server.port), tuning: Self.tuning)
                .uploadStreamed(f.package, export: try Self.bigExport(f.package, bytes: 300 << 10), store: f.store)
            Issue.record("Upload lief ohne Antwort auf init")
        } catch let e as ClipShareError {
            #expect(e.canRetry)
        }
        #expect(worker.requests.filter { $0.hasSuffix("/init") }.count == 1, "\(worker.requests)")
        #expect(!worker.requests.contains { $0.contains("/chunk/") })
        #expect(f.package.shareLink() == nil)
    }

    @Test("410 während des Uploads: deutscher Satz, Rückbau, Link nicht live")
    func goneIsGerman() async throws {
        let f = try await ClipUploaderTests.fixture()
        let worker = FakeStreamWorker()
        worker.inject = { r, _ in r.path.hasSuffix("/chunk/1") ? .json(410, ["ok": false, "error": "upload_expired"]) : nil }
        let server = try await Self.server(worker)
        defer { server.stop() }
        do {
            _ = try await ClipUploader(config: Self.worker, transport: LoopbackTransport(port: server.port), tuning: Self.tuning)
                .uploadStreamed(f.package, export: try Self.bigExport(f.package, bytes: 700 << 10), store: f.store)
            Issue.record("Upload lief trotz 410")
        } catch let e as ClipShareError {
            #expect(e == .gone)
            #expect(e.description == "Upload-Sitzung ist abgelaufen oder wurde widerrufen. Bitte erneut teilen. Der Clip bleibt lokal.")
            #expect(!e.description.contains("upload_expired"))
        }
        #expect(!Self.deleted(worker).isEmpty)
        #expect(f.package.shareLink() == nil)
    }
}
