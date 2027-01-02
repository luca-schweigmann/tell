import Foundation
import UIKit
import TellShared
import XCTest
@testable import Tell

@MainActor
class DeviceStoreTestCase: XCTestCase {
    func makeSync(in dir: URL) throws -> TellSyncController {
        let sync = TellSyncController(directory: dir.appendingPathComponent("sync", isDirectory: true), defaults: try makeDefaults())
        sync.bonjourEnabled = false
        return sync
    }

    func makeCompanion(in dir: URL, sync: TellSyncController? = nil) throws -> TellCompanionStore {
        TellCompanionStore(
            historyStore: TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir)),
            meetingStore: TellMeetingStore(directory: dir),
            glossaryStore: TellGlossaryStore(directory: dir),
            snippetStore: TellSnippetStore(directory: dir),
            sync: try sync ?? makeSync(in: dir)
        )
    }
}

@MainActor
final class DeviceSyncTests: DeviceStoreTestCase {
    func testProfileReadFailurePreservesDictationUploadAndReceivedCount() async throws {
        let dir = try makeTempDir()
        let phone = try makeCompanion(in: dir)
        phone.sync.setupNewVault()
        phone.sync.relayURLString = "https://relay.test"
        let key = try XCTUnwrap(phone.sync.store.key())
        let relay = RecordingRelay()
        let mac = try makeMac(in: dir, key: key, relay: relay)
        XCTAssertTrue(try mac.db.saveMeeting(MeetingDatabase.record(macMeeting()), updated: 1_780_002_000))
        try await mac.sync()
        phone.agents.update { $0.syncDictations = true }
        XCTAssertTrue(phone.recordDictation(text: "mobileText", source: .app, shareable: true))
        phone.sync.setProfileSync(true)
        try Data("{".utf8).write(to: phone.sync.store.dir.appendingPathComponent("profiles.json"))
        await phone.sync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        let lane = DictationSync(store: phone.sync.store, pairedKey: key, syncDictations: { true })
        XCTAssertEqual(relay.allBlobs().compactMap { try? lane.decode($0).text }, ["mobileText"])
        XCTAssertTrue(phone.sync.statusMessage?.contains("1 empfangen") == true, phone.sync.statusMessage ?? "nil")
        XCTAssertEqual(phone.sync.transportErrors, [String(localized: "Couldn’t sync dictation profiles.")])
    }

    private struct MacSide {
        let db: TellDatabase
        let store: TellSyncStore
        let relay: RecordingRelay
        let key: SyncKey

        func sync() async throws {
            let transport = TellRelayTransport(baseURL: URL(string: "https://relay.test")!, key: key, client: relay)
            try await SyncDatabaseBridge.sync(db: db, store: store, remotes: [("relay", transport)])
        }

        func meeting(_ id: String) throws -> Meeting? {
            try db.meeting(id).flatMap(MeetingDatabase.meeting)
        }
    }

    private func makeMac(in dir: URL, key: SyncKey, relay: RecordingRelay) throws -> MacSide {
        let macDir = dir.appendingPathComponent("mac", isDirectory: true)
        let db = try SyncDatabaseBridge.openStandard(in: macDir)
        let store = TellSyncStore(dir: macDir.appendingPathComponent("sync", isDirectory: true), device: "Mac")
        try store.enable(key: key)
        return MacSide(db: db, store: store, relay: relay, key: key)
    }

    private func macMeeting() -> Meeting {
        let owner = Attendee(name: "Luca")
        func segment(_ id: String, _ speaker: String, _ t0: Double, _ t1: Double, _ text: String) -> TranscriptSegment {
            TranscriptSegment(
                id: id, source: .microphone,
                attribution: SpeakerAttribution(speakerId: speaker, label: speaker, status: .confirmed, evidence: "Mac"),
                t0: t0, t1: t1, text: text, confidence: 0.92
            )
        }
        return Meeting(
            id: "m1",
            title: "Produktplanung",
            // A fractional start, as the Mac records it: `meetings-standard.json` keeps whole seconds only.
            startedAt: Date(timeIntervalSince1970: 1_780_000_000.375),
            endedAt: Date(timeIntervalSince1970: 1_780_000_000 + 1_260),
            profile: .privat,
            consent: ConsentRecord(mode: .consentAudio, givenAt: Date(timeIntervalSince1970: 1_780_000_005), by: .verbal,
                                   noticeText: "Tell transkribiert lokal mit."),
            owner: owner,
            attendees: [owner, Attendee(name: "Sam", email: "sam@example.com")],
            calendarEventTitle: "Planung Q1",
            segments: [
                segment("s001", "luca", 0.5, 4.25, "Wir starten mit dem Release am Dienstag."),
                segment("s002", "sam", 4.25, 9.75, "Ich kümmere mich um die Release-Notes."),
            ],
            notes: [
                MeetingNote(id: "n1", text: "Release Dienstag\nNotes von Sam", typedAtOffset: 3),
                MeetingNote(id: "n2", text: "Budget klären", typedAtOffset: 8),
            ],
            markers: [TimelineMarker(kind: .highlight, t: 4.0, detail: "Release"), TimelineMarker(kind: .gap, t: 6.0, detail: "Anruf")]
        )
    }

    func testFullMacIPhoneMeetingRoundtripIsLosslessAndMacTombstoneDeletesWithoutResurrection() async throws {
        let dir = try makeTempDir()
        let relay = RecordingRelay()

        // iPhone with its own Lokal meeting, which must never move.
        let phoneSync = try makeSync(in: dir.appendingPathComponent("phone"))
        phoneSync.setupNewVault()
        phoneSync.relayURLString = "https://relay.test"
        let key = try XCTUnwrap(phoneSync.store.key())
        var phone = try makeCompanion(in: dir.appendingPathComponent("phone"), sync: phoneSync)
        XCTAssertTrue(phone.addMeeting(TellMeeting(id: "point-1", title: "POINT intern", start: Date(), duration: 600,
                                                   isLocalOnly: true, localLabel: "POINT", notes: ["Vertraulich"])))

        // The real Mac: tell.db through SyncDatabaseBridge, its own replica store, same vault.
        let macDir = dir.appendingPathComponent("mac", isDirectory: true)
        let db = try SyncDatabaseBridge.openStandard(in: macDir)
        let macStore = TellSyncStore(dir: macDir.appendingPathComponent("sync", isDirectory: true), device: "Mac")
        try macStore.enable(key: key)
        let mac = MacSide(db: db, store: macStore, relay: relay, key: key)
        let original = macMeeting()
        let originalRecord = MeetingDatabase.record(original)
        XCTAssertTrue(try db.saveMeeting(originalRecord, updated: 1_780_002_000))
        try await mac.sync()

        // 1. Mac → iPhone.
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        XCTAssertNil(phoneSync.errorMessage, phoneSync.errorMessage ?? "")
        let received = try XCTUnwrap(phone.meetings.first { $0.id == "m1" })
        XCTAssertFalse(received.isLocalOnly)
        XCTAssertEqual(received.syncNotes?.map(\.id), ["m1/n1", "m1/n2"])
        XCTAssertEqual(received.notes, ["Release Dienstag", "Notes von Sam", "Budget klären"])
        XCTAssertEqual(received.syncSegments?.map(\.end), [4.25, 9.75])
        XCTAssertEqual(received.syncMeta, originalRecord.meta)
        XCTAssertEqual(received.transcript.map(\.text), original.segments.map(\.text))

        // Relaunch: everything below runs on what `meetings-standard.json` holds.
        phone = try makeCompanion(in: dir.appendingPathComponent("phone"), sync: phoneSync)
        phone.reloadAll()
        XCTAssertEqual(phone.meetings.first { $0.id == "m1" }?.syncNotes?.map(\.id), ["m1/n1", "m1/n2"])

        // 2. Re-export from the iPhone: both Mac note IDs, real ends, meta byte for byte.
        let export = TellSyncController.buildSyncSnapshot(glossary: phone.glossary, snippets: phone.snippets, meetings: phone.meetings)
        XCTAssertEqual(export.meetings.map(\.id), ["m1"], "the POINT meeting never enters the snapshot")
        XCTAssertEqual(export.notes.map(\.id), ["m1/n1", "m1/n2"])
        XCTAssertFalse(export.notes.contains { $0.id == "note-m1" })
        let segments = try XCTUnwrap(export.meetings.first?.segments)
        XCTAssertEqual(segments.map(\.start), [0.5, 4.25])
        XCTAssertEqual(segments.map(\.end), [4.25, 9.75])
        XCTAssertTrue(segments.allSatisfy { $0.end > $0.start })
        XCTAssertEqual(segments.map(\.speaker), ["luca", "sam"])
        XCTAssertEqual(export.meetings.first?.meta, originalRecord.meta)
        XCTAssertEqual(export.meetings.first?.started, 1_780_000_000.375, "the Mac's exact start survives a relaunch")

        // 3. iPhone → Mac → iPhone: zero tombstones, the Mac's meeting is unchanged.
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        try await mac.sync()
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        try await mac.sync()
        let roundtripped = try XCTUnwrap(try db.meeting("m1"))
        XCTAssertEqual(roundtripped, originalRecord, "Mac record survives the iPhone roundtrip identically")
        let macView = try XCTUnwrap(try mac.meeting("m1"))
        XCTAssertEqual(macView.notes.map(\.id), ["n1", "n2"])
        XCTAssertEqual(macView.attendees.map(\.name), ["Luca", "Sam"])
        XCTAssertEqual(macView.markers.count, 2)
        XCTAssertEqual(macView.endedAt, original.endedAt)
        XCTAssertEqual(macView.consent, original.consent)
        XCTAssertEqual(macView.segments.map(\.t1), [4.25, 9.75])
        let replica = SyncExport.snapshot(of: macStore.loadReplica(key: key).replica)
        XCTAssertEqual(replica.notes.map(\.id), ["m1/n1", "m1/n2"], "no note was tombstoned")
        XCTAssertNil(try db.meeting("point-1"))

        // 4. The Mac deletes the meeting: it leaves the iPhone and never comes back.
        XCTAssertTrue(try db.deleteMeeting("m1"))
        try await mac.sync()
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        XCTAssertNil(phoneSync.errorMessage, phoneSync.errorMessage ?? "")
        XCTAssertFalse(phone.meetings.contains { $0.id == "m1" })
        XCTAssertFalse(phone.meetingStore.loadRawStandard().contains { $0.id == "m1" }, "gone from meetings-standard.json too")
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        try await mac.sync()
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        XCTAssertFalse(phone.meetings.contains { $0.id == "m1" }, "no resurrection on the iPhone")
        XCTAssertNil(try db.meeting("m1"), "no resurrection on the Mac")
        XCTAssertEqual(phone.meetings.first { $0.id == "point-1" }?.localLabel, "POINT", "Lokal meeting untouched")
        XCTAssertNil(try db.meeting("point-1"))

        // Relay saw only sealed blobs.
        for blob in relay.allBlobs() {
            XCTAssertTrue(SyncEnvelope.hasSealedShape(blob))
            XCTAssertFalse(String(decoding: blob, as: UTF8.self).contains("Vertraulich"))
        }
    }

