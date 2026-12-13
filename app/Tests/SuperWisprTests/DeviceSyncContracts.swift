@testable import SuperWispr
import AppKit
import CoreImage
import Foundation
import TellCore
import TellMeetings
import TellSync

/// Geräte-Sync headless: zwei „Geräte“ (eigene Temp-Homes, Temp-Glossar, Temp-Snippets) über einen Temp-Ordner als
/// eigenen Sync-Ordner (BYO). Prüft: aus bis eingeschaltet (kein Ordner, kein Listener), 12-Wörter-Kopplung, Wörterbuch
/// und Snippets in beide Richtungen inkl. Löschung, falsche Wörter, 0 Klartext im Ordner, Schlüsselwechsel, nicht
/// erreichbarer Relay. Nie Netz (Relay-Attrappe ohne Verbindung), nie WLAN, kein iCloud.
@MainActor
enum DeviceSyncContracts {
    static func run(report: (String, Bool, String) -> Void) async {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("superwispr-sync-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let deviceOnly = try? await DevicePrivacyContract.run(home: root.appendingPathComponent("private"))
        report("Nur auf diesem Gerät · Teamrunde, 0 Transportaufrufe und Bytes, MCP 0 → 1 → 0", deviceOnly == true, "Lokales Testjournal")

        let byo = root.appendingPathComponent("NAS/Tell Sync", isDirectory: true)

        func device(_ name: String, relay: URL? = nil) -> DeviceSync {
            let home = root.appendingPathComponent(name, isDirectory: true)
            let defaults = UserDefaults(suiteName: "tell-sync-selftest-\(UUID().uuidString)") ?? .standard
            return DeviceSync(home: home, folder: .some(byo), relay: .some(relay), relayClient: OfflineRelay(),
                              device: "\(name)-\(UUID().uuidString.prefix(6))", defaults: defaults,
                              glossary: LocalGlossaryStore(url: home.appendingPathComponent("data/glossary.json")),
                              snippets: SnippetStore(url: home.appendingPathComponent("snippets/snippets.json"), device: name))
        }

        let mac = device("mac"), phone = device("phone")
        mac.glossary.addTerm("Northwind")
        mac.glossary.setAlias(heard: "conto so", fixed: "Contoso")
        mac.snippets.upsert(trigger: "Kalender-Link", text: "https://cal.com/beispiel/30min")

        // aus bis eingeschaltet: nichts angelegt, kein Listener, auch „Jetzt abgleichen“ tut nichts
        let idle = await mac.syncNow()
        report("Geräte-Sync: Standard aus, kein Sync-Ordner, kein Listener, Abgleich ohne Einschalten tut nichts",
               !mac.isEnabled && mac.phase == .off && !mac.isListening && idle == nil && !mac.lanEnabled
               && !FileManager.default.fileExists(atPath: byo.path) && !FileManager.default.fileExists(atPath: mac.store.dir.path),
               mac.statusLine)

        let phrase = await mac.createKey() ?? ""
        let words = phrase.split(separator: " ").map(String.init)
        let short = await phone.enable(words: words.prefix(11).joined(separator: " "))
        let unknown = await phone.enable(words: (["xyzzy"] + words.dropFirst()).joined(separator: " "))
        // 12× „abandon“ hat deterministisch falsche BIP39-Prüfsumme (SHA-256(0^128) beginnt mit 0x66 ≠ 0x0)
        let badChecksum = await phone.enable(words: Array(repeating: "abandon", count: 12).joined(separator: " "))
        let badLink = await phone.enable(words: "tell-sync://v1/nur-drei-wörter")
        let e2 = await phone.enable(words: words.map { String($0.prefix(4)).uppercased() }.joined(separator: "  "))
        let pg = phone.glossary.load(), ps = phone.snippets.active
        report("Geräte-Sync: Mac richtet 12 Wörter ein, iPhone koppelt (auch mit 4-Buchstaben-Kürzeln), Wörterbuch und Snippets kommen an; falsche Wörter abgelehnt",
               words.count == 12 && short == .wrongWordCount(11) && unknown == .unknownWord("xyzzy") && badChecksum == .checksum
               && badLink != nil && e2 == nil && mac.isEnabled && phone.isEnabled && phone.phrase == phrase
               && pg.terms.contains("Northwind") && pg.terms.contains("Contoso") && pg.aliases["conto so"] == "Contoso"
               && ps.map(\.trigger) == ["Kalender-Link"] && !mac.isListening && !phone.isListening,
               "begriffe=\(pg.terms) snippets=\(ps.map(\.trigger)) status=\(phone.statusLine)")

        // iPhone löscht den Snippet und lernt einen Begriff, Mac übernimmt beides
        if let s = ps.first { _ = phone.snippets.remove(id: s.id) }
        phone.glossary.addTerm("Supabase")
        _ = await phone.syncNow()
        let back = await mac.syncNow()
        let mg = mac.glossary.load()
        let quiet = await mac.syncNow()
        report("Geräte-Sync: Änderungen und Löschungen laufen zurück (Snippet weg, neuer Begriff da), zweiter Abgleich ruhig",
               mac.snippets.active.isEmpty && mg.terms.contains("Supabase") && (back?.pulled ?? 0) >= 1 && mac.phase == .idle
               && quiet == DeviceSync.Outcome(),
               "mac=\(mg.terms) snippets=\(mac.snippets.active.count) \(mac.statusLine)")

        await meetingChecks(mac: mac, phone: phone, byo: byo, report: report)

        // im Ordner nur ein Tresor-Unterordner mit versiegelten, gepaddeten TSB1-Blobs, kein Klartext
        let vaultDirs = (try? FileManager.default.contentsOfDirectory(atPath: byo.path)) ?? []
        let cloud = mac.store.key().map { DeviceSync.folderTransportURL(byo, key: $0) } ?? byo
        let files = (try? FileManager.default.contentsOfDirectory(atPath: cloud.path)) ?? []
        var leaks: [String] = []
        for f in files {
            let d = (try? Data(contentsOf: cloud.appendingPathComponent(f))) ?? Data()
            if !SyncEnvelope.hasSealedShape(d) { leaks.append("\(f): keine TSB1-Hülle") }
            for m in ["Northwind", "Contoso", "conto so", "Kalender", "cal.com", "Supabase", "Hallenmiete", "Gehaltsrunde"] where d.range(of: Data(m.utf8)) != nil { leaks.append("\(f): \(m)") }
        }
        report("Geräte-Sync: Sync-Ordner enthält je Tresor nur TSB1-Blobs, 0 Klartext, kein iCloud",
               vaultDirs == [cloud.lastPathComponent] && !files.isEmpty && files.allSatisfy(SyncBlobName.isValid) && leaks.isEmpty,
               "\(files.count) Dateien \(leaks)")

        phone.glossary.addTerm("Peer-Wort")
        phone.snippets.upsert(trigger: "Peer-Snippet", text: "Vom Peer")
        _ = await phone.syncNow()
        let (receiving, edits) = startPausedSync(mac)
        let editsPaused = await edits.waitForArrival()
        mac.glossary.addTerm("Neues lokales Wort")
        mac.snippets.upsert(trigger: "Lokales Snippet", text: "Während des Abgleichs")
        await edits.resume()
        let received = await receiving.value
        let syncedAgain = await mac.syncNow()
        _ = await phone.syncNow()
        let expectedTriggers = Set(["Peer-Snippet", "Lokales Snippet"])
        report("Geräte-Sync: lokale Änderungen während des Transports bleiben und gehen in der nächsten Runde mit",
               editsPaused && received != nil && syncedAgain != nil && mac.glossary.load().terms.contains("Peer-Wort")
               && phone.glossary.load().terms.contains("Neues lokales Wort")
               && Set(mac.snippets.active.map(\.trigger)) == expectedTriggers
               && Set(phone.snippets.active.map(\.trigger)) == expectedTriggers, mac.statusLine)

        phone.glossary.addTerm("Wort für Wiederholung")
        phone.snippets.upsert(trigger: "Snippet für Wiederholung", text: "Erst nach Schreibfehler")
        _ = await phone.syncNow()
        let (failingRound, blockedWrite) = startPausedSync(mac)
        let writePaused = await blockedWrite.waitForArrival()
        let replica = mac.store.dir.appendingPathComponent("replica.tsr")
        let previousReplica = try? Data(contentsOf: replica)
        let snippetsDir = root.appendingPathComponent("mac/snippets")
        let fm = FileManager.default
        let writeBlocked = (try? fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: snippetsDir.path)) != nil
        await blockedWrite.resume()
        let failedRound = await failingRound.value
        let previousReplicaPreserved = previousReplica != nil && (try? Data(contentsOf: replica)) == previousReplica
        let restored = (try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: snippetsDir.path)) != nil
        let partialApply = mac.glossary.load().terms.contains("Wort für Wiederholung")
            && !mac.snippets.active.contains { $0.trigger == "Snippet für Wiederholung" }
        let retry = await mac.syncNow()
        _ = await phone.syncNow()
        report("Geräte-Sync: nach lokalem Schreibfehler bleibt das Replikat erhalten und wiederholt den Empfang",
               writePaused && writeBlocked && failedRound == nil && previousReplicaPreserved && partialApply && restored
               && retry != nil && mac.snippets.active.contains { $0.trigger == "Snippet für Wiederholung" }
               && phone.snippets.active.contains { $0.trigger == "Snippet für Wiederholung" }, mac.statusLine)

