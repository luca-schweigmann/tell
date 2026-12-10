import Foundation
import Testing
@testable import TellCore
@testable import TellSync

// D-017 · S4: Standard-Meetings laufen über tell.db ↔ TellSync (TSB1) zwischen Mac und iPhone; Lokal-Meetings (POINT,
// Kunde) liegen nur in tell-protected.db und erzeugen auf keinem Transport ein einziges Byte.

private func tempDir(_ tag: String) -> URL {
    URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tellsync-\(tag)-\(UUID().uuidString)", isDirectory: true)
}

private let probeMarker = "Lokal-Vertraulich-Marker-4711"

private func meeting(_ id: String, profile: String = "privat", title: String = "Vereinsabend", notes: [String: String]) -> TellDatabase.MeetingRecord {
    TellDatabase.MeetingRecord(
        id: id, title: title, started: 1_796_400_000.25, profile: profile, meta: #"{"endedAt":1796403600.5,"markers":[]}"#,
        segments: [.init(index: 0, start: 10, end: 18.5, speaker: "owner", text: "Hallenmiete bleibt bei 300 Euro."),
                   .init(index: 1, start: 20, end: 31.75, speaker: "system-A", text: "Wir starten am 12. Januar.")],
        notes: notes.map { .init(id: $0.key, text: $0.value) })
}

/// Alle Bytes im Transport-Ordner (rekursiv)
private func bytes(_ dir: URL) -> (files: Int, bytes: Int) {
    let urls = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey])?.compactMap { $0 as? URL } ?? []
    let sizes = urls.compactMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }
    return (sizes.count, sizes.reduce(0, +))
}