    func testIPhoneNotesGoToMainNoteAndLocalEditDuringRoundIsKept() throws {
        let dir = try makeTempDir()
        let phone = try makeCompanion(in: dir)
        // An iPhone meeting: its lines go out as `meetingID/main` (the Mac's prefix convention).
        let own = TellMeeting(id: "ios-1", title: "Standup", start: Date(timeIntervalSince1970: 1_780_000_000), duration: 120,
                              notes: ["Erste Zeile", "Zweite Zeile"],
                              transcript: [TellTranscriptTurn(speaker: "Luca", timestamp: "00:05", text: "Hallo"),
                                           TellTranscriptTurn(speaker: "Sam", timestamp: "00:40", text: "Tschüss")])
        let snapshot = TellSyncController.buildSyncSnapshot(glossary: TellGlossary(), snippets: TellSnippetBook(), meetings: [own])
        XCTAssertEqual(snapshot.notes.map(\.id), ["ios-1/main"])
        XCTAssertEqual(snapshot.notes.first?.text, "Erste Zeile\nZweite Zeile")
        XCTAssertEqual(snapshot.meetings.first?.segments.map(\.end), [40, 120], "a turn ends where the next starts, the last at the meeting's end")

        // A Mac meeting with a line added on the iPhone: Mac notes untouched, the line goes to /main.
        var mixed = TellMeeting(id: "m2", title: "Mac", start: Date(), notes: ["Mac-Notiz", "iPhone-Zeile"],
                                syncNotes: [TellSyncNote(id: "m2/n1", text: "Mac-Notiz")])
        mixed.syncSegments = []
        let mixedNotes = TellMeetingSync.notes(for: mixed, profile: .privat)
        XCTAssertEqual(mixedNotes.map(\.id), ["m2/main", "m2/n1"])
        XCTAssertEqual(mixedNotes.first { $0.id == "m2/n1" }?.text, "Mac-Notiz")
        XCTAssertEqual(mixedNotes.first { $0.id == "m2/main" }?.text, "iPhone-Zeile")

        // A meeting edited on the iPhone during the round keeps its edit; the round's version waits.
        XCTAssertTrue(phone.addMeeting(TellMeeting(id: "m3", title: "Alt", start: Date(timeIntervalSince1970: 100))))
        let baseline = try XCTUnwrap(phone.meetingsForSync())
        XCTAssertTrue(phone.addMeeting(TellMeeting(id: "m3", title: "Lokal geändert", start: Date(timeIntervalSince1970: 100))))
        try phone.applySyncedData(
            glossary: phone.glossary.syncData, snippets: [],
            meetings: [SyncMeeting(id: "m3", title: "Vom Mac", started: 100, profile: .privat)],
            meetingNotes: [], baseline: baseline
        )
        XCTAssertEqual(phone.meetings.first { $0.id == "m3" }?.title, "Lokal geändert")
    }

