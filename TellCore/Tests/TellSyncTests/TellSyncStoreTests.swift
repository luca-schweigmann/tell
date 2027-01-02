import CryptoKit
import Foundation
import Network
import Testing
@testable import TellCore
@testable import TellSync

private func tempDir(_ tag: String = "store") -> URL {
    URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tellsync-\(tag)-\(UUID().uuidString)", isDirectory: true)
}

private func mode(_ url: URL) -> Int? {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
}

/// Alles, was nie im Klartext in Spiegel, Ordner, Replikat-Datei oder Leitung stehen darf
private let secrets = ["Nordstern", "nordstern", "Kalender-Link", "cal.com", "Hallenmiete", "mac-geraet", "phone-geraet", "meeting-7"]
private let protectedText = ["Gehaltsliste POINT", "Kundenvertrag Nord"]

private func contains(_ data: Data, _ s: String) -> Bool { data.range(of: Data(s.utf8)) != nil }

private func sample() -> SyncSnapshot {
    SyncSnapshot(
        glossary: LocalGlossaryData(terms: ["Nordstern", "GraphQL"], aliases: ["nord stern": "Nordstern"]),
        snippets: [SyncSnippet(id: "s1", trigger: "Kalender-Link", text: "https://cal.com/luca/30min", updated: 1)],
        notes: [
            SyncMeetingNote(id: "meeting-7/n1", meetingID: "meeting-7", title: "Vereinsabend", text: "Hallenmiete bleibt gleich", profile: .privat),
            SyncMeetingNote(id: "p/1", meetingID: "p", title: "POINT intern", text: "Gehaltsliste POINT", profile: .point),
            SyncMeetingNote(id: "k/1", meetingID: "k", title: "Kunde", text: "Kundenvertrag Nord", profile: .kunde),
        ])
}

/// Ein voller Durchgang gegen einen BYO-Ordner (ersetzt den früheren iCloud-Drive-Ordner)
@discardableResult
private func roundTrip(_ store: TellSyncStore, _ local: SyncSnapshot, _ folder: FolderSyncTransport,
                       apply: (SyncSnapshot) throws -> Void = { _ in }) async throws -> (round: TellSyncStore.Round, copied: SyncReplicator.Copied) {
    let r = try await store.sync(local: local, remotes: [("folder", folder)], apply: apply)
    return (r.round, r.copied[0])
}