        let filesBeforeStop = (try? FileManager.default.contentsOfDirectory(atPath: cloud.path))?.sorted()
        mac.glossary.addTerm("Noch ungesendet")
        let (interrupted, paused) = startPausedSync(mac)
        let transferPaused = await paused.waitForArrival()
        mac.disable()
        await paused.resume()
        let interruptedResult = await interrupted.value
        let wasCancelled = await paused.wasCancelled
        let filesAfterStop = (try? FileManager.default.contentsOfDirectory(atPath: cloud.path))?.sorted()
        report("Geräte-Sync: Ausschalten bricht den aktiven Task ab; kein späterer Transfer oder Store-Schreibzugriff",
               transferPaused && interruptedResult == nil && wasCancelled && filesBeforeStop != nil && filesAfterStop == filesBeforeStop
               && !FileManager.default.fileExists(atPath: mac.store.blobs.dir.path) && mac.lastSync == nil,
               mac.statusLine)

        let reenabled = await mac.enable(words: phrase)
        let (oldRound, stale) = startPausedSync(mac)
        let oldRoundPaused = await stale.waitForArrival()
        mac.disable()
        let newEnable = await mac.enable(words: phrase)
        let lastSync = mac.lastSync
        await stale.resume()
        let oldResult = await oldRound.value
        report("Geräte-Sync: ein abgebrochener Altlauf kann nach erneutem Einschalten den neuen Stand nicht ändern",
               oldRoundPaused && reenabled == nil && newEnable == nil && oldResult == nil && lastSync != nil
               && mac.lastSync == lastSync && mac.phase == .idle && mac.isEnabled, mac.statusLine)

