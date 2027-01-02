import CryptoKit
import Security
import Foundation
import Testing
@testable import TellCore
@testable import TellMeetings

private func tempDir() -> URL {
    let d = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tm-hard-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

@Suite("Verschlüsseltes Journal (AES-GCM, Schlüsselbund)")
struct SealedJournalTests {
    @Test func interruptedWriterLock() throws {
        var calls = 0
        try MeetingArchive.acquireWriterLock(7) { fd, operation in
            #expect(fd == 7 && operation == LOCK_EX)
            calls += 1
            errno = EINTR
            return calls <= 2 ? -1 : 0
        }
        #expect(calls == 3)
        #expect(throws: CocoaError(.fileWriteUnknown)) {
            try MeetingArchive.acquireWriterLock(-1)
        }
    }

    @Test("Start braucht ein neues, beschreibbares Journal und überschreibt keine bestehende ID")
    func beginRequiresFreshJournal() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let keys = InMemoryJournalKey()
        let store = MeetingArchive(dir: dir, keys: keys)
        var m = SyntheticMeeting.make()
        m.endedAt = nil
        m.consent = .memoryOnly
        let blocked = dir.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        #expect(!MeetingArchive(dir: blocked, keys: keys).begin(m))
        try #require(store.begin(m))
        let original = try Data(contentsOf: store.url(m.id))
        #expect(JournalCipher.isSealed(original))
        m.title = "Anderes Meeting"
        #expect(!store.begin(m))
        #expect(try Data(contentsOf: store.url(m.id)) == original)
        m.id = "legacy-start"
        try MeetingArchive.encoder.encode(m).write(to: store.legacyURL(m.id))
        #expect(!store.begin(m))
        #expect(!FileManager.default.fileExists(atPath: store.url(m.id).path))
        #expect(store.meeting(m.id)?.title == m.title)
        m.id = "locked-start"
        keys.revoke()
        #expect(!store.begin(m))
        #expect(!FileManager.default.fileExists(atPath: store.url(m.id).path))
    }

    @Test("Round-Trip: Absturz mitten im Meeting, Wiederherstellung aus der verschlüsselten Datei, kein Klartext auf der Platte")
    func roundTripRecovery() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let keys = InMemoryJournalKey()
        var m = SyntheticMeeting.make(profile: .point)
        m.endedAt = nil
        #expect(MeetingArchive(dir: dir, keys: keys).save(m))
        // „Prozess tot“: neue Archiv-Instanz mit demselben Schlüssel (wie nach Neustart aus dem Schlüsselbund)
        let after = MeetingArchive(dir: dir, keys: keys)
        let r = after.recover()
        #expect(r.count == 1 && r[0].profile == .point && MeetingArchive.isRecovered(r[0]))
        #expect(after.load().first?.notes.map(\.text) == m.notes.map(\.text))
        #expect(after.load().first?.segments.count == m.segments.count)
        let raw = try Data(contentsOf: after.url(m.id))
        #expect(JournalCipher.isSealed(raw))
        for marker in [m.title, m.notes[0].text, m.segments[0].text, "point", "\"segments\""] where !marker.isEmpty {
            #expect(raw.range(of: Data(marker.utf8)) == nil, "Klartext auf der Platte: \(marker)")
        }
        let mode = (try FileManager.default.attributesOfItem(atPath: after.url(m.id).path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)
    }

    @Test("Manipuliert, vertauscht oder falscher Schlüssel: Datei wird nicht geöffnet, aber gemeldet, nie still verworfen")
    func tamperAndWrongKey() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingArchive(dir: dir, keys: InMemoryJournalKey())
        let a = SyntheticMeeting.make(profile: .privat)
        var b = SyntheticMeeting.make(profile: .privat); b.id = "other-0002"
        #expect(store.save(a) && store.save(b))
        var raw = try Data(contentsOf: store.url(a.id))
        raw[raw.count - 5] ^= 0x01
        try raw.write(to: store.url(a.id))
        // b unter a's Namen kopiert: AAD (Datei-ID) passt nicht
        try FileManager.default.copyItem(at: store.url(b.id), to: dir.appendingPathComponent("swapped.sealed"))
        let all = store.loadAll()
        #expect(all.meetings.map(\.id) == ["other-0002"])
        #expect(Set(all.unreadable) == ["\(a.id).sealed", "swapped.sealed"])
        let stranger = MeetingArchive(dir: dir, keys: InMemoryJournalKey())
        #expect(stranger.load().isEmpty && stranger.loadAll().unreadable.count == 3)
    }

    @Test("Ohne Schlüssel wird nichts geschrieben (nie Klartext als Ersatz)")
    func noKeyNoWrite() {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let keys = InMemoryJournalKey(); keys.revoke()
        let store = MeetingArchive(dir: dir, keys: keys)
        #expect(!store.save(SyntheticMeeting.make()))
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix(".") }.isEmpty)
    }

    @Test("Altes Klartext-Journal (Phase 2) wird gelesen und beim Migrieren verschlüsselt ersetzt")
    func legacyMigration() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingArchive(dir: dir, keys: InMemoryJournalKey())
        let m = SyntheticMeeting.make(profile: .kunde)
        try MeetingArchive.encoder.encode(m).write(to: store.legacyURL(m.id))
        #expect(store.load().map(\.id) == [m.id])
        #expect(store.migrateLegacy() == 1)
        #expect(!FileManager.default.fileExists(atPath: store.legacyURL(m.id).path))
        #expect(JournalCipher.isSealed(try Data(contentsOf: store.url(m.id))))
        #expect(store.meeting(m.id)?.profile == .kunde)
    }

    @Test func lockedJournalNeverCreatesAKey() {
        let store = KeychainJournalKey(service: "fixture", allowInteraction: false)
        var inserts = 0
        for status in [errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled, errSecNotAvailable, errSecSuccess] {
            let key = store.loadOrCreate(read: { query in
                #expect(query[kSecUseAuthenticationUI as String] as? String == kSecUseAuthenticationUIFail as String)
                return (status, nil)
            }, add: { _ in inserts += 1; return errSecSuccess })
            #expect(key == nil)
        }
        #expect(inserts == 0)
        let key = store.loadOrCreate(read: { _ in (errSecItemNotFound, nil) }, add: { attributes in
            #expect(attributes[kSecUseAuthenticationUI as String] as? String == kSecUseAuthenticationUIFail as String)
            inserts += 1
            return errSecSuccess
        })
        #expect(key != nil)
        #expect(inserts == 1)
    }

    @Test func journalKeyCreationAndConcurrentInsert() throws {
        let store = KeychainJournalKey(service: "fixture", account: "journal")
        var saved: Data?
        let created = try #require(store.loadOrCreate(read: { _ in (errSecItemNotFound, nil) }, add: { attributes in
            #expect(attributes[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
            #expect(attributes[kSecAttrSynchronizable as String] as? Bool == false)
            saved = attributes[kSecValueData as String] as? Data
            return errSecSuccess
        }))
        #expect(saved?.count == 32)
        #expect(created.withUnsafeBytes { Data($0) } == saved)
        var reads = 0
        let winner = store.loadOrCreate(read: { _ in
            reads += 1
            return reads == 1 ? (errSecItemNotFound, nil) : (errSecSuccess, saved)
        }, add: { _ in errSecDuplicateItem })
        #expect(winner == created)
        #expect(store.loadOrCreate(read: { _ in (errSecItemNotFound, nil) }, add: { _ in errSecInteractionNotAllowed }) == nil)
    }
}

