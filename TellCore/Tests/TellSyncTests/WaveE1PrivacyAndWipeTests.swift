import CryptoKit
import Foundation
import Testing
@testable import TellCore
@testable import TellSync

private func waveE1TempDir(_ tag: String) -> URL {
    URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tellsync-e1-\(tag)-\(UUID().uuidString)", isDirectory: true)
}

private let waveE1RelayURL = URL(string: "https://relay.wave-e1.test")!

/// Transport-Stub, der das Löschen verweigert (Fehler werfen oder still ignorieren) für Wipe- & Retry-Tests.
private actor FaultyDeleteTransport: SyncTransport {
    enum Mode: Sendable {
        case throwOnDelete
        case silentIgnoreDelete
        case failOnceThenSucceed
    }

    nonisolated let durableCursor: Bool
    private var mode: Mode
    private var blobs: [String: Data] = [:]
    private var seq = 0
    private var order: [(seq: Int, name: String)] = []
    private var failedOnce = false
    private(set) var deleteCalls = 0

    init(durableCursor: Bool = false, mode: Mode) {
        self.durableCursor = durableCursor
        self.mode = mode
    }

    func storedNames() -> [String] { blobs.keys.sorted() }

    func list(after cursor: String?) async throws -> (items: [BlobMeta], nextCursor: String?) {
        let after = cursor.flatMap(Int.init) ?? 0
        let items = order.filter { $0.seq > after && blobs[$0.name] != nil }
            .map { BlobMeta(name: $0.name, size: blobs[$0.name]?.count, cursor: durableCursor ? String($0.seq) : nil) }
        return (items, nil)
    }

    func download(_ name: String) async throws -> Data {
        guard let d = blobs[name] else { throw SyncTransportError.notFound }
        return d
    }

    func upload(_ name: String, _ data: Data) async throws {
        if blobs[name] == nil {
            seq += 1
            order.append((seq, name))
        }
        blobs[name] = data
    }

    func delete(names: [String]) async throws {
        deleteCalls += 1
        switch mode {
        case .throwOnDelete:
            throw SyncTransportError.http(500)
        case .silentIgnoreDelete:
            return
        case .failOnceThenSucceed:
            if !failedOnce {
                failedOnce = true
                throw URLError(.networkConnectionLost)
            }
            for n in names { blobs.removeValue(forKey: n) }
        }
    }
}

