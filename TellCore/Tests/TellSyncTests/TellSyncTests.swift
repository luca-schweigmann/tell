import CryptoKit
import Foundation
import Testing
@testable import TellCore
@testable import TellSync

private func tempDir() -> URL {
    URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tellsync-\(UUID().uuidString)", isDirectory: true)
}

private func notePayload(_ id: String, _ text: String) -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try! encoder.encode(SyncMeetingNote(id: id, meetingID: "meeting", title: "Besprechung", text: text, profile: .privat))
}

@Suite("TellSync: Zero-Knowledge-Umschlag")
struct SyncEnvelopeTests {
    static func bundle() -> ChangeBundle {
        var r = SyncReplica(device: "mac-studio-geheim")
        _ = try? r.put(.meetingNote, "meeting-7/n1", notePayload("meeting-7/n1", "Budget 50 Euro pro Stunde"), profile: .privat)
        _ = try? r.put(.glossaryTerm, "nordstern", Data("Nordstern".utf8))
        return r.takeBundle()!
    }

    @Test("Round-Trip über 12 Wörter (BIP39 → HKDF-SHA256 → AES-256-GCM): zweites Gerät öffnet mit denselben Wörtern")
    func roundTrip() throws {
        let k = SyncKey.random()
        let b = Self.bundle()
        let opened = try SyncEnvelope.open(try SyncEnvelope.seal(b, key: k), key: k)
        #expect(opened == b)
        let k2 = try SyncKey(phrase: k.phrase)
        #expect(k2 == k && k2.vaultID == k.vaultID)
        #expect(try SyncEnvelope.open(try SyncEnvelope.seal(b, key: k), key: k2) == b)
    }

    @Test("0 Klartext im Transport: weder Inhalt noch Geräte-ID, Eintrags-IDs, Profil oder Feldnamen")
    func noPlaintext() throws {
        let k = SyncKey.random()
        let blob = try SyncEnvelope.seal(Self.bundle(), key: k)
        for marker in ["Budget", "Nordstern", "nordstern", "mac-studio-geheim", "meeting-7", "privat", "glossaryTerm", "payload", "\"records\""] {
            #expect(blob.range(of: Data(marker.utf8)) == nil, "Klartext im Umschlag: \(marker)")
        }
        // gleiche Daten zweimal versiegelt ergeben verschiedene Blobs (zufällige Nonce und Bündel-ID)
        let second = try SyncEnvelope.seal(Self.bundle(), key: k)
        #expect(second != blob)
    }

    @Test("Tamper: ein gekipptes Bit in Chiffrat, Tag oder Kopf, fremder Schlüssel, fremder Tresor: alles abgelehnt")
    func tamper() throws {
        let k = SyncKey.random()
        let blob = try SyncEnvelope.seal(Self.bundle(), key: k)
        for i in [4, 10, 25, blob.count / 2, blob.count - 1] {
            var bad = blob; bad[i] ^= 0x01
            #expect(throws: SyncEnvelope.Failure.tampered) { try SyncEnvelope.open(bad, key: k) }
        }
        var magic = blob; magic[0] ^= 0x01
        #expect(throws: SyncEnvelope.Failure.malformed) { try SyncEnvelope.open(magic, key: k) }
        #expect(throws: SyncEnvelope.Failure.malformed) { try SyncEnvelope.open(blob.prefix(30), key: k) }
        #expect(throws: SyncEnvelope.Failure.tampered) { try SyncEnvelope.open(blob, key: SyncKey.random()) }
    }
}

