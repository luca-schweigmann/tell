import Darwin
import Foundation
import Network
import Testing
import TellCore
@testable import TellSync

@discardableResult
private func roundTrip(_ store: TellSyncStore, _ local: SyncSnapshot, _ folder: FolderSyncTransport,
                       apply: (SyncSnapshot) throws -> Void = { _ in }) async throws -> (round: TellSyncStore.Round, copied: SyncReplicator.Copied) {
    let r = try await store.sync(local: local, remotes: [("folder", folder)], apply: apply)
    return (r.round, r.copied[0])
}

struct SyncRegressionTests {
    private func workspace() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func loopback(_ port: UInt16) throws -> NWEndpoint {
        .hostPort(host: "127.0.0.1", port: try #require(NWEndpoint.Port(rawValue: port)))
    }

    @Test("Bereits im Spiegel wartende Peer-Änderungen werden bei einer Ordnerrunde nicht wieder rückgängig gemacht")
    func stagesOnlyOnce() async throws {
        let root = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = FolderSyncTransport(dir: root.appendingPathComponent("cloud")), key = SyncKey.random()
        let mac = TellSyncStore(dir: root.appendingPathComponent("mac"), device: "mac")
        let phone = TellSyncStore(dir: root.appendingPathComponent("phone"), device: "phone")
        try mac.enable(key: key)
        try phone.enable(key: key)
        let original = SyncSnapshot(snippets: [.init(id: "old", trigger: "Alt", text: "Alt", updated: 1)])
        try await roundTrip(mac, original, folder)
        try await roundTrip(phone, .init(), folder)
        let peerNote = SyncMeetingNote(id: "n", meetingID: "m", title: "Privat", text: "Peer-Notiz", profile: .privat)
        let peerChange = SyncSnapshot(glossary: .init(terms: ["Peer"]), notes: [peerNote])
        try await roundTrip(phone, peerChange, folder)
        // Der Listener kann ein Bündel bereits vor der nächsten Runde in den Spiegel geschrieben haben.
        #expect(try await mac.replicate(with: folder, id: "folder").pulled == 1)
        let (round, _) = try await roundTrip(mac, original, folder)
        #expect(round.snapshot == peerChange)
        #expect(round.staged.changed == 0 && round.report.sent == 0 && round.report.changed == 3)
        // Tell Mac exportiert Glossar und Snippets. Eine empfangene Notiz fehlt daher im lokalen Export.
        let staged = try mac.stage(local: SyncSnapshot(glossary: round.snapshot.glossary), includesMeetings: false)
        let quiet = try mac.receive(after: staged, apply: { _ in })
        #expect(quiet.report == .init() && quiet.snapshot == peerChange)
        #expect(try await roundTrip(phone, peerChange, folder).round.snapshot == peerChange)
    }

    @Test("Peer-Deltas erhalten zwischenzeitliche lokale Änderungen und Löschungen pro Eintrag")
    func currentLocalEditsWin() {
        let baseline = LocalGlossaryData(terms: ["Weg", "Lokal entfernt"], aliases: ["x": "Alt", "y": "Alt"])
        let received = LocalGlossaryData(terms: ["Lokal entfernt", "Peer"], aliases: ["x": "Peer", "y": "Peer", "z": "Peer"])
        let current = LocalGlossaryData(terms: ["Weg", "Mein Wort"], aliases: ["x": "Lokal"])
        #expect(GlossarySync.applyingPeerChanges(from: baseline, to: received, onto: current)
                == LocalGlossaryData(terms: ["Mein Wort", "Peer"], aliases: ["x": "Lokal", "z": "Peer"]))

        let original = SyncSnippet(id: "s1", trigger: "Snippet", text: "Vorher", updated: 1)
        let second = SyncSnippet(id: "s2", trigger: "Anderes", text: "Vorher", updated: 1)
        let edit = SyncSnippet(id: "s1", trigger: "Snippet", text: "Lokal geändert", updated: 2)
        let local = SyncSnippet(id: "s3", trigger: "Neu", text: "Lokal hinzugefügt", updated: 3)
        let peer = SyncSnippet(id: "s4", trigger: "Vom Peer", text: "Peer", updated: 4)
        let applied = SyncExport.applyingPeerChanges(from: [original, second], to: [second, peer], onto: [edit, local], id: \.id)
        #expect(applied == [edit, local, peer])
    }

    @Test("Stop schließt alle verbundenen Peers; sie können keine weiteren Daten speichern")
    func stopClosesActiveConnections() async throws {
        let root = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random(), mirror = FolderTransport(dir: root)
        let server = BonjourSyncServer(key: key, mirror: mirror, advertise: false)
        let endpoint = try await loopback(server.start())
        defer { server.stop() }
        let first = try await PeerClientSession.open(endpoint, key: key, timeout: 5)
        let second = try await PeerClientSession.open(endpoint, key: key, timeout: 5)
        defer { first.c.cancel(); second.c.cancel() }
        #expect(server.stats.connections == 2)
        server.stop()
        let blob = try SyncEnvelope.seal(ChangeBundle(id: "peer", device: "peer", records: []), key: key)
        for peer in [first, second] {
            await #expect(throws: PeerWire.Failure.closed) { try await peer.put(SyncEngine.randomName(), blob) }
        }
        #expect(server.stats.stored == 0)
        #expect(try mirror.list().isEmpty)

        let stoppedBeforeStart = BonjourSyncServer(key: key, mirror: mirror, advertise: false)
        stoppedBeforeStart.stop()
        await #expect(throws: PeerWire.Failure.closed) { try await stoppedBeforeStart.start() }
    }