    func testFailedApplyThrowsKeepsMemoryAndDoesNotAdvanceTheRound() async throws {
        let dir = try makeTempDir()
        let phoneDir = dir.appendingPathComponent("phone", isDirectory: true)
        try FileManager.default.createDirectory(at: phoneDir, withIntermediateDirectories: true)
        let relay = RecordingRelay()
        let sender = try makeCompanion(in: dir.appendingPathComponent("sender", isDirectory: true))
        sender.sync.setupNewVault()
        sender.sync.relayURLString = "https://relay.test"
        let key = try XCTUnwrap(sender.sync.store.key())
        XCTAssertTrue(sender.addMeeting(TellMeeting(id: "mx", title: "Vom anderen Gerät", start: Date(timeIntervalSince1970: 50))))
        await sender.sync.syncNow(companion: sender, httpClient: relay, discoverSeconds: 0)

        let phoneSync = try makeSync(in: phoneDir)
        XCTAssertTrue(phoneSync.preparePairing(from: key.words.joined(separator: " ")))
        XCTAssertTrue(phoneSync.confirmPairing(expected: try XCTUnwrap(phoneSync.pendingPairing)))
        phoneSync.relayURLString = "https://relay.test"
        let phone = try makeCompanion(in: phoneDir, sync: phoneSync)

        // Direct apply on a folder that can't be written: throws, nothing changes in memory.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: phoneDir.path)
        XCTAssertThrowsError(try phone.applySyncedData(
            glossary: phone.glossary.syncData, snippets: [],
            meetings: [SyncMeeting(id: "mx", title: "Vom anderen Gerät", started: 50, profile: .privat)], meetingNotes: []
        ))
        XCTAssertTrue(phone.meetings.isEmpty)

        // A full round: the apply fails, the round reports it and the replica stays where it was.
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        XCTAssertNotNil(phoneSync.errorMessage)
        XCTAssertNil(phoneSync.lastSyncAt)
        XCTAssertTrue(phone.meetings.isEmpty)

        // Writable again: the next round brings the meeting (it was never booked as applied).
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: phoneDir.path)
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        XCTAssertNil(phoneSync.errorMessage, phoneSync.errorMessage ?? "")
        XCTAssertEqual(phone.meetings.map(\.id), ["mx"])
        XCTAssertEqual(phone.meetingStore.loadStandardOnly().map(\.id), ["mx"])
    }

    // MARK: - Unreadable or unwritable words and snippets

    func testDamagedWordsAndSnippetsStayAsTheyAreAndAreNeverSyncedAsDeleted() async throws {
        let dir = try makeTempDir()
        let relay = RecordingRelay()
        let before = try makeCompanion(in: dir)
        before.sync.setupNewVault()
        before.sync.relayURLString = "https://relay.test"
        XCTAssertTrue(before.addTerm("Birkenhof"))
        XCTAssertTrue(before.addSnippet(trigger: "mfg", text: "Mit freundlichen Grüßen"))
        await before.sync.syncNow(companion: before, httpClient: relay, discoverSeconds: 0)
        XCTAssertNil(before.sync.errorMessage, before.sync.errorMessage ?? "")
        let key = try XCTUnwrap(before.sync.store.key())
        let uploaded = relay.allBlobs().count

        let files = [before.glossaryStore.url, before.snippetStore.url]
        for damagedFile in files {
            let intact = try Data(contentsOf: damagedFile)
            let damaged = Data(intact.dropLast(3))
            try damaged.write(to: damagedFile)

            // The next launch reads the damaged file.
            let phone = try makeCompanion(in: dir, sync: before.sync)
            phone.reloadAll()
            let isGlossary = damagedFile == phone.glossaryStore.url
            XCTAssertEqual(phone.glossaryProblem, isGlossary ? .unreadable : nil)
            XCTAssertEqual(phone.snippetsProblem, isGlossary ? nil : .unreadable)

            if isGlossary {
                XCTAssertFalse(phone.addTerm("Neu"))
                XCTAssertFalse(phone.setAlias(heard: "noi", written: "Neu"))
                XCTAssertEqual(phone.rememberWord("Neu"), .invalid)
            } else {
                XCTAssertFalse(phone.addSnippet(trigger: "neu", text: "Neuer Text"))
            }
            XCTAssertThrowsError(try phone.applySyncedData(
                glossary: phone.glossary.syncData, snippets: [], meetingNotes: []
            ))
            XCTAssertEqual(try Data(contentsOf: damagedFile), damaged, "never replaced")

            await phone.sync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
            XCTAssertTrue(phone.sync.errorMessage?.contains("Es wird nichts gelöscht") == true, phone.sync.errorMessage ?? "nil")
            let replica = SyncExport.snapshot(of: phone.sync.store.loadReplica(key: key).replica)
            XCTAssertEqual(replica.glossary.terms, ["Birkenhof"], "no tombstone")
            XCTAssertEqual(replica.snippets.map(\.trigger), ["mfg"], "no tombstone")
            XCTAssertEqual(relay.allBlobs().count, uploaded, "nothing went out")

            // Readable again: the stored entries are taken over before anything is added.
            try intact.write(to: damagedFile)
            if isGlossary {
                XCTAssertTrue(phone.addTerm("Neu"))
                XCTAssertEqual(phone.glossaryStore.load().terms, ["Birkenhof", "Neu"])
                phone.removeWord(TellWordEntry(written: "Neu", heard: []))
            } else {
                XCTAssertTrue(phone.addSnippet(trigger: "neu", text: "Neuer Text"))
                XCTAssertEqual(phone.snippetStore.load().snippets.map(\.trigger), ["mfg", "neu"])
            }
            XCTAssertNil(phone.glossaryProblem)
            XCTAssertNil(phone.snippetsProblem)
        }
    }

    func testOnlyAMissingWordsFileCountsAsEmpty() throws {
        let dir = try makeTempDir()
        let glossaryStore = TellGlossaryStore(directory: dir)
        let snippetStore = TellSnippetStore(directory: dir)
        XCTAssertEqual(try snippetStore.loadForMutation(), TellSnippetBook())
        XCTAssertEqual(try glossaryStore.loadForMutation().terms, CustomVocabularySettings().terms)

        let damaged = Data("{\"terms\": [\"Birk".utf8)
        for url in [glossaryStore.url, snippetStore.url] { try damaged.write(to: url) }
        XCTAssertThrowsError(try snippetStore.loadForMutation())
        XCTAssertThrowsError(try glossaryStore.loadForMutation())
        XCTAssertThrowsError(try snippetStore.save(TellSnippetBook()))
        XCTAssertThrowsError(try glossaryStore.save(TellGlossary(), mirrorToCustomVocabulary: false))
        for url in [glossaryStore.url, snippetStore.url] { XCTAssertEqual(try Data(contentsOf: url), damaged) }

        // Dictation goes on without them.
        XCTAssertEqual(snippetStore.load(), TellSnippetBook())
        XCTAssertEqual(glossaryStore.load().terms, CustomVocabularySettings().terms)
    }

    func testAFailedSaveReportsFalseAndKeepsWordsAndSnippetsAsStored() throws {
        let dir = try makeTempDir()
        let phone = try makeCompanion(in: dir)
        XCTAssertTrue(phone.addTerm("Birkenhof"))
        XCTAssertTrue(phone.addSnippet(trigger: "mfg", text: "Mit freundlichen Grüßen"))
        let glossary = phone.glossary, snippets = phone.snippets
        var changes = 0
        phone.onLocalChange = { changes += 1 }

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        XCTAssertFalse(phone.addTerm("Neu"))
        XCTAssertFalse(phone.setAlias(heard: "birken hof", written: "Birkenhof"))
        XCTAssertEqual(phone.rememberWord("Neu"), .invalid)
        phone.removeWord(TellWordEntry(written: "Birkenhof", heard: []))
        XCTAssertFalse(phone.addSnippet(trigger: "neu", text: "Neuer Text"))
        phone.removeSnippet(try XCTUnwrap(snippets.snippets.first))
        XCTAssertEqual(phone.glossary, glossary)
        XCTAssertEqual(phone.snippets, snippets)
        XCTAssertEqual(phone.glossaryProblem, .notSaved)
        XCTAssertEqual(phone.snippetsProblem, .notSaved)
        XCTAssertEqual(changes, 0, "nothing to sync")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        XCTAssertTrue(phone.addTerm("Neu"))
        XCTAssertTrue(phone.addSnippet(trigger: "neu", text: "Neuer Text"))
        XCTAssertNil(phone.glossaryProblem)
        XCTAssertNil(phone.snippetsProblem)
        XCTAssertEqual(changes, 2)
    }

    func testARefusedSnippetSaysWhy() {
        var book = TellSnippetBook()
        XCTAssertTrue(book.add(trigger: "mfg", text: "Mit freundlichen Grüßen"))
        let longest = String(repeating: "a", count: TellSnippetBook.maxTriggerLength)
        XCTAssertEqual(book.rejection(trigger: " MFG "), .duplicate)
        XCTAssertEqual(book.rejection(trigger: longest + "a"), .tooLong)
        XCTAssertNil(book.rejection(trigger: longest))
        XCTAssertFalse(book.add(trigger: " MFG ", text: "Doppelt"))
        XCTAssertFalse(book.add(trigger: longest + "a", text: "Zu lang"))
        XCTAssertTrue(book.add(trigger: longest, text: "Passt"))
    }

    /// `TellWordsView` asks `rejection` again after a removal: „Schon in der Liste“ goes only with the duplicate itself.
    func testARemovedSnippetNoLongerRefusesItsTrigger() throws {
        let dir = try makeTempDir()
        let phone = try makeCompanion(in: dir)
        XCTAssertTrue(phone.addSnippet(trigger: "mfg", text: "Mit freundlichen Grüßen"))
        XCTAssertTrue(phone.addSnippet(trigger: "termin", text: "Passt dir Montag?"))
        let mfg = try XCTUnwrap(phone.snippets.snippets.first { $0.trigger == "mfg" })
        let termin = try XCTUnwrap(phone.snippets.snippets.first { $0.trigger == "termin" })

        phone.removeSnippet(termin)
        XCTAssertEqual(phone.snippets.rejection(trigger: "mfg"), .duplicate, "another snippet")

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        phone.removeSnippet(mfg)
        XCTAssertEqual(phone.snippets.rejection(trigger: "mfg"), .duplicate, "not removed")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        phone.removeSnippet(mfg)
        XCTAssertNil(phone.snippets.rejection(trigger: "mfg"))
        XCTAssertTrue(phone.addSnippet(trigger: "mfg", text: "Mit freundlichem Gruß"))
    }

    func testOfflineRoundReportsTransportErrorsAndAutoSyncGate() async throws {
        let dir = try makeTempDir()
        let phone = try makeCompanion(in: dir)
        phone.sync.setupNewVault()
        phone.sync.relayURLString = "https://relay.test"
        await phone.sync.syncNow(companion: phone, httpClient: FailingHTTPClient(), discoverSeconds: 0)
        XCTAssertEqual(phone.sync.transportErrors, ["Tell Relay nicht erreichbar"])
        XCTAssertNil(phone.sync.statusMessage, "never „Abgleich abgeschlossen (0/0)“ while offline")
        XCTAssertTrue(phone.sync.errorMessage?.contains("Tell Relay nicht erreichbar") == true)
        XCTAssertNil(phone.sync.lastSyncAt)

        // Auto-sync: due when connected and the last success is > 5 min old, not again within a minute.
        let now = Date()
        XCTAssertTrue(phone.sync.shouldAutoSync(now: now))
        phone.sync.autoSyncIfDue(companion: phone, now: now)
        XCTAssertFalse(phone.sync.shouldAutoSync(now: now.addingTimeInterval(30)))
        let idle = try makeSync(in: dir.appendingPathComponent("idle"))
        XCTAssertFalse(idle.shouldAutoSync(now: now), "never without a vault")
    }

    func testDeliberateUnlockOnlyForWiederhergestelltNeverForPointOrKunde() throws {
        let dir = try makeTempDir()
        let companion = try makeCompanion(in: dir)
        for (id, label) in [("rec", "Wiederhergestellt"), ("rec-old", "Lokal · Wiederhergestellt"), ("point", "POINT"),
                            ("kunde", "Kunde"), ("lokal", "Lokal"), ("custom", "Wiederhergestellt POINT"),
                            ("typed", "Wiederhergestellt")] {
            XCTAssertTrue(companion.addMeeting(TellMeeting(id: id, title: id, start: Date(), duration: 60, isLocalOnly: true, localLabel: label)))
        }
        // Only crash recovery's own lock carries the `.recovered` origin; „typed“ only has the same label.
        try companion.recordRecoveredLock(meetingID: "rec")
        try companion.recordRecoveredLock(meetingID: "rec-old")
        XCTAssertEqual(try companion.meetingStore.loadLockOrigins(), ["rec": .recovered, "rec-old": .recovered])
        func meeting(_ id: String) throws -> TellMeeting { try XCTUnwrap(companion.meetings.first { $0.id == id }) }

        for id in ["point", "kunde", "lokal", "custom", "typed"] {
            XCTAssertFalse(companion.canReleaseRecoveredLock(try meeting(id)), id)
            XCTAssertFalse(companion.releaseRecoveredLock(id: id), id)
            XCTAssertTrue(try meeting(id).isLocalOnly, id)
        }
        XCTAssertNotNil(try companion.meetingStore.loadLockedIDs()["point"])

        // A recovered meeting whose registry says POINT stays locked too.
        try companion.meetingStore.recordLockedIDs(["rec-old": "POINT"])
        XCTAssertFalse(companion.canReleaseRecoveredLock(try meeting("rec-old")))

        XCTAssertTrue(companion.canReleaseRecoveredLock(try meeting("rec")))
        XCTAssertTrue(companion.releaseRecoveredLock(id: "rec"))
        XCTAssertFalse(try meeting("rec").isLocalOnly)
        XCTAssertNil(try companion.meetingStore.loadLockedIDs()["rec"])
        XCTAssertEqual(companion.meetingsForSync()?.map(\.id), ["rec"])
        XCTAssertEqual(companion.meetingStore.loadStandardOnly().map(\.id), ["rec"])

        // Stays Standard after a relaunch; every other lock survives.
        let relaunched = try makeCompanion(in: dir)
        relaunched.reloadAll()
        XCTAssertEqual(relaunched.meetings.first { $0.id == "rec" }?.isLocalOnly, false)
        XCTAssertEqual(Set(relaunched.meetings.filter(\.isLocalOnly).map(\.id)), ["rec-old", "point", "kunde", "lokal", "custom", "typed"])
        XCTAssertNil(try relaunched.meetingStore.loadLockOrigins()["rec"], "a released lock leaves no origin behind")
    }

    func testRecoveredReleaseFailsClosedOnUnreadableManifestOrOrigins() throws {
        let dir = try makeTempDir()
        let companion = try makeCompanion(in: dir)
        let folder = companion.meetingStore.audioRoot.appendingPathComponent("rec-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertTrue(companion.addMeeting(TellMeeting(id: "rec", title: "rec", start: Date(), duration: 60, isLocalOnly: true,
                                                       localLabel: "Wiederhergestellt", audioDirectoryName: "rec-folder")))
        try companion.recordRecoveredLock(meetingID: "rec")
        func current() throws -> TellMeeting { try XCTUnwrap(companion.meetings.first { $0.id == "rec" }) }
        XCTAssertTrue(companion.canReleaseRecoveredLock(try current()), "no manifest at all: the registry decides")

        // A manifest that exists but can't be decoded refuses.
        let manifestURL = folder.appendingPathComponent(TellAudioSpool.manifestFilename)
        try Data("{kaputt".utf8).write(to: manifestURL)
        XCTAssertFalse(companion.canReleaseRecoveredLock(try current()))
        XCTAssertFalse(companion.releaseRecoveredLock(id: "rec"))
        XCTAssertTrue(try current().isLocalOnly)
        // One that exists but can't be read refuses too.
        try FileManager.default.removeItem(at: manifestURL)
        try FileManager.default.createDirectory(at: manifestURL, withIntermediateDirectories: true)
        XCTAssertFalse(companion.canReleaseRecoveredLock(try current()))
        try FileManager.default.removeItem(at: manifestURL)

        // An unreadable lock registry (label and origin live there together) refuses.
        let store = companion.meetingStore
        let registry = try Data(contentsOf: store.lockedIDsURL)
        try Data("{kaputt".utf8).write(to: store.lockedIDsURL)
        XCTAssertFalse(companion.canReleaseRecoveredLock(try current()))
        // A bare label from before Build 22 whose origin file can't be read refuses; with no origin at all it is manual.
        try Data(#"{"rec":"Wiederhergestellt"}"#.utf8).write(to: store.lockedIDsURL)
        try Data("{kaputt".utf8).write(to: store.lockOriginsURL)
        XCTAssertFalse(companion.canReleaseRecoveredLock(try current()))
        try FileManager.default.removeItem(at: store.lockOriginsURL)
        XCTAssertFalse(companion.canReleaseRecoveredLock(try current()), "the origin is gone: never released")
        try registry.write(to: store.lockedIDsURL)

        // The person locks it again by hand: no longer a recovery lock, even with the same label.
        try companion.recordRecoveredLock(meetingID: "rec")
        XCTAssertTrue(companion.canReleaseRecoveredLock(try current()))
        companion.lockMeeting(id: "rec", label: "Wiederhergestellt")
        XCTAssertFalse(companion.canReleaseRecoveredLock(try current()))
    }

    func testUnreadableStandardFileBlocksSaveAndSyncInsteadOfTombstones() async throws {
        let dir = try makeTempDir()
        let relay = RecordingRelay()
        let phoneSync = try makeSync(in: dir)
        phoneSync.setupNewVault()
        phoneSync.relayURLString = "https://relay.test"
        let key = try XCTUnwrap(phoneSync.store.key())
        let phone = try makeCompanion(in: dir, sync: phoneSync)
        XCTAssertTrue(phone.addMeeting(TellMeeting(id: "s1", title: "Planung", start: Date(timeIntervalSince1970: 1_780_000_000), duration: 60)))
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        XCTAssertNil(phoneSync.errorMessage, phoneSync.errorMessage ?? "")
        func replicaMeetings() -> [String] { SyncExport.snapshot(of: phoneSync.store.loadReplica(key: key).replica).meetings.map(\.id) }
        XCTAssertEqual(replicaMeetings(), ["s1"])

        for damage in ["garbage", "unreadable"] {
            let url = phone.meetingStore.standardURL
            let good = try Data(contentsOf: url)
            let replicaBefore = replicaMeetings()
            if damage == "garbage" {
                try Data("{kaputt".utf8).write(to: url)
            } else {
                // Exists, but reading it fails with something other than ENOENT.
                try FileManager.default.removeItem(at: url)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            }
            let relaunched = try makeCompanion(in: dir, sync: phoneSync)
            relaunched.reloadAll()
            XCTAssertFalse(relaunched.meetings.contains { $0.id == "s1" }, damage)
            XCTAssertTrue(relaunched.hasLockedLocalMeetings, damage)
            XCTAssertNil(relaunched.meetingsForSync(), "\(damage): an unread file is never „no meetings“")
            // A new meeting isn't saved now (it waits in memory for the next save, as with a full disk).
            XCTAssertFalse(relaunched.addMeeting(TellMeeting(id: "s2-\(damage)", title: "Neu", start: Date(), duration: 60)), damage)
            XCTAssertThrowsError(try relaunched.applySyncedData(glossary: relaunched.glossary.syncData, snippets: [], meetingNotes: []), damage)
            await phoneSync.syncNow(companion: relaunched, httpClient: relay, discoverSeconds: 0)
            XCTAssertNotNil(phoneSync.errorMessage, damage)
            XCTAssertEqual(replicaMeetings(), replicaBefore, "\(damage): nothing staged, no tombstone")
            XCTAssertTrue(replicaBefore.contains("s1"))
            // The file is exactly as it was.
            if damage == "garbage" {
                XCTAssertEqual(try Data(contentsOf: url), Data("{kaputt".utf8))
            } else {
                var isDirectory: ObjCBool = false
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue)
            }

            // Readable again: the meeting comes back, sync and saving work.
            try FileManager.default.removeItem(at: url)
            try good.write(to: url)
            XCTAssertTrue(relaunched.meetingsForSync()?.contains { $0.id == "s1" } == true, damage)
            XCTAssertTrue(relaunched.meetings.contains { $0.id == "s2-\(damage)" }, "the meeting made meanwhile is kept")
            await phoneSync.syncNow(companion: relaunched, httpClient: relay, discoverSeconds: 0)
            XCTAssertNil(phoneSync.errorMessage, phoneSync.errorMessage ?? "")
            XCTAssertTrue(replicaMeetings().contains("s1"))
            XCTAssertTrue(relaunched.meetingStore.loadStandardOnly().contains { $0.id == "s1" }, "the file holds s1 again")
        }
        // A missing file is an empty one (ENOENT only).
        try FileManager.default.removeItem(at: phone.meetingStore.standardURL)
        XCTAssertEqual(try phone.meetingStore.loadRawStandardThrowing(), [])
    }

    func testMacTombstoneWithPendingTranscriptionLocksLocallyAndNeverExportsAgain() async throws {
        let dir = try makeTempDir()
        let relay = RecordingRelay()
        let phoneSync = try makeSync(in: dir.appendingPathComponent("phone"))
        phoneSync.setupNewVault()
        phoneSync.relayURLString = "https://relay.test"
        let key = try XCTUnwrap(phoneSync.store.key())
        let phone = try makeCompanion(in: dir.appendingPathComponent("phone"), sync: phoneSync)
        let mac = try makeMac(in: dir, key: key, relay: relay)

        // An iPhone recording with its transcript still pending reaches the Mac.
        let folder = phone.meetingStore.audioRoot.appendingPathComponent("p1-audio", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 128).write(to: folder.appendingPathComponent("chunk-001.wav"))
        XCTAssertTrue(phone.addMeeting(TellMeeting(id: "p1", title: "Unterwegs", start: Date(timeIntervalSince1970: 1_780_000_000),
                                                   duration: 600, notes: ["Notiz"], audioChunkCount: 1,
                                                   audioDirectoryName: "p1-audio", needsTranscription: true)))
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        try await mac.sync()
        XCTAssertNotNil(try mac.db.meeting("p1"))

        // The Mac deletes it; the iPhone still has audio to transcribe.
        XCTAssertTrue(try mac.db.deleteMeeting("p1"))
        try await mac.sync()
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        XCTAssertNil(phoneSync.errorMessage, phoneSync.errorMessage ?? "")
        let kept = try XCTUnwrap(phone.meetings.first { $0.id == "p1" }, "the audio stays recoverable")
        XCTAssertTrue(kept.isLocalOnly)
        XCTAssertEqual(kept.localLabel, TellCompanionStore.removedOnMacLabel)
        XCTAssertTrue(kept.needsTranscription)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertEqual(try phone.meetingStore.loadLockedIDs()["p1"], TellCompanionStore.removedOnMacLabel, "locked for good")
        XCTAssertFalse(phone.meetingsForSync()?.contains { $0.id == "p1" } ?? true)

        // Transcription finishes later: still never exported, the Mac never gets it back.
        XCTAssertTrue(phone.mergeMeetingTranscript(id: "p1", chunkTurns: [TellTranscriptTurn(speaker: "Luca", timestamp: "00:01", text: "Hallo")], completed: true))
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        try await mac.sync()
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        try await mac.sync()
        XCTAssertNil(try mac.db.meeting("p1"), "no resurrection on the Mac")
        let export = TellSyncController.buildSyncSnapshot(glossary: phone.glossary, snippets: phone.snippets, meetings: phone.meetings)
        XCTAssertFalse(export.meetings.contains { $0.id == "p1" })
        let relaunched = try makeCompanion(in: dir.appendingPathComponent("phone"), sync: phoneSync)
        relaunched.reloadAll()
        XCTAssertEqual(relaunched.meetings.first { $0.id == "p1" }?.isLocalOnly, true)
        XCTAssertFalse(relaunched.meetingsForSync()?.contains { $0.id == "p1" } ?? true)
    }

    func testFailedFolderDeletionAfterTombstoneIsBookedRetriedAndNeverRecovered() throws {
        let dir = try makeTempDir()
        let phone = try makeCompanion(in: dir)
        let folder = phone.meetingStore.audioRoot.appendingPathComponent("f1-audio", isDirectory: true)
        let stuck = folder.appendingPathComponent("stuck", isDirectory: true)
        try FileManager.default.createDirectory(at: stuck, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 64).write(to: stuck.appendingPathComponent("x"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: stuck.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stuck.path) }
        XCTAssertTrue(phone.addMeeting(TellMeeting(id: "f1", title: "Weg", start: Date(timeIntervalSince1970: 100), duration: 60,
                                                   audioDirectoryName: "f1-audio")))
        let baseline = try XCTUnwrap(phone.meetingsForSync())

        // The other device deleted it: gone from the list, the folder can't go yet and stays booked.
        try phone.applySyncedData(glossary: phone.glossary.syncData, snippets: [], meetings: [], meetingNotes: [], baseline: baseline)
        XCTAssertFalse(phone.meetings.contains { $0.id == "f1" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertEqual(try phone.meetingStore.loadPendingFolderDeletions(), ["f1": "f1-audio"])
        XCTAssertEqual(phone.foldersPendingDeletion()?.map(\.lastPathComponent), ["f1-audio"], "launch recovery skips it")

        // A relaunch retries; still stuck, still booked, never back in the list.
        let relaunched = try makeCompanion(in: dir)
        relaunched.reloadAll()
        XCTAssertFalse(relaunched.meetings.contains { $0.id == "f1" })
        XCTAssertEqual(try relaunched.meetingStore.loadPendingFolderDeletions(), ["f1": "f1-audio"])

        // Deletable again: the next try removes folder and booking.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stuck.path)
        relaunched.retryPendingFolderDeletions()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertEqual(try relaunched.meetingStore.loadPendingFolderDeletions(), [:])
        XCTAssertFalse(FileManager.default.fileExists(atPath: relaunched.meetingStore.pendingFolderDeletionsURL.path))
    }

    func testLegacyMeetingUpgradeAdoptsBaseBeforeProfileSoGenaiAndNoteIDsSurvive() async throws {
        let dir = try makeTempDir()
        let relay = RecordingRelay()
        let phoneSync = try makeSync(in: dir.appendingPathComponent("phone"))
        phoneSync.setupNewVault()
        phoneSync.relayURLString = "https://relay.test"
        let key = try XCTUnwrap(phoneSync.store.key())
        var phone = try makeCompanion(in: dir.appendingPathComponent("phone"), sync: phoneSync)
        let mac = try makeMac(in: dir, key: key, relay: relay)
        var genai = macMeeting()
        genai.profile = .genai
        let record = MeetingDatabase.record(genai)
        XCTAssertTrue(try mac.db.saveMeeting(record, updated: 1_780_002_000))
        try await mac.sync()
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        XCTAssertEqual(phone.meetings.first { $0.id == "m1" }?.syncProfile, .genai)

        // What a Build 21 iPhone stored: no sync fields at all.
        var build21 = try XCTUnwrap(phone.meetings.first { $0.id == "m1" })
        build21.syncNotes = nil
        build21.syncSegments = nil
        build21.syncMeta = nil
        build21.syncProfile = nil
        build21.syncStarted = nil
        XCTAssertTrue(phone.addMeeting(build21))
        phone = try makeCompanion(in: dir.appendingPathComponent("phone"), sync: phoneSync)
        phone.reloadAll()
        XCTAssertNil(phone.meetings.first { $0.id == "m1" }?.syncProfile)

        let base = SyncExport.snapshot(of: phoneSync.store.loadReplica(key: key).replica)
        let export = TellSyncController.buildSyncSnapshot(glossary: phone.glossary, snippets: phone.snippets, meetings: phone.meetings, base: base)
        XCTAssertEqual(export.meetings.first?.profile, .genai, "adopted first, so never sent back as privat")
        XCTAssertEqual(export.notes.map(\.id), ["m1/n1", "m1/n2"])
        XCTAssertTrue(export.notes.allSatisfy { $0.profile == .genai })
        XCTAssertEqual(export.meetings.first?.meta, record.meta)

        // A full round leaves the Mac's record exactly as it was.
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        XCTAssertNil(phoneSync.errorMessage, phoneSync.errorMessage ?? "")
        try await mac.sync()
        XCTAssertEqual(try mac.db.meeting("m1"), record)
        XCTAssertEqual(try mac.meeting("m1")?.profile, .genai)
        XCTAssertEqual(try mac.meeting("m1")?.notes.map(\.id), ["n1", "n2"])
    }

    func testIPhoneEditAndDeleteReachMacAndMacPointSwitchRemovesFromIPhone() async throws {
        let dir = try makeTempDir()
        let relay = RecordingRelay()
        let phoneSync = try makeSync(in: dir.appendingPathComponent("phone"))
        phoneSync.setupNewVault()
        phoneSync.relayURLString = "https://relay.test"
        let key = try XCTUnwrap(phoneSync.store.key())
        let phone = try makeCompanion(in: dir.appendingPathComponent("phone"), sync: phoneSync)
        let mac = try makeMac(in: dir, key: key, relay: relay)
        let m1 = MeetingDatabase.record(macMeeting())
        var other = macMeeting()
        other.id = "m2"
        other.title = "Vertrieb"
        other.notes = [MeetingNote(id: "n1", text: "Angebot", typedAtOffset: 2)]
        XCTAssertTrue(try mac.db.saveMeeting(m1, updated: 1_780_002_000))
        XCTAssertTrue(try mac.db.saveMeeting(MeetingDatabase.record(other), updated: 1_780_002_000))
        try await mac.sync()
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        XCTAssertEqual(Set(phone.meetings.map(\.id)), ["m1", "m2"])

        // iPhone note and title edit → Mac TellDatabase → iPhone.
        var edited = try XCTUnwrap(phone.meetings.first { $0.id == "m1" })
        edited.notes.append("iPhone-Notiz")
        edited.title = "Produktplanung Q1"
        XCTAssertTrue(phone.addMeeting(edited))
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        try await mac.sync()
        let onMac = try XCTUnwrap(try mac.meeting("m1"))
        XCTAssertEqual(onMac.title, "Produktplanung Q1")
        XCTAssertEqual(onMac.notes.map(\.id).sorted(), ["main", "n1", "n2"])
        XCTAssertEqual(onMac.notes.first { $0.id == "main" }?.text, "iPhone-Notiz")
        XCTAssertEqual(onMac.notes.first { $0.id == "n1" }?.text, "Release Dienstag\nNotes von Sam")
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        let back = try XCTUnwrap(phone.meetings.first { $0.id == "m1" })
        XCTAssertEqual(back.notes.filter { $0 == "iPhone-Notiz" }.count, 1, "never doubled on the way back")
        XCTAssertEqual(back.syncNotes?.map(\.id), ["m1/main", "m1/n1", "m1/n2"])
        XCTAssertEqual(back.title, "Produktplanung Q1")

        // iPhone delete → Mac tombstone.
        XCTAssertTrue(phone.deleteMeeting(id: "m1"))
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        try await mac.sync()
        XCTAssertNil(try mac.db.meeting("m1"), "deleted on the Mac too")

        // Mac switches m2 from privat to POINT: it moves from tell.db to tell-protected.db (tell.db refuses POINT).
        var pointed = other
        pointed.profile = .point
        XCTAssertThrowsError(try mac.db.saveMeeting(MeetingDatabase.record(pointed), updated: 1_780_003_000))
        let protected = try TellDatabase.open(.protected, in: dir.appendingPathComponent("mac", isDirectory: true))
        XCTAssertTrue(try protected.saveMeeting(MeetingDatabase.record(pointed), updated: 1_780_003_000))
        XCTAssertTrue(try mac.db.deleteMeeting("m2"))
        try await mac.sync()
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        XCTAssertNil(phoneSync.errorMessage, phoneSync.errorMessage ?? "")
        XCTAssertFalse(phone.meetings.contains { $0.id == "m2" }, "a POINT meeting never stays on the iPhone")
        XCTAssertFalse(phone.meetingStore.loadRawStandard().contains { $0.id == "m2" })
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        try await mac.sync()
        XCTAssertNil(try mac.db.meeting("m2"), "never back in tell.db")
        XCTAssertEqual(try protected.meeting("m2").flatMap(MeetingDatabase.meeting)?.profile, .point, "the Mac keeps its POINT meeting")
        for blob in relay.allBlobs() {
            XCTAssertFalse(String(decoding: blob, as: UTF8.self).contains("Angebot"))
        }
    }

    func testLocalEditDuringRoundMergesWithNewMacNoteAndSecondRoundConverges() async throws {
        let dir = try makeTempDir()
        let relay = RecordingRelay()
        let phoneSync = try makeSync(in: dir.appendingPathComponent("phone"))
        phoneSync.setupNewVault()
        phoneSync.relayURLString = "https://relay.test"
        let key = try XCTUnwrap(phoneSync.store.key())
        let phone = try makeCompanion(in: dir.appendingPathComponent("phone"), sync: phoneSync)
        let mac = try makeMac(in: dir, key: key, relay: relay)
        XCTAssertTrue(try mac.db.saveMeeting(MeetingDatabase.record(macMeeting()), updated: 1_780_002_000))
        try await mac.sync()
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)

        // The Mac adds an independent note.
        var withNote = macMeeting()
        withNote.notes.append(MeetingNote(id: "n3", text: "Neue Mac-Notiz", typedAtOffset: 9))
        XCTAssertTrue(try mac.db.saveMeeting(MeetingDatabase.record(withNote), updated: 1_780_003_000))
        try await mac.sync()

        // While the iPhone's round is on the wire, a line is added here.
        relay.onNextRequest = {
            await MainActor.run {
                guard var current = phone.meetings.first(where: { $0.id == "m1" }) else { return }
                current.notes.append("iPhone-Zeile")
                _ = phone.addMeeting(current)
            }
        }
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        XCTAssertNil(phoneSync.errorMessage, phoneSync.errorMessage ?? "")
        let merged = try XCTUnwrap(phone.meetings.first { $0.id == "m1" })
        XCTAssertTrue(merged.notes.contains("Neue Mac-Notiz"), "the Mac's new note is never skipped")
        XCTAssertTrue(merged.notes.contains("iPhone-Zeile"), "the edit made during the round stays")
        XCTAssertEqual(merged.syncNotes?.map(\.id), ["m1/n1", "m1/n2", "m1/n3"])
        XCTAssertEqual(phone.meetingStore.loadStandardOnly().first { $0.id == "m1" }?.notes, merged.notes, "on disk")

        // Second round: both sides converge, every note keeps its ID.
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        try await mac.sync()
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        let onMac = try XCTUnwrap(try mac.meeting("m1"))
        XCTAssertEqual(onMac.notes.map(\.id).sorted(), ["main", "n1", "n2", "n3"])
        XCTAssertEqual(onMac.notes.first { $0.id == "main" }?.text, "iPhone-Zeile")
        XCTAssertEqual(onMac.notes.first { $0.id == "n3" }?.text, "Neue Mac-Notiz")
        let final = try XCTUnwrap(phone.meetings.first { $0.id == "m1" })
        XCTAssertEqual(final.notes.filter { $0 == "iPhone-Zeile" }.count, 1)
        XCTAssertEqual(final.syncNotes?.map(\.id), ["m1/main", "m1/n1", "m1/n2", "m1/n3"])
    }

    func testMacDeleteWinsOverLocalEditDuringRoundAndNeverComesBack() async throws {
        let dir = try makeTempDir()
        let relay = RecordingRelay()
        let phoneSync = try makeSync(in: dir.appendingPathComponent("phone"))
        phoneSync.setupNewVault()
        phoneSync.relayURLString = "https://relay.test"
        let key = try XCTUnwrap(phoneSync.store.key())
        let phone = try makeCompanion(in: dir.appendingPathComponent("phone"), sync: phoneSync)
        let mac = try makeMac(in: dir, key: key, relay: relay)
        XCTAssertTrue(try mac.db.saveMeeting(MeetingDatabase.record(macMeeting()), updated: 1_780_002_000))
        try await mac.sync()
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        XCTAssertTrue(phone.meetings.contains { $0.id == "m1" })

        // The Mac deletes it; while the iPhone's next round is on the wire, a note line is added here.
        XCTAssertTrue(try mac.db.deleteMeeting("m1"))
        try await mac.sync()
        relay.onNextRequest = {
            await MainActor.run {
                guard var current = phone.meetings.first(where: { $0.id == "m1" }) else { return }
                current.notes.append("iPhone-Zeile")
                _ = phone.addMeeting(current)
            }
        }
        await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
        XCTAssertNil(phoneSync.errorMessage, phoneSync.errorMessage ?? "")
        XCTAssertFalse(phone.meetings.contains { $0.id == "m1" }, "the tombstone is handled before the local edit")
        XCTAssertFalse(phone.meetingStore.loadStandardOnly().contains { $0.id == "m1" })

        // Later rounds never send it out again.
        for _ in 0..<2 {
            await phoneSync.syncNow(companion: phone, httpClient: relay, discoverSeconds: 0)
            try await mac.sync()
        }
        XCTAssertNil(try mac.db.meeting("m1"), "no resurrection on the Mac")
    }

    func testTombstoneLocksForGoodWhenTranscriptionWasOpenAtStagingOrArrivedMeanwhile() throws {
        for scenario in ["offenBeimStaging", "offenBeimEmpfang", "neuerAbschnitt"] {
            let dir = try makeTempDir()
            let phone = try makeCompanion(in: dir)
            XCTAssertTrue(phone.addMeeting(TellMeeting(
                id: "t1", title: "Unterwegs", start: Date(timeIntervalSince1970: 1_780_000_000), duration: 600,
                audioChunkCount: 2, audioDirectoryName: "t1-audio", needsTranscription: scenario != "neuerAbschnitt"
            )))
            let baseline = try XCTUnwrap(phone.meetingsForSync())
            let turn = TellTranscriptTurn(speaker: "Luca", timestamp: "00:01", text: "Hallo")
            switch scenario {
            case "offenBeimStaging":
                // Transcribed while the round ran: pending at staging, done on receipt.
                XCTAssertTrue(phone.mergeMeetingTranscript(id: "t1", chunkTurns: [turn], completed: true))
            case "neuerAbschnitt":
                XCTAssertTrue(phone.mergeMeetingTranscript(id: "t1", chunkTurns: [turn], completed: false))
            default:
                break
            }

            // The other device deleted it (or made it `POINT`): gone from the merged state.
            try phone.applySyncedData(glossary: phone.glossary.syncData, snippets: [], meetings: [], meetingNotes: [], baseline: baseline)
            let kept = try XCTUnwrap(phone.meetings.first { $0.id == "t1" }, scenario)
            XCTAssertTrue(kept.isLocalOnly, scenario)
            XCTAssertEqual(kept.localLabel, TellCompanionStore.removedOnMacLabel, scenario)
            XCTAssertEqual(try phone.meetingStore.loadLockedIDs()["t1"], TellCompanionStore.removedOnMacLabel, scenario)
            XCTAssertEqual(phone.meetingsForSync()?.contains { $0.id == "t1" }, false, scenario)

            let relaunched = try makeCompanion(in: dir)
            relaunched.reloadAll()
            XCTAssertEqual(relaunched.meetings.first { $0.id == "t1" }?.isLocalOnly, true, scenario)
            XCTAssertEqual(relaunched.meetingsForSync()?.contains { $0.id == "t1" }, false, "\(scenario): never exported")
        }
    }

    func testManualLockSavesOriginAndLabelTogetherOrLeavesEverythingAsItWas() throws {
        let dir = try makeTempDir()
        let companion = try makeCompanion(in: dir)
        XCTAssertTrue(companion.addMeeting(TellMeeting(id: "rec", title: "rec", start: Date(), duration: 60, isLocalOnly: true,
                                                       localLabel: "Wiederhergestellt")))
        try companion.recordRecoveredLock(meetingID: "rec")
        func current() throws -> TellMeeting { try XCTUnwrap(companion.meetings.first { $0.id == "rec" }) }
        XCTAssertTrue(companion.canReleaseRecoveredLock(try current()))
        let store = companion.meetingStore
        let fm = FileManager.default
        XCTAssertEqual(try store.loadLockMarkers()["rec"], .init(label: "Wiederhergestellt", origin: .recovered))
        XCTAssertFalse(fm.fileExists(atPath: store.lockOriginsURL.path), "no second file to keep in step")

        // The registry can't be saved: nothing changes, no confirmation, the origin is exactly as before.
        let registry = try Data(contentsOf: store.lockedIDsURL)
        try fm.removeItem(at: store.lockedIDsURL)
        for url in [store.lockedIDsURL, store.pendingLockedIDsURL] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        XCTAssertFalse(companion.lockMeeting(id: "rec", label: "POINT"))
        XCTAssertEqual(try current().localLabel, "Wiederhergestellt")
        for url in [store.lockedIDsURL, store.pendingLockedIDsURL] { try fm.removeItem(at: url) }
        try registry.write(to: store.lockedIDsURL)
        XCTAssertEqual(try store.loadLockMarkers()["rec"], .init(label: "Wiederhergestellt", origin: .recovered))
        XCTAssertTrue(companion.canReleaseRecoveredLock(try current()))

        // Saved: the person's lock is `.manual`, even with the recovery label typed by hand.
        XCTAssertTrue(companion.lockMeeting(id: "rec", label: "Wiederhergestellt"))
        XCTAssertEqual(try store.loadLockMarkers()["rec"], .init(label: "Wiederhergestellt", origin: .manual))
        XCTAssertNil(try store.loadLockOrigins()["rec"])
        XCTAssertFalse(companion.canReleaseRecoveredLock(try current()))
    }

    func testLegacyLockRegistryKeepsItsOriginsAndMovesToOneEntryOnTheNextLock() throws {
        let dir = try makeTempDir()
        let companion = try makeCompanion(in: dir)
        for (id, label) in [("rec", "Wiederhergestellt"), ("man", "Lokal")] {
            XCTAssertTrue(companion.addMeeting(TellMeeting(id: id, title: id, start: Date(), duration: 60, isLocalOnly: true, localLabel: label)))
        }
        let store = companion.meetingStore
        // Before Build 22: bare labels, origins in a file of their own.
        try Data(#"{"man":"Lokal","rec":"Wiederhergestellt"}"#.utf8).write(to: store.lockedIDsURL)
        try Data(#"{"rec":"recovered"}"#.utf8).write(to: store.lockOriginsURL)

        let relaunched = try makeCompanion(in: dir)
        relaunched.reloadAll()
        func meeting(_ id: String) throws -> TellMeeting { try XCTUnwrap(relaunched.meetings.first { $0.id == id }) }
        XCTAssertTrue(relaunched.addMeeting(TellMeeting(id: "std", title: "std", start: Date(), duration: 60)))
        XCTAssertEqual(try store.loadLockOrigins(), ["rec": .recovered])
        XCTAssertEqual(try store.loadLockMarkers()["rec"], .init(label: "Wiederhergestellt", origin: nil), "a save keeps a bare label")
        XCTAssertTrue(relaunched.canReleaseRecoveredLock(try meeting("rec")))
        XCTAssertFalse(relaunched.canReleaseRecoveredLock(try meeting("man")))

        // The person relabels it: one entry with label and `.manual`; the old origin file no longer counts for it.
        XCTAssertTrue(relaunched.lockMeeting(id: "rec", label: "Kunde"))
        XCTAssertEqual(try store.loadLockMarkers()["rec"], .init(label: "Kunde", origin: .manual))
        XCTAssertEqual(try store.loadLockOrigins(), [:])

        // A damaged old origin file fails closed only while a bare label still needs it.
        try Data("{kaputt".utf8).write(to: store.lockOriginsURL)
        XCTAssertThrowsError(try store.loadLockOrigins())
        try store.recordManualLock(meetingID: "man", label: "Lokal")
        XCTAssertEqual(try store.loadLockOrigins(), [:])

        // While the registry is unreadable, a recovery lock waits in the pending file with its origin.
        let registry = try Data(contentsOf: store.lockedIDsURL)
        try Data("{kaputt".utf8).write(to: store.lockedIDsURL)
        try store.recordRecoveredLock(meetingID: "late", label: "Wiederhergestellt")
        try store.recordLockedIDs(["man": "Lokal"])
        try registry.write(to: store.lockedIDsURL)
        XCTAssertEqual(try store.loadLockMarkers()["late"], .init(label: "Wiederhergestellt", origin: .recovered))
        XCTAssertEqual(try store.loadLockMarkers()["man"], .init(label: "Lokal", origin: .manual), "a label-only update keeps the origin")
    }

    func testParallelNoteMergeKeepsRepeatedLocalLines() {
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["A"], local: ["A", "Ja", "Ja"], remote: ["A", "B"]), ["A", "B", "Ja", "Ja"])
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["Ja"], local: ["Ja", "Ja"], remote: ["Ja", "B"]), ["Ja", "B", "Ja"])
        // The same line added on both sides at once counts once per side's copy, not twice.
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["A"], local: ["A", "Ja"], remote: ["A", "Ja"]), ["A", "Ja"])
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["A"], local: ["A", "Ja", "Ja"], remote: ["A", "Ja"]), ["A", "Ja", "Ja"])
        // Removed here, still removed.
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["A", "Ja", "Ja"], local: ["A", "Ja"], remote: ["A", "Ja", "Ja", "B"]), ["A", "Ja", "B"])
    }

    /// P2: the same copy removed on both sides at once is one deletion, not two.
    func testSharedNoteDeletionIsCountedOnce() {
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["A", "A"], local: ["A"], remote: ["A"]), ["A"])
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["A", "A", "A"], local: ["A"], remote: ["A", "A"]), ["A"], "max, not sum")
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["A", "A"], local: [], remote: ["A"]), [])
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["A", "B"], local: ["B"], remote: ["B", "C"]), ["B", "C"])
        XCTAssertEqual(TellMeetingSync.mergedLines(staged: ["A", "A"], local: ["A", "N"], remote: ["A"]), ["A", "N"])
    }

    func testMacRemovedMeetingIDIsBarredForGoodAcrossRelaunch() throws {
        let dir = try makeTempDir()
        let phone = try makeCompanion(in: dir)
        let start = Date(timeIntervalSince1970: 1_780_000_000)
        XCTAssertTrue(phone.addMeeting(TellMeeting(id: "gone", title: "Weg", start: start, duration: 600)))
        XCTAssertTrue(phone.addMeeting(TellMeeting(id: "stays", title: "Bleibt", start: start, duration: 600)))
        let baseline = try XCTUnwrap(phone.meetingsForSync())
        let stays = SyncMeeting(id: "stays", title: "Bleibt", started: start.timeIntervalSince1970, profile: .privat)
        try phone.applySyncedData(glossary: phone.glossary.syncData, snippets: [], meetings: [stays], meetingNotes: [], baseline: baseline)
        XCTAssertFalse(phone.meetings.contains { $0.id == "gone" })
        XCTAssertEqual(try phone.meetingStore.loadRemovedIDs(), ["gone"])

        // After a relaunch a late copy from another device is not imported (neither as a meeting nor via its notes).
        let relaunched = try makeCompanion(in: dir)
        relaunched.reloadAll()
        let late = SyncMeeting(id: "gone", title: "Verspätet", started: start.timeIntervalSince1970, profile: .privat)
        let lateNote = SyncMeetingNote(id: "gone/main", meetingID: "gone", title: "Verspätet", text: "x", profile: .privat)
        try relaunched.applySyncedData(glossary: relaunched.glossary.syncData, snippets: [], meetings: [stays, late],
                                       meetingNotes: [lateNote], baseline: try XCTUnwrap(relaunched.meetingsForSync()))
        XCTAssertFalse(relaunched.meetings.contains { $0.id == "gone" }, "never imported again")
        try relaunched.applySyncedData(glossary: relaunched.glossary.syncData, snippets: [], meetings: [stays],
                                       meetingNotes: [lateNote], baseline: try XCTUnwrap(relaunched.meetingsForSync()))
        XCTAssertFalse(relaunched.meetings.contains { $0.id == "gone" }, "nor through a note alone")

        // A copy that lands here anyway (a late local save) never goes out again.
        XCTAssertTrue(relaunched.addMeeting(TellMeeting(id: "gone", title: "Spät gesichert", start: start, duration: 600)))
        XCTAssertEqual(relaunched.meetingsForSync()?.map(\.id), ["stays"])

        // A copy left in `meetings-standard.json` is dropped at the next launch.
        let third = try makeCompanion(in: dir)
        third.reloadAll()
        XCTAssertEqual(third.meetings.map(\.id), ["stays"])
        XCTAssertEqual(third.meetingStore.loadStandardOnly().map(\.id), ["stays"])

        // An unreadable bar list stops syncing instead of forgetting it.
        try Data("{kaputt".utf8).write(to: third.meetingStore.removedIDsURL)
        XCTAssertNil(third.meetingsForSync())
        XCTAssertThrowsError(try third.applySyncedData(glossary: third.glossary.syncData, snippets: [], meetings: [late], meetingNotes: []))
        XCTAssertFalse(third.meetings.contains { $0.id == "gone" })
    }

    func testEveryMacRemovedIDIsBarredBeforeLocalCasesAcrossRelaunch() throws {
        let dir = try makeTempDir()
        let phone = try makeCompanion(in: dir)
        let start = Date(timeIntervalSince1970: 1_780_000_000)
        XCTAssertTrue(phone.addMeeting(TellMeeting(id: "deletedHere", title: "Hier gelöscht", start: start, duration: 600)))
        XCTAssertTrue(phone.addMeeting(TellMeeting(id: "pending", title: "Wartet", start: start, duration: 600, needsTranscription: true)))
        XCTAssertTrue(phone.addMeeting(TellMeeting(id: "stays", title: "Bleibt", start: start, duration: 600)))
        let baseline = try XCTUnwrap(phone.meetingsForSync())
        // Deleted here while the round ran; the Mac removed it (and `pending`) too.
        XCTAssertTrue(phone.deleteMeeting(id: "deletedHere"))
        let stays = SyncMeeting(id: "stays", title: "Bleibt", started: start.timeIntervalSince1970, profile: .privat)
        try phone.applySyncedData(glossary: phone.glossary.syncData, snippets: [], meetings: [stays], meetingNotes: [], baseline: baseline)
        XCTAssertEqual(try phone.meetingStore.loadRemovedIDs(), ["deletedHere", "pending"])
        XCTAssertEqual(phone.meetings.first { $0.id == "pending" }?.localLabel, TellCompanionStore.removedOnMacLabel)

        // After a relaunch late copies of both are never imported; the kept recording stays as `Lokal`.
        let relaunched = try makeCompanion(in: dir)
        relaunched.reloadAll()
        let lateCopies = ["deletedHere", "pending"].map {
            SyncMeeting(id: $0, title: "Verspätet", started: start.timeIntervalSince1970, profile: .privat)
        }
        let lateNote = SyncMeetingNote(id: "deletedHere/main", meetingID: "deletedHere", title: "Verspätet", text: "x", profile: .privat)
        try relaunched.applySyncedData(glossary: relaunched.glossary.syncData, snippets: [], meetings: [stays] + lateCopies,
                                       meetingNotes: [lateNote], baseline: try XCTUnwrap(relaunched.meetingsForSync()))
        XCTAssertFalse(relaunched.meetings.contains { $0.id == "deletedHere" }, "a meeting deleted here never comes back")
        let kept = try XCTUnwrap(relaunched.meetings.first { $0.id == "pending" })
        XCTAssertTrue(kept.isLocalOnly)
        XCTAssertEqual(kept.title, "Wartet")
        XCTAssertEqual(relaunched.meetingsForSync()?.map(\.id), ["stays"])
    }

    func testStandardMeetingsStayUnloadedWhileLockOrRemovedRegistryIsUnreadable() throws {
        let start = Date(timeIntervalSince1970: 1_780_000_000)
        for broken in ["removed", "locked"] {
            let dir = try makeTempDir()
            let phone = try makeCompanion(in: dir)
            XCTAssertTrue(phone.addMeeting(TellMeeting(id: "gone", title: "Vom Mac entfernt", start: start, duration: 600)))
            XCTAssertTrue(phone.addMeeting(TellMeeting(id: "m1", title: "Bleibt", start: start, duration: 600)))
            let store = phone.meetingStore
            // `gone` was removed on the Mac, its copy is still in `meetings-standard.json`.
            try JSONEncoder().encode(["gone"]).write(to: store.removedIDsURL)
            let removedURL = broken == "removed" ? store.removedIDsURL : store.lockedIDsURL
            let goodData = try? Data(contentsOf: removedURL)
            try Data("{kaputt".utf8).write(to: removedURL)

            let relaunched = try makeCompanion(in: dir)
            relaunched.reloadAll()
            XCTAssertTrue(relaunched.meetings.isEmpty, broken)
            XCTAssertTrue(relaunched.hasLockedLocalMeetings, broken)
            XCTAssertNil(relaunched.meetingsForSync(), broken)
            if broken == "removed" {
                // The lock registry is readable now; read again, the bar list still isn't: nothing comes back.
                XCTAssertNil(relaunched.localLockLabel(meetingID: "m1"))
                XCTAssertTrue(relaunched.meetings.isEmpty, "refreshLockRegistry stays closed too")
                // A `Lokal` recording is still saved, `meetings-standard.json` keeps what it holds.
                XCTAssertTrue(relaunched.addMeeting(TellMeeting(id: "lok", title: "Lokal", start: start, duration: 60,
                                                                isLocalOnly: true, localLabel: "Lokal")))
                XCTAssertEqual(Set(store.loadRawStandard().map(\.id)), ["gone", "m1"])
            }

            // Readable again: the `Standard` meetings come back, the removed one doesn't.
            if let goodData { try goodData.write(to: removedURL) } else { try FileManager.default.removeItem(at: removedURL) }
            if broken == "removed" { try JSONEncoder().encode(["gone"]).write(to: store.removedIDsURL) }
            XCTAssertEqual(relaunched.meetingsForSync()?.map(\.id), ["m1"], broken)
            XCTAssertFalse(relaunched.meetings.contains { $0.id == "gone" }, broken)
        }
    }

    func testPendingSyncTombstonesReconcileLocksAndRemovedIDsAtomicallyOnLaunch() throws {
        let dir = try makeTempDir()
        let start = Date(timeIntervalSince1970: 1_780_000_000)
        let store = TellMeetingStore(directory: dir)
        let kept = TellMeeting(id: "m-pending-audio", title: "Noch offen", start: start, duration: 600)
        let removed = TellMeeting(id: "m-removed-mac", title: "Gelöscht am Mac", start: start, duration: 600)
        let alive = TellMeeting(id: "m-alive", title: "Bleibt", start: start, duration: 600)
        try store.saveAll([kept, removed, alive])

        // Simulate crash right after the single atomic write-ahead commit, before primary files updated:
        let pending = TellMeetingStore.PendingSyncTombstones(
            locks: [kept.id: .init(label: TellCompanionStore.removedOnMacLabel, origin: .manual)],
            removedIDs: [kept.id, removed.id]
        )
        try JSONEncoder().encode(pending).write(to: store.pendingSyncTombstonesURL, options: .atomic)

        let companion = try makeCompanion(in: dir)
        companion.reloadAll()
        XCTAssertFalse(companion.meetings.contains { $0.id == removed.id }, "removed meeting must never load from Standard")
        XCTAssertTrue(companion.meetings.first { $0.id == kept.id }?.isLocalOnly == true, "locked meeting stays Lokal")
        XCTAssertTrue(companion.meetings.contains { $0.id == alive.id })
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingSyncTombstonesURL.path), "reconciled cleanly")
        XCTAssertTrue(try store.loadRemovedIDs().contains(removed.id))
        XCTAssertEqual(try store.loadLockedIDs()[kept.id], TellCompanionStore.removedOnMacLabel)
    }
}

