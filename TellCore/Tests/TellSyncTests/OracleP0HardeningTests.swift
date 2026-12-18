import Foundation
import Testing
@testable import TellCore
@testable import TellSync

private func oracleTempDir(_ tag: String) -> URL {
    URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tellsync-oracle-\(tag)-\(UUID().uuidString)", isDirectory: true)
}

private func oracleSample(_ profile: MeetingPrivacyProfile = .privat) -> SyncSnapshot {
    SyncSnapshot(
        glossary: LocalGlossaryData(terms: ["Nordstern"]),
        snippets: [SyncSnippet(id: "s1", trigger: "Gruß", text: "Viele Grüße", updated: 1)],
        notes: [SyncMeetingNote(id: "m1/n1", meetingID: "m1", title: "Plan", text: "Notiz", profile: profile)],
        meetings: [SyncMeeting(id: "m1", title: "Plan", started: 1, profile: profile)]
    )
}

private func oracleNotePayload(_ text: String) -> Data {
    let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
    return try! e.encode(SyncMeetingNote(id: "n", meetingID: "m", title: "Preis", text: text, profile: .privat))
}

private func oracleNoteText(_ r: SyncReplica) throws -> String {
    try JSONDecoder().decode(SyncMeetingNote.self, from: try #require(r.value(.meetingNote, "n"))).text
}

/// Wartet im ersten `list` bis der Test den Transport freigibt (für deterministische Parallelitäts-Tests).
private actor GatedSyncTransport: SyncTransport {
    nonisolated let durableCursor = true
    private var started = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        released = true
        for c in releaseWaiters { c.resume() }
        releaseWaiters.removeAll()
    }

    func list(after cursor: String?) async throws -> (items: [BlobMeta], nextCursor: String?) {
        started = true
        for c in startWaiters { c.resume() }
        startWaiters.removeAll()
        if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
        return ([], nil)
    }

    func download(_ name: String) async throws -> Data { throw SyncTransportError.notFound }
    func upload(_ name: String, _ data: Data) async throws {}
    func delete(names: [String]) async throws {}
}

@Suite("Oracle-P0: Rotation, Snapshots, Offline-Datenschutz, diff3")
struct OracleP0HardeningTests {
    // MARK: 1. rotateKey crash- & nebenläufigkeitssicher

