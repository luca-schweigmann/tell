import Foundation
import Testing
@testable import TellCore
@testable import TellSync

private func tempDir(_ tag: String) -> URL {
    URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tellsync-\(tag)-\(UUID().uuidString)", isDirectory: true)
}

/// Sequenz-Transport, dessen Downloads einzelner Namen gezielt scheitern (wie ein Relay mit 5xx oder 413)
private final class FlakyTransport: SyncTransport, @unchecked Sendable {
    let inner = MemoryTransport()
    private let lock = NSLock()
    private var failures: [String: SyncTransportError] = [:]
    private(set) var downloads: [String] = []
    var durableCursor: Bool { true }

    func fail(_ name: String, with error: SyncTransportError?) { lock.withLock { failures[name] = error } }
    func list(after cursor: String?) async throws -> (items: [BlobMeta], nextCursor: String?) { try await inner.list(after: cursor) }
    func download(_ name: String) async throws -> Data {
        let e = lock.withLock { downloads.append(name); return failures[name] }
        if let e { throw e }
        return try await inner.download(name)
    }
    func upload(_ name: String, _ data: Data) async throws { try await inner.upload(name, data) }
    func delete(names: [String]) async throws { try await inner.delete(names: names) }
}

private func blob(_ id: String, key: SyncKey) throws -> Data {
    let term = SyncRecord(key: .init(kind: .glossaryTerm, id: id), version: .init(counter: 1, device: "peer"),
                          payload: Data(id.utf8), profile: nil, op: "peer:\(id)")
    return try SyncEnvelope.seal(ChangeBundle(id: id, device: "peer", records: [term]), key: key)
}