private func allFiles(_ dir: URL) -> [URL] {
    (FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
        .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
}

@Suite("TellSyncStore: persistenter Replikat-Speicher")
struct TellSyncStoreTests {
    @Test("Aus bis aktiviert: ohne Schlüssel kein Abgleich, keine Dateien")
    func offByDefault() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = TellSyncStore(dir: dir, device: "mac-geraet")
        #expect(!s.isEnabled)
        #expect(throws: TellSyncStore.Failure.notEnabled) { try s.commit(local: sample(), apply: { _ in }) }
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test("BYO-Ordner Mac ↔ iPhone: Kopplung über 12 Wörter; Wörterbuch, Snippets, private Notiz kommen an; POINT/Kunde nie")
    func folderRoundTrip() async throws {
        let root = tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let cloud = FolderSyncTransport(dir: root.appendingPathComponent("byo/Tell Sync"))
        let key = SyncKey.random()
        let mac = TellSyncStore(dir: root.appendingPathComponent("mac"), device: "mac-geraet")
        let phone = TellSyncStore(dir: root.appendingPathComponent("phone"), device: "phone-geraet")
        try mac.enable(key: key)
        // zweites Gerät koppelt mit den 12 Wörtern; ein vertauschtes Wort scheitert an der Prüfsumme
        try phone.enable(key: try SyncKey(phrase: key.phrase))
        // Vier Prüfbits erkennen nicht jeden Tausch. Dieser feste BIP39-Vektor scheitert sicher.
        var swapped = try SyncKey(rootData: Data(count: SyncKey.rootBytes)).words
        swapped.swapAt(0, 11)
        #expect(throws: SyncKey.Failure.checksum) { try SyncKey(words: swapped) }

        let (m1, c1) = try await roundTrip(mac, sample(), cloud)
        #expect(m1.staged.refused == 2 && c1.pushed == 1)
        let (p1, c2) = try await roundTrip(phone, SyncSnapshot(), cloud)
        #expect(c2.pulled == 1)
        #expect(p1.snapshot.glossary.terms == ["GraphQL", "Nordstern"] && p1.snapshot.glossary.aliases == ["nord stern": "Nordstern"])
        #expect(p1.snapshot.snippets.map(\.trigger) == ["Kalender-Link"])
        #expect(p1.snapshot.notes.map(\.id) == ["meeting-7/n1"])

        // iPhone ändert, Mac holt ab: beide gleich
        var phoneLocal = p1.snapshot
        phoneLocal.glossary.terms.append("TrailMap")
        phoneLocal.snippets = []
        try await roundTrip(phone, phoneLocal, cloud)
        let (m2, _) = try await roundTrip(mac, m1.snapshot, cloud)
        #expect(m2.snapshot.glossary.terms == ["GraphQL", "Nordstern", "TrailMap"] && m2.snapshot.snippets.isEmpty)
        let (p2, _) = try await roundTrip(phone, phoneLocal, cloud)
        #expect(p2.snapshot == m2.snapshot)

        // harte Invariante: kein Byte Klartext und nichts Geschütztes in Ordner, Spiegeln, Replikaten; alles 0600
        for f in allFiles(root) {
            let d = try Data(contentsOf: f)
            for m in secrets + protectedText { #expect(!contains(d, m), "Klartext \(m) in \(f.lastPathComponent)") }
            #expect(mode(f) == 0o600, "\(f.lastPathComponent) nicht 0600")
        }
        // auch entschlüsselt: kein Bündel enthält je POINT/Kunde
        for name in try mac.blobs.list() {
            let b = try SyncEnvelope.open(try mac.blobs.download(name), key: key)
            for r in b.records { #expect(SyncReplica.isSyncable(r.profile)) }
            for r in b.records { if let p = r.payload { for t in protectedText { #expect(!contains(p, t)) } } }
        }
    }

    @Test("Replikat übersteht Neustart; beschädigte oder manipulierte Replikat-Datei wird aus dem Spiegel neu aufgebaut")
    func corruptionRecovery() throws {
        let root = tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let a = TellSyncStore(dir: root.appendingPathComponent("a"), device: "a")
        try a.enable(key: key)
        let first = try a.commit(local: sample(), apply: { _ in })
        let reopened = TellSyncStore(dir: root.appendingPathComponent("a"), device: "a")
        let again = try reopened.commit(local: first.snapshot, apply: { _ in })
        #expect(!again.recovered && again.staged.changed == 0 && again.snapshot == first.snapshot)

        // ein gekipptes Bit → Tag falsch → frisches Replikat, Spiegel liefert alles wieder
        var bytes = try Data(contentsOf: a.replicaURL); bytes[bytes.count / 2] ^= 0x01
        try bytes.write(to: a.replicaURL)
        let healed = try a.commit(local: first.snapshot, apply: { _ in })
        #expect(healed.recovered && healed.snapshot == first.snapshot)
        // Müll statt Datei
        try Data("kaputt".utf8).write(to: a.replicaURL)
        #expect(try a.commit(local: first.snapshot, apply: { _ in }).recovered)
        // fremdes Gerät darf die Replikat-Datei nicht übernehmen (AAD = Geräte-ID)
        let b = TellSyncStore(dir: root.appendingPathComponent("a"), device: "b")
        #expect(b.loadReplica(key: key).recovered)
        #expect(mode(a.keyURL) == 0o600 && mode(a.replicaURL) == 0o600)
    }

    @Test("Backup: der Tresorschlüssel bleibt nach jedem Schreibweg auf diesem Gerät, der Ordner selbst nicht")
    func keyStaysOutOfBackup() throws {
        let root = tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        func excluded(_ url: URL) throws -> Bool? {
            try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        }
        let store = TellSyncStore(dir: root, device: "mac")
        let key = SyncKey.random()
        try store.enable(key: key)
        #expect(try excluded(store.keyURL) == true, "erstes Koppeln")
        try store.enable(key: key)
        #expect(try excluded(store.keyURL) == true, "gleicher Schlüssel erneut")
        try store.enable(key: .random())
        #expect(try excluded(store.keyURL) == true, "anderer Tresor")
        try store.rotateKey()
        #expect(try excluded(store.keyURL) == true, "Schlüssel erneuert")
        // `sharing.json` daneben trägt die Datenschutz-Sperren und muss eine Wiederherstellung überstehen.
        #expect(try excluded(root) == false)
        #expect(mode(store.keyURL) == 0o600)
    }

    @Test("Backup: die Kennung sitzt auf der leeren Datei, bevor ein Schlüsselbyte geschrieben wird")
    func keyBytesFollowTheBackupFlag() throws {
        let root = tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("sync.key")
        var sizes: [Int?] = []
        try TellSyncStore.atomicWrite(Data("schlüssel".utf8), to: url, excludedFromBackup: true) {
            sizes.append(try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            try BackupExclusion.require(on: $0)
        }
        #expect(sizes == [0])
        #expect(try Data(contentsOf: url) == Data("schlüssel".utf8))
    }

    #if os(macOS)
    @Test("Backup: lässt sich die Kennung nicht setzen, bleibt der alte Schlüssel und kein Byte des neuen liegt herum")
    func keyIsNotWrittenWhenTheBackupFlagFails() throws {
        let root = tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let store = TellSyncStore(dir: root, device: "mac")
        let old = SyncKey.random(), new = SyncKey.random()
        try store.enable(key: old)
        // Echte Ablehnung: Neue Dateien im Ordner erben das Verbot, erweiterte Attribute zu schreiben.
        let acl = try Process.run(URL(fileURLWithPath: "/bin/chmod"), arguments: ["+a", "everyone deny writeextattr,file_inherit", root.path])
        acl.waitUntilExit()
        #expect(acl.terminationStatus == 0)

        #expect(throws: (any Error).self) { try store.enable(key: new) }
        #expect(throws: (any Error).self) { try store.enable(key: old) }

        #expect(store.key()?.rootData == old.rootData)
        let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
        #expect(!files.contains { $0.pathExtension == "tmp" }, "\(files.map(\.lastPathComponent))")
        #expect(!files.contains { (try? Data(contentsOf: $0)) == new.rootData })
    }
    #endif

    @Test("Tamper und fremde Dateien im BYO-Ordner: falscher Name, Pfad, zu groß, manipuliert, fremder Tresor")
    func folderHostileFiles() async throws {
        let root = tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let cloud = FolderSyncTransport(dir: root.appendingPathComponent("cloud"))
        let a = TellSyncStore(dir: root.appendingPathComponent("a"), device: "a")
        try a.enable(key: key)
        try await roundTrip(a, sample(), cloud)
        let good = try cloud.list()[0]
        var bad = try cloud.download(good); bad[bad.count - 2] ^= 0xFF
        let fm = FileManager.default
        try bad.write(to: cloud.dir.appendingPathComponent(String(repeating: "a", count: 32) + ".tsb"))
        try SyncEnvelope.seal(ChangeBundle(id: "x", device: "fremd", records: []), key: SyncKey.random())
            .write(to: cloud.dir.appendingPathComponent(String(repeating: "b", count: 32) + ".tsb"))
        try Data(count: SyncBlobName.maxBytes + 1).write(to: cloud.dir.appendingPathComponent(String(repeating: "c", count: 32) + ".tsb"))
        try Data("x".utf8).write(to: cloud.dir.appendingPathComponent("../evil.tsb"))
        try Data("x".utf8).write(to: cloud.dir.appendingPathComponent("notiz.txt"))
        fm.createFile(atPath: cloud.dir.appendingPathComponent("." + String(repeating: "d", count: 32) + ".tsb.icloud").path, contents: Data())
        #expect(throws: FolderSyncTransport.Failure.invalidName) { try cloud.upload("../x.tsb", Data()) }
        #expect(throws: FolderSyncTransport.Failure.invalidName) { try cloud.download("../evil.tsb") }

        let b = TellSyncStore(dir: root.appendingPathComponent("b"), device: "b")
        try b.enable(key: key)
        let (round, copied) = try await roundTrip(b, SyncSnapshot(), cloud)
        #expect(copied.pulled == 1 && copied.rejected == 3)
        #expect(round.report.rejected.isEmpty && round.snapshot.notes.map(\.id) == ["meeting-7/n1"])
        #expect(try b.blobs.list() == [good])
    }

    @Test("Manipulierter Sender schleust POINT-Notiz ein: wird beim Mischen verworfen und nie exportiert")
    func injectedProtectedNote() throws {
        let root = tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let s = TellSyncStore(dir: root, device: "mac")
        try s.enable(key: key)
        let note = SyncMeetingNote(id: "p/9", meetingID: "p", title: "x", text: "Gehaltsliste POINT", profile: .point)
        let rec = SyncRecord(key: .init(kind: .meetingNote, id: "p/9"), version: SyncVersion(counter: 99, device: "boese"),
                             payload: try JSONEncoder().encode(note), profile: .point, op: "boese:99")
        // auch ein falsch deklariertes Profil im Eintrag hilft nicht: Notiz selbst trägt POINT
        let lie = SyncRecord(key: .init(kind: .meetingNote, id: "p/10"), version: SyncVersion(counter: 99, device: "boese"),
                             payload: try JSONEncoder().encode(note), profile: .privat, op: "boese:100")
        try s.blobs.upload(SyncEngine.randomName(), try SyncEnvelope.seal(ChangeBundle(id: "evil", device: "boese", records: [rec, lie]), key: key))
        let r = try s.commit(local: SyncSnapshot(), apply: { _ in })
        #expect(r.snapshot.notes.isEmpty)
    }

    @Test("Wörterbuch anwenden: lokale Schreibvariante mit gleicher ID bleibt, Löschung von drüben greift")
    func glossaryApply() {
        let merged = LocalGlossaryData(terms: ["GraphQL"], aliases: ["graph ql": "GraphQL"])
        let local = LocalGlossaryData(terms: ["GraphQL", "Graphql", "Supabase"], aliases: [:])
        #expect(GlossarySync.applying(merged, onto: local) == LocalGlossaryData(terms: ["GraphQL", "Graphql"], aliases: ["graph ql": "GraphQL"]))
    }

    @Test("QR-Kopplung: tell-sync://v1/<12 Wörter>, gleicher Tresor; kaputte URI abgelehnt")
    func pairingURI() throws {
        let k = SyncKey.random()
        let uri = SyncPairing(key: k).uri
        #expect(uri.hasPrefix("tell-sync://v1/") && uri.dropFirst("tell-sync://v1/".count).split(separator: "-").count == 12)
        #expect(try SyncPairing(uri: uri).key.vaultID == k.vaultID)
        #expect(throws: SyncKey.Failure.self) { try SyncPairing(uri: "tell-sync://v1/zu-kurz") }
        #expect(SyncBlobName.isValid(SyncEngine.randomName()) && !SyncBlobName.isValid("../" + SyncEngine.randomName()))
    }

    @Test("Tresor wechseln setzt Replikat und Spiegel zurück; Ausschalten löscht Schlüssel, Replikat und Spiegel")
    func enableDisable() throws {
        let root = tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let s = TellSyncStore(dir: root, device: "mac")
        try s.enable(key: SyncKey.random())
        _ = try s.commit(local: sample(), apply: { _ in })
        #expect(try s.blobs.list().count == 1)
        try s.enable(key: SyncKey.random())
        #expect(try s.blobs.list().isEmpty)
        s.disable()
        #expect(!s.isEnabled && !FileManager.default.fileExists(atPath: s.replicaURL.path) && !FileManager.default.fileExists(atPath: s.blobs.dir.path))
    }

    @Test("Tresorwechsel ist atomar: scheitert das Schreiben des neuen Schlüssels, bleiben alter Schlüssel, Replikat, Spiegel und Transport-Stand")
    func enableIsAtomicWhenKeyWriteFails() throws {
        let root = tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let s = TellSyncStore(dir: root, device: "iphone")
        let old = SyncKey.random()
        try s.enable(key: old)
        _ = try s.commit(local: sample(), apply: { _ in })
        try FileManager.default.createDirectory(at: s.remotesDir, withIntermediateDirectories: true)
        try Data("{\"cursor\":\"7\"}".utf8).write(to: s.remotesDir.appendingPathComponent("relay.json"))
        let blobsBefore = try s.blobs.list().sorted()
        let replicaBefore = try Data(contentsOf: s.replicaURL)

        struct DiskFull: Error {}
        s.willWriteNewVaultKey = { throw DiskFull() }
        #expect(throws: DiskFull.self) { try s.enable(key: SyncKey.random()) }
        #expect(s.key()?.vaultID == old.vaultID)
        #expect(try s.blobs.list().sorted() == blobsBefore)
        #expect(try Data(contentsOf: s.replicaURL) == replicaBefore)
        #expect(FileManager.default.fileExists(atPath: s.remotesDir.appendingPathComponent("relay.json").path))
        #expect(s.loadReplica(key: old).recovered == false)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".retired-") }
        #expect(leftovers.isEmpty)

        // Danach klappt der Wechsel und räumt den alten Stand vollständig weg.
        s.willWriteNewVaultKey = nil
        let new = SyncKey.random()
        try s.enable(key: new)
        #expect(s.key()?.vaultID == new.vaultID)
        #expect(try s.blobs.list().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: s.replicaURL.path))
        #expect(!FileManager.default.fileExists(atPath: s.remotesDir.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".retired-") }.isEmpty)
    }

    @Test("Scheitert ein Rück-Rename beim Rollback, bleibt die Sicherung; die nächste Nutzung holt den alten Stand zurück")
    func enableRollbackKeepsRetiredWhenMoveBackFails() throws {
        let root = tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let s = TellSyncStore(dir: root, device: "iphone")
        let old = SyncKey.random()
        try s.enable(key: old)
        _ = try s.commit(local: sample(), apply: { _ in })
        let blobsBefore = try s.blobs.list().sorted()
        let replicaBefore = try Data(contentsOf: s.replicaURL)
        func retiredDirs() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(TellSyncStore.retiredPrefix) }
        }

        // Volle Platte beim Schlüssel, und an der Stelle des Spiegels liegt inzwischen etwas: der Rück-Rename scheitert.
        struct DiskFull: Error {}
        s.willWriteNewVaultKey = {
            try FileManager.default.createDirectory(at: s.blobs.dir, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: s.blobs.dir.appendingPathComponent("occupant"))
            throw DiskFull()
        }
        #expect(throws: DiskFull.self) { try s.enable(key: SyncKey.random()) }
        s.willWriteNewVaultKey = nil
        #expect(s.key()?.vaultID == old.vaultID)
        #expect(try retiredDirs().count == 1, "die Sicherung mit dem alten Spiegel wird nie blind gelöscht")
        #expect(try Data(contentsOf: s.replicaURL) == replicaBefore, "was zurück konnte, ist zurück")

        // Der Platz wird frei: die nächste Tresornutzung holt den alten Spiegel zurück und räumt die Sicherung weg.
        try FileManager.default.removeItem(at: s.blobs.dir)
        _ = try s.stage(local: sample())
        #expect(try retiredDirs().isEmpty)
        #expect(Set(blobsBefore).isSubset(of: Set(try s.blobs.list())))
    }

    @Test("Ungeklärte Tresor-Wiederherstellung sperrt stage, commit, replicate, rotateKey und enable; nichts überschreibt den alten Platz")
    func unresolvedVaultChangeBlocksVaultUse() async throws {
        let root = tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let s = TellSyncStore(dir: root, device: "iphone")
        let old = SyncKey.random()
        try s.enable(key: old)
        _ = try s.commit(local: sample(), apply: { _ in })
        let blobsBefore = try s.blobs.list().sorted()
        func retiredDirs() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(TellSyncStore.retiredPrefix) }
        }

        // Rück-Rename des Spiegels scheitert (Platz belegt): die Sicherung bleibt ungeklärt liegen.
        struct DiskFull: Error {}
        s.willWriteNewVaultKey = {
            try FileManager.default.createDirectory(at: s.blobs.dir, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: s.blobs.dir.appendingPathComponent("occupant"))
            throw DiskFull()
        }
        #expect(throws: DiskFull.self) { try s.enable(key: SyncKey.random()) }
        s.willWriteNewVaultKey = nil
        #expect(try retiredDirs().count == 1)
        let replicaBefore = try Data(contentsOf: s.replicaURL)

        for store in [s, TellSyncStore(dir: root, device: "iphone")] {
            #expect(throws: TellSyncStore.Failure.vaultChangeUnresolved) { try store.stage(local: sample()) }
            #expect(throws: TellSyncStore.Failure.vaultChangeUnresolved) { try store.commit(local: sample(), apply: { _ in }) }
            #expect(throws: TellSyncStore.Failure.vaultChangeUnresolved) { try store.rotateKey() }
            #expect(throws: TellSyncStore.Failure.vaultChangeUnresolved) { try store.enable(key: SyncKey.random()) }
            await #expect(throws: TellSyncStore.Failure.vaultChangeUnresolved) {
                try await store.replicate(with: FolderSyncTransport(dir: root.appendingPathComponent("cloud")), id: "relay")
            }
        }
        #expect(s.key()?.vaultID == old.vaultID)
        #expect(try Data(contentsOf: s.replicaURL) == replicaBefore, "kein neues Replikat über dem alten Platz")
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.blobs.dir.path) == ["occupant"], "kein neuer Blob über dem alten Spiegel")
        let kept = try FolderTransport(dir: root.appendingPathComponent(try retiredDirs()[0]).appendingPathComponent("blobs"))
        #expect(try kept.list().sorted() == blobsBefore, "der alte Spiegel bleibt in der Sicherung")

        // Ausschalten räumt auch den ungeklärten Wechsel weg; danach geht Sync wieder.
        s.disable()
        #expect(try retiredDirs().isEmpty)
        try s.enable(key: SyncKey.random())
        _ = try s.stage(local: sample())
    }

    @Test("Prozessabbruch mitten im Tresorwechsel: aufgelöst nach dem tatsächlich aktiven Schlüssel")
    func interruptedVaultChangeSettlesByActiveKey() throws {
        let fm = FileManager.default
        for crash in ["vorNeuemSchlüssel", "nachNeuemSchlüssel", "schlüsselUnlesbar", "ohneHerkunft"] {
            let root = tempDir(); defer { try? fm.removeItem(at: root) }
            let s = TellSyncStore(dir: root, device: "iphone")
            let old = SyncKey.random()
            try s.enable(key: old)
            _ = try s.commit(local: sample(), apply: { _ in })
            try fm.createDirectory(at: s.remotesDir, withIntermediateDirectories: true)
            try Data("{\"cursor\":\"7\"}".utf8).write(to: s.remotesDir.appendingPathComponent("relay.json"))
            let blobsBefore = try s.blobs.list().sorted()
            let replicaBefore = try Data(contentsOf: s.replicaURL)

            // Was `enable` bis zum Abbruch getan hat: alles beiseitegelegt, mit Herkunft.
            let retired = root.appendingPathComponent("\(TellSyncStore.retiredPrefix)\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: retired, withIntermediateDirectories: true)
            if crash != "ohneHerkunft" {
                try Data(old.vaultID.utf8).write(to: retired.appendingPathComponent(TellSyncStore.retiredOwnerFile))
            }
            for u in [s.replicaURL, s.blobs.dir, s.remotesDir] {
                try fm.moveItem(at: u, to: retired.appendingPathComponent(u.lastPathComponent))
            }
            let new = SyncKey.random()
            switch crash {
            case "nachNeuemSchlüssel": try new.rootData.write(to: s.keyURL)
            case "schlüsselUnlesbar": try Data("kaputt".utf8).write(to: s.keyURL)
            default: break
            }

            let relaunched = TellSyncStore(dir: root, device: "iphone")
            let retiredLeft = fm.fileExists(atPath: retired.path)
            switch crash {
            case "vorNeuemSchlüssel":
                #expect(!retiredLeft, Comment(rawValue: crash))
                #expect(relaunched.key()?.vaultID == old.vaultID)
                #expect(try relaunched.blobs.list().sorted() == blobsBefore)
                #expect(try Data(contentsOf: relaunched.replicaURL) == replicaBefore)
                #expect(relaunched.loadReplica(key: old).recovered == false)
                #expect(try Data(contentsOf: relaunched.remotesDir.appendingPathComponent("relay.json")) == Data("{\"cursor\":\"7\"}".utf8))
            case "nachNeuemSchlüssel":
                #expect(!retiredLeft, Comment(rawValue: crash))
                #expect(relaunched.key()?.vaultID == new.vaultID)
                #expect(!fm.fileExists(atPath: relaunched.replicaURL.path))
                #expect(!fm.fileExists(atPath: relaunched.blobs.dir.path))
            default:
                // Unlesbarer Schlüssel oder unbekannte Herkunft: nichts wird gelöscht oder verschoben.
                #expect(retiredLeft, Comment(rawValue: crash))
                #expect(try FolderTransport(dir: retired.appendingPathComponent("blobs")).list().sorted() == blobsBefore)
            }
            if crash == "schlüsselUnlesbar" {
                #expect(throws: TellSyncStore.Failure.unreadableKey) { try relaunched.activeKey() }
            } else {
                #expect(try relaunched.activeKey() != nil)
            }
        }
    }

    /// Legt den Stand von `s` beiseite wie ein abgebrochenes `enable` (vor dem neuen Schlüssel), mit `owner` als Herkunft.
    private func retireLikeInterruptedEnable(_ s: TellSyncStore, root: URL, owner: Data) throws -> URL {
        let fm = FileManager.default
        let retired = root.appendingPathComponent("\(TellSyncStore.retiredPrefix)\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: retired, withIntermediateDirectories: true)
        try owner.write(to: retired.appendingPathComponent(TellSyncStore.retiredOwnerFile))
        for u in [s.replicaURL, s.blobs.dir] {
            try fm.moveItem(at: u, to: retired.appendingPathComponent(u.lastPathComponent))
        }
        return retired
    }

    @Test("Tresorverzeichnis unlesbar (EACCES): vaultChangeUnresolved statt Weiterlaufen über einer möglichen Sicherung")
    func unreadableVaultDirectoryBlocksVaultUse() throws {
        let fm = FileManager.default
        let root = tempDir(); defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path); try? fm.removeItem(at: root) }
        let s = TellSyncStore(dir: root, device: "iphone")
        let old = SyncKey.random()
        try s.enable(key: old)
        _ = try s.commit(local: sample(), apply: { _ in })
        let blobsBefore = try s.blobs.list().sorted()
        let retired = try retireLikeInterruptedEnable(s, root: root, owner: Data(old.vaultID.utf8))

        // Ohne Leserecht (Pfade bleiben erreichbar): die Auflistung scheitert mit EACCES.
        try fm.setAttributes([.posixPermissions: 0o300], ofItemAtPath: root.path)
        #expect(throws: TellSyncStore.Failure.vaultChangeUnresolved) { try s.stage(local: sample()) }
        #expect(throws: TellSyncStore.Failure.vaultChangeUnresolved) { try s.commit(local: sample(), apply: { _ in }) }
        #expect(!fm.fileExists(atPath: s.replicaURL.path), "kein neues Replikat über dem Platz des alten")
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        #expect(fm.fileExists(atPath: retired.path))

        // Wieder lesbar: die Sicherung kommt zurück.
        _ = try s.stage(local: sample())
        #expect(!fm.fileExists(atPath: retired.path))
        #expect(Set(blobsBefore).isSubset(of: Set(try s.blobs.list())))

        // Ein fehlendes Verzeichnis (ENOENT) zählt weiter als leer.
        let missing = TellSyncStore(dir: root.appendingPathComponent("nie-angelegt"), device: "iphone")
        try missing.enable(key: SyncKey.random())
    }

    @Test("owner mit ungültigem UTF-8 oder ungültiger Tresor-ID: Sicherung bleibt, vaultChangeUnresolved")
    func invalidRetiredOwnerKeepsBackup() throws {
        let fm = FileManager.default
        let invalid: [(String, Data)] = [
            ("ungültigesUTF8", Data([0xFF, 0xFE, 0x61])),
            ("freierText", Data("kaputt".utf8)),
            ("großeHex", Data(String(repeating: "AB", count: 16).utf8)),
            ("zuKurz", Data(String(repeating: "a", count: 31).utf8)),
            ("mitZeilenende", Data((String(repeating: "a", count: 32) + "\n").utf8)),
        ]
        for (name, owner) in invalid {
            let root = tempDir(); defer { try? fm.removeItem(at: root) }
            let s = TellSyncStore(dir: root, device: "iphone")
            try s.enable(key: SyncKey.random())
            _ = try s.commit(local: sample(), apply: { _ in })
            let blobsBefore = try s.blobs.list().sorted()
            let retired = try retireLikeInterruptedEnable(s, root: root, owner: owner)

            let relaunched = TellSyncStore(dir: root, device: "iphone")
            #expect(fm.fileExists(atPath: retired.path), Comment(rawValue: name))
            #expect(throws: TellSyncStore.Failure.vaultChangeUnresolved) { try relaunched.stage(local: sample()) }
            #expect(throws: TellSyncStore.Failure.vaultChangeUnresolved) { try relaunched.enable(key: SyncKey.random()) }
            #expect(fm.fileExists(atPath: retired.path), Comment(rawValue: name))
            #expect(try FolderTransport(dir: retired.appendingPathComponent("blobs")).list().sorted() == blobsBefore)
        }
        #expect(TellSyncStore.isRetiredOwner(""), "leer: neuer Tresor ohne vorherigen Schlüssel")
        #expect(TellSyncStore.isRetiredOwner(SyncKey.random().vaultID))
    }

    @Test("Disable und wieder Enable mit demselben Tresor: Lamport-Uhr übernimmt Altstand, neue Änderungen kommen bei B an")
    func disableReenableSameVaultPropagatesEdits() async throws {
        let root = tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let cloud = FolderSyncTransport(dir: root.appendingPathComponent("cloud"))
        let a = TellSyncStore(dir: root.appendingPathComponent("a"), device: "mac-a")
        let b = TellSyncStore(dir: root.appendingPathComponent("b"), device: "mac-b")
        try a.enable(key: key)
        try b.enable(key: key)

        var snapA = SyncSnapshot()
        for i in 1...20 {
            snapA.snippets = [SyncSnippet(id: "s1", trigger: "sig", text: "v\(i)", updated: Double(i))]
            try await roundTrip(a, snapA, cloud)
        }
        var snapB = SyncSnapshot()
        try await roundTrip(b, snapB, cloud, apply: { snapB = $0 })
        #expect(snapB.snippets.first?.text == "v20")

        // A schaltet Sync aus und wieder ein (gleicher Tresor, gleiche Geräte-ID-Basis)
        a.disable()
        try a.enable(key: key)
        // Erster Abgleich holt Altstand und hebt Lamport-Uhr über 20
        try await roundTrip(a, snapA, cloud, apply: { snapA = $0 })
        #expect(a.loadReplica(key: key).replica.clock >= 20)

        // Neue Änderung auf A muss jetzt bei B ankommen
        snapA.snippets = [SyncSnippet(id: "s1", trigger: "sig", text: "NEU", updated: 99)]
        try await roundTrip(a, snapA, cloud)
        try await roundTrip(b, snapB, cloud, apply: { snapB = $0 })
        #expect(snapB.snippets.first?.text == "NEU")
    }

    @Test("Eingehender Zähler UInt64.max wird verworfen und bringt put nicht zum Absturz")
    func rejectsMaxCounterBundle() throws {
        var r = SyncReplica(device: "mac")
        let bad = SyncRecord(key: .init(kind: .glossaryTerm, id: "x"),
                             version: SyncVersion(counter: .max, device: "peer"),
                             payload: Data("x".utf8), profile: nil, op: "peer:max")
        #expect(r.apply(ChangeBundle(id: "overflow", device: "peer", records: [bad])) == 0)
        #expect(r.merge([bad]) == 0)
        #expect(r.clock == 0)
        let ok = try r.put(.glossaryTerm, "ok", Data("ok".utf8))
        #expect(ok.version.counter == 1)
    }
}

