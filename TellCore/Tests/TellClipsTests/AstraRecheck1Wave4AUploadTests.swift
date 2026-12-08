import Foundation
import Testing
@testable import TellClips
import TellCore

/// Astra Re-Check #1 (Wave 4A): Freigabe nach dem letzten Request vor `.live` und Transkript nur aus gesiegelten Bytes
@Suite("Astra Re-Check #1 · Clip-Upload über Loopback", .serialized)
struct AstraRecheck1Wave4AUploadTests {
    typealias E2E = ClipStreamUploadE2ETests

    static func uploader(_ server: LoopbackHTTPServer) -> ClipUploader {
        ClipUploader(config: E2E.worker, transport: LoopbackTransport(port: server.port), tuning: E2E.tuning)
    }

    static func breakSeal(_ p: ClipPackage) {
        try? Data("kaputt".utf8).write(to: p.url.appendingPathComponent(ClipProfileSeal.sealName))
    }

    static func expectRolledBack(_ worker: FakeStreamWorker, _ p: ClipPackage) throws {
        let id = try #require(E2E.deleted(worker).first, "kein DELETE: \(worker.requests)")
        #expect(worker.isRevoked(id) && worker.file(id) == nil)
        #expect(p.shareLink() == nil, "kein `.live`-Link gespeichert")
    }

    // MARK: P0 · Freigabe nach dem letzten Request

    @Test("P0 Streaming: Clip wird während finalize (ohne Poster) POINT: DELETE, kein .live")
    func switchDuringFinalize() async throws {
        let f = try await ClipUploaderTests.fixture()
        let worker = FakeStreamWorker()
        worker.inject = { r, _ in
            if r.path.hasSuffix("/finalize") { E2E.switchToPoint(f.package, store: f.store) }
            return nil
        }
        let server = try await E2E.server(worker)
        defer { server.stop() }
        await E2E.expectPrivacyStop(Self.uploader(server), (f.package, f.store), export: try E2E.bigExport(f.package, bytes: 300 << 10))
        #expect(worker.requests.contains { $0.hasSuffix("/finalize") })
        #expect(!worker.requests.contains { $0.hasSuffix("/poster") }, "Testdatei ohne Bild: finalize ist der letzte Request")
        try Self.expectRolledBack(worker, f.package)
    }

    @Test("P0 Streaming: Siegel bricht während des Poster-PUT: DELETE, kein .live")
    func sealBrokenDuringPoster() async throws {
        let f = try await ClipUploaderTests.fixture()
        let worker = FakeStreamWorker()
        worker.inject = { r, _ in
            if r.path.hasSuffix("/poster") { Self.breakSeal(f.package) }
            return nil
        }
        let server = try await E2E.server(worker)
        defer { server.stop() }
        // echtes MP4: das Vorschaubild entsteht und geht als letzter Request raus
        await E2E.expectPrivacyStop(Self.uploader(server), (f.package, f.store), export: ClipExporter.adoptForTesting(f.share, in: f.package))
        #expect(worker.requests.contains { $0.hasSuffix("/poster") })
        try Self.expectRolledBack(worker, f.package)
    }

    @Test("P0 Direkt-Upload: Clip wird während des meta-PUT POINT: DELETE, kein .live")
    func switchDuringDirectMeta() async throws {
        let f = try await ClipUploaderTests.fixture()
        let worker = FakeStreamWorker()
        worker.streaming = false
        worker.inject = { r, _ in
            if r.method == "PUT", r.path.contains("teil=meta") { E2E.switchToPoint(f.package, store: f.store) }
            return nil
        }
        let server = try await E2E.server(worker)
        defer { server.stop() }
        await E2E.expectPrivacyStop(Self.uploader(server), (f.package, f.store), export: try E2E.bigExport(f.package, bytes: 300 << 10))
        #expect(worker.requests.contains { $0.contains("teil=meta") })
        try Self.expectRolledBack(worker, f.package)
    }

    // MARK: P1 · Transkript nur aus gesiegelten Bytes

    @Test("P1: transcript.json nach der Siegelprüfung untergeschoben: kein Request, kein Geheimtext beim Worker",
          arguments: [true, false])
    func swappedTranscriptNeverSent(streamed: Bool) async throws {
        let f = try await ClipUploaderTests.fixture()
        let worker = FakeStreamWorker()
        let server = try await E2E.server(worker)
        defer { server.stop() }
        var up = Self.uploader(server)
        let transcriptURL = f.package.transcriptURL
        up.afterPolicyCheckForTesting = {
            let secret = [ClipTranscriptSegment(start: 2, end: 5, text: "Gehalt Trainer Müller")]
            try? JSONEncoder().encode(secret).write(to: transcriptURL, options: .atomic)
        }
        let export = try E2E.bigExport(f.package, bytes: 300 << 10)
        do {
            _ = streamed ? try await up.uploadStreamed(f.package, export: export, store: f.store)
                : try await up.upload(f.package, export: export, store: f.store)
            Issue.record("Upload lief mit untergeschobenem Transkript")
        } catch let e as ClipShareError {
            guard case .privacyLocalOnly = e else { Issue.record("falscher Fehler: \(e)"); return }
        }
        #expect(worker.requests.isEmpty, "kein Byte geht raus: \(worker.requests)")
        #expect(f.package.shareLink() == nil)
    }
}
