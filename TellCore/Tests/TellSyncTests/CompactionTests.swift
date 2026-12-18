import Foundation
import Testing
@testable import TellCore
@testable import TellSync

private func tempDir(_ tag: String) -> URL {
    URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tellsync-\(tag)-\(UUID().uuidString)", isDirectory: true)
}

private func snippets(_ n: Int, _ version: Int) -> SyncSnapshot {
    SyncSnapshot(snippets: (0..<n).map { SyncSnippet(id: "s\($0)", trigger: "t\($0)", text: "v\(version)-\($0)", updated: Double(version)) })
}

private func snippetPayload(_ id: String, _ text: String) -> Data {
    let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
    return try! e.encode(SyncSnippet(id: id, trigger: "t", text: text, updated: 1))
}

@Suite("TellSync: begrenztes Wachstum (Snapshot-Verdichtung, Grabstein-Frist, Cursor)")
struct CompactionTests {
    @Test("300 Runden auf zwei Geräten über einen Sequenz-Transport: Spiegel, Transport und Idempotenz-Caches bleiben begrenzt, Stand konvergiert")
    func boundedGrowth() async throws {
        let root = tempDir("compact"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let relay = MemoryTransport()
        let mac = TellSyncStore(dir: root.appendingPathComponent("mac"), device: "mac")
        let phone = TellSyncStore(dir: root.appendingPathComponent("phone"), device: "phone")
        mac.compactionThreshold = 16; phone.compactionThreshold = 16
        try mac.enable(key: key); try phone.enable(key: key)
        var macLocal = SyncSnapshot(), phoneLocal = SyncSnapshot()
        var maxMirror = 0, maxRemote = 0, compactions = 0
        for i in 1...300 {
            macLocal.snippets = snippets(5, i).snippets
            let m = try await mac.sync(local: macLocal, remotes: [("relay", relay)]) { macLocal = $0 }
            compactions += m.round.compacted > 0 ? 1 : 0
            phoneLocal.glossary.terms = Array(Set(phoneLocal.glossary.terms + ["Wort\(i % 40)"])).sorted()
            let p = try await phone.sync(local: phoneLocal, remotes: [("relay", relay)]) { phoneLocal = $0 }
            compactions += p.round.compacted > 0 ? 1 : 0
            maxMirror = max(maxMirror, try mac.blobs.list().count, try phone.blobs.list().count)
            maxRemote = max(maxRemote, relay.names.count)
        }
        _ = try await mac.sync(local: macLocal, remotes: [("relay", relay)]) { macLocal = $0 }
        _ = try await phone.sync(local: phoneLocal, remotes: [("relay", relay)]) { phoneLocal = $0 }
        _ = try await mac.sync(local: macLocal, remotes: [("relay", relay)]) { macLocal = $0 }
        #expect(compactions >= 10)
        #expect(maxMirror <= 40, "Spiegel wuchs auf \(maxMirror)")
        #expect(maxRemote <= 40, "Transport wuchs auf \(maxRemote)")
        #expect(macLocal == phoneLocal && macLocal.snippets.first?.text == "v300-0" && macLocal.glossary.terms.count == 40)
        let r = mac.loadReplica(key: key).replica
        #expect(r.seenBlobs.count <= 40 && r.appliedBundles.count <= SyncReplica.appliedCap)
        // ein neues drittes Gerät bekommt aus dem Snapshot den vollen Stand, ohne die 600 alten Bündel
        let ipad = TellSyncStore(dir: root.appendingPathComponent("ipad"), device: "ipad")
        try ipad.enable(key: key)
        let fresh = try await ipad.sync(local: SyncSnapshot(), remotes: [("relay", relay)], apply: { _ in })
        #expect(fresh.round.snapshot == macLocal)
        #expect(fresh.copied[0].pulled <= 40)
    }

    @Test("Snapshot in mehreren Teilen: abgedeckte Blobs fallen erst weg, wenn alle Teile vorliegen")
    func multiPartSnapshot() throws {
        let dir = tempDir("parts"); defer { try? FileManager.default.removeItem(at: dir) }
        let key = SyncKey.random()
        let mirror = FolderTransport(dir: dir)
        var a = SyncReplica(device: "a")
        for i in 0..<30 {
            try a.put(.snippet, "s\(i)", snippetPayload("s\(i)", String(repeating: "x", count: 400)))
            _ = try SyncEngine.send(&a, via: mirror, key: key)
        }
        _ = try SyncEngine.receive(&a, via: mirror, key: key)
        let keep = try mirror.list()[0], keepData = try mirror.download(keep)
        let covered = try SyncEngine.compact(&a, via: mirror, key: key, threshold: 10, partLimit: 2_000)
        #expect(covered == 30)
        let names = try mirror.list()
        #expect(names.count >= 5, "erwartet mehrere Teile, bekam \(names.count)")
        var last = ""
        for n in names where try SyncEnvelope.open(try mirror.download(n), key: key).snapshot?.covers.isEmpty == false { last = n }
        let missing = try #require(names.first { $0 != last })
        // Ein Gerät, dem ein Teil fehlt, löscht nichts Abgedecktes; sobald alle Teile da sind, schon
        let partial = FolderTransport(dir: dir.appendingPathComponent("partial"))
        for n in names where n != missing { try partial.upload(n, try mirror.download(n)) }
        try partial.upload(keep, keepData)
        var b = SyncReplica(device: "b")
        #expect(try SyncEngine.receive(&b, via: partial, key: key).pruned == 0)
        #expect(try partial.list().contains(keep))
        try partial.upload(missing, try mirror.download(missing))
        #expect(try SyncEngine.receive(&b, via: partial, key: key).pruned == 1)
        #expect(try !partial.list().contains(keep) && b.digest == a.digest)
        var c = SyncReplica(device: "c")
        _ = try SyncEngine.receive(&c, via: mirror, key: key)
        #expect(c.live(.snippet).count == 30 && c.digest == a.digest)
    }

    @Test("Grabsteine laufen nach 180 Tagen ab; ein Gerät, das länger offline war, baut neu auf und belebt nichts wieder")
    func tombstoneExpiryAndStaleRebase() throws {
        let dir = tempDir("tomb"); defer { try? FileManager.default.removeItem(at: dir) }
        let key = SyncKey.random()
        let mirror = FolderTransport(dir: dir)
        let day = 24.0 * 3600, t0 = 1_800_000_000.0
        var a = SyncReplica(device: "a"), stale = SyncReplica(device: "stale")
        try a.put(.snippet, "alt", snippetPayload("alt", "weg damit"), now: t0)
        try a.put(.snippet, "bleibt", snippetPayload("bleibt", "bleibt"), now: t0)
        _ = try SyncEngine.sync(&a, via: mirror, key: key, now: t0)
        _ = try SyncEngine.sync(&stale, via: mirror, key: key, now: t0)
        #expect(stale.value(.snippet, "alt") != nil)
        a.delete(.snippet, "alt", now: t0 + day)
        _ = try SyncEngine.sync(&a, via: mirror, key: key, now: t0 + day)
        #expect(a.tombstoneCount == 1)
        // vor Ablauf: Grabstein bleibt im Snapshot
        _ = try SyncEngine.compact(&a, via: mirror, key: key, now: t0 + 10 * day, threshold: 1)
        #expect(a.tombstoneCount == 1)
        // nach Ablauf: Grabstein entfällt, Replikat und Spiegel schrumpfen
        _ = try SyncEngine.send(&a, via: mirror, key: key)
        try a.put(.snippet, "neu", snippetPayload("neu", "neu"), now: t0 + 200 * day)
        _ = try SyncEngine.sync(&a, via: mirror, key: key, now: t0 + 200 * day)
        _ = try SyncEngine.compact(&a, via: mirror, key: key, now: t0 + 200 * day, threshold: 1)
        #expect(a.tombstoneCount == 0 && a.record(.snippet, "alt") == nil)
        // das Gerät war 200 Tage weg: Neuaufbau statt Wiederbelebung von „alt“
        let rep = try SyncEngine.sync(&stale, via: mirror, key: key, now: t0 + 200 * day)
        #expect(rep.rebased)
        #expect(stale.value(.snippet, "alt") == nil && stale.value(.snippet, "bleibt") != nil && stale.value(.snippet, "neu") != nil)
        #expect(stale.digest == a.digest)
    }

    @Test("Cursor: ein Sequenz-Transport liefert pro Runde nur Neues (Seiten à 3), gelöschte Blobs nie wieder")
    func cursorPaging() async throws {
        let root = tempDir("cursor"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let relay = MemoryTransport()
        let a = FolderTransport(dir: root.appendingPathComponent("a"))
        for i in 0..<10 {
            try a.upload(SyncEngine.randomName(), try SyncEnvelope.seal(ChangeBundle(id: "b\(i)", device: "a", records: []), key: key))
        }
        var sa = RemoteSyncState()
        #expect(try await SyncReplicator.replicate(mirror: a, remote: relay, state: &sa, key: key).pushed == 10)
        let b = FolderTransport(dir: root.appendingPathComponent("b"))
        var sb = RemoteSyncState()
        #expect(try await SyncReplicator.replicate(mirror: b, remote: relay, state: &sb, key: key).pulled == 10)
        #expect(sb.cursor == "10")
        let again = try await SyncReplicator.replicate(mirror: b, remote: relay, state: &sb, key: key)
        #expect(again == SyncReplicator.Copied())
        #expect(try await relay.listAll(after: "10").items.isEmpty)
    }

    @Test("Schlüssel wechseln: neuer Tresor mit allem Inhalt als Snapshot, alter Schlüssel kommt zurück zum Leeren des alten Tresors")
    func rotateKey() async throws {
        let root = tempDir("rotate"); defer { try? FileManager.default.removeItem(at: root) }
        let old = SyncKey.random()
        let oldRelay = MemoryTransport(), newRelay = MemoryTransport()
        let mac = TellSyncStore(dir: root.appendingPathComponent("mac"), device: "mac")
        try mac.enable(key: old)
        let local = SyncSnapshot(glossary: LocalGlossaryData(terms: ["Nordstern"]), snippets: snippets(3, 1).snippets)
        _ = try await mac.sync(local: local, remotes: [("relay", oldRelay)], apply: { _ in })
        #expect(!oldRelay.names.isEmpty)

        let returned = try mac.rotateKey()
        #expect(returned == old)
        let new = try #require(mac.key())
        #expect(new.vaultID != old.vaultID)
        #expect(try await SyncReplicator.wipe(oldRelay) > 0 && oldRelay.names.isEmpty)
        let round = try await mac.sync(local: local, remotes: [("relay", newRelay)], apply: { _ in })
        #expect(round.round.snapshot == local && round.round.staged.changed == 0)
        // Gerät mit den alten Wörtern kommt nicht mehr an die neuen Blobs
        for n in newRelay.names {
            let blob = try await newRelay.download(n)
            #expect(throws: SyncEnvelope.Failure.self) { try SyncEnvelope.open(blob, key: old) }
        }
        // Gerät mit den neuen Wörtern bekommt alles
        let phone = TellSyncStore(dir: root.appendingPathComponent("phone"), device: "phone")
        try phone.enable(key: try SyncKey(phrase: new.phrase))
        let p = try await phone.sync(local: SyncSnapshot(), remotes: [("relay", newRelay)], apply: { _ in })
        #expect(p.round.snapshot == local)
    }
}