@Suite("Speicherplatz-Wächter (P0 #8)")
struct DiskSpaceTests {
    @Test("2,1 GB ok, 1,9 GB warnt, unter Reserve hält Audio an, unbekannt bleibt unbekannt")
    func thresholds() {
        #expect(DiskSpace.evaluate(2_100_000_000) == .ok(2_100_000_000))
        #expect(DiskSpace.evaluate(1_900_000_000) == .low(1_900_000_000))
        #expect(DiskSpace.evaluate(150_000_000) == .critical(150_000_000))
        #expect(DiskSpace.evaluate(nil) == .unknown)
        #expect(DiskSpace.notice(.low(1_800_000_000), recordingAudio: true) == "Speicher knapp, noch 1,8 GB")
        #expect(DiskSpace.notice(.critical(150_000_000), recordingAudio: true)?.contains("Audio angehalten") == true)
        #expect(DiskSpace.notice(.ok(5_000_000_000), recordingAudio: true) == nil)
        #expect(DiskSpace.notice(.unknown, recordingAudio: true) == "Freier Speicher unbekannt")
    }

    @Test("Freier Platz am echten Zielvolume, auch wenn der Zielordner noch nicht existiert")
    func realVolume() {
        let free = DiskSpace.free(at: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("gibt/es/nicht"))
        #expect((free ?? 0) > 0)
    }
}