// MARK: - Bonjour/TCP-Peer (echter Loopback über Network.framework)

final class WireTap: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    func record(_ d: Data) { lock.withLock { bytes += d } }
    var all: Data { lock.withLock { bytes } }
}

@Suite("TellSync: Bonjour-Peer über echtes TCP (Loopback)", .serialized)
struct BonjourPeerTests {
    static func loopback(_ port: UInt16) -> NWEndpoint { .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!) }

    @Test("Mac ↔ iPhone über TCP: Handshake, beide Richtungen, Konvergenz, 0 Klartext auf der Leitung (auch kein TSB1, keine Namen)")
    func loopbackSync() async throws {
        let root = tempDir("peer"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let mac = TellSyncStore(dir: root.appendingPathComponent("mac"), device: "mac-geraet")
        let phone = TellSyncStore(dir: root.appendingPathComponent("phone"), device: "phone-geraet")
        try mac.enable(key: key); try phone.enable(key: key)
        let tap = WireTap()
        let server = BonjourSyncServer(key: key, mirror: phone.blobs, advertise: false, tap: { tap.record($0) })
        let port = try await server.start()
        defer { server.stop() }

        let m1 = try mac.commit(local: sample(), apply: { _ in })
        var phoneLocal = SyncSnapshot(glossary: LocalGlossaryData(terms: ["TrailMap"]))
        _ = try phone.commit(local: phoneLocal, apply: { _ in })
        let t = BonjourSyncTransport(key: key, mirror: mac.blobs)
        let x = try await t.exchange(with: Self.loopback(port), tap: { tap.record($0) })
        #expect(x.pulled == 1 && x.pushed == 1 && x.rejected == 0)
        let mac2 = try mac.commit(local: m1.snapshot, apply: { _ in })
        let phone2 = try phone.commit(local: phoneLocal, apply: { _ in })
        phoneLocal = phone2.snapshot
        #expect(mac2.snapshot == phone2.snapshot)
        #expect(mac2.snapshot.glossary.terms == ["GraphQL", "Nordstern", "TrailMap"] && mac2.snapshot.notes.map(\.id) == ["meeting-7/n1"])
        // zweiter Austausch: nichts Neues
        let again = try await t.exchange(with: Self.loopback(port))
        #expect(again == BonjourSyncTransport.Exchange())

        let wire = tap.all
        #expect(wire.count > 1000)
        for m in secrets + protectedText + ["TSB1", ".tsb", "GraphQL", "TrailMap"] { #expect(!contains(wire, m), "Klartext auf der Leitung: \(m)") }
        let names = try mac.blobs.list()
        for n in names { #expect(!contains(wire, String(n.prefix(16)))) }
        #expect(server.stats.stored == 1 && server.stats.authFailures == 0)
    }

    @Test("Fremder Tresor: Handshake scheitert beidseitig, kein Blob fließt")
    func wrongVault() async throws {
        let root = tempDir("peer"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let phone = TellSyncStore(dir: root.appendingPathComponent("phone"), device: "phone")
        try phone.enable(key: key)
        _ = try phone.commit(local: sample(), apply: { _ in })
        let server = BonjourSyncServer(key: key, mirror: phone.blobs, advertise: false)
        let port = try await server.start()
        defer { server.stop() }
        let intruder = FolderTransport(dir: root.appendingPathComponent("intruder"))
        await #expect(throws: PeerWire.Failure.authFailed) {
            _ = try await BonjourSyncTransport(key: SyncKey.random(), mirror: intruder).exchange(with: Self.loopback(port))
        }
        #expect(try intruder.list().isEmpty)
        // Server mit fremdem Schlüssel: Client erkennt ihn, bevor er selbst etwas beweist
        let fake = BonjourSyncServer(key: SyncKey.random(), mirror: intruder, advertise: false)
        let fakePort = try await fake.start()
        defer { fake.stop() }
        await #expect(throws: PeerWire.Failure.authFailed) {
            _ = try await BonjourSyncTransport(key: key, mirror: phone.blobs).exchange(with: Self.loopback(fakePort))
        }
        #expect(try intruder.list().isEmpty)
    }

    @Test("DoS und Tamper: Riesen-Frame trennt, manipulierter/fremder Blob und Pfad-Name per PUT abgelehnt, Server läuft weiter")
    func hostilePeer() async throws {
        let root = tempDir("peer"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let phone = TellSyncStore(dir: root.appendingPathComponent("phone"), device: "phone")
        try phone.enable(key: key)
        let server = BonjourSyncServer(key: key, mirror: phone.blobs, advertise: false)
        let port = try await server.start()
        defer { server.stop() }

        // 1. Längenkopf 0xFFFFFFFF vor dem Handshake: Verbindung zu, nichts gelesen
        let raw = FrameConnection(NWConnection(to: Self.loopback(port), using: .tcp))
        try await raw.start(timeout: 5)
        try await raw.send(Data([0xFF, 0xFF, 0xFF, 0xFF]))
        await #expect(throws: PeerWire.Failure.self) { _ = try await raw.readFrame() }
        raw.cancel()

        // 2. authentifizierter, aber böswilliger Client
        let s = try await PeerClientSession.open(Self.loopback(port), key: key, timeout: 10)
        let real = try SyncEnvelope.seal(ChangeBundle(id: "b1", device: "x", records: []), key: key)
        var tampered = real; tampered[tampered.count - 1] ^= 0x01
        let foreign = try SyncEnvelope.seal(ChangeBundle(id: "b2", device: "x", records: []), key: SyncKey.random())
        for (name, blob) in [(SyncEngine.randomName(), tampered), (SyncEngine.randomName(), foreign), ("../../evil.tsb", real),
                             (SyncEngine.randomName(), Data("Klartext statt TSB1".utf8))] {
            await #expect(throws: PeerWire.Failure.self) { try await s.put(name, blob) }
        }
        await #expect(throws: PeerWire.Failure.self) { _ = try await s.get("../replica.tsr") }
        try await s.put(SyncEngine.randomName(), real)
        await s.close()
        #expect(try phone.blobs.list().count == 1)
        #expect(server.stats.refused == 4 && server.stats.stored == 1)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("evil.tsb").path))
        #expect(server.stats.oversized == 1)

        // 3. danach weiter normal erreichbar
        let x = try await BonjourSyncTransport(key: key, mirror: FolderTransport(dir: root.appendingPathComponent("c"))).exchange(with: Self.loopback(port))
        #expect(x.pulled == 1)
    }

    @Test("Bonjour-Entdeckung im LAN (nur mit TELL_SYNC_BONJOUR=1: braucht mDNS und die macOS-Freigabe „Lokales Netzwerk“ für den Test-Runner)",
          .enabled(if: ProcessInfo.processInfo.environment["TELL_SYNC_BONJOUR"] == "1"))
    func bonjourDiscovery() async throws {
        let root = tempDir("peer"); defer { try? FileManager.default.removeItem(at: root) }
        let key = SyncKey.random()
        let phone = TellSyncStore(dir: root.appendingPathComponent("phone"), device: "phone")
        try phone.enable(key: key)
        _ = try phone.commit(local: sample(), apply: { _ in })
        let server = BonjourSyncServer(key: key, mirror: phone.blobs, advertise: true)
        _ = try await server.start()
        defer { server.stop() }
        let mac = BonjourSyncTransport(key: key, mirror: FolderTransport(dir: root.appendingPathComponent("mac")))
        let results = await mac.syncWithPeers(discoverSeconds: 3)
        #expect(results.contains { if case .success(let x) = $0 { return x.pulled == 1 }; return false })
    }
}