    @Test("rotateKey-Fehler vor dem Schlüsseltausch lässt alten Tresor intakt und räumt Staging auf")
    func rotateKeyFailureKeepsOldVault() throws {
        let root = oracleTempDir("rot-fail"); defer { try? FileManager.default.removeItem(at: root) }
        let old = SyncKey.random()
        let s = TellSyncStore(dir: root, device: "mac")
        try s.enable(key: old)
        let local = oracleSample()
        _ = try s.commit(local: local, apply: { _ in })
        let blobsBefore = try s.blobs.list().sorted()
        let replicaBefore = try Data(contentsOf: s.replicaURL)
        let keyBefore = try Data(contentsOf: s.keyURL)

        struct DiskFull: Error {}
        s.willFinishRotation = { throw DiskFull() }
        #expect(throws: DiskFull.self) { try s.rotateKey() }
        s.willFinishRotation = nil
        #expect(s.key()?.vaultID == old.vaultID)
        #expect(try Data(contentsOf: s.keyURL) == keyBefore)
        #expect(try s.blobs.list().sorted() == blobsBefore)
        #expect(try Data(contentsOf: s.replicaURL) == replicaBefore)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).allSatisfy {
            !$0.hasPrefix(TellSyncStore.rotatingPrefix) && !$0.hasPrefix(TellSyncStore.retiredPrefix)
        })
        #expect(s.loadReplica(key: old).recovered == false)

        s.willWriteNewVaultKey = { throw DiskFull() }
        #expect(throws: DiskFull.self) { try s.rotateKey() }
        s.willWriteNewVaultKey = nil
        #expect(s.key()?.vaultID == old.vaultID)
        #expect(try s.blobs.list().sorted() == blobsBefore)

        let new = SyncKey.random()
        let returned = try s.rotateKey(to: new)
        #expect(returned == old && s.key()?.vaultID == new.vaultID)
        #expect(try SyncExport.snapshotStrict(of: s.loadReplica(key: new).replica) == local)
        for name in try s.blobs.list() {
            let data = try s.blobs.download(name)
            #expect(throws: SyncEnvelope.Failure.self) { _ = try SyncEnvelope.open(data, key: old) }
            #expect((try? SyncEnvelope.open(data, key: new)) != nil)
        }
    }

    @Test("Absturz nach Schlüsseltausch: nächste Nutzung hängt den verifizierten Rotationsstand ein")
    func rotationCrashAfterKeyWriteSettles() throws {
        let root = oracleTempDir("rot-crash"); defer { try? FileManager.default.removeItem(at: root) }
        let old = SyncKey.random()
        let s = TellSyncStore(dir: root, device: "mac")
        try s.enable(key: old)
        let local = oracleSample()
        _ = try s.commit(local: local, apply: { _ in })
        let new = SyncKey.random()
        struct Crash: Error {}
        s.willInstallRotation = { throw Crash() }
        #expect(throws: Crash.self) { try s.rotateKey(to: new) }
        s.willInstallRotation = nil
        #expect(s.key()?.vaultID == new.vaultID)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(TellSyncStore.rotatingPrefix) })

        let round = try s.stage(local: local)
        #expect(round.snapshot == local)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).allSatisfy {
            !$0.hasPrefix(TellSyncStore.rotatingPrefix) && !$0.hasPrefix(TellSyncStore.retiredPrefix)
        })
        #expect(try SyncExport.snapshotStrict(of: s.loadReplica(key: new).replica) == local)
    }

    @Test("Rotation zieht den Remote-Stand vorher ein, damit fremde Geräte-Änderungen nicht verloren gehen")
    func rotationPullsRemoteFirst() async throws {
        let root = oracleTempDir("rot-pull"); defer { try? FileManager.default.removeItem(at: root) }
        let old = SyncKey.random(), relay = MemoryTransport()
        let mac = TellSyncStore(dir: root.appendingPathComponent("mac"), device: "mac")
        let phone = TellSyncStore(dir: root.appendingPathComponent("phone"), device: "phone")
        try mac.enable(key: old); try phone.enable(key: old)
        let fromPhone = SyncSnapshot(glossary: LocalGlossaryData(terms: ["Fremd"]),
                                     snippets: [SyncSnippet(id: "p1", trigger: "p", text: "vom iPhone", updated: 2)])
        _ = try await phone.sync(local: fromPhone, remotes: [("relay", relay)], apply: { _ in })
        let fromMac = SyncSnapshot(glossary: LocalGlossaryData(terms: ["Lokal"]),
                                   snippets: [SyncSnippet(id: "m1", trigger: "m", text: "vom Mac", updated: 1)])
        _ = try await mac.sync(local: fromMac, remotes: [], apply: { _ in })

        let new = SyncKey.random()
        let returned = try await mac.rotateKey(to: new, remotes: [("relay", relay)])
        #expect(returned == old && mac.key()?.vaultID == new.vaultID)
        let snap = try SyncExport.snapshotStrict(of: mac.loadReplica(key: new).replica)
        #expect(snap.glossary.terms.sorted() == ["Fremd", "Lokal"])
        #expect(snap.snippets.map(\.id).sorted() == ["m1", "p1"])
    }

    @Test("Paralleler Sync während laufender Rotation wird abgewiesen")
    func rotationBlocksParallelSync() async throws {
        let root = oracleTempDir("rot-lock"); defer { try? FileManager.default.removeItem(at: root) }
        let old = SyncKey.random()
        let s = TellSyncStore(dir: root, device: "mac")
        try s.enable(key: old)
        _ = try s.commit(local: oracleSample(), apply: { _ in })
        let gate = GatedSyncTransport()
        let new = SyncKey.random()
        let task = Task { try await s.rotateKey(to: new, remotes: [("slow", gate)]) }
        await gate.waitUntilStarted()
        #expect(throws: TellSyncStore.Failure.rotationInProgress) { _ = try s.stage(local: oracleSample()) }
        #expect(throws: TellSyncStore.Failure.rotationInProgress) { _ = try s.rotateKey() }
        await gate.release()
        let returned = try await task.value
        #expect(returned == old && s.key()?.vaultID == new.vaultID)
    }

    // MARK: 2. Unvollständige Snapshots

    @Test("Snapshot-Verdichtung bricht bei unlesbarem Eintrag ab und lässt den Spiegel intakt")
    func compactRejectsUnreadableRecord() throws {
        let root = oracleTempDir("snap-bad"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let mirror = FolderTransport(dir: root.appendingPathComponent("mirror"))
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        var r = SyncReplica(device: "mac")
        try r.put(.snippet, "s1", try enc.encode(SyncSnippet(id: "s1", trigger: "a", text: "eins", updated: 1)))
        _ = try SyncEngine.send(&r, via: mirror, key: key)
        try r.put(.snippet, "s2", try enc.encode(SyncSnippet(id: "s2", trigger: "b", text: "zwei", updated: 2)))
        _ = try SyncEngine.send(&r, via: mirror, key: key)
        let bad = SyncRecord(key: .init(kind: .snippet, id: "bad"), version: .init(counter: 99, device: "peer"),
                             payload: Data("kein-json".utf8), profile: nil, op: "peer:99")
        #expect(r.merge([bad]) == 1)
        let beforeNames = try mirror.list().sorted()
        let beforeData = try beforeNames.map { try mirror.download($0) }
        #expect(throws: SyncEngine.Failure.unreadableRecord(SyncRecord.Key(kind: .snippet, id: "bad"))) {
            _ = try SyncEngine.compact(&r, via: mirror, key: key, threshold: 2)
        }
        #expect(try mirror.list().sorted() == beforeNames)
        #expect(try beforeNames.map { try mirror.download($0) } == beforeData)
    }

    @Test("DB-Snapshot bricht bei unlesbarem Profil ab, statt Elemente still zu verlieren")
    func databaseSnapshotRejectsUnknownProfile() throws {
        let root = oracleTempDir("db-bad"); defer { try? FileManager.default.removeItem(at: root) }
        let db = try SyncDatabaseBridge.openStandard(in: root.appendingPathComponent("db1"))
        try db.upsert(TellDatabase.Item(id: "doc-bad", kind: "document", created: 1, updated: 1,
                                        profile: "unbekannt", title: "T", body: "B"))
        #expect(throws: SyncDatabaseBridge.Failure.unreadableSnapshotElement("document:doc-bad")) {
            _ = try SyncDatabaseBridge.snapshot(of: db)
        }
        let db2 = try SyncDatabaseBridge.openStandard(in: root.appendingPathComponent("db2"))
        try db2.upsert(TellDatabase.Item(id: "m-bad", kind: "meeting", created: 1, updated: 1,
                                         profile: "unbekannt", title: "M", body: "B"))
        #expect(throws: SyncDatabaseBridge.Failure.unreadableSnapshotElement("meeting:m-bad")) {
            _ = try SyncDatabaseBridge.meetings(of: db2)
        }
    }

    @Test("TellSyncStore.commit bricht bei unlesbarem Replikat-Eintrag ab, ohne den Spiegel zu verändern")
    func storeCommitRejectsUnreadableReplicaSnapshot() throws {
        let root = oracleTempDir("store-bad"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let store = TellSyncStore(dir: root, device: "mac")
        try store.enable(key: key)
        let good = SyncSnapshot(snippets: [SyncSnippet(id: "s1", trigger: "a", text: "eins", updated: 1)])
        _ = try store.commit(local: good, apply: { _ in })
        var replica = store.loadReplica(key: key).replica
        let bad = SyncRecord(key: .init(kind: .snippet, id: "bad"), version: .init(counter: 99, device: "peer"),
                             payload: Data("kein-json".utf8), profile: nil, op: "peer:99")
        #expect(replica.merge([bad]) == 1)
        try store.saveReplica(replica, key: key)
        let mirrorBefore = try store.blobs.list().sorted()
        #expect(throws: SyncEngine.Failure.unreadableRecord(SyncRecord.Key(kind: .snippet, id: "bad"))) {
            _ = try store.commit(local: good, apply: { _ in })
        }
        #expect(try store.blobs.list().sorted() == mirrorBefore)
    }

    // MARK: 3. Offline-Datenschutz-Verschärfung

    @Test("Verschärfung auf POINT/Kunde entfernt wartende Einträge und blockiert älteren offenen Remote-Stand")
    func profileUpgradePurgesQueueAndBlocksOlderRemote() throws {
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        var r = SyncReplica(device: "phone")
        let privatMeeting = SyncMeeting(id: "m1", title: "Vertrag", started: 1, profile: .privat)
        let privatNote = SyncMeetingNote(id: "m1/n1", meetingID: "m1", title: "Vertrag", text: "Geheim 4711", profile: .privat)
        try r.put(.meeting, "m1", try enc.encode(privatMeeting), profile: .privat)
        try r.put(.meetingNote, "m1/n1", try enc.encode(privatNote), profile: .privat)
        #expect(r.pending.count == 2)
        let oldRecords = r.records.values.sorted { $0.key < $1.key }
        let pointMeeting = SyncMeeting(id: "m1", title: "Vertrag", started: 1, profile: .point)
        let pointNote = SyncMeetingNote(id: "m1/n1", meetingID: "m1", title: "Vertrag", text: "Geheim 4711", profile: .point)
        let staged = try SyncExport.stageStrict(SyncSnapshot(notes: [pointNote], meetings: [pointMeeting]), into: &r)
        #expect(staged.refused == 2)
        #expect(r.pending.count == 2)
        #expect(r.records.values.allSatisfy { $0.isDeleted })
        #expect(r.live(.meeting).isEmpty && r.live(.meetingNote).isEmpty)
        #expect(r.privacyLocks.meetings["m1"] == .point)
        #expect(r.merge(oldRecords) == 0)
        #expect(r.live(.meeting).isEmpty && r.live(.meetingNote).isEmpty)
        #expect(try SyncExport.snapshotStrict(of: r) == SyncSnapshot())
        #expect(!SyncReplica.isSyncable(.point) && !SyncReplica.isSyncable(.kunde))
    }

    @Test("Verschärftes Profil: wartende Spiegel-Blobs verschwinden, älterer Remote-Bund wird nicht übernommen")
    func storeProfileUpgradePurgesQueuedBlobsAndBlocksRemoteDowngrade() async throws {
        let root = oracleTempDir("privacy-up"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let folder = FolderSyncTransport(dir: root.appendingPathComponent("cloud"))
        let mac = TellSyncStore(dir: root.appendingPathComponent("mac"), device: "mac")
        let phone = TellSyncStore(dir: root.appendingPathComponent("phone"), device: "phone")
        try mac.enable(key: key); try phone.enable(key: key)
        let privatMeeting = SyncMeeting(id: "m1", title: "Vertrag", started: 1, profile: .privat,
                                        segments: [.init(index: 0, start: 0, end: 1, text: "Geheim 4711")])
        let privatNote = SyncMeetingNote(id: "m1/n1", meetingID: "m1", title: "Vertrag", text: "Geheim 4711", profile: .privat)
        let privatSnap = SyncSnapshot(notes: [privatNote], meetings: [privatMeeting])
        _ = try await mac.sync(local: privatSnap, remotes: [("folder", folder)], apply: { _ in })

        // Phone hat den alten offenen Stand nur lokal in der Warteschlange (noch nicht zum Transport).
        _ = try phone.stage(local: privatSnap)
        #expect(!(try phone.blobs.list()).isEmpty)

        let pointMeeting = SyncMeeting(id: "m1", title: "Vertrag", started: 1, profile: .point,
                                       segments: [.init(index: 0, start: 0, end: 1, text: "Geheim 4711")])
        let pointNote = SyncMeetingNote(id: "m1/n1", meetingID: "m1", title: "Vertrag", text: "Geheim 4711", profile: .point)
        let pointSnap = SyncSnapshot(notes: [pointNote], meetings: [pointMeeting])
        let staged = try phone.stage(local: pointSnap)
        #expect(staged.staged.refused == 2)
        let locked = phone.loadReplica(key: key).replica
        #expect(locked.privacyLocks.meetings["m1"] == .point)
        #expect(locked.live(.meeting).isEmpty && locked.live(.meetingNote).isEmpty)
        // Der alte offene Inhalt ist aus der Warteschlange/Spiegel verschwunden; nur leere Grabsteine dürfen warten.
        for name in try phone.blobs.list() {
            let bundle = try SyncEnvelope.open(try phone.blobs.download(name), key: key)
            for rec in bundle.records {
                #expect(rec.isDeleted)
                #expect(rec.payload?.range(of: Data("Geheim 4711".utf8)) == nil)
            }
        }

        // Älterer offener Remote-Stand darf weder zurückkehren noch den Spiegel der Phone füllen.
        var applied = SyncSnapshot()
        let result = try await phone.sync(local: pointSnap, remotes: [("folder", folder)], apply: { applied = $0 })
        #expect(result.round.snapshot.meetings.isEmpty && result.round.snapshot.notes.isEmpty)
        #expect(applied.meetings.isEmpty && applied.notes.isEmpty)
        let after = try SyncExport.snapshotStrict(of: phone.loadReplica(key: key).replica)
        #expect(after.meetings.isEmpty && after.notes.isEmpty)
        for name in try phone.blobs.list() {
            let bundle = try SyncEnvelope.open(try phone.blobs.download(name), key: key)
            for rec in bundle.records {
                #expect(rec.isDeleted)
                #expect(rec.payload?.range(of: Data("Geheim 4711".utf8)) == nil)
            }
        }
        for name in try folder.list() {
            let bundle = try SyncEnvelope.open(try folder.download(name), key: key)
            for rec in bundle.records {
                #expect(rec.profile != .point && rec.profile != .kunde)
            }
        }
    }

    @Test("Älterer offener Remote-Stand stuft ein strengeres lokales Profil in tell.db nie herab")
    func databaseApplyNeverDowngradesStricterProfile() throws {
        let root = oracleTempDir("privacy-db"); defer { try? FileManager.default.removeItem(at: root) }
        let db = try SyncDatabaseBridge.openStandard(in: root)
        try db.upsert(TellDatabase.Item(id: "doc-strict", kind: "document", created: 1, updated: 1,
                                        profile: "privat", title: "T", body: "lokal streng"))
        let remoteDocs = SyncSnapshot(documents: [SyncTextDocument(id: "doc-strict", title: "T", text: "remote offen", profile: nil)])
        _ = try SyncDatabaseBridge.apply(remoteDocs, to: db)
        #expect(try db.item("doc-strict")?.profile == "privat")
        #expect(try db.item("doc-strict")?.body == "lokal streng")

        let localMeeting = TellDatabase.MeetingRecord(id: "m-strict", title: "M", started: 1, profile: "privat")
        #expect(try db.saveMeeting(localMeeting, updated: 1))
        let remoteMeeting = SyncMeeting(id: "m-strict", title: "M", started: 1, profile: .genai)
        _ = try SyncDatabaseBridge.applyMeetings(SyncSnapshot(meetings: [remoteMeeting]), to: db)
        #expect(try db.meeting("m-strict")?.profile == "privat")
    }

    // MARK: 4. ParagraphMerge / diff3 Konvergenz + Revert

    @Test("ParagraphMerge hält einen bewussten Revert in einem sichtbaren Konflikt")
    func paragraphMergeRevertFlag() {
        let r = ParagraphMerge.merge(base: "10 €", a: "30 €", b: "10 €", labelA: "Mac", labelB: "iPhone",
                                     revertedA: false, revertedB: true)
        #expect(r.conflicts == 1)
        #expect(r.text.contains("30 €") && r.text.contains("10 €"))
    }

    @Test("Parallele Änderung gegen bewussten Revert: kein stiller Verlust, jede Reihenfolge konvergiert")
    func revertDoesNotLoseIntentionalRollback() throws {
        var mac = SyncReplica(device: "Mac#1"), phone = SyncReplica(device: "iPhone#2")
        try mac.put(.meetingNote, "n", oracleNotePayload("10 €"), profile: .privat)
        phone.apply(mac.takeBundle()!)
        try mac.put(.meetingNote, "n", oracleNotePayload("20 €"), profile: .privat)
        phone.apply(mac.takeBundle()!)
        // offline parallel: Mac 20 → 30, iPhone setzt 20 → 10 zurück
        try mac.put(.meetingNote, "n", oracleNotePayload("30 €"), profile: .privat)
        try phone.put(.meetingNote, "n", oracleNotePayload("10 €"), profile: .privat)
        let bm = mac.takeBundle()!, bp = phone.takeBundle()!
        var m1 = mac, p1 = phone
        m1.apply(bp); p1.apply(bm)
        let t1 = try oracleNoteText(m1), t2 = try oracleNoteText(p1)
        #expect(t1 == t2)
        #expect(t1.contains("30 €") && t1.contains("10 €"))
        #expect(t1.contains(ParagraphMerge.conflictStart("Mac")))
        #expect(m1.digest == p1.digest)
        // drittes Gerät spielt dieselben Bündel in unterschiedlicher Reihenfolge ein
        var thirdA = SyncReplica(device: "iPad#3"), thirdB = SyncReplica(device: "iPad#4")
        thirdA.apply(bm); thirdA.apply(bp)
        thirdB.apply(bp); thirdB.apply(bm)
        #expect(thirdA.digest == thirdB.digest)
        let tA = try oracleNoteText(thirdA), tB = try oracleNoteText(thirdB)
        #expect(tA == t1 && tB == t1)
        #expect(thirdA.digest == m1.digest)
    }
}