        // Relay nicht erreichbar: Ordner läuft weiter, Runde gelingt, Status nennt den Relay
        let offline = device("ipad", relay: URL(string: "https://relay.invalid")!)
        let joinedOffline = await offline.enable(words: phrase)
        let viaFolder = offline.glossary.load().terms.contains("Northwind")
        let offlineRound = await offline.syncNow()
        report("Geräte-Sync: nicht erreichbarer Relay bremst nichts, Ordner liefert, Status nennt den Relay",
               joinedOffline == nil && viaFolder && offlineRound?.unreachable == ["relay"] && offline.phase == .idle
               && offline.statusLine.contains("Tell Relay nicht erreichbar"), offline.statusLine)
        offline.disable()

        // Sync-Wörter wechseln: neuer Tresor-Ordner mit allem, alter Ordner leer, alte Wörter kommen nicht mehr ran
        let oldKey = mac.store.key()
        let newPhrase = await mac.rotateKey()
        let newKey = mac.store.key()
        let oldDir = oldKey.map { DeviceSync.folderTransportURL(byo, key: $0) }
        let oldLeft = oldDir.flatMap { try? FileManager.default.contentsOfDirectory(atPath: $0.path) } ?? []
        let newDir = newKey.map { DeviceSync.folderTransportURL(byo, key: $0) }
        let newFiles = newDir.flatMap { try? FileManager.default.contentsOfDirectory(atPath: $0.path) } ?? []
        var oldOpens = 0
        for f in newFiles {
            if let d = try? Data(contentsOf: newDir!.appendingPathComponent(f)), let k = oldKey, (try? SyncEnvelope.open(d, key: k)) != nil { oldOpens += 1 }
        }
        let tablet = device("tablet")
        let rejoined = await tablet.enable(words: newPhrase ?? "")
        report("Geräte-Sync: Sync-Wörter wechseln leert den alten Tresor, neue Wörter bringen alles, alte öffnen nichts",
               newPhrase != nil && newPhrase != phrase && oldLeft.isEmpty && !newFiles.isEmpty && oldOpens == 0 && rejoined == nil
               && tablet.glossary.load().terms.contains("Northwind"), "alt=\(oldLeft.count) neu=\(newFiles.count)")
        tablet.disable()

