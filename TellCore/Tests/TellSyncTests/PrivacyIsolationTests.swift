import Foundation
import Testing
@testable import TellCore
@testable import TellSync

// Privacy-Invariante (D-017, hart): POINT/Kunde verlassen das Gerät auf keinem Transport und liegen physisch getrennt in
// tell-protected.db, die TellSync nie öffnet. Diese Suite prüft das an echten Datenbanken über alle drei Transportarten
// (Relay, BYO S3/WebDAV/Ordner, Bonjour-Peer) und am Quelltext selbst.

private func tempDir(_ tag: String) -> URL {
    URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tellsync-\(tag)-\(UUID().uuidString)", isDirectory: true)
}

private let relayURL = URL(string: "https://relay.test")!
private let probeMarker = "Lokal-Vertraulich-Marker-7731"

/// Alle Bytes, die ein Transport je gesehen hat, entschlüsselt: kein geschützter Inhalt darf darin vorkommen.
private func assertClean(_ transport: any SyncTransport, key: SyncKey, _ where_: String) async throws {
    let names = try await transport.listAll(after: nil).items.map(\.name)
    #expect(!names.isEmpty, "\(where_): nichts übertragen")
    for n in names {
        let raw = try await transport.download(n)
        #expect(raw.range(of: Data(probeMarker.utf8)) == nil, "\(where_): Klartext im Blob")
        let bundle = try SyncEnvelope.open(raw, key: key)
        for r in bundle.records {
            #expect(r.payload.map { $0.range(of: Data(probeMarker.utf8)) == nil } ?? true, "\(where_): geschützter Inhalt in \(r.key.id)")
            #expect(r.base.map { !$0.text.contains(probeMarker) } ?? true, "\(where_): geschützter Inhalt in Basis von \(r.key.id)")
            #expect(!r.key.id.contains("geheim"), "\(where_): geschützte ID \(r.key.id)")
            #expect(r.profile != .point && r.profile != .kunde, "\(where_): Profil \(String(describing: r.profile))")
        }
    }
}

