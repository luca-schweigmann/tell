import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings
@testable import TellSync

// Echter Gerät-zu-Gerät-Lauf gegen das Produktions-Relay (D-017 S4, D-019 E3). Nur mit `TELL_LIVE_RELAY_E2E=1`:
//
//   TELL_LIVE_RELAY_E2E=1 swift test --filter LiveRelayMeetingE2ETests
//
// Der Lauf nutzt einen kurzlebigen Zufallsschlüssel (eigener Tresor, nichts Echtes), schreibt keine Schlüsselwörter,
// Token oder Klartexte ins Log und leert den Tresor am Ende immer (auch nach einem Fehler), so dass 0 Blobs bleiben.
// `TELL_LIVE_RELAY_URL` überschreibt den Standard `https://sync.usetell.app`.

private func log(_ s: String) { print("LIVE-E2E ▸ \(s)") }

private func ms(since t: ContinuousClock.Instant) -> Int {
    let d = t.duration(to: .now)
    return Int(Double(d.components.seconds) * 1_000 + Double(d.components.attoseconds) / 1e15)
}

private func json(_ m: Meeting) throws -> Data {
    let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; e.dateEncodingStrategy = .secondsSince1970
    return try e.encode(m)
}

/// Alle Dateien unter `dir` enthalten `needle` nicht (Klartext-Suche)
private func leaks(_ needle: String, under dir: URL) -> [String] {
    guard let files = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?.compactMap({ $0 as? URL }) else { return [] }
    let n = Data(needle.utf8)
    return files.filter { (try? Data(contentsOf: $0))?.range(of: n) != nil }.map(\.lastPathComponent)
}

@Suite("Live-Relay E2E: Mac → sync.usetell.app → iPhone (opt-in: TELL_LIVE_RELAY_E2E=1)", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["TELL_LIVE_RELAY_E2E"] == "1"), .timeLimit(.minutes(10)))
struct LiveRelayMeetingE2ETests {
    @Test("Standard-Meeting mit echter lokaler Synthese und Lokal-Meeting (POINT, chmod 000): Upload, iPhone-Empfang, paralleles Bearbeiten, Tresor leeren")
    func crossDeviceRoundtrip() async throws {
        let base = URL(string: ProcessInfo.processInfo.environment["TELL_LIVE_RELAY_URL"] ?? "https://sync.usetell.app")!
        let (_, health) = try await URLSession.shared.data(from: base.appendingPathComponent("v1/health"))
        #expect((health as? HTTPURLResponse)?.statusCode == 200, "Relay nicht erreichbar")
        log("Relay \(base.host ?? "?") erreichbar (HTTP \((health as? HTTPURLResponse)?.statusCode ?? 0))")

        // Gerätekopplung wie in der App: Gerät A erzeugt die 12 Wörter, Gerät B liest den Kopplungs-Link
        let keyA = SyncKey.random()
        let uri = SyncPairing(key: keyA, relay: base).uri
        let pairingB = try SyncPairing(uri: uri)
        #expect(pairingB.key == keyA && pairingB.relay == base)
        let relayA = TellRelayTransport(baseURL: base, key: keyA)
        let relayB = TellRelayTransport(baseURL: pairingB.relay!, key: pairingB.key)
        log("Tresor \(keyA.vaultID.prefix(8))… (kurzlebig, Zufallsschlüssel)")

        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-live-e2e-\(UUID().uuidString)", isDirectory: true)
        let dataA = root.appendingPathComponent("mac-data"), syncA = root.appendingPathComponent("mac-sync")
        let dataB = root.appendingPathComponent("iphone-data"), syncB = root.appendingPathComponent("iphone-sync")
        let protectedURL = dataA.appendingPathComponent(TellDatabase.protectedFileName)
        func setProtectedMode(_ mode: mode_t) {
            for suffix in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: protectedURL.path + suffix) {
                chmod(protectedURL.path + suffix, mode)
            }
        }