// MARK: - Test doubles

/// A Keychain stand-in whose reads can fail like a locked Keychain.

struct FailingHTTPClient: SyncHTTPClient {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw URLError(.notConnectedToInternet)
    }
}

/// Thread-safe in-memory Tell Relay (`/v1/vault/<id>/blobs[/<name>]`) shared by the Mac and the iPhone.
final class RecordingRelay: SyncHTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var blobs: [String: [String: Data]] = [:]
    private var order: [String: [(name: String, seq: Int)]] = [:]
    private var seq = 0
    private var requests = 0
    private var seenHosts: [String] = []
    private var seenPaths: [String] = []
    private var hook: (@Sendable () async -> Void)?

    var requestCount: Int { lock.withLock { requests } }
    var hosts: [String] { lock.withLock { seenHosts } }
    var paths: [String] { lock.withLock { seenPaths } }
    /// Runs once, before the next request is answered (a local edit while a round is on the wire).
    var onNextRequest: (@Sendable () async -> Void)? {
        get { lock.withLock { hook } }
        set { lock.withLock { hook = newValue } }
    }

    func allBlobs() -> [Data] {
        lock.withLock { blobs.values.flatMap(\.values) }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw SyncTransportError.invalidResponse }
        let pending: (@Sendable () async -> Void)? = lock.withLock {
            seenHosts.append(url.host ?? "")
            seenPaths.append(url.path)
            defer { hook = nil }
            return hook
        }
        await pending?()
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 4, parts[0] == "v1", parts[1] == "vault", parts[3] == "blobs" else {
            return (Data(), Self.response(url, 404))
        }
        let vault = parts[2]
        let method = request.httpMethod ?? "GET"
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
        return lock.withLock {
            requests += 1
            switch (method, parts.count) {
            case ("GET", 4):
                let after = Int(URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "after" })?.value ?? "0") ?? 0
                let items = (order[vault] ?? [])
                    .filter { $0.seq > after && blobs[vault]?[$0.name] != nil }
                    .map { item -> [String: Any] in
                        ["name": item.name, "size": blobs[vault]?[item.name]?.count ?? 0, "seq": String(item.seq)]
                    }
                let next = items.last?["seq"] as? String ?? String(after)
                let data = (try? JSONSerialization.data(withJSONObject: ["items": items, "next": next, "more": false])) ?? Data()
                return (data, Self.response(url, 200))
            case ("GET", 5):
                guard let data = blobs[vault]?[parts[4]] else { return (Data(), Self.response(url, 404)) }
                return (data, Self.response(url, 200))
            case ("PUT", 5):
                seq += 1
                blobs[vault, default: [:]][parts[4]] = body
                order[vault, default: []].append((parts[4], seq))
                return (Data(), Self.response(url, 201))
            case ("DELETE", 4):
                if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let names = obj["names"] as? [String] {
                    for name in names { blobs[vault]?.removeValue(forKey: name) }
                }
                return (Data(), Self.response(url, 200))
            case ("DELETE", 5):
                blobs[vault]?.removeValue(forKey: parts[4])
                return (Data(), Self.response(url, 200))
            default:
                return (Data(), Self.response(url, 405))
            }
        }
    }

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    private static func response(_ url: URL, _ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    }
}

extension DeviceSyncTests {
    func testLocalRecordingRemainsLockedAfterReload() throws {
        let dir = try makeTempDir()
        let store = try makeCompanion(in: dir)
        let meeting = TellMeeting(title: "Besprechung", start: Date(), isLocalOnly: true, localLabel: "Lokal")
        try store.meetingStore.recordLocalRecording(id: meeting.id)
        try store.commitMeeting(meeting)
        XCTAssertFalse(store.releaseRecoveredLock(id: meeting.id))
        XCTAssertTrue(try XCTUnwrap(store.meetingsForSync()).isEmpty)
        let reopened = try makeCompanion(in: dir)
        reopened.reloadAll()
        XCTAssertTrue(try XCTUnwrap(reopened.meetings.first).isLocalOnly)
        for label in ["Lokal", "POINT", "Kunde"] {
            XCTAssertTrue(reopened.lockMeeting(id: meeting.id, label: label))
            XCTAssertFalse(reopened.releaseRecoveredLock(id: meeting.id))
            XCTAssertTrue(try XCTUnwrap(reopened.meetingsForSync()).isEmpty)
        }
    }
}