        // QR-Code im Sync-Sheet: das erzeugte Bild liest der System-Detektor zurück, Inhalt = Kopplungs-Link (12 Wörter
        // + Relay); Sheet-Texte ohne Gedankenstriche
        let uri = mac.pairingURI ?? ""
        var decoded: [String] = []
        if let image = SyncQRCode.image(for: uri), let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]) {
            decoded = detector.features(in: CIImage(cgImage: cg)).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        }
        let pairing = try? SyncPairing(uri: decoded.first ?? "")
        report("Geräte-Sync: QR-Code im Sheet liest sich zurück als Kopplungs-Link (12 Wörter)",
               !uri.isEmpty && decoded == [uri] && pairing?.key.phrase == mac.phrase && SyncQRCode.image(for: "") == nil,
               "erkannt=\(decoded.count) wörter=\(pairing?.key.words.count ?? 0)")

        mac.disable()
        let freshSuite = "tell-sync-default-relay-\(UUID().uuidString)"
        let freshDefaults = UserDefaults(suiteName: freshSuite) ?? .standard
        freshDefaults.removePersistentDomain(forName: freshSuite)
        let defaultRelayOK = DeviceSync.defaultRelay(defaults: freshDefaults) == DeviceSync.builtInRelayURL
        freshDefaults.set("", forKey: DeviceSync.relayKey)
        let clearedRelayOK = DeviceSync.defaultRelay(defaults: freshDefaults) == nil
        freshDefaults.removePersistentDomain(forName: freshSuite)
        report("Geräte-Sync: Standard-Relay ist https://sync.usetell.app, Entfernen bleibt leer",
               defaultRelayOK && clearedRelayOK && DeviceSync.builtInRelayURL.absoluteString == "https://sync.usetell.app",
               DeviceSync.builtInRelayURL.absoluteString)
        report("Geräte-Sync: Ausschalten löscht Schlüssel und Sync-Stand, Wörterbuch bleibt", !mac.isEnabled && mac.phase == .off
               && !FileManager.default.fileExists(atPath: mac.store.dir.appendingPathComponent("sync.key").path)
               && mac.glossary.load().terms.contains("Northwind"), mac.statusLine)
    }

    /// Standard-Meetings (D-017 · S4) laufen über tell.db Mac ↔ iPhone mit Absatz-Merge; ein POINT-Meeting liegt nur in
    /// tell-protected.db, bringt 0 Bytes auf den Transport, und `syncNow` öffnet die geschützte Datei nie (sie ist
    /// während des Abgleichs unlesbar gemacht: jeder Öffnungsversuch würde die Runde scheitern lassen).
    private static func meetingChecks(mac: DeviceSync, phone: DeviceSync, byo: URL, report: (String, Bool, String) -> Void) async {
        let macDB = MeetingDatabase(directory: mac.databaseDir), phoneDB = MeetingDatabase(directory: phone.databaseDir)
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]; enc.dateEncodingStrategy = .secondsSince1970
        func json(_ m: Meeting?) -> Data? { m.flatMap { try? enc.encode($0) } }
        var applied: [SyncDatabaseBridge.MeetingChanges] = []
        mac.onMeetingsApplied = { applied.append($0) }
        defer { mac.onMeetingsApplied = { _ in } }

        var standard = SyntheticMeeting.make(profile: .privat)
        standard.id = "sync-standard"
        standard.notes[0].text = "Budget Yoga-Kurs\n\nHalle klären"
        let savedStd = (try? macDB.save(standard)) == true
        _ = await mac.syncNow()
        _ = await phone.syncNow()
        let arrived = json(try? phoneDB.meeting(standard.id))
        let lossless = arrived != nil && arrived == json(standard)

        // gleichzeitig: Mac ändert Absatz 1, iPhone Absatz 2 derselben Notiz
        var onMac = standard, onPhone = (try? phoneDB.meeting(standard.id)) ?? standard
        onMac.notes[0].text = "Budget Yoga-Kurs 50 €\n\nHalle klären"
        onPhone.notes[0].text = "Budget Yoga-Kurs\n\nHalle klären bis Freitag"
        _ = try? macDB.save(onMac)
        _ = try? phoneDB.save(onPhone)
        _ = await mac.syncNow()
        _ = await phone.syncNow()
        _ = await mac.syncNow()
        let expected = "Budget Yoga-Kurs 50 €\n\nHalle klären bis Freitag"
        let macNote = (try? macDB.meeting(standard.id))?.notes.first?.text, phoneNote = (try? phoneDB.meeting(standard.id))?.notes.first?.text
        report("Geräte-Sync Meetings: Standard-Meeting kommt verlustfrei aufs iPhone, parallele Absätze aus Mac und iPhone werden zusammengeführt",
               savedStd && lossless && macNote == expected && phoneNote == expected && applied.contains { $0.upserted.contains(standard.id) },
               "verlustfrei=\(lossless) mac=\(macNote ?? "-") iphone=\(phoneNote ?? "-")".replacingOccurrences(of: "\n\n", with: " / "))

        // POINT: nur tell-protected.db, 0 Bytes auf dem Transport, geschützte Datei während des Abgleichs unlesbar
        var point = SyntheticMeeting.make(profile: .point)
        point.id = "sync-point"
        point.title = "Firma Gehaltsrunde"
        let touchesStandard = (try? macDB.save(point)) ?? true
        let fm = FileManager.default
        let prot = mac.databaseDir.appendingPathComponent(TellDatabase.protectedFileName)
        let protFiles = ["", "-wal", "-shm"].map { URL(fileURLWithPath: prot.path + $0) }.filter { fm.fileExists(atPath: $0.path) }
        let protBefore = protFiles.map { try? Data(contentsOf: $0) }
        func transportBytes() -> [String: Int] {
            let urls = fm.enumerator(at: byo, includingPropertiesForKeys: [.fileSizeKey])?.compactMap { $0 as? URL } ?? []
            return Dictionary(urls.map { ($0.lastPathComponent, (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) ?? 0) },
                              uniquingKeysWith: { a, _ in a })
        }
        let before = transportBytes()
        for f in protFiles { try? fm.setAttributes([.posixPermissions: 0], ofItemAtPath: f.path) }
        let round = await mac.syncNow()
        for f in protFiles { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.path) }
        let protUnchanged = protFiles.map { try? Data(contentsOf: $0) } == protBefore
        let after = transportBytes()
        _ = await phone.syncNow()
        let std = try? TellDatabase.open(.standard, in: mac.databaseDir)
        let inStandard = (try? std?.meeting(point.id)) ?? nil
        let inProtected = try? MeetingDatabase(directory: mac.databaseDir).meeting(point.id)
        var refused = false
        TellDatabase.$syncEngineContext.withValue(true) {
            do { _ = try TellDatabase.open(.protected, in: mac.databaseDir) } catch { refused = (error as? TellDatabase.Failure) == .protectedFromSync }
        }
        var bridgeRefused = false
        if let p = try? TellDatabase.open(.protected, in: mac.databaseDir) {
            do { _ = try SyncDatabaseBridge.meetings(of: p) } catch { bridgeRefused = (error as? SyncDatabaseBridge.Failure) == .protectedDatabase }
        }
        report("Geräte-Sync Meetings: Firmen-Meeting nur in tell-protected.db, 0 Bytes auf dem Transport, Abgleich öffnet die geschützte Datei nie, Brücke und Sync-Kontext verweigern sie",
               !touchesStandard && !protFiles.isEmpty && round != nil && round?.pushed == 0 && before == after && inStandard == nil
               && inProtected?.profile == .point && protUnchanged && (try? phoneDB.meeting(point.id)) == nil && refused && bridgeRefused,
               "runde=\(round.map { "\($0.pushed) gesendet" } ?? "gescheitert") transport \(before.values.reduce(0, +))→\(after.values.reduce(0, +)) Bytes"
               + " standard=\(touchesStandard || inStandard != nil) geschützt=\(inProtected?.profile.rawValue ?? "-")/\(protUnchanged)"
               + " sync-kontext=\(refused) brücke=\(bridgeRefused)")
    }

    /// Relay-Attrappe für den Selftest: jede Anfrage scheitert wie ohne Netz, es verlässt nie ein Byte den Prozess
    private struct OfflineRelay: SyncHTTPClient {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
    }

    private static func startPausedSync(_ device: DeviceSync) -> (Task<DeviceSync.Outcome?, Never>, TransferPause) {
        let pause = TransferPause()
        let task = Task {
            let outcome = await device.syncNow(beforeTransfer: { await pause.pause() })
            await pause.finish()
            return outcome
        }
        return (task, pause)
    }

    private actor TransferPause {
        private var arrived = false
        private var finished = false
        private var arrival: CheckedContinuation<Bool, Never>?
        private var release: CheckedContinuation<Void, Never>?
        private(set) var wasCancelled = false

        func pause() async {
            arrived = true
            arrival?.resume(returning: true)
            arrival = nil
            await withCheckedContinuation { release = $0 }
            wasCancelled = Task.isCancelled
        }

        func waitForArrival() async -> Bool {
            if arrived || finished { return arrived }
            return await withCheckedContinuation { arrival = $0 }
        }

        func finish() {
            finished = true
            arrival?.resume(returning: false)
            arrival = nil
        }

        func resume() {
            release?.resume()
            release = nil
        }
    }
}