@Suite("TellSync: Privacy-Invariante – POINT/Kunde verlassen das Gerät auf keinem Transport", .serialized)
struct PrivacyIsolationTests {
    @Test("tell.db ↔ Relay, S3, WebDAV, Ordner: Mac und iPhone konvergieren; tell-protected.db bleibt unberührt und unübertragen")
    func databasesOverAllTransports() async throws {
        let root = tempDir("iso"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let macDir = root.appendingPathComponent("mac-data"), phoneDir = root.appendingPathComponent("phone-data")

        // Mac: geschützte Inhalte in der getrennten Datei, außerhalb des Sync-Kontexts geschrieben
        let protectedDB = try TellDatabase.open(.protected, in: macDir)
        try protectedDB.upsert(.init(id: "geheim-1", kind: "document", created: 1, updated: 1, profile: "point", title: "POINT", body: probeMarker))
        try protectedDB.upsert(.init(id: "geheim-2", kind: "meeting", created: 1, updated: 1, profile: "kunde", body: probeMarker))
        let protectedBytes = try Data(contentsOf: protectedDB.url)

        let mac = try SyncDatabaseBridge.openStandard(in: macDir)
        try mac.upsert(.init(id: "plan", kind: "document", created: 1, updated: 1, profile: "privat", title: "Plan", body: "Absatz 1\n\nAbsatz 2"))
        try mac.upsertGlossaryTerm("Nordstern", updated: 1)
        try mac.upsertSnippet(id: "s1", trigger: "sig", text: "Liebe Grüße", updated: 1)

        let relayServer = FakeRelay(), s3 = FakeS3(bucket: "tell-backup")
        let dav = FakeDAV(folderPath: "/dav/Tell/", user: "luca", password: "app-passwort")
        let s3Config = S3Config(endpoint: URL(string: "https://abc123.r2.cloudflarestorage.com")!, bucket: "tell-backup", region: "auto",
                                accessKeyID: "R2KEY", secretAccessKey: "R2SECRET")
        let davConfig = try WebDAVConfig(folder: URL(string: "https://cloud.example.org/dav/Tell/")!, username: "luca", password: "app-passwort")
        func transports(_ k: SyncKey) -> [(id: String, transport: any SyncTransport)] {
            [("relay", TellRelayTransport(baseURL: relayURL, key: k, client: relayServer)),
             ("s3", BYOStorageTransport(.s3(s3Config), client: s3)),
             ("dav", BYOStorageTransport(.webdav(davConfig), client: dav)),
             ("ordner", BYOStorageTransport(.folder(root.appendingPathComponent("byo"))))]
        }
        let macStore = TellSyncStore(dir: root.appendingPathComponent("mac-sync"), device: "mac")
        try macStore.enable(key: key)
        try await SyncDatabaseBridge.sync(db: mac, store: macStore, remotes: transports(key))
        #expect(try mac.pendingChanges().isEmpty)

        // iPhone mit denselben 12 Wörtern, über jeden Transport einzeln
        let phoneKey = try SyncKey(phrase: key.phrase)
        for remote in transports(phoneKey) {
            let dir = phoneDir.appendingPathComponent(remote.id)
            let phone = try SyncDatabaseBridge.openStandard(in: dir)
            let store = TellSyncStore(dir: root.appendingPathComponent("phone-sync-\(remote.id)"), device: "phone")
            try store.enable(key: phoneKey)
            try await SyncDatabaseBridge.sync(db: phone, store: store, remotes: [remote])
            #expect(try phone.item("plan")?.body == "Absatz 1\n\nAbsatz 2", "\(remote.id)")
            #expect(try phone.glossary().terms == ["Nordstern"] && phone.snippets().map(\.text) == ["Liebe Grüße"], "\(remote.id)")
            #expect(try phone.item("geheim-1") == nil && phone.search("Vertraulich").isEmpty, "\(remote.id)")
            #expect(try phone.pendingChanges().isEmpty, "\(remote.id): eingespielter Stand darf kein Echo erzeugen")
            // auf dem iPhone entsteht keine geschützte Datei durch Sync
            #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(TellDatabase.protectedFileName).path))
            try await assertClean(remote.transport, key: key, remote.id)
        }

        // gleichzeitige Bearbeitung über den Relay: Absatz-Merge, kein Textverlust
        let phone = try SyncDatabaseBridge.openStandard(in: phoneDir.appendingPathComponent("relay"))
        let phoneStore = TellSyncStore(dir: root.appendingPathComponent("phone-sync-relay"), device: "phone")
        try mac.upsert(.init(id: "plan", kind: "document", created: 1, updated: 2, profile: "privat", title: "Plan", body: "Absatz 1 (Mac)\n\nAbsatz 2"))
        try phone.upsert(.init(id: "plan", kind: "document", created: 1, updated: 2, profile: "privat", title: "Plan", body: "Absatz 1\n\nAbsatz 2 (iPhone)"))
        try await SyncDatabaseBridge.sync(db: mac, store: macStore, remotes: [transports(key)[0]])
        try await SyncDatabaseBridge.sync(db: phone, store: phoneStore, remotes: [transports(phoneKey)[0]])
        try await SyncDatabaseBridge.sync(db: mac, store: macStore, remotes: [transports(key)[0]])
        #expect(try mac.item("plan")?.body == "Absatz 1 (Mac)\n\nAbsatz 2 (iPhone)")
        #expect(try phone.item("plan")?.body == mac.item("plan")?.body)

        // die geschützte Datei wurde vom Sync weder gelesen noch verändert, und sie liegt nirgends im Sync-Bereich
        #expect(try Data(contentsOf: protectedDB.url) == protectedBytes)
        #expect(try protectedDB.search("Vertraulich").count == 2)
        let syncFiles = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }
            .filter { !$0.resolvingSymlinksInPath().path.hasPrefix(macDir.resolvingSymlinksInPath().path) }
        for f in syncFiles where (try? f.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            #expect(f.lastPathComponent != TellDatabase.protectedFileName)
            #expect((try Data(contentsOf: f)).range(of: Data(probeMarker.utf8)) == nil, "Klartext in \(f.path)")
        }
        for s in [s3.objects.values.map { $0 }, dav.files.values.map { $0 }].joined() {
            #expect(s.range(of: Data(probeMarker.utf8)) == nil)
        }
    }

