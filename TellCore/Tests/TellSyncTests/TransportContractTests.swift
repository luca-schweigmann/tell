import CryptoKit
import Foundation
import Network
import Testing
@testable import TellCore
@testable import TellSync

private func tempDir(_ tag: String) -> URL {
    URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tellsync-\(tag)-\(UUID().uuidString)", isDirectory: true)
}

private let relayURL = URL(string: "https://relay.tell.test")!

private func sample() -> SyncSnapshot {
    SyncSnapshot(glossary: LocalGlossaryData(terms: ["Nordstern", "GraphQL"], aliases: ["nord stern": "Nordstern"]),
                 snippets: [SyncSnippet(id: "s1", trigger: "Kalender-Link", text: "https://cal.com/luca/30min", updated: 1)],
                 notes: [SyncMeetingNote(id: "m/n1", meetingID: "m", title: "Vereinsabend", text: "Hallenmiete bleibt gleich", profile: .privat),
                         SyncMeetingNote(id: "p/1", meetingID: "p", title: "POINT intern", text: "Gehaltsliste POINT", profile: .point)])
}

private let secrets = ["Nordstern", "Kalender-Link", "cal.com", "Hallenmiete", "Gehaltsliste", "mac-geraet", "phone-geraet"]

@Suite("TellSync: Tell Relay (Vertrag contract/relay-api.md)")
struct RelayTransportTests {
    @Test("Mac ↔ iPhone über den Relay: Bearer-Token nur im Kopf, Server sieht nur vault_id, Namen und gepaddete TSB1-Blobs")
    func endToEnd() async throws {
        let root = tempDir("relay"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random(), server = FakeRelay()
        let mac = TellSyncStore(dir: root.appendingPathComponent("mac"), device: "mac-geraet")
        let phone = TellSyncStore(dir: root.appendingPathComponent("phone"), device: "phone-geraet")
        try mac.enable(key: key); try phone.enable(key: try SyncKey(phrase: key.phrase))
        let relayMac = TellRelayTransport(baseURL: relayURL, key: key, client: server)
        let relayPhone = TellRelayTransport(baseURL: relayURL, key: try SyncKey(phrase: key.phrase), client: server)

        let m1 = try await mac.sync(local: sample(), remotes: [("relay", relayMac)], apply: { _ in })
        #expect(m1.copied[0].pushed == 1 && m1.round.staged.refused == 1)
        let p1 = try await phone.sync(local: SyncSnapshot(), remotes: [("relay", relayPhone)], apply: { _ in })
        #expect(p1.copied[0].pulled == 1)
        #expect(p1.round.snapshot.notes.map(\.id) == ["m/n1"] && p1.round.snapshot.glossary.terms == ["GraphQL", "Nordstern"])

        // Server-Sicht: nur der Hash des Tokens, nur Chiffrat
        let vault = try #require(server.vault(key.vaultID))
        #expect(vault.tokenHash == key.relayTokenSHA256)
        for b in vault.blobs {
            #expect(b.data.prefix(4) == Data("TSB1".utf8) && (b.data.count - SyncEnvelope.overhead) % 512 == 0)
            for s in secrets { #expect(b.data.range(of: Data(s.utf8)) == nil, "Klartext \(s) beim Server") }
        }
        for r in server.requests {
            #expect(r.value(forHTTPHeaderField: "Authorization") == "Bearer \(key.relayToken)")
            #expect(!r.url!.absoluteString.contains(key.relayToken))
            #expect(r.httpBody.map { $0.range(of: Data(key.relayToken.utf8)) == nil } ?? true)
            #expect(r.url!.path.hasPrefix("/v1/vault/\(key.vaultID)/"))
        }
        // Cursor: zweite Runde fragt nur nach Neuem
        let again = try await phone.sync(local: p1.round.snapshot, remotes: [("relay", relayPhone)], apply: { _ in })
        #expect(again.copied[0] == SyncReplicator.Copied())
        let lastList = try #require(server.requests.last { $0.httpMethod == "GET" && $0.url!.path.hasSuffix("/blobs") })
        #expect(lastList.url!.query?.contains("after=1") == true)
    }

    @Test("Fehler des Relays: fremder Token 403, Quota 507, zu groß, Konflikt, offline: nichts geht verloren, nächste Runde holt nach")
    func failures() async throws {
        let root = tempDir("relayfail"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random(), server = FakeRelay()
        let relay = TellRelayTransport(baseURL: relayURL, key: key, client: server)
        let blob = try SyncEnvelope.seal(ChangeBundle(id: "b", device: "d", records: []), key: key)
        let name = SyncEngine.randomName()
        try await relay.upload(name, blob)
        try await relay.upload(name, blob)   // Wiederholung (Background-Upload) ist idempotent
        let other = try SyncEnvelope.seal(ChangeBundle(id: "anders", device: "d", records: []), key: key)
        await #expect(throws: SyncTransportError.conflict) { try await relay.upload(name, other) }
        // Klartext, ungepaddete oder fremde Bytes verlassen das Gerät nie
        for junk in [Data("{\"records\":[]}".utf8), blob + Data([0]), Data("TSB2".utf8) + blob.dropFirst(4), Data(blob.prefix(100))] {
            await #expect(throws: SyncTransportError.unsealed) { try await relay.upload(SyncEngine.randomName(), junk) }
        }
        await #expect(throws: SyncTransportError.tooLarge) { try await relay.upload(SyncEngine.randomName(), Data(count: SyncBlobName.maxBytes + 1)) }
        await #expect(throws: SyncTransportError.invalidName) { try await relay.upload("../x.tsb", blob) }

        // anderer Tresor-Schlüssel mit derselben vault_id (gefälschter Token): 403
        struct Forger: SyncHTTPClient {
            let inner: FakeRelay
            func send(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) {
                var r = r; r.setValue("Bearer " + String(repeating: "a", count: 64), forHTTPHeaderField: "Authorization")
                return try await inner.send(r)
            }
        }
        let forged = TellRelayTransport(baseURL: relayURL, key: key, client: Forger(inner: server))
        await #expect(throws: SyncTransportError.forbidden) { _ = try await forged.list(after: nil) }

        // Quota: 1 GiB je Tresor (hier klein gesetzt)
        server.quota = server.storedBytes(key.vaultID) + blob.count
        try await relay.upload(SyncEngine.randomName(), blob)
        await #expect(throws: SyncTransportError.quotaExceeded) { try await relay.upload(SyncEngine.randomName(), blob) }
        let usage = try await relay.usage()
        #expect(usage.count == 2 && usage.bytes == 2 * blob.count && usage.seq == "2")

        // offline: Sync wirft, lokaler Stand und Spiegel bleiben, nächste Runde liefert
        server.quota = 1 << 30
        let mac = TellSyncStore(dir: root.appendingPathComponent("mac"), device: "mac")
        try mac.enable(key: key)
        server.offline = true
        await #expect(throws: URLError.self) { _ = try await mac.sync(local: sample(), remotes: [("relay", relay)], apply: { _ in }) }
        #expect(try mac.blobs.list().count == 1)
        server.offline = false
        let r = try await mac.sync(local: sample(), remotes: [("relay", relay)], apply: { _ in })
        #expect(r.copied[0].pushed == 1)
    }

    @Test("Background-URLSession-Pfad: Anfrage ohne Körper + 0600-Datei mit genau den versiegelten Bytes; Upload-Task trägt die Datei")
    func backgroundUpload() throws {
        let dir = tempDir("bg"); defer { try? FileManager.default.removeItem(at: dir) }
        let key = SyncKey.random()
        let relay = TellRelayTransport(baseURL: relayURL, key: key)
        let blob = try SyncEnvelope.seal(ChangeBundle(id: "b", device: "d", records: []), key: key)
        let name = SyncEngine.randomName()
        let req = try relay.backgroundUploadRequest(name: name, size: blob.count)
        #expect(req.httpMethod == "PUT" && req.httpBody == nil)
        #expect(req.url == relayURL.appendingPathComponent("v1/vault/\(key.vaultID)/blobs/\(name)"))
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer \(key.relayToken)")
        #expect(req.value(forHTTPHeaderField: "Content-Length") == String(blob.count))
        let file = try TellRelayTransport.stageBackgroundUpload(name: name, data: blob, in: dir)
        #expect(try Data(contentsOf: file) == blob)
        #expect((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let task = try relay.backgroundUploadTask(session: URLSession(configuration: .ephemeral), name: SyncEngine.randomName(), data: blob, stagingDir: dir)
        #expect(task.originalRequest?.httpMethod == "PUT" && task.taskDescription?.hasPrefix("tell-sync-relay:") == true)
        task.cancel()
        #expect(throws: SyncTransportError.invalidName) { try relay.backgroundUploadRequest(name: "x.tsb", size: 1) }
        #expect(throws: SyncTransportError.tooLarge) { try relay.backgroundUploadRequest(name: name, size: SyncBlobName.maxBytes + 1) }
    }

    @Test("WebSocket-Wakeup: wss-URL mit Bearer, Nachrichten hello/new/deleted, Unbekanntes ignoriert; Server weckt nach PUT")
    func wakeup() async throws {
        let key = SyncKey.random()
        let relay = TellRelayTransport(baseURL: relayURL, key: key)
        let ws = relay.wakeupRequest()
        #expect(ws.url?.absoluteString == "wss://relay.tell.test/v1/vault/\(key.vaultID)/ws")
        #expect(ws.value(forHTTPHeaderField: "Authorization") == "Bearer \(key.relayToken)")
        #expect(TellRelayTransport(baseURL: URL(string: "http://127.0.0.1:8787")!, key: key).wakeupRequest().url?.scheme == "ws")
        #expect(TellRelayTransport.parseWakeup(#"{"type":"hello","seq":"0"}"#) == .hello(seq: "0"))
        #expect(TellRelayTransport.parseWakeup(#"{"type":"new","seq":"8"}"#) == .new(seq: "8"))
        #expect(TellRelayTransport.parseWakeup(#"{"type":"deleted","count":3}"#) == .deleted(count: 3))
        #expect(TellRelayTransport.parseWakeup(#"{"type":"blob","data":"x"}"#) == nil)
        #expect(TellRelayTransport.parseWakeup("pong") == nil)
        let server = FakeRelay()
        let r = TellRelayTransport(baseURL: relayURL, key: key, client: server)
        try await r.upload(SyncEngine.randomName(), try SyncEnvelope.seal(ChangeBundle(id: "b", device: "d", records: []), key: key))
        #expect(server.wakeups.compactMap(TellRelayTransport.parseWakeup) == [.new(seq: "1")])
    }

    @Test("Paging des Relays: 1200 Blobs in Seiten à 500, Cursor streng aufsteigend, Löschen in Blöcken à 1000")
    func paging() async throws {
        let key = SyncKey.random(), server = FakeRelay()
        let relay = TellRelayTransport(baseURL: relayURL, key: key, client: server)
        let blob = try SyncEnvelope.seal(ChangeBundle(id: "b", device: "d", records: []), key: key)
        var names: [String] = []
        for _ in 0..<1200 { let n = SyncEngine.randomName(); names.append(n); try await relay.upload(n, blob) }
        let all = try await relay.listAll(after: nil)
        #expect(all.items.map(\.name) == names && all.lastCursor == "1200")
        let seqs = all.items.compactMap { $0.cursor.flatMap(Int.init) }
        #expect(seqs == Array(1...1200))
        #expect(try await SyncReplicator.wipe(relay) == 1200)
        #expect(try await relay.listAll(after: nil).items.isEmpty)
        #expect(server.requests.filter { $0.httpMethod == "DELETE" }.count == 2)
    }
}

@Suite("TellSync: BYO-Speicher (S3/R2 SigV4, WebDAV, Ordner) auf demselben TSB1-Format")
struct BYOStorageTests {
    static let akid = "AKIAIOSFODNN7EXAMPLE", secret = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
    static let date = Date(timeIntervalSince1970: 1_369_353_600)   // 2013-05-24T00:00:00Z

    static func signature(_ r: URLRequest) -> String? {
        r.value(forHTTPHeaderField: "Authorization")?.components(separatedBy: "Signature=").last
    }

    @Test("SigV4 gegen die offiziellen AWS-S3-Beispiele (GET Object mit Range, ListObjects)")
    func awsVectors() {
        var get = URLRequest(url: URL(string: "https://examplebucket.s3.amazonaws.com/test.txt")!)
        get.httpMethod = "GET"
        get.setValue("bytes=0-9", forHTTPHeaderField: "Range")
        SigV4.sign(&get, body: Data(), region: "us-east-1", service: "s3", accessKey: Self.akid, secret: Self.secret, date: Self.date)
        #expect(Self.signature(get) == "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41")
        #expect(get.value(forHTTPHeaderField: "Authorization")?.contains("Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request") == true)
        #expect(get.value(forHTTPHeaderField: "Authorization")?.contains("SignedHeaders=host;range;x-amz-content-sha256;x-amz-date") == true)

        var list = URLRequest(url: URL(string: "https://examplebucket.s3.amazonaws.com/?max-keys=2&prefix=J")!)
        list.httpMethod = "GET"
        SigV4.sign(&list, body: Data(), region: "us-east-1", service: "s3", accessKey: Self.akid, secret: Self.secret, date: Self.date)
        #expect(Self.signature(list) == "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7")
    }

    @Test("S3/R2: Mac ↔ iPhone über Bucket mit Präfix, Paging per Continuation-Token, nur Chiffrat im Bucket, Verdichtung löscht")
    func s3EndToEnd() async throws {
        let root = tempDir("s3"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random(), bucket = FakeS3(bucket: "tell-backup", pageSize: 2)
        let config = S3Config(endpoint: URL(string: "https://abc123.r2.cloudflarestorage.com")!, bucket: "tell-backup", region: "auto",
                              accessKeyID: "R2KEY", secretAccessKey: "R2SECRET", prefix: "tell-sync")
        let s3 = BYOStorageTransport(.s3(config), client: bucket)
        let mac = TellSyncStore(dir: root.appendingPathComponent("mac"), device: "mac-geraet")
        let phone = TellSyncStore(dir: root.appendingPathComponent("phone"), device: "phone-geraet")
        mac.compactionThreshold = 4; phone.compactionThreshold = 4
        try mac.enable(key: key); try phone.enable(key: key)
        var macLocal = sample(), phoneLocal = SyncSnapshot()
        for i in 0..<6 {
            macLocal.snippets = [SyncSnippet(id: "s1", trigger: "Kalender-Link", text: "Version \(i)", updated: Double(i))]
            _ = try await mac.sync(local: macLocal, remotes: [("s3", s3)]) { macLocal = $0 }
            _ = try await phone.sync(local: phoneLocal, remotes: [("s3", s3)]) { phoneLocal = $0 }
        }
        _ = try await mac.sync(local: macLocal, remotes: [("s3", s3)]) { macLocal = $0 }
        #expect(phoneLocal.snippets.first?.text == "Version 5" && phoneLocal.notes.map(\.id) == ["m/n1"])
        #expect(bucket.keys.allSatisfy { $0.hasPrefix("tell-sync/") && SyncBlobName.isValid(String($0.dropFirst(10))) })
        #expect(bucket.keys.count <= 6, "Verdichtung hat \(bucket.keys.count) Objekte übrig gelassen")
        #expect(bucket.requests.contains { $0.httpMethod == "DELETE" })
        #expect(bucket.requests.contains { $0.url?.query?.contains("continuation-token") == true })
        for k in bucket.keys {
            let d = try await s3.download(String(k.dropFirst(10)))
            for s in secrets { #expect(d.range(of: Data(s.utf8)) == nil) }
        }
        #expect(bucket.requests.allSatisfy { $0.url?.path.hasPrefix("/tell-backup") == true && $0.url?.host == "abc123.r2.cloudflarestorage.com" })
    }

    @Test("WebDAV: legt den Ordner bei Bedarf an, PROPFIND listet nur gültige Namen, Basic-Auth, Mac ↔ iPhone")
    func webdavEndToEnd() async throws {
        let root = tempDir("dav"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let dav = FakeDAV(folderPath: "/remote.php/dav/files/luca/Tell%20Sync/", user: "luca", password: "app-passwort")
        let cfg = try WebDAVConfig(folder: URL(string: "https://cloud.example.org/remote.php/dav/files/luca/Tell%20Sync/")!,
                               username: "luca", password: "app-passwort")
        let t = BYOStorageTransport(.webdav(cfg), client: dav)
        #expect(try await t.list(after: nil).items.isEmpty)   // Ordner fehlt noch: leer statt Fehler
        let mac = TellSyncStore(dir: root.appendingPathComponent("mac"), device: "mac")
        let phone = TellSyncStore(dir: root.appendingPathComponent("phone"), device: "phone")
        try mac.enable(key: key); try phone.enable(key: key)
        let m = try await mac.sync(local: sample(), remotes: [("webdav", t)], apply: { _ in })
        #expect(m.copied[0].pushed == 1 && dav.folderExists)
        let p = try await phone.sync(local: SyncSnapshot(), remotes: [("webdav", t)], apply: { _ in })
        #expect(p.copied[0].pulled == 1 && p.round.snapshot.notes.map(\.id) == ["m/n1"])
        #expect(dav.requests.contains { $0.httpMethod == "MKCOL" } && dav.requests.contains { $0.httpMethod == "PROPFIND" })
        let wrong = BYOStorageTransport(.webdav(try WebDAVConfig(folder: cfg.folder, username: "luca", password: "falsch")), client: dav)
        await #expect(throws: SyncTransportError.unauthorized) { _ = try await wrong.list(after: nil) }
        try await t.delete(names: dav.names)
        #expect(dav.names.isEmpty)
    }

    @Test("Lokaler/gemounteter Ordner als BYO-Backend: gleiche Blobs, gleiche Härtung")
    func folderBackend() async throws {
        let root = tempDir("byofolder"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let t = BYOStorageTransport(.folder(root.appendingPathComponent("NAS/Tell")))
        let mac = TellSyncStore(dir: root.appendingPathComponent("mac"), device: "mac")
        let phone = TellSyncStore(dir: root.appendingPathComponent("phone"), device: "phone")
        try mac.enable(key: key); try phone.enable(key: key)
        _ = try await mac.sync(local: sample(), remotes: [("folder", t)], apply: { _ in })
        let p = try await phone.sync(local: SyncSnapshot(), remotes: [("folder", t)], apply: { _ in })
        #expect(p.round.snapshot.glossary.terms == ["GraphQL", "Nordstern"])
        await #expect(throws: SyncTransportError.invalidName) { _ = try await t.download("../replica.tsr") }
    }
}

@Suite("TellSync: Bonjour-LAN auf dem SyncTransport-Vertrag", .serialized)
struct BonjourContractTests {
    static func loopback(_ port: UInt16) -> NWEndpoint { .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!) }

    @Test("Peer als SyncTransport: list/download/upload; DEL löscht nur, was ein vollständiger Snapshot im Peer-Spiegel abdeckt")
    func peerTransportDelete() async throws {
        let root = tempDir("peerdel"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let mirror = FolderTransport(dir: root.appendingPathComponent("phone"))
        let server = BonjourSyncServer(key: key, mirror: mirror, advertise: false)
        let port = try await server.start()
        defer { server.stop() }
        var r = SyncReplica(device: "mac")
        func payload(_ i: Int) -> Data {
            let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
            return try! e.encode(SyncSnippet(id: "s\(i)", trigger: "t", text: "x", updated: 1))
        }
        for i in 0..<3 { try r.put(.snippet, "s\(i)", payload(i)); _ = try SyncEngine.send(&r, via: mirror, key: key) }
        let old = try mirror.list()
        let peer = try await BonjourPeerTransport.connect(Self.loopback(port), key: key)
        #expect(Set(try await peer.list(after: nil).items.map(\.name)) == Set(old))
        // ohne Snapshot: DEL wird verweigert (nichts weg)
        try await peer.delete(names: old)
        #expect(try mirror.list().count == 3 && server.stats.deleted == 0)
        // Snapshot hochladen, dann DEL: nur abgedeckte Namen fallen weg, der Snapshot bleibt
        let local = FolderTransport(dir: root.appendingPathComponent("mac"))
        for n in old { try local.upload(n, try await peer.download(n)) }
        _ = try SyncEngine.receive(&r, via: local, key: key)
        _ = try SyncEngine.compact(&r, via: local, key: key, threshold: 1)
        let snap = try #require(try local.list().first)
        try await peer.upload(snap, try local.download(snap))
        try await peer.delete(names: old + [snap])
        #expect(try mirror.list() == [snap] && server.stats.deleted == 3)
        await peer.close()
    }
}