@Suite("Audio-Hot-Swap (P0 #2)")
struct HotSwapTests {
    @Test("Mikrofon weg bei 12,4 s, neues Gerät ab 14,1 s: genau eine Lücke 12,4 bis 14,1 plus Wechsel alt → neu")
    func exactGap() {
        var h = HotSwapTracker()
        h.started(.microphone, device: "AirPods Pro")
        #expect(h.handle(CaptureRouteEvent(track: .microphone, phase: .lost, t: 12.4)).isEmpty)
        #expect(h.isInterrupted(.microphone) && !h.isInterrupted(.system))
        // zweite Meldung und Wiederholversuch verschieben nichts
        #expect(h.handle(CaptureRouteEvent(track: .microphone, phase: .lost, t: 13.0)).isEmpty)
        #expect(h.handle(CaptureRouteEvent(track: .microphone, phase: .retrying("kein Gerät"), t: 13.2)).isEmpty)
        let out = h.handle(CaptureRouteEvent(track: .microphone, phase: .restored, t: 14.1, device: "MacBook Pro-Mikrofon"))
        #expect(out.count == 2)
        #expect(out[0].kind == .gap && out[0].t == 12.4 && out[0].detail == "Mikrofon fehlt von 00:12 bis 00:14 (Gerätewechsel)")
        #expect(out[1].kind == .routeChange && out[1].t == 14.1 && out[1].detail == "Mikrofon: AirPods Pro → MacBook Pro-Mikrofon")
        #expect(!h.isInterrupted(.microphone))
    }

    @Test("Nahtloser Wechsel ohne hörbare Lücke: nur Routenwechsel, keine Lücke")
    func seamless() {
        var h = HotSwapTracker()
        _ = h.handle(CaptureRouteEvent(track: .system, phase: .lost, t: 30))
        let out = h.handle(CaptureRouteEvent(track: .system, phase: .restored, t: 30.01, device: "Kopfhörer"))
        #expect(out.map(\.kind) == [.routeChange] && out[0].detail == "Systemton: Kopfhörer")
    }

    @Test("Zeitlabel zurück in Sekunden")
    func labels() {
        #expect(MeetingTime.seconds("04:12") == 252 && MeetingTime.seconds("1:04:12") == 3_852 && MeetingTime.seconds("x") == nil)
    }
}

@Suite("Suche über alle Meetings")
struct MeetingSearchTests {
    static func meetings() -> [Meeting] {
        var a = SyntheticMeeting.make(profile: .privat); a.id = "a"; a.title = "Yoga-Kurs Planung"
        a.markers.append(TimelineMarker(kind: .highlight, t: 42, detail: "Budget-Beschluss"))
        var b = SyntheticMeeting.make(profile: .point); b.id = "b"; b.title = "Jour fixe POINT"
        b.startedAt = a.startedAt.addingTimeInterval(-86_400)
        return [b, a]
    }

    @Test("Findet Titel, Notiz, Moment und Transkript mit Zitat-Snippet, ohne Groß-/Kleinschreibung und Umlaute")
    func findsEverywhere() throws {
        let r = MeetingSearch.search("BUDGET", in: Self.meetings(), includeProtected: true)
        let fields = Set(r.hits.map(\.field))
        #expect(fields.isSuperset(of: [.note, .transcript, .highlight]))
        let t = try #require(r.hits.first { $0.field == .transcript })
        #expect(t.refId != nil && t.t != nil && t.speaker != nil)
        let hit = Array(t.snippet)[t.match].map(String.init).joined()
        #expect(MeetingSearch.fold(hit) == "budget")
        // neueres Meeting zuerst, im Meeting Titel/Moment/Notiz vor Transkript
        #expect(r.hits.first?.meetingId == "a")
        let ranks = r.hits.filter { $0.meetingId == "a" }.map(\.field)
        #expect(ranks.first == .highlight && ranks.last == .transcript)
        #expect(MeetingSearch.search("yoga planung", in: Self.meetings(), includeProtected: true).hits.contains { $0.field == .title })
        #expect(MeetingSearch.search("ubung", in: [], includeProtected: true).hits.isEmpty)
        #expect(MeetingSearch.fold("Übung Straße") == "ubung strasse")
    }

    @Test("Geschützte Profile werden ohne Freigabe gar nicht durchsucht (Trefferzahl verrät nichts)")
    func protectedNotSearched() {
        let r = MeetingSearch.search("Budget", in: Self.meetings(), includeProtected: false)
        #expect(!r.hits.contains { $0.meetingId == "b" } && r.withheldMeetings == 1)
        let f = MeetingSearch.search("Budget", in: Self.meetings(), includeProtected: true, filter: .init(profiles: [.point], fields: [.note]))
        #expect(!f.hits.isEmpty && f.hits.allSatisfy { $0.meetingId == "b" && $0.field == .note })
    }