@Suite("Wave 1 · Sync verliert keine Blobs (P0-1)")
struct Wave1SyncTests {
    @Test("5xx beim Download: Cursor bleibt davor, nächste Runde holt den Blob nach")
    func cursorHoldsBeforeTransientFailure() async throws {
        let root = tempDir("cursor"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let remote = FlakyTransport()
        let names = (0..<4).map { _ in SyncEngine.randomName() }
        for (i, n) in names.enumerated() { try await remote.upload(n, blob("t\(i)", key: key)) }
        remote.fail(names[1], with: .http(503))
        let mirror = FolderTransport(dir: root.appendingPathComponent("mirror"))
        var state = RemoteSyncState()

        let first = try await SyncReplicator.replicate(mirror: mirror, remote: remote, state: &state, key: key)
        #expect(first.failed == [names[1]] && first.pulled == 3 && first.rejected == 0)
        #expect(state.cursor == "1")   // Sequenz des letzten lückenlos geladenen Blobs
        #expect(Set(try mirror.list()) == Set([names[0], names[2], names[3]]))

        // Zustand übersteht Speichern/Laden (auch ein alter Stand ohne Quarantäne-Feld lässt sich lesen)
        state = try JSONDecoder().decode(RemoteSyncState.self, from: JSONEncoder().encode(state))
        #expect(try JSONDecoder().decode(RemoteSyncState.self, from: Data("{\"cursor\":\"7\"}".utf8)).cursor == "7")

        remote.fail(names[1], with: nil)
        let second = try await SyncReplicator.replicate(mirror: mirror, remote: remote, state: &state, key: key)
        #expect(second.failed.isEmpty && second.pulled == 1)
        #expect(state.cursor == "4")
        #expect(Set(try mirror.list()) == Set(names))
    }

    @Test("Ein zu großer Blob blockiert die übrigen nicht; ein Blob mit neuerem Schema landet in Quarantäne und wird erneut versucht")
    func tooLargeAndQuarantine() async throws {
        let root = tempDir("quarantine"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let remote = FlakyTransport()
        let big = SyncEngine.randomName(), future = SyncEngine.randomName(), ok = SyncEngine.randomName()
        try await remote.upload(big, blob("gross", key: key))
        try await remote.upload(future, SyncEnvelope.sealPayload(Data("{\"schema\":99,\"neu\":true}".utf8), key: key))
        try await remote.upload(ok, blob("klein", key: key))
        remote.fail(big, with: .tooLarge)
        let mirror = FolderTransport(dir: root.appendingPathComponent("mirror"))
        var state = RemoteSyncState()

        let first = try await SyncReplicator.replicate(mirror: mirror, remote: remote, state: &state, key: key)
        #expect(first.pulled == 1 && first.tooLarge == 1 && first.quarantined == 1 && first.failed.isEmpty)
        #expect(state.cursor == "3")
        #expect(try state.quarantine.contains(future) && mirror.list() == [ok])

        // Cursor ist vorbei, die Quarantäne wird trotzdem jede Runde erneut geladen
        let before = remote.downloads.filter { $0 == future }.count
        let second = try await SyncReplicator.replicate(mirror: mirror, remote: remote, state: &state, key: key)
        #expect(second.quarantined == 1 && remote.downloads.filter { $0 == future }.count == before + 1)

        // Transport hat ihn gelöscht: fällt aus der Quarantäne
        try await remote.delete(names: [future])
        _ = try await SyncReplicator.replicate(mirror: mirror, remote: remote, state: &state, key: key)
        #expect(!state.quarantine.contains(future))
    }

    @Test("HTTP 423/4xx/5xx in der Quarantäne-Runde: Blob bleibt in Quarantäne, nur 404/410 räumt ihn weg")
    func quarantineSurvivesTransientAndLockedErrors() async throws {
        let root = tempDir("quarantine-423"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let remote = FlakyTransport()
        let future = SyncEngine.randomName(), locked = SyncEngine.randomName()
        try await remote.upload(future, SyncEnvelope.sealPayload(Data("{\"schema\":99}".utf8), key: key))
        try await remote.upload(locked, blob("gesperrt", key: key))
        // neuer Blob, schon beim ersten Laden 423: Cursor darf vorbei, der Blob landet in Quarantäne statt verloren zu gehen
        remote.fail(locked, with: .http(423))
        let mirror = FolderTransport(dir: root.appendingPathComponent("mirror"))
        var state = RemoteSyncState()
        let first = try await SyncReplicator.replicate(mirror: mirror, remote: remote, state: &state, key: key)
        #expect(state.cursor == "2" && state.quarantine == [future, locked] && first.failed == [locked])

        for error: SyncTransportError in [.http(423), .http(503), .http(408), .http(429), .http(400), .forbidden] {
            remote.fail(future, with: error)
            let round = try await SyncReplicator.replicate(mirror: mirror, remote: remote, state: &state, key: key)
            #expect(state.quarantine.contains(future), "\(error) darf den Blob nicht aus der Quarantäne werfen")
            #expect(round.failed.contains(future))
        }
        remote.fail(future, with: nil)
        #expect(state.quarantine.contains(locked))

        // Sperre aufgehoben: der gesperrte Blob kommt an, obwohl der Cursor längst vorbei ist
        remote.fail(locked, with: nil)
        let unlocked = try await SyncReplicator.replicate(mirror: mirror, remote: remote, state: &state, key: key)
        let mirroredNow = try mirror.list()
        #expect(unlocked.pulled == 1 && state.quarantine == [future] && mirroredNow == [locked])

        // Nur ein belegtes 410 Gone räumt die Quarantäne
        remote.fail(future, with: .http(410))
        _ = try await SyncReplicator.replicate(mirror: mirror, remote: remote, state: &state, key: key)
        #expect(state.quarantine.isEmpty)
        #expect(SyncReplicator.isGone(SyncTransportError.http(404)) && !SyncReplicator.isGone(SyncTransportError.http(423)))
        #expect(SyncReplicator.isGone(CocoaError(.fileReadNoSuchFile)) && !SyncReplicator.isGone(CocoaError(.fileReadNoPermission)))
    }

    @Test("Ein Eintrag über der Blob-Grenze wird beim Senden übersprungen, die übrigen gehen raus")
    func oversizedRecordDoesNotBlockRound() throws {
        let root = tempDir("oversized"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let mirror = FolderTransport(dir: root)
        var mac = SyncReplica(device: "mac")
        try mac.put(.glossaryTerm, "riesig", Data(count: SyncBlobName.maxBytes))
        try mac.put(.glossaryTerm, "klein", Data("klein".utf8))
        let report = try SyncEngine.sync(&mac, via: mirror, key: key)
        #expect(report.oversized == [SyncRecord.Key(kind: .glossaryTerm, id: "riesig")] && report.sent == 1)

        var phone = SyncReplica(device: "phone")
        _ = try SyncEngine.sync(&phone, via: mirror, key: key)
        #expect(phone.value(.glossaryTerm, "klein") == Data("klein".utf8) && phone.value(.glossaryTerm, "riesig") == nil)
    }

    @Test("Glossar mit mehr als 500 Begriffen übersteht den Abgleich ohne Grabsteine")
    func glossaryAboveCapSurvivesSync() throws {
        let root = tempDir("glossary"); defer { try? FileManager.default.removeItem(at: root) }
        let all = LocalGlossaryData(terms: (0..<620).map { "Begriff\($0)" })
        var mac = SyncReplica(device: "mac")
        GlossarySync.record(all, into: &mac)
        var phone = SyncReplica(device: "phone")
        phone.merge(Array(mac.records.values))

        let store = LocalGlossaryStore(url: root.appendingPathComponent("glossary.json"))
        try store.replaceForSync { GlossarySync.applyingPeerChanges(from: .init(), to: GlossarySync.glossary(from: phone), onto: $0) }
        let back = try store.loadForSync()
        #expect(back.terms.count == 620 && store.load().terms.count == 620)
        GlossarySync.record(back, into: &phone)
        #expect(phone.tombstoneCount == 0 && phone.live(.glossaryTerm).count == 620)
        // Die Grenze gilt weiter nur für neues Hinzufügen von Hand
        #expect(!store.addTerm("NeuerBegriff") && store.load().terms.count == 620)
        // Eine Änderung von Hand kürzt nichts
        #expect(store.removeTerm("Begriff0") && store.load().terms.count == 619)
    }
}

private struct ApplyFailed: Error {}

private func sealed(_ records: [SyncRecord], key: SyncKey, id: String = UUID().uuidString) throws -> Data {
    try SyncEnvelope.seal(ChangeBundle(id: id, device: "peer", records: records), key: key)
}

private func term(_ id: String) -> SyncRecord {
    SyncRecord(key: .init(kind: .glossaryTerm, id: id), version: .init(counter: 1, device: "peer"), payload: Data(id.utf8), op: "peer:\(id)")
}

@Suite("Wave 1b · Sync: Cursor erst nach Anwenden, Quarantäne statt Verwerfen, keine Verdichtung über Übergroßes", .serialized)
struct Wave1bSyncTests {
    @Test("Anwenden scheitert: gespeicherter Cursor bleibt vor den Blobs, nächste Runde wendet sie an und rückt dann vor")
    func cursorCommitsOnlyAfterApply() async throws {
        let root = tempDir("apply"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random(), relay = MemoryTransport()
        let phone = TellSyncStore(dir: root.appendingPathComponent("phone"), device: "phone")
        let mac = TellSyncStore(dir: root.appendingPathComponent("mac"), device: "mac")
        try phone.enable(key: key)
        try mac.enable(key: key)
        let peer = SyncSnapshot(glossary: .init(terms: ["Nordstern", "Parakeet"]),
                                snippets: [.init(id: "sig", trigger: "Gruß", text: "Viele Grüße", updated: 1)])
        _ = try await phone.sync(local: peer, remotes: [("relay", relay)]) { _ in }
        #expect(relay.names.count >= 1)

        await #expect(throws: ApplyFailed.self) {
            _ = try await mac.sync(local: .init(), remotes: [("relay", relay)]) { _ in throw ApplyFailed() }
        }
        #expect(mac.committedCursor("relay") == nil)   // nichts angewendet: Cursor nicht gespeichert
        #expect(try mac.blobs.list().count == relay.names.count)   // Blobs liegen aber schon im Spiegel

        // Neustart (frische Instanz, nichts im Speicher): derselbe Cursor, die Runde wendet alles an
        let restarted = TellSyncStore(dir: root.appendingPathComponent("mac"), device: "mac")
        var applied: SyncSnapshot?
        let (round, copied) = try await restarted.sync(local: .init(), remotes: [("relay", relay)]) { applied = $0 }
        #expect(round.report.received >= 1 && copied.first?.failed.isEmpty == true)
        #expect(applied?.glossary.terms.sorted() == ["Nordstern", "Parakeet"] && applied?.snippets.map(\.id) == ["sig"])
        let last = try await relay.listAll().lastCursor
        #expect(restarted.committedCursor("relay") == last)
    }

    @Test("Echtes Bündel mit unlesbarer Meeting-Nutzlast (neuere App): Quarantäne, 0 Bytes im Spiegel, Geschwister nicht verworfen; POINT bleibt abgelehnt")
    func unreadablePayloadIsQuarantinedNotRejected() async throws {
        let root = tempDir("payload"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random(), remote = FlakyTransport()
        let future = SyncRecord(key: .init(kind: .meeting, id: "m-neu"), version: .init(counter: 2, device: "peer"),
                                payload: Data(#"{"id":"m-neu","schema":3,"chapters":[]}"#.utf8), profile: .privat, op: "peer:m")
        let newer = SyncEngine.randomName(), point = SyncEngine.randomName(), mismatch = SyncEngine.randomName()
        try await remote.upload(newer, sealed([future, term("geschwister")], key: key))
        let pointMeeting = SyncMeeting(id: "p1", title: "Jour fixe", started: 1, profile: .point)
        let pointRecord = SyncRecord(key: .init(kind: .meeting, id: "p1"), version: .init(counter: 1, device: "peer"),
                                     payload: try JSONEncoder().encode(pointMeeting), profile: .point, op: "peer:p")
        try await remote.upload(point, sealed([pointRecord, term("mitgeschickt")], key: key))
        // Nutzlast sagt POINT, Eintrag sagt Privat: Schutzverstoß, nie Quarantäne
        var lying = pointRecord; lying.profile = .privat
        try await remote.upload(mismatch, sealed([lying], key: key))

        #expect(SyncReplicator.verdict(try await remote.download(newer), key: key) == .quarantined)
        #expect(SyncReplicator.verdict(try await remote.download(point), key: key) == .rejected)
        #expect(SyncReplicator.verdict(try await remote.download(mismatch), key: key) == .rejected)

        let mirror = FolderTransport(dir: root.appendingPathComponent("mirror"))
        var state = RemoteSyncState()
        let c = try await SyncReplicator.replicate(mirror: mirror, remote: remote, state: &state, key: key)
        #expect(c.quarantined == 1 && c.rejected == 3 && c.pulled == 0)
        let mirrored = try mirror.list()
        #expect(state.quarantine == [newer] && mirrored.isEmpty)
        // Nach dem Update (hier: der Blob wird lesbar) kommt das ganze Bündel, inklusive Geschwister
        let readable = SyncRecord(key: future.key, version: future.version,
                                  payload: try JSONEncoder().encode(SyncMeeting(id: "m-neu", title: "Neu", started: 1, profile: .privat)),
                                  profile: .privat, op: future.op)
        try await remote.delete(names: [newer])
        try await remote.upload(newer, sealed([readable, term("geschwister")], key: key))
        let again = try await SyncReplicator.replicate(mirror: mirror, remote: remote, state: &state, key: key)
        let mirroredAgain = try mirror.list()
        #expect(again.pulled == 1 && state.quarantine.isEmpty && mirroredAgain == [newer])
    }

    @Test("Quarantäne hat keine Obergrenze (Cursor ist vorbei) und liest alte, begrenzte Stände")
    func quarantineIsNeverEvicted() throws {
        var state = RemoteSyncState()
        let names = (0..<1500).map { _ in SyncEngine.randomName() }
        state.quarantine.formUnion(names)
        let back = try JSONDecoder().decode(RemoteSyncState.self, from: JSONEncoder().encode(state))
        #expect(back.quarantine.count == 1500 && back.quarantine.isSuperset(of: names))
        var old = RecentSet(cap: 1024)
        old.insert("a"); old.insert("b")
        let legacy = try JSONSerialization.data(withJSONObject: [
            "cursor": "9", "quarantine": try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)),
        ])
        #expect(try JSONDecoder().decode(RemoteSyncState.self, from: legacy).quarantine == ["a", "b"])
    }

    @Test("Übergroßer Eintrag: bleibt ausstehend und gemeldet, Verdichtung unterbleibt, neues Gerät bekommt alle kleinen Fassungen")
    func oversizedBlocksCompactionOnly() throws {
        let root = tempDir("compact"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let mirror = FolderTransport(dir: root)
        var mac = SyncReplica(device: "mac")
        // kleine Fassung geht raus, wird dann übergroß
        try mac.put(.glossaryTerm, "wachsend", Data("klein".utf8))
        _ = try SyncEngine.sync(&mac, via: mirror, key: key)
        for i in 0..<4 { try mac.put(.glossaryTerm, "t\(i)", Data("t\(i)".utf8)); _ = try SyncEngine.sync(&mac, via: mirror, key: key) }
        try mac.put(.glossaryTerm, "wachsend", Data(count: SyncBlobName.maxBytes))
        let first = try SyncEngine.sync(&mac, via: mirror, key: key)
        #expect(first.oversized == [.init(kind: .glossaryTerm, id: "wachsend")])
        let second = try SyncEngine.sync(&mac, via: mirror, key: key)
        #expect(second.oversized == first.oversized)   // nie still als gesendet quittiert

        let before = Set(try mirror.list())
        #expect(try SyncEngine.compact(&mac, via: mirror, key: key, threshold: 2) == 0)
        #expect(Set(try mirror.list()) == before)
        var phone = SyncReplica(device: "phone")
        _ = try SyncEngine.sync(&phone, via: mirror, key: key)
        #expect(phone.value(.glossaryTerm, "wachsend") == Data("klein".utf8) && phone.live(.glossaryTerm).count == 5)

        // wieder klein: geht raus, Verdichtung läuft
        try mac.put(.glossaryTerm, "wachsend", Data("wieder klein".utf8))
        #expect(try SyncEngine.sync(&mac, via: mirror, key: key).oversized.isEmpty)
        #expect(try SyncEngine.compact(&mac, via: mirror, key: key, threshold: 2) > 0)
        var fresh = SyncReplica(device: "neu")
        _ = try SyncEngine.sync(&fresh, via: mirror, key: key)
        #expect(fresh.value(.glossaryTerm, "wachsend") == Data("wieder klein".utf8) && fresh.live(.glossaryTerm).count == 5)
    }

    @Test("Sync-Import lehnt Meeting-IDs ab, die einen Pfad bilden könnten")
    func unsafeMeetingIDNeverImported() throws {
        let root = tempDir("ids"); defer { try? FileManager.default.removeItem(at: root) }
        let db = try TellDatabase.open(.standard, in: root)
        let s = SyncSnapshot(meetings: [SyncMeeting(id: "../../escape", title: "Böse", started: 1, profile: .privat),
                                        SyncMeeting(id: "gut-1", title: "Gut", started: 1, profile: .privat)])
        let changes = try SyncDatabaseBridge.apply(s, to: db)
        let escaped = try db.meeting("../../escape")
        #expect(changes.upserted == ["gut-1"] && escaped == nil)
    }
}