    @Test("Abgebrochener Ordner-Transfer kann keine Daten in den Spiegel schreiben")
    func cancelledTransport() async throws {
        let root = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let folder = FolderSyncTransport(dir: root.appendingPathComponent("cloud"))
        let mirror = FolderTransport(dir: root.appendingPathComponent("mirror"))
        try folder.upload(SyncEngine.randomName(), SyncEnvelope.seal(.init(id: "peer", device: "peer", records: []), key: key))
        let gate = SyncTransferGate()
        gate.cancel()
        var state = RemoteSyncState()
        await #expect(throws: CancellationError.self) {
            _ = try await SyncReplicator.replicate(mirror: mirror, remote: folder, state: &state, key: key, gate: gate)
        }
        #expect(!FileManager.default.fileExists(atPath: mirror.dir.path))
    }

    @Test("Ungültiges Profil verwirft das gesamte Bündel im Ordner, im Bonjour-Spiegel und im Replikat")
    func rejectsWholeBundle() async throws {
        let root = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let folder = FolderSyncTransport(dir: root.appendingPathComponent("cloud"))
        let receiver = TellSyncStore(dir: root.appendingPathComponent("receiver"), device: "local")
        try receiver.enable(key: key)
        let server = BonjourSyncServer(key: key, mirror: receiver.blobs, advertise: false)
        let endpoint = try await loopback(server.start())
        defer { server.stop() }
        let client = try await PeerClientSession.open(endpoint, key: key, timeout: 10)
        defer { client.c.cancel() }

        let privateNote = SyncMeetingNote(id: "n", meetingID: "m", title: "Test", text: "Notiz", profile: .privat)
        var point = privateNote, kunde = privateNote
        point.profile = .point
        kunde.profile = .kunde
        let encoder = JSONEncoder()
        let invalid: [(MeetingPrivacyProfile?, Data)] = [
            (nil, try encoder.encode(privateNote)),
            (.genai, try encoder.encode(privateNote)),
            (.privat, Data("kein JSON".utf8)),
            (.privat, Data("{\"id\":\"n\",\"meetingID\":\"m\",\"title\":\"Test\",\"text\":\"Notiz\"}".utf8)),
            (.privat, try encoder.encode(point)),
            (.privat, try encoder.encode(kunde)),
            (.point, try encoder.encode(point)),
            (.kunde, try encoder.encode(kunde)),
        ]
        let version = SyncVersion(counter: 1, device: "peer")
        let term = SyncRecord(key: .init(kind: .glossaryTerm, id: "test"), version: version,
                              payload: Data("Test".utf8), profile: nil, op: "peer:1")
        var replica = SyncReplica(device: "local")
        for (profile, payload) in invalid {
            let note = SyncRecord(key: .init(kind: .meetingNote, id: "n"), version: version,
                                  payload: payload, profile: profile, op: "peer:2")
            let bundle = ChangeBundle(id: UUID().uuidString, device: "peer", records: [term, note])
            let name = SyncEngine.randomName(), blob = try SyncEnvelope.seal(bundle, key: key)
            try folder.upload(name, blob)
            await #expect(throws: PeerWire.Failure.self) { try await client.put(name, blob) }
            #expect(replica.apply(bundle) == 0)
            #expect(replica.merge(bundle.records) == 0)
        }
        #expect(replica.clock == 0 && replica.appliedBundles.count == 0 && replica.records.isEmpty)

        let (round, copied) = try await roundTrip(receiver, .init(), folder)
        #expect(copied.rejected == invalid.count && copied.pulled == 0)
        #expect(round.snapshot == .init() && round.report.received == 0)
        #expect(try receiver.blobs.list().isEmpty)
        #expect(server.stats.refused == invalid.count && server.stats.stored == 0)

        // Auch beim aktiven Abrufen darf der Client solche Bündel nie in seinen Spiegel schreiben.
        let source = BonjourSyncServer(key: key, mirror: folder.folder, advertise: false)
        let sourceEndpoint = try await loopback(source.start())
        defer { source.stop() }
        let pulled = try await BonjourSyncTransport(key: key, mirror: receiver.blobs).exchange(with: sourceEndpoint)
        #expect(pulled.rejected == invalid.count && pulled.pulled == 0)
        #expect(try receiver.blobs.list().isEmpty)
    }

    @Test("8 MiB sind zulässig; größere Dateien, Symlinks und FIFOs werden abgewiesen")
    func boundedRegularFileRead() throws {
        let root = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = FolderSyncTransport(dir: root)
        let name = SyncEngine.randomName()
        let file = root.appendingPathComponent(name)
        try Data(count: SyncBlobName.maxBytes).write(to: file)
        #expect(try folder.download(name).count == SyncBlobName.maxBytes)
        try Data(count: SyncBlobName.maxBytes + 1).write(to: file)
        #expect(throws: FolderSyncTransport.Failure.tooLarge) { try folder.download(name) }

        let target = root.appendingPathComponent("outside-entry")
        try Data("klein".utf8).write(to: target)
        let link = SyncEngine.randomName()
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(link), withDestinationURL: target)
        #expect(throws: POSIXError(.ELOOP)) { try folder.download(link) }
        let fifo = SyncEngine.randomName()
        try #require(mkfifo(root.appendingPathComponent(fifo).path, 0o600) == 0)
        #expect(throws: FolderSyncTransport.Failure.notRegularFile) { try folder.download(fifo) }
    }

    @Test("Ungültige Blobs verlassen den Spiegel weder über den Ordner noch über Bonjour")
    func outboundRejectsInvalidBlobs() async throws {
        let root = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let mirror = FolderTransport(dir: root.appendingPathComponent("mirror"))
        let target = FolderSyncTransport(dir: root.appendingPathComponent("folder"))
        let secret = SyncMeetingNote(id: "n", meetingID: "m", title: "intern", text: "geschützt", profile: .point)
        let note = SyncRecord(key: .init(kind: .meetingNote, id: secret.id), version: .init(counter: 1, device: "local"),
                              payload: try JSONEncoder().encode(secret), profile: .privat, op: "local:1")
        let protectedBlob = try SyncEnvelope.seal(ChangeBundle(id: "privat", device: "local", records: [note]), key: key)
        let validBundle = ChangeBundle(id: "gültig", device: "local", records: [])
        let invalidNames = [SyncEngine.randomName(), SyncEngine.randomName(), SyncEngine.randomName()]
        let validName = SyncEngine.randomName()
        let foreignBlob = try SyncEnvelope.seal(validBundle, key: .random())
        for (name, data) in zip(invalidNames, [protectedBlob, foreignBlob, Data("kaputt".utf8)]) {
            try mirror.upload(name, data)
        }
        try mirror.upload(validName, SyncEnvelope.seal(validBundle, key: key))

        var state = RemoteSyncState()
        let copied = try await SyncReplicator.replicate(mirror: mirror, remote: target, state: &state, key: key)
        #expect(copied.rejected == invalidNames.count && copied.pushed == 1)
        #expect(try target.list() == [validName])

        let destination = FolderTransport(dir: root.appendingPathComponent("destination"))
        let receiver = BonjourSyncServer(key: key, mirror: destination, advertise: false)
        let receiveEndpoint = try await loopback(receiver.start())
        defer { receiver.stop() }
        let pushed = try await BonjourSyncTransport(key: key, mirror: mirror).exchange(with: receiveEndpoint)
        #expect(pushed.rejected == invalidNames.count && pushed.pushed == 1)
        #expect(receiver.stats.refused == 0 && receiver.stats.stored == 1)
        #expect(try destination.list() == [validName])

        let sender = BonjourSyncServer(key: key, mirror: mirror, advertise: false)
        let sendEndpoint = try await loopback(sender.start())
        defer { sender.stop() }
        let peer = try await PeerClientSession.open(sendEndpoint, key: key, timeout: 5)
        defer { peer.c.cancel() }
        for name in invalidNames {
            await #expect(throws: PeerWire.Failure.refused("unbekannt")) { try await peer.get(name) }
        }
        #expect(try await peer.get(validName) == mirror.download(validName))
    }

    @Test("Fehlgeschlagenes Anwenden lässt Zustand und zugestellte Bündel für die nächste Runde offen")
    func receiveRetriesAfterLocalFailure() throws {
        enum LocalFailure: Error { case write }
        let root = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TellSyncStore(dir: root, device: "local")
        let key = SyncKey.random()
        try store.enable(key: key)
        let staged = try store.stage(local: .init())
        let previous = try Data(contentsOf: store.replicaURL)
        var peer = SyncReplica(device: "peer")
        let snippet = SyncSnippet(id: "snippet", trigger: "Wort", text: "Inhalt", updated: 1)
        let snapshot = SyncSnapshot(glossary: .init(terms: ["Peer"]), snippets: [snippet])
        SyncExport.stage(snapshot, into: &peer)
        #expect(try SyncEngine.send(&peer, via: store.blobs, key: key) == 2)

        #expect(throws: LocalFailure.write) {
            try store.receive(after: staged) { received in
                #expect(received == snapshot)
                #expect(try Data(contentsOf: store.replicaURL) == previous)
                throw LocalFailure.write
            }
        }
        #expect(try Data(contentsOf: store.replicaURL) == previous)
        let reopened = TellSyncStore(dir: root, device: "local")
        let retry = try reopened.stage(local: .init())
        #expect(retry.report.sent == 0)
        let applied = try reopened.receive(after: retry) { #expect($0 == snapshot) }
        #expect(applied.report.changed == 2)
        #expect(SyncExport.snapshot(of: reopened.loadReplica(key: key).replica) == snapshot)
    }

}