    @Test func limitKeepsFieldOrderAndCountsProtectedMeetingsBeyondLastHit() {
        var meetings = Self.meetings()
        meetings[1].title = "Budget"
        var older = meetings[1]
        older.id = "c"
        older.startedAt = older.startedAt.addingTimeInterval(-172_800)
        meetings.insert(older, at: 0)
        let all = MeetingSearch.search("budget", in: meetings, includeProtected: false)
        #expect(all.hits.map(\.field) == [.title, .highlight, .note, .transcript, .title, .highlight, .note, .transcript])
        for limit in -1...9 {
            let page = MeetingSearch.search("budget", in: meetings, includeProtected: false, limit: limit)
            #expect(page.hits == Array(all.hits.prefix(max(0, limit))))
            #expect(page.withheldMeetings == 1)
        }
    }

    @Test("Snippet kürzt an Wortgrenzen mit …")
    func snippet() throws {
        let text = String(repeating: "Wort ", count: 40) + "Hallenmiete bleibt gleich " + String(repeating: "Ende ", count: 40)
        let (s, r) = try #require(MeetingSearch.snippet(text, terms: ["hallenmiete"]))
        #expect(s.hasPrefix("… ") && s.hasSuffix(" …") && s.count < 160)
        #expect(String(Array(s)[r]) == "Hallenmiete")
    }
}

@Suite("RAM-Puffer über einen Gerätewechsel")
struct BufferDiscontinuityTests {
    @Test("Überlauf über zwei Gerätewechsel markiert nur verdrängte Aufnahmezeit")
    func evictionAcrossOutages() throws {
        let b = MemoryOnlyAudioBuffer(blockSeconds: 1)
        b.append(Self.tone(0.5), t: 1)
        b.append(Self.tone(0.5), t: 8)
        b.append(Self.tone(2.5), t: 15)
        let lost = b.takeEvictions()
        #expect(lost.map(\.t0) == [1, 8, 15])
        #expect(lost.map(\.t1) == [1.5, 8.5, 15.5])
        #expect(b.takeEvictions().isEmpty)
        #expect(b.takeBlock(force: true)?.t == 15.5)
        #expect(b.takeBlock(force: true)?.t == 16.5)
    }

    static func tone(_ s: Double) -> [Int16] { (0..<Int(s * 16_000)).map { Int16(sin(Double($0) * 0.07) * 6_000) } }

    @Test("Audio nach einer 2,25-s-Lücke bekommt seine echte Meeting-Zeit, Stücke laufen nie über den Wechsel")
    func timestampsAfterGap() throws {
        let b = MemoryOnlyAudioBuffer(blockSeconds: 12)
        b.append(Self.tone(1.5), t: 3.5)       // altes Gerät bis 5,0 s, noch nicht abgeholt
        b.append(Self.tone(3), t: 7.25)        // neues Gerät ab 7,25 s
        let never: ([Int16]) -> Int? = { _ in nil }
        let first = try #require(b.takeChunk(cut: never))
        #expect(first.t == 3.5 && first.samples.count == 24_000)
        let second = try #require(b.takeBlock(force: true))
        #expect(second.t == 7.25 && second.samples.count == 48_000)
        #expect(b.bufferedSeconds == 0)
    }

    @Test("Jitter unter 0,5 s erzeugt keinen Schnitt; Verdrängung führt den Zeitsprung korrekt nach")
    func jitterAndEviction() throws {
        let b = MemoryOnlyAudioBuffer(blockSeconds: 1)
        b.append(Self.tone(0.5), t: 0)
        b.append(Self.tone(0.5), t: 0.8)       // 0,3 s Jitter: gleicher Abschnitt
        #expect(b.takeChunk(cut: { _ in nil }) == nil)
        b.append(Self.tone(1.5), t: 10)         // Zeitsprung, und mehr als 2 Blöcke: Ältestes verfällt
        let ev = b.takeEvictions()
        #expect(ev.count == 1 && ev[0].t0 == 0 && ev[0].t1 == 0.5)
        // Rest des alten Abschnitts (0,5 bis 1,0 s), dann das neue Gerät ab 10 s
        let old = try #require(b.takeBlock(force: true))
        #expect(old.t == 0.5 && old.samples.count == 8_000)
        let new = try #require(b.takeBlock(force: true))
        #expect(new.t == 10 && new.samples.count == 16_000)
        let tail = try #require(b.takeBlock(force: true))
        #expect(tail.t == 11 && tail.samples.count == 8_000)
    }
}