        var failure: Error?
        do {
            // MARK: Gerät A (Mac): Standard-Meeting, echte Synthese, Lokal-Meeting
            var standard = SyntheticMeeting.make(profile: .privat)
            standard.id = "live-e2e-standard"
            standard.notes.append(MeetingNote(id: "n5", text: "Absatz eins: Raum klären\n\nAbsatz zwei: Einnahmen prüfen", typedAtOffset: 100))
            let marker = "POINT-LIVE-" + UUID().uuidString
            var lokal = SyntheticMeeting.make(profile: .point)
            lokal.id = "live-e2e-point"
            lokal.title = marker
            lokal.notes = [MeetingNote(id: "n1", text: marker + " Gehalt Trainer", typedAtOffset: 30)]

            let mdbA = MeetingDatabase(directory: dataA)
            #expect(try mdbA.save(standard), "Standard landet in tell.db")
            #expect(try !mdbA.save(lokal), "Lokal ändert tell.db nie")
            #expect(FileManager.default.fileExists(atPath: protectedURL.path))
            let protectedBefore = try Data(contentsOf: protectedURL)

            let t0 = ContinuousClock.now
            let summary = try await HybridSynthesizer(enricher: FoundationModelsEnricher()).synthesize(standard)
            let merged = TurnMerger.merge(standard.segments)
            let kept = summary.bullets.flatMap(\.claims)
            let invented = kept.flatMap { c in NumberGuard.verify(c, segments: merged, notes: standard.notes).map { "\(c.text): \($0)" } }
            log("Synthese \(summary.enricher): \(ms(since: t0)) ms, \(kept.count) Aussagen behalten, \(summary.unsure.count) unsicher, \(invented.count) NumberGuard-Verstöße in behaltenen Aussagen")
            #expect(invented.isEmpty, "erfundene Zahlen in behaltenen Aussagen: \(invented)")
            let extractive = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(standard)

            // MARK: Upload A (tell-protected.db unlesbar: chmod 000)
            let stdA = try SyncDatabaseBridge.openStandard(in: dataA)
            let storeA = TellSyncStore(dir: syncA, device: "mac-live-e2e")
            try storeA.enable(key: keyA)
            setProtectedMode(0)
            #expect(!FileManager.default.isReadableFile(atPath: protectedURL.path), "chmod 000 greift")
            let t1 = ContinuousClock.now
            let roundA = try await SyncDatabaseBridge.sync(db: stdA, store: storeA, remotes: [("relay", relayA)])
            setProtectedMode(0o600)
            log("Mac → Relay: \(ms(since: t1)) ms, gesendet \(roundA.report.sent) Blob(s), tell-protected.db während des Syncs 000")
            #expect(roundA.report.sent >= 1)
            #expect(try Data(contentsOf: protectedURL) == protectedBefore, "tell-protected.db unverändert")

            let blobs = try await relayA.listAll(after: nil).items
            let usage = try await relayA.usage()
            #expect(blobs.count == usage.count && !blobs.isEmpty)
            let needles = ["Hallenmiete", "Yoga", "Alex Muster", "Sam Beispiel", "Absatz eins", marker, "Gehalt", "Starttermin"]
            var totalBytes = 0
            for b in blobs {
                let d = try await relayA.download(b.name)
                totalBytes += d.count
                #expect(SyncEnvelope.hasSealedShape(d) && d.prefix(4) == Data("TSB1".utf8), "\(b.name) ist kein versiegelter TSB1-Blob")
                for n in needles { #expect(d.range(of: Data(n.utf8)) == nil, "Klartext „\(n.prefix(12))…“ im Blob") }
            }
            log("Relay hält \(blobs.count) Blob(s), \(totalBytes) Bytes, alle TSB1, 0 Klartext-Treffer, 0 POINT-Bytes")

            // MARK: Gerät B (iPhone): eigener Speicher, Kopplung über den Link
            let stdB = try SyncDatabaseBridge.openStandard(in: dataB)
            let storeB = TellSyncStore(dir: syncB, device: "iphone-live-e2e")
            try storeB.enable(key: pairingB.key)
            let t2 = ContinuousClock.now
            let roundB = try await SyncDatabaseBridge.sync(db: stdB, store: storeB, remotes: [("relay", relayB)])
            log("Relay → iPhone: \(ms(since: t2)) ms, empfangen \(roundB.snapshot.meetings.count) Meeting(s)")

            let recordA = try #require(try stdA.meeting(standard.id))
            let recordB = try #require(try stdB.meeting(standard.id))
            #expect(recordB == recordA, "Titel, Start, Profil, Transkript, Notizen, Metadaten exakt")
            let onB = try #require(MeetingDatabase.meeting(recordB))
            #expect(try json(onB) == json(standard), "Meeting auf dem iPhone ist bitgleich zum Original (Segmente, Notizen, Anker, Einwilligung)")
            #expect(onB.segments == standard.segments && onB.notes == standard.notes)
            #expect(try stdB.meetings().map(\.id) == [standard.id], "genau das Standard-Meeting, 0 Lokal-Daten")
            #expect(!FileManager.default.fileExists(atPath: dataB.appendingPathComponent(TellDatabase.protectedFileName).path))
            #expect(leaks(marker, under: root.appendingPathComponent("iphone-data")).isEmpty && leaks(marker, under: syncB).isEmpty
                    && leaks(marker, under: syncA).isEmpty, "POINT-Marker außerhalb von tell-protected.db")
            // gleiche Eingabe, gleiche deterministische Synthese auf beiden Geräten
            let again = try await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(onB)
            #expect(again.bullets.map { $0.claims.map(\.text) } == extractive.bullets.map { $0.claims.map(\.text) })
            log("iPhone: Meeting bitgleich (\(onB.segments.count) Segmente, \(onB.notes.count) Notizen), 0 POINT-Bytes auf Gerät und Relay")

            // MARK: gleichzeitig bearbeiten: Mac Absatz 1, iPhone Absatz 2 derselben Notiz
            var editA = try #require(try mdbA.meeting(standard.id))
            let n5 = try #require(editA.notes.firstIndex { $0.id == "n5" })
            editA.notes[n5].text = "Absatz eins: Raum bestätigt\n\nAbsatz zwei: Einnahmen prüfen"
            #expect(try mdbA.save(editA))
            let mdbB = MeetingDatabase(directory: dataB)
            var editB = try #require(try mdbB.meeting(standard.id))
            editB.notes[n5].text = "Absatz eins: Raum klären\n\nAbsatz zwei: Einnahmen 1.500 € geprüft"
            #expect(try mdbB.save(editB))
            setProtectedMode(0)
            let t3 = ContinuousClock.now
            try await SyncDatabaseBridge.sync(db: stdA, store: storeA, remotes: [("relay", relayA)])
            try await SyncDatabaseBridge.sync(db: stdB, store: storeB, remotes: [("relay", relayB)])
            try await SyncDatabaseBridge.sync(db: stdA, store: storeA, remotes: [("relay", relayA)])
            try await SyncDatabaseBridge.sync(db: stdB, store: storeB, remotes: [("relay", relayB)])
            setProtectedMode(0o600)
            log("parallele Bearbeitung: 4 Abgleiche über das Relay in \(ms(since: t3)) ms")
            let wantNote = "Absatz eins: Raum bestätigt\n\nAbsatz zwei: Einnahmen 1.500 € geprüft"
            let finalA = try #require(try mdbA.meeting(standard.id)), finalB = try #require(try mdbB.meeting(standard.id))
            #expect(finalA.notes.first { $0.id == "n5" }?.text == wantNote, "Mac: \(finalA.notes.first { $0.id == "n5" }?.text ?? "-")")
            #expect(finalB.notes.first { $0.id == "n5" }?.text == wantNote, "iPhone: \(finalB.notes.first { $0.id == "n5" }?.text ?? "-")")
            #expect(try json(finalA) == json(finalB), "beide Geräte konvergieren")
            #expect(!wantNote.contains("[Konflikt"), "kein Konfliktblock")
            #expect(finalA.segments == standard.segments && finalA.notes.filter { $0.id != "n5" } == standard.notes.filter { $0.id != "n5" }, "sonst nichts verloren")
            #expect(try Data(contentsOf: protectedURL) == protectedBefore, "tell-protected.db bis zum Schluss unverändert")
            log("beide Geräte konvergieren: Absatz 1 vom Mac und Absatz 2 vom iPhone, 0 Konflikte, 0 Textverlust")
        } catch {
            failure = error
        }

        // MARK: Aufräumen: immer, auch nach einem Fehler
        setProtectedMode(0o600)
        defer { try? FileManager.default.removeItem(at: root) }
        var removed = -1
        var left = -1
        do {
            removed = try await SyncReplicator.wipe(relayA)
            left = try await relayB.list(after: nil).items.count
            let usage = try await relayA.usage()
            log("Tresor geleert: \(removed) Blob(s) gelöscht, danach \(left) auf dem Server (usage.count=\(usage.count))")
            #expect(left == 0 && usage.count == 0, "Tresor nicht leer")
        } catch {
            Issue.record("Aufräumen im Relay fehlgeschlagen: \(error)")
        }
        if let failure { throw failure }
    }
}
