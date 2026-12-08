import Foundation
import Testing
@testable import TellSync

/// zählt Anfragen; jede Antwort wäre ein Fehler, weil vorher abgelehnt werden muss
private final class RecordingClient: SyncHTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [URLRequest] = []
    var requests: [URLRequest] { lock.withLock { seen } }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { seen.append(request) }
        throw SyncTransportError.invalidResponse
    }
}

@Suite("Launch-Audit · Sync-Transport: kein Klartext, keine fremden Weiterleitungen")
struct LaunchAuditTransportTests {
    @Test("WebDAV nur mit https:// und Host; http:// wird schon beim Anlegen abgelehnt")
    func webdavRequiresHTTPS() throws {
        #expect(throws: WebDAVConfig.ConfigError.insecureURL) {
            _ = try WebDAVConfig(folder: URL(string: "http://cloud.example.org/dav/")!, username: "nutzer", password: "pw")
        }
        #expect(throws: WebDAVConfig.ConfigError.insecureURL) {
            _ = try WebDAVConfig(folder: URL(fileURLWithPath: "/tmp/dav"), username: "nutzer", password: "pw")
        }
        let ok = try WebDAVConfig(folder: URL(string: "https://cloud.example.org/dav")!, username: "nutzer", password: "pw")
        #expect(ok.folder.absoluteString == "https://cloud.example.org/dav/")
    }

    @Test("Nachträglich auf http:// geänderte Konfiguration schickt nie eine Anfrage (kein Passwort im Klartext)")
    func mutatedConfigSendsNothing() async throws {
        var cfg = try WebDAVConfig(folder: URL(string: "https://cloud.example.org/dav/")!, username: "nutzer", password: "pw")
        cfg.folder = URL(string: "http://cloud.example.org/dav/")!
        let client = RecordingClient()
        let t = BYOStorageTransport(.webdav(cfg), client: client)
        await #expect(throws: WebDAVConfig.ConfigError.insecureURL) { _ = try await t.list(after: nil) }
        #expect(client.requests.isEmpty)
    }

    @Test("Weiterleitung nur im selben Ursprung: fremder Host, anderer Port und https → http werden abgelehnt")
    func redirectGuard() {
        let relay = URL(string: "https://relay.example.com/v1/vault/abc")!
        #expect(SyncRedirectGuard.allows(from: relay, to: URL(string: "https://relay.example.com/v1/vault/abc/blobs")!))
        #expect(SyncRedirectGuard.allows(from: relay, to: URL(string: "https://RELAY.example.com:443/x")!))
        #expect(!SyncRedirectGuard.allows(from: relay, to: URL(string: "http://relay.example.com/x")!))
        #expect(!SyncRedirectGuard.allows(from: relay, to: URL(string: "https://evil.example.net/x")!))
        #expect(!SyncRedirectGuard.allows(from: relay, to: URL(string: "https://relay.example.com:8443/x")!))
        #expect(!SyncRedirectGuard.allows(from: relay, to: nil))
    }
}