    @Test("Bonjour-LAN: Peer bekommt nur Standard-Inhalte; lokale Profile bleiben auf dem Gerät")
    func bonjourPeer() async throws {
        let root = tempDir("iso-lan"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let macDB = try SyncDatabaseBridge.openStandard(in: root.appendingPathComponent("mac-data"))
        try macDB.upsert(.init(id: "plan", kind: "document", created: 1, updated: 1, title: "Plan", body: "frei"))
        let macStore = TellSyncStore(dir: root.appendingPathComponent("mac-sync"), device: "mac")
        try macStore.enable(key: key)
        // auch wenn ein Aufrufer geschützte Inhalte direkt ins Replikat drücken will: sie werden nicht staged
        var snap = try SyncDatabaseBridge.snapshot(of: macDB)
        snap.documents.append(SyncTextDocument(id: "geheim-3", title: "POINT", text: probeMarker, profile: .point))
        snap.documents.append(SyncTextDocument(id: "geheim-4", title: "Kunde", text: probeMarker, profile: .kunde))
        _ = try await macStore.sync(local: snap, remotes: [], includesDocuments: true, apply: { _ in })

        let server = BonjourSyncServer(key: key, mirror: macStore.blobs, advertise: false)
        let port = try await server.start()
        defer { server.stop() }
        let peer = try await BonjourPeerTransport.connect(BonjourContractTests.loopback(port), key: try SyncKey(phrase: key.phrase))
        try await assertClean(peer, key: key, "bonjour")
        let phoneStore = TellSyncStore(dir: root.appendingPathComponent("phone-sync"), device: "phone")
        try phoneStore.enable(key: key)
        let r = try await phoneStore.sync(local: SyncSnapshot(), remotes: [("lan", peer)], includesDocuments: true, apply: { _ in })
        #expect(r.round.snapshot.documents.map(\.id) == ["plan"])
        await peer.close()
    }

    @Test("Die Brücke nimmt keine geschützte Datenbank an; im Sync-Kontext ist tell-protected.db nicht zu öffnen")
    func bridgeRefusesProtected() async throws {
        let root = tempDir("iso-refuse"); defer { try? FileManager.default.removeItem(at: root) }
        let prot = try TellDatabase.open(.protected, in: root)
        #expect(throws: SyncDatabaseBridge.Failure.protectedDatabase) { try SyncDatabaseBridge.snapshot(of: prot) }
        #expect(throws: SyncDatabaseBridge.Failure.protectedDatabase) { try SyncDatabaseBridge.apply(SyncSnapshot(), to: prot) }
        let store = TellSyncStore(dir: root.appendingPathComponent("sync"), device: "mac")
        try store.enable(key: SyncKey.random())
        await #expect(throws: SyncDatabaseBridge.Failure.protectedDatabase) {
            try await SyncDatabaseBridge.sync(db: prot, store: store, remotes: [])
        }
        try TellDatabase.$syncEngineContext.withValue(true) {
            #expect(throws: TellDatabase.Failure.protectedFromSync) { try TellDatabase.open(.protected, in: root) }
        }
    }

    @Test("Quelltext: TellSync kennt weder iCloud/CloudKit noch die geschützte Datenbank")
    func sourceScan() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/TellSync")
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        #expect(files.count >= 8)
        let forbidden = ["icloud", "ubiquit", "cloudkit", "ckdatabase", "ckcontainer", "mobile documents", "com~apple~",
                         "protectedfilename", "tell-protected", "open(.protected", "kind: .protected", "kind.protected",
                         "== .protected", "case .protected", "syncenginecontext.withvalue(false", "sqlite3_open"]
        for f in files {
            let code = try String(contentsOf: f, encoding: .utf8).components(separatedBy: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n").lowercased()
            for word in forbidden {
                #expect(!code.contains(word), "\(f.lastPathComponent) enthält \(word)")
            }
        }
    }
}