@Suite("Wave E1 · TellSync Privacy-Leak, Wipe-Fehler & Crypto-Cache")
struct WaveE1PrivacyAndWipeTests {
    @Test("Privacy-Leak Ordner: auf POINT hochgestuftes Meeting löscht alten Remote-Blob und lädt ihn nicht erneut")
    func privacyUpgradeDeletesRemoteBlobOnFolder() async throws {
        let root = waveE1TempDir("priv-folder"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let folder = FolderSyncTransport(dir: root.appendingPathComponent("cloud"))
        let mac = TellSyncStore(dir: root.appendingPathComponent("mac"), device: "mac")
        let phone = TellSyncStore(dir: root.appendingPathComponent("phone"), device: "phone")
        try mac.enable(key: key); try phone.enable(key: key)

        let confidential = "Vertraulich-E1-Folder-9921"
        let openMeeting = SyncMeeting(id: "m1", title: "Kundengespräch", started: 1, profile: .privat,
                                      segments: [.init(index: 0, start: 0, end: 1, text: confidential)])
        let openNote = SyncMeetingNote(id: "m1/n1", meetingID: "m1", title: "Kundengespräch", text: confidential, profile: .privat)
        let safeSnippet = SyncSnippet(id: "s1", trigger: "sig", text: "Viele Grüße", updated: 1)
        let initial = SyncSnapshot(snippets: [safeSnippet], notes: [openNote], meetings: [openMeeting])

        // 1. Erst als privat synchronisiert -> Remote trägt nun den Blob mit `confidential`
        _ = try await mac.sync(local: initial, remotes: [("folder", folder)], apply: { _ in })
        _ = try await phone.sync(local: SyncSnapshot(), remotes: [("folder", folder)], apply: { _ in })
        let blobsBefore = try folder.list()
        #expect(!blobsBefore.isEmpty)

        // 2. Mac stuft Meeting auf POINT hoch (offline staged, danach online sync)
        let pointMeeting = SyncMeeting(id: "m1", title: "Kundengespräch", started: 1, profile: .point,
                                       segments: [.init(index: 0, start: 0, end: 1, text: confidential)])
        let pointNote = SyncMeetingNote(id: "m1/n1", meetingID: "m1", title: "Kundengespräch", text: confidential, profile: .point)
        let upgraded = SyncSnapshot(snippets: [safeSnippet], notes: [pointNote], meetings: [pointMeeting])
        let res = try await mac.sync(local: upgraded, remotes: [("folder", folder)], apply: { _ in })
        #expect(res.copied[0].deleted >= 1)

        // 3. Kein einziger Remote-Blob darf den alten offenen Inhalt mehr tragen; das sichere Snippet bleibt erhalten
        let remaining = try folder.list()
        for name in remaining {
            let bundle = try SyncEnvelope.open(try folder.download(name), key: key)
            for rec in bundle.records {
                if let p = rec.payload {
                    #expect(p.range(of: Data(confidential.utf8)) == nil, "Alter gesperrter Inhalt noch auf Remote in \(name)")
                }
            }
        }
        // 4. Zweiter Sync lädt nichts erneut herunter und behält das sichere Snippet
        let again = try await mac.sync(local: upgraded, remotes: [("folder", folder)], apply: { _ in })
        #expect(again.copied[0].pulled == 0 && again.copied[0].deleted == 0)
        #expect(again.round.snapshot.snippets.map(\.id) == ["s1"])
        #expect(again.round.snapshot.meetings.isEmpty && again.round.snapshot.notes.isEmpty)
    }

    @Test("Privacy-Leak Relay (durableCursor): älterer Blob hinter dem Cursor wird beim nächsten Online-Sync remote gelöscht")
    func privacyUpgradeDeletesBehindCursorOnRelay() async throws {
        let root = waveE1TempDir("priv-relay"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random(), server = FakeRelay()
        let relay = TellRelayTransport(baseURL: waveE1RelayURL, key: key, client: server)
        let mac = TellSyncStore(dir: root.appendingPathComponent("mac"), device: "mac")
        try mac.enable(key: key)

        let confidential = "Vertraulich-E1-Relay-8842"
        let doc = SyncTextDocument(id: "d1", title: "Vertrag", text: confidential, profile: .privat)
        let safe = SyncSnippet(id: "s1", trigger: "ok", text: "Alles klar", updated: 1)
        _ = try await mac.sync(local: SyncSnapshot(snippets: [safe], documents: [doc]),
                               remotes: [("relay", relay)], includesDocuments: true, apply: { _ in })
        let vaultBefore = try #require(server.vault(key.vaultID))
        let oldNames = Set(vaultBefore.blobs.map(\.name))
        #expect(oldNames.count == 1)

        // Offline auf `kunde` hochstufen: lokaler Spiegel wird bereinigt und Remote-Blob-Name vorgemerkt
        let kundeDoc = SyncTextDocument(id: "d1", title: "Vertrag", text: confidential, profile: .kunde)
        _ = try mac.stage(local: SyncSnapshot(snippets: [safe], documents: [kundeDoc]), includesDocuments: true)
        #expect(!mac.loadReplica(key: key).replica.blockedBlobs.isDisjoint(with: oldNames))

        // Nächster Online-Sync gegen Relay (Cursor steht bereits HINTER oldNames!) löscht den alten Blob gezielt
        let synced = try await mac.sync(local: SyncSnapshot(snippets: [safe], documents: [kundeDoc]),
                                        remotes: [("relay", relay)], includesDocuments: true, apply: { _ in })
        #expect(synced.copied[0].deleted >= 1)
        let vaultAfter = try #require(server.vault(key.vaultID))
        #expect(Set(vaultAfter.blobs.map(\.name)).isDisjoint(with: oldNames))
        for b in vaultAfter.blobs {
            let bundle = try SyncEnvelope.open(b.data, key: key)
            for rec in bundle.records {
                #expect(rec.payload?.range(of: Data(confidential.utf8)) == nil)
            }
        }
    }

    @Test("Gemischter Peer-Blob mit gesperrtem Meeting und sicherem Snippet: Remote-Blob wird gelöscht, sicheres Snippet bleibt")
    func peerMixedBlobSanitizedAndDeletedRemotely() async throws {
        let root = waveE1TempDir("priv-mixed"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let folder = FolderSyncTransport(dir: root.appendingPathComponent("cloud"))
        let mac = TellSyncStore(dir: root.appendingPathComponent("mac"), device: "mac")
        let phone = TellSyncStore(dir: root.appendingPathComponent("phone"), device: "phone")
        try mac.enable(key: key); try phone.enable(key: key)

        let confidential = "Geheim-Mixed-7712"
        let peerSnap = SyncSnapshot(
            snippets: [SyncSnippet(id: "s-peer", trigger: "hi", text: "Hallo", updated: 2)],
            meetings: [SyncMeeting(id: "m1", title: "Call", started: 1, profile: .privat,
                                   segments: [.init(index: 0, start: 0, end: 1, text: confidential)])]
        )
        _ = try await phone.sync(local: peerSnap, remotes: [("folder", folder)], apply: { _ in })
        let peerBlobs = Set(try folder.list())
        #expect(peerBlobs.count == 1)

        // Mac hat `m1` lokal auf POINT gesperrt, kennt den Peer-Blob noch nicht
        let macLocal = SyncSnapshot(meetings: [SyncMeeting(id: "m1", title: "Call", started: 1, profile: .point)])
        let r = try await mac.sync(local: macLocal, remotes: [("folder", folder)], apply: { _ in })
        #expect(r.copied[0].deleted == 1)
        #expect(r.round.snapshot.meetings.isEmpty)
        #expect(r.round.snapshot.snippets.map(\.id) == ["s-peer"])
        // Der alte Peer-Blob mit `confidential` ist vom Remote verschwunden
        #expect(Set(try folder.list()).isDisjoint(with: peerBlobs))
        for name in try folder.list() {
            let bundle = try SyncEnvelope.open(try folder.download(name), key: key)
            for rec in bundle.records {
                #expect(rec.payload?.range(of: Data(confidential.utf8)) == nil)
            }
        }
    }

    @Test("Fehlgeschlagenes Remote-Delete merkt blockierten Remote-Blob persistent und löscht beim nächsten Durchgang")
    func failedPrivacyDeleteRetriesNextSync() async throws {
        let root = waveE1TempDir("priv-retry"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let remote = FaultyDeleteTransport(durableCursor: true, mode: .failOnceThenSucceed)
        let mac = TellSyncStore(dir: root.appendingPathComponent("mac"), device: "mac")
        let phone = TellSyncStore(dir: root.appendingPathComponent("phone"), device: "phone")
        try mac.enable(key: key); try phone.enable(key: key)

        let openMeeting = SyncMeeting(id: "m1", title: "Call", started: 1, profile: .privat,
                                      segments: [.init(index: 0, start: 0, end: 1, text: "Geheim-Retry")])
        _ = try await phone.sync(local: SyncSnapshot(meetings: [openMeeting]), remotes: [("r", remote)], apply: { _ in })
        let oldNames = Set(await remote.storedNames())
        #expect(oldNames.count == 1)

        let pointSnap = SyncSnapshot(meetings: [SyncMeeting(id: "m1", title: "Call", started: 1, profile: .point)])
        await #expect(throws: URLError.self) {
            _ = try await mac.sync(local: pointSnap, remotes: [("r", remote)], apply: { _ in })
        }
        // Beim zweiten Durchgang klappt das Löschen und entfernt den alten Remote-Blob endgültig
        let second = try await mac.sync(local: pointSnap, remotes: [("r", remote)], apply: { _ in })
        #expect(second.copied[0].deleted >= 1)
        #expect(Set(await remote.storedNames()).isDisjoint(with: oldNames))
    }

    @Test("FolderSyncTransport.delete: ENOENT ist ok, echte unlinkat-Fehler werfen POSIXError")
    func folderDeletePropagatesErrorsButIgnoresENOENT() throws {
        let root = waveE1TempDir("folder-del"); defer { try? FileManager.default.removeItem(at: root) }
        let transport = FolderSyncTransport(dir: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // Fehlende Datei (ENOENT) darf nicht werfen
        try transport.delete(names: [SyncEngine.randomName()])

        // Ein Unterverzeichnis mit gültigem Blob-Namen lässt `unlinkat(..., 0)` immer mit EPERM/EISDIR scheitern
        let dirBlobName = SyncEngine.randomName()
        let sub = root.appendingPathComponent(dirBlobName, isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        #expect(throws: POSIXError.self) {
            try transport.delete(names: [dirBlobName])
        }
        try FileManager.default.removeItem(at: sub)

        // Schreibgeschütztes Verzeichnis (0o500): ohne Root-Rechte wirft unlinkat EACCES/EPERM
        if geteuid() != 0 {
            let name = SyncEngine.randomName()
            let key = SyncKey.random()
            try transport.upload(name, try SyncEnvelope.seal(ChangeBundle(id: "b", device: "d", records: []), key: key))
            #expect(chmod(root.path, 0o500) == 0)
            defer { _ = chmod(root.path, 0o700) }
            #expect(throws: POSIXError.self) {
                try transport.delete(names: [name])
            }
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path))
        }
    }

    @Test("SyncReplicator.wipe: Löschfehler und stille unvollständige Löschungen werfen statt Erfolg vorzutäuschen")
    func wipePropagatesDeleteFailures() async throws {
        let key = SyncKey.random()
        let blob = try SyncEnvelope.seal(ChangeBundle(id: "b", device: "d", records: []), key: key)
        let n1 = SyncEngine.randomName(), n2 = SyncEngine.randomName()

        let throwing = FaultyDeleteTransport(mode: .throwOnDelete)
        try await throwing.upload(n1, blob)
        await #expect(throws: SyncTransportError.http(500)) {
            _ = try await SyncReplicator.wipe(throwing)
        }

        let silent = FaultyDeleteTransport(mode: .silentIgnoreDelete)
        try await silent.upload(n1, blob)
        try await silent.upload(n2, blob)
        await #expect(throws: SyncReplicator.WipeError.incomplete(deleted: 0, remaining: [n1, n2].sorted())) {
            _ = try await SyncReplicator.wipe(silent)
        }