@Suite("TellSync: Standard-Meetings Mac ↔ iPhone, Lokal-Meetings 0 Bytes", .serialized)
struct MeetingSyncTests {
    @Test("Roundtrip: Meeting vom Mac kommt verlustfrei aufs iPhone, parallele Bearbeitung wird absatzweise zusammengeführt")
    func roundTrip() async throws {
        let root = tempDir("meet"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let transport = BYOStorageTransport(.folder(root.appendingPathComponent("byo")))
        let mac = try SyncDatabaseBridge.openStandard(in: root.appendingPathComponent("mac-data"))
        let phone = try SyncDatabaseBridge.openStandard(in: root.appendingPathComponent("phone-data"))
        let macStore = TellSyncStore(dir: root.appendingPathComponent("mac-sync"), device: "mac")
        let phoneStore = TellSyncStore(dir: root.appendingPathComponent("phone-sync"), device: "phone")
        try macStore.enable(key: key)
        try phoneStore.enable(key: try SyncKey(phrase: key.phrase))
        func sync(_ db: TellDatabase, _ store: TellSyncStore) async throws {
            try await SyncDatabaseBridge.sync(db: db, store: store, remotes: [("folder", transport)])
            #expect(try db.pendingChanges().isEmpty)
        }

        let original = meeting("m1", notes: ["n1": "Budget Halle\n\nStart Januar"])
        #expect(try mac.saveMeeting(original, updated: 1))
        try await sync(mac, macStore)
        try await sync(phone, phoneStore)
        #expect(try phone.meeting("m1") == original, "Titel, Start, Profil, Transkript, Notizen und Metadaten exakt")

        // gleichzeitig: Mac ändert Absatz 1 und den Titel, iPhone Absatz 2 und tippt eine neue Notiz
        var onMac = original
        onMac.title = "Vereinsabend Januar"
        onMac.notes = [.init(id: "n1", text: "Budget Halle 300 €\n\nStart Januar")]
        var onPhone = original
        onPhone.notes = [.init(id: "n1", text: "Budget Halle\n\nStart 12. Januar"), .init(id: "n2", text: "todo Flyer")]
        #expect(try mac.saveMeeting(onMac, updated: 2))
        #expect(try phone.saveMeeting(onPhone, updated: 2))
        try await sync(mac, macStore)
        try await sync(phone, phoneStore)
        try await sync(mac, macStore)
        let merged = try #require(try mac.meeting("m1"))
        #expect(merged.notes == [.init(id: "n1", text: "Budget Halle 300 €\n\nStart 12. Januar"), .init(id: "n2", text: "todo Flyer")])
        #expect(merged.title == "Vereinsabend Januar" && merged.segments == original.segments && merged.meta == original.meta)
        #expect(try phone.meeting("m1") == merged, "beide Geräte konvergieren")

        // Löschen auf dem iPhone kommt auf dem Mac an
        #expect(try phone.deleteMeeting("m1"))
        try await sync(phone, phoneStore)
        try await sync(mac, macStore)
        #expect(try mac.meeting("m1") == nil && mac.search("Hallenmiete").isEmpty)
    }

    @Test("Viele lange Meetings in einer Runde: Teile unter der Blob-Grenze, alles kommt an")
    func largeRoundSplits() throws {
        let root = tempDir("meet-large"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        var replica = SyncReplica(device: "mac")
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        let words = String(repeating: "Hallenbelegung Kursplanung Woche ", count: 30)
        for i in 0..<12 {
            let m = SyncMeeting(id: "m\(i)", title: "Meeting \(i)", started: Double(i), profile: .privat,
                                segments: (0..<700).map { .init(index: $0, start: Double($0 * 10), end: Double($0 * 10 + 9), text: "\($0) \(words)") })
            try replica.put(.meeting, m.id, try enc.encode(m), profile: .privat)
        }
        let mirror = FolderTransport(dir: root.appendingPathComponent("blobs"))
        #expect(try SyncEngine.send(&replica, via: mirror, key: key) == 12)
        let names = try mirror.names()
        #expect(names.count >= 2, "eine Runde über 8 MiB muss geteilt werden")
        var phone = SyncReplica(device: "phone")
        for n in names {
            let blob = try mirror.read(n)
            #expect(blob.count <= SyncBlobName.maxBytes)
            phone.apply(try SyncEnvelope.open(blob, key: key))
        }
        #expect(phone.live(.meeting).count == 12 && phone.digest == replica.digest)
        #expect(try SyncEngine.send(&replica, via: mirror, key: key) == 0, "nichts doppelt")
    }

    @Test("Lokal (POINT/Kunde): nur tell-protected.db, 0 Bytes auf dem Transport, Brücke und Sync-Kontext verweigern die Datei")
    func lokalZeroBytes() async throws {
        let root = tempDir("meet-lokal"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let byo = root.appendingPathComponent("byo")
        let transport = BYOStorageTransport(.folder(byo))
        let data = root.appendingPathComponent("mac-data")
        let mac = try SyncDatabaseBridge.openStandard(in: data)
        let store = TellSyncStore(dir: root.appendingPathComponent("mac-sync"), device: "mac")
        try store.enable(key: key)
        #expect(try mac.saveMeeting(meeting("frei", notes: ["n1": "Standard"]), updated: 1))
        try await SyncDatabaseBridge.sync(db: mac, store: store, remotes: [("folder", transport)])
        let before = bytes(byo)
        #expect(before.files > 0)

        // POINT- und Kunde-Meeting: tell.db nimmt sie nicht, sie liegen in tell-protected.db (außerhalb des Sync-Kontexts)
        for p in ["point", "kunde"] {
            #expect(throws: TellDatabase.Failure.protectedProfile(p)) { try mac.saveMeeting(meeting("lokal-\(p)", profile: p, notes: ["n": probeMarker]), updated: 2) }
        }
        let prot = try TellDatabase.open(.protected, in: data)
        #expect(try prot.saveMeeting(meeting("lokal-point", profile: "point", title: probeMarker, notes: ["n": probeMarker]), updated: 2))
        #expect(try prot.saveMeeting(meeting("lokal-kunde", profile: "kunde", notes: ["n": probeMarker]), updated: 2))
        let protectedBytes = try Data(contentsOf: prot.url)

        let round = try await SyncDatabaseBridge.sync(db: mac, store: store, remotes: [("folder", transport)])
        #expect(round.report.sent == 0 && round.staged.changed == 0)
        let after = bytes(byo)
        #expect(after.files == before.files && after.bytes == before.bytes, "Lokal-Meeting hat \(after.bytes - before.bytes) Bytes auf den Transport gebracht")
        #expect(try Data(contentsOf: prot.url) == protectedBytes)
        for f in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!.compactMap({ $0 as? URL })
        where !f.resolvingSymlinksInPath().path.hasPrefix(data.resolvingSymlinksInPath().path) {
            #expect((try? Data(contentsOf: f))?.range(of: Data(probeMarker.utf8)) == nil, "Klartext in \(f.lastPathComponent)")
        }

        // die Brücke nimmt die geschützte Datei nicht an, im Sync-Kontext lässt sie sich nicht öffnen
        #expect(throws: SyncDatabaseBridge.Failure.protectedDatabase) { try SyncDatabaseBridge.meetings(of: prot) }
        #expect(throws: SyncDatabaseBridge.Failure.protectedDatabase) { try SyncDatabaseBridge.applyMeetings(SyncSnapshot(), to: prot) }
        TellDatabase.$syncEngineContext.withValue(true) {
            #expect(throws: TellDatabase.Failure.protectedFromSync) { try TellDatabase.open(.protected, in: data) }
        }

        // auch ein manipulierter Aufrufer bringt kein Lokal-Meeting ins Replikat
        var forged = try SyncDatabaseBridge.snapshot(of: mac)
        forged.meetings.append(SyncMeeting(id: "lokal-point", title: probeMarker, started: 1, profile: .point))
        forged.notes.append(SyncMeetingNote(id: "lokal-point/n", meetingID: "lokal-point", title: probeMarker, text: probeMarker, profile: .point))
        let staged = try store.stage(local: forged, includesMeetings: true)
        #expect(staged.staged.refused == 2 && staged.report.sent == 0)
        #expect(bytes(byo) == after)
    }
}