@Suite("TellSync: Konflikte und Zusammenführen")
struct SyncMergeTests {
    @Test("Gleiche Notiz offline auf beiden Geräten im selben Absatz geändert: sichtbarer Konflikt statt LWW, jede Reihenfolge gleich")
    func concurrentEditConverges() throws {
        var mac = SyncReplica(device: "mac"), phone = SyncReplica(device: "phone")
        try mac.put(.meetingNote, "m1/n1", notePayload("m1/n1", "Budget 40"), profile: .privat)
        phone.merge(mac.takeBundle()!.records)
        // offline parallel: Mac ändert einmal, iPhone zweimal (höhere Version)
        try mac.put(.meetingNote, "m1/n1", notePayload("m1/n1", "Budget 45 (Mac)"), profile: .privat)
        try phone.put(.meetingNote, "m1/n1", notePayload("m1/n1", "Budget 50"), profile: .privat)
        try phone.put(.meetingNote, "m1/n1", notePayload("m1/n1", "Budget 50 Euro (iPhone)"), profile: .privat)
        // unabhängige Einträge auf beiden Seiten
        try mac.put(.glossaryTerm, "nordstern", Data("Nordstern".utf8))
        try phone.put(.glossaryTerm, "trailmap", Data("TrailMap".utf8))
        let fromMac = mac.takeBundle()!, fromPhone = phone.takeBundle()!
        // Reihenfolge A
        var a1 = mac, a2 = phone
        a1.apply(fromPhone); a2.apply(fromMac)
        // Reihenfolge B mit Duplikaten und vertauscht
        var b1 = SyncReplica(device: "neu")
        b1.apply(fromPhone); b1.apply(fromMac); b1.apply(fromPhone); b1.apply(fromMac)
        #expect(a1.digest == a2.digest && a2.digest == b1.digest)
        // kein stilles Überschreiben: beide Fassungen bleiben sichtbar (D-017 · S3)
        let merged = "[Konflikt: Version mac]\n\nBudget 45 (Mac)\n\n[Konflikt: Version phone]\n\nBudget 50 Euro (iPhone)\n\n[Konflikt: Ende]"
        #expect(a1.value(.meetingNote, "m1/n1") == notePayload("m1/n1", merged))
        #expect(a1.live(.glossaryTerm).count == 2)
    }

    @Test("Gleichstand der Version: Geräte-ID entscheidet deterministisch auf allen Geräten")
    func tieBreak() throws {
        var a = SyncReplica(device: "a-mac"), b = SyncReplica(device: "b-phone")
        try a.put(.snippet, "gruss", Data("Liebe Grüße".utf8))
        try b.put(.snippet, "gruss", Data("Beste Grüße".utf8))
        let ba = a.takeBundle()!, bb = b.takeBundle()!
        a.apply(bb); b.apply(ba)
        #expect(a.digest == b.digest && a.value(.snippet, "gruss") == Data("Beste Grüße".utf8))
    }

    @Test("Löschen ist ein Grabstein: späteres Löschen schlägt frühere Änderung, verspätetes altes Bündel belebt nichts wieder")
    func tombstones() throws {
        var a = SyncReplica(device: "a"), b = SyncReplica(device: "b")
        try a.put(.glossaryAlias, "pointe", Data("POINT".utf8))
        let old = a.takeBundle()!
        b.apply(old)
        b.delete(.glossaryAlias, "pointe")
        a.apply(b.takeBundle()!)
        #expect(a.value(.glossaryAlias, "pointe") == nil && a.records[.init(kind: .glossaryAlias, id: "pointe")]?.isDeleted == true)
        var c = SyncReplica(device: "c")
        c.apply(b.takeBundle() ?? ChangeBundle(id: "leer", device: "b", records: Array(b.records.values)))
        c.merge(old.records)   // verspätet
        #expect(c.value(.glossaryAlias, "pointe") == nil)
    }

    @Test("POINT und Kunde betreten keinen Transport, auch nicht über ein manipuliertes Bündel")
    func protectedNeverSync() throws {
        var r = SyncReplica(device: "mac")
        #expect(throws: SyncReplica.Refusal.protectedProfile) { try r.put(.meetingNote, "p/n1", Data("Gehalt".utf8), profile: .point) }
        #expect(throws: SyncReplica.Refusal.protectedProfile) { try r.put(.meetingNote, "k/n1", Data("Kunde".utf8), profile: .kunde) }
        #expect(r.takeBundle() == nil)
        let evil = SyncRecord(key: .init(kind: .meetingNote, id: "p/n2"), version: .init(counter: 99, device: "x"),
                              payload: Data("POINT-Inhalt".utf8), profile: .point, op: "x:99")
        #expect(r.merge([evil]) == 0 && r.value(.meetingNote, "p/n2") == nil)
    }