        // Auch über FolderSyncTransport schlägt wipe fehl, wenn ein Eintrag nicht löschbar ist
        let root = waveE1TempDir("wipe-folder"); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let stuck = SyncEngine.randomName()
        try FileManager.default.createDirectory(at: root.appendingPathComponent(stuck), withIntermediateDirectories: true)
        await #expect(throws: POSIXError.self) {
            _ = try await SyncReplicator.wipe(FolderSyncTransport(dir: root))
        }
    }

    @Test("SyncKey: gecachte abgeleitete Schlüssel sind bit-identisch zu direktem HKDF-SHA256 und sealPreencoded ist äquivalent")
    func syncKeyCacheAndPreencodedSealParity() throws {
        let root = Data((0..<SyncKey.rootBytes).map { UInt8($0 * 13 + 7) })
        let key = try SyncKey(rootData: root)
        let copy = try SyncKey(phrase: key.phrase)
        #expect(key == copy)

        let ikm = SymmetricKey(data: root)
        func expected(_ label: SyncKey.Label) -> Data {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: SyncKey.hkdfSalt,
                                   info: Data(label.rawValue.utf8), outputByteCount: label.length)
                .withUnsafeBytes { Data($0) }
        }
        for label in SyncKey.Label.allCases {
            #expect(key.derived(label) == expected(label), "\(label.rawValue)")
            #expect(copy.derived(label) == expected(label), "copy \(label.rawValue)")
        }
        #expect(key.vaultID == expected(.vaultID).hex)
        #expect(key.relayToken == expected(.relayToken).hex)
        #expect(key.relayTokenSHA256 == Data(SHA256.hash(data: Data(expected(.relayToken).hex.utf8))).hex)
        #expect(key.bundleKey == SymmetricKey(data: expected(.bundleKey)))
        #expect(key.peerAuthKey == SymmetricKey(data: expected(.peerAuth)))
        #expect(key.replicaKey == SymmetricKey(data: expected(.replica)))

        // sealPreencoded + splitEncoded liefern exakt dasselbe ChangeBundle wie SyncEnvelope.seal
        var r = SyncReplica(device: "mac-\"quote\"\\1")
        try r.put(.glossaryTerm, "nordstern", Data("Nordstern".utf8))
        try r.put(.snippet, "s1", try JSONEncoder().encode(SyncSnippet(id: "s1", trigger: "hi", text: "Hallo", updated: 1)))
        let records = r.records.values.sorted { $0.key < $1.key }
        let (chunks, oversized) = try SyncEngine.splitEncoded(records)
        #expect(oversized.isEmpty && chunks.count == 1)
        let snap = ChangeBundle.Snapshot(covers: [SyncEngine.randomName()], parts: [SyncEngine.randomName()])
        let expectedBundle = ChangeBundle(id: "b-1", device: r.device, records: chunks[0].records, snapshot: snap)
        let preSealed = try SyncEnvelope.sealPreencoded(id: expectedBundle.id, device: expectedBundle.device,
                                                        encodedRecords: chunks[0].encoded, snapshot: snap, key: key)
        #expect(try SyncEnvelope.open(preSealed, key: key) == expectedBundle)
        let directPlain = try SyncEnvelope.openPayload(try SyncEnvelope.seal(expectedBundle, key: key), key: key)
        let prePlain = try SyncEnvelope.openPayload(preSealed, key: key)
        #expect(prePlain == directPlain)
    }
}