    @Test("Wörterbuch: paralleles Hinzufügen auf Mac und iPhone vereinigt sich, Löschen bleibt gelöscht")
    func glossaryMerge() throws {
        var mac = SyncReplica(device: "mac"), phone = SyncReplica(device: "phone")
        GlossarySync.record(LocalGlossaryData(terms: ["POINT", "Nordstern"], aliases: ["pointe": "POINT"]), into: &mac)
        phone.apply(mac.takeBundle()!)
        GlossarySync.record(LocalGlossaryData(terms: ["POINT", "Nordstern", "TrailMap"], aliases: ["pointe": "POINT"]), into: &mac)
        GlossarySync.record(LocalGlossaryData(terms: ["POINT", "Hermes"], aliases: ["pointe": "POINT", "atlas wort": "ATLAS"]), into: &phone)
        let bm = mac.takeBundle()!, bp = phone.takeBundle()!
        mac.apply(bp); phone.apply(bm)
        let g = GlossarySync.glossary(from: mac)
        #expect(mac.digest == phone.digest)
        #expect(g.terms == ["Hermes", "POINT", "TrailMap"])   // Nordstern auf dem iPhone gelöscht
        #expect(g.aliases == ["pointe": "POINT", "atlas wort": "ATLAS"])
    }
}

@Suite("TellSync: Transporte")
struct SyncTransportTests {
    @Test("Lokaler Ordner: Mac → Ordner → iPhone → Ordner → Mac, Dateien 0600 ohne Klartext, Manipulation gemeldet")
    func folderEndToEnd() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let t = FolderTransport(dir: dir), k = SyncKey.random()
        var mac = SyncReplica(device: "mac"), phone = SyncReplica(device: "phone")
        try mac.put(.meetingNote, "m1/n1", notePayload("m1/n1", "Hallenmiete bleibt gleich"), profile: .privat)
        let first = try SyncEngine.sync(&mac, via: t, key: k)
        #expect(first.sent == 1)
        let r1 = try SyncEngine.sync(&phone, via: t, key: k)
        #expect(r1.received == 1 && r1.changed == 1 && phone.value(.meetingNote, "m1/n1") == notePayload("m1/n1", "Hallenmiete bleibt gleich"))
        try phone.put(.meetingNote, "m1/n1", notePayload("m1/n1", "Hallenmiete steigt"), profile: .privat)
        _ = try SyncEngine.sync(&phone, via: t, key: k)
        _ = try SyncEngine.sync(&mac, via: t, key: k)
        #expect(mac.digest == phone.digest && mac.value(.meetingNote, "m1/n1") == notePayload("m1/n1", "Hallenmiete steigt"))
        // erneuter Abgleich: nichts Neues, nichts doppelt
        let again = try SyncEngine.sync(&mac, via: t, key: k)
        #expect(again == SyncEngine.Report())
        for f in try t.list() {
            let data = try Data(contentsOf: dir.appendingPathComponent(f))
            #expect(data.range(of: Data("Hallenmiete".utf8)) == nil && data.range(of: Data("phone".utf8)) == nil)
            let mode = (try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(f).path)[.posixPermissions] as? NSNumber)?.intValue
            #expect(mode == 0o600)
        }
        // ein manipulierter Blob wird gemeldet und nie gemischt
        var bad = try Data(contentsOf: dir.appendingPathComponent(try t.list()[0])); bad[bad.count - 3] ^= 0xFF
        let badName = SyncEngine.randomName()
        try t.upload(badName, bad)
        #expect(throws: SyncTransportError.invalidName) { try t.upload("0000manipuliert.tsb", bad) }
        var fresh = SyncReplica(device: "neu")
        let r = try SyncEngine.sync(&fresh, via: t, key: k)
        #expect(r.rejected == [badName] && fresh.digest == mac.digest)
    }

    @Test("Replikat-Zustand übersteht Neustart (Codable), Idempotenz bleibt erhalten")
    func replicaPersists() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let t = FolderTransport(dir: dir), k = SyncKey.random()
        var a = SyncReplica(device: "a"), b = SyncReplica(device: "b")
        try a.put(.snippet, "x", Data("1".utf8)); _ = try SyncEngine.sync(&a, via: t, key: k)
        _ = try SyncEngine.sync(&b, via: t, key: k)
        var restored = try JSONDecoder().decode(SyncReplica.self, from: try JSONEncoder().encode(b))
        let r = try SyncEngine.sync(&restored, via: t, key: k)
        #expect(r.received == 0 && restored.digest == b.digest)
    }
}
